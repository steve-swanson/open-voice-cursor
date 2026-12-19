import Foundation
import Providers

/// Counts audio after each local socket send completes. This does not imply a provider acknowledgment.
final class AudioMeter: TranscriptionSocket, @unchecked Sendable {
    struct Snapshot {
        var bytes = 0
        var lag: Duration = .zero
    }

    private let lock = NSLock()
    private let socket: any TranscriptionSocket
    private let appendType: String
    private let pair: PairedAudio
    private var count = Snapshot()

    init(socket: any TranscriptionSocket, appendType: String, pair: PairedAudio) {
        self.socket = socket
        self.appendType = appendType
        self.pair = pair
    }

    var snapshot: Snapshot { lock.withLock { count } }

    func send(_ text: String) async throws {
        try await socket.send(text)
        let at = ContinuousClock.now
        guard let origin = pair.timing?.origin,
              let event = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: String],
              event["type"] == appendType, let base64 = event["audio"],
              let pcm = Data(base64Encoded: base64) else { return }
        lock.withLock {
            count.bytes += pcm.count
            let deadline = origin + .nanoseconds(Int64(count.bytes) * 1_000_000_000 / Int64(Signal.bytesPerSecond))
            count.lag = max(count.lag, deadline.duration(to: at))
        }
    }

    func receive() async throws -> String { try await socket.receive() }
    func ping(_ pong: @escaping @Sendable (Error?) -> Void) { socket.ping(pong) }
    func close() { socket.close() }
}
