import Foundation
import Providers
import SkySteerCore

public typealias LiveReader = @Sendable (URLRequest, LiveRunLog?, @escaping @Sendable () -> Void, (String) -> Void) async throws -> Void

/// A press of Send: when it happened, and how long focus and the first picture took after it.
public struct Sent: Sendable {
    public let at: Double, waitMs: Double, focusReady: Bool
    public init(at: Double, waitMs: Double, focusReady: Bool) { (self.at, self.waitMs, self.focusReady) = (at, waitMs, focusReady) }
}

/// Streams /v1/responses and runs each line the moment its newline arrives, without waiting for a new frame.
/// A request cannot take in anything new once it is sent, so new words or the user starting to speak cancel the stream
/// and start another with the latest frame and the results so far. A changed screen does not: each command is checked
/// right before it is sent, and one that no longer fits drops the rest of the reply.
/// Every post goes through `gate`; stop, takeover, speech and new words advance it, which voids older posts.
@MainActor public final class LiveBrain {
    struct Words {
        let utterance: Int, text: String
        let at: Double
        var sent: Sent?
        /// The user's Continue, which brings no words.
        var isContinue: Bool { text.isEmpty }
    }

    /// Filled in by the reader before it ends the stream.
    private final class ReplyBox: @unchecked Sendable {
        private let lock = NSLock()
        private var reply: LiveSocket.Chain?, fallback = false
        var chain: LiveSocket.Chain? { get { lock.withLock { reply } } set { lock.withLock { reply = newValue } } }
        var fellBack: Bool { get { lock.withLock { fallback } } set { lock.withLock { fallback = newValue } } }
    }

    /// Collects every raw line delivered by the reader for one turn when recording is active.
    private final class ReceivedReply: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        private var complete = false
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        func finish() { lock.withLock { complete = true } }
        func snapshot() -> (lines: [String], complete: Bool) { lock.withLock { (lines, complete) } }
    }

    private enum Piece { case first(Double), line(String, Double) }

    /// Replies in a row that held no command before the task stops as unusable.
    static let maxEmptyReplies = 3
    /// Switches to another app in a row, with nothing done in between, before the model is told so.
    static let maxIdleSwitches = 4
    /// How long the end of a reply may still take once the rest of it is dropped, in ms. Only on the WebSocket, whose reply
    /// the next request can go on from.
    static let replyTail = 150.0
    /// Refusals that mean the user spoke, stopped or took over, not that the plan failed.
    private static let interruptions: Set<String> = ["superseded", "speaking", "stopped", "cancelled"]

    public let gate: LiveGate
    public let options: LiveOptions
    private let key: String
    private let frames: LiveFrameSource
    private let desktop: LiveDesktop
    private let executor: Executor
    private let log: LiveRunLog?
    /// What the user turned on for review. Holds task content, so never the trace.
    private let recorder: SessionRecorder?
    /// The same log, marked with the open task, and with its latest request.
    private var taskLog: LiveRunLog?, requestLog: LiveRunLog?
    private var taskCount = 0, taskEnded = true
    /// The first utterance already recorded on `task_started`, and the last question asked of the user.
    private var taskStartUtterance: Int?, askedQuestion: String?
    private let onEvent: (LabEvent) -> Void
    private let reader: LiveReader
    /// The session's lasting connection. Nil means HTTPS for every request.
    private let socket: LiveSocket?
    /// What the next request may go on from instead of carrying the whole context.
    private var chain: LiveSocket.Chain?
    /// The socket could not serve this task, so the rest of it stays on HTTPS.
    private var socketFailed = false

    private var history: [[String: Any]] = []
    private var pending: [Words] = []
    private struct IncrementalWord {
        let text: String
        let sequence: Int
        let at: Double
    }
    private struct IncrementalStream {
        let session: IncrementalSession
        var queued: [IncrementalWord] = []
        var completed: [String] = []
        var preparationFollowUp: (@MainActor () -> ContinuousVoiceInput.PreparationCandidate?)?
        var preparationAllowed: (@Sendable () -> Bool)?
        var preparationPID: Int32?
        var preparationReady = false
        /// The superseded run's outcomes belong only to its queued correction.
        var correction: Ledger?
    }
    private var incremental: IncrementalStream?
    private var incrementalActive: (session: IncrementalSession, run: Int, sequence: Int)?
    private var incrementalSequence = 0
    /// Observation only. The hook runs on MainActor and carries no task content.
    package var onIncrementalTiming: ((IncrementalTiming) -> Void)?
    private var planPreparation: PlanPreparation?
    private let wake = AsyncStream<Void>.makeStream()
    private var taskOpen = false, stopRequested = false, speaking = false
    /// The ticket of the newest words taken in. A stop from before it is about something older.
    private var heardAt = 0
    private var streaming = false, turnCount = 0, emptyReplies = 0
    private var readerTask: Task<Void, Never>?, running: Task<Outcome, Never>?, loop: Task<Void, Never>?
    private var utterance = 0
    private var ended: Set<Int> = []
    private var lastGuardMs: Double?
    /// Whether the open task has done anything, and why its last action was refused. A task whose every
    /// action was refused is not done, whatever the model says.
    private var acted = false, refusal: Rejection?
    /// Real input went out since the task opened, whichever of its instructions it was for.
    private var posted = false
    /// What the open task was asked and has done.
    private var ledger = Ledger()
    /// Commands sent since the newest picture the model has seen, with what already shows that they worked.
    private var unseen: [(id: Int, evidence: Executor.Evidence)] = []
    /// The model said done and now only looks whether it is. Nothing is sent to the Mac meanwhile: one more press of a
    /// button to be sure would already be a second message. New words or the user's Continue end it.
    private var verifying = false, looks = 0
    /// Times the model wrote `finish stuck` and was sent back to try another way, and the effort the rest of the task
    /// asks for: one step above the session's for each time, never above what the model takes.
    private var pushbacks = 0, effort = ""
    /// When the last real input ended. Only a picture known to be newer can show what it did.
    private var lastInputAt: Double?
    /// A task that ended before it was finished, kept so that it can go on with what it has already done. It stays the
    /// truth until a request has used it, also when newer words have opened a task that is still waiting to begin.
    private var interrupted: (ledger: Ledger, reason: String)?
    /// The part of the screen the model asked to see closely, for the next request.
    private var closeUp: CGRect?
    /// The picture a turn ended on with a scroll, to tell the model when the next one shows the same.
    private var scrolledFrom: LiveFrame?
    /// The last turn kept or rewrote a note.
    private var wroteNote = false
    private var earlierScreens = EarlierScreens()
    /// Turns in a row that did nothing but bring another app to the front.
    private var idleSwitches = 0
    /// The run the open task reports under. Changes with every instruction or correction.
    public private(set) var run = 0

    public init(options: LiveOptions, key: String, frames: LiveFrameSource, desktop: LiveDesktop, sink: any InputSink,
                gate: LiveGate = LiveGate(), log: LiveRunLog?, onEvent: @escaping (LabEvent) -> Void, reader: LiveReader? = nil,
                connect: (@Sendable () throws -> any ResponsesChannel)? = nil, recorder: SessionRecorder? = nil) {
        (self.options, self.key, self.frames, self.desktop, self.gate, self.log, self.onEvent)
            = (options, key, frames, desktop, gate, log, onEvent)
        self.recorder = recorder
        socket = options.provider.usesWebSocket ? connect.map { LiveSocket(log: log, connect: $0) } : nil
        let provider = options.provider
        let defaultSession = LiveAPI.session(for: provider)
        self.reader = reader ?? { request, log, first, line in
            switch provider.wireFormat {
            case .responses:
                try await LiveAPI.read(request, log: log, session: defaultSession, onFirst: first, onLine: line)
            case .chatCompletions:
                try await LiveAPI.readChat(request, localAddress: provider.destinationAddress, log: log,
                                           session: defaultSession, onFirst: first, onLine: line)
            }
        }
        executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: frames)
        executor.checkUser = { [weak self] in
            guard let self else { throw CancellationError() }
            if self.stopRequested { throw Refusal(code: "stopped", message: "the user stopped", reason: .cancelled) }
            if self.speaking { throw Refusal(code: "speaking", message: "the user started speaking", reason: .superseded) }
        }
        executor.onGuard = { [weak self] ms in self?.lastGuardMs = ms }
        executor.onFirstPost = { [weak self] at in
            guard let self, let active = self.incrementalActive else { return }
            self.markIncremental(.inputHandoff, sequence: active.sequence, at: at)
        }
    }

    public var isTaskOpen: Bool { taskOpen }
    /// Whether there is unfinished work to go on with.
    public var canContinue: Bool { !taskOpen && interrupted != nil }

    public func start() {
        guard loop == nil else { return }
        log?.write("session_started", ["build": BuildInfo.revision])
        socket?.open()
        loop = Task { [weak self] in await self?.runLoop() }
    }

    // MARK: Input

    /// The user is about to give a task. Connects again if the connection is gone, so that Send does not wait for the
    /// handshake. Sends nothing and touches no task.
    public func openConnection() { socket?.open() }

    /// Call after Execute has started and before starting classification. Capture `gate.ticket` when arming the
    /// stream and retain only the returned token. A paused task still needs a deliberate Continue or replacement.
    package func beginIncremental(from ticket: Int) -> IncrementalSession? {
        do { try (executor.sink as? any PreparedInputSink)?.checkListening() } catch { return nil }
        guard loop != nil, !taskOpen, interrupted == nil, incremental == nil,
              let session = gate.beginIncremental(from: ticket) else { return nil }
        incremental = IncrementalStream(session: session)
        return session
    }

    package func canRecoverIdleSpeech(session: IncrementalSession) -> Bool {
        guard incremental?.session == session, gate.isCurrent(session), !taskOpen, !gate.isWorking,
              !gate.isSpeaking, pending.isEmpty, incremental?.queued.isEmpty == true, incremental?.correction == nil,
              interrupted == nil else { return false }
        do { try (executor.sink as? any PreparedInputSink)?.checkListening() } catch { return false }
        return true
    }

    /// Deliver ordered semantic events on MainActor. False means the event was rejected. Never retry with a fresh
    /// token. A bridge can revoke synchronously through LiveGate, then deliver stopTask with the returned ticket.
    /// Ordinary speech holds replace this stream, even for noise. Opt-in audio must deliver only semantic events here.
    @discardableResult
    package func receiveIncremental(_ event: IncrementalInstruction, session: IncrementalSession,
                                    offsets: Range<Int>? = nil) -> Bool {
        guard incremental?.session == session, gate.isCurrent(session) else { return false }
        let text: String
        switch event {
        case .append(let instruction):
            guard !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            if !taskOpen, incremental?.queued.isEmpty == true, interrupted == nil, incremental?.preparationAllowed?() == true {
                planPreparation?.authorize(sequence: incrementalSequence + 1, text: instruction, offsets: offsets, ticket: gate.ticket)
            }
            text = instruction
        case .correct(let instruction):
            guard !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  gate.advanceIncremental(session, accept: false) != nil else { return false }
            planPreparation?.invalidate()
            incremental?.queued.removeAll()
            if taskOpen, !taskEnded {
                // The old command may still be reporting a partial post. Let it update the ledger before reuse.
                pending.removeAll()
                incremental?.correction = ledger
                interrupted = nil
                stopRequested = true
                replan("words")
                running?.cancel()
                end(run, LabEvent(.stopped, run: run, reason: .superseded))
            }
            text = instruction
        case .cancel:
            guard let ticket = gate.revokeIncremental(session) else { return false }
            stopTask(.cancelledByUser, advance: false, ticket: ticket)
            return true
        }
        incrementalSequence += 1
        let word = IncrementalWord(text: text, sequence: incrementalSequence, at: nowMs())
        incremental?.queued.append(word)
        markIncremental(.accepted, sequence: word.sequence, at: word.at)
        if !taskOpen, startNextIncremental() { wake.continuation.yield() }
        return true
    }

    /// Configure before starting Execute. Only an explicitly armed Talk can use the independent connection.
    package func enablePlanPreparation(connect: @escaping @Sendable () throws -> any ResponsesChannel,
                                       prewarm: Bool = false,
                                       observe: @escaping @MainActor (PlanPreparationEvent) -> Void = { _ in },
                                       diagnose: (@MainActor (PlanPreparationDiagnostic) -> Void)? = nil) {
        guard loop == nil, options.provider == .openAI, socket != nil, planPreparation == nil else { return }
        planPreparation = PlanPreparation(connect: connect, prewarm: prewarm, observe: observe, diagnose: diagnose)
    }

    @discardableResult
    package func armPlanPreparation(session: IncrementalSession, allowed: @escaping @Sendable () -> Bool = { true }) -> Bool {
        guard let planPreparation, incremental?.session == session, gate.isCurrent(session),
              let generation = preparationRecordingGeneration, allowed() else { return false }
        let gate = gate, recorder = recorder
        let current: @Sendable () -> Bool = {
            gate.isCurrent(session) && allowed() && (recorder == nil || recorder?.preparationGeneration == generation)
        }
        incremental?.preparationAllowed = current
        planPreparation.beginSession(allowed: current)
        return true
    }

    @discardableResult
    package func disarmPlanPreparation(session: IncrementalSession, ifRevoked: Bool = false) -> Bool {
        guard incremental?.session == session, let allowed = incremental?.preparationAllowed,
              !ifRevoked || !allowed() else { return false }
        incremental?.preparationAllowed = nil
        incremental?.preparationFollowUp = nil
        planPreparation?.endSession()
        return true
    }

    package func setPreparationFollowUp(session: IncrementalSession,
                                        read: @escaping @MainActor () -> ContinuousVoiceInput.PreparationCandidate?) {
        guard incremental?.session == session, incremental?.preparationAllowed?() == true else { return }
        incremental?.preparationFollowUp = read
    }

    private func prepareFollowUp() {
        guard let stream = incremental, stream.preparationReady else { return }
        incremental?.preparationReady = false
        guard let pid = stream.preparationPID,
              pid == desktop.frontApp()?.pid, canPrepare(session: stream.session),
              let candidate = stream.preparationFollowUp?() else { return }
        offerPlanPreparation(candidate, session: stream.session)
    }

    package func offerPlanPreparation(_ candidate: ContinuousVoiceInput.PreparationCandidate?, session: IncrementalSession) {
        guard let planPreparation, incremental?.session == session, gate.isCurrent(session) else { return }
        guard let candidate, canPrepare(session: session), let allowed = incremental?.preparationAllowed else {
            return planPreparation.clearCandidates()
        }
        let ticket = gate.ticket, gate = gate
        planPreparation.offer(candidate, snapshot: { [weak self] candidate in
            guard let self, self.canPrepare(session: session), gate.isCurrent(ticket),
                  let frame = self.frames.latest, let scene = self.preparationScene(frame),
                  let recordingGeneration = self.preparationRecordingGeneration else { return nil }
            guard let message = self.preparationMessage(candidate.text, frame: frame, scene: scene),
                  message.count <= 768 * 1024 else { return nil }
            return (candidate, scene, frame.jpeg, message, recordingGeneration, ticket)
        }, validate: { [weak self] snapshot in
            guard let self, self.canPrepare(session: session), gate.isCurrent(ticket),
                  self.preparationRecordingGeneration == snapshot.recordingGeneration,
                  let frame = self.frames.latest, frame.jpeg == snapshot.jpeg,
                  self.preparationScene(frame) == snapshot.scene else { return false }
            return true
        }, current: {
            gate.isCurrent(ticket) && allowed()
        })
    }

    private var preparationRecordingGeneration: Int? {
        guard let recorder else { return 0 }
        return recorder.preparationGeneration
    }

    private func preparationMessage(_ text: String, frame: LiveFrame, scene: PreparationScene) -> Data? {
        let context = incrementalHistory() + [["role": "user", "content": "Instruction: " + text]]
        var request = LiveRequest(options: options, history: context, frame: frame, chain: nil)
        request.focus = Self.requestFocus(app: scene.app, focus: scene.focus.element)
        return try? request.message(chain: nil, lane: PlanPreparation.lane, sorted: true)
    }

    private func canPrepare(session: IncrementalSession) -> Bool {
        incremental?.session == session && gate.isCurrent(session) && incremental?.queued.isEmpty == true
            && incremental?.correction == nil && !taskOpen && !stopRequested && !gate.isWorking && !gate.isSpeaking
            && pending.isEmpty && interrupted == nil && incremental?.preparationAllowed?() == true
    }

    private func preparationScene(_ frame: LiveFrame) -> PreparationScene? {
        let checked = max(frames.checkedAt, frame.capturedAt)
        guard nowMs() - checked <= 250, lastInputAt.map({ checked >= $0 + options.settle }) ?? true,
              frame.geometry.display == desktop.display(),
              !frame.jpeg.isEmpty, !desktop.secureInput, !desktop.ownsKeyboard,
              let sink = executor.sink as? any PreparedInputSink,
              let front = desktop.frontApp(), let app = front.bundleID, !LiveHardLines.isBlocked(bundleID: app)
        else { return nil }
        do { try sink.checkListening() } catch { return nil }
        let focus = desktop.focus()
        let windows = desktop.windows()
        guard focus.element?.pid == front.pid, focus.isPassword != true, !desktop.secureInput,
              windows.first(where: { !$0.isOwn && $0.layer == 0 && $0.bounds.intersects(frame.geometry.display) })?.pid == front.pid,
              !windows.contains(where: { $0.bounds.intersects(frame.geometry.display) && LiveHardLines.isBlocked(bundleID: desktop.bundleID(pid: $0.pid)) })
        else { return nil }
        // LiveScreen excludes this app. Moving the capsule leaves the captured scene unchanged.
        // The executor still checks all real windows before posting a command.
        return PreparationScene(pid: front.pid, app: app, focus: focus, windows: windows.filter { !$0.isOwn }, geometry: frame.geometry)
    }

    private func markIncremental(_ stage: IncrementalTiming.Stage, sequence: Int, at: Double) {
        let name: String
        switch stage {
        case .accepted: name = "incremental_accepted"
        case .plannerRequest: name = "incremental_request"
        case .inputHandoff: name = "incremental_posted"
        }
        (stage == .accepted ? log : taskLog ?? log)?.write(name, at: at, ["sequence": sequence])
        onIncrementalTiming?(IncrementalTiming(stage: stage, sequence: sequence, at: at))
    }

    private func startNextIncremental() -> Bool {
        guard let stream = incremental else { return false }
        guard let word = stream.queued.first,
              let ticket = gate.advanceIncremental(stream.session, accept: true) else { return false }
        incremental?.queued.removeFirst()
        if let correction = stream.correction, !correction.instructions.isEmpty {
            interrupted = (correction, "The user corrected this instruction. Follow the correction.")
        }
        incremental?.correction = nil
        if incremental?.preparationFollowUp != nil {
            incremental?.preparationReady = false
            incremental?.preparationPID = desktop.frontApp()?.pid
        }
        incrementalActive = (stream.session, ticket, word.sequence)
        (run, heardAt, speaking) = (ticket, ticket, false)
        pending = [Words(utterance: ticket, text: word.text, at: word.at)]
        openTask()
        emit(LabEvent(.instruction, run: ticket, note: word.text))
        return true
    }

    /// A regular input path has already moved the gate and can now replace queued or running semantic input.
    private func replaceIncremental(_ reason: Rejection = .superseded) {
        guard let stream = incremental else { return }
        planPreparation?.endSession()
        if (incrementalActive != nil && !taskEnded) || stream.correction != nil {
            stopTask(reason, advance: false)
        } else {
            incremental = nil
        }
    }

    /// Typed text, or a voice transcript that is already final.
    public func submit(_ text: String) {
        hear(text: text)
    }

    /// The user gives control back. The task goes on from a new picture and from what it has really done; nothing that was
    /// queued before is sent, and the instruction is not given again as if it were new. What was said during the pause is
    /// void too, whether its transcript arrives later or is already waiting here. Typed words are not: sending them has
    /// taken the task up again.
    public func continueTask() {
        if let session = incremental?.session {
            gate.revokeIncremental(session)
            replaceIncremental(.cancelled)
        }
        if interrupted == nil, !taskOpen, !gate.isWorking {
            return onEvent(LabEvent(.stopped, run: gate.ticket, reason: .noInstruction, note: Rejection.noInstruction.text))
        }
        guard interrupted != nil, !pending.contains(where: { $0.sent != nil || $0.isContinue }),
              let ticket = gate.replaceSpeech(held: false) else { return }
        log?.write("task_continued")
        (run, heardAt, speaking, emptyReplies) = (ticket, ticket, false, 0)
        pending = [Words(utterance: ticket, text: "", at: nowMs())]
        emit(LabEvent(.preparing, run: run))
        // An open task has used none of this yet: it is the old one winding up, which starts this by itself, or one that
        // speech has opened, which takes this up instead.
        if !taskOpen {
            openTask()
            wake.continuation.yield()
        }
    }

    /// Words that start a task or correct the open one: typed, or a whole spoken sentence. `ticket` is a gate ticket the
    /// caller already took; when the gate has moved past it, something newer happened and the words are dropped.
    public func hear(text raw: String, ticket: Int? = nil, sent: Sent? = nil) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let ticket = ticket ?? gate.advance()
        guard gate.accept(ticket) else { return }
        replaceIncremental()
        let words = Words(utterance: ticket, text: text, at: nowMs(), sent: sent)
        log?.write("text_submitted", at: words.at, ["utterance": ticket])
        speaking = false
        pending.append(words)
        if taskOpen && !stopRequested {
            replan("words")
            running?.cancel()
        }
        (run, heardAt) = (ticket, ticket)
        emptyReplies = 0
        emit(LabEvent(.instruction, run: run, note: text))
        if !taskOpen {
            openTask()
            wake.continuation.yield()
        }
    }

    /// The end of a sentence that a newer sentence has already interrupted. It becomes part of what the user
    /// asked for, but nothing runs until the newer words arrive.
    public func hearEarlier(text raw: String, ticket: Int, sent: Sent? = nil) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if gate.isDiscarded(ticket) { return logDropped(sent, .superseded) }
        // What interrupted it had no words and is over, so no others will start these.
        if let next = gate.ticketForEarlierWords() { return hear(text: text, ticket: next, sent: sent) }
        log?.write("text_submitted", ["utterance": ticket])
        heardAt = max(heardAt, ticket)
        pending.append(Words(utterance: ticket, text: text, at: nowMs(), sent: sent))
        if !taskOpen {
            openTask()
            wake.continuation.yield()
        }
    }

    /// True while a spoken sentence has begun and its end has not been delivered.
    public var isAwaitingSpeech: Bool { speaking || gate.isSpeaking }

    /// The user started typing over whatever was said or running. Old posts and spoken words that no request
    /// has used yet are void from here on; the returned ticket belongs to the typed words.
    public func holdForTyping() -> Int {
        guard let ticket = gate.replaceSpeech(held: true) else { return gate.ticket }
        socket?.open()
        pending = []
        holdForSpeech(ticket: ticket)
        return ticket
    }

    /// Waits until the keyboard is back with the user's app and the newest picture shows it, at most `FocusReturn.limit`.
    /// False when that could not be confirmed in time. Ends early when anything newer has happened since `ticket`.
    public func waitForFocus(sentAt: Double, ticket: Int) async -> Bool {
        var focus = FocusReturn(sentAt: sentAt)
        while gate.isCurrent(ticket) {
            let held = desktop.ownsKeyboard || desktop.frontApp().map { $0.pid == getpid() } ?? true
            switch focus.check(now: nowMs(), held: held, checkedAt: frames.checkedAt) {
            case .confirmed: return true
            case .timedOut: return false
            case .wait: try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        return false
    }

    /// Words that were refused because the user stopped or took over first. Says so instead of staying silent.
    public func reportDropped(_ reason: Rejection, sent: Sent? = nil) {
        logDropped(sent, reason)
        guard !taskOpen else { return }
        reportIdleStop(reason)
    }

    private func reportIdleStop(_ reason: Rejection) {
        // A pause can be continued only when there is something to go on with.
        let reason = reason.isPause && interrupted == nil ? .cancelled : reason
        onEvent(LabEvent(.stopped, run: gate.ticket, reason: reason, note: reason.text))
    }

    /// A task the user sent that never began. It is still part of their history.
    public func logDropped(_ sent: Sent?, _ reason: Rejection) {
        guard let sent else { return }
        log?.write("send_dropped", ["sent_ms": sent.at, "wall_ms": Self.wallMs(at: sent.at), "dry_run": false,
                                    "reason": reason.rawValue])
    }

    private static func wallMs(at time: Double) -> Double { Date().timeIntervalSince1970 * 1000 - (nowMs() - time) }

    private func openTask() {
        taskOpen = true
        ledger = interrupted?.ledger ?? Ledger()
        taskCount += 1
        taskEnded = false
        taskLog = log?.scoped(["task": taskCount])
        let start = pending.first.map { $0.sent?.at ?? $0.at } ?? nowMs()
        taskLog?.write("task_started", ["sent_ms": start, "wall_ms": Self.wallMs(at: start), "dry_run": false])
        let answering = interrupted != nil ? askedQuestion : nil
        askedQuestion = nil
        taskStartUtterance = pending.first?.utterance
        recorder?.beginTask(taskCount, Self.recorded(pending.first, answering: answering))
    }

    private func closeTask(_ outcome: String, reason: Rejection? = nil, failure: String? = nil, note: String? = nil) {
        guard !taskEnded else { return }
        taskEnded = true
        recorder?.record("task_ended", task: taskCount, Self.recordedEnd(outcome, reason: reason, failure: failure, note: note))
        var fields: [String: Any] = ["outcome": outcome]
        fields["reason"] = reason?.rawValue
        fields["failure"] = failure
        fields["sent"] = ledger.count(.sent, .partial)
        fields["verified"] = ledger.count(.verified)
        fields["not_done"] = ledger.count(.queued, .refused, .cancelled)
        taskLog?.write("task_ended", fields)
    }

    /// The user started speaking, or went on after a short pause. The current command and stream are dropped
    /// at once; the task waits for the words, which correct it, or for a stop. The caller has already advanced
    /// the gate and passes that ticket, so a late call cannot hold anything newer.
    public func holdForSpeech(ticket: Int) {
        guard gate.isCurrent(ticket) else { return }
        replaceIncremental(.cancelled)
        speaking = true
        guard taskOpen, !stopRequested else {
            socket?.open()
            return
        }
        taskLog?.write("speech_hold")
        replan("speech")
        running?.cancel()
    }

    /// Sound without words held the task, and the gate has let go of it with `ticket`. The task goes on from a new picture
    /// and from what it has really done, as after new words; whatever was cancelled for the sound is not sent again.
    /// Without an open task nothing happens, and a paused task stays paused.
    public func resumeAfterNoise(ticket: Int) {
        guard gate.isCurrent(ticket) else { return }
        replaceIncremental(.cancelled)
        speaking = false
        // Also words of an earlier sentence that still wait here are open to takeover from now on.
        guard taskOpen, !stopRequested, gate.goOn(ticket, with: heardAt) else { return }
        taskLog?.write("speech_released")
        // A short press can be over before the main thread hears that it began.
        replan("speech")
        running?.cancel()
        run = ticket
        emit(LabEvent(.preparing, run: run))
    }

    /// Ends the open task without asking the model. Takeover, lost monitoring and stop all land here.
    /// `advance` is false when the caller already moved the gate, so words said since then survive. It passes the
    /// `ticket` of its stop: from another thread the stop can get here after newer words, which it must leave alone.
    /// A lost monitor is never out of date.
    public func stopTask(_ reason: Rejection = .cancelled, advance: Bool = true, ticket: Int? = nil) {
        if let ticket, reason != .listeningLost,
           heardAt > ticket || (!advance && incremental.map { gate.isCurrent($0.session) } == true) { return }
        if advance { gate.advance(stop: true) }
        planPreparation?.endSession()
        let droppedCorrection = incremental?.correction != nil
        incremental = nil
        // Words that came in after an earlier stop and have no task yet.
        if stopRequested { pending.forEach { logDropped($0.sent, reason) } }
        let waiting = pending.filter { !$0.isContinue }
        (pending, speaking) = ([], gate.isSpeaking)
        guard taskOpen, !stopRequested else {
            // Without the monitor no later task can act either, so this is worth saying even when idle.
            // Words that were dropped before they became a task were the user's doing, and should not just vanish.
            if droppedCorrection { reportIdleStop(reason) }
            else if reason == .listeningLost || (reason.isTakeover && !taskOpen) { reportDropped(reason) }
            // Stop is final, also for work that was only interrupted.
            if !reason.isPause, reason != .listeningLost { interrupted = nil }
            return
        }
        taskLog?.write("task_stopped", ["reason": reason.rawValue])
        // Words no request has used yet still belong to the task, but speech does not join one that was already paused.
        for words in waiting where interrupted == nil || words.sent != nil {
            ledger.told(words.text)
            if words.utterance != taskStartUtterance {
                recorder?.record("words_added", task: taskCount, Self.recorded(words))
            }
        }
        keep(reason.isPause || reason == .listeningLost ? reason.text : nil)
        stopRequested = true
        replan("stop")
        running?.cancel()
        end(run, LabEvent(.stopped, run: run, reason: reason, note: reason.text))
    }

    public func shutdown() {
        gate.close()
        stopTask(.cancelled)
        wake.continuation.finish()
        loop?.cancel()
        readerTask?.cancel()
        socket?.close()
        recorder?.flush()
    }

    /// Takes the slow first-request cost with a synthetic image. Runs no command and sends no screen.
    public func prime() {
        guard options.provider.supportsWarmUp else { return }
        Self.prime(options: options, key: key, log: log)
    }

    /// The same request whatever effort the session uses: `low`, which every offered model takes.
    nonisolated static func primeRequest(options: LiveOptions, key: String) throws -> URLRequest {
        var options = options
        options.effort = ReasoningEffort.standard.rawValue
        let body = LiveAPI.body(options: options, history: [], words: ["role": "user", "content": "Instruction: none yet. Write done."],
                                frame: SyntheticScreen.frame())
        return try LiveAPI.request(options: options, key: key, body: body)
    }

    public nonisolated static func prime(options: LiveOptions, key: String, log: LiveRunLog? = nil) {
        guard options.provider.supportsWarmUp else { return }
        guard let request = try? primeRequest(options: options, key: key) else { return }
        Task.detached {
            let first = await LiveAPI.prime(request)
            log?.write("prime_done", first.map { ["first_output_ms": ($0 * 10).rounded() / 10] } ?? [:])
        }
    }

    /// Runs Check Model for a Chat Completions provider using the same request builder, SSE reader, `<think>` filter,
    /// line parser, and `VisionMarker` hit test as a real turn. Sends one request with the 0–1000 prompt, evaluates
    /// the returned click as both image pixels and 0–1000 coordinates, and returns the unique matching unit.
    @discardableResult
    public nonisolated static func checkVision(config: ProviderConfig, marker: VisionMarker = .randomUnambiguous(),
                                               session: URLSession? = nil) async throws -> CoordinateSpace {
        try config.validate()
        try Task.checkCancellation()
        var options = LiveOptions(config: config)
        options.coordinates = .thousandths
        let profile = options.profile
        let jpeg = try ImageEncoder.jpeg(marker.frame())
        let size = CGSize(width: marker.width, height: marker.height)
        let frame = LiveFrame(id: 1, jpeg: jpeg, geometry: LiveGeometry(display: CGRect(origin: .zero, size: size), pixels: size),
                              capturedAt: nowMs())
        let history: [[String: Any]] = [["role": "user", "content": "Instruction: \(VisionMarker.task)"]]
        let body = LiveAPI.chatBody(options: options, history: history, frame: frame)
        let request = try LiveAPI.chatRequest(options: options, body: body)
        final class LineCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var lines: [String] = []
            func add(_ line: String) { lock.withLock { lines.append(line) } }
            var all: [String] { lock.withLock { lines } }
        }
        let collector = LineCollector()
        let readTask = Task {
            try await LiveAPI.readChat(request, localAddress: config.provider.destinationAddress, log: nil,
                                       session: session ?? LiveAPI.session(for: config.provider),
                                       onFirst: {}, onLine: { collector.add($0) })
        }
        let timeout = config.provider.requestTimeout
        let watchdog = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0.01) * 1_000_000_000))
            if !Task.isCancelled { readTask.cancel() }
        }
        defer { watchdog.cancel(); readTask.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await readTask.value
            } onCancel: {
                watchdog.cancel()
                readTask.cancel()
            }
        } catch ProviderError.cancelled where !Task.isCancelled {
            throw ProviderError.timeout
        } catch is CancellationError where !Task.isCancelled {
            throw ProviderError.timeout
        }
        let lines = collector.all
        guard !lines.isEmpty else {
            throw ProviderError.visionCheckFailed("the reply was empty")
        }
        var firstStep: Step?
        for line in lines {
            do {
                firstStep = try Step(line: line)
                break
            } catch let error as CommandError where error.code == CommandError.notACommand {
                continue
            } catch {
                throw ProviderError.visionCheckFailed("the reply was not a valid command")
            }
        }
        guard let step = firstStep else {
            throw ProviderError.visionCheckFailed("the reply was not a valid command")
        }
        guard profile.allowedCommands.contains(step.name),
              case .click(let x, let y, .left) = step.command else {
            throw ProviderError.visionCheckFailed("the reply was not a single click")
        }
        let rawPoint = CGPoint(x: x, y: y)
        let asPixels = marker.accepts(rawPoint)
        let asThousandths = CoordinateSpace.thousandths.pointToPixels(rawPoint, imageSize: size)
            .map { marker.accepts($0) } ?? false
        switch (asPixels, asThousandths) {
        case (true, false):
            return .pixels
        case (false, true):
            return .thousandths
        case (false, false):
            throw ProviderError.visionCheckFailed("the click missed the marker")
        case (true, true):
            throw ProviderError.visionCheckFailed("the coordinate unit could not be determined")
        }
    }

    // MARK: Tasks

    /// Remembers the open task for later, or forgets it when there is no reason to go on with it.
    private func keep(_ reason: String?) {
        interrupted = reason.flatMap { ledger.instructions.isEmpty ? nil : (ledger, $0) }
    }

    private func runLoop() async {
        for await _ in wake.stream {
            do {
                try await task()
            } catch is CancellationError {
            } catch { fail(error) }
            // A gate revocation fences posts immediately. The bridge still owns the reason and whether the
            // task may Continue. Keep the run open until its MainActor callback or session shutdown.
            while waitingForIncrementalBridge, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            if incremental?.correction != nil { incremental?.correction = ledger }
            closeTask("replaced")
            planPreparation?.invalidate()
            stopRequested = false
            // Words that came in while the last task was ending start the next one.
            if pending.isEmpty {
                taskOpen = false
                gate.finish(run)
                incrementalActive = nil
                if !Task.isCancelled {
                    if startNextIncremental() { wake.continuation.yield() }
                    else { prepareFollowUp() }
                }
            } else {
                incrementalActive = nil
                openTask()
                wake.continuation.yield()
            }
            if Task.isCancelled { return }
        }
    }

    /// A failure of the old plan must not end the run that newer words just started.
    private func fail(_ error: Error) {
        guard !stopRequested, !incrementalWasRevoked() else { return }
        // A screen can stall before the first request consumes this run's instruction.
        guard pending.isEmpty || (pending.count == 1 && pending.first?.utterance == incrementalActive?.run) else { return }
        let rejection = error as? Rejection
        keep(rejection?.text ?? "The connection to the model failed.")
        end(run, LabEvent(.failed, run: run, reason: rejection ?? .modelFailed, note: rejection?.text ?? Self.failure(error)?.hint),
            failure: rejection == nil ? Self.failure(error)?.code ?? "other" : nil)
    }

    /// The kind of a failed request. Server text never gets past here.
    private nonisolated static func failure(_ error: Error) -> ProviderError? {
        error as? ProviderError ?? (error as? URLError).map { ProviderError.from($0) }
    }

    private func replan(_ reason: String) {
        // The last reply may already be complete while the next screen is settling.
        chain = nil
        guard streaming else { return }
        streaming = false
        requestLog?.write("stream_cancelled", ["reason": reason])
        readerTask?.cancel()
    }

    private var waitingForIncrementalBridge: Bool {
        guard let stream = incremental else { return false }
        return (!taskEnded || stream.correction != nil) && !gate.isCurrent(stream.session)
    }

    private func incrementalWasRevoked() -> Bool {
        guard let active = incrementalActive, !stopRequested else { return false }
        return !gate.isCurrent(active.run)
    }

    private struct RecoveryLook {
        let app: Int32
        let display: CGRect
        let after: Double
    }

    private func recoveryFrame(_ look: RecoveryLook) async throws -> LiveFrame? {
        let deadline = look.after + 600
        while !stopRequested, !incrementalWasRevoked() {
            try Task.checkCancellation()
            let checked = frames.checkedAt
            if let frame = frames.latest, max(frame.capturedAt, checked) >= look.after { return frame }
            guard nowMs() < deadline else { return nil }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        return nil
    }

    private struct VerificationScene {
        let window: WindowStamp
        let geometry: LiveGeometry

        func matches(_ current: WindowStamp?) -> Bool {
            current?.id == window.id && current?.pid == window.pid
        }
    }

    private func canWatchLateResult(run ticket: Int) -> Bool {
        guard !Task.isCancelled, run == ticket, !stopRequested, !mustHold, pending.isEmpty,
              gate.isCurrent(ticket), !gate.isHolding else { return false }
        do { try (executor.sink as? any PreparedInputSink)?.checkListening() } catch {
            stopTask(.listeningLost)
            return false
        }
        return true
    }

    private func isInVerificationScene(_ scene: VerificationScene) -> Bool {
        let app = scene.window.pid
        // Navigation can replace the focused element inside the same window. Until this check has ended,
        // there is no input whose target could change with it.
        guard let focus = try? executor.checkRecoveryApp(app, display: scene.geometry.display),
              focus.element?.pid == app else { return false }
        let windows = desktop.windows().filter { !$0.isOwn && $0.bounds.intersects(scene.geometry.display) }
        return scene.matches(WindowList.frontWindow(on: scene.geometry.display, in: windows))
            && !windows.contains { LiveHardLines.isBlocked(bundleID: desktop.bundleID(pid: $0.pid)) }
    }

    private func sampleVerificationScene(_ scene: VerificationScene, nextCheck: inout Double) -> Bool {
        // Check the gate more often than Accessibility and the window list, which can block on a busy app.
        guard nowMs() >= nextCheck else { return true }
        guard isInVerificationScene(scene) else { return false }
        nextCheck = nowMs() + 200
        return true
    }

    private func lateResult(after input: Double, seen frame: LiveFrame, in scene: VerificationScene, limit: Int) async throws -> Ending? {
        let ticket = run
        let deadline = input + 4_500, replyDeadline = deadline + 2_000
        var seen = [frame]
        var candidate: LiveFrame?
        var changedAt = 0.0, nextSceneCheck = 0.0
        while nowMs() < deadline, seen.count <= limit, canWatchLateResult(run: ticket),
              sampleVerificationScene(scene, nextCheck: &nextSceneCheck) {
            let checked = frames.checkedAt
            guard nowMs() - checked <= 600, let latest = frames.latest, latest.geometry == scene.geometry,
                  latest.signature.count == Signature.columns * Signature.rows,
                  frame.signature.count == latest.signature.count, !latest.jpeg.isEmpty else { return nil }
            if latest.capturedAt > max(input, seen.last?.capturedAt ?? 0),
               seen.allSatisfy({ latest.differsMaterially(from: $0) }) {
                if candidate.map(latest.differsMaterially(from:)) ?? true {
                    candidate = latest
                    changedAt = nowMs()
                } else if checked >= changedAt + 250, nowMs() - checked <= 250, nowMs() < deadline {
                    guard isInVerificationScene(scene), canWatchLateResult(run: ticket), nowMs() < deadline else { return nil }
                    let checkedBeforeRequest = frames.checkedAt
                    guard let current = frames.latest, current.geometry == scene.geometry,
                          current.signature.count == latest.signature.count, !current.jpeg.isEmpty else { return nil }
                    guard nowMs() - checkedBeforeRequest <= 250, current.capturedAt >= latest.capturedAt,
                          !current.differsMaterially(from: latest),
                          seen.allSatisfy({ current.differsMaterially(from: $0) }) else {
                        try await Task.sleep(for: .milliseconds(50))
                        continue
                    }
                    seen.append(current)
                    candidate = nil
                    let checkLog = taskLog?.scoped(["request": turnCount + 1])
                    let started = nowMs()
                    var outcome = "stopped"
                    defer { checkLog?.write("late_result_checked", ["started_ms": started, "outcome": outcome]) }
                    let result = try await turn(current, first: false, recoveryApp: nil, allowRecovery: false,
                                                lateCheck: (scene, replyDeadline))
                    guard let ending = result.ending, nowMs() < replyDeadline,
                          isInVerificationScene(scene), canWatchLateResult(run: ticket) else { return nil }
                    let checkedAfterReply = frames.checkedAt
                    guard let after = frames.latest, after.geometry == scene.geometry,
                          after.signature.count == current.signature.count, !after.jpeg.isEmpty else { return nil }
                    if case .done = ending, nowMs() - checkedAfterReply <= 250,
                       checkedAfterReply > checkedBeforeRequest, after.capturedAt >= current.capturedAt,
                       !after.differsMaterially(from: current) {
                        outcome = "finished"
                        return ending
                    }
                    outcome = "unverified"
                }
            } else {
                candidate = nil
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    private func task() async throws {
        emptyReplies = 0
        executor.forgetClick()
        (acted, refusal, unseen, closeUp, verifying, scrolledFrom) = (false, nil, [], nil, false, nil)
        (earlierScreens, idleSwitches) = (EarlierScreens(), 0)
        // Its pictures go with the task.
        defer { earlierScreens = EarlierScreens() }
        posted = ledger.hasSent
        (pushbacks, effort) = (0, options.effort)
        // Going on: what was sent before still has to be seen.
        if posted { unseen = [(0, .none)] }
        // A task starts from the text of earlier ones, never from their pictures.
        (chain, socketFailed) = (nil, false)
        let active = incrementalActive
        if active != nil {
            history = incrementalHistory()
            if incrementalWasRevoked() { return }
        } else {
            history = Array(history.suffix(12))
        }
        var lookAt = posted ? lastInputAt.map { $0 + options.settle } : nil, click: ClickResult?, first = true, outdated = 0
        if let active {
            await planPreparation?.waitIfEligible(sequence: active.sequence) { snapshot in
                guard gate.isCurrent(active.run), incremental?.preparationAllowed?() == true,
                      preparationRecordingGeneration == snapshot.recordingGeneration, let frame = frames.latest,
                      frame.jpeg == snapshot.jpeg, let scene = preparationScene(frame), scene == snapshot.scene
                else { return false }
                return preparationMessage(snapshot.candidate.text, frame: frame, scene: scene) == snapshot.message
            }
            if stopRequested || incrementalWasRevoked() { return }
            lookAt = max(nowMs(), lastInputAt.map { $0 + options.settle } ?? 0)
        }
        var turns = 0, limit = options.maxTurns, recoveries = 0
        var recovery: RecoveryLook?
        var lastPost: (at: Double, window: WindowStamp?, geometry: LiveGeometry)?
        while limit.map({ turns < $0 }) ?? true {
            turns += 1
            try Task.checkCancellation()
            var frame: LiveFrame?
            let switchingApps = !first && executor.hasSwitchedApp(in: turnCount)
            // While the user is speaking nothing runs; the words that follow decide what happens. Both can also
            // begin while the screen settles, so a picture is sent only when neither did.
            repeat {
                while mustHold { try await Task.sleep(nanoseconds: 10_000_000) }
                if stopRequested { break }
                // After a switch to another app the picture counts once its window has stopped moving.
                frame = if let recovery { try await recoveryFrame(recovery) }
                    else if switchingApps { await frames.still() }
                    else if let lookAt { await frames.settled(at: lookAt, after: click, requireFresh: active != nil) } else { frames.latest }
            } while mustHold
            if stopRequested { break }
            if incrementalWasRevoked() { return }
            if let recovery {
                do {
                    guard let frame else { throw Rejection.streamStalled }
                    guard frame.geometry.display == recovery.display else { throw Rejection.displayChanged }
                    try executor.checkRecoveryApp(recovery.app, display: recovery.display)
                } catch let reason as Rejection {
                    if let ticket = gate.advance(from: run, stop: true) {
                        stopTask(reason, advance: false, ticket: ticket)
                    }
                    return
                }
            }
            guard let frame else { throw Rejection.streamStalled }
            if active != nil, switchingApps, let lookAt, frame.capturedAt < lookAt, frames.checkedAt < lookAt {
                throw Rejection.streamStalled
            }
            // Real input that could not be posted is not worth a request or a screenshot. Posting checks again.
            do { try (executor.sink as? any PreparedInputSink)?.checkListening() } catch {
                stopTask(.listeningLost)
                break
            }
            // A capture that has stalled hands out the old picture again. That one shows nothing of what was sent.
            let isNew = lastInputAt.map { frame.capturedAt > $0 || frames.checkedAt >= $0 + options.settle } ?? true
            if isNew { unseen = [] }
            let firstTurn = first
            takeWords(first: firstTurn)
            first = false
            compact()
            let result = try await turn(frame, first: firstTurn, recoveryApp: recovery?.app, allowRecovery: recoveries < 2)
            if incrementalWasRevoked() { return }
            if let post = result.post { lastPost = (post.at, post.window, frame.geometry) }
            if let app = result.recoverInApp {
                recoveries += 1
                recovery = RecoveryLook(app: app, display: frame.geometry.display, after: nowMs() + max(options.settle, 120))
            } else if result.pacing.input != nil {
                recovery = nil
            }
            // Reading something long takes a turn per screen; a turn that learned nothing new still counts.
            if wroteNote, let most = options.maxTurns, let now = limit { limit = min(max(most, options.maxTurnsWithNotes), now + 1) }
            click = result.pacing.click
            lookAt = result.pacing.lookAt(settle: options.settle, interval: 1000 / max(1, options.fps))
            if stopRequested { break }
            if result.cancelled {
                // Only while these are still the newest words: a stop or a new instruction since then has moved the gate on.
                if pending.isEmpty, gate.advance(from: run, stop: true) != nil { stopTask(.cancelledByUser, advance: false) }
                if stopRequested { break }
                continue
            }
            if var ending = result.ending, pending.isEmpty, !stopRequested {
                // Someone who asks for a hard task wants it tried another way before it is given up.
                if case .stuck = ending, options.profile.pushesBackOnStuck, !verifying, !mustHold, pushbacks < Self.maxPushbacks {
                    pushBack()
                    continue
                }
                // The screen became another one while the model called it done on the old one.
                let isOutdated = executor.hasChangedMuch(since: frame)
                if case .done = ending, isOutdated, verifying || !acted {
                    // The final check has one budget, whatever makes it look again.
                    if verifying { looks += 1 } else { outdated += 1 }
                    if (verifying ? looks : outdated) > 2 { return conclude(.unverified("")) }
                    history.append(["role": "user", "content": "Much of the screen changed while you replied. Look at the new image: is it done?"])
                    continue
                }
                if case .done = ending, !unseen.isEmpty || isOutdated {
                    if !isOutdated, await isConfirmed() {} else if !isNew {
                        // The capture has stalled, so there is nothing to check with.
                        return conclude(.unverified(""))
                    } else {
                        (verifying, looks) = (true, 0)
                        // Once for the whole task, not for each step: the model has to see what its last commands did.
                        taskLog?.write("checking_result")
                        history.append(["role": "user", "content": "You wrote done before the result could be seen. The new image shows the "
                            + "screen after it. Only look now; commands that act do not run. If it shows what was asked, write done. "
                            + "If it does not tell, or something is missing, write finish unverified and what you see. "
                            + "wait and inspect are allowed."])
                        continue
                    }
                }
                if case .unverified(_, explicit: true) = ending, active != nil,
                   let lastPost, let scene = result.scene, scene.matches(lastPost.window), lastPost.geometry == scene.geometry {
                    if let confirmed = try await lateResult(after: lastPost.at, seen: frame, in: scene,
                                                            limit: verifying ? 2 - looks : 2) {
                        ending = confirmed
                    }
                }
                if !pending.isEmpty || stopRequested { continue }
                if incrementalWasRevoked() { return }
                return conclude(ending)
            }
            if stopRequested { break }
            if executor.heldBack >= 3, pending.isEmpty { return conclude(.stuck("The screen kept changing, so no key was pressed.")) }
            if verifying, pending.isEmpty {
                looks += 1
                if looks > 2 { return conclude(.unverified("")) }
            }
            if emptyReplies >= Self.maxEmptyReplies {
                keep("The model gave no command that could run.")
                return end(run, LabEvent(.failed, run: run, reason: .invalid, note: "The model gave no command it could run."))
            }
        }
        if stopRequested {
            if interrupted == nil { history.append(["role": "user", "content": "The user stopped this task. Do not continue it."]) }
        } else if pending.isEmpty {
            keep(Rejection.maxTurns.text)
            end(run, LabEvent(.failed, run: run, reason: .maxTurns, note: Rejection.maxTurns.text))
        }
    }

    private func incrementalHistory() -> [[String: Any]] {
        let completed = incremental?.completed ?? []
        return completed.isEmpty ? [] : [[
            "role": "user",
            "content": "Completed earlier instructions and their outcomes, for reference only. "
                + "Work only on the current instruction. Do not repeat earlier input.\n" + completed.joined(separator: "\n\n")
        ]]
    }

    private static func requestFocus(app: String?, focus: ElementRef?) -> String {
        guard let app else { return "" }
        return " In front: \(app)." + (focus.map { " Keyboard focus: \($0.role)." } ?? "")
    }

    static let maxPushbacks = 2

    private func pushBack() {
        pushbacks += 1
        let offered = OpenAIModel.efforts(for: options.model)
        if let current = ReasoningEffort(rawValue: effort), let index = offered.firstIndex(of: current), index + 1 < offered.count {
            effort = offered[index + 1].rawValue
        }
        taskLog?.write("stuck_pushed_back", ["pushbacks": pushbacks, "effort": effort])
        history.append(["role": "user", "content": (pushbacks == Self.maxPushbacks ? "This is the last chance. " : "")
            + "You wrote finish stuck, but the task is not finished and the user still wants it done. Try a clearly different way "
            + "than before: for example the app's menus or its menu search, a keyboard shortcut, a right-click, another app that can "
            + "do the job, or opening the file another way. The new image shows the screen now. "
            + "Write finish stuck only when no different way is left."])
    }

    /// How a reply ended the task.
    private enum Ending {
        case done(String?), unverified(String, explicit: Bool = false), stuck(String), asked(String), answered(String, CGPoint?)
    }

    private func conclude(_ ending: Ending) {
        func quoted(_ text: String?) -> String { text.flatMap { $0.isEmpty ? nil : " The model replied: “\($0)”" } ?? "" }
        switch ending {
        case .answered(let text, let point):
            interrupted = nil
            taskLog?.write("answer_given", ["text_length": text.count, "notes_length": ledger.notesLength, "confirmed": point != nil])
            end(run, LabEvent(.answered, run: run, note: text, point: point), incrementalSuccess: true)
        case .asked(let question):
            askedQuestion = question
            keep("You asked the user: " + question)
            end(run, LabEvent(.asked, run: run, note: question))
        case .stuck(let why):
            keep("You could not go on.")
            end(run, LabEvent(.failed, run: run, reason: .stuck, note: why.isEmpty ? nil : why))
        case .unverified(let why, _) where posted:
            keep("The screen did not show whether it worked.")
            end(run, LabEvent(.finishedUnverified, run: run, note: "Everything was sent, but the screen does not show whether it worked." + quoted(why)))
        case .done where !acted && refusal != nil:
            taskLog?.write("done_without_action", ["reason": refusal!.rawValue])
            keep(refusal!.text)
            end(run, LabEvent(.failed, run: run, reason: refusal, note: refusal!.text))
        case .done(let remark) where acted:
            interrupted = nil
            end(run, LabEvent(.finished, run: run, note: remark ?? "Done"), incrementalSuccess: true)
        case .done(let remark):
            // Saying "done" is the model's word only. Nothing ran for these words, and that is not a failure either.
            interrupted = nil
            end(run, LabEvent(.finishedWithoutAction, run: run, note: (posted ? "No further action was taken." : "No action was taken.") + quoted(remark)),
                incrementalSuccess: true)
        case .unverified(let why, _):
            interrupted = nil
            end(run, LabEvent(.finishedWithoutAction, run: run, note: "No action was taken." + quoted(why)))
        }
    }

    /// Whether the Mac itself already shows that everything sent since the newest picture worked.
    private func isConfirmed() async -> Bool {
        guard let last = unseen.last, last.evidence != .focusing else { return false }
        for (id, evidence) in unseen where evidence != .focusing {
            let holds = await executor.confirm(evidence)
            if !holds { return false }
            ledger.settle(id, .verified)
        }
        return true
    }

    /// A long task keeps its words, what it has done and the latest steps; the pictures were never in here.
    private func compact() {
        guard history.count > 40 else { return }
        history = [["role": "user", "content": "The task so far.\n" + ledger.summary]] + history.suffix(12)
        chain = nil
    }

    /// The user is speaking, or stopped from another thread and `stopTask` is still on its way here.
    private var mustHold: Bool { !stopRequested && (speaking || gate.isSpeaking || gate.wasStopped(since: heardAt)) }

    private func takeWords(first: Bool) {
        if first, let old = interrupted {
            history.append(["role": "user", "content": "The task before this was interrupted: \(old.reason)\n\(old.ledger.summary)\n"
                + "Commands that were not done are gone. The user may have changed things since, so only the new image counts. "
                + "Never repeat what was sent unless the image shows that it is needed."])
        }
        // New words start from what is on the screen now, not from pictures taken for the old ones.
        if !pending.isEmpty { (earlierScreens, idleSwitches) = (EarlierScreens(), 0) }
        for (index, words) in pending.enumerated() {
            let continues = words.isContinue
            verifying = false
            let lead = continues ? "The user gives control back: go on with that task."
                : first && index == 0 && interrupted == nil ? "Instruction: " : "New words from the user: "
            history.append(["role": "user", "content": lead + words.text])
            // A different instruction is judged by its own actions.
            (acted, refusal) = (false, nil)
            // Going on is judged by the whole task.
            if continues { acted = posted } else { ledger.told(words.text) }
            utterance = words.utterance
            var fields: [String: Any] = ["utterance": words.utterance, "sent_ms": words.sent?.at ?? words.at, "typed": words.sent != nil]
            fields["wait_ms"] = words.sent?.waitMs
            fields["focus_ready"] = words.sent?.focusReady
            taskLog?.write("words_used", fields)
            if words.utterance != taskStartUtterance {
                recorder?.record("words_added", task: taskCount, Self.recorded(words))
            }
        }
        pending = []
        if first { taskStartUtterance = nil }
        interrupted = nil
    }

    /// `cancelled`: the words say to drop the task.
    private func turn(_ frame: LiveFrame, first: Bool, recoveryApp: Int32?, allowRecovery: Bool,
                      lateCheck: (scene: VerificationScene, deadline: Double)? = nil) async throws
        -> (ending: Ending?, cancelled: Bool, pacing: Pacing, recoverInApp: Int32?,
            post: (at: Double, window: WindowStamp?)?, scene: VerificationScene?) {
        var options = self.options
        options.effort = effort
        let profile = options.profile
        let readOnly = lateCheck != nil
        let requestHistory = readOnly ? history + [["role": "user", "content": "Read-only verification: check whether this new "
            + "screen shows the requested result. Reply with one line: done if the result is visible, or finish unverified "
            + "if it is missing or still loading. A screen change alone is not proof. Do not issue any other commands.\n"
            + ledger.actionSummary]] : history
        var request = LiveRequest(options: options, history: requestHistory, frame: frame, chain: readOnly ? nil : chain)
        chain = nil
        let front = desktop.frontApp(), focus = desktop.focusedElement()
        request.focus = Self.requestFocus(app: front?.bundleID, focus: focus)
        if !readOnly, profile.maxImages > 1, let region = closeUp {
            do {
                request.detail = try frame.detail(x: region.minX, y: region.minY, width: region.width, height: region.height)
                taskLog?.write("looked_closer")
            } catch { request.focus += " The part you asked for could not be shown." }
        }
        closeUp = nil
        request.notes = ledger.notesBlock
        request.earlier = !readOnly && profile.maxImages > 1 ? earlierScreens.see(frame, app: front?.bundleID) : []
        // A scroll that moved nothing is how the model learns that it reached the end.
        if let old = scrolledFrom, !old.signature.isEmpty, !frame.signature.isEmpty, !frame.differsMaterially(from: old) {
            request.focus += " The screen did not change after your last scroll: you may be at the end of it."
        }
        (scrolledFrom, wroteNote) = (nil, false)
        let utterance = utterance
        let windows = desktop.windows()
        let scene = WindowList.frontWindow(on: frame.geometry.display, in: windows).flatMap { window in
            window.pid == front?.pid ? VerificationScene(window: window, geometry: frame.geometry) : nil
        }
        let (pieces, continuation) = AsyncThrowingStream<Piece, Error>.makeStream()
        turnCount += 1
        let log = taskLog?.scoped(["request": turnCount]), read = reader
        requestLog = log
        let socket = socketFailed ? nil : socket, key = key, box = ReplyBox(), sending = request
        let gate = gate
        let bufferUntilStreamEnds = profile.bufferUntilStreamEnds
        streaming = true
        let turn = turnCount, run = self.run, started = nowMs()
        let incremental = incrementalActive
        if let incremental { markIncremental(.plannerRequest, sequence: incremental.sequence, at: started) }
        var preparation: [String]?
        if first, let incremental, let planPreparation {
            preparation = planPreparation.take(sequence: incremental.sequence, scene: {
                guard gate.isCurrent(incremental.run), self.incremental?.preparationAllowed?() == true, let latest = frames.latest,
                      latest.jpeg == frame.jpeg, latest.geometry == frame.geometry else { return nil }
                return preparationScene(frame)
            }, request: request, recordingGeneration: preparationRecordingGeneration) { miss in
                self.log?.planPreparation(miss: miss)
            }
        }
        let preparedLines = preparation
        let received = recorder?.isRecording(taskCount) == true ? ReceivedReply() : nil
        emit(LabEvent(.request, run: run, turn: turn, frameID: frame.id))
        // Reading on its own task keeps arrival times right while a command is still running.
        let readerTask = Task.detached { [weak self] in
            let failure: Error?
            do {
                if incremental != nil, !gate.isCurrent(run) { throw CancellationError() }
                final class BufferedLines: @unchecked Sendable {
                    var items: [(String, Double)] = []
                }
                let buffered = BufferedLines()
                let first: @Sendable () -> Void = { continuation.yield(.first(nowMs())) }
                let line: (String) -> Void = {
                    let at = nowMs()
                    received?.add($0)
                    if bufferUntilStreamEnds {
                        buffered.items.append(($0, at))
                    } else {
                        continuation.yield(.line($0, at))
                    }
                }
                do {
                    if let preparedLines {
                        first()
                        for text in preparedLines { line(text) }
                    } else {
                        guard let socket else { throw LiveSocket.Unavailable(reason: "") }
                        box.chain = try await socket.respond(sending, log: log, onFirst: first, onLine: line)
                    }
                } catch let problem as LiveSocket.Unavailable {
                    if socket != nil {
                        box.fellBack = true
                        log?.write("transport_fallback", ["reason": problem.reason])
                    }
                    try Task.checkCancellation()
                    try await read(sending.http(key: key), log, first, line)
                }
                if !Task.isCancelled {
                    if bufferUntilStreamEnds {
                        for (text, at) in buffered.items { continuation.yield(.line(text, at)) }
                    }
                    received?.finish()
                }
                failure = nil
            } catch {
                failure = error
                if !Task.isCancelled { log?.write("request_failed", ["failure": Self.failure(error)?.code ?? "other"]) }
            }
            await self?.readerEnded(turn)
            continuation.finish(throwing: Task.isCancelled ? nil : failure)
        }
        self.readerTask = readerTask
        let timer = lateCheck.map { check in
            Task {
                var nextSceneCheck = nowMs() + 200
                while nowMs() < check.deadline, canWatchLateResult(run: run),
                      nowMs() - frames.checkedAt <= 600, frames.latest?.geometry == check.scene.geometry,
                      sampleVerificationScene(check.scene, nextCheck: &nextSceneCheck) {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                }
                readerTask.cancel()
                continuation.finish()
            }
        }
        recorder?.recordRequest(task: taskCount, request: turn, at: started, image: frame.jpeg, detail: request.detail?.jpeg,
                                Self.recordedRequest(frame: frame, front: front?.bundleID, focus: focus?.role, detail: request.detail?.region))
        // A button the reply left held is let go here, however the reply ends.
        defer {
            timer?.cancel()
            readerTask.cancel()
            streaming = false
            if !readOnly { gate.release(run: self.run) }
        }

        var said: [String] = [], results: [String] = [], ending: Ending?, isCancelled = false, commands = 0, pacing = Pacing()
        var post: (at: Double, window: WindowStamp?)?
        var lineCount = 0, skipped = 0, refused = false, wokeUp = false, heldUp = false, noted = false, invalid: String?
        var switched = false, worked = false
        /// The last line was a wait that ended early while an app was opening. Only a key goes on after it.
        var cutShort = false
        var lost: Error?, recoverInApp: Int32?
        var requiredApp = recoveryApp
        do { for try await piece in pieces {
            // The user changed the plan, started speaking or stopped, so the rest of it must not run, whether or not it
            // has already arrived.
            if !pending.isEmpty || stopRequested || speaking || readerTask.isCancelled || self.run != run
                || (incremental != nil && !gate.isCurrent(run)) { break }
            guard case .line(let line, let arrived) = piece else {
                if case .first(let at) = piece {
                    emit(LabEvent(.firstDelta, run: run, turn: turn, frameID: frame.id, ms: at - started))
                }
                continue
            }
            let commandLimit = min(options.maxCommandsPerTurn, profile.maxCommandsPerTurn)
            if commands == commandLimit { results.append("only \(commands) commands run per turn"); break }
            if cutShort {
                guard (try? Step(line: line))?.command.usesKeyboard == true else {
                    wokeUp = true
                    break
                }
                cutShort = false
                results[results.count - 1] = "wait: sent"
            }
            said.append(line)
            lineCount += 1
            if readOnly {
                // Accept just one complete line. Another command on either side of "done" voids the check.
                guard lineCount == 1, let step = try? Step(line: line) else { ending = nil; break }
                switch step.command {
                case .done: ending = .done(nil)
                case .finish(.unverified, _), .wait: ending = .unverified("")
                default: ending = nil
                }
                if ending == nil { break }
                continue
            }
            // A note may quote the screen, so a page could otherwise have its own lines run.
            if noted, Step.readsAsText(line) {
                let known = Step.knownName(in: line), reason = CommandError.notACommand
                log?.write("line_rejected", ["name": known ?? "other", "reason": reason, "line": lineCount, "utterance": utterance])
                recorder?.record("line_rejected", task: taskCount,
                                 Self.recordedRejected(request: turn, line: lineCount, text: line, reason: reason, name: known))
                results.append("note: a line after it read like more of the note, so nothing from there on was kept or run; "
                    + "write line breaks in a note as \\n")
                break
            }
            let step: Step
            do { step = try Step(line: line, coordinates: profile.coordinates, imageSize: frame.geometry.pixels) } catch let error as CommandError {
                // Only the fixed command name and reason code are logged, never the line itself.
                let known = Step.knownName(in: line)
                log?.write("line_rejected", ["name": known ?? "other", "reason": error.code, "line": lineCount, "utterance": utterance])
                recorder?.record("line_rejected", task: taskCount,
                                 Self.recordedRejected(request: turn, line: lineCount, text: line, reason: error.code, name: known))
                if error.code == CommandError.notACommand {
                    // Explanatory text is never executed; the commands around it still are.
                    skipped += 1
                    continue
                }
                results.append(error.message) // later lines assumed this one ran, so drop them
                invalid = error.code
                refusal = .invalid
                emit(LabEvent(.rejected, run: run, turn: turn, reason: .invalid, note: "The model wrote a command Open Voice Cursor could not read."))
                break
            }
            if !profile.allowedCommands.contains(step.name) {
                log?.write("line_rejected", ["name": step.name, "reason": CommandError.unsupportedValue, "line": lineCount, "utterance": utterance])
                recorder?.record("line_rejected", task: taskCount,
                                 Self.recordedRejected(request: turn, line: lineCount, text: line, reason: CommandError.unsupportedValue, name: step.name))
                results.append("\(step.name): not available for this model")
                invalid = CommandError.unsupportedValue
                refusal = .invalid
                emit(LabEvent(.rejected, run: run, turn: turn, reason: .invalid, note: "The model wrote a command that is not available."))
                break
            }
            // Keys for an app the reply has brought to the front need no new picture. A point is from the picture before it.
            if step.hasPoint, executor.hasSwitchedApp(in: turn) {
                let message = "not done: the point is from the image before the app opened; look at the new image"
                recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded,
                                                              "result": "refused", "reason": "app_opened", "message": message])
                results.append("\(step.name): \(message)")
                (refused, commands) = (true, commands + 1)
                break
            }
            switch step.command {
            case .cancelCurrentTask:
                // Newer words decide instead.
                isCancelled = pending.isEmpty && !stopRequested && !speaking && gate.isCurrent(run)
                recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded,
                                                              "result": isCancelled ? "cancelled" : "ignored"])
            case .note(let text), .rewriteNotes(let text):
                commands += 1
                noted = true
                let kept: Bool
                if case .note = step.command {
                    let result = ledger.note(text)
                    kept = result != .full
                    if result == .cut { results.append("note: kept, but cut to \(Ledger.noteLimit) characters") }
                    if result == .full { results.append("note: not kept, notes are full; rewrite them shorter with notes_rewrite first") }
                } else {
                    kept = ledger.rewriteNotes(text)
                    results.append(kept ? "notes_rewrite: done, \(ledger.notesLength) of \(Ledger.notesLimit) characters"
                                        : "notes_rewrite: not done, longer than \(Ledger.notesLimit) characters")
                }
                if kept, ledger.notesLength >= Ledger.notesWarning, case .note = step.command {
                    results.append("notes: nearly full, \(ledger.notesLength) of \(Ledger.notesLimit) characters")
                }
                wroteNote = wroteNote || kept
                // A pause in the middle of the reply has already put the task aside.
                interrupted?.ledger = ledger
                // Only lengths: a note is task content.
                log?.write("note_kept", ["name": step.name, "text_length": text.count, "notes_length": ledger.notesLength,
                                         "confirmed": kept])
                recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded, "result": kept ? "kept" : "refused"])
                continue
            case .done, .finish, .askUser, .answer:
                // Nothing is finished when the reply explained instead of acting.
                if step.command == .done, commands == 0, skipped > 0 {
                    recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": [:],
                                                                  "result": "ignored", "reason": "text_only"])
                    break
                }
                func short(_ text: String, _ length: Int = 200) -> String { String(text.trimmingCharacters(in: .whitespaces).prefix(length)) }
                switch step.command {
                case .askUser(let question):
                    ending = .asked(short(question, 300))
                    recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded, "result": "asked"])
                case .finish(.unverified, let why):
                    ending = .unverified(short(why), explicit: true)
                    recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded, "result": "unverified"])
                case .finish(.stuck, let why):
                    ending = .stuck(short(why))
                    recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded, "result": "stuck"])
                case .answer(let text, let at):
                    // Two numbers outside the picture were the start of the reply, not a point: the bubble goes beside
                    // the capsule and keeps them.
                    let point = at.flatMap { frame.geometry.point($0.x, $0.y) }
                    let reply = at != nil && point == nil ? "\(Self.number(at!.x)) \(Self.number(at!.y)) \(text)" : text
                    ending = .answered(short(reply, 2000), point)
                    recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded, "result": "answered"])
                default:
                    let remark = line.split(separator: " ", maxSplits: 1).dropFirst().first.map { short(String($0)) }
                    ending = .done(remark?.isEmpty == false ? remark : nil)
                    recorder?.record("command", task: taskCount, ["request": turn, "name": step.name,
                                                                  "args": remark.flatMap { $0.isEmpty ? nil : ["remark": $0] } ?? [:], "result": "done"])
                }
            case .listApps:
                commands += 1
                let apps = Array(desktop.apps().prefix(40))
                recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": [:], "result": "ok", "apps": apps])
                results.append("list_apps: " + apps.joined(separator: ", "))
            case .inspect(let region):
                commands += 1
                closeUp = region
                recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded, "result": "ok"])
                results.append("inspect: see the new image")
            default: break
            }
            if verifying, step.command.sendsInput {
                ending = .unverified("")
                recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded,
                                                              "result": "refused", "reason": "verifying", "message": "not run, only looking was allowed"])
                results.append("\(step.name): not run, only looking was allowed")
                break
            }
            // These end the reply: what follows would not know their answer.
            if !step.command.sendsInput, step.name != "wait" { break }
            log?.write("command_ready", at: arrived, ["name": step.name, "frame_ms": frame.capturedAt, "utterance": utterance])
            emit(LabEvent(.command, run: run, turn: turn, frameID: frame.id, verb: step.verb))
            let latest = frames.latest
            let action = step.name == "wait" ? nil : ledger.queue(step.name)
            lastGuardMs = nil
            let context = StepContext(run: run, turn: turn, frame: frame, windows: windows, front: front?.pid, focus: focus,
                                      recoveryApp: requiredApp)
            let task = Task { [executor] in await executor.perform(step, context) }
            running = task
            let outcome = await task.value
            running = nil
            let state: ActionRecord.State
            switch outcome {
            case .executed: state = .sent
            case .refused(let code, _, _, _):
                state = executor.posted != nil ? .partial : Self.interruptions.contains(code) ? .cancelled : .refused
            }
            if let action {
                ledger.settle(action, state)
                // A pause in the middle of this command has already put the task aside.
                interrupted?.ledger = ledger
                if state == .sent || state == .partial { unseen.append((action, state == .sent ? executor.evidence : .none)) }
            }
            if executor.posted != nil {
                lastInputAt = nowMs()
                if incremental != nil, let at = executor.lastPostAt {
                    post = (at, executor.inputWindow)
                }
            }
            log?.command(step, outcome, on: frame, current: latest, position: commands, readyAt: arrived, action: action, state: state,
                         utterance: utterance, guardMs: lastGuardMs, posted: executor.posted, wokeEarly: executor.wokeEarly,
                         unreadable: executor.unreadable)
            if executor.posted != nil { posted = true }
            switch outcome {
            case .executed:
                if executor.posted != nil { requiredApp = nil }
                if step.name != "wait" { acted = true }
                emit(LabEvent(.posted, run: run, turn: turn, frameID: frame.id, verb: step.verb,
                              ms: nowMs() - started, changed: outcome.changed))
            case .refused(let code, let message, let reason, let changed):
                // An interruption by the user is not a failure of the action, and leaves no reply to go on from.
                if Self.interruptions.contains(code) { heldUp = true } else { (refused, refusal) = (true, reason) }
                if incremental != nil, allowRecovery, !stopRequested, gate.isCurrent(run), state == .refused {
                    recoverInApp = executor.recoveryApp(for: step, context, code: code)
                }
                if recoverInApp != nil {
                    planPreparation?.invalidate()
                    readerTask.cancel()
                    emit(LabEvent(.preparing, run: run, note: "Looking at the changed screen"))
                } else if gate.isCurrent(run) {
                    emit(LabEvent(.rejected, run: run, turn: turn, frameID: frames.latest?.id, verb: step.verb, reason: reason,
                                  changed: changed, note: message))
                }
                // Without a live takeover monitor nothing may be posted; asking the model again cannot fix that.
                if reason == .listeningLost { stopTask(.listeningLost) }
            }
            let wokeEarly = step.name == "wait" && outcome.ran && executor.wokeEarly
            recorder?.record("command", task: taskCount,
                             Self.recordedCommand(request: turn, step: step, outcome: outcome, action: action, state: state, wokeEarly: wokeEarly))
            results.append((action.map { "#\($0) " } ?? "") + "\(step.name): " + (wokeEarly ? "the screen changed, so the lines after it did not run; look at the new image"
                                              : outcome.forModel))
            // A model that counts in pixels would otherwise jump past what it meant to read.
            if outcome.ran, let asked = Step.cappedScroll(in: line) {
                results.append("scroll: amount is in lines, not pixels; \(Int(asked)) was cut to 30 lines, more than a screen")
            }
            commands += 1
            if outcome.ran || executor.posted != nil {
                if case .openApp = step.command { switched = true } else if step.command.sendsInput { worked = true }
            }
            scrolledFrom = outcome.ran && step.name == "scroll" ? frame : step.name == "wait" ? scrolledFrom : nil
            if outcome.ran, step.name == "wait" { (pacing.wait, pacing.click) = (nowMs(), nil) }
            // Text that was only partly typed changed the screen too.
            else if outcome.ran || executor.posted != nil {
                let now = nowMs(), isOnly = commands == 1 && outcome.ran, pixel = step.coordinates.first
                pacing.click = isOnly ? executor.beforeClick.flatMap { before in
                    pixel.map { ClickResult(before: before, pixel: CGPoint(x: $0.0, y: $0.1), at: now) }
                } : nil
                pacing.input = now
            }
            // A refused command means the plan no longer fits the screen: drop the rest and look again.
            cutShort = wokeEarly && executor.isOpeningApp(in: turn)
            if !outcome.ran || wokeEarly && !cutShort {
                wokeUp = wokeEarly
                if incremental != nil, recoverInApp == nil, case .refused(_, _, let reason, _) = outcome,
                   !stopRequested, gate.isCurrent(run) {
                    stopTask(reason)
                }
                break
            }
        } } catch { lost = error }
        // Speech without words leaves no other trace than a new run.
        var isVoid: Bool { readerTask.isCancelled || self.run != run || stopRequested || speaking || !pending.isEmpty || !gate.isCurrent(run) }
        // The rest of a reply that was dropped is usually a few words away. Once it is in, the next request can go on from it
        // and the model keeps every picture it has seen; a reply cut off here would cost it all of them.
        if refused || wokeUp, !heldUp, socket != nil, lost == nil, ending == nil, !isVoid {
            let end = nowMs() + Self.replyTail
            while streaming, box.chain == nil, !box.fellBack, nowMs() < end, !isVoid {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        // Read after the wait: anything that happened during it counts.
        let cancelled = readerTask.isCancelled || self.run != run
        let replyCancelled = cancelled || stopRequested || speaking || !pending.isEmpty
        recorder?.record("model_reply", task: taskCount,
                         Self.recordedReply(request: turn, received: received?.snapshot(), fallback: said,
                                            processed: lineCount, cancelled: replyCancelled,
                                            failure: lost.map { Self.failure($0)?.code ?? "other" }))
        if box.fellBack { socketFailed = true }
        if readOnly {
            try Task.checkCancellation()
            return (isVoid || lost != nil ? nil : ending, false, pacing, nil, nil, scene)
        }
        if lost != nil {
            // What already ran must reach the next request, or the model would do it again.
            if commands > 0 { results.append("The connection was lost, so the rest of your reply did not arrive or run.") }
        } else if ending == nil, !isCancelled, commands == 0, !cancelled, pending.isEmpty, !stopRequested, !speaking {
            // A reply with nothing to run is not an answer, and never counts as done.
            emptyReplies += 1
            let reason = invalid ?? (lineCount == 0 ? "empty_reply" : skipped > 0 ? "text_only" : "no_command")
            log?.write("no_command", ["reason": reason, "lines": lineCount, "utterance": utterance, "streak": emptyReplies])
            if invalid == nil {
                emit(LabEvent(.rejected, run: run, turn: turn, reason: .invalid, note: "The model replied without a command."))
            }
            results.append("Your reply had no command Open Voice Cursor can run. Reply only with commands from the list, one per line.")
        } else if commands > 0 {
            emptyReplies = 0
        }
        if !said.isEmpty { history.append(["role": "assistant", "content": said.joined(separator: "\n")]) }
        // The next request may carry only what is new if the model's own memory of this turn is what happened: a whole reply,
        // with every line of it run or said to be not done.
        if commands > 0, commands == lineCount, lost == nil, !heldUp, !isVoid, var next = box.chain,
           next.lines == lineCount || next.lines > lineCount && (refused || wokeUp) {
            if refused, next.lines > lineCount { results.append("The lines after that one did not run.") }
            next.from = history.count
            chain = next
        }
        idleSwitches = worked || wroteNote ? 0 : idleSwitches + (switched ? 1 : 0)
        if idleSwitches >= Self.maxIdleSwitches {
            idleSwitches = 0
            results.append("You have switched between apps several times without doing anything in them. Do not switch again now: "
                + "work on the current screen, or note what you need from it first.")
        }
        if !results.isEmpty { history.append(["role": "user", "content": "Results:\n" + results.joined(separator: "\n")]) }
        if recoverInApp != nil {
            history.append(["role": "user", "content": "The lines after the refusal did not run. Use the new image to plan "
                + "the remaining work for the same instruction. Do not repeat any input already sent.\n" + ledger.actionSummary])
        }
        try Task.checkCancellation()
        if incremental != nil, invalid != nil, !isVoid { throw Rejection.invalid }
        // Speech has voided this request, so its end is no failure of the task.
        if let lost, recoverInApp == nil, ending == nil, !isCancelled, !speaking, self.run == run { throw lost }
        return (ending, isCancelled, pacing, recoverInApp, post, scene)
    }

    private static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }

    private func readerEnded(_ turn: Int) { if turn == turnCount { streaming = false } }

    // MARK: Events

    private func emit(_ event: LabEvent) {
        guard !ended.contains(event.run) else { return }
        onEvent(event)
    }

    /// Each run gets at most one terminal event.
    private func end(_ run: Int, _ event: LabEvent, failure: String? = nil, incrementalSuccess: Bool = false) {
        // A bridge revocation may win just as the reply ends. Its stop callback owns the terminal event in that case.
        if incrementalWasRevoked() { return }
        // A task opened by the end of an earlier sentence still has the run of the task before it, which has ended.
        let outcome: String
        switch event.kind {
        case .finished, .answered: outcome = "finished"
        case .finishedWithoutAction: outcome = posted ? "finished" : "no_action"
        case .finishedUnverified: outcome = "unverified"
        case .asked: outcome = "asked"
        case .failed: outcome = "failed"
        default: outcome = "stopped"
        }
        if let active = incrementalActive, active.run == run,
           incremental?.session == active.session, !stopRequested {
            if incrementalSuccess {
                guard gate.isCurrent(active.run) else { return }
                let instruction = String((ledger.instructions.last ?? "").prefix(500))
                let result = String((event.note ?? outcome).prefix(300))
                let summary = "Earlier instruction: \(instruction)\nOutcome: \(result)\n" + String(ledger.actionSummary.prefix(800))
                let completed = (incremental?.completed ?? []) + [summary]
                incremental?.completed = Array(completed.suffix(5))
                incremental?.preparationReady = true
            } else {
                guard gate.revokeIncremental(active.session) != nil else { return }
                incremental = nil
                planPreparation?.endSession()
                if pending.first?.utterance == active.run { pending.removeFirst() }
            }
        }
        closeTask(outcome, reason: event.reason, failure: failure, note: event.note)
        guard ended.insert(run).inserted else { return }
        onEvent(event)
    }

    // MARK: Recording helpers

    private static func recorded(_ words: Words?, answering: String? = nil) -> [String: Any] {
        guard let words else { return [:] }
        var fields: [String: Any] = ["utterance": words.utterance]
        if words.isContinue {
            fields["source"] = "continue"
        } else {
            fields["source"] = words.sent != nil ? "typed" : "voice"
            fields["text"] = words.text
            fields["answering_question"] = answering
        }
        return fields
    }

    private static func recordedEnd(_ outcome: String, reason: Rejection?, failure: String?, note: String?) -> [String: Any] {
        var fields: [String: Any] = ["outcome": outcome]
        fields["reason"] = reason?.rawValue
        fields["failure"] = failure
        fields["message"] = note
        return fields
    }

    private static func recordedRequest(frame: LiveFrame, front: String?, focus: String?, detail: CGRect?) -> [String: Any] {
        var fields: [String: Any] = ["width": Int(frame.geometry.pixels.width), "height": Int(frame.geometry.pixels.height)]
        fields["front_app"] = front
        fields["focus_role"] = focus
        if let detail { fields["detail_region"] = ["x": detail.minX, "y": detail.minY, "w": detail.width, "h": detail.height] }
        return fields
    }

    private static func recordedRejected(request: Int, line: Int, text: String, reason: String, name: String?) -> [String: Any] {
        var fields: [String: Any] = ["request": request, "line": line, "text": text, "reason": reason]
        fields["name"] = name
        return fields
    }

    private static func recordedCommand(request: Int, step: Step, outcome: Outcome, action: Int?,
                                        state: ActionRecord.State, wokeEarly: Bool) -> [String: Any] {
        var fields: [String: Any] = ["request": request, "name": step.name, "args": step.command.recorded]
        if let action {
            fields["action"] = action
            fields["state"] = state.rawValue
        }
        switch outcome {
        case .executed(let started, let finished, _):
            fields["result"] = "sent"
            fields["duration_ms"] = ((finished - started) * 10).rounded() / 10
            if wokeEarly { fields["woke_early"] = true }
        case .refused(let code, let message, _, _):
            fields["result"] = "refused"
            fields["reason"] = code
            fields["message"] = message
        }
        return fields
    }

    private static func recordedReply(request: Int, received: (lines: [String], complete: Bool)?, fallback: [String],
                                      processed: Int, cancelled: Bool, failure: String?) -> [String: Any] {
        let lines = received?.lines ?? fallback
        var fields: [String: Any] = [
            "request": request,
            "lines": lines,
            "text": lines.joined(separator: "\n"),
            "processed_lines": processed,
            "stream_complete": received?.complete ?? false,
        ]
        if cancelled { fields["cancelled"] = true }
        fields["failure"] = failure
        return fields
    }
}
