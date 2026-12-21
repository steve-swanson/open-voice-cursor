import Foundation

/// Read-only GPT-Live transport shared by the paired probe and continuous voice input.
package struct LiveHandsFreeInput: Sendable {
    package static let endpoint = URL(string: "wss://api.openai.com/v1/live/sessions")!
    private static let inputDelta = "session.input_transcript.delta"
    private static let probeQuestion = "blank_browser_tab_request"
    private static let continuousQuestion = "check_instruction_boundary"

    package enum Rejection: String, Sendable {
        case duplicate, wrongTrigger, unknownSource, stale, invalidAnswer, undecodedEvent
    }

    package enum Observation: Sendable {
        case ready(ContinuousClock.Instant)
        case transcript(sequence: Int, delta: String, at: ContinuousClock.Instant)
        case transcriptItemEnded
        case progress(ContinuousVoiceInput.Progress)
        case delegation(ContinuousClock.Instant)
        case decision(source: Int, affirmative: Bool, at: ContinuousClock.Instant)
        case rejected(Rejection)
    }

    package enum Failure: String, Error {
        case handshakeTimeout, trialTimeout, providerError, closedEarly, invalidPCM
        case shutdownTimeout, audioEnded, invalidTranscript, microphone
    }

    private let audio: any AudioSource
    private let socket: any TranscriptionSocket
    private let observe: @Sendable (Observation) -> Void

    package init(audio: any AudioSource, socket: any TranscriptionSocket,
                 observe: @escaping @Sendable (Observation) -> Void) {
        self.audio = audio
        self.socket = socket
        self.observe = observe
    }

    /// One fresh connection. Closing the socket wakes pending I/O before joining its tasks.
    package func run(handshakeTimeout: Duration = .seconds(8), trialTimeout: Duration = .seconds(18)) async throws {
        try await run(profile: .probe(trialTimeout), handshakeTimeout: handshakeTimeout) { observe($0) }
    }

    /// The continuous transport's only timers cover startup and an explicitly requested shutdown.
    func runContinuously(decisions: Bool, stopping: AsyncStream<Void>, handshakeTimeout: Duration,
                         shutdownTimeout: Duration, level: @escaping @Sendable (Double) async -> Void,
                         receive: @escaping @Sendable (Observation) async -> Void)
    async throws {
        try await run(profile: .continuous(decisions, stopping, shutdownTimeout),
                      handshakeTimeout: handshakeTimeout, level: level, receive: receive)
    }

    private enum Profile {
        case probe(Duration)
        case continuous(Bool, AsyncStream<Void>, Duration)

        var question: String? {
            switch self {
            case .probe: probeQuestion
            case .continuous(let decisions, _, _): decisions ? continuousQuestion : nil
            }
        }

        var continuous: Bool {
            if case .continuous = self { return true }
            return false
        }
    }

    private final class Capture: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        private let ended = AsyncStream<Void>.makeStream()
        let audio: any AudioSource
        init(_ audio: any AudioSource) { self.audio = audio }

        var isStopped: Bool { lock.withLock { stopped } }

        func stop() {
            let shouldStop = lock.withLock {
                guard !stopped else { return false }
                stopped = true
                return true
            }
            if shouldStop {
                audio.stop()
                ended.continuation.finish()
            }
        }

        func waitForStop() async {
            for await _ in ended.stream {}
        }
    }

    private func run(profile: Profile, handshakeTimeout: Duration,
                     level: @escaping @Sendable (Double) async -> Void = { _ in },
                     receive: @escaping @Sendable (Observation) async -> Void) async throws {
        try await withTaskCancellationHandler {
            defer { socket.close() }
            let started = try await start(profile: profile, within: handshakeTimeout)
            try Task.checkCancellation()
            if !profile.continuous { await receive(.ready(started)) }
            let frames: AsyncStream<Data>
            do { frames = try audio.start() }
            catch { throw profile.continuous ? Failure.microphone : error }
            let capture = Capture(audio)
            defer { capture.stop() }
            if profile.continuous { await receive(.ready(.now)) }
            try Task.checkCancellation()
            let closeID = UUID().uuidString
            try await withThrowingTaskGroup(of: Void.self) { group in
                defer {
                    group.cancelAll()
                    socket.close()
                }
                group.addTask {
                    for await frame in frames {
                        try Task.checkCancellation()
                        if capture.isStopped { break }
                        guard !frame.isEmpty, frame.count.isMultiple(of: 2) else { throw Failure.invalidPCM }
                        if profile.continuous { await level(AudioLevel.rms(frame)) }
                        try Task.checkCancellation()
                        if capture.isStopped { break }
                        try await socket.send(TranscriptionProtocol.json([
                            "type": "session.input_audio.append", "audio": frame.base64EncodedString(),
                        ]))
                    }
                    try Task.checkCancellation()
                    if profile.continuous {
                        guard capture.isStopped else { throw Failure.audioEnded }
                        await capture.waitForStop()
                        try Task.checkCancellation()
                    }
                    try await socket.send(TranscriptionProtocol.json([
                        "type": "session.close", "event_id": closeID,
                    ]))
                }
                group.addTask {
                    var receipts = Receipts(question: profile.question, continuous: profile.continuous)
                    while !Task.isCancelled {
                        let raw = try await socket.receive()
                        let at = ContinuousClock.now
                        try Task.checkCancellation()
                        guard let event = Self.decode(raw) else {
                            let type = try? JSONDecoder().decode(EventType.self, from: Data(raw.utf8)).type
                            if profile.continuous, type != "decision.event" { throw Failure.invalidTranscript }
                            await receive(.rejected(.undecodedEvent))
                            continue
                        }
                        switch event.type {
                        case "error": throw Failure.providerError
                        case "session.closed":
                            guard event.reason == "close_requested",
                                  !profile.continuous || capture.isStopped,
                                  event.client_event_id == nil || event.client_event_id == closeID
                            else { throw Failure.closedEarly }
                            return
                        default:
                            if let receipt = try receipts.read(event, at: at) { await receive(receipt) }
                        }
                    }
                    throw CancellationError()
                }
                switch profile {
                case .probe(let timeout):
                    group.addTask {
                        try await Task.sleep(for: timeout)
                        throw Failure.trialTimeout
                    }
                case .continuous(_, let stopping, let timeout):
                    group.addTask {
                        for await _ in stopping { break }
                        try Task.checkCancellation()
                        capture.stop()
                        try await Task.sleep(for: timeout)
                        throw Failure.shutdownTimeout
                    }
                }
                // Both the close command and the server's terminal event must complete.
                _ = try await group.next()
                _ = try await group.next()
            }
        } onCancel: {
            socket.close()
        }
    }

    private func start(profile: Profile, within timeout: Duration) async throws -> ContinuousClock.Instant {
        let id = UUID().uuidString
        return try await withThrowingTaskGroup(of: ContinuousClock.Instant.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                try await socket.send(Self.startMessage(profile: profile, id: id))
                while !Task.isCancelled {
                    let raw = try await socket.receive()
                    let at = ContinuousClock.now
                    let event = Self.decode(raw)
                    switch event?.type {
                    case "session.started":
                        guard event?.client_event_id == nil || event?.client_event_id == id else { continue }
                        return at
                    case "session.closed": throw Failure.closedEarly
                    case "error": throw Failure.providerError
                    default: continue
                    }
                }
                throw CancellationError()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw Failure.handshakeTimeout
            }
            do {
                guard let at = try await group.next() else { throw Failure.closedEarly }
                return at
            } catch {
                socket.close()
                throw error
            }
        }
    }

    private static func startMessage(profile: Profile, id: String) -> String {
        var session: [String: Any] = [
            "model": "gpt-live-1.2",
            "store": false,
            "speech_eagerness": profile.continuous ? "low" : "high",
            "audio": ["format": ["type": "audio/pcm", "rate": 24_000] as [String: Any]],
            "instructions": profile.continuous
                ? "Listen silently. The client processes the input transcript directly. Do not speak, acknowledge, or delegate requests."
                : "Listen to the speaker. Delegate actionable requests to the client. Wait for the client and do not claim any action was performed.",
            "delegation": ["type": "client"],
        ]
        if let question = profile.question {
            session["triggers"] = [[
                "type": "decisions",
                "event_type": inputDelta,
                "decisions": ["questions": [[
                    "type": "choice",
                    "name": question,
                    "instructions": question == probeQuestion ? """
                    Do the speaker's latest words contain an affirmative, standalone request to open a blank browser tab?
                    Choose yes only for a complete request to open a blank tab. Choose no for ambiguous, negative,
                    hypothetical, quoted, or incomplete mentions and for requests to open a specific destination.
                    """ : """
                    Do the speaker's latest words appear to complete an independent request directed at the assistant,
                    an explicit correction, or a request to cancel current work? Choose yes to suggest checking a
                    semantic boundary. Choose no for a fragment, an unfinished condition, quoted or reported speech,
                    a negated task, or an ambiguous request. This choice cannot authorize any action.
                    """,
                    "choices": [["value": "yes"], ["value": "no"]],
                ]] as [[String: Any]]],
            ] as [String: Any]]
        }
        return TranscriptionProtocol.json(["type": "session.start", "event_id": id, "session": session])
    }

    private static func decode(_ raw: String) -> ServerEvent? {
        try? JSONDecoder().decode(ServerEvent.self, from: Data(raw.utf8))
    }

    private struct EventType: Decodable { let type: String }

    private struct ServerEvent: Decodable {
        struct Answer: Decodable {
            let type: String
            let name: String
            let choice: String?
        }
        struct DecisionEvent: Decodable {
            struct Decision: Decodable { let answers: [Answer] }
            let type: String
            let decision: Decision?
        }
        let type: String
        let event_id: String?
        let client_event_id: String?
        let delta: String?
        let reason: String?
        let start_ms: Double?
        let delegation_id: String?
        let trigger_id: String?
        let source_event_type: String?
        let source_event_id: String?
        let event: DecisionEvent?
    }

    private struct Receipts {
        private struct Transcript {
            let sequence: Int
            let start: Double?
        }

        private static let capacity = 512
        let question: String?
        let continuous: Bool
        private var transcripts: [String: Transcript] = [:]
        private var transcriptStart: Double?
        private var retiredTranscriptStart: Double?
        private var sequence = 0
        private var transcriptSlots: [Int: String] = [:]
        private var decisionSlots: [Int: String] = [:]
        private var decisionCount = 0
        private var decisionIDs: Set<String> = []
        private var decidedSources: Set<Int> = []
        private var latestDecision = 0

        mutating func read(_ event: ServerEvent, at: ContinuousClock.Instant) throws -> Observation? {
            switch event.type {
            case inputDelta:
                guard let id = event.event_id, !id.isEmpty, id.utf8.count <= 512,
                      let delta = event.delta else {
                    if continuous { throw Failure.invalidTranscript }
                    return nil
                }
                guard !delta.isEmpty, transcripts[id] == nil else { return nil }
                // The continuous protocol requires delivery order. The paired probe retains its
                // timestamp rejection so its historical A/B metrics remain comparable.
                if !continuous, let start = event.start_ms {
                    if let transcriptStart, start < transcriptStart { return .rejected(.stale) }
                    transcriptStart = start
                }
                if let retiredTranscriptStart, let start = event.start_ms, start <= retiredTranscriptStart {
                    // start_ms is approximate and session-relative. Shared timestamps are valid within
                    // the ID window. Beyond it, even an equal timestamp could be a replay, so fail closed.
                    throw Failure.invalidTranscript
                }
                sequence += 1
                if continuous {
                    let slot = sequence % Self.capacity
                    if let old = transcriptSlots.updateValue(id, forKey: slot),
                       let expired = transcripts.removeValue(forKey: old) {
                        decidedSources.remove(expired.sequence)
                        if let start = expired.start { retiredTranscriptStart = max(retiredTranscriptStart ?? start, start) }
                    }
                }
                transcripts[id] = Transcript(sequence: sequence, start: event.start_ms)
                return .transcript(sequence: sequence, delta: delta, at: at)
            case "session.delegation.created":
                return .delegation(at)
            case "decision.event":
                guard question != nil else { return nil }
                return decision(event, at: at)
            default:
                return nil
            }
        }

        private mutating func decision(_ event: ServerEvent, at: ContinuousClock.Instant) -> Observation {
            guard let id = event.event_id, !id.isEmpty, id.utf8.count <= 512 else {
                return .rejected(.invalidAnswer)
            }
            guard decisionIDs.insert(id).inserted else { return .rejected(.duplicate) }
            if continuous {
                decisionCount += 1
                let slot = decisionCount % Self.capacity
                if let old = decisionSlots.updateValue(id, forKey: slot) { decisionIDs.remove(old) }
            }
            // The service assigns a trigger ID per firing. The input event type and unique question
            // identify the one configured trigger, while a delegation result has a delegation ID.
            guard event.delegation_id == nil, let trigger = event.trigger_id, !trigger.isEmpty,
                  event.source_event_type == inputDelta else { return .rejected(.wrongTrigger) }
            guard let id = event.source_event_id, let source = transcripts[id] else { return .rejected(.unknownSource) }
            let sequence = source.sequence
            guard event.event?.type == "decision.completed", let answers = event.event?.decision?.answers,
                  answers.count == 1, let answer = answers.first, answer.type == "choice",
                  answer.name == question else { return .rejected(.wrongTrigger) }
            guard let choice = answer.choice, choice == "yes" || choice == "no" else { return .rejected(.invalidAnswer) }
            guard decidedSources.insert(sequence).inserted else { return .rejected(.duplicate) }
            guard sequence >= latestDecision else { return .rejected(.stale) }
            latestDecision = sequence
            return .decision(source: sequence, affirmative: choice == "yes", at: at)
        }
    }
}
