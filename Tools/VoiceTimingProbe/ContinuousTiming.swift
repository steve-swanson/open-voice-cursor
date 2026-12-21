import Foundation
import LiveBrain
import Providers
import SkySteerCore

/// Adapter for the app's baseline speech tickets. The gate decides which words can enter LiveBrain.
private final class ProbeSpeechTarget: SpeechTarget, @unchecked Sendable {
    private let gate: LiveGate
    @MainActor private weak var brain: LiveBrain?

    @MainActor init(_ brain: LiveBrain) { (self.gate, self.brain) = (brain.gate, brain) }

    private func forward(_ work: @escaping @MainActor @Sendable (LiveBrain) -> Void) {
        DispatchQueue.main.async { [weak self] in
            if let brain = self?.brain { work(brain) }
        }
    }

    var speechTicket: Int { gate.ticket }
    func holdForSpeech() -> Int? { hold(gate.advance(held: true)) }

    func holdAgain(ticket: Int?) -> Int? {
        guard let next = ticket.flatMap(gate.hold(again:)) else { return nil }
        return hold(next)
    }

    private func hold(_ ticket: Int) -> Int {
        forward { $0.holdForSpeech(ticket: ticket) }
        return ticket
    }

    func submit(_ text: String, stillSpeaking: Bool, ticket: Int?) -> Bool {
        guard let ticket else { return false }
        if let next = gate.advance(from: ticket, accept: true) {
            forward { $0.hear(text: text, ticket: next) }
        } else if !gate.isDiscarded(ticket) {
            forward { $0.hearEarlier(text: text, ticket: ticket) }
        } else {
            return false
        }
        return true
    }

    func stop(_ reason: String, ticket: Int?) {
        if let stopped = ticket.flatMap(gate.stop(losing:)) {
            forward { $0.stopTask(.speechLost, advance: false, ticket: stopped) }
        }
    }

    func heardNothing(ticket: Int?) {
        if let released = ticket.flatMap(gate.release(holding:)) {
            forward { $0.resumeAfterNoise(ticket: released) }
        }
    }
}

private final class ProbeSink: PreparedInputSink, Sendable {
    let observer: StreamObserver
    let stopPlanner: (@Sendable () -> Void)?
    let frame: ProbeFrame

    init(observer: StreamObserver, stopPlanner: (@Sendable () -> Void)?, frame: ProbeFrame) {
        (self.observer, self.stopPlanner, self.frame) = (observer, stopPlanner, frame)
    }

    func perform(_ action: InputAction) throws {
        if let step = try observer.post(action, limit: stopPlanner == nil ? nil : 1) {
            frame.show(step)
        }
        if let stopPlanner {
            observer.plannerStoppedAfterPost()
            stopPlanner()
        }
    }

    func checkListening() throws {}
    func prepare(_ action: InputAction) throws -> @Sendable () throws -> Void { { try self.perform(action) } }
}

struct ContinuousTrial {
    let mode: StreamMode
    let evidence: StreamEvidence
    let stimulus: ContinuousStimulus
    let playback: PairedAudio
    let audio: AudioMeter.Snapshot

    var offlinePassed: Bool {
        let steps = stimulus.scenario.steps
        guard let timing = playback.timing, let inputEnded = evidence.inputEnded,
              let first = evidence.posts.first, let last = evidence.posts.last,
              evidence.ready, !evidence.voiceClosed, evidence.reasons.isEmpty,
              evidence.firstWord != nil, evidence.audioOK(playback, audio),
              evidence.deliveries.map(\.labels) == steps.map({ [$0] }),
              evidence.deliveries.allSatisfy({ $0.accepted && $0.canonical }),
              evidence.posts.filter({ $0.kind == "address" }).count == (stimulus.scenario == .short ? 2 : 1),
              evidence.posts.contains(where: { $0.kind == "address_text" }),
              evidence.incompleteAddress == 0,
              StreamEvidence.Score(evidence.posts, stimulus: stimulus, timing: timing).exact,
              first.at < timing.origin + PairedAudio.duration(bytes: stimulus.ends.last!),
              last.at < inputEnded,
              evidence.requests.first?.labels == [.newTab] || evidence.preparationMarks.contains(where: { $0.0 == .reused }),
              evidence.requests.count == evidence.sends else { return false }
        if mode == .baseline { return evidence.boundaries.isEmpty && evidence.incremental.isEmpty }
        return evidence.boundaries.count == evidence.classifierCalls
            && evidence.boundaries.allSatisfy { $0.result != nil }
            && evidence.incremental.keys.sorted() == Array(1...steps.count)
            && evidence.incremental.values.allSatisfy { marks in
                guard let accepted = marks.accepted, let request = marks.request, let handoff = marks.handoff else { return false }
                return accepted <= request && request <= handoff && handoff < inputEnded
            }
    }

    @MainActor
    static func run(_ stimulus: ContinuousStimulus, frame: ProbeFrame, mode: StreamMode = .baseline,
                    voiceKey: String?, actualPlanner: Bool, multiStepPlanner: Bool = false,
                    combinedBaselineFinal: Bool = false, prepare: Bool = false) async throws -> Self {
        precondition(!actualPlanner || voiceKey != nil)
        precondition(!multiStepPlanner || (actualPlanner && stimulus.scenario == .short && mode != .baseline))
        precondition(!prepare || (stimulus.scenario == .short && mode != .baseline && (!actualPlanner || multiStepPlanner)))
        let playback = stimulus.playback()
        let observer = StreamObserver(scenario: stimulus.scenario, simulateNavigation: frame.simulatesNavigation)
        let planner = try ProbePlanner(key: actualPlanner ? voiceKey : nil, observer: observer, scenario: stimulus.scenario,
                                      multiStep: multiStepPlanner)
        defer { planner.close(); playback.stop() }

        let singlePost = actualPlanner && !multiStepPlanner
        let halt: (@Sendable () -> Void)? = singlePost ? { @Sendable in planner.close() } : nil
        var options = LiveOptions()
        if actualPlanner {
            let turns = multiStepPlanner ? ProbePlanner.shortBudget : 1
            options.maxTurns = turns
            options.maxTurnsWithNotes = turns
        }
        let brain = LiveBrain(options: options, key: "", frames: frame,
                              desktop: ProbeDesktop(simulateNavigation: frame.simulatesNavigation, browser: observer),
                              sink: ProbeSink(observer: observer, stopPlanner: halt, frame: frame), log: nil, onEvent: { event in
            if !actualPlanner, event.kind == .request { planner.beginRun(event.run) }
            observer.brain(event)
        }, reader: { _, _, _, _ in
            if observer.evidence.posts.isEmpty { observer.reason("planner_ws_unavailable") }
            throw ProviderError.streamEnded
        }, connect: { try planner.connect() })
        brain.onIncrementalTiming = { observer.mark($0) }
        if prepare {
            brain.enablePlanPreparation(connect: {
                try ProbePlanner(key: actualPlanner ? voiceKey : nil, observer: observer, scenario: stimulus.scenario, preparation: true)
            }, prewarm: true, observe: observer.preparation, diagnose: observer.preparationDiagnostic)
        }
        var stopped = false
        defer { if !stopped { brain.shutdown() } }

        let socket: any TranscriptionSocket
        if let voiceKey {
            socket = try OpenAITranscriptionSocket(apiKey: voiceKey,
                endpoint: mode.transportMode?.endpoint ?? OpenAITranscriptionSocket.endpoint)
        } else if mode == .baseline {
            socket = ScriptedTranscription(stimulus, combined: combinedBaselineFinal)
        } else {
            socket = ScriptedLive(stimulus)
        }
        let markers = stimulus.scenario == .short ? Set(stimulus.starts + stimulus.ends) : []
        let appendType = mode == .baseline || mode == .fast ? "input_audio_buffer.append" : "session.input_audio.append"
        let meter = AudioMeter(socket: socket, appendType: appendType, pair: playback, markers: markers)
        defer { meter.close() }

        let baseline: VoiceInput?
        let continuous: ContinuousVoiceInput?
        if let transportMode = mode.transportMode {
            baseline = nil
            brain.start()
            guard let session = brain.beginIncremental(from: brain.gate.ticket) else { throw Rejection.unavailable }
            if prepare { brain.armPlanPreparation(session: session) }
            let classifier: any VoiceBoundaryClassifier
            if let voiceKey { classifier = try OpenAIVoiceBoundaryClassifier(apiKey: voiceKey) }
            else {
                classifier = ScriptedBoundaryClassifier(clauses: stimulus.scenario.clauses,
                                                        latency: prepare ? .milliseconds(170) : .zero)
            }
            continuous = ContinuousVoiceInput(audio: playback.source(.live), socket: meter,
                                              classifier: MeteredBoundaryClassifier(base: classifier, observer: observer),
                                              mode: transportMode) { event in
                @MainActor func handoff(_ instruction: ContinuousVoiceInput.Instruction, kind: String, event: IncrementalInstruction) {
                    let at = ContinuousClock.now
                    let accepted = brain.receiveIncremental(event, session: session,
                                                           offsets: instruction.startOffset..<instruction.endOffset)
                    observer.delivery(instruction.text, kind: kind, at: at, accepted: accepted)
                }
                switch event {
                case .ready:
                    observer.ready()
                    playback.baselineReady()
                case .metric(let metric): observer.metric(metric)
                case .append(let word): handoff(word, kind: "append", event: .append(word.text))
                case .correction(let word): handoff(word, kind: "correct", event: .correct(word.text))
                case .cancel(let word): handoff(word, kind: "cancel", event: .cancel)
                case .failed(let failure):
                    observer.reason("voice_" + failure.rawValue)
                    observer.closed()
                    if let ticket = brain.gate.revokeIncremental(session) {
                        brain.stopTask(.speechLost, advance: false, ticket: ticket)
                    }
                case .level, .progress, .idleSpeechExpired, .awaitingSpeechBoundary, .speechBoundaryReconciled: break
                }
            }
            continuous?.canRecoverIdleExpiry = { [weak brain] in brain?.canRecoverIdleSpeech(session: session) == true }
            if prepare, let continuous {
                continuous.onPreparationCandidate = { [weak brain] candidate in
                    brain?.offerPlanPreparation(candidate, session: session)
                }
                brain.setPreparationFollowUp(session: session) { [weak continuous] in
                    continuous?.recentPreparationCandidate()
                }
            }
        } else {
            let once = ConnectionAllowance()
            baseline = VoiceInput(target: ProbeSpeechTarget(brain), audio: playback.source(.baseline), connect: {
                guard once.take() else {
                    observer.reason("voice_reconnect")
                    throw ProviderError.streamEnded
                }
                return meter
            }, onStatus: { _ in }, onEvent: { event in
                observer.voice(event)
                if case .connected = event { playback.baselineReady() }
            })
            continuous = nil
        }

        do {
            if let baseline {
                brain.start()
                try await baseline.start(continuous: true)
            }
            continuous?.start()
            try await observe(mode: mode, offline: voiceKey == nil, singlePost: singlePost,
                              stepCount: stimulus.scenario.steps.count, playback: playback, meter: meter,
                              planner: planner, observer: observer, brain: brain)
        } catch {
            observer.reason("voice_" + ProviderError.from(error).code)
        }
        // Stop measuring before deliberately closing either transport. Revoke input before awaiting teardown.
        let report = Self(mode: mode, evidence: observer.seal(), stimulus: stimulus, playback: playback, audio: meter.snapshot)
        continuous?.abort()
        brain.shutdown()
        stopped = true
        planner.close()
        if let baseline { await baseline.abort() }
        if let continuous { await continuous.teardown() }
        return report
    }

    @MainActor
    private static func observe(mode: StreamMode, offline: Bool, singlePost: Bool, stepCount: Int, playback: PairedAudio,
                                meter: AudioMeter, planner: ProbePlanner, observer: StreamObserver, brain: LiveBrain) async throws {
        let readyDeadline = ContinuousClock.now + .seconds(mode == .baseline ? 7 : 9)
        var plannerExpired = false
        while !Task.isCancelled {
            let now = ContinuousClock.now, state = observer.evidence
            if state.voiceClosed { break }
            if singlePost, !plannerExpired, state.posts.isEmpty, let request = state.requests.first,
               now >= request.at + .seconds(8) {
                plannerExpired = true
                observer.reason("planner_timeout")
                planner.close()
            }
            if let timing = playback.timing {
                let audioEnd = timing.origin + PairedAudio.duration(bytes: playback.expectedBytes)
                let tail: Duration = mode == .baseline ? .milliseconds(1500) : .seconds(8)
                let voiceDeadline = audioEnd + tail
                let requestDeadline = singlePost && state.posts.isEmpty && !plannerExpired
                    ? state.requests.first.map { $0.at + .seconds(8) } : nil
                if offline, !brain.isTaskOpen, state.completed.count == stepCount,
                   meter.snapshot.bytes == playback.expectedBytes,
                   mode == .baseline || now >= audioEnd + .milliseconds(300) { break }
                if now >= max(voiceDeadline, requestDeadline ?? voiceDeadline) {
                    if meter.snapshot.bytes != playback.expectedBytes { observer.reason("audio_timeout") }
                    if state.deliveries.isEmpty { observer.reason("delivery_timeout") }
                    if state.boundaries.contains(where: { $0.result == nil }) { observer.reason("classifier_tail_timeout") }
                    break
                }
            } else if now >= readyDeadline {
                observer.reason("ready_timeout")
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private struct MeteredBoundaryClassifier: VoiceBoundaryClassifier {
    let base: any VoiceBoundaryClassifier
    let observer: StreamObserver

    func classify(_ input: VoiceBoundaryInput) async throws -> VoiceBoundaryProposal {
        try await classify(input, verifyingScope: false)
    }

    func classify(_ input: VoiceBoundaryInput, verifyingScope: Bool) async throws -> VoiceBoundaryProposal {
        try Task.checkCancellation()
        guard observer.admitClassifier(limit: 48) else {
            observer.reason("classifier_budget")
            throw ProviderError.cancelled
        }
        return try await base.classify(input, verifyingScope: verifyingScope)
    }
}

private final class ConnectionAllowance: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false

    func take() -> Bool {
        lock.withLock {
            guard !used else { return false }
            used = true
            return true
        }
    }
}
