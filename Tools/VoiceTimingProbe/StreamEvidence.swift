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
        var startedStep: BrowserStep?
    }

    struct Boundary: Sendable {
        let id: Int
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
            let steps = stimulus.scenario.steps
            missing = steps.filter { !distinct.contains($0) }
            repeated = labels.count - distinct.count
            early = receipts.reduce(0) { count, receipt in
                guard let timing, !stimulus.connected else { return count }
                return count + receipt.labels.filter {
                    guard let index = steps.firstIndex(of: $0) else { return false }
                    return receipt.at < timing.origin + PairedAudio.duration(bytes: stimulus.ends[index])
                }.count
            }
            combined = receipts.filter { $0.labels.count > 1 }.count
            extra = receipts.filter {
                $0.labels.isEmpty && !["address", "address_text", "search_field", "search_field_text"].contains($0.kind)
            }.count
            refused = receipts.filter { !$0.accepted }.count
            ordered = labels == steps.filter { distinct.contains($0) }
        }

        var exact: Bool { missing.isEmpty && repeated == 0 && early == 0 && combined == 0 && extra == 0 && refused == 0 && ordered }
    }

    var ready = false
    var firstWord: ContinuousClock.Instant?
    var deltas: [(offset: Int, hasWords: Bool, at: ContinuousClock.Instant)] = []
    var boundaries: [Boundary] = []
    var classifierCalls = 0
    var budgetDeferrals: [(at: ContinuousClock.Instant, eligibleAt: ContinuousClock.Instant)] = []
    var deliveries: [Receipt] = []
    var incremental: [Int: Marks] = [:]
    var requests: [Receipt] = []
    var sends = 0
    var preparationSends = 0
    var preparationMarks: [(PlanPreparationEvent, ContinuousClock.Instant)] = []
    var preparationDiagnostics: [(PlanPreparationDiagnostic, ContinuousClock.Instant)] = []
    var capBlocks = 0
    var plannerStoppedAfterPost = false
    var posts: [Receipt] = []
    var reasons: [String: Int] = [:]
    var voiceClosed = false
    var inputEnded: ContinuousClock.Instant?
    var incompleteAddress = 0

    var completed: Set<BrowserStep> { Set(posts.flatMap(\.labels)) }

    func line(trial: Int, plannerBudget: Int? = nil, stimulus: ContinuousStimulus, playback: PairedAudio, audio: AudioMeter.Snapshot) -> String {
        let timing = playback.timing
        func relative(_ at: ContinuousClock.Instant?) -> String {
            guard let at, let timing else { return "-" }
            return Self.milliseconds(timing.firstEnd.duration(to: at))
        }
        func markers(_ offsets: [Int]) -> String {
            offsets.map { Self.milliseconds(PairedAudio.duration(bytes: $0 - stimulus.ends[0])) }.joined(separator: ",")
        }
        let steps = stimulus.scenario.steps
        func labels(_ values: [BrowserStep]) -> String {
            values.isEmpty ? "-" : values.map { step in
                steps.firstIndex(of: step).map { String($0 + 1) } ?? "_"
            }.joined(separator: "+")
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
        let boundaryLines = boundaries.map { boundary in
            let result = boundary.result.map { "\($0.0.rawValue)@\(relative($0.1))" } ?? "unresolved"
            return "\(boundary.id)/\(boundary.endOffset)@\(relative(boundary.requested))>\(result)"
        }
        let budgetLines = budgetDeferrals.map { "\(relative($0.at))>\(relative($0.eligibleAt))" }
        let preparationCounts = [PlanPreparationEvent.admitted, .finished, .reused, .missed,
                                 .graceStarted, .graceReady, .graceMissed].map { kind in
            "preparation_\(kind.rawValue)=\(preparationMarks.filter { $0.0 == kind }.count)"
        }.joined(separator: " ")
        let preparationMisses = Dictionary(grouping: preparationDiagnostics.compactMap { diagnostic, _ in
            diagnostic.stage == .miss ? diagnostic.miss?.rawValue : nil
        }, by: { $0 }).map { "\($0.key):\($0.value.count)" }.sorted()
        let preparationTrace = preparationDiagnostics.map { diagnostic, at in
            let offsets = diagnostic.offsets.map { "\($0.lowerBound)-\($0.upperBound)/\($0.count)" } ?? "_"
            return "\(diagnostic.stage.rawValue)/\(offsets)/\(diagnostic.evidence?.rawValue ?? "_")/\(diagnostic.miss?.rawValue ?? "_")@\(relative(at))"
        }
        let preparation = preparationMarks.isEmpty && preparationDiagnostics.isEmpty ? "" : " \(preparationCounts) preparation_sends=\(preparationSends)"
            + " preparation_events=\(list(preparationMarks.map { "\($0.0.rawValue)@\(relative($0.1))" }))"
            + " preparation_miss_reasons=\(list(preparationMisses)) preparation_offsets=\(list(preparationTrace))"
        let sequences = incremental.sorted { $0.key < $1.key }.map { sequence, mark in
            "\(sequence):\(relative(mark.accepted))/\(relative(mark.request))/\(relative(mark.handoff))"
        }
        let detected = Score(deliveries, stimulus: stimulus, timing: timing)
        let gate = Score(deliveries.filter(\.accepted), stimulus: stimulus, timing: timing)
        let posted = Score(posts, stimulus: stimulus, timing: timing)
        let first = posts.first.map { $0.labels == [.newTab] ? "expected" : "unexpected" } ?? "missing"
        let before = posts.filter(beforeEnd)
        let whileOpen = posts.filter { post in inputEnded.map { post.at < $0 } ?? false }
        let allWhileOpen = posted.exact && incompleteAddress == 0 && completed == Set(whileOpen.flatMap(\.labels))
        let flags = reasons.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }
        let windowMarks = stimulus.connected
            ? "connected=true followup_word_onsets_ms=\(markers(Array(stimulus.starts.dropFirst()))) trimmed_audio_start_ms=\(markers([stimulus.starts[0]])) trimmed_audio_end_ms=\(markers([stimulus.ends.last!]))"
            : "starts_ms=\(markers(stimulus.starts)) ends_ms=\(markers(stimulus.ends))"
        let firstLater = stimulus.connected ? "first_post_in_later_onset_window" : "first_post_during_later_clause"
        let stepsLater = stimulus.connected ? "steps_in_later_onset_windows" : "steps_during_later_clauses"
        var shortEvidence = ""
        if stimulus.scenario == .short {
            func stepPosts(for step: BrowserStep) -> [Receipt] {
                self.posts.filter { $0.startedStep == step || $0.labels.contains(step) }
            }
            func during(_ at: ContinuousClock.Instant?, clause index: Int) -> Bool {
                guard let at, let timing else { return false }
                let start = timing.origin + PairedAudio.duration(bytes: stimulus.starts[index])
                let end = timing.origin + PairedAudio.duration(bytes: stimulus.ends[index])
                return at >= start && at < end
            }
            let tab = posts.first { $0.kind == "new_tab_key" }?.at
            let google = posts.first { $0.labels == [.google] }?.at
            let deltaLines = deltas.map { "\($0.offset)/\($0.hasWords ? 1 : 0)@\(relative($0.at))" }
            let firstPlans = steps.map { step in relative(requests.first { $0.labels.contains(step) }?.at) }
            let firstInputs = steps.map { step in relative(stepPosts(for: step).first?.at) }
            let startSends = stimulus.starts.map { relative(audio.markerSends[$0]) }
            let endSends = stimulus.ends.map { relative(audio.markerSends[$0]) }
            shortEvidence = " deltas=\(list(deltaLines)) first_plan_by_step_ms=\(list(firstPlans)) first_post_by_step_ms=\(list(firstInputs))"
                + " new_tab_key_ms=\(relative(tab)) google_submit_ms=\(relative(google))"
            if stimulus.connected {
                shortEvidence += " new_tab_key_in_clause_2_onset_window=\(during(tab, clause: 1))"
                    + " google_submit_in_clause_3_onset_window=\(during(google, clause: 2))"
                    + " followup_word_onset_send_ms=\(list(Array(startSends.dropFirst())))"
            } else {
                shortEvidence += " new_tab_key_during_clause_2=\(during(tab, clause: 1))"
                    + " google_submit_during_clause_3=\(during(google, clause: 2))"
                    + " start_boundary_send_ms=\(list(startSends)) end_boundary_send_ms=\(list(endSends))"
            }
        }
        return """
        trial=\(trial) audio_ok=\(audioOK(playback, audio)) voice_ready=\(ready) voice_closed=\(voiceClosed) \(windowMarks) \
        first_word_delta_ms=\(relative(firstWord)) classifier_calls=\(classifierCalls) boundaries=\(list(boundaryLines)) budget_deferrals=\(list(budgetLines)) \
        deliveries=\(events(deliveries)) incremental=\(list(sequences)) requests=\(events(requests)) sends=\(sends) paid_planner_budget=\(plannerBudget.map(String.init) ?? "-") cap_blocks=\(capBlocks) planner_stopped_after_post=\(plannerStoppedAfterPost) posts=\(events(posts)) \
        first_request_ms=\(relative(requests.first?.at)) first_post_ms=\(relative(posts.first?.at)) first_post=\(first) input_ended_ms=\(relative(inputEnded)) \
        \(firstLater)=\(posts.first.map(duringLaterClause) ?? false) posts_before_speech_end=\(before.count) steps_before_speech_end=\(Set(before.flatMap(\.labels)).count) \
        \(stepsLater)=\(Set(posts.filter(duringLaterClause).flatMap(\.labels)).count) steps_while_open=\(Set(whileOpen.flatMap(\.labels)).count) \(stimulus.scenario.rawValue)_while_open=\(allWhileOpen) \
        labels=\(steps.count - gate.missing.count) missing=\(gate.missing.count) detected_missing=\(labels(detected.missing)) missing_labels=\(labels(gate.missing)) unmatched_deliveries=\(detected.extra) \
        repeated_labels=\(detected.repeated) combined=\(detected.combined) early_labels=\(stimulus.connected ? "-" : String(detected.early)) delivery_ordered=\(detected.ordered) \
        noncanonical_deliveries=\(deliveries.filter { !$0.canonical }.count) refused_deliveries=\(detected.refused) completed_steps=\(completed.count) \
        post_missing=\(labels(posted.missing)) post_repeated=\(posted.repeated) post_early=\(stimulus.connected ? "-" : String(posted.early)) post_extra=\(posted.extra) post_ordered=\(posted.ordered) incomplete_address=\(incompleteAddress) \
        dropped=\(playback.dropped) slip_ms=\(Self.milliseconds(playback.scheduleSlip)) send_lag_ms=\(Self.milliseconds(audio.lag)) \
        audio_bytes=\(audio.bytes)/\(playback.expectedBytes) audio_attempted_bytes=\(audio.attemptedBytes) audio_chunks=\(audio.frames)/\(audio.attemptedFrames) reasons=\(list(flags))\(shortEvidence)\(preparation)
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
    private var addressStart: Int?
    private var newTabAddressFocused = false
    private var page: BrowserStep?
    private var searchFieldFocused = false
    private var searchFieldOverflow = false
    private var sealed = false
    private let scenario: StreamScenario
    private let simulateNavigation: Bool

    init(scenario: StreamScenario = .five, simulateNavigation: Bool = false) {
        self.scenario = scenario
        self.simulateNavigation = simulateNavigation
    }

    var evidence: StreamEvidence { lock.withLock { state } }
    var onGoogleHomepage: Bool { lock.withLock { simulateNavigation && page == .google } }
    var googleSearchFocused: Bool { lock.withLock { searchFieldFocused } }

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
            delta(offset: text.utf8.count, hasWords: text.contains { $0.isLetter || $0.isNumber }, at: at)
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
        let labels = BrowserStep.labels(in: text, scenario: scenario)
        let canonical = BrowserStep.words(in: text) == BrowserStep.words(in: labels.map(scenario.speech(for:)).joined(separator: " "))
        update { $0.deliveries.append(.init(at: at, labels: labels, kind: kind, accepted: accepted, canonical: canonical)) }
    }

    func metric(_ metric: ContinuousVoiceInput.Metric) {
        if case .delta(let offset, let hasWords, let at) = metric {
            delta(offset: offset, hasWords: hasWords, at: at)
            return
        }
        update { state in
            switch metric {
            case .budgetDeferred(let at, let eligibleAt):
                state.budgetDeferrals.append((at, eligibleAt))
            case .boundaryRequest(let id, let end, let at):
                state.boundaries.append(.init(id: id, endOffset: end, requested: at))
            case .boundaryResult(let id, _, let outcome, let at):
                if let index = state.boundaries.firstIndex(where: { $0.id == id && $0.result == nil }) {
                    state.boundaries[index].result = (outcome, at)
                }
            case .committed, .delta: break
            }
        }
    }

    private func delta(offset: Int, hasWords: Bool, at: ContinuousClock.Instant) {
        update {
            if hasWords { $0.firstWord = $0.firstWord ?? at }
            if scenario == .short { $0.deltas.append((offset, hasWords, at)) }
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
    func preparation(_ event: PlanPreparationEvent) { update { $0.preparationMarks.append((event, .now)) } }
    func preparationDiagnostic(_ event: PlanPreparationDiagnostic) { update { $0.preparationDiagnostics.append((event, .now)) } }
    func preparationSend() -> Bool {
        lock.withLock {
            guard !sealed, state.preparationSends < 6 else { return false }
            state.preparationSends += 1
            return true
        }
    }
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

    @discardableResult
    func post(_ action: InputAction, limit: Int?) throws -> BrowserStep? {
        try lock.withLock {
            guard !sealed, state.posts.count < (limit ?? 64) else { throw Rejection.cancelled }
            var step: BrowserStep?
            var kind = ""
            let searchClick: Bool
            if case .click(let point, _) = action {
                searchClick = simulateNavigation && page == .google && ProbeFrame.googleSearchField.contains(point)
            } else { searchClick = false }
            if focusesAddress(action) || searchClick {
                if address != nil { state.incompleteAddress += 1 }
                address = ""
                addressStart = state.posts.count
                newTabAddressFocused = false
                searchFieldFocused = searchClick
                searchFieldOverflow = false
                kind = searchClick ? "search_field" : "address"
            } else if case .text(let text) = action, address != nil || newTabAddressFocused {
                if addressStart == nil { addressStart = state.posts.count }
                if searchFieldFocused, text.utf8.count > 64 - (address?.utf8.count ?? 0) { searchFieldOverflow = true }
                address = String(((address ?? "") + text).prefix(64))
                newTabAddressFocused = false
                kind = searchFieldFocused ? "search_field_text" : "address_text"
            } else {
                switch action {
                case .key(let chord):
                    step = scenario.steps.first { $0.completionKey == chord }
                    if step == .google {
                        if searchFieldFocused, page == .google {
                            let query = address?.trimmingCharacters(in: .whitespaces).lowercased()
                            step = !searchFieldOverflow && query == "news" ? .search : nil
                            if step == .search { kind = "search_field_submit" }
                        } else {
                            step = address.flatMap(navigationStep)
                        }
                    }
                case .click(let point, _) where ProbeFrame.newTabButton.contains(point): step = .newTab
                default: break
                }
                if let addressStart {
                    if let step, step == .google || step == .search {
                        state.posts[addressStart].startedStep = step
                    } else {
                        state.incompleteAddress += 1
                    }
                }
                address = nil
                addressStart = nil
                searchFieldFocused = false
                newTabAddressFocused = simulateNavigation && step == .newTab
                if let step, [.newTab, .google, .search].contains(step) { page = step }
            }
            if scenario == .short, kind.isEmpty { kind = Self.actionKind(action, step: step) }
            state.posts.append(.init(at: .now, labels: step.map { [$0] } ?? [], kind: kind))
            return step
        }
    }

    private func focusesAddress(_ action: InputAction) -> Bool {
        switch action {
        case .key(let chord): chord == KeyChord("cmd+l") || (simulateNavigation && chord == KeyChord("cmd+k"))
        case .click(let point, _): simulateNavigation && ProbeFrame.addressBar.contains(point)
        default: false
        }
    }

    private func navigationStep(_ destination: String) -> BrowserStep? {
        if destination == "https://www.google.com" { return .google }
        guard scenario == .short else { return nil }
        let address = destination.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if address == "news" { return .search }
        let url = URLComponents(string: address.contains("://") ? address : "https://" + address)
        guard let url, ["www.google.com", "google.com"].contains(url.host) else { return nil }
        if url.path == "/search", url.queryItems?.contains(where: { $0.name == "q" && $0.value == "news" }) == true {
            return .search
        }
        return (url.path.isEmpty || url.path == "/") && url.query == nil ? .google : nil
    }

    private static func actionKind(_ action: InputAction, step: BrowserStep?) -> String {
        switch action {
        case .key where step == .newTab: "new_tab_key"
        case .key where step == .google || step == .search: "address_submit"
        case .key: "key"
        case .click: "click"
        case .rightClick: "right_click"
        case .move: "move"
        case .dragDown: "drag_down"
        case .dragMove: "drag_move"
        case .dragUp: "drag_up"
        case .scroll: "scroll"
        case .text: "text"
        }
    }
}
