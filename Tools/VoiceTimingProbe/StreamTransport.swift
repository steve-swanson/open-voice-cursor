import Foundation
import Providers

private struct ProbeInbox: Sendable {
    private let messages: AsyncStream<String>
    private let out: AsyncStream<String>.Continuation

    init() { (messages, out) = AsyncStream.makeStream() }

    func push(_ event: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: event)
        out.yield(String(decoding: data, as: UTF8.self))
    }

    func receive() async throws -> String {
        for await message in messages { return message }
        throw ProviderError.streamEnded
    }

    func close() { out.finish() }
}

/// Feeds the real VoiceInput the protocol events of a synthetic service. Explicitly splits each fixture clause,
/// even on the gapless condition, so the offline run cannot establish a server's segmentation accuracy.
final class ScriptedTranscription: TranscriptionSocket, @unchecked Sendable {
    private let inbox = ProbeInbox()
    private let stimulus: ContinuousStimulus
    // The VoiceInput upload task calls send serially.
    private var bytes = 0
    private var next = 0
    private var speaking = false

    init(_ stimulus: ContinuousStimulus) { self.stimulus = stimulus }

    func send(_ text: String) async throws {
        guard let event = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        if event["type"] as? String == "session.update" {
            try inbox.push(["type": "session.updated"])
        }
        guard event["type"] as? String == "input_audio_buffer.append",
              let audio = event["audio"] as? String, let pcm = Data(base64Encoded: audio) else { return }
        bytes += pcm.count
        let steps = BrowserStep.allCases
        while next < steps.count {
            let start = stimulus.starts[next], end = stimulus.ends[next], id = "clause-\(next + 1)"
            // Model a short delay before VAD notices the next turn. This is a fixture parameter.
            let detected = start + min(Signal.bytesPerSecond * 180 / 1000, (end - start) / 3)
            if !speaking, bytes >= detected {
                try inbox.push(["type": "input_audio_buffer.speech_started", "item_id": id])
                speaking = true
            }
            guard speaking, bytes >= end else { return }
            try inbox.push(["type": "input_audio_buffer.speech_stopped", "item_id": id])
            try inbox.push(["type": "input_audio_buffer.committed", "item_id": id])
            try inbox.push(["type": "conversation.item.input_audio_transcription.completed", "item_id": id,
                            "transcript": steps[next].speech])
            speaking = false
            next += 1
        }
    }

    func receive() async throws -> String { try await inbox.receive() }
    func ping(_ pong: @escaping @Sendable (Error?) -> Void) { pong(nil) }
    func close() { inbox.close() }
}

/// Same Responses connection boundary in both modes. Live mode permits exactly one response.create and
/// never falls back to HTTPS. The fake answers only labels present in LiveBrain's assembled request.
final class ProbePlanner: ResponsesChannel, @unchecked Sendable {
    private let socket: ResponsesSocket?
    private let inbox = ProbeInbox()
    private let observer: StreamObserver
    private let lock = NSLock()
    private var connections = 0
    private var number = 0
    private var closed = false

    init(key: String?, observer: StreamObserver) throws {
        self.socket = try key.map { try ResponsesSocket(apiKey: $0) }
        self.observer = observer
    }

    func connect() throws -> any ResponsesChannel {
        try lock.withLock {
            guard !closed, connections == 0 else { throw ProviderError.streamEnded }
            connections += 1
            return self
        }
    }

    func opened() async throws { try await socket?.opened() }

    func send(_ text: String) async throws {
        guard let request = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              request["type"] as? String == "response.create",
              let lane = request["stream_id"] as? String else {
            throw ProviderError.invalidResponse("Unexpected planner request.")
        }
        let input = request["input"] as? [[String: Any]] ?? []
        let labels = input.compactMap { message -> String? in
            guard message["role"] as? String == "user", let body = message["content"] as? String,
                  body.hasPrefix("Instruction: ") || body.hasPrefix("New words from the user: ") else { return nil }
            return body
        }.flatMap { BrowserStep.labels(in: $0) }
        let response = try lock.withLock {
            guard !closed, number < (socket == nil ? 24 : 1) else { throw ProviderError.cancelled }
            number += 1
            observer.request(labels)
            return "probe-\(number)"
        }
        if let socket {
            do { try await socket.send(text) } catch {
                observer.reason("planner_send_" + ProviderError.from(error).code)
                throw error
            }
            observer.sent()
            return
        }

        let completed = observer.evidence.completed
        let commands = BrowserStep.allCases.filter { labels.contains($0) && !completed.contains($0) }.flatMap(\.commands)
        try inbox.push(["type": "response.output_text.delta", "stream_id": lane, "item_id": response,
                        "content_index": 0, "delta": (commands + ["done", ""]).joined(separator: "\n")])
        try inbox.push(["type": "response.completed", "stream_id": lane, "response": ["id": response]])
        observer.sent()
    }

    func receive() async throws -> String {
        if let socket { return try await socket.receive() }
        return try await inbox.receive()
    }

    func ping(_ pong: @escaping @Sendable (Error?) -> Void) {
        if let socket { socket.ping(pong) } else { pong(nil) }
    }

    func close() {
        let first = lock.withLock {
            guard !closed else { return false }
            closed = true
            return true
        }
        if first { socket?.close(); inbox.close() }
    }
}
