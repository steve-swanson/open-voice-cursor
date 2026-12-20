import AppKit
import Combine
import LiveBrain
import SwiftUI

/// Places the floating pill and its lower bubble: pinned to the top of the visible area, or to the bottom after it moved
/// out of the model's way, centered, never off screen and never 0 x 0.
enum HUDLayout {
    static let maxWidth: CGFloat = 380
    static let composerWidth: CGFloat = 340
    static let statusBubbleMaxWidth: CGFloat = 316
    static let margin: CGFloat = 8
    static let minSize = CGSize(width: 120, height: 40)
    /// Transparent room around the pill and bubble so independent drop shadows are never clipped.
    static let shadowInsets = EdgeInsets(top: 4, leading: 18, bottom: 20, trailing: 18)

    static func frame(for content: CGSize, in visible: CGRect, atBottom: Bool = false) -> CGRect {
        let maxWidth = max(minSize.width, visible.width - 2 * margin)
        let maxHeight = max(minSize.height, visible.height - 2 * margin)
        let width = min(max(content.width.isFinite ? content.width : 0, minSize.width), maxWidth)
        let height = min(max(content.height.isFinite ? content.height : 0, minSize.height), maxHeight)
        let x = min(max(visible.midX - width / 2, visible.minX + margin), visible.maxX - margin - width)
        let y = atBottom ? visible.minY + margin : visible.maxY - margin - height
        return CGRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
    }

    static func maxContentHeight(in visible: CGRect) -> CGFloat {
        max(minSize.height, visible.height - 2 * margin)
    }
}

/// Non-activating panel. It only accepts key status while the user is typing a task.
class HUDPanel: NSPanel {
    var allowsKey = false
    var place: ((CGSize) -> CGRect)?

    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    // Every resize, including ones the hosting controller makes as content grows, keeps the top edge fixed.
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(place?(frameRect.size) ?? frameRect, display: flag)
    }

    override func setFrame(_ frameRect: NSRect, display displayFlag: Bool, animate animateFlag: Bool) {
        super.setFrame(place?(frameRect.size) ?? frameRect, display: displayFlag, animate: animateFlag)
    }
}

@MainActor final class HUDController: ObservableObject {
    @Published var typing = false
    @Published var text = ""
    @Published var maxHeight: CGFloat = 600
    /// The answer bubble is on screen.
    @Published var answerOpen = false
    /// The setup window has the keyboard, so it is the way to start and the capsule need not be.
    @Published var setupInFront = false
    /// Pill control currently under the pointer (for tooltip hints in the lower bubble).
    @Published var hoveredControl: HUDControl?
    /// The "Done" status bubble has auto-dismissed after its brief display window.
    @Published var doneDismissed = false
}

@MainActor final class HUDPanelController: NSObject, NSWindowDelegate {
    nonisolated static let defaultDoneDisplayDuration: TimeInterval = 2.0

    private let model: AppModel
    private let connect: () -> Void
    private let doneDisplayDuration: TimeInterval
    let state = HUDController()
    private let panel: HUDPanel
    private var watches: Set<AnyCancellable> = []
    private var bubble: AnswerBubbleController?
    private var doneDismissTask: Task<Void, Never>?
    private var lastDoneRun: Int?
    /// The capsule moved to the bottom because the model's pointer needed what was under it at the top.
    private(set) var atBottom = false

    init(model: AppModel, connect: @escaping () -> Void,
         doneDisplayDuration: TimeInterval = HUDPanelController.defaultDoneDisplayDuration,
         makePanel: (CGRect, NSWindow.StyleMask) -> HUDPanel = {
             HUDPanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: false)
         }) {
        self.model = model
        self.connect = connect
        self.doneDisplayDuration = doneDisplayDuration
        panel = makePanel(CGRect(origin: .zero, size: CGSize(width: 220, height: 64)),
                          [.nonactivatingPanel, .borderless])
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The pill, stop button, and lower bubble draw their own shadows cleanly.
        panel.hasShadow = false
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.setAccessibilityLabel("Open Voice Cursor status")
        panel.delegate = self
        panel.place = { [weak self] size in
            let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
                ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            return HUDLayout.frame(for: size, in: visible, atBottom: self?.atBottom ?? false)
        }
        let host = NSHostingController(rootView: HUDView(model: model, hud: state, type: { [weak self] in self?.typeTask() },
                                                         submit: { [weak self] in self?.submit() },
                                                         cancel: { [weak self] in self?.cancelTyping() },
                                                         start: { [weak self] in self?.start() }))
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        bubble = AnswerBubbleController(model: model, state: state) { [weak self] in self?.panel.frame ?? .zero }
        updateMaxHeight()
        let maxPanelWidth = HUDLayout.maxWidth + HUDLayout.shadowInsets.leading + HUDLayout.shadowInsets.trailing
        panel.setContentSize(host.sizeThatFits(in: CGSize(width: maxPanelWidth, height: state.maxHeight)))

        // Off is a state of the capsule, not its absence: without it nothing on screen would lead back to Open Voice Cursor.
        model.$mode.combineLatest(state.$typing, state.$setupInFront).receive(on: RunLoop.main)
            .sink { [weak self] mode, typing, setup in self?.setVisible(mode == .live || typing || !setup) }
            .store(in: &watches)
        // Words typed for one session are never left for the next, which may use another key. Runs at once, not
        // on the next turn of the main loop, so nothing can be sent in between.
        model.$mode.dropFirst().filter { $0 != .live }
            .sink { [weak self] _ in
                self?.discardTyping()
                // A new session starts at the top again.
                self?.place(atBottom: false)
            }
            .store(in: &watches)
        model.capsule = self
        model.$hud.combineLatest(model.$mode).receive(on: RunLoop.main)
            .sink { [weak self] hud, mode in self?.scheduleDoneDismiss(hud: hud, isLive: mode == .live) }
            .store(in: &watches)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.updateMaxHeight() }
            .store(in: &watches)
    }

    /// Type a Task, from the capsule or the menu. Opens the field only; nothing is sent until the user presses Send.
    func typeTask() {
        guard model.canTakeTask else {
            model.dismissFailure()
            return connect()
        }
        // An open field has already warmed up the connection.
        if !state.typing { model.primeForTask() }
        model.pauseForTyping()
        beginTyping()
    }

    /// Start Now, pressed on the capsule. Setup opens when something is still missing, and says what.
    func start() {
        Task {
            if await !model.startExecute(), model.mode == .idle { connect() }
        }
    }

    private func beginTyping() {
        state.typing = true
        panel.allowsKey = true
        setVisible(true)
        panel.makeKeyAndOrderFront(nil)
    }

    func submit() {
        let sentAt = nowMs()
        let text = state.text
        state.text = ""
        state.typing = false
        yieldFocus()
        model.submitTask(text, sentAt: sentAt)
    }

    /// Closes the field and keeps what was typed for the next time it opens.
    func cancelTyping() {
        state.typing = false
        yieldFocus()
    }

    private func discardTyping() {
        state.text = ""
        guard state.typing else { return }
        cancelTyping()
    }

    /// Hands the keyboard back to the app the user was in, without activating Open Voice Cursor.
    private func yieldFocus() {
        panel.allowsKey = false
        guard panel.isKeyWindow else { return }
        panel.orderOut(nil)
        panel.orderFrontRegardless()
    }

    private func place(atBottom: Bool) {
        guard self.atBottom != atBottom else { return }
        self.atBottom = atBottom
        panel.setFrame(panel.frame, display: true)
    }

    private func setVisible(_ visible: Bool) {
        if visible {
            panel.setFrame(panel.frame, display: true)
            panel.orderFrontRegardless()
        } else {
            state.hoveredControl = nil
            panel.orderOut(nil)
        }
    }

    private func updateMaxHeight() {
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        state.maxHeight = HUDLayout.maxContentHeight(in: visible)
        panel.setFrame(panel.frame, display: true)
    }

    private func scheduleDoneDismiss(hud: HUDState, isLive: Bool) {
        guard isLive, hud.phase == .done else {
            doneDismissTask?.cancel()
            doneDismissTask = nil
            lastDoneRun = nil
            if state.doneDismissed { state.doneDismissed = false }
            return
        }
        guard lastDoneRun != hud.run else { return }
        lastDoneRun = hud.run
        doneDismissTask?.cancel()
        state.doneDismissed = false
        let run = hud.run
        let delayNanos = UInt64(max(0, doneDisplayDuration) * 1_000_000_000)
        doneDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNanos)
            guard !Task.isCancelled, let self else { return }
            guard self.model.mode == .live, self.model.hud.phase == .done, self.model.hud.run == run else { return }
            self.state.doneDismissed = true
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if state.typing, state.text.isEmpty { state.typing = false }
    }
}

struct HUDView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var hud: HUDController
    let type: () -> Void
    let submit: () -> Void
    let cancel: () -> Void
    var start: () -> Void = {}

    @Environment(\.colorScheme) private var scheme
    @FocusState private var fieldFocused: Bool

    private var presentation: HUDPresentation {
        HUDPresentation.make(
            hud: model.hud,
            mode: model.mode,
            starting: model.starting,
            talking: model.talking,
            holding: model.holding,
            talkPending: model.talkPending,
            microphoneRefused: model.wasRefused(.microphone),
            voiceAvailable: model.supportsVoice,
            voiceActivity: model.voiceActivity,
            continuousTalk: model.continuousTalk,
            speechBoundaryStatus: model.speechBoundaryStatus,
            isRecording: model.isRecording,
            notice: model.notice,
            talkHint: model.talkHint,
            talkKeyName: model.talkKey.name,
            typing: hud.typing,
            answerOpen: hud.answerOpen,
            doneDismissed: hud.doneDismissed,
            canContinue: model.canContinue,
            hovered: hud.hoveredControl
        )
    }

    var body: some View {
        let viewModel = presentation
        VStack(alignment: .center, spacing: HUDGlassStyle.bubbleGap) {
            mainPill(viewModel)
                .fixedSize()
            if hud.typing {
                composerBubble
            } else if let bubble = viewModel.bubble {
                statusBubble(bubble)
            }
        }
        .padding(HUDLayout.shadowInsets)
        .frame(maxHeight: hud.maxHeight, alignment: .top)
        .onDisappear { hud.hoveredControl = nil }
    }

    private func mainPill(_ viewModel: HUDPresentation) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                vikiBadge(viewModel)
                if viewModel.showsLiveControls {
                    activityView(viewModel.activity)
                } else {
                    Text(model.hud.phase == .failed ? model.hud.title : "Open Voice Cursor Is Off")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                }
            }
            Rectangle()
                .fill(HUDGlassStyle.divider(scheme))
                .frame(width: 1, height: 14)
                .accessibilityHidden(true)
            if viewModel.showsLiveControls {
                HStack(spacing: 4) {
                    typeControl
                    microphoneControl(viewModel)
                    if model.continuousTalk {
                        HUDCircleButton(label: "Stop", hint: "Stops GPT-Live and discards pending speech.",
                                        action: model.stop) {
                            Image(systemName: "stop.fill").font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(HUDGlassStyle.glyph(scheme))
                        }
                    }
                    endSessionControl
                }
            } else {
                Button(model.canStart ? "Start Now" : "Open Settings", action: model.canStart ? start : type)
                    .buttonStyle(PillButtonStyle(kind: .primary))
                    .help(startHint)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, viewModel.showsLiveControls ? 8 : 5)
        .padding(.vertical, 5)
        .frame(height: HUDGlassStyle.pillHeight)
        .hudGlass(in: HUDPillShape())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(viewModel.showsLiveControls || model.hud.phase == .failed ? model.hud.title : "Open Voice Cursor Is Off")
    }

    private var startHint: String {
        guard model.canStart else { return "Finish setting up Open Voice Cursor." }
        let execute = "Open Voice Cursor clicks and types without asking. Esc takes over."
        guard let speech = model.handsFreeSpeechMode, speech.isContinuous else { return execute }
        return "\(execute) \(speech.warning)"
    }

    private func vikiBadge(_ viewModel: HUDPresentation) -> some View {
        ZStack(alignment: .topTrailing) {
            VikiCloudView(mood: viewModel.vikiMood, size: 24)
                .opacity(viewModel.showsLiveControls ? 1 : 0.65)
            if viewModel.showsRecordingDot {
                Circle()
                    .fill(Color(nsColor: .systemRed))
                    .frame(width: 6, height: 6)
                    .overlay(Circle().stroke(scheme == .dark ? Color.black.opacity(0.6) : Color.white, lineWidth: 1))
                    .offset(x: 1, y: -1)
                    .accessibilityLabel("Recording for review")
            }
        }
        .frame(width: 24, height: 24)
    }

    @ViewBuilder
    private func activityView(_ activity: HUDActivityKind) -> some View {
        switch activity {
        case .voiceBars(let listening, let holding):
            HUDVoiceBars(
                level: listening ? model.audioLevel : 0,
                listening: listening,
                tint: holding ? Color(nsColor: .systemOrange) : Color(nsColor: .systemBlue)
            )
        case .loadingDots(let tone):
            HUDLoadingDots(tint: HUDGlassStyle.toneColor(tone))
        }
    }

    private var typeControl: some View {
        let label = HUDPresentation.controlHint(
            .type,
            hud: model.hud,
            talking: model.talking,
            holding: model.holding,
            talkPending: model.talkPending,
            talkKeyName: model.talkKey.name
        )
        return HUDCircleButton(
            label: label,
            hint: "Opens a text field. Nothing is sent until you press Send.",
            tintFill: hud.typing ? Color(nsColor: .systemBlue) : nil,
            isDisabled: model.starting,
            onHover: { setHover(.type, $0) },
            action: { hud.typing ? cancel() : type() }
        ) {
            Image(systemName: "keyboard")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hud.typing ? Color(nsColor: .systemBlue) : HUDGlassStyle.glyph(scheme))
        }
    }

    private func microphoneControl(_ viewModel: HUDPresentation) -> some View {
        let label = HUDPresentation.controlHint(
            .microphone,
            hud: model.hud,
            talking: model.talking,
            holding: model.holding,
            talkPending: model.talkPending,
            voiceAvailable: model.supportsVoice,
            talkKeyName: model.talkKey.name
        )
        let tint: Color? = viewModel.microphoneHolding
            ? Color(nsColor: .systemOrange)
            : viewModel.microphoneActive ? Color(nsColor: .systemBlue) : nil
        return HUDCircleButton(
            label: label,
            hint: !model.supportsVoice ? AppModel.localVoiceNotice : viewModel.microphoneActive ? nil : "Or hold \(model.talkKey.name) to talk.",
            tintFill: tint,
            onHover: { setHover(.microphone, $0) },
            action: { Task { await model.toggleTalk() } }
        ) {
            HUDMicIcon(
                active: viewModel.microphoneActive,
                holding: viewModel.microphoneHolding,
                pending: viewModel.microphonePending
            )
        }
    }

    private var endSessionControl: some View {
        HUDCircleButton(
            label: "End Session",
            hint: "Turns Execute off and stops screen capture.",
            onHover: { setHover(.endSession, $0) },
            action: model.endSession
        ) {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(HUDGlassStyle.glyph(scheme).opacity(0.82))
        }
    }

    // MARK: Lower Bubble

    private var composerBubble: some View {
        HStack(spacing: 8) {
            TextField("Type a task", text: $hud.text, prompt: Text("For example, Export this report as a PDF"))
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($fieldFocused)
                .onSubmit(submit)
                .onExitCommand(perform: cancel)
                .onAppear { fieldFocused = true }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05))
                )
            Button("Send", action: submit)
                .buttonStyle(PillButtonStyle(kind: .primary))
                .disabled(hud.text.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(width: HUDLayout.composerWidth)
        .hudGlass(in: HUDRoundedRectShape())
    }

    @ViewBuilder
    private func statusBubble(_ content: HUDBubbleContent) -> some View {
        switch content {
        case .hint(let text):
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .hudGlass(in: HUDPillShape())
                .accessibilityHidden(true)

        case .status(let label, let detail, let tone, let action):
            let isCompactChip = (detail == nil || detail?.isEmpty == true) && action == nil
            let contentWidth = Self.statusBubbleWidth(label: label, detail: detail, action: action)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 6) {
                    Circle()
                        .fill(HUDGlassStyle.toneColor(tone))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(label)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .accessibilityAddTraits(.updatesFrequently)
                    if let action {
                        Spacer(minLength: 6)
                        bubbleActionButton(action)
                    }
                }
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(5)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.updatesFrequently)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, isCompactChip ? 5 : 8)
            .frame(width: contentWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .hudGlass(in: HUDRoundedRectShape(cornerRadius: isCompactChip ? 14 : HUDGlassStyle.bubbleCornerRadius))
        }
    }

    @ViewBuilder
    private func bubbleActionButton(_ action: HUDBubbleAction) -> some View {
        switch action {
        case .continueTask:
            Button(action.title, action: model.continueTask)
                .buttonStyle(PillButtonStyle(kind: .primary))
        case .answer:
            Button(action.title, action: type)
                .buttonStyle(PillButtonStyle(kind: .primary))
        case .openSettings:
            Button(action.title, action: type)
                .buttonStyle(PillButtonStyle(kind: .primary))
        case .dismissNotice:
            Button(action.title, action: model.dismissNotice)
                .buttonStyle(PillButtonStyle(kind: .secondary))
        }
    }

    private static func statusBubbleWidth(label: String, detail: String?, action: HUDBubbleAction?) -> CGFloat {
        let labelFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let detailFont = NSFont.systemFont(ofSize: 11.5)
        let labelWidth = ceil((label as NSString).size(withAttributes: [.font: labelFont]).width)
        let actionWidth: CGFloat = action.map {
            let titleWidth = ceil(($0.title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]).width)
            return titleWidth + 32
        } ?? 0
        let topWidth = 6 + 6 + labelWidth + (action == nil ? 0 : 12 + actionWidth)
        let detailWidth: CGFloat = detail.map {
            ceil(($0 as NSString).size(withAttributes: [.font: detailFont]).width)
        } ?? 0
        return min(HUDLayout.statusBubbleMaxWidth, max(topWidth, detailWidth) + 24)
    }

    private func setHover(_ control: HUDControl, _ inside: Bool) {
        if inside {
            hud.hoveredControl = control
        } else if hud.hoveredControl == control {
            hud.hoveredControl = nil
        }
    }
}

extension HUDPanelController: LiveCapsule {
    /// Nil while the user is typing a task into it: it stays where they are working.
    var windowID: Int? { panel.isVisible && !state.typing ? panel.windowNumber : nil }

    func moveAside() { place(atBottom: !atBottom) }
}
