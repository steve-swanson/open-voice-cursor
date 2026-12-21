import Foundation
import Providers

/// Everything one request is made of. Encoding it, picture included, happens off the main thread.
struct LiveRequest: @unchecked Sendable {
    let options: LiveOptions
    let history: [[String: Any]]
    let frame: LiveFrame
    /// The reply this request goes on from, when nothing happened that the model does not know of.
    let chain: LiveSocket.Chain?
    var incremental = false
    /// What is in front and has the keyboard, in fixed technical names.
    var focus = ""
    var detail: FrameDetail?
    /// The task's notes. A chained request leaves them out: the server already has every note since the chain began.
    var notes: String?
    /// Screens the model saw before the current one. Left out of a chained request for the same reason.
    var earlier: [EarlierScreen] = []

    /// The `input_image`s this request adds to what the server holds: the current picture, an `inspect` part, and the
    /// earlier screens only when it starts the context over.
    func pictures(chained: Bool) -> Int { 1 + (detail == nil ? 0 : 1) + (chained ? 0 : earlier.count) }

    /// The whole context over HTTP(S).
    func http(key: String) throws -> URLRequest {
        switch options.provider.wireFormat {
        case .responses:
            return try LiveAPI.request(options: options, key: key,
                                       body: LiveAPI.body(options: options, history: history, words: nil, frame: frame,
                                                          focus: focus, detail: detail, notes: notes, earlier: earlier,
                                                          incremental: incremental))
        case .chatCompletions:
            let body = LiveAPI.chatBody(options: options, history: history, frame: frame, focus: focus)
            return try LiveAPI.chatRequest(options: options, body: body)
        }
    }

    /// One `response.create`. With a chain it carries only what is new since that reply.
    func message(chain: LiveSocket.Chain?, lane: String, sorted: Bool = false) throws -> Data {
        var body = LiveAPI.body(options: options, history: chain.map { Array(history[$0.from...]) } ?? history, words: nil, frame: frame,
                                focus: focus, detail: detail, notes: chain == nil ? notes : nil, earlier: chain == nil ? earlier : [],
                                incremental: incremental)
        body["stream"] = nil
        body["type"] = "response.create"
        body["stream_id"] = lane
        body["previous_response_id"] = chain?.responseID
        return try JSONSerialization.data(withJSONObject: body,
                                          options: sorted ? [.withoutEscapingSlashes, .sortedKeys] : .withoutEscapingSlashes)
    }
}

/// One WebSocket for a whole session, so a turn does not set up a request from nothing and can send only what is new.
/// The protocol has no way to cancel a reply. Each request therefore has a lane of its own on the connection, and a
/// cancelled one is abandoned with its lane: whatever still arrives there goes nowhere.
/// Nothing is sent here on its own account. Opening the connection is a handshake without content.
final class LiveSocket: @unchecked Sendable {
    /// A reply that ended normally, and where the history goes on after it.
    struct Chain: Equatable, Sendable {
        let responseID: String, lane: String, link: Int
        /// Pictures the server holds for this chain.
        let pictures: Int
        var from = 0
        /// Lines in the reply, to compare with what was run.
        let lines: Int
    }

    /// The socket cannot serve this request and nothing of a reply has come in, so HTTPS may.
    struct Unavailable: Error { let reason: String }

    struct Timeouts: Sendable {
        var handshake = 3000.0, firstEvent = 10_000.0, gap = 60_000.0
        /// A connection unused for long can be dead without a sign, and the server ends each after an hour.
        var idle = 240_000.0, age = 3_300_000.0
    }

    /// Pictures one context may hold on the server, counted as `input_image`s. A request that would go past it starts over.
    static let maxPictures = 6
    private static let maxLanes = 32

    private struct Retry: Error { let reason: String, dropsLink: Bool }
    private struct Lost: Error {}
    private struct Silence: Error {}
    private struct Event: @unchecked Sendable { let fields: [String: Any], step: LiveSteering.Step, revision: Int }
    private typealias Inbox = AsyncThrowingStream<Event, Error>.Continuation

    /// One connection. Everything in it is guarded by the lock of its owner.
    private final class Link: @unchecked Sendable {
        enum State { case opening, open, closed }
        let number: Int, channel: any ResponsesChannel, madeAt = nowMs()
        var state = State.opening, usedAt = nowMs(), requests = 0
        var lanes = 0, free: [String] = [], inboxes: [String: Inbox] = [:]
        var steerings: [String: LiveSteering] = [:]
        init(number: Int, channel: any ResponsesChannel) { (self.number, self.channel) = (number, channel) }
    }

    private let connect: @Sendable () throws -> any ResponsesChannel
    private let timeouts: Timeouts
    private let log: LiveRunLog?
    private let steers: Bool
    private let lock = NSLock()
    private var link: Link?, count = 0, closed = false
    /// The last handshake failed, so the next one gets little time before HTTPS takes over.
    private var handshakeFailed = false
    /// Why this server does not answer on the socket at all. Nothing more is tried on it in this session.
    private var unusable: String?

    init(timeouts: Timeouts = Timeouts(), log: LiveRunLog? = nil, steers: Bool = false,
         connect: @escaping @Sendable () throws -> any ResponsesChannel) {
        (self.timeouts, self.log, self.steers, self.connect) = (timeouts, log, steers, connect)
    }

    /// For one `respond`. Nil unless this socket was made for the experiment.
    func steering() -> LiveSteering? { steers ? LiveSteering() : nil }

    deinit { link?.channel.close() }

    // MARK: Connection

    /// Makes sure a connection is there or on its way.
    func open() {
        let (old, new, isOld): (Link?, Link?, Bool) = lock.withLock {
            guard !closed, unusable == nil else { return (nil, nil, false) }
            var old: Link?, isOld = false
            if let link {
                let now = nowMs()
                isOld = now - link.madeAt > timeouts.age
                guard isOld || now - link.usedAt > timeouts.idle, link.inboxes.isEmpty else { return (nil, nil, false) }
                old = link
            }
            count += 1
            link = (try? connect()).map { Link(number: count, channel: $0) }
            return (old, link, isOld)
        }
        if let old { lose(old, isOld ? "age" : "idle") }
        guard let new else { return }
        Task.detached { [weak self, log] in
            do { try await new.channel.opened() } catch {
                self?.lose(new, "handshake")
                return
            }
            do {
                self?.markOpen(new)
                log?.write("socket_opened", ["connect_ms": nowMs() - new.madeAt])
                while true {
                    let text = try await new.channel.receive()
                    guard let self else { return new.channel.close() }
                    self.route(text, new)
                }
            } catch { self?.lose(new, "connection_lost") }
        }
    }

    /// Ends the connection for good. Replies still under way end with it.
    func close() {
        let old = lock.withLock { () -> Link? in
            closed = true
            return link
        }
        if let old { lose(old, "session_ended") }
    }

    private func markOpen(_ link: Link) {
        lock.withLock {
            guard link.state == .opening else { return }
            (link.state, handshakeFailed) = (.open, false)
        }
    }

    private func giveUp(_ reason: String) -> Unavailable {
        lock.withLock { unusable = reason }
        return Unavailable(reason: reason)
    }

    /// `reason` is one of the fixed names in `TraceSchema`. Only the first one counts: closing also ends the receiving.
    private func lose(_ link: Link, _ reason: String) {
        let (inboxes, ended, now) = lock.withLock { () -> ([Inbox], [String: Any]?, Double) in
            // Read under the lock, so it is never earlier than the last use.
            let now = nowMs()
            let ended: [String: Any]? = link.state == .closed ? nil
                : ["reason": reason, "alive_ms": now - link.madeAt, "idle_ms": now - link.usedAt, "requests": link.requests]
            if link.state == .opening { handshakeFailed = true }
            link.state = .closed
            if self.link === link { self.link = nil }
            defer { (link.inboxes, link.steerings) = ([:], [:]) }
            return (Array(link.inboxes.values), ended, now)
        }
        if let ended { log?.write("socket_closed", at: now, ended) }
        link.channel.close()
        inboxes.forEach { $0.finish(throwing: Lost()) }
    }

    private func route(_ text: String, _ link: Link) {
        guard let fields = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let type = fields["type"] as? String else { return }
        let isLast = LiveSteering.lastEvents.contains(type), steered = (fields["steer"] as? [String: Any])?["previous_response_id"] as? String
        var lane = fields["stream_id"] as? String
        let (open, steerings) = lock.withLock { () -> ([String], [String: LiveSteering]) in
            link.usedAt = nowMs()
            // An error about the connection itself, or a server that names no lanes while only one is in use.
            let isForAll = type == "error" || link.lanes - link.free.count == 1
            return (isForAll ? Array(link.inboxes.keys) : [], link.steerings)
        }
        // A refused steer names no lane when the server does not know the reply it was for.
        if lane == nil, let steered { lane = steerings.first { $0.value.isTarget(steered) }?.key }
        for target in lane.map({ [$0] }) ?? open {
            let taken = steerings[target]?.take(fields) ?? LiveSteering.Taken(endsLane: isLast)
            let inbox = lock.withLock { () -> Inbox? in
                // Nothing follows on this lane, so also an abandoned one can be used again.
                if lane != nil, taken.endsLane, !link.free.contains(target) {
                    link.free.append(target)
                    link.steerings[target] = nil
                }
                return link.inboxes[target]
            }
            if taken.step != .late { inbox?.yield(Event(fields: fields, step: taken.step, revision: taken.revision)) }
        }
    }

    // MARK: Requests

    /// Sends one request and hands over each complete line as it arrives. Returns what the next request may go on from.
    /// Sends again only while nothing of a reply has come in, and at most once for each reason.
    /// With `steering`, corrections can go into the running reply. Once one was sent, nothing is sent again.
    func respond(_ request: LiveRequest, steering: LiveSteering? = nil, log: LiveRunLog?, onFirst: () -> Void,
                 onLine: (String) -> Void) async throws -> Chain? {
        defer { steering?.end() }
        var tried: Set<String> = [], chain = request.chain
        while true {
            let began = nowMs()
            let link = try await ready()
            if chain?.link != link.number { chain = nil }
            if let held = chain?.pictures, held + request.pictures(chained: true) > Self.maxPictures { chain = nil }
            guard let lane = takeLane(on: link, chain?.lane) else {
                lose(link, "connection_limit")
                continue
            }
            do {
                return try await exchange(request, chain, lane, link, steering, connectMs: nowMs() - began, log: log,
                                          onFirst: onFirst, onLine: onLine)
            } catch let retry as Retry {
                if retry.dropsLink { lose(link, retry.reason) }
                guard tried.insert(retry.reason).inserted else { throw Unavailable(reason: retry.reason) }
                chain = nil
                log?.write("request_retried", ["reason": retry.reason])
            }
        }
    }

    private func ready() async throws -> Link {
        open()
        let (current, isClosed, reason, hurry) = lock.withLock { (link, closed, unusable, handshakeFailed) }
        guard let link = current else {
            if isClosed { throw CancellationError() }
            throw Unavailable(reason: reason ?? "handshake")
        }
        let deadline = nowMs() + (hurry ? min(300, timeouts.handshake) : timeouts.handshake)
        while true {
            switch lock.withLock({ link.state }) {
            case .open: return link
            case .closed:
                if lock.withLock({ closed }) { throw CancellationError() }
                throw Unavailable(reason: "handshake")
            case .opening:
                guard nowMs() < deadline else {
                    lose(link, "handshake")
                    throw Unavailable(reason: "handshake")
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
    }

    private func takeLane(on link: Link, _ wanted: String?) -> String? {
        lock.withLock {
            if let lane = wanted ?? link.free.last {
                link.free.removeAll { $0 == lane }
                return lane
            }
            guard link.lanes < Self.maxLanes else { return nil }
            link.lanes += 1
            return "lane-\(link.lanes)"
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var last = nowMs(), any = false
        func touch() { lock.withLock { (last, any) = (nowMs(), true) } }
        var state: (last: Double, any: Bool) { lock.withLock { (last, any) } }
    }

    private func exchange(_ request: LiveRequest, _ chain: Chain?, _ lane: String, _ link: Link, _ steering: LiveSteering?,
                          connectMs: Double, log: LiveRunLog?, onFirst: () -> Void, onLine: (String) -> Void) async throws -> Chain? {
        let encoding = nowMs()
        let message = try request.message(chain: chain, lane: lane)
        let encoded = nowMs()
        let (events, inbox) = AsyncThrowingStream<Event, Error>.makeStream()
        steering?.begin { [weak self] text in
            Task.detached { do { try await link.channel.send(text) } catch { self?.lose(link, "connection_lost") } }
        }
        let reused: Bool? = lock.withLock {
            guard link.state == .open, !Task.isCancelled else {
                link.free.append(lane)
                return nil
            }
            (link.inboxes[lane], link.steerings[lane]) = (inbox, steering)
            (link.requests, link.usedAt) = (link.requests + 1, encoded)
            return link.requests > 1
        }
        guard let reused else {
            try Task.checkCancellation()
            throw Retry(reason: "connection_lost", dropsLink: true)
        }
        // From here on nothing that comes in late on this lane reaches anyone.
        defer {
            let isFollowed = steering?.release() ?? false
            lock.withLock {
                link.inboxes[lane] = nil
                if !isFollowed, link.steerings[lane] === steering { link.steerings[lane] = nil }
            }
        }
        log?.write("request_sent", ["transport": "ws", "host": request.options.provider.destinationHost,
                                    "reused": reused, "chained": chain != nil, "connect_ms": connectMs,
                                    "encode_ms": encoded - encoding, "body_bytes": message.count, "effort": request.options.effort,
                                    "earlier_screens": chain == nil ? request.earlier.count : 0])
        // Sending cannot be cancelled, so it must not hold up a correction.
        Task.detached { [weak self] in
            do {
                try await link.channel.send(String(decoding: message, as: UTF8.self))
                log?.write("request_uploaded")
            } catch { self?.lose(link, "connection_lost") }
        }
        let clock = Clock(), timeouts = timeouts
        let watchdog = Task.detached {
            while !Task.isCancelled {
                let (last, any) = clock.state, left = last + (any ? timeouts.gap : timeouts.firstEvent) - nowMs()
                guard left > 0 else { return inbox.finish(throwing: Silence()) }
                try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000))
            }
        }
        defer { watchdog.cancel() }

        var reply = LiveReply(), isFirst = true
        do {
            for try await event in events {
                clock.touch()
                try Task.checkCancellation()
                switch event.step {
                case .commits: reply = LiveReply()
                case .refused(let code): throw LiveSteering.Refused(code: code)
                case .unknown: throw LiveSteering.Unknown()
                case .waits, .late: continue
                case .goesOn:
                    // Not even read: the rest of a steered reply may break off anywhere.
                    let isLast = LiveSteering.lastEvents.contains(event.fields["type"] as? String ?? "")
                    if !isLast, steering?.isBehind(event.revision) == true { continue }
                }
                if !reply.hasOutput, event.revision == 0, let problem = Self.problem(event.fields, request.options) {
                    throw (problem as? Unavailable).map { giveUp($0.reason) } ?? problem
                }
                let isWhole = try reply.take(event.fields, log: log, onFirst: {
                    if isFirst { onFirst() }
                    isFirst = false
                }, onLine: { line in
                    if let steering { steering.hand(event.revision) { onLine(line) } } else { onLine(line) }
                })
                guard isWhole else { continue }
                try steering?.finish()
                let pictures = (chain?.pictures ?? 0) + request.pictures(chained: chain != nil)
                guard let id = reply.id, pictures < Self.maxPictures else { return nil }
                return Chain(responseID: id, lane: lane, link: link.number, pictures: pictures, lines: reply.lines)
            }
        } catch is Lost {
            try Task.checkCancellation()
            if lock.withLock({ closed }) { throw CancellationError() }
            let isSteered = try steering?.cutOff() ?? false
            throw reply.hasOutput || isSteered ? ProviderError.streamEnded : Retry(reason: "connection_lost", dropsLink: true)
        } catch is Silence {
            lose(link, "no_answer")
            let isSteered = try steering?.cutOff() ?? false
            throw reply.hasOutput || isSteered ? ProviderError.timeout : giveUp("no_answer")
        }
        try Task.checkCancellation()
        throw ProviderError.streamEnded
    }

    /// What to do about an error that came instead of a reply. Only codes are looked at; no server text is kept.
    private static func problem(_ event: [String: Any], _ options: LiveOptions) -> Error? {
        let type = event["type"] as? String
        guard type == "error" || type == "response.failed" else { return nil }
        let error = ((event["response"] as? [String: Any])?["error"] ?? event["error"]) as? [String: Any]
        let code = error?["code"] as? String ?? error?["type"] as? String ?? event["code"] as? String
        switch code {
        case "previous_response_not_found": return Retry(reason: "chain_missing", dropsLink: false)
        case "websocket_connection_limit_reached", "websocket_stream_limit_reached", "invalid_stream_id":
            return Retry(reason: "connection_limit", dropsLink: true)
        default: break
        }
        guard let status = (event["status"] as? NSNumber)?.intValue, status >= 400 else { return OpenAIResponsesClient.failure(code: code) }
        let body = error.flatMap { try? JSONSerialization.data(withJSONObject: $0) } ?? Data()
        let tier = TierMemory.key(host: URL(string: options.baseURL)?.host, model: options.model)
        if status == 400, !TierMemory.isUnsupported(tier), String(decoding: body, as: UTF8.self).contains("service_tier") {
            TierMemory.markUnsupported(tier)
            return Retry(reason: "tier_refused", dropsLink: false)
        }
        // A request the socket will not take may still be fine over HTTPS, and if not, that names the reason.
        if [400, 404, 405, 426].contains(status) { return Unavailable(reason: "not_supported") }
        return ProviderError.from(status: status, headers: [:], body: body)
    }
}
