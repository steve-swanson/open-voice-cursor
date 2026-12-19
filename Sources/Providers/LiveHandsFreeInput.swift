import Foundation

/// Read-only GPT-Live input for the developer timing probe. No speech target or audio output.
package struct LiveHandsFreeInput: Sendable {
    package static let endpoint = URL(string: "wss://api.openai.com/v1/live/sessions")!
    private static let inputDelta = "session.input_transcript.delta"
    private static let question = "blank_browser_tab_request"

    package enum Rejection: String, Sendable {
        case duplicate, wrongTrigger, unknownSource, stale, invalidAnswer, undecodedEvent
    }

    package enum Observation: Sendable {
        case ready(ContinuousClock.Instant)
        case transcript(sequence: Int, delta: String, at: ContinuousClock.Instant)
        case delegation(ContinuousClock.Instant)
        case decision(source: Int, affirmative: Bool, at: ContinuousClock.Instant)
        case rejected(Rejection)
    }

    package enum Failure: String, Error {
        case handshakeTimeout, trialTimeout, providerError, closedEarly, invalidPCM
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
        try await withTaskCancellationHandler {
            defer { socket.close() }
            try await start(within: handshakeTimeout)
            try Task.checkCancellation()
            let frames = try audio.start()
            defer { audio.stop() }
            try await withThrowingTaskGroup(of: Void.self) { group in
                defer {
                    group.cancelAll()
                    socket.close()
                }
                group.addTask {
                    for await frame in frames {
                        try Task.checkCancellation()
                        guard !frame.isEmpty, frame.count.isMultiple(of: 2) else { throw Failure.invalidPCM }
                        try await socket.send(TranscriptionProtocol.json([
                            "type": "session.input_audio.append", "audio": frame.base64EncodedString(),
                        ]))
                    }
                    try Task.checkCancellation()
                    try await socket.send(TranscriptionProtocol.json(["type": "session.close"]))
                }
                group.addTask {
                    var receipts = Receipts()
                    while !Task.isCancelled {
                        let raw = try await socket.receive()
                        let at = ContinuousClock.now
                        try Task.checkCancellation()
                        guard let event = Self.decode(raw) else {
                            observe(.rejected(.undecodedEvent))
                            continue
                        }
                        switch event.type {
                        case "error": throw Failure.providerError
                        case "session.closed":
                            guard event.reason == "close_requested" else { throw Failure.closedEarly }
                            return
                        default:
                            if let receipt = receipts.read(event, at: at) { observe(receipt) }
                        }
                    }
                }
                group.addTask {
                    try await Task.sleep(for: trialTimeout)
                    throw Failure.trialTimeout
                }
                // Both the close command and the server's terminal event must complete.
                _ = try await group.next()
                _ = try await group.next()
            }
        } onCancel: {
            socket.close()
        }
    }

    private func start(within timeout: Duration) async throws {
        try await withThrowingTaskGroup(of: ContinuousClock.Instant.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                try await socket.send(Self.startMessage)
                while !Task.isCancelled {
                    let raw = try await socket.receive()
                    let at = ContinuousClock.now
                    switch Self.decode(raw)?.type {
                    case "session.started": return at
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
                if let at = try await group.next() { observe(.ready(at)) }
            } catch {
                socket.close()
                throw error
            }
        }
    }

    private static let startMessage = TranscriptionProtocol.json([
        "type": "session.start",
        "session": [
            "model": "gpt-live-1.2",
            "store": false,
            "speech_eagerness": "high",
            "audio": ["format": ["type": "audio/pcm", "rate": 24_000] as [String: Any]],
            "instructions": "Listen to the speaker. Delegate actionable requests to the client. Wait for the client and do not claim any action was performed.",
            "delegation": ["type": "client"],
            "triggers": [[
                "type": "decisions",
                "event_type": inputDelta,
                "decisions": ["questions": [[
                    "type": "choice",
                    "name": question,
                    "instructions": """
                    Do the speaker's latest words contain an affirmative, standalone request to open a blank browser tab?
                    Choose yes only for a complete request to open a blank tab. Choose no for ambiguous, negative,
                    hypothetical, quoted, or incomplete mentions and for requests to open a specific destination.
                    """,
                    "choices": [["value": "yes"], ["value": "no"]],
                ]] as [[String: Any]]],
            ] as [String: Any]],
        ] as [String: Any],
    ])

    private static func decode(_ raw: String) -> ServerEvent? {
        try? JSONDecoder().decode(ServerEvent.self, from: Data(raw.utf8))
    }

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
        private var transcripts: [String: Int] = [:]
        private var transcriptStart: Double?
        private var decisionIDs: Set<String> = []
        private var decidedSources: Set<Int> = []
        private var latestDecision = 0

        mutating func read(_ event: ServerEvent, at: ContinuousClock.Instant) -> Observation? {
            switch event.type {
            case inputDelta:
                guard let id = event.event_id, !id.isEmpty, let delta = event.delta, !delta.isEmpty,
                      transcripts[id] == nil else { return nil }
                if let start = event.start_ms {
                    if let transcriptStart, start < transcriptStart { return .rejected(.stale) }
                    transcriptStart = start
                }
                let sequence = transcripts.count + 1
                transcripts[id] = sequence
                return .transcript(sequence: sequence, delta: delta, at: at)
            case "session.delegation.created":
                return .delegation(at)
            case "decision.event":
                return decision(event, at: at)
            default:
                return nil
            }
        }

        private mutating func decision(_ event: ServerEvent, at: ContinuousClock.Instant) -> Observation {
            guard let id = event.event_id, !id.isEmpty else { return .rejected(.invalidAnswer) }
            guard decisionIDs.insert(id).inserted else { return .rejected(.duplicate) }
            // The service assigns a trigger ID per firing. The input event type and unique question
            // identify the one configured trigger, while a delegation result has a delegation ID.
            guard event.delegation_id == nil, let trigger = event.trigger_id, !trigger.isEmpty,
                  event.source_event_type == inputDelta else { return .rejected(.wrongTrigger) }
            guard let id = event.source_event_id, let sequence = transcripts[id] else { return .rejected(.unknownSource) }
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
