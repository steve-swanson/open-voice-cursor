import Foundation
import Providers

/// Counts audio after each local socket send completes. This does not imply a provider acknowledgment.
final class AudioMeter: TranscriptionSocket, @unchecked Sendable {
    struct Snapshot {
        var bytes = 0
        var attemptedBytes = 0
        var frames = 0
        var attemptedFrames = 0
        var lag: Duration = .zero
        var markerSends: [Int: ContinuousClock.Instant] = [:]
    }

    private let lock = NSLock()
    private let socket: any TranscriptionSocket
    private let appendType: String
    private let pair: PairedAudio
    private let markers: Set<Int>
    private var count = Snapshot()

    init(socket: any TranscriptionSocket, appendType: String, pair: PairedAudio, markers: Set<Int> = []) {
        self.socket = socket
        self.appendType = appendType
        self.pair = pair
        self.markers = markers
    }

    var snapshot: Snapshot { lock.withLock { count } }

    func send(_ text: String) async throws {
        guard let origin = pair.timing?.origin,
              let event = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: String],
              event["type"] == appendType, let base64 = event["audio"],
              let pcm = Data(base64Encoded: base64) else {
            try await socket.send(text)
            return
        }
        lock.withLock {
            count.attemptedFrames += 1
            count.attemptedBytes += pcm.count
        }
        try await socket.send(text)
        let at = ContinuousClock.now
        lock.withLock {
            count.frames += 1
            count.bytes += pcm.count
            if markers.contains(count.bytes) { count.markerSends[count.bytes] = at }
            let deadline = origin + PairedAudio.duration(bytes: count.bytes)
            count.lag = max(count.lag, deadline.duration(to: at))
        }
    }

    func receive() async throws -> String { try await socket.receive() }
    func ping(_ pong: @escaping @Sendable (Error?) -> Void) { socket.ping(pong) }
    func close() { socket.close() }
}
