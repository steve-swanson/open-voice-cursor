import Foundation
import Providers
import SkySteerCore

struct StreamEvidence: Sendable {
    struct Receipt: Sendable {
        let at: ContinuousClock.Instant
        let labels: [BrowserStep]
        var accepted = true
    }

    var ready = false
    var deliveries: [Receipt] = []
    var requests: [Receipt] = []
    var sends = 0
    var posts: [Receipt] = []
    var reasons: [String: Int] = [:]
    var voiceClosed = false

    var completed: Set<BrowserStep> { Set(posts.flatMap(\.labels)) }

    func line(trial: Int, stimulus: ContinuousStimulus, playback: PairedAudio, audio: AudioMeter.Snapshot) -> String {
        let timing = playback.timing
        let relative: (ContinuousClock.Instant?) -> String = { at in
            guard let at, let timing else { return "-" }
            return Self.milliseconds(timing.firstEnd.duration(to: at))
        }
        func markers(_ offsets: [Int]) -> String {
            offsets.map { Self.milliseconds(PairedAudio.duration(bytes: $0 - stimulus.ends[0])) }.joined(separator: ",")
        }
        func events(_ receipts: [Receipt]) -> String {
            guard !receipts.isEmpty else { return "-" }
            return receipts.map { receipt in
                let labels = receipt.labels.map { String($0.rawValue) }.joined(separator: "+")
                return "\(labels.isEmpty ? "_" : labels)@\(relative(receipt.at))\(receipt.accepted ? "" : "!")"
            }.joined(separator: ",")
        }
        let accepted = deliveries.filter(\.accepted)
        let received = accepted.flatMap(\.labels)
        let distinct = Set(received).count
        let early = accepted.reduce(0) { count, receipt in
            guard let timing else { return count }
            return count + receipt.labels.filter {
                receipt.at < timing.origin + PairedAudio.duration(bytes: stimulus.ends[$0.rawValue - 1])
            }.count
        }
        let beforeEnd = posts.filter { post in
            guard let timing else { return false }
            return post.at < timing.origin + PairedAudio.duration(bytes: stimulus.ends.last!)
        }
        let first = posts.first.map { $0.labels == [.newTab] ? "expected" : "unexpected" } ?? "missing"
        let inLaterClause = posts.first.map { post in
            guard let timing else { return false }
            return zip(stimulus.starts, stimulus.ends).dropFirst().contains { start, end in
                let begin = timing.origin + PairedAudio.duration(bytes: start)
                let finish = timing.origin + PairedAudio.duration(bytes: end)
                return post.at >= begin && post.at < finish
            }
        } ?? false
        let audioOK = playback.dropped == 0 && playback.scheduleSlip <= .milliseconds(50) && audio.bytes == playback.expectedBytes
        let flags = reasons.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
        return """
        trial=\(trial) audio_ok=\(audioOK) voice_ready=\(ready) voice_closed=\(voiceClosed) starts_ms=\(markers(stimulus.starts)) ends_ms=\(markers(stimulus.ends)) \
        deliveries=\(events(deliveries)) requests=\(events(requests)) sends=\(sends) posts=\(events(posts)) \
        first_request_ms=\(relative(requests.first?.at)) first_post_ms=\(relative(posts.first?.at)) first_post=\(first) \
        first_post_during_later_clause=\(inLaterClause) posts_before_speech_end=\(beforeEnd.count) steps_before_speech_end=\(Set(beforeEnd.flatMap(\.labels)).count) \
        labels=\(distinct) missing=\(BrowserStep.allCases.count - distinct) unmatched_deliveries=\(accepted.filter { $0.labels.isEmpty }.count) \
        repeated_labels=\(received.count - distinct) combined=\(accepted.filter { $0.labels.count > 1 }.count) early_labels=\(early) \
        refused_deliveries=\(deliveries.count - accepted.count) completed_steps=\(completed.count) \
        dropped=\(playback.dropped) slip_ms=\(Self.milliseconds(playback.scheduleSlip)) send_lag_ms=\(Self.milliseconds(audio.lag)) \
        audio_bytes=\(audio.bytes)/\(playback.expectedBytes) reasons=\(flags.isEmpty ? "-" : flags)
        """
    }

    private static func milliseconds(_ duration: Duration) -> String {
        String(format: "%.1f", Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15)
    }
}

final class StreamObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var state = StreamEvidence()
    private var address: String?

    var evidence: StreamEvidence { lock.withLock { state } }

    func reason(_ name: String) { lock.withLock { state.reasons[name, default: 0] += 1 } }

    func voice(_ event: VoiceEvent) {
        let at = ContinuousClock.now
        lock.withLock {
            switch event {
            case .connected: state.ready = true
            case .final(let text, let accepted):
                state.deliveries.append(.init(at: at, labels: BrowserStep.labels(in: text), accepted: accepted))
            case .failed(let error): state.reasons["voice_" + error.code, default: 0] += 1
            case .closed: state.voiceClosed = true
            case .droppedLate: state.reasons["voice_dropped_late", default: 0] += 1
            case .empty: state.reasons["voice_empty", default: 0] += 1
            default: break
            }
        }
    }

    func request(_ labels: [BrowserStep]) {
        lock.withLock { state.requests.append(.init(at: .now, labels: labels)) }
    }

    func sent() { lock.withLock { state.sends += 1 } }

    func post(_ action: InputAction, limit: Int?) throws {
        try lock.withLock {
            guard limit.map({ state.posts.count < $0 }) ?? true else { throw Rejection.cancelled }
            var step: BrowserStep?
            switch action {
            case .key(let chord):
                step = BrowserStep.allCases.first { $0.completionKey == chord }
                if step == .google, address != "https://www.google.com" { step = nil }
                address = chord == KeyChord("cmd+l") ? "" : nil
            case .text(let text):
                // The executor posts long text in several pieces.
                if let typed = address { address = String((typed + text).prefix(64)) }
            case .click(let point, _) where ProbeFrame.newTabButton.contains(point):
                step = .newTab
                address = nil
            default:
                address = nil
            }
            state.posts.append(.init(at: .now, labels: step.map { [$0] } ?? []))
        }
    }
}
