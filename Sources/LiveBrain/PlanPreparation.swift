import Foundation
import Providers
import SkySteerCore

/// Counters and monotonic times for the probe. Preparation carries no task content in telemetry.
package enum PlanPreparationEvent: String, Sendable {
    case admitted, sending, finished, reused, missed
    case graceStarted = "grace_started", graceReady = "grace_ready", graceMissed = "grace_missed"
}

/// Optional synthetic-probe detail. No request, image, speech, or reply bytes are exposed.
package struct PlanPreparationDiagnostic: Sendable {
    package enum Stage: String, Sendable { case candidate, admitted, sending, ready, approved, miss }
    package enum Miss: String, CaseIterable, Sendable {
        case noMatch = "no_match", notReady = "not_ready", expired, stale, sceneMismatch = "scene_mismatch"
        case requestChanged = "request_changed", serviceTier = "service_tier", modelOptions = "model_options"
        case historyChanged = "history_changed", incomplete
    }
    package let stage: Stage
    package let offsets: Range<Int>?
    package let evidence: ContinuousVoiceInput.PreparationCandidate.Evidence?
    package let miss: Miss?
}

/// A protected scene fingerprint. Request bytes separately cover the exact JPEG, prompt and model options.
struct PreparationScene: Equatable, Sendable {
    let pid: Int32
    let app: String
    let focus: LiveTarget
    let windows: [WindowStamp]
    let geometry: LiveGeometry
}

/// Owns only in-memory replies from isolated, single-request connections. It has no input sink.
@MainActor
final class PlanPreparation {
    typealias Candidate = ContinuousVoiceInput.PreparationCandidate
    typealias Snapshot = (candidate: Candidate, scene: PreparationScene, jpeg: Data, message: Data, recordingGeneration: Int, ticket: Int)
    nonisolated static let lane = "lane-1"
    private static let lifetime: Duration = .seconds(2)
    private static let maxPerInstruction = 3
    private static let quietCandidateDelay: Duration = .milliseconds(680)
    private static let spacedCandidateDelay: Duration = .milliseconds(25)
    private static let terminalCandidateDelay: Duration = .milliseconds(10)
    private static let minimumSpacing: Duration = .milliseconds(100)
    private static let idleLifetime: Duration = .seconds(8)
    private static let refill: Duration = .milliseconds(750)
    private static let budgetWindow: Duration = .seconds(60)
    private static let budgetLimit = 12

    private static let grace: Duration = .milliseconds(150)
    private static let minimumGraceAge: Duration = .milliseconds(390)
    private static let maximumGraceAge: Duration = .milliseconds(900)

    private final class Entry {
        let snapshot: Snapshot
        let expires: ContinuousClock.Instant
        let permit: Permit
        let task: Task<Void, Never>
        var sentAt: ContinuousClock.Instant?
        var lines: [String]?

        init(snapshot: Snapshot, expires: ContinuousClock.Instant, permit: Permit, task: Task<Void, Never>) {
            (self.snapshot, self.expires, self.permit, self.task) = (snapshot, expires, permit, task)
        }
    }

    private struct Grace {
        let id: Int
        let deadline: ContinuousClock.Instant
        let completion = AsyncStream<Void>.makeStream()
    }

    private struct Authorization {
        let sequence: Int
        let entry: Entry?
        let offsets: Range<Int>?
        var miss: PlanPreparationDiagnostic.Miss?
        var grace: Grace?
    }

    private struct Offer {
        let candidate: Candidate
        let observedAt: ContinuousClock.Instant
        let snapshot: @MainActor (Candidate) -> Snapshot?
        let validate: @MainActor (Snapshot) -> Bool
        let current: @Sendable () -> Bool
    }

    private final class Permit: @unchecked Sendable {
        private let lock = NSLock()
        private var active = true
        var isActive: Bool { lock.withLock { active } }
        func revoke() { lock.withLock { active = false } }
    }

    private let connect: @Sendable () throws -> any ResponsesChannel
    private let observe: @MainActor (PlanPreparationEvent) -> Void
    private let diagnose: (@MainActor (PlanPreparationDiagnostic) -> Void)?
    private let prewarm: Bool
    private var recentAdmissions: [ContinuousClock.Instant] = []
    private var allowance: (@Sendable () -> Bool)?
    private var inflight: Set<Int> = []
    private var entries: [Int: Entry] = [:]
    private var ended: [Range<Int>: PlanPreparationDiagnostic.Miss] = [:]
    private var queued: Offer?
    private var offerTask: Task<Void, Never>?
    private var idleChannel: (any ResponsesChannel)?
    private var warmTask: Task<Void, Never>?
    private var idleExpiry: Task<Void, Never>?
    private var total = 0
    private var countForOffset = 0
    private var ordinaryForOffset = 0
    private var usedQuietCandidate = false
    private var lastOffset: Int?
    private var lastLength = 0
    private var lastAdmission: ContinuousClock.Instant?
    /// Two requests can use the initial allowance. Each admission moves the bucket's full time by one refill.
    private var fullAt: ContinuousClock.Instant?
    private var authorized: Authorization?

    init(connect: @escaping @Sendable () throws -> any ResponsesChannel,
         prewarm: Bool, observe: @escaping @MainActor (PlanPreparationEvent) -> Void,
         diagnose: (@MainActor (PlanPreparationDiagnostic) -> Void)?) {
        self.connect = connect
        self.prewarm = prewarm
        self.observe = observe
        self.diagnose = diagnose
    }

    func beginSession(allowed: @escaping @Sendable () -> Bool) {
        allowance = allowed
        warm()
    }

    private func hasBudget(at now: ContinuousClock.Instant) -> Bool {
        recentAdmissions.removeAll { $0.duration(to: now) >= Self.budgetWindow }
        return recentAdmissions.count < Self.budgetLimit
    }

    private func warm() {
        guard prewarm, let allowance, allowance(), hasBudget(at: .now), idleChannel == nil, warmTask == nil else { return }
        warmTask = Task.detached { [weak self, connect, allowance] in
            guard !Task.isCancelled, allowance() else { return }
            let channel = try? connect()
            guard !Task.isCancelled, let self else { return channel?.close() ?? () }
            await self.keepIdle(channel)
        }
    }

    private func keepIdle(_ channel: (any ResponsesChannel)?) {
        guard !Task.isCancelled, allowance?() == true else { return channel?.close() ?? () }
        warmTask = nil
        idleChannel = channel
        guard channel != nil else { return }
        idleExpiry = Task { [weak self] in
            do { try await Task.sleep(for: Self.idleLifetime) } catch { return }
            guard !Task.isCancelled else { return }
            self?.closeIdle()
        }
    }

    private func closeIdle() {
        idleExpiry?.cancel()
        idleExpiry = nil
        if let channel = idleChannel {
            idleChannel = nil
            Task.detached { channel.close() }
        }
    }

    func offer(_ candidate: Candidate?, snapshot: @escaping @MainActor (Candidate) -> Snapshot?,
               validate: @escaping @MainActor (Snapshot) -> Bool, current: @escaping @Sendable () -> Bool) {
        for (id, entry) in entries {
            let old = entry.snapshot.candidate
            if candidate?.startOffset != old.startOffset
                || candidate?.text.prefix(old.text.count).utf8.elementsEqual(old.text.utf8) != true {
                end(id, reason: .stale)
            }
        }
        // Keep the exact punctuation snapshot when another delta arrives during its short admission window.
        if let candidate, let previous = queued?.candidate, previous.evidence.isPunctuation,
           previous.startOffset == candidate.startOffset,
           previous.observedAt.duration(to: candidate.observedAt) <= .milliseconds(40),
           candidate.text.prefix(previous.text.count).utf8.elementsEqual(previous.text.utf8) {
            return
        }
        offerTask?.cancel()
        offerTask = nil
        queued = nil
        guard let candidate, hasBudget(at: .now), candidate.text.utf8.count >= 12,
              candidate.text.utf8.count <= 512, candidate.endOffset - candidate.startOffset == candidate.text.utf8.count else { return }
        if lastOffset != candidate.startOffset {
            lastOffset = candidate.startOffset
            countForOffset = 0
            lastLength = 0
            ordinaryForOffset = 0
            usedQuietCandidate = false
        }
        report(.candidate, offsets: offsets(candidate), evidence: candidate.evidence)
        // If the dense fallback already spent a slot, prefer a second spaced snapshot over reserving
        // the last slot for punctuation that may never arrive.
        let canUseOrdinarySlot = ordinaryForOffset < Self.maxPerInstruction - 1
            || (candidate.evidence == .spaced && usedQuietCandidate)
        guard countForOffset < Self.maxPerInstruction,
              candidate.text.utf8.count >= lastLength + (candidate.evidence.isPunctuation ? 1 : 4),
              candidate.evidence.isPunctuation || canUseOrdinarySlot,
              candidate.evidence != .words || !usedQuietCandidate else { return }
        queued = Offer(candidate: candidate, observedAt: candidate.observedAt, snapshot: snapshot, validate: validate, current: current)
        if candidate.evidence.isPunctuation, inflight.count >= 2,
           let obsolete = entries.first(where: { id, entry in
               inflight.contains(id) && entry.snapshot.candidate.evidence == .words
                   && entry.snapshot.candidate.endOffset != candidate.unpunctuatedEndOffset
           }) {
            end(obsolete.key, reason: .stale)
        }
        scheduleOffer()
    }

    private func scheduleOffer() {
        guard offerTask == nil, let queued, inflight.count < 2, queued.current() else { return }
        let now = ContinuousClock.now
        let delay: Duration
        switch queued.candidate.evidence {
        case .words: delay = Self.quietCandidateDelay
        case .spaced: delay = Self.spacedCandidateDelay
        case .terminal, .punctuation: delay = Self.terminalCandidateDelay
        }
        let due = max(queued.observedAt + delay, lastAdmission.map { $0 + Self.minimumSpacing } ?? now,
                      fullAt.map { $0 - Self.refill } ?? now)
        offerTask = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: due) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.offerTask = nil
            guard self.inflight.count < 2, let offer = self.queued else { return }
            self.queued = nil
            guard offer.current(), self.hasBudget(at: .now), offer.observedAt.duration(to: .now) < Self.lifetime,
                  let ready = offer.snapshot(offer.candidate) else { return }
            self.launch(ready, validate: offer.validate, current: offer.current)
        }
    }

    private func launch(_ snapshot: Snapshot, validate: @escaping @MainActor (Snapshot) -> Bool,
                        current: @escaping @Sendable () -> Bool) {
        total += 1
        countForOffset += 1
        if !snapshot.candidate.evidence.isPunctuation { ordinaryForOffset += 1 }
        if snapshot.candidate.evidence == .words { usedQuietCandidate = true }
        lastLength = snapshot.candidate.text.utf8.count
        let now = ContinuousClock.now
        lastAdmission = now
        fullAt = max(now, fullAt ?? now) + Self.refill
        recentAdmissions.append(now)
        let id = total, expires = ContinuousClock.now + Self.lifetime
        let permit = Permit()
        let warmChannel = idleChannel
        idleChannel = nil
        idleExpiry?.cancel()
        idleExpiry = nil
        warm()
        inflight.insert(id)
        let task = Task { [weak self, connect] in
            do {
                let lines = try await Self.read(snapshot.message, expires: expires, connect: {
                    if let warmChannel { return warmChannel }
                    return try connect()
                }, current: {
                    permit.isActive && current()
                }, didSend: {
                    self?.entries[id]?.sentAt = .now
                }) {
                    guard let self, self.entries[id] != nil, validate(snapshot) else { return false }
                    self.observe(.sending)
                    self.report(.sending, offsets: self.offsets(snapshot.candidate), evidence: snapshot.candidate.evidence)
                    return true
                }
                self?.inflight.remove(id)
                self?.scheduleOffer()
                guard !Task.isCancelled, let self else { return }
                if let grace = self.authorized?.grace, grace.id == id {
                    let timely = ContinuousClock.now < grace.deadline
                    if timely { self.authorized?.entry?.lines = lines }
                    grace.completion.continuation.finish()
                    guard timely else { return }
                } else if let entry = self.entries[id] {
                    entry.lines = lines
                } else { return }
                self.observe(.finished)
                self.report(.ready, offsets: snapshot.candidate.startOffset..<snapshot.candidate.endOffset,
                            evidence: snapshot.candidate.evidence)
                guard self.entries[id] != nil else { return }
                try await ContinuousClock().sleep(until: expires)
                self.end(id, reason: .expired)
            } catch {
                warmChannel?.close()
                self?.inflight.remove(id)
                if self?.entries[id] != nil {
                    self?.end(id, reason: ContinuousClock.now >= expires ? .expired : .incomplete)
                }
                if let grace = self?.authorized?.grace, grace.id == id {
                    self?.authorized?.miss = .incomplete
                    grace.completion.continuation.finish()
                }
                self?.scheduleOffer()
            }
        }
        entries[id] = Entry(snapshot: snapshot, expires: expires, permit: permit, task: task)
        observe(.admitted)
        report(.admitted, offsets: offsets(snapshot.candidate), evidence: snapshot.candidate.evidence)
    }

    /// Called only after the real speech boundary independently confirms an append.
    func authorize(sequence: Int, text: String, offsets: Range<Int>?, ticket: Int) {
        clearAuthorization()
        let hit = entries.first { _, entry in
            let candidate = entry.snapshot.candidate
            return offsets == (candidate.startOffset..<candidate.endOffset)
                && candidate.text.utf8.elementsEqual(text.utf8)
        }
        var accepted: Entry?
        var grace: Grace?
        let miss: PlanPreparationDiagnostic.Miss?
        let now = ContinuousClock.now
        if let (id, hit) = hit {
            if hit.snapshot.ticket != ticket { miss = .stale }
            else if hit.expires <= now { miss = .expired }
            else if hit.lines != nil { accepted = hit; miss = nil }
            else if let sentAt = hit.sentAt, sentAt.duration(to: now) >= Self.minimumGraceAge,
                    sentAt.duration(to: now) < Self.maximumGraceAge {
                accepted = entries.removeValue(forKey: id)
                grace = Grace(id: id, deadline: min(now + Self.grace, sentAt + Self.maximumGraceAge, hit.expires))
                miss = nil
            } else { miss = .notReady }
        } else if let offer = queued, offsets == self.offsets(offer.candidate), text.utf8.elementsEqual(offer.candidate.text.utf8) {
            miss = .notReady
        } else {
            miss = offsets.flatMap { ended[$0] } ?? .noMatch
        }
        report(.approved, offsets: offsets, evidence: hit?.value.snapshot.candidate.evidence, miss: miss)
        clearCandidates()
        authorized = Authorization(sequence: sequence, entry: accepted, offsets: offsets, miss: miss, grace: grace)
    }

    /// The request is already on the wire. A separate deadline wakes this waiter even if transport cancellation hangs.
    func waitIfEligible(sequence: Int, matches: (Snapshot) -> Bool) async {
        guard !Task.isCancelled, let bound = authorized, bound.sequence == sequence, let entry = bound.entry, entry.lines == nil,
              let grace = bound.grace, bound.miss == nil, .now < grace.deadline, matches(entry.snapshot) else { return }
        observe(.graceStarted)
        let timeout = Task {
            do { try await ContinuousClock().sleep(until: grace.deadline) } catch { return }
            grace.completion.continuation.finish()
        }
        var completion = grace.completion.stream.makeAsyncIterator()
        _ = await completion.next()
        timeout.cancel()
        let ready = !Task.isCancelled && authorized?.grace?.id == grace.id && entry.lines != nil
        observe(ready ? .graceReady : .graceMissed)
        if !ready, authorized?.grace?.id == grace.id {
            if authorized?.miss == nil { authorized?.miss = .notReady }
            discard(entry)
        }
    }

    func take(sequence: Int, scene: () -> PreparationScene?, request: LiveRequest, recordingGeneration: Int?,
              reportOutcome: (PlanPreparationDiagnostic.Miss?) -> Void) -> [String]? {
        guard let bound = authorized, bound.sequence == sequence else { return nil }
        clearAuthorization()
        func miss(_ reason: PlanPreparationDiagnostic.Miss) -> [String]? {
            observe(.missed)
            report(.miss, offsets: bound.offsets, evidence: bound.entry?.snapshot.candidate.evidence, miss: reason)
            reportOutcome(reason)
            return nil
        }
        guard let entry = bound.entry, let lines = entry.lines else {
            return miss(bound.miss ?? (bound.grace == nil ? .noMatch : .notReady))
        }
        guard entry.expires > .now else { return miss(.expired) }
        guard entry.snapshot.recordingGeneration == recordingGeneration else { return miss(.stale) }
        guard let scene = scene(), entry.snapshot.scene == scene,
              entry.snapshot.jpeg == request.frame.jpeg else { return miss(.sceneMismatch) }
        guard request.chain == nil, request.detail == nil, request.notes == nil, request.earlier.isEmpty,
              let actual = try? request.message(chain: nil, lane: Self.lane, sorted: true) else { return miss(.requestChanged) }
        guard actual == entry.snapshot.message else {
            return miss(diagnose == nil ? .requestChanged : difference(entry.snapshot.message, actual))
        }
        observe(.reused)
        reportOutcome(nil)
        return lines
    }

    func clearCandidates() {
        offerTask?.cancel()
        offerTask = nil
        queued = nil
        for entry in entries.values { discard(entry) }
        entries.removeAll()
        ended.removeAll()
    }

    private func offsets(_ candidate: Candidate) -> Range<Int> { candidate.startOffset..<candidate.endOffset }

    private func end(_ id: Int, reason: PlanPreparationDiagnostic.Miss) {
        guard let removed = entries.removeValue(forKey: id) else { return }
        ended[offsets(removed.snapshot.candidate)] = reason
        discard(removed)
    }

    private func report(_ stage: PlanPreparationDiagnostic.Stage, offsets: Range<Int>?,
                        evidence: Candidate.Evidence? = nil, miss: PlanPreparationDiagnostic.Miss? = nil) {
        diagnose?(.init(stage: stage, offsets: offsets, evidence: evidence, miss: miss))
    }

    private func difference(_ prepared: Data, _ actual: Data) -> PlanPreparationDiagnostic.Miss {
        guard let a = (try? JSONSerialization.jsonObject(with: prepared)) as? [String: Any],
              let b = (try? JSONSerialization.jsonObject(with: actual)) as? [String: Any]
        else { return .requestChanged }
        if a["service_tier"] as? String != b["service_tier"] as? String { return .serviceTier }
        if a["model"] as? String != b["model"] as? String
            || a["reasoning"] as? [String: String] != b["reasoning"] as? [String: String] { return .modelOptions }
        if let a = a["input"] as? [NSDictionary], let b = b["input"] as? [NSDictionary],
           Array(a.dropLast()) != Array(b.dropLast()) { return .historyChanged }
        return .requestChanged
    }

    private func discard(_ entry: Entry) {
        entry.permit.revoke()
        let task = entry.task
        Task.detached { task.cancel() }
    }

    private func clearAuthorization() {
        if let grace = authorized?.grace {
            grace.completion.continuation.finish()
            if let entry = authorized?.entry { discard(entry) }
        }
        authorized = nil
    }

    func invalidate() {
        clearCandidates()
        clearAuthorization()
        lastOffset = nil
        lastLength = 0
        countForOffset = 0
        ordinaryForOffset = 0
        usedQuietCandidate = false
    }

    func endSession() {
        invalidate()
        allowance = nil
        warmTask?.cancel()
        warmTask = nil
        closeIdle()
    }

    private nonisolated static func read(_ message: Data, expires: ContinuousClock.Instant,
                                         connect: @escaping @Sendable () throws -> any ResponsesChannel,
                                         current: @escaping @Sendable () -> Bool,
                                         didSend: @escaping @MainActor @Sendable () -> Void,
                                         validate: @escaping @MainActor @Sendable () -> Bool) async throws -> [String] {
        try Task.checkCancellation()
        guard current() else { throw CancellationError() }
        let channel = try connect()
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: [String].self) { group in
                defer { group.cancelAll(); channel.close() }
                group.addTask {
                    try await channel.opened()
                    try Task.checkCancellation()
                    guard await validate(), current(), !Task.isCancelled, ContinuousClock.now < expires
                    else { throw CancellationError() }
                    try await channel.send(String(decoding: message, as: UTF8.self))
                    await didSend()
                    var reply = LiveReply(), lines: [String] = [], remaining = 128 * 1024
                    while !Task.isCancelled {
                        let raw = try await channel.receive()
                        guard raw.utf8.count <= remaining,
                              let event = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                              let kind = event["type"] as? String else { throw ProviderError.streamEnded }
                        remaining -= raw.utf8.count
                        if kind == "error" || kind == "response.failed" || kind == "response.incomplete"
                            || kind.hasPrefix("response.refusal") { throw ProviderError.streamEnded }
                        if let responseLane = event["stream_id"] as? String, responseLane != lane { continue }
                        if kind == "response.completed" {
                            guard let response = event["response"] as? [String: Any],
                                  response["status"] == nil || response["status"] as? String == "completed",
                                  response["id"] as? String != nil
                            else { throw ProviderError.streamEnded }
                        }
                        let finished = try reply.take(event, log: nil, onFirst: {}, onLine: { lines.append($0) })
                        guard lines.count <= 64 else { throw ProviderError.streamEnded }
                        if finished, !lines.isEmpty { return lines }
                        if finished { throw ProviderError.streamEnded }
                    }
                    throw CancellationError()
                }
                group.addTask {
                    try await ContinuousClock().sleep(until: expires)
                    throw ProviderError.timeout
                }
                guard let result = try await group.next() else { throw ProviderError.streamEnded }
                return result
            }
        } onCancel: { channel.close() }
    }
}
