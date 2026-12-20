import Foundation

/// A transcription-only Realtime session. Commits bound the audio buffer. Final text only reconciles earlier deltas.
struct MinimalDelayTranscription: Sendable {
    private typealias Failure = ContinuousVoiceInput.Failure
    private static let model = "gpt-live-transcribe"
    private static let sampleRate = 24_000
    let audio: any AudioSource
    let socket: any TranscriptionSocket

    func run(stopping: AsyncStream<Void>, handshakeTimeout: Duration,
             level: @escaping @Sendable (Double) async -> Void,
             receive: @escaping @Sendable (LiveHandsFreeInput.Observation) async -> Void) async throws {
        try await withTaskCancellationHandler {
            defer { socket.close() }
            try await start(timeout: handshakeTimeout)
            try Task.checkCancellation()
            let frames: AsyncStream<Data>
            do { frames = try audio.start() } catch { throw Failure.microphone }
            let commit = CommitReceipt()
            await receive(.ready(.now))
            try await withThrowingTaskGroup(of: Void.self) { group in
                defer {
                    audio.stop()
                    group.cancelAll()
                    socket.close()
                }
                group.addTask { try await send(frames, commit: commit, level: level) }
                group.addTask { try await read(commit: commit, receive: receive) }
                group.addTask {
                    for await _ in stopping { break }
                    try Task.checkCancellation()
                }
                _ = try await group.next()
            }
        } onCancel: {
            socket.close()
        }
    }

    private func start(timeout: Duration) async throws {
        let id = UUID().uuidString
        let update = TranscriptionProtocol.json([
            "type": "session.update", "event_id": id,
            "session": ["type": "transcription", "audio": ["input": [
                "format": ["type": "audio/pcm", "rate": Self.sampleRate] as [String: Any],
                "transcription": ["model": Self.model, "delay": "minimal"],
                "turn_detection": NSNull(),
            ]]] as [String: Any],
        ])
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await socket.send(update)
                while !Task.isCancelled {
                    let raw = try await socket.receive()
                    let event = try Self.decode(raw)
                    switch event.type {
                    case "session.updated":
                        if let client = event.client_event_id, client != id { throw Failure.invalidTranscript }
                        try Self.validateSettings(raw)
                        return
                    case "session.created", "rate_limits.updated": continue
                    case "error": throw Failure.providerError
                    default: throw Failure.invalidTranscript
                    }
                }
                throw CancellationError()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw Failure.handshakeTimeout
            }
            defer { group.cancelAll() }
            do { _ = try await group.next() }
            catch {
                socket.close()
                throw error
            }
        }
    }

    private static func validateSettings(_ raw: String) throws {
        guard let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let session = object["session"] as? [String: Any], session["type"] as? String == "transcription",
              let audio = session["audio"] as? [String: Any], let input = audio["input"] as? [String: Any],
              let format = input["format"] as? [String: Any], format["type"] as? String == "audio/pcm",
              format["rate"] as? Int == sampleRate,
              let transcription = input["transcription"] as? [String: Any], transcription["model"] as? String == model,
              transcription["delay"] == nil || transcription["delay"] as? String == "minimal",
              input["turn_detection"] == nil || input["turn_detection"] is NSNull
        else { throw Failure.invalidTranscript }
    }

    private func send(_ frames: AsyncStream<Data>, commit: CommitReceipt,
                      level: @escaping @Sendable (Double) async -> Void) async throws {
        var turn = AudioTurn()
        for await frame in frames {
            try Task.checkCancellation()
            guard !frame.isEmpty, frame.count.isMultiple(of: 2), frame.count <= Self.sampleRate * 2 else {
                throw Failure.invalidPCM
            }
            try commit.checkDeadline()
            let rms = AudioLevel.rms(frame)
            try turn.add(samples: frame.count / 2, level: rms)
            await level(rms)
            try Task.checkCancellation()
            try await socket.send(TranscriptionProtocol.append(frame))
            if turn.canCommit, commit.reserve() {
                try Task.checkCancellation()
                try await socket.send(TranscriptionProtocol.commit)
                turn = AudioTurn()
            }
        }
        try Task.checkCancellation()
        throw Failure.audioEnded
    }

    private struct AudioTurn {
        private var samples = 0
        private var quietSamples = 0
        private var heardSound = false

        mutating func add(samples count: Int, level: Double) throws {
            samples += count
            // This conservative quiet check only controls transport commits. It never authorizes an action.
            if level <= 0.01 {
                quietSamples += count
            } else {
                heardSound = true
                quietSamples = 0
            }
            guard samples <= 120 * sampleRate else { throw Failure.audioLimit }
        }

        var canCommit: Bool {
            quietSamples >= 3 * sampleRate / 4 && (heardSound || samples >= 20 * sampleRate)
        }
    }

    private final class CommitReceipt: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: ContinuousClock.Instant?

        var outstanding: Bool { lock.withLock { pending != nil } }

        func reserve() -> Bool {
            lock.withLock {
                guard pending == nil else { return false }
                pending = .now
                return true
            }
        }

        func checkDeadline() throws {
            try lock.withLock {
                if let pending, pending.duration(to: .now) >= .seconds(8) { throw Failure.providerError }
            }
        }

        func finish() { lock.withLock { pending = nil } }
    }

    private static let deltaType = TranscriptionProtocol.eventPrefix + "delta"
    private static let completedType = TranscriptionProtocol.eventPrefix + "completed"
    private static let failedType = TranscriptionProtocol.eventPrefix + "failed"

    private struct Event: Decodable {
        let type: String
        let event_id: String?
        let client_event_id: String?
        let item_id: String?
        let previous_item_id: String?
        let content_index: Int?
        let delta: String?
        let transcript: String?
    }

    private static func decode(_ raw: String) throws -> Event {
        guard raw.utf8.count <= 131_072,
              let event = try? JSONDecoder().decode(Event.self, from: Data(raw.utf8))
        else { throw Failure.invalidTranscript }
        return event
    }

    private func read(commit: CommitReceipt,
                      receive: @escaping @Sendable (LiveHandsFreeInput.Observation) async -> Void) async throws {
        var receipts = Receipts()
        var sequence = 0
        while !Task.isCancelled {
            let raw = try await socket.receive()
            try Task.checkCancellation()
            let event = try Self.decode(raw)
            if event.type == "session.updated" { try Self.validateSettings(raw) }
            for emission in try receipts.read(event, commit: commit) {
                try Task.checkCancellation()
                switch emission {
                case .delta(let delta):
                    sequence += 1
                    await receive(.transcript(sequence: sequence, delta: delta, at: .now))
                case .itemEnded:
                    await receive(.transcriptItemEnded)
                }
            }
        }
        throw CancellationError()
    }

    private struct Item {
        let id: String
        var text = ""
        var withheld: [String] = []

        mutating func add(_ delta: String, withhold: Bool) throws {
            guard delta.utf8.count <= 16_384 - text.utf8.count else { throw Failure.transcriptLimit }
            text += delta
            if withhold { withheld.append(delta) }
        }
    }

    private enum Emission {
        case delta(String), itemEnded
    }

    private struct Receipts {
        private var events: Set<String> = []
        private var retired: Set<String> = []
        private var current: Item?
        private var closing: Item?
        private var lastCommitted: String?
        private var lastEmitted: String?
        private var endsInSpace = false

        mutating func read(_ event: Event, commit: CommitReceipt) throws -> [Emission] {
            switch event.type {
            case "error": throw Failure.providerError
            case "input_audio_buffer.speech_started", "input_audio_buffer.speech_stopped":
                throw Failure.invalidTranscript
            case deltaType, completedType, failedType, "input_audio_buffer.committed": break
            default: return []
            }
            guard let id = event.item_id, !id.isEmpty, id.utf8.count <= 256,
                  let eventID = event.event_id, !eventID.isEmpty, eventID.utf8.count <= 256,
                  event.content_index == nil || event.content_index == 0
            else { throw Failure.invalidTranscript }
            if events.contains(eventID) || retired.contains(id) { return [] }
            // A full receipt table ends the stream instead of letting an evicted replay become new speech.
            guard events.count < 32_768 else { throw Failure.transcriptLimit }
            events.insert(eventID)
            switch event.type {
            case failedType: throw Failure.providerError
            case deltaType:
                guard let delta = event.delta else { throw Failure.invalidTranscript }
                guard !delta.isEmpty else { return [] }
                if closing?.id == id {
                    try closing?.add(delta, withhold: false)
                    return emit(delta, item: id)
                }
                if current == nil { current = Item(id: id) }
                guard current?.id == id else { throw Failure.invalidTranscript }
                try current?.add(delta, withhold: closing != nil)
                return closing == nil ? emit(delta, item: id) : []
            case "input_audio_buffer.committed":
                if closing?.id == id { return [] }
                guard commit.outstanding, closing == nil, current == nil || current?.id == id,
                      event.previous_item_id == nil || event.previous_item_id == lastCommitted
                else { throw Failure.invalidTranscript }
                closing = current ?? Item(id: id)
                current = nil
                lastCommitted = id
                return []
            default:
                guard let closing, closing.id == id, let transcript = event.transcript,
                      closing.text.trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(
                        transcript.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
                else { throw Failure.invalidTranscript }
                retired.insert(id)
                self.closing = nil
                commit.finish()
                guard let successor = current else { return [.itemEnded] }
                current?.withheld.removeAll()
                return [.itemEnded] + successor.withheld.flatMap { emit($0, item: successor.id) }
            }
        }

        private mutating func emit(_ delta: String, item: String) -> [Emission] {
            // Between acknowledged audio turns, keep adjacent items distinct. Within an item,
            // individual deltas can split a word and are always passed through byte-for-byte.
            let needsSpace = lastEmitted != nil && lastEmitted != item && !endsInSpace
                && delta.first?.isWhitespace == false
            lastEmitted = item
            endsInSpace = delta.last?.isWhitespace == true
            return [.delta(needsSpace ? " " + delta : delta)]
        }
    }
}
