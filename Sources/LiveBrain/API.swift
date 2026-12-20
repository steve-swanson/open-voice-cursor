import Foundation
import Providers

public struct LiveOptions: Sendable {
    public var provider: ModelProvider = .openAI
    public var model = "gpt-6.1-terra"
    public var effort = "low"
    public var tier = "fast"
    public var coordinates: CoordinateSpace = .standard
    private var customBaseURL: String?
    public var baseURL: String {
        get { customBaseURL ?? provider.baseURLString }
        set { customBaseURL = newValue }
    }
    /// Wait after the last input before taking the next frame.
    public var settle = 120.0
    /// How many requests one task may take. Nil, the default for OpenAI, is no limit.
    public var maxTurns: Int?
    /// With a limit, a turn that writes a note gives the task one more, up to here: reading a long page takes a turn per screen.
    public var maxTurnsWithNotes = 80
    /// How recent a check of the screen must be after a wait, as checks a second.
    /// Slower than the capture on purpose: `LiveScreen` takes up to 30 pictures a second for the look after a click.
    public var fps = 10.0
    public var maxCommandsPerTurn = 6

    public var profile: LiveProfile { LiveProfile.forProvider(provider, coordinates: coordinates) }

    public init(model: String? = nil) {
        if let model, !model.isEmpty { self.model = model }
    }

    public init(config: ProviderConfig) {
        self.init(model: config.model)
        provider = config.provider
        effort = config.effort.rawValue
        coordinates = config.coordinates
        let p = LiveProfile.forProvider(config.provider, coordinates: config.coordinates)
        maxTurns = p.defaultMaxTurns
        maxCommandsPerTurn = p.maxCommandsPerTurn
    }
}

/// One URLSession for every request, so they share its open HTTP/2 connection. It refuses redirects:
/// a task's picture and words go to the configured host or nowhere.
enum LiveAPI {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.urlCache = nil
        configuration.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: configuration, delegate: RedirectBlocker(), delegateQueue: nil)
    }()

    /// Ephemeral no-cookie, no-credential-store, redirect-refusing session with a 300 s timeout for local models.
    static let localSession: URLSession = URLSessionTransport.ephemeralSession(timeout: 300, direct: true)

    static func session(for provider: ModelProvider) -> URLSession {
        provider.requestTimeout > 60 ? localSession : session
    }

    static func body(options: LiveOptions, history: [[String: Any]], words: [String: Any]?, frame: LiveFrame,
                     focus: String = "", detail: FrameDetail? = nil, notes: String? = nil, earlier: [EarlierScreen] = [],
                     incremental: Bool = false) -> [String: Any] {
        let size = frame.geometry.pixels
        var content: [[String: Any]] = [
            ["type": "input_text", "text": "Current screen, \(Int(size.width)) x \(Int(size.height)) pixels:" + focus],
            ["type": "input_image", "image_url": frame.dataURL, "detail": "high"]]
        if let detail {
            let region = detail.region
            content += [["type": "input_text", "text": "The part \(Int(region.minX)) \(Int(region.minY)) \(Int(region.width)) \(Int(region.height)) "
                            + "of that screen in full resolution, to read only. Coordinates in commands stay those of the whole screen:"],
                        ["type": "input_image", "image_url": detail.dataURL, "detail": "high"]]
        }
        let screen: [String: Any] = ["role": "user", "content": content]
        // First, right after the fixed instructions: it only grows, so most of it stays in the prompt cache.
        var memory: [[String: Any]] = notes.map { [["role": "user", "content": $0]] } ?? []
        if !earlier.isEmpty {
            memory.append(["role": "user", "content": earlier.enumerated().flatMap { index, screen -> [[String: Any]] in
                [["type": "input_text", "text": "Earlier screen \(index + 1) of \(earlier.count), oldest first"
                    + (screen.app.map { ", with \($0) in front" } ?? "") + ". Only to read: it is not the current screen."],
                 ["type": "input_image", "image_url": screen.dataURL, "detail": "high"]]
            }])
        }
        var body: [String: Any] = ["model": options.model, "stream": true, "store": false,
                                   "instructions": incremental ? LivePrompt.incrementalInstructions : LivePrompt.instructions,
                                   "input": memory + history + [words, screen].compactMap { $0 }, "reasoning": ["effort": options.effort]]
        // Check Model has already found out whether this host takes the tier for this model.
        if !TierMemory.isUnsupported(TierMemory.key(host: URL(string: options.baseURL)?.host, model: options.model)) {
            body["service_tier"] = options.tier
        }
        return body
    }

    static func request(options: LiveOptions, key: String, body: [String: Any]) throws -> URLRequest {
        guard let url = URL(string: options.baseURL + "/responses") else { throw CommandError(message: "bad base URL") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = options.provider.requestTimeout
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// Builds a Chat Completions JSON body directly from per-turn state for local models.
    /// Sends only the current screenshot (no earlier screens or detail crop) and omits `reasoning`, `service_tier`, and `store`.
    /// Joins neighbouring messages of one role into one. Some chat templates accept only alternating user and
    /// assistant turns, and the instruction, the results of the last command and the screenshot are all from the user.
    static func mergedTurns(_ messages: [[String: Any]]) -> [[String: Any]] {
        func parts(_ content: Any?) -> [[String: Any]] {
            if let text = content as? String { return [["type": "text", "text": text]] }
            return content as? [[String: Any]] ?? []
        }
        var merged: [[String: Any]] = []
        for message in messages {
            if let last = merged.last, let role = message["role"] as? String, role != "system", last["role"] as? String == role {
                merged[merged.count - 1]["content"] = parts(last["content"]) + parts(message["content"])
            } else {
                merged.append(message)
            }
        }
        return merged
    }

    /// Tells the task so far as one text: what the user said and each command already run with its result, oldest first.
    /// A small model copies the numbers of its own earlier replies and clicks the same point again, so the commands are
    /// listed without their coordinates and the request carries no assistant turn.
    static func taskLog(_ history: [[String: Any]]) -> String {
        var lines: [String] = []
        var awaitsResult = false
        for item in history {
            let text = item["content"] as? String
                ?? (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            guard !text.isEmpty else { continue }
            if item["role"] as? String == "assistant" {
                lines += text.split(separator: "\n").map { "You ran: " + withoutPoint(String($0)) }
                awaitsResult = true
            } else if awaitsResult, text.hasPrefix("Results:\n") {
                let results = text.dropFirst("Results:\n".count).split(separator: "\n").map { line -> Substring in
                    // "#1 click: sent" reads as "click: sent": the number counts lines of a reply the model no longer sees.
                    guard line.hasPrefix("#"), let space = line.firstIndex(of: " "),
                          line[line.index(after: line.startIndex)..<space].allSatisfy(\.isNumber) else { return line }
                    return line[line.index(after: space)...]
                }
                lines[lines.count - 1] += " -> " + results.joined(separator: " ")
                awaitsResult = false
            } else {
                lines.append(text)
                awaitsResult = false
            }
        }
        return lines.joined(separator: "\n")
    }

    /// A command line without the point it acted on: "click 512 300 double" becomes "click double".
    static func withoutPoint(_ line: String) -> String {
        var words = line.split(separator: " ").map(String.init)
        guard let spec = CommandSpec.all.first(where: { $0.name == words.first }) else { return line }
        let points = spec.params.prefix { ["x", "y", "to_x", "to_y"].contains($0.name) }.count
        guard points > 0 else { return line }
        words.removeSubrange(1..<min(1 + points, words.count))
        return words.joined(separator: " ")
    }

    static func chatBody(options: LiveOptions, history: [[String: Any]], frame: LiveFrame, focus: String = "") -> [String: Any] {
        let profile = options.profile
        var messages: [[String: Any]] = [
            ["role": "system", "content": profile.instructions],
        ]
        for item in profile.sendsTaskLog ? [["role": "user", "content": taskLog(history)]] : history {
            guard let role = item["role"] as? String else { continue }
            if let text = item["content"] as? String {
                if !text.isEmpty { messages.append(["role": role, "content": text]) }
            } else if let parts = item["content"] as? [[String: Any]] {
                let converted: [[String: Any]] = parts.compactMap { part in
                    switch part["type"] as? String {
                    case "input_text", "text":
                        return (part["text"] as? String).map { ["type": "text", "text": $0] }
                    case "input_image":
                        return (part["image_url"] as? String).map { ["type": "image_url", "image_url": ["url": $0]] }
                    case "image_url":
                        return part
                    default:
                        return nil
                    }
                }
                if !converted.isEmpty { messages.append(["role": role, "content": converted]) }
            }
        }
        let size = frame.geometry.pixels
        // With 0 to 1000 coordinates the pixel size would only invite the model to mix the two units.
        let caption = profile.coordinates == .thousandths
            ? "Current screen:" : "Current screen, \(Int(size.width)) x \(Int(size.height)) pixels:"
        let screenParts: [[String: Any]] = [
            ["type": "text", "text": caption + focus],
            ["type": "image_url", "image_url": ["url": frame.dataURL]],
        ]
        messages.append(["role": "user", "content": screenParts])
        messages = mergedTurns(messages)
        return [
            "model": options.model,
            "messages": messages,
            "stream": true,
            "temperature": 0,
            "max_tokens": ChatCompletionsParser.maxTokens,
        ]
    }

    /// Builds a stateless streaming POST to the provider's Chat Completions endpoint without any `Authorization` header.
    static func chatRequest(options: LiveOptions, body: [String: Any]) throws -> URLRequest {
        try options.provider.validate()
        guard let url = options.provider.endpoint else {
            throw ProviderError.invalidConfig("The local server endpoint is not valid.")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: options.provider.requestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// A kept connection can have died unnoticed. Nothing was answered then, so asking once more is safe.
    static func stream(_ request: URLRequest, session: URLSession = session) async throws -> (URLSession.AsyncBytes, URLResponse) {
        do { return try await session.bytes(for: request) } catch let error as URLError where error.code == .networkConnectionLost {
            return try await session.bytes(for: request)
        }
    }

    /// The first request of a run is much slower than later ones, so a throwaway one with a synthetic image
    /// takes that cost before the user asks for anything. Its answer is ignored.
    static func prime(_ request: URLRequest) async -> Double? {
        let start = nowMs()
        guard let (bytes, response) = try? await session.bytes(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        var first: Double?
        do {
            for try await line in bytes.lines where line.hasPrefix("data:") {
                if first == nil, line.contains("response.output_text.delta") { first = nowMs() - start }
            }
        } catch {}
        return first
    }

    /// Streams one Responses API reply and hands over each complete line as soon as its newline arrives.
    static func read(_ request: URLRequest, log: LiveRunLog?, session: URLSession = session, onFirst: @escaping @Sendable () -> Void,
                     onLine: (String) -> Void) async throws {
        var sent: [String: Any] = ["transport": "http", "chained": false, "body_bytes": request.httpBody?.count ?? 0]
        if let host = request.url?.host { sent["host"] = host }
        log?.write("request_sent", sent)
        let (bytes, response) = try await stream(request, session: session)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var body = Data()
            do {
                for try await byte in bytes {
                    body.append(byte)
                    if body.count >= 65_536 { break }
                }
            } catch {} // the status alone says enough
            try Task.checkCancellation()
            throw ProviderError.from(status: status, headers: headers(response), body: body)
        }
        var reply = LiveReply()
        for try await line in bytes.lines where line.hasPrefix("data:") {
            guard let event = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))) as? [String: Any] else { continue }
            if try reply.take(event, log: log, onFirst: onFirst, onLine: onLine) { return }
        }
        throw ProviderError.streamEnded
    }

    private static let maxChatOutputBytes = 256 * 1024

    /// Streams one Chat Completions SSE reply and hands each complete line through `LiveLineAssembler`.
    /// Truncation (`finish_reason == "length"`), HTTP errors, refused connections, and early EOF throw `ProviderError`.
    static func readChat(_ request: URLRequest, localAddress: String? = nil, log: LiveRunLog?,
                         session: URLSession = localSession, onFirst: @escaping @Sendable () -> Void,
                         onLine: (String) -> Void) async throws {
        var sent: [String: Any] = ["transport": "http", "chained": false, "body_bytes": request.httpBody?.count ?? 0]
        if let host = request.url?.host { sent["host"] = host }
        log?.write("request_sent", sent)

        let bytes: URLSession.AsyncBytes, response: URLResponse
        do {
            (bytes, response) = try await stream(request, session: session)
        } catch {
            throw ProviderError.from(error, cancelled: Task.isCancelled, localAddress: localAddress)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var body = Data()
            do {
                for try await byte in bytes {
                    body.append(byte)
                    if body.count >= 65_536 { break }
                }
            } catch {}
            try Task.checkCancellation()
            throw ProviderError.from(status: status, headers: headers(response), body: body)
        }

        var parser = ChatCompletionsParser()
        var assembler = LiveLineAssembler()
        var thinking = ThinkFilter()
        var hasOutput = false
        var totalBytes = 0
        var finishReason: String?
        var usage: ChatTokenUsage?

        func handle(_ events: [ChatCompletionsParser.Event]) throws -> Bool {
            for event in events {
                switch event {
                case .delta(let text):
                    totalBytes += text.utf8.count
                    guard totalBytes <= Self.maxChatOutputBytes else {
                        throw ProviderError.invalidResponse("The reply was too long.")
                    }
                    if !hasOutput {
                        log?.write("first_output")
                        onFirst()
                        hasOutput = true
                    }
                    thinking.keep(assembler.push(text)).forEach(onLine)
                case .finished(let reason):
                    finishReason = reason
                case .usage(let counts):
                    usage = counts
                case .done:
                    if finishReason == "length" {
                        throw ProviderError.invalidResponse("The reply was cut off.")
                    }
                    thinking.keep(assembler.flush()).forEach(onLine)
                    log?.write("response_done", Self.chatTokenFields(usage))
                    return true
                }
            }
            return false
        }

        var chunk = Data()
        chunk.reserveCapacity(4096)
        do {
            for try await byte in bytes {
                chunk.append(byte)
                if byte == 0x0A || chunk.count >= 16_384 {
                    if try handle(try parser.feed(chunk)) { return }
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            if !chunk.isEmpty {
                if try handle(try parser.feed(chunk)) { return }
            }
            if try handle(try parser.finish()) { return }
        } catch {
            throw ProviderError.from(error, cancelled: Task.isCancelled)
        }
        try Task.checkCancellation()
        if let finishReason {
            if finishReason == "length" {
                throw ProviderError.invalidResponse("The reply was cut off.")
            }
            thinking.keep(assembler.flush()).forEach(onLine)
            log?.write("response_done", Self.chatTokenFields(usage))
            return
        }
        throw ProviderError.streamEnded
    }

    private static func chatTokenFields(_ usage: ChatTokenUsage?) -> [String: Any] {
        ["input_tokens": usage?.inputTokens, "output_tokens": usage?.outputTokens].compactMapValues { $0 }
    }

    private static func headers(_ response: URLResponse) -> [String: String] {
        let retry = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "retry-after")
        return retry.map { ["retry-after": $0] } ?? [:]
    }
}

/// Follows the events of one reply, whichever connection brings them.
struct LiveReply {
    private var assembler = LiveLineAssembler()
    /// Some of the text is here, so the request must not be sent again.
    private(set) var hasOutput = false
    private(set) var lines = 0
    private(set) var id: String?
    /// The message and the part of it that the latest text belongs to, and whether the server called it complete.
    private var source: (item: String?, part: Int?), isWhole = false

    /// True when the reply is complete. Throws when it failed or was cut off.
    mutating func take(_ event: [String: Any], log: LiveRunLog?, onFirst: () -> Void, onLine: (String) -> Void) throws -> Bool {
        let response = event["response"] as? [String: Any]
        func hand(_ complete: [String]) {
            lines += complete.count
            complete.forEach(onLine)
        }
        switch event["type"] as? String {
        case "response.created": log?.write("request_accepted")
        case "response.output_text.delta":
            let next = (item: event["item_id"] as? String, part: event["content_index"] as? Int)
            if next != source {
                // The rest of a line never comes from another message: half a command must not be completed by accident.
                let rest = assembler.flush()
                guard rest.isEmpty || isWhole else { throw ProviderError.invalidResponse("text") }
                hand(rest)
            }
            (source, isWhole) = (next, false)
            if !hasOutput {
                log?.write("first_output")
                onFirst()
                hasOutput = true
            }
            hand(assembler.push(event["delta"] as? String ?? ""))
        case "response.output_item.done":
            guard let item = event["item"] as? [String: Any], item["type"] as? String == "message" else { break }
            if item["status"] as? String == "incomplete" { throw ProviderError.streamEnded }
            isWhole = item["status"] as? String == "completed" && item["id"] as? String == source.item
        case "response.completed":
            hand(assembler.flush())
            id = response?["id"] as? String
            var fields = tokenFields(response)
            fields["tier"] = response?["service_tier"] as? String
            fields["effort"] = (response?["reasoning"] as? [String: Any])?["effort"] as? String
            log?.write("response_done", fields)
            return true
        case "response.failed", "response.incomplete", "error":
            let error = (response?["error"] ?? event["error"]) as? [String: Any]
            throw OpenAIResponsesClient.failure(
                code: error?["code"] as? String ?? error?["type"] as? String ?? event["code"] as? String)
        default: break
        }
        return false
    }
}

/// Drops a model's thinking from a chat reply. Some servers put `<think>…</think>` into the reply text itself, and a
/// line in there that reads like a command must never run. A line that opens or closes the block is dropped whole.
struct ThinkFilter {
    private var inside = false

    mutating func keep(_ lines: [String]) -> [String] {
        lines.filter { line in
            let opens = line.contains("<think>"), closes = line.contains("</think>")
            defer { inside = closes ? false : (inside || opens) }
            return !(inside || opens || closes)
        }
    }
}
