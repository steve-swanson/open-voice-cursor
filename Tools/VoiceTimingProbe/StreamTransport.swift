import Foundation
import LiveBrain
import Providers

struct ProbeInbox: Sendable {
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

/// Feeds the real VoiceInput prescribed segmentation, either one final per clause or one final for the stream.
final class ScriptedTranscription: TranscriptionSocket, @unchecked Sendable {
    private let inbox = ProbeInbox()
    private let finals: [(start: Int, end: Int, speech: String)]
    // The VoiceInput upload task calls send serially.
    private var bytes = 0
    private var next = 0
    private var speaking = false

    init(_ stimulus: ContinuousStimulus, combined: Bool = false) {
        let clauses = stimulus.scenario.clauses
        if combined {
            finals = [(stimulus.starts[0], stimulus.ends[clauses.count - 1], clauses.joined(separator: " "))]
        } else {
            finals = zip(zip(stimulus.starts, stimulus.ends), clauses).map { ($0.0, $0.1, $1) }
        }
    }

    func send(_ text: String) async throws {
        guard let event = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        if event["type"] as? String == "session.update" {
            try inbox.push(["type": "session.updated"])
        }
        guard event["type"] as? String == "input_audio_buffer.append",
              let audio = event["audio"] as? String, let pcm = Data(base64Encoded: audio) else { return }
        bytes += pcm.count
        while next < finals.count {
            let (start, end, speech) = finals[next]
            let id = "clause-\(next + 1)"
            // Model a short delay before VAD notices the next turn. This is a fixture parameter.
            let detected = start + min(Signal.bytesPerSecond * 180 / 1000, (end - start) / 3)
            if !speaking, bytes >= detected {
                try inbox.push(["type": "input_audio_buffer.speech_started", "item_id": id])
                try inbox.push(["type": "conversation.item.input_audio_transcription.delta", "item_id": id,
                                "delta": String(speech.prefix(while: { !$0.isWhitespace }))])
                speaking = true
            }
            guard speaking, bytes >= end else { return }
            try inbox.push(["type": "input_audio_buffer.speech_stopped", "item_id": id])
            try inbox.push(["type": "input_audio_buffer.committed", "item_id": id])
            try inbox.push(["type": "conversation.item.input_audio_transcription.completed", "item_id": id,
                            "transcript": speech])
            speaking = false
            next += 1
        }
    }

    func receive() async throws -> String { try await inbox.receive() }
    func ping(_ pong: @escaping @Sendable (Error?) -> Void) { pong(nil) }
    func close() { inbox.close() }
}

/// The paid path bounds response.create attempts and never falls back to HTTPS.
/// The fake plans from current instructions and continues its own unsent commands.
final class ProbePlanner: ResponsesChannel, @unchecked Sendable {
    static let shortBudget = 6
    private static let commandLimit: Int = {
        let options = LiveOptions()
        return min(options.maxCommandsPerTurn, options.profile.maxCommandsPerTurn)
    }()

    private let socket: (any ResponsesChannel)?
    private let inbox = ProbeInbox()
    private let observer: StreamObserver
    private let scenario: StreamScenario
    private let paidBudget: Int
    private let preparation: Bool
    private let lock = NSLock()
    private var connections = 0
    private var number = 0
    private var closed = false
    private var run: Int?
    private var unsent: [String: [String]] = [:]

    convenience init(key: String?, observer: StreamObserver, scenario: StreamScenario = .five, multiStep: Bool = false,
                     preparation: Bool = false) throws {
        try self.init(socket: key.map { try ResponsesSocket(apiKey: $0) }, observer: observer, scenario: scenario,
                      multiStep: multiStep, preparation: preparation)
    }

    init(socket: (any ResponsesChannel)?, observer: StreamObserver, scenario: StreamScenario = .five, multiStep: Bool = false,
         preparation: Bool = false) {
        precondition(!multiStep || scenario == .short)
        self.socket = socket
        self.observer = observer
        self.scenario = scenario
        self.preparation = preparation
        paidBudget = multiStep ? Self.shortBudget : 1
    }

    func connect() throws -> any ResponsesChannel {
        try lock.withLock {
            guard !closed, connections == 0 else { throw ProviderError.streamEnded }
            connections += 1
            return self
        }
    }

    func opened() async throws { try await socket?.opened() }

    func beginRun(_ id: Int) {
        lock.withLock {
            guard run != id else { return }
            run = id
            unsent.removeAll()
        }
    }

    func send(_ text: String) async throws {
        guard let request = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              request["type"] as? String == "response.create",
              let lane = request["stream_id"] as? String else {
            throw ProviderError.invalidResponse("Unexpected planner request.")
        }
        let input = request["input"] as? [[String: Any]] ?? []
        let labels = Self.currentLabels(in: input, scenario: scenario)
        let (response, commands) = try lock.withLock {
            if preparation {
                guard number == 0 else { throw ProviderError.cancelled }
                number += 1
                guard observer.preparationSend() else { throw ProviderError.cancelled }
                let response = "probe-prepared"
                let commands = socket == nil ? scriptedCommands(labels, input: input, response: response, parent: nil) : []
                return (response, commands)
            }
            if socket != nil, number >= paidBudget {
                observer.plannerCapped()
                throw ProviderError.cancelled
            }
            guard !closed, number < 24 else { throw ProviderError.cancelled }
            number += 1
            observer.request(labels)
            let response = "probe-\(number)"
            let commands = socket == nil ? scriptedCommands(labels, input: input, response: response,
                                                             parent: request["previous_response_id"] as? String) : []
            return (response, commands)
        }
        if let socket {
            do { try await socket.send(text) } catch {
                if !preparation { observer.reason("planner_send_" + ProviderError.from(error).code) }
                throw error
            }
            if !preparation { observer.sent() }
            return
        }

        try inbox.push(["type": "response.output_text.delta", "stream_id": lane, "item_id": response,
                        "content_index": 0, "delta": (commands + [""]).joined(separator: "\n")])
        let terminal = preparation ? ["id": response, "status": "completed"] : ["id": response]
        try inbox.push(["type": "response.completed", "stream_id": lane, "response": terminal])
        if !preparation { observer.sent() }
    }

    // Called under the planner lock so a run change cannot race with consuming a remainder.
    private func scriptedCommands(_ labels: [BrowserStep], input: [[String: Any]], response: String,
                                  parent: String?) -> [String] {
        let previous = parent.flatMap { unsent.removeValue(forKey: $0) }
        let tail = Self.historyBeforeScreen(input).last
        var commands = labels.flatMap(\.commands)
        let limit = Self.commandLimit
        if let previous, tail?["role"] as? String == "user", let results = tail?["content"] as? String,
           Self.acknowledgesBatch(results, count: limit) {
            commands = previous
        }
        if commands.count >= limit {
            if commands.count > limit { unsent[response] = Array(commands.dropFirst(limit)) }
            return Array(commands.prefix(limit))
        }
        return commands + ["done"]
    }

    private static func historyBeforeScreen(_ input: [[String: Any]]) -> ArraySlice<[String: Any]> {
        input.last?["content"] is [[String: Any]] ? input.dropLast() : input[...]
    }

    // LiveBrain only chains within a run. Require the results for the entire preceding batch before
    // continuing it. A new instruction, verification turn or refused input invalidates the remainder.
    private static func acknowledgesBatch(_ text: String, count: Int) -> Bool {
        guard text.hasPrefix("Results:\n") else { return false }
        let lines = text.split(separator: "\n").dropFirst()
        return lines.count == count && lines.allSatisfy { $0.first == "#" && $0.hasSuffix(": sent") }
    }

    /// Current instructions are the trailing run of instruction messages before the current screen.
    /// Earlier history and verification prompts cannot supply commands. Preserve per-message order and repeats.
    static func currentLabels(in input: [[String: Any]], scenario: StreamScenario = .five) -> [BrowserStep] {
        let history = historyBeforeScreen(input)
        let latest = history.reversed().prefix { message in
            guard message["role"] as? String == "user", let body = message["content"] as? String else { return false }
            return body.hasPrefix("Instruction: ") || body.hasPrefix("New words from the user: ")
        }
        return latest.reversed().flatMap { BrowserStep.labels(in: $0["content"] as? String ?? "", scenario: scenario) }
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
            unsent.removeAll()
            return true
        }
        if first { socket?.close(); inbox.close() }
    }
}
