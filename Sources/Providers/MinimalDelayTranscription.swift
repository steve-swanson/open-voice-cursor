import Foundation

/// A transcription-only Realtime session. Commits bound the audio buffer. Final text only reconciles earlier deltas.
struct MinimalDelayTranscription: Sendable {
    private typealias Failure = ContinuousVoiceInput.Failure
    private static let model = "gpt-live-transcribe"
    private static let sampleRate = 24_000
    let audio: any AudioSource
    let socket: any TranscriptionSocket

    func run(stopping: AsyncStream<Void>, handshakeTimeout: Duration,
             progressTimeout: Duration = .seconds(8),
             captureTimeout: Duration = .seconds(8),
             level: @escaping @Sendable (Double) async -> Void,
             receive: @escaping @Sendable (LiveHandsFreeInput.Observation) async -> Void,
             stalled: @escaping @Sendable (ContinuousVoiceInput.Failure) async -> Void = { _ in }) async throws {
        try await withTaskCancellationHandler {
            defer { socket.close() }
            try await start(timeout: handshakeTimeout)
            try Task.checkCancellation()
            let frames: AsyncStream<Data>
            do { frames = try audio.start() } catch { throw Failure.microphone }
            let progress = Progress(timeout: progressTimeout, captureTimeout: captureTimeout)
            await receive(.ready(.now))
            try await withThrowingTaskGroup(of: Void.self) { group in
                defer {
                    audio.stop()
                    group.cancelAll()
                    socket.close()
                }
                group.addTask { try await send(frames, progress: progress, level: level, receive: receive) }
                group.addTask { try await read(progress: progress, receive: receive) }
                group.addTask {
                    while true {
                        try await Task.sleep(for: min(.milliseconds(100), progressTimeout, captureTimeout))
                        if let failure = progress.failure {
                            throw failure
                        }
                    }
                }
                group.addTask {
                    for await _ in stopping { break }
                    try Task.checkCancellation()
                }
                do { _ = try await group.next() }
                catch {
                    // Fence pending speech on the caller before waiting for socket or capture cleanup.
                    if let failure = error as? Failure { await stalled(failure) }
                    throw error
                }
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

    private func send(_ frames: AsyncStream<Data>, progress: Progress,
                      level: @escaping @Sendable (Double) async -> Void,
                      receive: @escaping @Sendable (LiveHandsFreeInput.Observation) async -> Void) async throws {
        var turn = AudioTurn()
        var sentAudio = false
        for await frame in frames {
            try Task.checkCancellation()
            guard !frame.isEmpty, frame.count.isMultiple(of: 2), frame.count <= Self.sampleRate * 2 else {
                throw Failure.invalidPCM
            }
            progress.receivedFrame()
            let rms = AudioLevel.rms(frame)
            let samples = frame.count / 2
            try turn.add(samples: samples, level: rms)
            await level(rms)
            try Task.checkCancellation()
            try await write(TranscriptionProtocol.append(frame), progress: progress)
            if !sentAudio {
                sentAudio = true
                await receive(.progress(.audioSent))
            }
            if let stage = progress.addAudio(samples: samples, active: rms > AudioTurn.normalQuiet) {
                await receive(.progress(stage))
            }
            if turn.canCommit(recentWords: progress.hasRecentWords),
               progress.reserveCommit(audible: turn.audibleAtBreak) {
                try Task.checkCancellation()
                try await write(TranscriptionProtocol.commit, progress: progress)
                await receive(.progress(.commitSent))
                turn = AudioTurn()
            }
        }
        try Task.checkCancellation()
        throw Failure.audioEnded
    }

    private func write(_ event: String, progress: Progress) async throws {
        progress.beginWrite()
        try await socket.send(event)
        if let failure = progress.failure { throw failure }
        progress.finishWrite()
    }

    private struct AudioTurn {
        static let normalQuiet = 0.01
        private static let softFloor = 0.004
        private static let quietDuration = 3 * sampleRate / 4
        private var samples = 0
        private var normalQuietSamples = 0
        private var softQuietSamples = 0
        private var softRun = 0
        private var softPeak = 0.0
        private var heardNormal = false
        private var heardSoft = false

        // Steady low audio can reach the periodic flush. Soft audio counts for feedback
        // only when a sustained rise was followed by a break.
        var audibleAtBreak: Bool { heardNormal || (heardSoft && softQuietSamples >= Self.quietDuration) }

        mutating func add(samples count: Int, level: Double) throws {
            samples += count
            guard samples <= 120 * sampleRate else { throw Failure.audioLimit }
            // After ordinary speech, use the ordinary quiet threshold so room hum can still end the turn.
            if level > Self.normalQuiet {
                heardNormal = true
                normalQuietSamples = 0
                return
            }
            normalQuietSamples += count
            guard !heardNormal else { return }

            // For soft-only turns, require sustained activity and a subsequent drop in level.
            // A short weak blip is insufficient evidence to request an early commit.
            if level > max(Self.softFloor, softPeak * 0.65) {
                softRun += count
                softPeak = max(level, softPeak)
                softQuietSamples = 0
                if softRun >= 2 * sampleRate / 5 { heardSoft = true }
            } else {
                softQuietSamples += count
                softRun = 0
                if !heardSoft { softPeak = 0 }
            }
        }

        func canCommit(recentWords: Bool) -> Bool {
            if heardNormal { return normalQuietSamples >= Self.quietDuration }
            if heardSoft, softQuietSamples >= Self.quietDuration { return true }
            return samples >= 20 * sampleRate && normalQuietSamples >= Self.quietDuration && !recentWords
        }
    }

    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private let timeout: Duration
        private let captureTimeout: Duration
        private var lastFrame = ContinuousClock.now
        private var lastWords: ContinuousClock.Instant?
        private var writing: ContinuousClock.Instant?
        private var committing: ContinuousClock.Instant?
        private var audibleCommit = false
        private var activeSamples = 0
        private var quietSamples = 0
        private var reported = false

        init(timeout: Duration, captureTimeout: Duration) {
            self.timeout = timeout
            self.captureTimeout = captureTimeout
        }

        var commitOutstanding: Bool { lock.withLock { committing != nil } }
        var hasRecentWords: Bool {
            lock.withLock { lastWords.map { $0.duration(to: .now) < .milliseconds(750) } == true }
        }

        func receivedFrame() { lock.withLock { lastFrame = .now } }
        func beginWrite() { lock.withLock { writing = .now } }
        func finishWrite() { lock.withLock { writing = nil } }

        func reserveCommit(audible: Bool) -> Bool {
            lock.withLock {
                guard committing == nil else { return false }
                committing = .now
                audibleCommit = audible
                return true
            }
        }

        var failure: Failure? {
            lock.withLock {
                let now = ContinuousClock.now
                if let writing, writing.duration(to: now) >= timeout { return .audioSendStalled }
                if let committing, committing.duration(to: now) >= timeout { return .commitStalled }
                if writing == nil, lastFrame.duration(to: now) >= captureTimeout { return .captureStalled }
                return nil
            }
        }

        func finishCommit(hasWords: Bool) -> Bool {
            lock.withLock {
                committing = nil
                guard audibleCommit, !hasWords, !reported else { return false }
                (reported, quietSamples) = (true, 0)
                return true
            }
        }

        func addAudio(samples: Int, active: Bool) -> ContinuousVoiceInput.Progress? {
            lock.withLock {
                if active {
                    quietSamples = 0
                    guard !reported else { return nil }
                    activeSamples += samples
                    guard activeSamples >= 2 * sampleRate else { return nil }
                    reported = true
                    return .audioWithoutWords
                } else {
                    quietSamples += samples
                    guard quietSamples >= 2 * sampleRate else { return nil }
                    let wasReported = reported
                    (activeSamples, quietSamples, reported) = (0, 0, false)
                    return wasReported ? .audioQuiet : nil
                }
            }
        }

        func heardWords() {
            lock.withLock {
                lastWords = .now
                (activeSamples, quietSamples, reported) = (0, 0, false)
            }
        }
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

    private func read(progress: Progress,
                      receive: @escaping @Sendable (LiveHandsFreeInput.Observation) async -> Void) async throws {
        var receipts = Receipts()
        var sequence = 0
        while !Task.isCancelled {
            let raw = try await socket.receive()
            try Task.checkCancellation()
            if let failure = progress.failure { throw failure }
            let event = try Self.decode(raw)
            if event.type == "session.updated" { try Self.validateSettings(raw) }
            for emission in try receipts.read(event, progress: progress) {
                try Task.checkCancellation()
                switch emission {
                case .delta(let delta):
                    if VoiceTranscript.hasWords(delta) { progress.heardWords() }
                    sequence += 1
                    await receive(.transcript(sequence: sequence, delta: delta, at: .now))
                case .itemEnded:
                    await receive(.progress(.itemReconciled))
                    await receive(.transcriptItemEnded)
                case .commitAcknowledged:
                    await receive(.progress(.commitAcknowledged))
                case .emptyAudibleItem:
                    await receive(.progress(.audioWithoutWords))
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
        case delta(String), itemEnded, commitAcknowledged, emptyAudibleItem
    }

    private struct Receipts {
        private var events: Set<String> = []
        private var retired: Set<String> = []
        private var current: Item?
        private var closing: Item?
        private var lastCommitted: String?
        private var lastEmitted: String?
        private var endsInSpace = false

        mutating func read(_ event: Event, progress: Progress) throws -> [Emission] {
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
                guard progress.commitOutstanding, closing == nil, current == nil || current?.id == id,
                      event.previous_item_id == nil || event.previous_item_id == lastCommitted
                else { throw Failure.invalidTranscript }
                closing = current ?? Item(id: id)
                current = nil
                lastCommitted = id
                return [.commitAcknowledged]
            default:
                guard let closing, closing.id == id, let transcript = event.transcript,
                      closing.text.trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(
                        transcript.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
                else { throw Failure.invalidTranscript }
                retired.insert(id)
                self.closing = nil
                var emitted: [Emission] = [.itemEnded]
                if progress.finishCommit(hasWords: VoiceTranscript.hasWords(transcript)) { emitted.append(.emptyAudibleItem) }
                guard let successor = current else { return emitted }
                current?.withheld.removeAll()
                return emitted + successor.withheld.flatMap { emit($0, item: successor.id) }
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
