import Foundation
import XCTest
@testable import Providers
import SkySteerCore

// MARK: HTTP

final class FakeTransport: HTTPTransport, @unchecked Sendable {
    let status: Int
    let headers: [String: String]
    let chunks: [Data]
    let failure: Error?
    let openError: Error?
    let hang: Bool
    private let lock = NSLock()
    private var recorded: [URLRequest] = []

    init(status: Int = 200, headers: [String: String] = [:], chunks: [String] = [], failure: Error? = nil,
         openError: Error? = nil, hang: Bool = false) {
        self.status = status
        self.headers = headers
        self.chunks = chunks.map { Data($0.utf8) }
        self.failure = failure
        self.openError = openError
        self.hang = hang
    }

    convenience init(json: String, status: Int = 200, headers: [String: String] = [:]) {
        // Split the body in odd places to prove nothing depends on chunk boundaries.
        let mid = json.index(json.startIndex, offsetBy: json.count / 3)
        self.init(status: status, headers: headers, chunks: [String(json[..<mid]), String(json[mid...])])
    }

    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return recorded }

    func open(_ request: URLRequest) async throws -> (HTTPHead, AsyncThrowingStream<Data, Error>) {
        lock.withLock { recorded.append(request) }
        if let openError { throw openError }
        let (chunks, failure, hang) = (self.chunks, self.failure, self.hang)
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                for chunk in chunks {
                    if Task.isCancelled { break }
                    continuation.yield(chunk)
                    await Task.yield()
                }
                if hang {
                    while !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
                    continuation.finish(throwing: URLError(.cancelled))
                    return
                }
                if let failure { continuation.finish(throwing: failure) } else { continuation.finish() }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (HTTPHead(status: status, headers: headers), stream)
    }
}

func sampleFrame(width: Int = 8, height: Int = 6) -> Frame {
    Frame(id: 42, width: width, height: height, pixels: [UInt8](repeating: 200, count: width * height * 4), capturedAt: labNow())
}

func sampleRequest(_ instruction: String = "Export this report as a PDF.") -> TurnRequest {
    let scene = DesktopScene(windows: [], focus: Focus(app: "com.example.app", windowID: nil))
    return TurnRequest(turn: 1, instructions: [instruction], results: ["executed: click File"],
                       observation: Observation(frame: sampleFrame(), scene: scene))
}

func collect(_ stream: ModelStream) async -> ([ModelEvent], ProviderError?) {
    var events: [ModelEvent] = []
    do {
        for try await event in stream.events { events.append(event) }
        return (events, nil)
    } catch {
        return (events, error as? ProviderError ?? ProviderError.from(error))
    }
}

func jsonBody(_ request: URLRequest?) -> [String: Any] {
    guard let data = request?.httpBody, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
    return object
}

func sse(_ type: String, _ fields: String = "") -> String {
    let extra = fields.isEmpty ? "" : "," + fields
    return "event: \(type)\ndata: {\"type\":\"\(type)\"\(extra)}\n\n"
}

let fakeKey = "sk-test-0123456789-secret"

// MARK: Voice

final class FakeSocket: TranscriptionSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var inbox: [Result<String, Error>] = []
    private var waiters: [CheckedContinuation<String, Error>] = []
    private var sentStorage: [String] = []
    private var closedStorage = false
    private var blockedSend: CheckedContinuation<Void, Error>?
    private var blockAudio = false
    private var pingsStorage = 0, pongStorage = Pong.answer

    enum Pong { case answer, silence, failure }
    var pong: Pong { get { lock.withLock { pongStorage } } set { lock.withLock { pongStorage = newValue } } }
    var pings: Int { lock.withLock { pingsStorage } }
    func ping(_ pong: @escaping @Sendable (Error?) -> Void) {
        lock.withLock { pingsStorage += 1 }
        switch self.pong {
        case .answer: pong(nil)
        case .silence: break
        case .failure: pong(URLError(.notConnectedToInternet))
        }
    }
    var sent: [String] { lock.lock(); defer { lock.unlock() }; return sentStorage }
    var closed: Bool { lock.lock(); defer { lock.unlock() }; return closedStorage }
    var sentTypes: [String] { sent.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["type"] as? String } }
    var awaitingMessage: Bool { lock.withLock { !waiters.isEmpty && inbox.isEmpty } }
    var awaitingAudioSend: Bool { lock.withLock { blockedSend != nil } }
    func blockAudioSends() { lock.withLock { blockAudio = true } }

    func send(_ text: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let blocked = lock.withLock {
                guard !closedStorage else { return false }
                sentStorage.append(text)
                guard blockAudio, text.contains("input_audio_buffer.append") else { return false }
                blockedSend = continuation
                return true
            }
            if !blocked {
                if closed { continuation.resume(throwing: URLError(.cancelled)) }
                else { continuation.resume() }
            }
        }
    }

    func receive() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !inbox.isEmpty {
                let next = inbox.removeFirst()
                lock.unlock()
                continuation.resume(with: next)
            } else if closedStorage {
                lock.unlock()
                continuation.resume(throwing: URLError(.cancelled))
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func push(_ json: String) { deliver(.success(json)) }
    func drop(_ error: Error = URLError(.networkConnectionLost)) { deliver(.failure(error)) }

    private func deliver(_ result: Result<String, Error>) {
        lock.lock()
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            lock.unlock()
            waiter.resume(with: result)
        } else {
            inbox.append(result)
            lock.unlock()
        }
    }

    func close() {
        lock.lock()
        closedStorage = true
        let pending = waiters
        let sending = blockedSend
        blockedSend = nil
        waiters = []
        lock.unlock()
        pending.forEach { $0.resume(throwing: URLError(.cancelled)) }
        sending?.resume(throwing: URLError(.cancelled))
    }
}

final class FakeAudio: AudioSource, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<Data>.Continuation?
    private var startsStorage = 0, stopsStorage = 0
    var startError: Error?
    var onStart: (() -> Void)?, onStop: (() -> Void)?

    var starts: Int { lock.withLock { startsStorage } }
    var stops: Int { lock.lock(); defer { lock.unlock() }; return stopsStorage }

    func start() throws -> AsyncStream<Data> {
        onStart?()
        if let startError { throw startError }
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        lock.lock()
        self.continuation = continuation
        startsStorage += 1
        lock.unlock()
        return stream
    }

    func feed(_ data: Data) {
        lock.lock()
        let c = continuation
        lock.unlock()
        c?.yield(data)
    }

    /// Feeds `seconds` of audio in 50 ms chunks.
    func feed(loud: Bool, seconds: Double) {
        let chunks = Int((seconds / 0.05).rounded())
        for _ in 0..<chunks { feed(pcm(loud: loud, seconds: 0.05)) }
    }

    func stop() {
        lock.lock()
        stopsStorage += 1
        let c = continuation
        continuation = nil
        lock.unlock()
        onStop?()
        c?.finish()
    }

    /// The microphone stops on its own, as one that cannot start again on a new input does.
    func end() {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.finish()
    }
}

func pcm(loud: Bool, seconds: Double) -> Data {
    let n = Int(24_000 * seconds)
    var samples = [Int16](repeating: 0, count: n)
    if loud { for i in 0..<n { samples[i] = Int16(8000 * sin(Double(i) * 2 * .pi * 220 / 24_000)) } }
    return samples.withUnsafeBufferPointer { Data(buffer: $0) }
}

final class RecordingTarget: SpeechTarget, @unchecked Sendable {
    enum Call: Equatable {
        case hold
        case submit(String, stillSpeaking: Bool, ticket: Int?)
        case stop
        case nothing(ticket: Int?)
        case again(ticket: Int?)
    }

    private let lock = NSLock()
    private var callsStorage: [Call] = []
    private var ticket = 1
    var acceptSubmits = true

    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return callsStorage }
    var speechTicket: Int { lock.lock(); defer { lock.unlock() }; return ticket }

    func holdForSpeech() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        self.ticket += 1
        callsStorage.append(.hold)
        return self.ticket
    }

    func submit(_ text: String, stillSpeaking: Bool, ticket: Int?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        callsStorage.append(.submit(text, stillSpeaking: stillSpeaking, ticket: ticket))
        return acceptSubmits
    }

    func stop(_ reason: String, ticket lost: Int?) {
        lock.lock()
        defer { lock.unlock() }
        ticket += 1
        callsStorage.append(.stop)
    }

    func holdAgain(ticket old: Int?) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        ticket += 1
        callsStorage.append(.again(ticket: old))
        return ticket
    }

    func heardNothing(ticket empty: Int?) {
        lock.lock()
        defer { lock.unlock() }
        ticket += 1
        callsStorage.append(.nothing(ticket: empty))
    }
}

final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1000
    var now: TimeInterval { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ seconds: TimeInterval) { lock.lock(); value += seconds; lock.unlock() }
}

final class Recorder<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func add(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
}

enum Server {
    static let updated = #"{"type":"session.updated"}"#
    static func committed(_ id: String) -> String { #"{"type":"input_audio_buffer.committed","item_id":"\#(id)"}"# }
    static func delta(_ id: String, _ text: String) -> String {
        #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"\#(id)","delta":"\#(text)"}"#
    }
    static func completed(_ id: String, _ text: String) -> String {
        #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"\#(id)","transcript":"\#(text)"}"#
    }
    static func speechStarted(_ id: String) -> String { #"{"type":"input_audio_buffer.speech_started","item_id":"\#(id)"}"# }
    static func speechStopped(_ id: String) -> String { #"{"type":"input_audio_buffer.speech_stopped","item_id":"\#(id)"}"# }
    static func failed(_ id: String) -> String { #"{"type":"conversation.item.input_audio_transcription.failed","item_id":"\#(id)"}"# }
    static func error(_ code: String) -> String { #"{"type":"error","error":{"code":"\#(code)"}}"# }
}

func waitUntil(_ timeout: TimeInterval = 2, file: StaticString = #filePath, line: UInt = #line,
               _ condition: @escaping () async -> Bool) async {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    XCTFail("Condition not met in time", file: file, line: line)
}

/// Every connection opened, in order.
final class Connections: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [FakeSocket] = [], count = 0, failure: Error?
    var all: [FakeSocket] { lock.withLock { sockets } }
    var attempts: Int { lock.withLock { count } }
    var error: Error? { get { lock.withLock { failure } } set { lock.withLock { failure = newValue } } }
    func open() throws -> FakeSocket {
        try lock.withLock {
            count += 1
            if let failure { throw failure }
            sockets.append(FakeSocket())
            return sockets[sockets.count - 1]
        }
    }
}
