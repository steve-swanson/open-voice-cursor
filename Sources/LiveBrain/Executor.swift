import AppKit
import Carbon
import SkySteerCore

/// The one place live-brain input is posted. The ticket check and the post share one lock with revocation,
/// so a stop, takeover or new instruction voids every older post. Nothing slow runs inside the lock.
public final class LiveGate: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch = 0
    private var lastStop = 0
    private var lastDiscard = 0
    private var speaking = false, closed = false
    /// The newest words that were taken to be acted on, from the moment they are taken, so before the main thread hears
    /// of them, until their task ends. Nil when there is nothing a takeover could interrupt.
    private var accepted: Int?
    private var incremental: IncrementalSession?
    private var releaseDrag: (@Sendable () throws -> Void)?

    public init() {}

    public var ticket: Int { lock.withLock { epoch } }
    public func isCurrent(_ ticket: Int) -> Bool { lock.withLock { epoch == ticket } }
    /// The user started speaking; nothing posts until the words arrive or the task stops.
    public var isSpeaking: Bool { lock.withLock { speaking } }

    /// A task is open or about to be. Without one, the user's clicks interrupt nothing.
    public var isWorking: Bool { lock.withLock { accepted != nil } }

    /// Takes the words of `ticket`. False when anything newer has happened, or the session is over.
    func accept(_ ticket: Int) -> Bool {
        lock.withLock {
            guard epoch == ticket, !closed, incremental == nil else { return false }
            accepted = ticket
            return true
        }
    }

    /// Lets an open task go on under `ticket`, which brought no words. `words` are the newest it has taken in, so that a
    /// takeover can still interrupt it. False when anything newer has happened, or the session is over.
    func goOn(_ ticket: Int, with words: Int) -> Bool {
        lock.withLock {
            guard epoch == ticket, !closed else { return false }
            accepted = max(accepted ?? words, words)
            return true
        }
    }

    /// A ticket for words from before a hold that ended without any. Nil while the user speaks, or when the newest step
    /// has words of its own.
    func ticketForEarlierWords() -> Int? {
        lock.withLock { closed || speaking || accepted == epoch ? nil : step(held: false, stop: false) }
    }

    /// The task of `run` is over. Words taken since then are still on their way and stay interruptible.
    func finish(_ run: Int) {
        lock.withLock { if let accepted, accepted <= run { self.accepted = nil } }
    }

    /// The user takes over, with Esc or by using the Mac. Esc also drops what is still being said or transcribed; any
    /// other input counts only against work, since the user may well click around while dictating. Nil when it
    /// interrupts nothing.
    public func takeOver(escape: Bool) -> Int? {
        lock.withLock { accepted != nil || (escape && (speaking || incremental != nil)) ? step(held: false, stop: true) : nil }
    }

    /// Registers an opt-in stream before classification starts. A callback cannot register against a newer ticket.
    func beginIncremental(from ticket: Int) -> IncrementalSession? {
        lock.withLock {
            guard epoch == ticket, !closed, !speaking, accepted == nil, incremental == nil else { return nil }
            lastDiscard = step(held: false, stop: false)
            let session = IncrementalSession()
            incremental = session
            return session
        }
    }

    package func isCurrent(_ session: IncrementalSession) -> Bool {
        lock.withLock { incremental == session }
    }

    /// Changes the input ticket at a task boundary or correction, keeping the stream registered.
    func advanceIncremental(_ session: IncrementalSession, accept: Bool) -> Int? {
        lock.withLock {
            guard incremental == session else { return nil }
            let next = step(held: false, stop: false)
            (incremental, accepted) = (session, accept ? next : nil)
            return next
        }
    }

    /// Revokes immediately on a bridge thread. Deliver the returned ticket to stopTask on MainActor.
    @discardableResult
    package func revokeIncremental(_ session: IncrementalSession) -> Int? {
        lock.withLock { incremental == session ? step(held: false, stop: true) : nil }
    }

    /// Stops because the words of `ticket` were lost, unless a stop or newer input has already replaced them.
    public func stop(losing ticket: Int) -> Int? {
        lock.withLock { ticket < max(lastStop, lastDiscard) ? nil : step(held: false, stop: true) }
    }

    /// The sound that held `ticket` had no words. Lets go of the hold, unless anything newer has happened since. Not a
    /// stop: what ran before the sound goes on from a new picture. Nil when something newer decides instead.
    public func release(holding ticket: Int) -> Int? {
        lock.withLock { epoch == ticket && speaking && !closed ? step(held: false, stop: false) : nil }
    }

    /// The sound of `ticket` was let go of and has words after all. Voids older posts and holds like new speech. Nil when
    /// a stop or typed words have replaced it since.
    public func hold(again ticket: Int) -> Int? {
        lock.withLock { closed || ticket < max(lastStop, lastDiscard) ? nil : step(held: true, stop: false) }
    }

    /// Nothing is sent through this gate ever again. The session has lost the screen or is over.
    public func close() {
        lock.withLock {
            _ = step(held: false, stop: true)
            closed = true
        }
    }

    /// The mouse button is down on our account.
    var isHolding: Bool { lock.withLock { releaseDrag != nil } }

    /// Voids every older post. Safe from any thread, including the input monitor's.
    /// `stop` also voids words that were spoken before it but are transcribed later.
    @discardableResult
    public func advance(held: Bool = false, stop: Bool = false) -> Int {
        lock.withLock { step(held: held, stop: stop) }
    }

    /// Advances only when nothing newer has happened since `ticket`; nil otherwise. One step under the lock,
    /// so a stop from another thread can never be overtaken by late speech. `accept` takes the words of `ticket`.
    public func advance(from ticket: Int, held: Bool = false, stop: Bool = false, accept: Bool = false) -> Int? {
        lock.withLock {
            guard epoch == ticket, !(accept && closed) else { return nil }
            let next = step(held: held, stop: stop)
            if accept { accepted = next }
            return next
        }
    }

    /// The user or the monitor stopped everything after `ticket` was taken.
    public func wasStopped(since ticket: Int) -> Bool { lock.withLock { closed || ticket < lastStop } }

    /// Typed words or Continue replace speech: everything said before is void, without counting as a stop. One step, so
    /// a late transcript or a lost one is either before it or has no effect. Nil once the session is over.
    func replaceSpeech(held: Bool) -> Int? {
        lock.withLock {
            guard !closed else { return nil }
            let next = step(held: held, stop: false)
            (lastDiscard, accepted) = (next, next)
            return next
        }
    }

    /// Words from `ticket` were stopped or replaced, so their late transcript means nothing.
    public func isDiscarded(_ ticket: Int) -> Bool { lock.withLock { closed || ticket < max(lastStop, lastDiscard) } }

    private func step(held: Bool, stop: Bool) -> Int {
        endDrag()
        epoch += 1
        if incremental != nil {
            lastDiscard = epoch
            incremental = nil
        }
        if stop { (lastStop, accepted) = (epoch, nil) }
        speaking = held
        return epoch
    }

    public func release(run: Int) {
        lock.withLock { if run == epoch { endDrag() } }
    }

    private func endDrag() {
        let release = releaseDrag
        releaseDrag = nil
        try? release?()
    }

    /// Starts something that is not an input event, such as opening an app, under the same checks as a post.
    func start(run: Int, sink: any InputSink, _ body: () -> Void) throws {
        try lock.withLock {
            guard !closed, epoch == run, !speaking else { throw Rejection.superseded }
            try (sink as? any PreparedInputSink)?.checkListening()
            body()
        }
    }

    public func post(_ action: InputAction, run: Int, sink: any InputSink) throws {
        func prepared(_ input: InputAction) throws -> @Sendable () throws -> Void {
            if let device = sink as? any PreparedInputSink { return try device.prepare(input) }
            return { try sink.perform(input) }
        }
        let send = try prepared(action)
        var release: (@Sendable () throws -> Void)?
        switch action {
        case .dragDown(let point), .dragMove(let point): release = try prepared(.dragUp(point))
        default: break
        }
        try lock.withLock {
            guard !closed, epoch == run, !speaking else { throw Rejection.superseded }
            switch action {
            case .dragMove, .dragUp: guard releaseDrag != nil else { throw Rejection.superseded }
            default: guard releaseDrag == nil else { throw Rejection.inputFailed }
            }
            if case .dragUp = action { releaseDrag = nil }
            try send()
            releaseDrag = release
        }
    }
}

/// Everything the executor reads from the Mac. Unit tests replace it.
@MainActor public protocol LiveDesktop: AnyObject {
    func target(at point: CGPoint) -> LiveTarget
    func focus() -> LiveTarget
    /// Only the identity of the focused element, cheap enough to ask between pieces of typed text.
    func focusedElement() -> ElementRef?
    /// The focused field of this app could not be read: asks it to show its accessibility tree in the way VoiceOver does.
    /// True when it was asked just now, so its tree may be a moment away.
    func wakeAccessibility(pid: Int32) -> Bool
    func display() -> CGRect
    func frontApp() -> (pid: Int32, bundleID: String?)?
    func bundleID(pid: Int32) -> String?
    func windows() -> [WindowStamp]
    var secureInput: Bool { get }
    /// One of Open Voice Cursor's own windows has the keyboard, also while another app stays active.
    var ownsKeyboard: Bool { get }
    /// Text of this very field, to check what was typed. Nil when it cannot be read, is long, or is a password.
    func text(of field: ElementRef) -> String?
    /// Names of the running apps, the one in front first.
    func apps() -> [String]
    /// Throws a refusal when the app is missing, blocked or did not come to the front. `commit` runs the
    /// launch itself only while the command is still valid.
    func openApp(_ name: String, commit: (() -> Void) throws -> Void) async throws
    /// The status capsule, which steps aside for the model's own pointer commands. Nil when there is none.
    var capsule: LiveCapsule? { get }
}

public extension LiveDesktop {
    /// A desktop without accessibility trees to wake, such as a test's, has nothing to do here.
    func wakeAccessibility(pid: Int32) -> Bool { false }
    var capsule: LiveCapsule? { nil }
}

/// Open Voice Cursor's status capsule. Pictures leave it out, so the model plans clicks on whatever lies below it; when
/// one of them lands under it, the capsule moves out of the way instead of the click being refused.
@MainActor public protocol LiveCapsule: AnyObject {
    /// Its window number while it is on screen and may move.
    var windowID: Int? { get }
    /// Moves to the other end of the screen: from the top to the bottom, or back.
    func moveAside()
}

public enum Outcome: Equatable, Sendable {
    case executed(startedAt: Double, finishedAt: Double, changed: Double?)
    case refused(code: String, message: String, reason: Rejection, changed: Double?)

    var forModel: String {
        switch self {
        case .executed: return "sent"
        case .refused(_, let message, _, _): return "not done: \(message)"
        }
    }
    var ran: Bool { if case .executed = self { return true } else { return false } }
    var changed: Double? {
        switch self {
        case .executed(_, _, let changed), .refused(_, _, _, let changed): return changed
        }
    }
}

struct Refusal: Error {
    let code: String
    let message: String
    let reason: Rejection
    var changed: Double?
}

extension LiveCommand {
    var isPointer: Bool {
        switch self {
        case .click, .drag, .move, .hold, .release: return true
        default: return false
        }
    }
    var sendsInput: Bool {
        switch self {
        case .click, .drag, .scroll, .type, .key, .openApp, .move, .hold, .release: return true
        default: return false
        }
    }
    var isScroll: Bool { if case .scroll = self { return true } else { return false } }
    var usesKeyboard: Bool {
        switch self {
        case .type, .key: return true
        default: return false
        }
    }
}

/// What the executor needs from the brain for one command.
struct StepContext {
    let run: Int
    let turn: Int
    let frame: LiveFrame
    /// Windows at every layer when the turn started; the quick guard compares against these.
    let windows: [WindowStamp]
    /// The app in front and what had the keyboard when the model looked.
    var front: Int32?, focus: ElementRef?
    var recoveryApp: Int32? = nil
}

@MainActor final class Executor {
    let sink: any InputSink
    let gate: LiveGate
    let desktop: LiveDesktop
    let frames: LiveFrameSource
    /// Throws when the user stopped, took over, or a newer instruction arrived.
    var checkUser: () throws -> Void = {}
    var onGuard: (Double) -> Void = { _ in }
    var onFirstPost: ((Double) -> Void)?
    /// Real input the latest command sent, also when it was refused halfway.
    private(set) var posted: (first: Double, count: Int)?
    private(set) var lastPostAt: Double?
    private(set) var inputWindow: WindowStamp?
    /// The newest picture from before the latest command, when that is a left click.
    private(set) var beforeClick: LiveFrame?
    /// Accessibility could not say what is at the target of the latest command, or what has the keyboard. It runs all the same.
    private(set) var unreadable = false
    private let quick = QuickGuard()

    /// What already shows that the latest command worked, without another look at the screen.
    enum Evidence: Equatable {
        case none, confirmed
        /// A click into a text field proves nothing, and needs no proof of its own once text has arrived there.
        case focusing
        /// Text is confirmed when the same field holds it once more than before.
        case typed(String, in: ElementRef, before: Int)
    }
    private(set) var evidence = Evidence.none

    private static func occurrences(of text: String, in field: String) -> Int { field.components(separatedBy: text).count - 1 }

    /// An app takes typed text in a moment after it was posted.
    func confirm(_ evidence: Evidence) async -> Bool {
        guard case .typed(let text, let element, let before) = evidence else { return evidence == .confirmed }
        let deadline = nowMs() + 200
        while true {
            if let field = desktop.text(of: element), Self.occurrences(of: text, in: field) > before { return true }
            guard nowMs() < deadline, (try? await Task.sleep(nanoseconds: 20_000_000)) != nil else { return false }
        }
    }

    init(sink: any InputSink, gate: LiveGate, desktop: LiveDesktop, frames: LiveFrameSource) {
        (self.sink, self.gate, self.desktop, self.frames) = (sink, gate, desktop, frames)
    }

    func perform(_ step: Step, _ context: StepContext) async -> Outcome {
        (posted, beforeClick, evidence, unreadable) = (nil, nil, .none, false)
        (lastPostAt, inputWindow) = (nil, nil)
        do { return try await run(step, context) } catch let refusal as Refusal {
            return .refused(code: refusal.code, message: refusal.message, reason: refusal.reason, changed: refusal.changed)
        } catch let rejection as Rejection {
            return .refused(code: rejection.rawValue, message: rejection.text, reason: rejection, changed: nil)
        } catch {
            return .refused(code: "cancelled", message: "cancelled", reason: .cancelled, changed: nil)
        }
    }

    private func user() throws {
        try Task.checkCancellation()
        try checkUser()
    }

    private func run(_ step: Step, _ context: StepContext) async throws -> Outcome {
        try user()
        if step.command.usesKeyboard { try await finishOpening(context) }
        let frame = context.frame
        var points: [CGPoint] = []
        for (x, y) in step.coordinates {
            guard let point = frame.geometry.point(x, y) else {
                throw Refusal(code: "outside", message: "point is outside the image", reason: .outOfBounds)
            }
            points.append(point)
        }
        if !points.isEmpty, desktop.display() != frame.geometry.display {
            throw Refusal(code: "display_changed", message: "the display changed, use the new image", reason: .displayChanged)
        }
        if step.command.isPointer || step.command.isScroll { try await clearCapsule(from: points) }
        // While the button is held the dragged item moves with the pointer, so what is in front there says nothing.
        let holding = gate.isHolding
        switch step.command {
        case .move, .wait: break
        case .release: if !holding { throw Refusal(code: "not_held", message: "no mouse button is held", reason: .invalid) }
        default: if holding { throw Refusal(code: "held", message: "the mouse button is held; release it first", reason: .invalid) }
        }
        var changed: Double?
        if step.command.isPointer, !holding { changed = try guardPoint(step, context) }
        try await waitForFocus(step, turn: context.turn)
        if let pid = context.recoveryApp { try checkRecoveryApp(pid, display: frame.geometry.display) }
        let inspected = try inspect(step, points, turn: context.turn)
        let target = inspected.targets.first ?? LiveTarget()
        let fronts = inspected.fronts
        try user()
        // Without a picture of the screen nothing can be checked.
        if step.command.sendsInput, frames.latest == nil { throw Rejection.streamStalled }
        if step.command.usesKeyboard { try checkKeyboard(context, has: target.element) }
        // Something may have opened over the target since the last accessibility query: a menu, alert or popover.
        if !points.isEmpty, !holding {
            let now = desktop.windows()
            for (point, before) in zip(points, fronts) where WindowList.hit(at: point, in: now) != before {
                throw Refusal(code: "window_changed", message: "something new is in front of the target; look at the new image",
                              reason: .windowChanged)
            }
        }
        if let pid = context.recoveryApp, step.command.sendsInput {
            guard desktop.frontApp()?.pid == pid else { throw Rejection.focusChanged }
            // Require a readable target for the first post after a refusal. The fresh image and the normal
            // guards still decide whether that target matches the new plan.
            if !points.isEmpty || step.command.usesKeyboard {
                guard inspected.targets.count == max(1, points.count),
                      inspected.targets.allSatisfy({ $0.isKnown && $0.pid == pid && $0.isPassword != true }),
                      inspected.fronts.allSatisfy({ $0.top?.pid == pid && $0.front?.pid == pid })
                else { throw Rejection.unknownTarget }
            }
            if step.command.usesKeyboard, target.element != context.focus { throw Rejection.focusChanged }
        }
        let started = nowMs(), latest = frames.latest, windows = step.command.usesKeyboard ? desktop.windows() : []
        let front = desktop.frontApp()?.pid
        // What had the keyboard before a click, so typing can tell whether the click moved it.
        let before = step.command.isPointer ? desktop.focusedElement() : nil
        if case .click(_, _, .left) = step.command { beforeClick = frames.latest }
        var typed: Evidence?
        if case .type(let text) = step.command, !text.contains(where: { $0.isNewline || $0 == "\t" }), let element = target.element,
           let field = desktop.text(of: element) {
            typed = .typed(text, in: element, before: Self.occurrences(of: text, in: field))
        }
        if let app = inspected.app, app == front {
            let window = step.command.usesKeyboard ? WindowList.frontWindow(on: frame.geometry.display, in: windows)
                : inspected.fronts.first?.top
            if window?.pid == app { inputWindow = window }
        }
        try await inject(step.command, points, target: target, seen: expected(context).frame, run: context.run)
        if case .wait = step.command {} else { earlyWakes = 0 }
        if let typed { evidence = typed }
        noteKeyboard(step.command, context, sentTo: target.element, at: started, latest: latest, windows: windows, front: front)
        switch step.command {
        case .click(_, _, let kind):
            if kind == .left, target.isTextInput { evidence = .focusing }
            lastClick = Click(turn: context.turn, target: target, pid: inspected.app, focusBefore: before)
            recoveringClickFocus = false
        case .wait, .scroll, .move: break
        // Tab, Return and most shortcuts move the keyboard on purpose; the clicked field no longer says where text goes.
        case .key(let chord): if !LiveKeys.keepsFocus(chord) { lastClick = nil }
        case .type(let text): if text.contains(where: { $0.isNewline || $0 == "\t" }) { lastClick = nil }
        case .openApp: (lastClick, evidence) = (nil, .confirmed) // it returns only once the app is in front
        default: lastClick = nil
        }
        if lastClick == nil || step.command.usesKeyboard { recoveringClickFocus = false }
        return .executed(startedAt: started, finishedAt: nowMs(), changed: changed)
    }

    private struct Click {
        let turn: Int, target: LiveTarget, pid: Int32?, focusBefore: ElementRef?
        /// The keyboard had its time to follow this click. The next key does not wait again.
        var waited = false
    }

    /// The last click that ran, so typing that follows can be checked against the field it focused.
    private var lastClick: Click?

    @discardableResult
    func checkRecoveryApp(_ pid: Int32, display: CGRect) throws -> LiveTarget {
        guard desktop.display() == display else { throw Rejection.displayChanged }
        guard let front = desktop.frontApp(), front.pid == pid else { throw Rejection.focusChanged }
        if LiveHardLines.isBlocked(bundleID: front.bundleID) { throw Rejection.blockedApp }
        if desktop.ownsKeyboard { throw Rejection.ownWindow }
        let focus = desktop.focus()
        if desktop.secureInput || focus.isPassword == true { throw Rejection.secureField }
        if let owner = focus.pid, owner != pid { throw Rejection.focusChanged }
        return focus
    }

    /// A refusal is recoverable only before this command posts anything and within the app it saw.
    func recoveryApp(for step: Step, _ context: StepContext, code: String) -> Int32? {
        guard posted == nil, !gate.isHolding, let pid = context.front,
              (try? checkRecoveryApp(pid, display: context.frame.geometry.display)) != nil else { return nil }
        if step.command.usesKeyboard {
            guard ["stale", "window_changed", "focus_changed"].contains(code),
                  desktop.focus().isKnown, lastClick?.pid.map({ $0 == pid }) != false else { return nil }
            if lastClick?.turn == context.turn { recoveringClickFocus = true }
            return pid
        }
        guard code == "stale" || code == "window_changed", step.command.isPointer, !step.coordinates.isEmpty else { return nil }
        let plannedWindows = context.windows.filter { !$0.isOwn }, windows = desktop.windows()
        for (x, y) in step.coordinates {
            guard let point = context.frame.geometry.point(x, y) else { return nil }
            let seen = WindowList.hit(at: point, in: plannedWindows), current = WindowList.hit(at: point, in: windows)
            guard [seen, current].allSatisfy({ $0.top?.pid == pid && $0.front?.pid == pid && $0.top?.isOwn == false }) else { return nil }
            let target = desktop.target(at: point)
            guard target.isKnown, target.pid == pid, target.isPassword != true else { return nil }
        }
        return pid
    }

    /// A new task starts from whatever the user focused in the meantime.
    func forgetClick() { (lastClick, earlyWakes, keyboard, heldBack, recoveringClickFocus) = (nil, 0, nil, 0, false) }

    /// Where keys of one reply are meant to go: what the model saw, then what the reply's own commands made of it.
    /// Nil for what one of those commands may rightly have changed.
    private struct Keyboard {
        let turn: Int
        var front: Int32??, focus: ElementRef??
        /// The screen and windows the next key or wait is compared with.
        var frame: LiveFrame, windows: [WindowStamp]
        /// Set from an `open_app` that brought another app to the front to the first key after it: when that key may be
        /// sent. What changes until then is the app opening, as the model meant, so only the app in front is compared.
        var opening: Double?
        /// The reply has brought another app to the front, so points from the picture the model saw mean nothing any more.
        var hasSwitchedApp = false
    }
    private var keyboard: Keyboard?
    /// Keys in a row that were held back because much of the screen had changed. The brain gives up after a few: a screen
    /// that never rests is no reason to press one blindly.
    private(set) var heldBack = 0

    /// Much of the screen is different: another page, or a dialog over a good part of it.
    func hasChangedMuch(since frame: LiveFrame) -> Bool {
        (frames.latest?.changedCells(since: frame) ?? 0) >= Signature.columns * Signature.rows / 4
    }

    private func expected(_ context: StepContext) -> Keyboard {
        if let keyboard, keyboard.turn == context.turn { return keyboard }
        return Keyboard(turn: context.turn, front: .some(context.front), focus: .some(context.focus),
                        frame: context.frame, windows: context.windows)
    }

    /// The reply of `turn` has brought another app to the front and pressed no key since.
    func isOpeningApp(in turn: Int) -> Bool { keyboard?.turn == turn && keyboard?.opening != nil }

    /// The reply of `turn` has brought another app to the front.
    func hasSwitchedApp(in turn: Int) -> Bool { keyboard?.turn == turn && keyboard?.hasSwitchedApp == true }

    /// A wait after `open_app` ends early for the sake of the next picture. A key that follows needs no picture but an app
    /// that is ready, so it gets the rest of the time the model asked for.
    private func finishOpening(_ context: StepContext) async throws {
        while let ready = expected(context).opening, case let left = ready - nowMs(), left > 0 {
            try await Task.sleep(nanoseconds: UInt64(min(left, 20) * 1_000_000))
            try user()
        }
    }

    /// A click is checked against the pixels and the window at its point. A key has no point, so what counts is what would
    /// take it now, and that the screen is still the one it was planned on. Looked at once, right before it is sent.
    private func checkKeyboard(_ context: StepContext, has focus: ElementRef?) throws {
        let expected = expected(context)
        if let front = expected.front, desktop.frontApp()?.pid != front {
            throw Refusal(code: "front_app", message: "another app came to the front; look at the new image", reason: .focusChanged)
        }
        // Only a focus that could be read can have changed. Not being able to read it any more is a change too.
        if let planned = expected.focus, let seen = planned, focus != seen {
            throw Refusal(code: "focus_changed", message: "something else has the keyboard now; look at the new image", reason: .focusChanged)
        }
        if expected.opening != nil { return }
        // A small dialog may take the key although the same field is still said to have the keyboard. Windows of other apps
        // cannot: those come and go without meaning anything here.
        let seen = Set(expected.windows.map(\.id)), front = desktop.frontApp()?.pid
        if desktop.windows().contains(where: { $0.pid == front && !$0.isOwn && !seen.contains($0.id) }) {
            throw Refusal(code: "window_changed", message: "a new window opened; look at the new image", reason: .windowChanged)
        }
        if hasChangedMuch(since: expected.frame) {
            heldBack += 1
            throw Refusal(code: "stale", message: "much of the screen changed; look at the new image", reason: .staleTarget)
        }
    }

    /// What the next key of the reply may expect after `command`.
    /// `latest`, `windows` and `front`, the app in front, are from right before it was sent.
    private func noteKeyboard(_ command: LiveCommand, _ context: StepContext, sentTo focus: ElementRef?, at started: Double,
                              latest: LiveFrame?, windows: [WindowStamp], front: Int32?) {
        var next = expected(context)
        let stays: Bool
        switch command {
        case .wait(let ms):
            if wokeEarly, isOpeningApp(in: context.turn) { keyboard?.opening = started + Double(ms) }
            return
        case .scroll, .move: return
        case .key(let chord): stays = LiveKeys.keepsFocus(chord)
        case .type(let text): stays = !text.contains { $0.isNewline || $0 == "\t" }
        default: stays = false
        }
        if command.usesKeyboard { (heldBack, next.front) = (0, .some(desktop.frontApp()?.pid)) } else { next.front = nil }
        next.opening = nil
        if case .openApp = command, let opened = desktop.frontApp()?.pid, opened != front {
            // It returns only once the app is in front, and the keys that follow are meant for that app. An app that was in
            // front already has not opened: what changed in it since the picture is news to the model.
            (next.front, next.opening, next.hasSwitchedApp) = (.some(opened), started, true)
        } else if command.usesKeyboard, expected(context).opening != nil, let latest {
            // From here on a change is no longer the app opening.
            (next.frame, next.windows) = (latest, windows)
        }
        // What took this key takes the next one too, also after a click: anything else has come in between.
        next.focus = stays && focus != nil ? .some(focus) : nil
        keyboard = next
    }

    /// Why the keyboard is not where the last click should have put it. Nil when it is, or when no click says otherwise.
    /// A click on something that could not be read says nothing about where the keyboard should be.
    private func focusDoubt(_ step: Step, focus: LiveTarget, turn: Int) -> String? {
        guard let last = lastClick, last.target.isKnown, focus.isKnown, !focus.isRelated(to: last.target) else { return nil }
        let types: Bool
        if case .type = step.command { types = true } else { types = false }
        let edits = LiveKeys.edits(step.command)
        if last.target.isTextInput {
            return last.turn == turn || edits
                ? "keyboard focus is not on the field that was clicked; look at the new image and click the field again" : nil
        }
        if recoveringClickFocus, edits {
            return "the click did not verify the destination for text; select the intended field on the new image"
        }
        // A button or icon may open a field. In the same turn that counts only if the click visibly moved the
        // keyboard into a text field; in a later turn the model has seen the screen since the click.
        guard edits, last.turn == turn else { return nil }
        if focus.isTextInput || !types, focus.element != last.focusBefore { return nil }
        return "the click did not put the keyboard in a text field; look at the new image before typing"
    }

    // A fresh planning turn must not erase the requirement to see where a just-posted click moved focus.
    private var recoveringClickFocus = false

    /// Apps move keyboard focus a moment after the click is posted, so typing in the same turn waits briefly for it.
    private func waitForFocus(_ step: Step, turn: Int) async throws {
        guard step.command.usesKeyboard else { return }
        let released = nowMs() + 300
        while desktop.ownsKeyboard, nowMs() < released {
            try await Task.sleep(nanoseconds: 10_000_000)
            try user()
        }
        // Counted from here: an app is asked for its tree only once, so it must get the whole time to build it.
        let deadline = nowMs() + 300
        guard let last = lastClick, last.turn == turn else {
            // An app that hides its tree builds it a moment after being asked, so a password field in it is still recognized.
            guard LiveKeys.edits(step.command), !desktop.focus().isKnown, let front = desktop.frontApp(),
                  !LiveHardLines.isBlocked(bundleID: front.bundleID), desktop.wakeAccessibility(pid: front.pid) else { return }
            while nowMs() < deadline, !desktop.focus().isKnown {
                try await Task.sleep(nanoseconds: 10_000_000)
                try user()
            }
            return
        }
        guard !last.waited else { return }
        while nowMs() < deadline {
            let focus = desktop.focus()
            // The same here: it has the rest of this wait to build its tree.
            if !focus.isKnown, let pid = desktop.frontApp()?.pid { _ = desktop.wakeAccessibility(pid: pid) }
            // After a click on something unreadable, only a focus that moved shows that the click has arrived.
            if focus.isKnown, last.target.isKnown || focus.element != last.focusBefore,
               desktop.frontApp()?.pid == last.pid ?? focus.pid {
                if focusDoubt(step, focus: focus, turn: turn) == nil { return }
            }
            try await Task.sleep(nanoseconds: 10_000_000)
            try user()
        }
        lastClick?.waited = true
    }

    /// The capsule covers a point the model means to reach. Only the model's own commands come here, never the user's
    /// pointer. It moves away, and the command goes on once the window list no longer shows it there. If it is still
    /// there after half a second, the usual checks refuse the command.
    private func clearCapsule(from points: [CGPoint]) async throws {
        guard !points.isEmpty, let capsule = desktop.capsule, let id = capsule.windowID else { return }
        func covers() -> Bool {
            let windows = desktop.windows()
            return points.contains { point in windows.contains { $0.id == id && $0.bounds.contains(point) } }
        }
        guard covers() else { return }
        capsule.moveAside()
        let deadline = nowMs() + 500
        while covers(), nowMs() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
            try user()
        }
    }

    /// The quick stale check: newest frame in memory versus the one the model saw, plus the window under the point.
    private func guardPoint(_ step: Step, _ context: StepContext) throws -> Double {
        let started = nowMs()
        let now = desktop.windows()
        // The picture leaves out Open Voice Cursor's own windows, so the model saw what was below them.
        let seen = context.windows.filter { !$0.isOwn }
        var worst = 0.0
        for (x, y) in step.coordinates {
            guard let point = context.frame.geometry.point(x, y) else { continue }
            // Compares whatever is really in front, at any layer, and the normal window below it.
            let hit = WindowList.hit(at: point, in: now)
            if hit.top?.isOwn != true, hit != WindowList.hit(at: point, in: seen) {
                onGuard(nowMs() - started)
                throw Refusal(code: "window_changed", message: "another window is now at the target; look at the new image",
                              reason: .windowChanged)
            }
            let verdict = quick.check(seen: context.frame, latest: frames.latest, pixel: CGPoint(x: x, y: y),
                                      windowThen: WindowList.top(at: point, in: seen),
                                      windowNow: hit.top)
            switch verdict {
            case .clear(let fraction): worst = max(worst, fraction)
            case .stale(let fraction):
                onGuard(nowMs() - started)
                throw Refusal(code: "stale", message: "the screen changed at the target; look at the new image",
                              reason: .staleTarget, changed: fraction)
            case .windowChanged:
                onGuard(nowMs() - started)
                throw Refusal(code: "window_changed", message: "another window is now at the target; look at the new image",
                              reason: .windowChanged)
            case .ownWindow:
                onGuard(nowMs() - started)
                throw Refusal(code: "own_window", message: "Open Voice Cursor's own window is at the target", reason: .ownWindow)
            }
        }
        onGuard(nowMs() - started)
        return worst
    }

    private struct Inspection {
        /// One for each point, or what has the keyboard.
        var targets: [LiveTarget] = []
        var fronts: [WindowList.Hit] = []
        /// The app the command acts on: the owner of what is under the point, or the app with the keyboard.
        var app: Int32?
    }

    /// A normal window in front owns the click. Under a higher layer, which may be a panel or only a
    /// click-through overlay, Accessibility says what is really there.
    private static func app(at hit: WindowList.Hit, target: LiveTarget) -> Int32? {
        if let front = hit.front, front.layer == 0 { return front.pid }
        return target.pid ?? hit.top?.pid ?? hit.front?.pid
    }

    private static func refuse(_ code: String, _ message: String, _ reason: Rejection) -> Refusal {
        Refusal(code: code, message: message, reason: reason)
    }

    /// Hard lines first, then what is known about the target. One that cannot be read is no reason to refuse, so a password
    /// field in an app without Accessibility is caught only while secure input is on.
    private func inspect(_ step: Step, _ points: [CGPoint], turn: Int)
        throws -> Inspection {
        let own = getpid()
        switch step.command {
        case .click, .drag, .scroll, .move, .hold, .release:
            let windows = desktop.windows()
            for point in points {
                let window = WindowList.top(at: point, in: windows)
                if window?.isOwn == true { throw Self.refuse("own_window", "Open Voice Cursor's own window is at the target", .ownWindow) }
                if LiveHardLines.isBlocked(bundleID: window.flatMap { desktop.bundleID(pid: $0.pid) }) {
                    throw Self.refuse("blocked_app", "this app is off limits", .blockedApp)
                }
            }
            let targets = points.map(desktop.target(at:))
            // Taken after the accessibility queries, so anything that opens over the target later is caught before posting.
            let after = desktop.windows()
            let fronts = points.map { WindowList.hit(at: $0, in: after) }
            if fronts.contains(where: { $0.front?.isOwn == true || $0.top?.isOwn == true }) {
                throw Self.refuse("own_window", "Open Voice Cursor's own window is at the target", .ownWindow)
            }
            // A blocked app's floating panel counts too, also when Accessibility cannot read it.
            if fronts.contains(where: { $0.front.map { LiveHardLines.isBlocked(bundleID: desktop.bundleID(pid: $0.pid)) } == true }) {
                throw Self.refuse("blocked_app", "this app is off limits", .blockedApp)
            }
            for target in targets {
                if target.pid == own { throw Self.refuse("own_window", "Open Voice Cursor's own window is at the target", .ownWindow) }
                if let pid = target.pid, LiveHardLines.isBlocked(bundleID: desktop.bundleID(pid: pid)) {
                    throw Self.refuse("blocked_app", "this app is off limits", .blockedApp)
                }
                if target.isPassword == true, step.command.isPointer {
                    throw Self.refuse("password", "password entry is active; the user must do this", .secureField)
                }
            }
            unreadable = !targets.allSatisfy(\.isKnown)
            if case .scroll = step.command { return Inspection(targets: targets, fronts: fronts) }
            return Inspection(targets: targets, fronts: fronts, app: Self.app(at: fronts[0], target: targets[0]))
        case .type, .key:
            if case .key(let chord) = step.command, LiveHardLines.isBlocked(chord) {
                throw Self.refuse("blocked_key", "that shortcut is off limits", .blockedKey)
            }
            let front = desktop.frontApp()
            if LiveHardLines.isBlocked(bundleID: front?.bundleID) { throw Self.refuse("blocked_app", "this app is off limits", .blockedApp) }
            var focus = desktop.focus()
            if desktop.secureInput { focus.isPassword = true }
            if focus.isPassword == true {
                throw Self.refuse("password", "password entry is active; the user must do this", .secureField)
            }
            if focus.pid == own || front?.pid == own || desktop.ownsKeyboard {
                throw Self.refuse("own_window", "Open Voice Cursor has the keyboard; type into the target app", .ownWindow)
            }
            guard let front else { throw Self.refuse("unknown_target", "no app has the keyboard", .unknownTarget) }
            if let pid = focus.pid, pid != front.pid {
                throw Self.refuse("focus_changed", "keyboard focus is in another app; look at the new image", .focusChanged)
            }
            unreadable = !focus.isKnown
            // Typing right after a click must land in what that click focused, not some other field or app.
            if let pid = lastClick?.pid, pid != front.pid {
                throw Self.refuse("focus_changed", "another app has the keyboard since the click; look at the new image", .focusChanged)
            }
            if let message = focusDoubt(step, focus: focus, turn: turn) { throw Self.refuse("focus_changed", message, .focusChanged) }
            return Inspection(targets: [focus], app: front.pid)
        default:
            return Inspection()
        }
    }

    private func inject(_ command: LiveCommand, _ points: [CGPoint], target: LiveTarget, seen: LiveFrame, run: Int) async throws {
        switch command {
        case .wait(let ms): try await wait(ms, seen: seen)
        case .openApp(let name):
            if LiveHardLines.isBlocked(bundleID: name) {
                throw Refusal(code: "blocked_app", message: "this app is off limits", reason: .blockedApp)
            }
            try await desktop.openApp(name) {
                try gate.start(run: run, sink: sink, $0)
                notePost()
            }
            guard gate.isCurrent(run) else { throw Rejection.superseded }
        case .click(_, _, let kind):
            switch kind {
            case .left: try post(.click(points[0], count: 1), run: run)
            case .right: try post(.rightClick(points[0]), run: run)
            case .double:
                try post(.click(points[0], count: 1), run: run)
                try post(.click(points[0], count: 2), run: run)
            }
        case .drag:
            var last = points[0]
            try post(.dragDown(last), run: run)
            defer { gate.release(run: run) } // never leave the button held, even when stopped
            try await slide(from: last, to: points[1], run: run) { last = $0 }
            try post(.dragUp(last), run: run)
        case .hold:
            try post(.dragDown(points[0]), run: run)
            heldAt = points[0]
        case .move:
            guard gate.isHolding else { return try post(.move(points[0]), run: run) }
            try await slide(from: heldAt, to: points[0], run: run) { heldAt = $0 }
        case .release:
            try await slide(from: heldAt, to: points[0], run: run) { heldAt = $0 }
            try post(.dragUp(points[0]), run: run)
        case .scroll(_, _, let direction, let amount):
            try post(.scroll(points[0], lines: direction == .down ? amount : -amount), run: run)
        case .key(let chord): try post(.key(chord), run: run)
        case .type(let text): try await type(text, target: target, run: run)
        case .listApps, .inspect, .askUser, .note, .rewriteNotes, .answer, .done, .finish, .cancelCurrentTask: break // the brain's own
        }
    }

    private var heldAt = CGPoint.zero

    /// Apps follow a drag only when the pointer passes through the points between.
    private func slide(from start: CGPoint, to end: CGPoint, run: Int, _ at: (CGPoint) -> Void) async throws {
        guard start != end else { return }
        for step in 1...12 {
            try await Task.sleep(nanoseconds: 12_000_000)
            try user()
            let part = CGFloat(step) / 12
            let point = step == 12 ? end : CGPoint(x: start.x + (end.x - start.x) * part, y: start.y + (end.y - start.y) * part)
            try post(.dragMove(point), run: run)
            at(point)
        }
    }

    private func post(_ action: InputAction, run: Int) throws {
        try gate.post(action, run: run, sink: sink)
        notePost()
    }

    private func notePost() {
        let at = nowMs()
        lastPostAt = at
        if let posted {
            self.posted = (posted.first, posted.count + 1)
        } else {
            posted = (at, 1)
            onFirstPost?(at)
        }
    }

    /// True when the last wait ended because the screen changed. Whatever the model planned after it assumed the
    /// full wait and the old screen, so the brain must drop that and look again.
    private(set) var wokeEarly = false
    private var earlyWakes = 0

    /// Waits for the screen to differ from `seen`, the one the model saw or the first key after `open_app` found, at most
    /// `ms`. A screen that never rests must not use up every turn: after two early ends without another action in between,
    /// one wait runs its full length.
    private func wait(_ ms: Int, seen: LiveFrame) async throws {
        wokeEarly = false
        let deadline = nowMs() + Double(ms)
        var checked = seen.id
        while true {
            try user()
            if earlyWakes < 2, let latest = frames.latest, latest.id != checked {
                checked = latest.id
                if latest.differsMaterially(from: seen) {
                    earlyWakes += 1
                    wokeEarly = true
                    return
                }
            }
            let left = deadline - nowMs()
            guard left > 0 else { break }
            try await Task.sleep(nanoseconds: UInt64(min(left, 20) * 1_000_000))
        }
        earlyWakes = 0
    }

    private func type(_ text: String, target: LiveTarget, run: Int) async throws {
        let app = desktop.frontApp()?.pid, pieces = Self.pieces(of: text)
        var field = target.element, typed = 0
        do {
            for (index, piece) in pieces.enumerated() {
                try user()
                guard desktop.frontApp()?.pid == app else {
                    throw Refusal(code: "front_app", message: "another app came to the front while typing", reason: .focusChanged)
                }
                if desktop.ownsKeyboard {
                    throw Refusal(code: "own_window", message: "Open Voice Cursor has the keyboard; type into the target app", reason: .ownWindow)
                }
                if desktop.secureInput {
                    throw Refusal(code: "password", message: "password entry is active; the user must do this", reason: .secureField)
                }
                // The rest of the text must not follow the keyboard into another field of the same app.
                if target.isKnown {
                    let now = desktop.focusedElement()
                    if let field, field != now {
                        throw Refusal(code: "focus_changed", message: "keyboard focus moved while typing; look at the new image",
                                      reason: .focusChanged)
                    }
                    field = now
                }
                let action: InputAction = piece == "\n" ? .key(KeyChord("return")!) : piece == "\t" ? .key(KeyChord("tab")!) : .text(piece)
                try post(action, run: run)
                // Return and Tab may move to another field on purpose.
                if piece == "\n" || piece == "\t" { field = nil }
                typed += piece.count
                // Nothing left to send: words that arrive now must not make finished typing look undone.
                if index < pieces.count - 1 { try await Task.sleep(nanoseconds: 4_000_000) }
            }
        } catch {
            guard typed > 0 else { throw error }
            // The model must know what is already in the field, or it types it twice.
            let refusal = error as? Refusal, rejection = error as? Rejection
            throw Refusal(code: refusal?.code ?? rejection?.rawValue ?? "cancelled",
                          message: "only the first \(typed) of \(text.count) characters were typed: "
                            + (refusal?.message ?? rejection?.text ?? "interrupted"),
                          reason: refusal?.reason ?? rejection ?? .cancelled)
        }
    }

    /// Input events carry at most 8 characters and 20 UTF-16 units. Never splits a character;
    /// line breaks and tabs stand alone as real keys.
    nonisolated static func pieces(of text: String) -> [String] {
        var pieces: [String] = [], current = ""
        for character in text {
            let single = character.isNewline ? "\n" : character == "\t" ? "\t" : nil
            if single != nil || current.count == 8 || current.utf16.count + character.utf16.count > 20 {
                if !current.isEmpty { pieces.append(current) }
                current = ""
            }
            if let single { pieces.append(single) } else if !character.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0)
            }) { current.append(character) }
        }
        return current.isEmpty ? pieces : pieces + [current]
    }
}

/// The real Mac behind `LiveDesktop`.
@MainActor public final class SystemDesktop: LiveDesktop {
    public private(set) weak var capsule: LiveCapsule?

    public init(capsule: LiveCapsule? = nil) { self.capsule = capsule }

    public func target(at point: CGPoint) -> LiveTarget { LiveAccessibility.target(at: point) }
    public func focus() -> LiveTarget { LiveAccessibility.focus() }
    public func focusedElement() -> ElementRef? { LiveAccessibility.focusedElement() }
    public func wakeAccessibility(pid: Int32) -> Bool { LiveAccessibility.voiceOver.expose(pid) }
    public func display() -> CGRect { CGDisplayBounds(CGMainDisplayID()) }
    public func frontApp() -> (pid: Int32, bundleID: String?)? {
        NSWorkspace.shared.frontmostApplication.map { ($0.processIdentifier, $0.bundleIdentifier) }
    }
    public func bundleID(pid: Int32) -> String? { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier }
    /// Every window in its real front-to-back order, so Open Voice Cursor's own windows block a click only where they are
    /// in front. Click-through ones, such as tooltips, never receive a click and are left out.
    public func windows() -> [WindowStamp] {
        let clickThrough = (NSApp?.windows ?? []).filter(\.ignoresMouseEvents).map(\.windowNumber)
        return WindowList.clickable(WindowList.snapshot(), clickThrough: Set(clickThrough))
    }

    public var secureInput: Bool { IsSecureEventInputEnabled() }
    public var ownsKeyboard: Bool { (NSApp?.windows ?? []).contains { $0.isVisible && $0.isKeyWindow } }

    public func text(of field: ElementRef) -> String? { secureInput ? nil : LiveAccessibility.text(of: field) }
    public func apps() -> [String] {
        let front = NSWorkspace.shared.frontmostApplication
        let names = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0 != front }.compactMap(\.localizedName)
        return (front?.localizedName).map { [$0] + names } ?? names
    }

    public func openApp(_ name: String, commit: (() -> Void) throws -> Void) async throws {
        guard let url = Self.findApp(name) else {
            throw Refusal(code: "no_app", message: "no app named \(name.prefix(40))", reason: .unknownTarget)
        }
        if LiveHardLines.isBlocked(bundleID: Bundle(url: url)?.bundleIdentifier) {
            throw Refusal(code: "blocked_app", message: "this app is off limits", reason: .blockedApp)
        }
        let (results, result) = AsyncStream<Bool>.makeStream()
        try commit {
            NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, error in
                result.yield(error == nil)
                result.finish()
            }
        }
        for await opened in results where !opened {
            throw Refusal(code: "open_failed", message: "could not open \(name.prefix(40))", reason: .inputFailed)
        }
        try Task.checkCancellation()
        // The next command usually types, and until the switch is complete another app still has the keyboard.
        let identifier = Bundle(url: url)?.bundleIdentifier
        func isInFront() -> Bool {
            guard let front = NSWorkspace.shared.frontmostApplication else { return false }
            return front.bundleURL?.standardizedFileURL == url.standardizedFileURL
                || (identifier != nil && front.bundleIdentifier == identifier)
        }
        for _ in 0..<150 where !isInFront() { try await Task.sleep(nanoseconds: 10_000_000) }
        guard isInFront() else {
            throw Refusal(code: "not_in_front", message: "\(name.prefix(40)) did not come to the front yet; look at the new image",
                          reason: .focusChanged)
        }
    }

    static func findApp(_ name: String) -> URL? {
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.activationPolicy == .regular && $0.localizedName?.lowercased() == wanted }) { return running.bundleURL }
        let files = FileManager.default
        for folder in ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                       NSHomeDirectory() + "/Applications", "/System/Library/CoreServices"] {
            for file in (try? files.contentsOfDirectory(atPath: folder)) ?? [] where file.hasSuffix(".app") {
                let path = folder + "/" + file
                let names = [String(file.dropLast(4)), files.displayName(atPath: path)]
                    .map { $0.lowercased().replacingOccurrences(of: ".app", with: "") }
                if names.contains(wanted) { return URL(fileURLWithPath: path) }
            }
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: name)
    }
}
