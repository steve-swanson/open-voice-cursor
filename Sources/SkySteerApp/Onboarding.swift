import MacDesktop
import Providers
import SkySteerCore
import SwiftUI

/// First screen and Settings in one, read from top to bottom: allow, connect, choose, start. A finished step
/// folds to one line. Nothing is requested until the user chooses it.
struct ConnectView: View {
    enum Step { case access, openAI }

    @ObservedObject var model: AppModel
    let start: () -> Void
    /// What the user has opened or folded by hand, until the step itself moves on.
    @State var unfolded: [Step: Bool] = [:]
    @State var choosingTalkKey = false
    @State var choosingHandsFreeSpeech = false
    /// Other was chosen, so the model field shows even while it still holds an offered model.
    @State private var typingModel = false
    @FocusState private var keyFocused: Bool
    @FocusState private var localFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(spacing: Theme.large) {
                    accessCard
                    openAICard
                    PreferencesCard(model: model, choosing: $choosingTalkKey,
                                    choosingHandsFreeSpeech: $choosingHandsFreeSpeech)
                }
                .padding(.horizontal, Theme.edge)
                .padding(.bottom, Theme.wide)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: showsSpeechWarning ? 430 : 500)
            .fixedSize(horizontal: false, vertical: true)
            footer
        }
        .frame(width: 460)
        .background(Theme.background)
        .foregroundStyle(Theme.text)
        .onChange(of: model.hasRequiredAccess) { unfolded = [:] }
        .onChange(of: model.vision == .passed) { unfolded[.openAI] = nil }
        .task {
            // Look without prompting; asking happens only when the user presses Allow.
            await model.refreshPermissions()
        }
    }

    private var header: some View {
        HStack(spacing: Theme.large) {
            VikiCloudView(mood: .resting, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text("Open Voice Cursor").font(Theme.title).accessibilityAddTraits(.isHeader)
                Text("Say it. Open Voice Cursor does it on your Mac.").font(Theme.body).foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.edge)
        .padding(.bottom, Theme.wide)
    }

    // MARK: Steps

    private func isOpen(_ step: Step) -> Bool {
        if let chosen = unfolded[step] { return chosen }
        switch step {
        // Unknown for a moment after launch. Opening then would make the window jump for everyone who is done.
        case .access: return !model.permissions.isEmpty && !model.hasRequiredAccess
        case .openAI: return model.hasRequiredAccess && model.vision != .passed
        }
    }

    private func stepHeader(_ step: Step, _ title: String, _ mark: StepMark.State, summary: String?) -> some View {
        Button { unfolded[step] = !isOpen(step) } label: {
            HStack(spacing: Theme.medium) {
                StepMark(state: mark)
                Text(title).font(Theme.heading)
                Spacer()
                if !isOpen(step), let summary { Text(summary).font(Theme.body).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                Image(systemName: isOpen(step) ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.textMuted)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(mark.spoken)
        .accessibilityHint(isOpen(step) ? "Folds this step." : "Opens this step.")
    }

    private var accessCard: some View {
        Card {
            stepHeader(.access, "Allow Mac Access", model.hasRequiredAccess ? .done : .next(1),
                       summary: model.hasRequiredAccess ? "Allowed" : nil)
            // The microphone is optional, so the step is done without it, but it stays in view until it is allowed.
            let shown = isOpen(.access) ? Permission.allCases
                : model.hasRequiredAccess && model.permissions[.microphone] != true ? [.microphone] : []
            ForEach(shown) { permission in
                Divider().overlay(Theme.border)
                row(permission)
            }
        }
    }

    private func row(_ permission: Permission) -> some View {
        PermissionRow(permission: permission,
                      isNext: permission == Permission.required.first { model.permissions[$0] != true },
                      granted: model.permissions[permission], refused: model.wasRefused(permission),
                      ask: { Task { await model.check(permission, request: true) } },
                      open: { model.openSettings(for: permission) })
    }

    private var openAICard: some View {
        Card {
            stepHeader(.openAI, "Connect a Model", model.vision == .passed ? .done : model.hasRequiredAccess ? .next(2) : .later(2),
                       summary: model.vision == .passed ? modelSummary : nil)
            if isOpen(.openAI) {
                Divider().overlay(Theme.border)
                VStack(alignment: .leading, spacing: Theme.medium) {
                    HStack(spacing: Theme.medium) {
                        Text("Provider").font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize()
                        Picker("Provider", selection: $model.draft.provider) {
                            ForEach(ProviderChoice.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 210, alignment: .leading)
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, Theme.small)
                    if model.draft.provider == .openAI {
                        openAIFields
                    } else {
                        localFields
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var openAIFields: some View {
        HStack(spacing: Theme.medium) {
            SecureField("API key", text: $model.draft.key,
                        prompt: Text(usesEnvironmentKey ? "Using \(ProviderDraft.environmentName)" : "API key, saved in your Keychain once checked")
                            .foregroundStyle(Theme.textMuted))
                .textFieldStyle(.plain)
                .focused($keyFocused)
                .onAppear { keyFocused = model.draft.key.isEmpty && !usesEnvironmentKey }
                .modifier(FieldFrame(isFocused: keyFocused))
            if model.vision != .passed { checkButton }
        }
        if case .failed(let problem) = model.vision {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.body).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
        }
        HStack(spacing: Theme.medium) {
            Text("Model").font(Theme.body).foregroundStyle(Theme.textSecondary)
            Picker("Model", selection: modelChoice) {
                ForEach(OpenAIModel.offered) { Text($0.name).tag($0.id) }
                Divider()
                Text("Other…").tag(Self.otherModel)
            }
            .labelsHidden()
            .fixedSize()
            if typesModel {
                TextField("Model", text: $model.draft.model, prompt: Text("A model that can read images"))
                    .textFieldStyle(.plain).font(Theme.body)
            }
            Spacer(minLength: 0)
            if !model.draft.key.isEmpty { Button("Forget Key", action: model.forgetKey).buttonStyle(PillButtonStyle()) }
        }
        .frame(minHeight: 24)
        .padding(.leading, Theme.small)
        HStack(spacing: Theme.medium) {
            Text("Effort").font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize()
            // Only what this model's OpenAI page lists, so a task never sends one it rejects.
            Picker("Reasoning effort", selection: $model.draft.effort) {
                ForEach(model.draft.efforts, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(maxWidth: CGFloat(model.draft.efforts.count) * 54, alignment: .leading)
            .disabled(!model.canChangeEffort)
            .help("Reasoning effort for tasks. Higher is slower and more careful. Changing it ends a session.")
            Spacer(minLength: 0)
        }
        .padding(.leading, Theme.small)
    }

    @ViewBuilder
    private var localFields: some View {
        HStack(spacing: Theme.medium) {
            Text("http://127.0.0.1:").font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize()
            TextField("Port", text: $model.draft.localPort, prompt: Text(String(ModelProvider.defaultLocalPort)).foregroundStyle(Theme.textMuted))
                .textFieldStyle(.plain)
                .frame(width: 72)
                .modifier(FieldFrame(isFocused: false))
            Spacer(minLength: 0)
            if model.vision != .passed { checkButton }
        }
        .padding(.leading, Theme.small)
        if case .failed(let problem) = model.vision {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.body).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
        }
        HStack(spacing: Theme.medium) {
            Text("Model").font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize()
            TextField("Model", text: $model.draft.localModel, prompt: Text("Model name on your local server").foregroundStyle(Theme.textMuted))
                .textFieldStyle(.plain)
                .focused($localFieldFocused)
                .modifier(FieldFrame(isFocused: localFieldFocused))
        }
        .padding(.leading, Theme.small)
        Text("Experimental. Typing only; voice is off with a local model.")
            .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            .padding(.leading, Theme.small)
    }

    private var modelSummary: String {
        switch model.draft.provider {
        case .openAI:
            return "\(modelName) · \(model.draft.effort.rawValue)"
        case .local:
            let name = model.draft.localModel.trimmingCharacters(in: .whitespacesAndNewlines)
            return "Local · \(name.isEmpty ? model.draft.destinationAddress : name)"
        }
    }

    private static let otherModel = "other"

    private var typesModel: Bool { typingModel || !OpenAIModel.offered.contains { $0.id == model.draft.model } }

    private var modelName: String { OpenAIModel.offered.first { $0.id == model.draft.model }?.name ?? model.draft.model }

    /// An offered model by name, or Other, which shows the field and keeps the name until it is edited.
    private var modelChoice: Binding<String> {
        Binding(get: { typesModel ? Self.otherModel : model.draft.model },
                set: { choice in
                    typingModel = choice == Self.otherModel
                    if !typingModel { model.draft.model = choice }
                })
    }

    /// Return checks the model. While Mac access is still to be allowed the button is not the one that stands out: macOS may
    /// reopen Open Voice Cursor, which loses a key that has not been checked.
    private var checkButton: some View {
        Button(model.vision == .checking ? "Checking…" : "Check Model") { Task { await model.verifyModel() } }
            .buttonStyle(PillButtonStyle(kind: model.hasRequiredAccess ? .primary : .secondary))
            .keyboardShortcut(.defaultAction)
            .disabled(model.vision == .checking)
            .accessibilityHint(model.draft.provider == .openAI
                               ? "Sends a synthetic test image to OpenAI, never your screen."
                               : "Sends a synthetic test image to http://\(model.draft.destinationAddress), never your screen.")
    }

    private var usesEnvironmentKey: Bool {
        model.draft.key.isEmpty && model.draft.resolvedKey(environment: model.environment) != nil
    }

    // MARK: Start

    private var showsSpeechWarning: Bool {
        model.handsFreeSpeechMode?.isContinuous == true && !choosingHandsFreeSpeech && !model.hasLive
    }

    /// What the user agrees to stands right above the button that starts it, in every state of setup.
    private var footer: some View {
        VStack(alignment: .leading, spacing: Theme.large) {
            Text(footerDisclosure)
                .font(Theme.body).foregroundStyle(Theme.textSecondary).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            if showsSpeechWarning, let speech = model.handsFreeSpeechMode {
                Text(speech.warning).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let notice = model.notice {
                Label(notice, systemImage: "info.circle.fill").font(Theme.body).foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.hasLive {
                Button("End Session", action: model.endSession).buttonStyle(PillButtonStyle(wide: true))
            } else {
                // Never the default button: Return alone must not start real input.
                Button(model.starting ? "Starting…" : "Start Now", action: start)
                    .buttonStyle(PillButtonStyle(kind: .primary, wide: true))
                    .disabled(!model.canStart)
            }
        }
        .padding(Theme.edge)
        .background(Theme.surface)
        .overlay(alignment: .top) { Rectangle().fill(Theme.border).frame(height: 1) }
    }

    private var footerDisclosure: LocalizedStringKey {
        switch model.draft.provider {
        case .openAI:
            return "It clicks and types without asking, and can send, delete or buy. **Esc** takes over. Your screen and words go to \(ProviderDraft.host), billed to your key."
        case .local:
            return "It clicks and types without asking, and can send, delete or buy. **Esc** takes over. Your screen and words go directly to http://\(model.draft.destinationAddress) on this Mac."
        }
    }

}

/// Voice preferences. The talk key stays in view for all providers.
struct PreferencesCard: View {
    @ObservedObject var model: AppModel
    @StateObject private var keys = HeldKeys()
    @Binding var choosing: Bool
    @Binding var choosingHandsFreeSpeech: Bool

    var body: some View {
        Card {
            row("Talk Key", "Hold to talk.\nPress twice for hands-free.") {
                Button { choosing.toggle() } label: {
                    HStack(spacing: 6) {
                        Keycap(key: model.talkKey, isDown: keys.down == model.talkKey)
                        Text(choosing ? "Cancel" : "Change").font(Theme.label).foregroundStyle(Theme.textSecondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Talk key: \(model.talkKey.name)")
                .accessibilityHint("Opens the choice of keys.")
            }
            if choosing { choices }
            if let speechMode = model.handsFreeSpeechMode {
                Divider().overlay(Theme.border)
                DisclosureGroup(isExpanded: $choosingHandsFreeSpeech) {
                    handsFreePicker
                        .padding(.top, Theme.medium)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Hands-Free Speech").font(Theme.heading)
                        Text(speechMode.title).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        if speechMode.isContinuous && !choosingHandsFreeSpeech {
                            Text("Talk can act while you’re speaking.")
                                .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .onChange(of: keys.down) { _, key in if choosing, let key { choose(key) } }
    }

    private var handsFreePicker: some View {
        VStack(alignment: .leading, spacing: Theme.small) {
            Text("Standard waits for a finished sentence. GPT-Live sends each complete instruction to the planner as you speak.")
                .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            Text(HandsFreeSpeechMode.live.warning)
                .font(Theme.caption.weight(.semibold))
            Text("Minimal delay can transcribe sooner with lower accuracy. Decisions can trigger an earlier boundary check in GPT-Live 1.2. Hold-to-talk and the planning model have their own settings.")
                .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            Picker("Hands-Free Speech", selection: Binding(
                get: { model.handsFreeSpeechMode ?? .transcribe },
                set: { model.setHandsFreeSpeechMode($0) }
            )) {
                ForEach(HandsFreeSpeechMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            .disabled(!model.canChangeHandsFreeSpeechMode)
            .accessibilityLabel("Hands-Free Speech")
            .accessibilityHint("Chooses the OpenAI speech mode for hands-free voice only.")
            if model.handsFreeSpeechMode?.isContinuous == true {
                Toggle("Prepare Plans Early", isOn: Binding(get: { model.preparePlansEarly },
                                                          set: { model.setPreparePlansEarly($0) }))
                    .disabled(!model.canChangeHandsFreeSpeechMode)
                Text("During Talk, OpenAI can receive partial words and extra screen images before an instruction is confirmed, even if it never runs. This can add charges. Confirmed actions can happen while you’re still speaking.")
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
            if !model.canChangeHandsFreeSpeechMode {
                Text("End the session to change hands-free speech.")
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: Theme.medium) {
            Text("Press the key you want, or click it. Pick one no other app uses.")
                .font(Theme.body).foregroundStyle(Theme.textSecondary)
            HStack(spacing: 6) {
                ForEach(TalkKey.allCases, id: \.self) { key in
                    Button { choose(key) } label: { Keycap(key: key, isDown: key == model.talkKey) }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(key == model.talkKey ? .isSelected : [])
                }
            }
        }
        .padding(Theme.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.background, in: RoundedRectangle(cornerRadius: Theme.cardRadius - 4))
    }

    private func choose(_ key: TalkKey) {
        model.talkKey = key
        choosing = false
    }

    private func row(_ title: String, _ text: String, @ViewBuilder control: () -> some View) -> some View {
        HStack(spacing: Theme.large) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.heading)
                Text(text).font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
            control()
        }
    }
}

/// The key of the talk keys that is down while Open Voice Cursor has the keyboard, so setup can show that the key arrives.
/// Sees nothing typed into other apps, and needs no permission.
@MainActor private final class HeldKeys: ObservableObject {
    @Published private(set) var down: TalkKey?
    private var monitor: Any?

    init() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)), code = Int64(event.keyCode)
            let key = TalkKey.allCases.first { $0.keyCode == code && $0.isDown(flags) }
            MainActor.assumeIsolated { self?.down = key }
            return event
        }
    }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}

private struct Card<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.large) { content }
            .padding(Theme.large)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius).strokeBorder(Theme.border))
    }
}

private struct FieldFrame: ViewModifier {
    let isFocused: Bool

    func body(content: Content) -> some View {
        content
            .font(Theme.body)
            .padding(.horizontal, Theme.large)
            .frame(height: 32)
            .background(Theme.background, in: RoundedRectangle(cornerRadius: Theme.medium))
            .overlay(RoundedRectangle(cornerRadius: Theme.medium).strokeBorder(isFocused ? Theme.accent : Theme.border))
    }
}

/// A numbered dot that turns into a check.
struct StepMark: View {
    enum State: Equatable {
        case done, next(Int), later(Int)

        var spoken: String {
            switch self {
            case .done: return "Done"
            case .next: return "Next step"
            case .later: return "Not done yet"
            }
        }
    }

    let state: State

    var body: some View {
        Group {
            switch state {
            case .done: Image(systemName: "checkmark").foregroundStyle(Color.white).frame(width: 20, height: 20).background(Theme.success, in: Circle())
            case .next(let step): Text("\(step)").foregroundStyle(Theme.onPrimary).frame(width: 20, height: 20).background(Theme.primary, in: Circle())
            case .later(let step): Text("\(step)").foregroundStyle(Theme.textSecondary).frame(width: 20, height: 20).background(Theme.fill, in: Circle())
            }
        }
        .font(.system(size: 11, weight: .semibold))
        .accessibilityHidden(true)
    }
}

/// One permission with the one thing to do about it: ask, or after a refusal, which macOS asks about only once, go to
/// System Settings.
struct PermissionRow: View {
    let permission: Permission
    /// The one to allow now.
    var isNext = false
    let granted: Bool?
    let refused: Bool
    let ask: () -> Void
    let open: () -> Void

    var body: some View {
        HStack(spacing: Theme.medium) {
            Image(systemName: permission.symbol).foregroundStyle(Theme.textSecondary).frame(width: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title).font(Theme.label)
                if granted != true {
                    Text(refused ? "Already on in System Settings? Quit and reopen Open Voice Cursor." : permission.purpose)
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(granted == true ? "Allowed" : granted == false ? "Not allowed" : "Not checked")
            Spacer(minLength: 0)
            if granted == true {
                Image(systemName: "checkmark").font(Theme.label).foregroundStyle(Theme.success).accessibilityHidden(true)
            } else {
                Button(refused ? "Open Settings" : "Allow", action: refused ? open : ask)
                    .buttonStyle(PillButtonStyle(kind: isNext ? .primary : .secondary))
                    .accessibilityLabel(refused ? "Open System Settings for \(permission.title)" : "Allow \(permission.title)")
            }
        }
    }
}
