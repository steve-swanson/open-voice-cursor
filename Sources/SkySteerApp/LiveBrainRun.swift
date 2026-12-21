import AppKit
import LiveBrain
import MacDesktop
import Providers
import SkySteerCore

/// Connects the takeover monitor and voice input to the live brain. Both call in from their own threads,
/// so every call first advances the brain's gate under its lock, which voids older posts at once, and then
/// hands the rest to the brain on the main actor. Words are tied to the ticket taken here; when anything
/// newer has happened by the time they arrive, the brain drops them.
final class LiveBridge: TakeoverTarget, SpeechTarget, @unchecked Sendable {
    let gate: LiveGate
    private let lock = NSLock()
    private var hearing = true
    private var continuousArmed = false
    private var stopReason = Rejection.cancelled
    private var onTalk: (@Sendable (TalkGesture) -> Void)?
    private let main: @Sendable (@escaping @MainActor (LiveBrain) -> Void) -> Void

    init(gate: LiveGate, main: @escaping @Sendable (@escaping @MainActor (LiveBrain) -> Void) -> Void) {
        self.gate = gate
        self.main = main
    }

    /// Off once the session ends: nothing hands-free hears then can act any more. The talk key has its own microphone.
    func setHearing(_ on: Bool) { lock.withLock { hearing = on } }
    func setContinuousArmed(_ on: Bool) { lock.withLock { continuousArmed = on } }

    var lastStop: Rejection { lock.withLock { stopReason } }
    func note(_ reason: Rejection) { lock.withLock { stopReason = reason } }

    func setTalk(_ take: (@Sendable (TalkGesture) -> Void)?) { lock.withLock { onTalk = take } }
    func talk(_ gesture: TalkGesture) { lock.withLock { onTalk }?(gesture) }

    // MARK: Takeover

    /// Speech that could not be understood. Typed words, Continue or a stop since then have already replaced it, and a
    /// microphone that has been closed has nothing more to say.
    func stop(_ reason: String, ticket: Int?) { stop(reason, ticket: ticket, byKey: false) }
    func stop(_ reason: String, ticket: Int?, byKey: Bool) {
        halt(.speechLost) { byKey || hearing ? ticket.flatMap(gate.stop(losing:)) : nil }
    }

    /// Sound without words. What it held goes on, unless a stop, newer words or a closed microphone came first.
    func heardNothing(ticket: Int?) { heardNothing(ticket: ticket, byKey: false) }
    func heardNothing(ticket: Int?, byKey: Bool) {
        let released = lock.withLock { byKey || hearing ? ticket.flatMap(gate.release(holding:)) : nil }
        if let released { main { $0.resumeAfterNoise(ticket: released) } }
    }

    /// The user takes over, or the monitor is lost. While nothing is said or runs there is nothing to take over.
    func stop(_ reason: String) {
        let rejection = Rejection(rawValue: reason) ?? .cancelled
        halt(rejection) { rejection.isTakeover ? gate.takeOver(escape: rejection == .takeoverEscape) : gate.advance(stop: true) }
    }

    /// The gate decides and moves in one step of its own. This lock is always taken before the gate's, never inside it.
    private func halt(_ reason: Rejection, _ move: () -> Int?) {
        let stopped = lock.withLock { () -> Int? in
            guard let next = move() else { return nil }
            stopReason = reason
            return next
        }
        if let stopped { main { $0.stopTask(reason, advance: false, ticket: stopped) } }
    }

    // MARK: Speech

    var speechTicket: Int { gate.ticket }

    func holdForSpeech() -> Int? { holdForSpeech(byKey: false) }
    func holdForSpeech(byKey: Bool) -> Int? { hold(byKey: byKey) { gate.advance(held: true) } }
    func holdAgain(ticket: Int?) -> Int? { holdAgain(ticket: ticket, byKey: false) }
    func holdAgain(ticket: Int?, byKey: Bool) -> Int? { hold(byKey: byKey) { ticket.flatMap(gate.hold(again:)) } }

    private func hold(byKey: Bool, _ move: () -> Int?) -> Int? {
        let held = lock.withLock { () -> Int? in
            guard !continuousArmed, byKey || hearing, let next = move() else { return nil }
            return next
        }
        guard let next = held else { return nil }
        main { $0.holdForSpeech(ticket: next) }
        return next
    }

    func submit(_ text: String, stillSpeaking: Bool, ticket: Int?) -> Bool { submit(text, ticket: ticket, byKey: false) }
    func submit(_ text: String, ticket: Int?, byKey: Bool) -> Bool {
        enum Action { case ignore, earlier(Int), words(Int) }
        let action: Action = lock.withLock {
            guard byKey || hearing, let ticket else { return .ignore }
            if let next = gate.advance(from: ticket, accept: true) { return .words(next) }
            // Stopped or replaced since: gone, and the user has been told then. Otherwise the user is already saying the
            // next sentence, and both count.
            return gate.isDiscarded(ticket) ? .ignore : .earlier(ticket)
        }
        switch action {
        case .ignore: return false
        case .earlier(let ticket): main { $0.hearEarlier(text: text, ticket: ticket) }
        case .words(let next): main { $0.hear(text: text, ticket: next) }
        }
        return true
    }
}

/// Handshake completion and capture startup run outside MainActor. A revoked stream must not open a microphone there.
final class GatedContinuousAudio: AudioSource {
    private let audio: any AudioSource
    private let canCapture: @Sendable () -> Bool

    init(audio: any AudioSource, canCapture: @escaping @Sendable () -> Bool) {
        self.audio = audio
        self.canCapture = canCapture
    }

    func start() throws -> AsyncStream<Data> {
        guard canCapture() else { throw CancellationError() }
        let frames = try audio.start()
        guard canCapture() else {
            audio.stop()
            throw CancellationError()
        }
        return frames
    }

    func stop() { audio.stop() }
}

/// A live session: local screen capture, the live brain, the takeover monitor and real input.
@MainActor final class LiveBrainRun: LiveRun {
    private let brain: LiveBrain
    private let bridge: LiveBridge
    private let screen: LiveScreen
    private let takeover: Takeover?
    private let makeVoice: MakeVoice
    private let makeContinuousVoice: MakeContinuousVoice
    private let mayUseMicrophone: @Sendable () -> Bool
    private let onContinuousLevel: @MainActor (Double) -> Void
    private let supportsVoice: Bool
    /// Hands-free.
    private var voice: VoiceInput?
    private var hold: HoldToTalk?
    /// The latest start or close of voice. A start that finds a newer one gives up.
    private var voiceRequest = 0
    /// Hands-free turned off, with sentences still on their way. Kept until it is over, so they arrive.
    private var finishing: [VoiceInput] = []
    /// Closes every microphone taken away so far, in order, and waits for what they still deliver.
    private var closing: Task<Void, Never>?
    private var closed = false
    /// Typed words that are still waiting for the keyboard to be back with the user's app.
    private var sending = 0
    private struct ContinuousTalk {
        let request: Int
        let session: IncrementalSession
        let onStatus: @MainActor (ContinuousTalkStatus) -> Void
        var input: ContinuousVoiceInput?
        var monitor: Task<Void, Never>?
        var lastProgress: [ContinuousVoiceInput.Progress: ContinuousClock.Instant] = [:]
    }
    private var continuousTalk: ContinuousTalk?

    typealias MakeVoice = @MainActor (any SpeechTarget, String, @escaping @Sendable (VoiceStatus) -> Void) -> VoiceInput
    typealias MakeContinuousVoice = @MainActor (
        String, ContinuousVoiceInput.TransportMode, @escaping @Sendable () -> Bool,
        @escaping @MainActor (ContinuousVoiceInput.Event) -> Void
    ) throws -> ContinuousVoiceInput

    static func make(config: ProviderConfig, recording: RecordingSwitch = RecordingSwitch(),
                     talkKey: TalkKeySetting = TalkKeySetting(), preparePlansEarly: Bool = false, capsule: LiveCapsule? = nil,
                     callbacks: LiveCallbacks) async throws -> LiveBrainRun {
        let key = config.apiKey ?? ""
        if config.provider.requiresKey, key.isEmpty { throw Rejection.unavailable }
        let gate = LiveGate()
        let screen = Self.screen(closing: gate, onFailure: callbacks.onCaptureStopped)
        do { try await screen.start() } catch {
            await screen.stop()
            throw error
        }
        let sink = EventSink(), log = try? LiveRunLog()
        let recorder = SessionRecorder(toggle: recording, trace: log?.path, build: BuildInfo.revision, model: config.model)
        let connect: (@Sendable () throws -> any ResponsesChannel)?
        if config.provider.usesWebSocket {
            connect = { try ResponsesSocket(apiKey: key) }
        } else {
            connect = nil
        }
        let observer = WeakRun()
        let brain = LiveBrain(options: LiveOptions(config: config), key: key, frames: screen, desktop: SystemDesktop(capsule: capsule),
                              sink: sink, gate: gate, log: log, onEvent: { event in
            callbacks.onEvent(event)
            observer.run?.reconcileContinuousVoice()
        },
                              connect: connect, recorder: recorder)
        if preparePlansEarly, config.provider == .openAI, let connect {
            brain.enablePlanPreparation(connect: connect, prewarm: true)
        }
        let box = WeakBrain(brain)
        let bridge = LiveBridge(gate: brain.gate) { work in
            DispatchQueue.main.async { MainActor.assumeIsolated { if let brain = box.brain { work(brain) } } }
        }
        // No real input until the takeover monitor is listening and has seen the user.
        let takeover = Takeover()
        do { try takeover.start(target: bridge, sink: sink, talkKey: talkKey) } catch {
            await screen.stop()
            throw error
        }
        brain.start()
        if config.provider.supportsWarmUp {
            WarmUp.run(config) { brain.prime() }
        }
        let onLevel = callbacks.onAudioLevel
        let run = LiveBrainRun(brain: brain, bridge: bridge, screen: screen, takeover: takeover,
                               supportsVoice: config.provider.supportsVoice,
                               mayUseMicrophone: { Permissions.mayUseMicrophone },
                               onContinuousLevel: { onLevel($0) }, makeVoice: { target, key, status in
            VoiceInput(target: target, apiKey: key, options: SpeechHints.options(), onStatus: status, onLevel: onLevel)
        })
        observer.run = run
        if config.provider.supportsVoice {
            run.listenToTalkKey(apiKey: key, log: log, mayListen: { Permissions.mayUseMicrophone }, notify: callbacks.onTalkKey)
        } else {
            // Local mode never opens OpenAI transcription; notify only on a real hold release or double tap.
            let notify = callbacks.onTalkKey
            bridge.setTalk { gesture in
                if gesture == .released || gesture == .doubleTapped { notify(.unavailable) }
            }
        }
        return run
    }

    /// Connects to the transcription service at once if the microphone is allowed, but opens none before the key is held.
    func listenToTalkKey(apiKey: String, log: LiveRunLog?, mayListen: @escaping @Sendable () -> Bool,
                         notify: @escaping @Sendable (TalkKeyEvent) -> Void) {
        let speech = HeldSpeech(bridge: bridge, log: log)
        let input = makeVoice(speech, apiKey) { notify(.voice($0)) }
        let hold = HoldToTalk(input: input, speech: speech, mayListen: mayListen, log: log, notify: notify)
        self.hold = hold
        bridge.setTalk { [weak hold] in hold?.take($0) }
    }

    /// A lost capture ends all input on its own thread, before the app hears of it.
    static func screen(closing gate: LiveGate, onFailure: @escaping @Sendable () -> Void) -> LiveScreen {
        LiveScreen {
            gate.close()
            onFailure()
        }
    }

    private final class WeakBrain: @unchecked Sendable {
        weak var brain: LiveBrain?
        init(_ brain: LiveBrain) { self.brain = brain }
    }
    @MainActor private final class WeakRun {
        weak var run: LiveBrainRun?
    }

    /// Tests pass a voice without a microphone or network.
    init(brain: LiveBrain, bridge: LiveBridge, screen: LiveScreen, takeover: Takeover?, supportsVoice: Bool = true,
         mayUseMicrophone: @escaping @Sendable () -> Bool = { true },
         onContinuousLevel: @escaping @MainActor (Double) -> Void = { _ in },
         makeContinuousVoice: @escaping MakeContinuousVoice = { key, mode, canCapture, observe in
             try ContinuousVoiceInput(apiKey: key, mode: mode,
                                      audio: GatedContinuousAudio(audio: Microphone(), canCapture: canCapture), observe: observe)
         },
         makeVoice: @escaping MakeVoice = { VoiceInput(target: $0, apiKey: $1, onStatus: $2) }) {
        (self.brain, self.bridge, self.screen, self.takeover, self.supportsVoice) = (brain, bridge, screen, takeover, supportsVoice)
        self.makeVoice = makeVoice
        self.makeContinuousVoice = makeContinuousVoice
        self.mayUseMicrophone = mayUseMicrophone
        self.onContinuousLevel = onContinuousLevel
        brain.onIncrementalNeedsFreshSpeech = { [weak self] session in
            guard let talk = self?.continuousTalk, talk.session == session else { return }
            talk.input?.requireFreshInstruction()
        }
    }

    var inputTicket: Int? { brain.gate.ticket }

    func submit(_ text: String, sentAt: Double = nowMs()) {
        guard !closed else { return }
        endContinuousVoice(reason: .typing)
        // Talk stays as the user left it. What was said before is void by its ticket, also when its end arrives later.
        // Old actions stop here, and a stop or takeover from now on also drops these words.
        let ticket = brain.holdForTyping()
        // The first look has to see the app the user means, with the keyboard back in it.
        let start = nowMs()
        let focus = Task { await brain.waitForFocus(sentAt: start, ticket: ticket) }
        sending += 1
        Task {
            let ready = await focus.value
            sending -= 1
            let sent = Sent(at: sentAt, waitMs: nowMs() - sentAt, focusReady: ready)
            guard !closed else { return brain.logDropped(sent, .cancelled) }
            guard let next = brain.gate.advance(from: ticket, accept: true) else {
                // Newer typed words speak for themselves; a stop has to be shown.
                if brain.gate.wasStopped(since: ticket) { brain.reportDropped(bridge.lastStop, sent: sent) }
                // The user pressed Talk right after Send and is already speaking: both count.
                else { brain.hearEarlier(text: text, ticket: ticket, sent: sent) }
                return
            }
            brain.hear(text: text, ticket: next, sent: sent)
        }
    }

    func stop() {
        endContinuousVoice()
        end(.cancelled)
    }
    func openConnection() { if !closed { brain.openConnection() } }
    func pauseForTyping() {
        endContinuousVoice(reason: .typing)
        if brain.isTaskOpen { end(.typing) }
    }
    /// Words just sent go on with the paused task themselves.
    func continueTask() { if !closed, sending == 0 { brain.continueTask() } }

    private func end(_ reason: Rejection) {
        bridge.note(reason)
        brain.stopTask(reason)
    }

    func startVoice(apiKey: String, onStatus: @escaping @Sendable (VoiceStatus) -> Void) async throws {
        guard supportsVoice else { throw ProviderError.invalidConfig("Voice is not available with a local model.") }
        stopVoice()
        let request = voiceRequest, hold = hold
        // Every older microphone is closed before the new one opens, and before anything said counts again.
        await hold?.handOver(to: request)
        await closing?.value
        guard request == voiceRequest, !closed else {
            // The close may have come before the key was handed over.
            hold?.handsFreeEnded(request)
            throw CancellationError()
        }
        bridge.setHearing(true)
        let input = makeVoice(bridge, apiKey) { [weak self] status in
            if status == .failed {
                hold?.handsFreeEnded(request)
                // It is over, so a later start or close must not take it for a microphone in the middle of a sentence.
                DispatchQueue.main.async { MainActor.assumeIsolated { if self?.voiceRequest == request { self?.voice = nil } } }
            }
            onStatus(status)
        }
        voice = input
        do { try await input.start(continuous: true) } catch {
            if voice === input { closeVoice() }
            throw error
        }
        guard request == voiceRequest else {
            // Closed while it was opening; the close may have come before there was anything to close.
            await input.abort()
            throw CancellationError()
        }
    }

    func startContinuousVoice(apiKey: String, mode: ContinuousVoiceInput.TransportMode, authorize: @escaping @MainActor () async -> Bool,
                              onStatus: @escaping @MainActor (ContinuousTalkStatus) -> Void) async {
        guard supportsVoice, !closed else {
            onStatus(.ended("GPT-Live is unavailable for this session."))
            return
        }
        stopVoice()
        let request = voiceRequest
        let ticket = brain.gate.ticket
        bridge.setContinuousArmed(true)
        hold?.reserveHandsFree(request)
        guard let session = brain.beginIncremental(from: ticket) else {
            bridge.setContinuousArmed(false)
            hold?.handsFreeEnded(request)
            let message = brain.canContinue
                ? "Stop or Continue the paused task before starting GPT-Live."
                : "GPT-Live needs an idle session and an active takeover listener. Move the mouse or press a key, then try Talk again."
            onStatus(.ended(message))
            return
        }
        continuousTalk = ContinuousTalk(request: request, session: session, onStatus: onStatus)
        // A revoked token can have no terminal task event, for example during startup or while classifying.
        continuousTalk?.monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, let self, self.continuousTalk?.request == request else { return }
                self.reconcileContinuousVoice()
            }
        }
        await withTaskCancellationHandler {
            guard await authorize() else {
                if continuousTalk?.request == request {
                    endContinuousVoice(notice: "Microphone access is off. You can still type a task.")
                }
                return
            }
            guard canStartContinuousVoice(request) else { return }
            await hold?.retireForHandsFree()
            await closing?.value
            guard canStartContinuousVoice(request) else { return }
            guard mayUseMicrophone() else {
                return endContinuousVoice(notice: "Microphone access is off. You can still type a task.")
            }
            do {
                let gate = brain.gate, mayUseMicrophone = mayUseMicrophone
                let input = try makeContinuousVoice(apiKey, mode, {
                    gate.isCurrent(session) && mayUseMicrophone()
                }) { [weak self] event in
                    self?.receiveContinuous(event, request: request)
                }
                input.canRecoverIdleExpiry = { [weak brain] in
                    mayUseMicrophone() && brain?.canRecoverIdleSpeech(session: session) == true
                }
                continuousTalk?.input = input
                input.start()
            } catch {
                endContinuousVoice(notice: "GPT-Live could not connect. Choose Talk to try again, or type a task.")
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                guard self?.continuousTalk?.request == request else { return }
                self?.endContinuousVoice(notice: "GPT-Live stopped.")
            }
        }
    }

    private func canStartContinuousVoice(_ request: Int) -> Bool {
        guard continuousTalk?.request == request else { return false }
        if Task.isCancelled { endContinuousVoice(notice: "GPT-Live stopped.") }
        reconcileContinuousVoice()
        return continuousTalk?.request == request
    }

    private func reconcileContinuousVoice() {
        guard let talk = continuousTalk else { return }
        if brain.disarmPlanPreparation(session: talk.session, ifRevoked: true) { talk.input?.stopPreparation() }
        if !brain.gate.isCurrent(talk.session) {
            endContinuousVoice(notice: "GPT-Live ended. Pending speech was dropped.")
        } else if talk.input != nil, !mayUseMicrophone() {
            endContinuousVoice(notice: "Microphone access was turned off. GPT-Live ended.")
        }
    }

    private func receiveContinuous(_ event: ContinuousVoiceInput.Event, request: Int) {
        reconcileContinuousVoice()
        guard let talk = continuousTalk, talk.request == request else { return }
        let instruction: IncrementalInstruction, offsets: Range<Int>
        switch event {
        case .ready:
            traceVoice(.ready)
            if let input = talk.input, brain.armPlanPreparation(session: talk.session, allowed: mayUseMicrophone) {
                let session = talk.session
                input.onPreparationCandidate = { [weak brain] candidate in brain?.offerPlanPreparation(candidate, session: session) }
                brain.setPreparationFollowUp(session: session) { [weak input] in input?.recentPreparationCandidate() }
            }
            return talk.onStatus(.ready)
        case .level(let level): return onContinuousLevel(level)
        case .metric(let metric): return traceVoice(metric)
        case .progress(let stage):
            traceVoice(stage)
            switch stage {
            case .audioWithoutWords: talk.onStatus(.listeningIssue(.audioWithoutWords))
            case .audioQuiet: talk.onStatus(.audioQuiet)
            case .wordsPending: talk.onStatus(.listeningIssue(.wordsPending))
            case .wordsRecognized, .wordsResolved: talk.onStatus(.listeningIssue(nil))
            default: break
            }
            return
        case .idleSpeechExpired:
            traceVoice(.speechExpired)
            return talk.onStatus(.notice("Couldn’t verify that instruction. Still listening for a complete instruction."))
        case .awaitingSpeechBoundary:
            traceVoice(.waitingForItem)
            return talk.onStatus(.awaitingSpeechBoundary)
        case .speechBoundaryReconciled(let repeatSpeech):
            return talk.onStatus(.notice(repeatSpeech
                ? "Still listening. Check what already happened, then give any remaining instruction." : "Still listening."))
        case .append(let words):
            (instruction, offsets) = (.append(words.text), words.startOffset..<words.endOffset)
        case .correction(let words):
            (instruction, offsets) = (.correct(words.text), words.startOffset..<words.endOffset)
        case .cancel:
            return endContinuousVoice(reason: .cancelledByUser, notice: "GPT-Live stopped by voice.")
        case .failed(let failure):
            return endContinuousVoice(notice: Self.continuousFailure(failure), failure: failure)
        }
        talk.onStatus(.listeningIssue(nil))
        if !brain.receiveIncremental(instruction, session: talk.session, offsets: offsets) {
            endContinuousVoice(notice: "GPT-Live ended. Pending speech was dropped.")
        }
    }

    private func traceVoice(_ stage: ContinuousVoiceInput.Progress) {
        let now = ContinuousClock.now
        if let last = continuousTalk?.lastProgress[stage], last.duration(to: now) < .seconds(5) { return }
        continuousTalk?.lastProgress[stage] = now
        brain.logContinuousVoice(stage)
    }

    private func traceVoice(_ metric: ContinuousVoiceInput.Metric) {
        switch metric {
        case .delta(_, let hasWords, _):
            if hasWords { traceVoice(.wordsRecognized) }
        case .boundaryRequest: traceVoice(.boundaryRequested)
        case .budgetDeferred: traceVoice(.budgetDeferred)
        case .committed: traceVoice(.boundaryAccepted)
        case .boundaryResult(_, _, let outcome, _):
            switch outcome {
            case .wait: traceVoice(.boundaryWait)
            case .held: traceVoice(.boundaryHeld)
            case .ignore: traceVoice(.boundaryIgnored)
            case .stale, .superseded: traceVoice(.boundaryStale)
            case .invalid, .failed: traceVoice(.boundaryFailed)
            case .append, .correction, .cancel: break
            }
        }
    }

    private static func continuousFailure(_ failure: ContinuousVoiceInput.Failure) -> String {
        let restart = "Check what already happened. When idle, choose Talk and give only the remaining instruction."
        switch failure {
        case .pendingSpeechExpired: return "GPT-Live stopped. The oldest pending words were unclassified for 20 seconds."
        case .speechBoundaryTimeout: return "GPT-Live stopped because it could not verify a speech break. Choose Talk to try again."
        case .transcriptLimit: return "GPT-Live stopped because the transcript reached its limit."
        case .classifierUnavailable: return "GPT-Live could not check instruction boundaries. Choose Talk to try again."
        case .microphone, .audioEnded: return "The microphone stopped. GPT-Live ended."
        case .handshakeTimeout: return "GPT-Live did not connect in time. Choose Talk to try again."
        case .providerError: return "OpenAI refused or ended GPT-Live. Check access to the selected speech model before trying again."
        case .disconnected: return "GPT-Live lost its connection. Choose Talk to try again."
        case .invalidPCM: return "GPT-Live stopped after receiving invalid microphone audio. Choose Talk to try again."
        case .invalidTranscript: return "GPT-Live couldn’t reconcile the transcript. " + restart
        case .audioLimit: return "GPT-Live reached its audio buffer limit. Choose Talk to start a fresh stream."
        case .audioSendStalled: return "GPT-Live stopped sending microphone audio. " + restart
        case .commitStalled: return "GPT-Live couldn’t confirm the transcript after a speech break. " + restart
        case .captureStalled: return "The microphone stopped sending audio frames. Check the input device. " + restart
        }
    }

    private func endContinuousVoice(reason: Rejection = .cancelled, notice: String? = nil,
                                    failure: ContinuousVoiceInput.Failure? = nil) {
        guard let talk = continuousTalk else { return }
        continuousTalk = nil
        let stopTicket = reason == .cancelledByUser ? nil : brain.gate.revokeIncremental(talk.session)
        talk.monitor?.cancel()
        brain.disarmPlanPreparation(session: talk.session)
        if reason == .cancelledByUser {
            brain.receiveIncremental(.cancel, session: talk.session)
        } else if let ticket = stopTicket {
            brain.stopTask(reason, advance: false, ticket: ticket)
        }
        talk.input?.abort()
        brain.logContinuousVoice(.ended, failure: failure)
        bridge.setContinuousArmed(false)
        let earlier = closing, hold = hold
        closing = Task {
            await earlier?.value
            await talk.input?.teardown()
            hold?.handsFreeEnded(talk.request)
        }
        if let notice { talk.onStatus(.ended(notice)) }
    }

    /// Turning hands-free off closes its microphone at once. A sentence said before, also one still being said then, is
    /// delivered as usual, so the task it changes does not wait for it in vain; nothing said afterwards is heard.
    func stopVoice() {
        if continuousTalk != nil { endContinuousVoice() }
        else { closeVoice(finishing: true) }
    }

    /// `finishing: false`: nothing said counts from here on, and every microphone closes right after, also one that
    /// is still delivering.
    private func closeVoice(finishing: Bool = false) {
        let request = voiceRequest, hold = hold
        voiceRequest += 1
        if !finishing {
            bridge.setHearing(false)
            for input in self.finishing { Task { await input.abort() } }
        }
        guard let input = voice else { return hold?.handsFreeEnded(request) ?? () }
        voice = nil
        if finishing { self.finishing.append(input) }
        let earlier = closing
        closing = Task {
            await earlier?.value
            if finishing { await input.finishSpeaking() } else { await input.abort() }
            // The key may have the microphone back before the last transcript is in.
            hold?.handsFreeEnded(request)
            await input.untilOver()
            self.finishing.removeAll { $0 === input }
        }
    }

    func shutdown() async {
        guard !closed else { return }
        closed = true
        endContinuousVoice()
        brain.shutdown()
        takeover?.stop()
        closeVoice()
        bridge.setTalk(nil)
        await hold?.close()
        await closing?.value
        await screen.stop()
    }
}
