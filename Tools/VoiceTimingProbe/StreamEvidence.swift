import Foundation
import LiveBrain
import Providers
import SkySteerCore

struct StreamEvidence: Sendable {
    struct Receipt: Sendable {
        let at: ContinuousClock.Instant
        let labels: [BrowserStep]
        var kind = ""
        var accepted = true
        var canonical = true
    }

    struct Boundary: Sendable {
        let endOffset: Int
        let requested: ContinuousClock.Instant
        var result: (ContinuousVoiceInput.BoundaryOutcome, ContinuousClock.Instant)?
    }

    struct Marks: Sendable {
        var accepted: ContinuousClock.Instant?
        var request: ContinuousClock.Instant?
        var handoff: ContinuousClock.Instant?
    }

    struct Score {
        let missing: [BrowserStep]
        let repeated: Int
        let early: Int
        let combined: Int
        let extra: Int
        let refused: Int
        let ordered: Bool

        init(_ receipts: [Receipt], stimulus: ContinuousStimulus, timing: PairedAudio.Timing?) {
            let labels = receipts.flatMap(\.labels)
            let distinct = Set(labels)
            missing = BrowserStep.allCases.filter { !distinct.contains($0) }
            repeated = labels.count - distinct.count
            early = receipts.reduce(0) { count, receipt in
                guard let timing else { return count }
                return count + receipt.labels.filter {
                    receipt.at < timing.origin + PairedAudio.duration(bytes: stimulus.ends[$0.rawValue - 1])
                }.count
            }
            combined = receipts.filter { $0.labels.count > 1 }.count
            extra = receipts.filter { $0.labels.isEmpty && $0.kind != "address" && $0.kind != "address_text" }.count
            refused = receipts.filter { !$0.accepted }.count
            ordered = labels == BrowserStep.allCases.filter { distinct.contains($0) }
        }

        var exact: Bool { missing.isEmpty && repeated == 0 && early == 0 && combined == 0 && extra == 0 && refused == 0 && ordered }
    }

    var ready = false
    var firstWord: ContinuousClock.Instant?
    var boundaries: [Boundary] = []
    var classifierCalls = 0
    var deliveries: [Receipt] = []
    var incremental: [Int: Marks] = [:]
    var requests: [Receipt] = []
    var sends = 0
    var capBlocks = 0
    var plannerStoppedAfterPost = false
    var posts: [Receipt] = []
    var reasons: [String: Int] = [:]
    var voiceClosed = false
    var inputEnded: ContinuousClock.Instant?
    var incompleteAddress = 0

    var completed: Set<BrowserStep> { Set(posts.flatMap(\.labels)) }

    func line(trial: Int, actualPlanner: Bool = false, stimulus: ContinuousStimulus, playback: PairedAudio, audio: AudioMeter.Snapshot) -> String {
        let timing = playback.timing
        func relative(_ at: ContinuousClock.Instant?) -> String {
            guard let at, let timing else { return "-" }
            return Self.milliseconds(timing.firstEnd.duration(to: at))
        }
        func markers(_ offsets: [Int]) -> String {
            offsets.map { Self.milliseconds(PairedAudio.duration(bytes: $0 - stimulus.ends[0])) }.joined(separator: ",")
        }
        func labels(_ values: [BrowserStep]) -> String {
            values.isEmpty ? "-" : values.map { String($0.rawValue) }.joined(separator: "+")
        }
        func list(_ values: [String]) -> String { values.isEmpty ? "-" : values.joined(separator: ",") }
        func events(_ receipts: [Receipt]) -> String {
            list(receipts.map { receipt in
                let tag = receipt.labels.isEmpty ? "_" : labels(receipt.labels)
                let kind = receipt.kind.isEmpty ? "" : "/\(receipt.kind)"
                return "\(tag)\(kind)@\(relative(receipt.at))\(receipt.accepted ? "" : "!")"
            })
        }
        func beforeEnd(_ receipt: Receipt) -> Bool {
            guard let timing else { return false }
            return receipt.at < timing.origin + PairedAudio.duration(bytes: stimulus.ends.last!)
        }
        func duringLaterClause(_ receipt: Receipt) -> Bool {
            guard let timing else { return false }
            return zip(stimulus.starts, stimulus.ends).dropFirst().contains { start, end in
                let begin = timing.origin + PairedAudio.duration(bytes: start)
                let finish = timing.origin + PairedAudio.duration(bytes: end)
                return receipt.at >= begin && receipt.at < finish
            }
        }
        let boundaryLines = boundaries.enumerated().map { index, boundary in
            let result = boundary.result.map { "\($0.0.rawValue)@\(relative($0.1))" } ?? "unresolved"
            return "\(index + 1)/\(boundary.endOffset)@\(relative(boundary.requested))>\(result)"
        }
        let sequences = incremental.sorted { $0.key < $1.key }.map { sequence, mark in
            "\(sequence):\(relative(mark.accepted))/\(relative(mark.request))/\(relative(mark.handoff))"
        }
        let detected = Score(deliveries, stimulus: stimulus, timing: timing)
        let gate = Score(deliveries.filter(\.accepted), stimulus: stimulus, timing: timing)
        let posted = Score(posts, stimulus: stimulus, timing: timing)
        let first = posts.first.map { $0.labels == [.newTab] ? "expected" : "unexpected" } ?? "missing"
        let before = posts.filter(beforeEnd)
        let whileOpen = posts.filter { post in inputEnded.map { post.at < $0 } ?? false }
        let fiveWhileOpen = posted.exact && incompleteAddress == 0 && completed == Set(whileOpen.flatMap(\.labels))
        let flags = reasons.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }
        return """
        trial=\(trial) audio_ok=\(audioOK(playback, audio)) voice_ready=\(ready) voice_closed=\(voiceClosed) starts_ms=\(markers(stimulus.starts)) ends_ms=\(markers(stimulus.ends)) \
        first_word_delta_ms=\(relative(firstWord)) classifier_calls=\(classifierCalls) boundaries=\(list(boundaryLines)) \
        deliveries=\(events(deliveries)) incremental=\(list(sequences)) requests=\(events(requests)) sends=\(sends) paid_planner_budget=\(actualPlanner ? "1" : "-") cap_blocks=\(capBlocks) planner_stopped_after_post=\(plannerStoppedAfterPost) posts=\(events(posts)) \
        first_request_ms=\(relative(requests.first?.at)) first_post_ms=\(relative(posts.first?.at)) first_post=\(first) input_ended_ms=\(relative(inputEnded)) \
        first_post_during_later_clause=\(posts.first.map(duringLaterClause) ?? false) posts_before_speech_end=\(before.count) steps_before_speech_end=\(Set(before.flatMap(\.labels)).count) \
        steps_during_later_clauses=\(Set(posts.filter(duringLaterClause).flatMap(\.labels)).count) steps_while_open=\(Set(whileOpen.flatMap(\.labels)).count) five_while_open=\(fiveWhileOpen) \
        labels=\(BrowserStep.allCases.count - gate.missing.count) missing=\(gate.missing.count) detected_missing=\(labels(detected.missing)) missing_labels=\(labels(gate.missing)) unmatched_deliveries=\(detected.extra) \
        repeated_labels=\(detected.repeated) combined=\(detected.combined) early_labels=\(detected.early) delivery_ordered=\(detected.ordered) \
        noncanonical_deliveries=\(deliveries.filter { !$0.canonical }.count) refused_deliveries=\(detected.refused) completed_steps=\(completed.count) \
        post_missing=\(labels(posted.missing)) post_repeated=\(posted.repeated) post_early=\(posted.early) post_extra=\(posted.extra) post_ordered=\(posted.ordered) incomplete_address=\(incompleteAddress) \
        dropped=\(playback.dropped) slip_ms=\(Self.milliseconds(playback.scheduleSlip)) send_lag_ms=\(Self.milliseconds(audio.lag)) \
        audio_bytes=\(audio.bytes)/\(playback.expectedBytes) audio_attempted_bytes=\(audio.attemptedBytes) audio_chunks=\(audio.frames)/\(audio.attemptedFrames) reasons=\(list(flags))
        """
    }

    func audioOK(_ playback: PairedAudio, _ audio: AudioMeter.Snapshot) -> Bool {
        playback.dropped == 0 && playback.scheduleSlip <= .milliseconds(50) && audio.bytes == playback.expectedBytes
            && audio.attemptedBytes == audio.bytes && audio.attemptedFrames == audio.frames
    }

    static func milliseconds(_ duration: Duration) -> String {
        String(format: "%.1f", Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15)
    }
}

final class StreamObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var state = StreamEvidence()
    private var address: String?
    private var sealed = false

    var evidence: StreamEvidence { lock.withLock { state } }

    private func update(_ apply: (inout StreamEvidence) -> Void) {
        lock.withLock { if !sealed { apply(&state) } }
    }

    func seal() -> StreamEvidence {
        lock.withLock {
            state.inputEnded = state.inputEnded ?? .now
            if address != nil { state.incompleteAddress += 1 }
            sealed = true
            return state
        }
    }

    func reason(_ name: String) { update { $0.reasons[name, default: 0] += 1 } }
    func ready() { update { $0.ready = true } }

    func voice(_ event: VoiceEvent) {
        let at = ContinuousClock.now
        switch event {
        case .connected: ready()
        case .partial(let text):
            if text.contains(where: { $0.isLetter || $0.isNumber }) { update { $0.firstWord = $0.firstWord ?? at } }
        case .final(let text, let accepted): delivery(text, kind: "", at: at, accepted: accepted)
        case .failed(let error): reason("voice_" + error.code)
        case .closed: closed()
        case .droppedLate: reason("voice_dropped_late")
        case .empty: reason("voice_empty")
        default: break
        }
    }

    func closed() {
        update {
            $0.voiceClosed = true
            $0.inputEnded = $0.inputEnded ?? .now
        }
    }

    func delivery(_ text: String, kind: String, at: ContinuousClock.Instant, accepted: Bool) {
        let labels = BrowserStep.labels(in: text)
        let canonical = BrowserStep.words(in: text) == BrowserStep.words(in: labels.map(\.speech).joined(separator: " "))
        update { $0.deliveries.append(.init(at: at, labels: labels, kind: kind, accepted: accepted, canonical: canonical)) }
    }

    func metric(_ metric: ContinuousVoiceInput.Metric) {
        update { state in
            switch metric {
            case .delta(_, let hasWords, let at):
                if hasWords { state.firstWord = state.firstWord ?? at }
            case .boundaryRequest(let end, let at):
                state.boundaries.append(.init(endOffset: end, requested: at))
            case .boundaryResult(let end, let outcome, let at):
                if let index = state.boundaries.lastIndex(where: { $0.endOffset == end && $0.result == nil }) {
                    state.boundaries[index].result = (outcome, at)
                }
            case .committed: break
            }
        }
    }

    func admitClassifier(limit: Int) -> Bool {
        lock.withLock {
            guard !sealed, state.classifierCalls < limit else { return false }
            state.classifierCalls += 1
            return true
        }
    }

    func mark(_ mark: IncrementalTiming) {
        let elapsed = Duration.seconds((nowMs() - mark.at) / 1_000)
        let at = ContinuousClock.now - elapsed
        update {
            var marks = $0.incremental[mark.sequence, default: .init()]
            switch mark.stage {
            case .accepted: marks.accepted = min(marks.accepted ?? at, at)
            case .plannerRequest: marks.request = min(marks.request ?? at, at)
            case .inputHandoff: marks.handoff = min(marks.handoff ?? at, at)
            }
            $0.incremental[mark.sequence] = marks
        }
    }

    func request(_ labels: [BrowserStep]) {
        update { $0.requests.append(.init(at: .now, labels: labels)) }
    }
    func sent() { update { $0.sends += 1 } }
    func plannerCapped() { update { $0.capBlocks += 1 } }
    func plannerStoppedAfterPost() { update { $0.plannerStoppedAfterPost = true } }

    func brain(_ event: LabEvent) {
        guard let reason = event.reason, event.kind == .failed || event.kind == .rejected else { return }
        update { state in
            if state.plannerStoppedAfterPost, event.kind == .failed, reason == .modelFailed,
               event.note == ProviderError.streamEnded.hint { return }
            state.reasons["brain_" + reason.rawValue, default: 0] += 1
        }
    }

    func post(_ action: InputAction, limit: Int?) throws {
        try lock.withLock {
            guard !sealed, state.posts.count < (limit ?? 64) else { throw Rejection.cancelled }
            var step: BrowserStep?
            var kind = ""
            switch action {
            case .key(let chord) where chord == KeyChord("cmd+l"):
                if address != nil { state.incompleteAddress += 1 }
                address = ""
                kind = "address"
            case .text(let text) where address != nil:
                address = String((address! + text).prefix(64))
                kind = "address_text"
            default:
                switch action {
                case .key(let chord):
                    step = BrowserStep.allCases.first { $0.completionKey == chord }
                    if step == .google, address != "https://www.google.com" { step = nil }
                case .click(let point, _) where ProbeFrame.newTabButton.contains(point): step = .newTab
                default: break
                }
                if address != nil, step != .google { state.incompleteAddress += 1 }
                address = nil
            }
            state.posts.append(.init(at: .now, labels: step.map { [$0] } ?? [], kind: kind))
        }
    }
}
