import Foundation

/// A single opt-in listening session. Main-actor callbacks are ordered and can synchronously abort the session.
/// The caller owns microphone permission, Execute consent, and the handling of each instruction.
/// On Stop or Takeover, invalidate the action gate and call `abort()` synchronously. Await `teardown()`
/// before opening a fresh instance under new consent. An ended session never resumes or replays its buffer.
/// There is no client-side listening deadline. Provider closure, exhausted classification attempts, and the
/// 16 KiB combined limit on pending and archived ignored speech end the session. Unresolved words expire
/// after 20 seconds by default. Idle Minimal delay can retain expired speech solely for scope checks.
/// Closed speech can stay for scope without an expiry. Only its last 384 UTF-8
/// bytes can remain in the verbatim reply window. Earlier bytes accompany classification as context.
@MainActor
package final class ContinuousVoiceInput {
    package enum TransportMode: Sendable {
        case live, liveWithDecisions, minimalDelay

        package var endpoint: URL {
            self == .minimalDelay ? OpenAITranscriptionSocket.endpoint : LiveHandsFreeInput.endpoint
        }
    }

    package struct Instruction: Sendable, Equatable {
        /// Exactly the consumed transcript bytes, including any leading whitespace.
        package let text: String
        package let startOffset: Int
        package let endOffset: Int
        package let at: ContinuousClock.Instant
    }

    package struct PreparationCandidate: Sendable {
        package enum Evidence: String, Sendable {
            case words, spaced, punctuation, terminal

            package var isPunctuation: Bool { self == .punctuation || self == .terminal }
        }

        package let text: String
        package let startOffset: Int
        package let endOffset: Int
        package let evidence: Evidence
        package let observedAt: ContinuousClock.Instant
        /// A punctuation-only update preserves the preceding exact spoken slice as a separate candidate.
        package let unpunctuatedEndOffset: Int?

        package init(text: String, startOffset: Int, endOffset: Int, evidence: Evidence = .words,
                     unpunctuatedEndOffset: Int? = nil, observedAt: ContinuousClock.Instant = .now) {
            (self.text, self.startOffset, self.endOffset) = (text, startOffset, endOffset)
            self.evidence = evidence
            self.unpunctuatedEndOffset = unpunctuatedEndOffset
            self.observedAt = observedAt
        }
    }

    /// Partial speech is exposed only to an explicitly enabled, read-only preparation consumer.
    package var onPreparationCandidate: (@MainActor (PreparationCandidate?) -> Void)?
    /// The consumer owns the queue and can permit recovery only while no confirmed work is in flight.
    package var canRecoverIdleExpiry: (@MainActor () -> Bool)?

    package enum BoundaryOutcome: String, Sendable {
        case wait, held, append, correction, cancel, ignore, stale, superseded, invalid, failed
    }

    package enum Metric: Sendable {
        case delta(endOffset: Int, hasWords: Bool, at: ContinuousClock.Instant)
        case boundaryRequest(id: Int, endOffset: Int, at: ContinuousClock.Instant)
        case boundaryResult(id: Int, endOffset: Int, outcome: BoundaryOutcome, at: ContinuousClock.Instant)
        case budgetDeferred(at: ContinuousClock.Instant, eligibleAt: ContinuousClock.Instant)
        case committed(endOffset: Int, at: ContinuousClock.Instant)
    }

    package enum Failure: String, Error, Sendable {
        case handshakeTimeout, providerError, disconnected, invalidPCM, microphone, audioEnded
        case invalidTranscript, transcriptLimit, classifierUnavailable, pendingSpeechExpired, speechBoundaryTimeout, audioLimit
    }

    package enum Event: Sendable {
        case ready(ContinuousClock.Instant)
        case level(Double)
        case append(Instruction)
        case correction(Instruction)
        case cancel(Instruction)
        case metric(Metric)
        case idleSpeechExpired
        case awaitingSpeechBoundary
        case speechBoundaryReconciled(repeatSpeech: Bool)
        case failed(Failure)
    }

    package struct Timing: Sendable {
        let minimumInterval: Duration
        let fallbackDelay: Duration
        let decisionDelay: Duration
        let classificationTimeout: Duration
        let handshakeTimeout: Duration
        let shutdownTimeout: Duration
        let quietPeriod: Duration
        let pendingSpeechTimeout: Duration
        let speechBoundaryTimeout: Duration
        let burstCapacity: Int
        let tokenInterval: Duration

        package init(minimumInterval: Duration = .milliseconds(170), fallbackDelay: Duration = .milliseconds(25),
                     decisionDelay: Duration = .zero, classificationTimeout: Duration = .seconds(7),
                     handshakeTimeout: Duration = .seconds(8), shutdownTimeout: Duration = .seconds(2),
                     quietPeriod: Duration = .milliseconds(1_250), pendingSpeechTimeout: Duration = .seconds(20),
                     speechBoundaryTimeout: Duration = .seconds(8),
                     burstCapacity: Int = 9, tokenInterval: Duration = .milliseconds(600)) {
            precondition(burstCapacity > 0 && tokenInterval > .zero)
            self.minimumInterval = minimumInterval
            self.fallbackDelay = fallbackDelay
            self.decisionDelay = decisionDelay
            self.classificationTimeout = classificationTimeout
            self.handshakeTimeout = handshakeTimeout
            self.shutdownTimeout = shutdownTimeout
            self.quietPeriod = quietPeriod
            self.pendingSpeechTimeout = pendingSpeechTimeout
            self.speechBoundaryTimeout = speechBoundaryTimeout
            self.burstCapacity = burstCapacity
            self.tokenInterval = tokenInterval
        }
    }

    private enum State { case idle, listening, ended }
    private struct Check {
        let id: Int
        let input: VoiceBoundaryInput
        let endOffset: Int
        let recovery: Recovery?

        var exclusive: Bool { recovery != nil || input.quietRecheck || input.proposedIgnoreBytes != nil }
    }
    private struct Flight {
        let check: Check
        let started: ContinuousClock.Instant
        let task: Task<Void, Never>
        let watchdog: Task<Void, Never>
        var timedOut = false
    }
    private struct Recovery {
        let kind: VoiceBoundaryProposal.Kind
        let prefix: String
        let end: String.Index
        let ignoredPrefix: String
        let text: String
    }
    private struct HeldApproval {
        let kind: VoiceBoundaryProposal.Kind
        let prefix: String
        let text: String
        let start: Int
        let check: Check
        let allowsDetachedComma: Bool
    }
    private struct PendingWords {
        let endOffset: Int
        let receivedAt: ContinuousClock.Instant
    }

    private let audio: any AudioSource
    private let makeSocket: @Sendable () throws -> any TranscriptionSocket
    private let classifier: any VoiceBoundaryClassifier
    private let mode: TransportMode
    private let timing: Timing
    private let observe: @MainActor (Event) -> Void
    private let stopping = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    private var state = State.idle
    private var ready = false
    private var runner: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var scheduledFor: ContinuousClock.Instant?
    private var flights: [Int: Flight] = [:]
    private var lastSlowFlightRelief: ContinuousClock.Instant?
    private static let slowFlightAge: Duration = .milliseconds(1_100)
    private var lastCheckID = 0
    /// A newer result or a change in consumed context fences earlier snapshots.
    private var resolvedThrough = 0
    private var expiryTimer: Task<Void, Never>?

    private var pending = ""
    private var recentContext = ""
    /// Closed speech before the reply window stays visible to both checks until an action consumes it.
    private var archivedClosedSpeech = ""
    /// The exact tail of closed speech at the front of pending.
    private var closedIgnoreBytes: Int?
    /// A partial ignore is only a proposal until a check confirms a separate action.
    private var proposedIgnoreBytes: Int?
    /// A staged but not yet dispatched unhinted check of an exact transcript snapshot.
    private var recoveryCheck: (input: VoiceBoundaryInput, recovery: Recovery)?
    private var heldApproval: HeldApproval?
    private var minimalItemEnd: Int?
    private enum ExpiredSpeech {
        case awaitingItemEnd(until: ContinuousClock.Instant, heardWords: Bool)
        case closed(through: Int)
    }
    private var expiredSpeech: ExpiredSpeech?
    private var expiredPrefixBytes: Int? {
        guard case .closed(let through) = expiredSpeech else { return nil }
        return through - consumed
    }
    /// A strict check that waited at this exact word edge. Only a reconciled item ending can reopen it.
    private var deferredWordEdgeCheck: Check?
    private var pendingWords: [PendingWords] = []
    private var pendingBeganIdle = false
    private var expiryAt: ContinuousClock.Instant?
    private var consumed = 0
    private var endOffset = 0
    private var lastDeltaAt: ContinuousClock.Instant?
    private var lastPreparationWordAt: ContinuousClock.Instant?
    private struct PreparationEnd {
        let offset: Int
        let at: ContinuousClock.Instant
        let evidence: PreparationCandidate.Evidence
        let unpunctuatedEnd: Int?
    }
    private static let preparationHistoryAge: Duration = .milliseconds(1_500)
    // Pending holds the bytes. These three observed ends preserve exact delta slices across an append.
    private var preparationEnds: [PreparationEnd] = []
    private var lastPreparationWords: PreparationEnd?
    private var pauses: [Int] = []
    /// Absolute transcript offsets identify the text revision independently of prefix consumption.
    private var waitingOffset: Int?
    private var quietCheckedOffset: Int?
    private var latestSource = 0
    private var lastCheckedSource = 0
    private var firstUnchecked: ContinuousClock.Instant?
    private var decisionDue: ContinuousClock.Instant?
    private var lastRequest: ContinuousClock.Instant?
    /// Virtual time when the bucket will be full again if no more checks are sent.
    private var budgetFullAt: ContinuousClock.Instant?
    private var reportedBudgetDeadline: ContinuousClock.Instant?
    private var classifierFailures = 0

    package convenience init(apiKey: String, mode: TransportMode, audio: any AudioSource = Microphone(),
                             observe: @escaping @MainActor (Event) -> Void) throws {
        let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: apiKey)
        self.init(audio: audio, makeSocket: {
            try OpenAITranscriptionSocket(apiKey: apiKey, endpoint: mode.endpoint)
        }, classifier: classifier, mode: mode, timing: .init(), observe: observe)
    }

    package convenience init(audio: any AudioSource, socket: any TranscriptionSocket,
                             classifier: any VoiceBoundaryClassifier, decisions: Bool, timing: Timing = .init(),
                             observe: @escaping @MainActor (Event) -> Void) {
        self.init(audio: audio, socket: socket, classifier: classifier, mode: decisions ? .liveWithDecisions : .live,
                  timing: timing, observe: observe)
    }

    package convenience init(audio: any AudioSource, socket: any TranscriptionSocket,
                             classifier: any VoiceBoundaryClassifier, mode: TransportMode, timing: Timing = .init(),
                             observe: @escaping @MainActor (Event) -> Void) {
        self.init(audio: audio, makeSocket: { socket }, classifier: classifier, mode: mode,
                  timing: timing, observe: observe)
    }

    private init(audio: any AudioSource, makeSocket: @escaping @Sendable () throws -> any TranscriptionSocket,
                 classifier: any VoiceBoundaryClassifier, mode: TransportMode, timing: Timing,
                 observe: @escaping @MainActor (Event) -> Void) {
        self.audio = audio
        self.makeSocket = makeSocket
        self.classifier = classifier
        self.mode = mode
        self.timing = timing
        self.observe = observe
    }

    deinit {
        stopping.continuation.finish()
        runner?.cancel()
        timer?.cancel()
        for flight in flights.values {
            flight.task.cancel()
            flight.watchdog.cancel()
        }
        expiryTimer?.cancel()
    }

    package func start() {
        guard state == .idle else { return }
        state = .listening
        runner = Task.detached { [weak self, audio, makeSocket, timing, mode, stopping] in
            do {
                try Task.checkCancellation()
                let socket = try makeSocket()
                let level: @Sendable (Double) async -> Void = { [weak self] level in
                    await self?.receivedLevel(level)
                }
                let receive: @Sendable (LiveHandsFreeInput.Observation) async -> Void = { [weak self] event in
                    await self?.receive(event)
                }
                switch mode {
                case .minimalDelay:
                    try await MinimalDelayTranscription(audio: audio, socket: socket).run(
                        stopping: stopping.stream, handshakeTimeout: timing.handshakeTimeout, level: level, receive: receive)
                case .live, .liveWithDecisions:
                    let live = LiveHandsFreeInput(audio: audio, socket: socket, observe: { _ in })
                    try await live.runContinuously(decisions: mode == .liveWithDecisions, stopping: stopping.stream,
                                                   handshakeTimeout: timing.handshakeTimeout, shutdownTimeout: timing.shutdownTimeout,
                                                   level: level, receive: receive)
                }
                await self?.fail(.disconnected)
            } catch {
                await self?.fail(Self.failure(error))
            }
        }
    }

    /// Drop pending text and fence any callback immediately. Transport cleanup runs asynchronously.
    package func abort() {
        guard state != .ended else { return }
        state = .ended
        stopPreparation()
        pending = ""
        recentContext = ""
        archivedClosedSpeech = ""
        closedIgnoreBytes = nil
        proposedIgnoreBytes = nil
        recoveryCheck = nil
        heldApproval = nil
        deferredWordEdgeCheck = nil
        expiredSpeech = nil
        pendingWords.removeAll()
        expiryTimer?.cancel()
        expiryTimer = nil
        expiryAt = nil
        pauses.removeAll()
        cancelCheckTimer()
        for flight in flights.values {
            flight.task.cancel()
            flight.watchdog.cancel()
        }
        flights.removeAll()
        if ready {
            stopping.continuation.yield(())
        } else {
            runner?.cancel()
        }
        stopping.continuation.finish()
    }

    /// Abort and wait for capture and the socket. An injected classifier that ignores task cancellation
    /// may still return later. Its result is fenced by abort.
    package func teardown() async {
        abort()
        await runner?.value
    }

    private func fail(_ failure: Failure) {
        guard state == .listening else { return }
        abort()
        observe(.failed(failure))
    }

    private nonisolated static func failure(_ error: Error) -> Failure {
        if let failure = error as? Failure { return failure }
        return switch error as? LiveHandsFreeInput.Failure {
        case .handshakeTimeout: .handshakeTimeout
        case .providerError: .providerError
        case .invalidPCM: .invalidPCM
        case .microphone: .microphone
        case .audioEnded: .audioEnded
        case .invalidTranscript: .invalidTranscript
        default: .disconnected
        }
    }

    private func receivedLevel(_ level: Double) {
        guard state == .listening else { return }
        observe(.level(level))
    }

    private func receive(_ event: LiveHandsFreeInput.Observation) {
        guard state == .listening else { return }
        _ = expirePending(at: .now)
        guard state == .listening else { return }
        switch event {
        case .ready(let at):
            ready = true
            observe(.ready(at))
        case .transcript(let sequence, let delta, let at):
            // Archiving closed speech limits the reply, while these bytes still count toward the input cap.
            let bytes = delta.utf8.count
            guard bytes <= 16_384 - archivedClosedSpeech.utf8.count - (endOffset - consumed) else {
                return fail(.transcriptLimit)
            }
            // A gap in transcript delivery is only a hint. Record it before adding the new text,
            // so the classifier can distinguish the two sides without changing a verbatim prefix.
            if isQuiet(at: at) { rememberPause() }
            lastDeltaAt = at
            latestSource = sequence
            recoveryCheck = nil
            deferredWordEdgeCheck = nil
            if !preservesHeldAppend(adding: delta) { heldApproval = nil }
            let previousEnd = endOffset
            endOffset += bytes
            pending += delta
            let lastWordEnd = Self.lastWordEnd(in: delta, totalBytes: bytes)
            // Deltas of an expired item remain scope only until its final text reconciles with all its deltas.
            if case .awaitingItemEnd(let until, let heardWords) = expiredSpeech {
                expiredSpeech = .awaitingItemEnd(until: until, heardWords: heardWords || lastWordEnd != nil)
                observe(.metric(.delta(endOffset: endOffset, hasWords: lastWordEnd != nil, at: at)))
                return
            }
            if let lastWordEnd {
                if pendingWords.isEmpty {
                    pendingBeganIdle = mode == .minimalDelay && canRecoverIdleExpiry?() == true
                }
                pendingWords.append(.init(endOffset: endOffset - bytes + lastWordEnd, receivedAt: at))
                updateExpiry()
                guard !expirePending(at: .now) else { return }
            }
            observe(.metric(.delta(endOffset: endOffset, hasWords: lastWordEnd != nil, at: at)))
            guard state == .listening, !pendingWords.isEmpty else { return }
            if !releaseHeldApproval(at: at) {
                offerPreparation(delta: delta, hasWords: lastWordEnd != nil, previousEnd: previousEnd, at: at)
                if firstUnchecked == nil { firstUnchecked = at }
            }
            schedule()
        case .transcriptItemEnded:
            guard mode == .minimalDelay else { return }
            minimalItemEnd = endOffset
            if case .awaitingItemEnd(_, let heardWords) = expiredSpeech {
                expiredSpeech = .closed(through: endOffset)
                updateExpiry()
                rememberPause()
                observe(.speechBoundaryReconciled(repeatSpeech: heardWords))
                return
            }
            let now = ContinuousClock.now
            if releaseHeldApproval(at: now) || recheckEndedWordEdge(at: now) { schedule() }
        case .decision(let source, let affirmative, let at):
            // A result can arrive after later deltas. It may advance a check only while the source
            // still belongs to the unchecked input. The classifier sees all current text.
            guard mode == .liveWithDecisions, source > lastCheckedSource, firstUnchecked != nil else { return }
            decisionDue = affirmative ? at.advanced(by: timing.decisionDelay) : nil
            schedule()
        case .delegation, .rejected:
            break
        }
    }

    private func preservesHeldAppend(adding delta: String) -> Bool {
        guard let held = heldApproval, held.kind == .append, !held.check.exclusive else { return false }
        // Pure ASCII whitespace follows the existing stale-append rule. The only other eligible
        // delta is a single comma after a separately approved, unchanged whole snapshot.
        if Self.isASCIIWhitespace(delta.utf8) { return true }
        return held.allowsDetachedComma && delta.utf8.count == 1 && delta.utf8.first == 0x2C
            && held.check.id == lastCheckID && held.check.id == resolvedThrough && held.check.endOffset == endOffset
            && held.prefix.utf8.elementsEqual(pending.utf8)
    }

    private func offerPreparation(delta: String, hasWords: Bool, previousEnd: Int, at: ContinuousClock.Instant) {
        guard let onPreparationCandidate else { return }
        let spaced = hasWords && lastPreparationWordAt.map { $0.duration(to: at) >= .milliseconds(280) } == true
        if hasWords { lastPreparationWordAt = at }
        let terminal = delta.range(of: #"\p{Sentence_Terminal}\s*$"#, options: .regularExpression) != nil
        let punctuation = delta.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars
        let singlePunctuation = punctuation.count == 1 && punctuation.first.map(CharacterSet.punctuationCharacters.contains) == true
        guard hasWords || terminal || singlePunctuation else { return }
        guard expiredSpeech == nil, closedIgnoreBytes == nil, proposedIgnoreBytes == nil,
              !flights.values.contains(where: { $0.check.exclusive }), pending.utf8.count <= 512 else {
            return clearPreparation()
        }
        let evidence: PreparationCandidate.Evidence = terminal ? .terminal : singlePunctuation ? .punctuation : spaced ? .spaced : .words
        let unpunctuatedEnd = !hasWords && evidence.isPunctuation ? previousEnd : nil
        prunePreparation(at: at)
        if let unpunctuatedEnd, let words = lastPreparationWords, words.offset == unpunctuatedEnd,
           words.at.duration(to: at) < Self.preparationHistoryAge, preparationEnds.last?.offset != words.offset {
            rememberPreparation(words)
        }
        let end = PreparationEnd(offset: endOffset, at: at, evidence: evidence, unpunctuatedEnd: unpunctuatedEnd)
        if hasWords { lastPreparationWords = end }
        if evidence != .words { rememberPreparation(end) }
        onPreparationCandidate(.init(text: pending, startOffset: consumed, endOffset: endOffset,
                                     evidence: evidence, unpunctuatedEndOffset: unpunctuatedEnd, observedAt: at))
    }

    private func rememberPreparation(_ end: PreparationEnd) {
        if preparationEnds.count == 3 { preparationEnds.removeFirst() }
        preparationEnds.append(end)
    }

    /// Called by the opt-in consumer once the preceding action has succeeded.
    package func recentPreparationCandidate() -> PreparationCandidate? {
        guard state == .listening, onPreparationCandidate != nil, expiredSpeech == nil, !pendingWords.isEmpty, recoveryCheck == nil,
              closedIgnoreBytes == nil, proposedIgnoreBytes == nil,
              !flights.values.contains(where: { $0.check.exclusive }) else { return nil }
        prunePreparation(at: .now)
        for end in preparationEnds {
            let length = end.offset - consumed
            guard (12...512).contains(length),
                  let index = pending.utf8.index(pending.utf8.startIndex, offsetBy: length, limitedBy: pending.utf8.endIndex),
                  let boundary = String.Index(index, within: pending), Self.hasWords(pending[..<boundary].utf8) else { continue }
            return .init(text: String(pending[..<boundary]), startOffset: consumed, endOffset: end.offset,
                         evidence: end.evidence, unpunctuatedEndOffset: end.unpunctuatedEnd, observedAt: end.at)
        }
        return nil
    }

    private func prunePreparation(at: ContinuousClock.Instant) {
        preparationEnds.removeAll { $0.offset <= consumed || $0.at.duration(to: at) >= Self.preparationHistoryAge }
    }

    private func clearPreparation() {
        preparationEnds.removeAll()
        lastPreparationWordAt = nil
        lastPreparationWords = nil
        onPreparationCandidate?(nil)
    }

    package func stopPreparation() {
        clearPreparation()
        onPreparationCandidate = nil
    }

    private func isQuiet(at: ContinuousClock.Instant) -> Bool {
        guard let lastDeltaAt else { return false }
        return lastDeltaAt.advanced(by: timing.quietPeriod) <= at
    }

    private func rememberPause() {
        guard endOffset > consumed, pauses.last != endOffset else { return }
        // Preserve the earliest remaining boundary along with the most recent delivery gaps.
        if pauses.count == 8 { pauses.remove(at: 1) }
        pauses.append(endOffset)
    }

    private func updateExpiry() {
        let due: ContinuousClock.Instant?
        if case .awaitingItemEnd(let until, _) = expiredSpeech {
            due = until
        } else {
            due = pendingWords.first?.receivedAt.advanced(by: timing.pendingSpeechTimeout)
        }
        guard due != expiryAt else { return }
        expiryTimer?.cancel()
        expiryTimer = nil
        expiryAt = due
        guard let due else { return }
        expiryTimer = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: due) }
            catch { return }
            guard !Task.isCancelled, self?.expiryAt == due else { return }
            _ = self?.expirePending(at: .now)
        }
    }

    @discardableResult
    private func expirePending(at: ContinuousClock.Instant) -> Bool {
        guard let expiryAt, expiryAt <= at else { return false }
        if case .awaitingItemEnd = expiredSpeech {
            fail(.speechBoundaryTimeout)
            return true
        }
        // A successor already in the buffer, or a second timeout before an independent action,
        // could be unresolved scope rather than an isolated idle fragment.
        guard pendingBeganIdle, expiredSpeech == nil, isQuiet(at: at),
              minimalItemEnd.map({ $0 <= consumed || $0 == endOffset }) ?? true,
              canRecoverIdleExpiry?() == true else {
            fail(.pendingSpeechExpired)
            return true
        }
        let reconciled = minimalItemEnd == endOffset
        if reconciled {
            expiredSpeech = .closed(through: endOffset)
        } else {
            // The original deadline still revokes the words. This bounds only the wait for the existing item receipt.
            let until = expiryAt.advanced(by: timing.speechBoundaryTimeout)
            guard at < until else {
                fail(.speechBoundaryTimeout)
                return true
            }
            expiredSpeech = .awaitingItemEnd(until: until, heardWords: false)
        }
        retirePendingChecks()
        observe(reconciled ? .idleSpeechExpired : .awaitingSpeechBoundary)
        return true
    }

    /// Keep the stream open after the planner closes an instruction. Words already pending can provide
    /// scope for a fresh command, but can no longer authorize input themselves.
    package func requireFreshInstruction() {
        if state != .listening || pendingWords.isEmpty { return }
        if case .awaitingItemEnd = expiredSpeech { return }
        let needsReceipt = mode == .minimalDelay && minimalItemEnd != endOffset
        expiredSpeech = needsReceipt
            ? .awaitingItemEnd(until: ContinuousClock.now.advanced(by: timing.speechBoundaryTimeout), heardWords: true)
            : .closed(through: endOffset)
        retirePendingChecks()
        observe(needsReceipt ? .awaitingSpeechBoundary : .speechBoundaryReconciled(repeatSpeech: true))
    }

    private func retirePendingChecks() {
        (heldApproval, deferredWordEdgeCheck, recoveryCheck, proposedIgnoreBytes) = (nil, nil, nil, nil)
        (firstUnchecked, decisionDue, waitingOffset, quietCheckedOffset) = (nil, nil, nil, nil)
        resolvedThrough = lastCheckID
        pendingWords.removeAll()
        updateExpiry()
        cancelCheckTimer()
        // Hold flight slots until they actually return. Cancellation alone cannot fence a late classifier.
        for id in flights.keys {
            flights[id]?.timedOut = true
            flights[id]?.task.cancel()
            flights[id]?.watchdog.cancel()
        }
        clearPreparation()
    }

    private var quietCheckDue: ContinuousClock.Instant? {
        guard waitingOffset == endOffset, quietCheckedOffset != endOffset else { return nil }
        return lastDeltaAt?.advanced(by: timing.quietPeriod)
    }

    private var canStartCheck: Bool {
        if flights.isEmpty { return true }
        if expiredSpeech != nil {
            // A retired flight may still be unwinding while fresh speech is checked in the free slot.
            return flights.count < 2 && flights.values.allSatisfy(\.timedOut)
        }
        // Scope verification and quiet rechecks keep the original single-flight contract.
        return flights.count < 2 && recoveryCheck == nil && firstUnchecked != nil
            && proposedIgnoreBytes == nil && closedIgnoreBytes == nil
            && !flights.values.contains { $0.check.exclusive }
    }

    private var slowFlightToCancel: Flight? {
        guard flights.count == 2, firstUnchecked != nil, recoveryCheck == nil,
              proposedIgnoreBytes == nil, closedIgnoreBytes == nil,
              flights.values.allSatisfy({ !$0.timedOut && !$0.check.exclusive && $0.check.endOffset < endOffset })
        else { return nil }
        return flights.values.min { $0.started < $1.started }
    }

    private func reliefDue(for flight: Flight) -> ContinuousClock.Instant {
        let oldestDue = flight.started + Self.slowFlightAge
        return max(oldestDue, lastSlowFlightRelief.map { $0 + Self.slowFlightAge } ?? oldestDue)
    }

    private func schedule() {
        let relief = canStartCheck ? nil : slowFlightToCancel
        guard state == .listening, canStartCheck || relief != nil, !pendingWords.isEmpty, let earliest = nextCheckDue else {
            cancelCheckTimer()
            return
        }
        let budgetDue = budgetEligibleAt ?? earliest
        let due = max(earliest, budgetDue, relief.map(reliefDue) ?? earliest)
        guard due != scheduledFor else { return }
        cancelCheckTimer()
        let now = ContinuousClock.now
        if budgetDue > earliest, budgetDue > now, budgetDue != reportedBudgetDeadline {
            reportedBudgetDeadline = budgetDue
            observe(.metric(.budgetDeferred(at: now, eligibleAt: budgetDue)))
            guard state == .listening else { return }
        }
        scheduledFor = due
        timer = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: due) }
            catch { return }
            guard !Task.isCancelled, self?.scheduledFor == due else { return }
            self?.beginCheck()
        }
    }

    private func cancelCheckTimer() {
        timer?.cancel()
        timer = nil
        scheduledFor = nil
    }

    private var budgetEligibleAt: ContinuousClock.Instant? {
        budgetFullAt.map { $0 - timing.tokenInterval * (timing.burstCapacity - 1) }
    }

    private var nextCheckDue: ContinuousClock.Instant? {
        let earliest: ContinuousClock.Instant
        if recoveryCheck != nil {
            earliest = .now
        } else if let firstUnchecked {
            let fallback = firstUnchecked.advanced(by: timing.fallbackDelay)
            earliest = min(fallback, decisionDue ?? fallback)
        } else if let quietCheckDue {
            earliest = quietCheckDue
        } else {
            return nil
        }
        return max(earliest, lastRequest?.advanced(by: timing.minimumInterval) ?? earliest)
    }

    private func beginCheck() {
        timer = nil
        scheduledFor = nil
        let at = ContinuousClock.now
        guard state == .listening, !expirePending(at: at), !pendingWords.isEmpty else { return }
        if let budgetEligibleAt, at < budgetEligibleAt { return schedule() }
        if !canStartCheck {
            guard let flight = slowFlightToCancel, let earliest = nextCheckDue,
                  max(earliest, reliefDue(for: flight)) <= at else { return schedule() }
            lastSlowFlightRelief = at
            // Fence the result before cancellation. The transport still owns its slot until it returns.
            flights[flight.check.id]?.timedOut = true
            flight.watchdog.cancel()
            flight.task.cancel()
            return record(.superseded, check: flight.check, at: at)
        }
        let id = lastCheckID + 1
        let check: Check
        if let verification = recoveryCheck {
            recoveryCheck = nil
            check = Check(id: id, input: verification.input, endOffset: endOffset, recovery: verification.recovery)
        } else {
            let quietRecheck = firstUnchecked == nil
            if quietRecheck {
                guard let quietCheckDue, quietCheckDue <= at else { return }
                quietCheckedOffset = endOffset
            }
            if isQuiet(at: at) { rememberPause() }
            let allowsIgnoreExtension = expiredSpeech == nil && closedIgnoreBytes != nil && proposedIgnoreBytes == nil
            // Exclude open numeric and punctuated tokens as well as scope and recovery checks.
            let allowsDetachedComma = mode == .minimalDelay && minimalItemEnd != endOffset && expiredSpeech == nil
                && !quietRecheck && proposedIgnoreBytes == nil
                && closedIgnoreBytes == nil && archivedClosedSpeech.isEmpty && pending.last?.isLetter == true
                && pending.reversed().prefix(while: { !$0.isWhitespace }).allSatisfy(\.isLetter)
            check = Check(id: id, input: VoiceBoundaryInput(recentContext: recentContext + archivedClosedSpeech,
                                                    pending: pending,
                                                    pauseOffsets: pauses.map { $0 - consumed },
                                                    quietRecheck: quietRecheck,
                                                    proposedIgnoreBytes: expiredPrefixBytes ?? proposedIgnoreBytes ?? closedIgnoreBytes,
                                                    allowsIgnoreExtension: allowsIgnoreExtension ? true : nil,
                                                    allowsDetachedCommaAppend: allowsDetachedComma ? true : nil),
                          endOffset: endOffset, recovery: nil)
        }
        lastRequest = at
        lastCheckedSource = latestSource
        firstUnchecked = nil
        decisionDue = nil
        lastCheckID = id
        if check.exclusive { clearPreparation() }
        observe(.metric(.boundaryRequest(id: id, endOffset: check.endOffset, at: at)))
        guard state == .listening, !expirePending(at: .now) else { return }
        budgetFullAt = max(at, budgetFullAt ?? at) + timing.tokenInterval
        let task = Task { [weak self, classifier] in
            let result: VoiceBoundaryProposal?
            do {
                try Task.checkCancellation()
                result = try await classifier.classify(check.input, verifyingScope: check.recovery != nil)
            } catch { result = nil }
            self?.completed(id, proposal: result)
        }
        let watchdog = Task { [weak self, timing] in
            do { try await ContinuousClock().sleep(until: at.advanced(by: timing.classificationTimeout)) }
            catch { return }
            self?.timedOut(id)
        }
        flights[id] = Flight(check: check, started: at, task: task, watchdog: watchdog)
    }

    private func timedOut(_ id: Int) {
        let at = ContinuousClock.now
        guard let flight = flights[id], !expirePending(at: at) else { return }
        // Keep the slot until the task returns, even if a transport ignores cancellation.
        flights[id]?.timedOut = true
        flight.task.cancel()
        guard id > resolvedThrough, flight.check.endOffset == endOffset else {
            return record(.stale, check: flight.check, at: at)
        }
        record(.failed, check: flight.check, at: at)
        fail(.classifierUnavailable)
    }

    private func completed(_ id: Int, proposal: VoiceBoundaryProposal?) {
        guard let flight = flights.removeValue(forKey: id) else { return }
        flight.watchdog.cancel()
        defer { schedule() }
        let at = ContinuousClock.now
        guard state == .listening, !flight.timedOut, !expirePending(at: at) else { return }
        let check = flight.check
        guard id > resolvedThrough, check.endOffset == endOffset || permitsOlderAppend(proposal, check: check) else {
            return record(.stale, check: check, at: at)
        }
        resolvedThrough = id
        heldApproval = nil
        if !check.input.quietRecheck { deferredWordEdgeCheck = nil }
        apply(proposal, to: check, at: at)
    }

    private func permitsOlderAppend(_ proposal: VoiceBoundaryProposal?, check: Check) -> Bool {
        guard !check.exclusive, let proposal, proposal.kind == .append, Self.hasWords(proposal.prefix),
              check.input.pending.prefix(proposal.prefix.count).utf8.elementsEqual(proposal.prefix.utf8),
              pending.prefix(proposal.prefix.count).utf8.elementsEqual(proposal.prefix.utf8)
        else { return false }
        // An older append needs its own following words. A whole snapshot can survive only added
        // ASCII whitespace. Punctuation, combining scalars and later words require a new judgment.
        return Self.hasWords(check.input.pending.utf8.dropFirst(proposal.prefix.utf8.count))
            || Self.isASCIIWhitespace(pending.utf8.suffix(endOffset - check.endOffset))
    }

    private func apply(_ proposal: VoiceBoundaryProposal?, to check: Check, at: ContinuousClock.Instant) {
        if let recovery = check.recovery {
            return verify(proposal, recovery: recovery, check: check, at: at)
        }
        guard let proposal else { return retry(.failed, check: check, at: at) }
        if proposal.kind == .wait {
            guard proposal.prefix.isEmpty else { return retry(.invalid, check: check, at: at) }
            classifierFailures = 0
            proposedIgnoreBytes = nil
            waitingOffset = check.endOffset
            if check.input.allowsDetachedCommaAppend == true, check.id == lastCheckID {
                deferredWordEdgeCheck = check
                _ = recheckEndedWordEdge(at: at)
            }
            return record(.wait, check: check, at: at)
        }

        let scopeCheck = check.input.proposedIgnoreBytes != nil
        if scopeCheck, proposal.kind.confirmedAction == nil,
           !(proposal.kind == .ignore && check.input.allowsIgnoreExtension == true) {
            proposedIgnoreBytes = nil
            waitingOffset = check.endOffset
            return record(.wait, check: check, at: at)
        }
        if check.input.quietRecheck, proposal.kind != .ignore {
            return record(.wait, check: check, at: at)
        }
        let allowsDetachedComma = proposal.kind == .appendBeforeComma
        if allowsDetachedComma {
            guard mode == .minimalDelay, !check.exclusive, check.input.allowsDetachedCommaAppend == true,
                  check.id == lastCheckID, check.endOffset == endOffset,
                  check.input.pending.utf8.elementsEqual(pending.utf8),
                  proposal.prefix.utf8.elementsEqual(pending.utf8) else {
                return record(.invalid, check: check, at: at)
            }
        }
        if !scopeCheck, proposal.kind.confirmedAction != nil { return retry(.invalid, check: check, at: at) }
        let kind = allowsDetachedComma ? .append : (proposal.kind.confirmedAction ?? proposal.kind)
        let prefix = proposal.prefix
        let snapshotPrefix = check.input.pending.prefix(prefix.count)
        guard Self.hasWords(prefix), snapshotPrefix.utf8.elementsEqual(prefix.utf8) else {
            if scopeCheck {
                proposedIgnoreBytes = nil
                waitingOffset = check.endOffset
                return record(.wait, check: check, at: at)
            }
            return retry(.invalid, check: check, at: at)
        }
        classifierFailures = 0
        let prefixBytes = prefix.utf8.count
        let hasSnapshotSuffix = Self.hasWords(check.input.pending.utf8.dropFirst(prefixBytes))
        // Rechecking the same speech during quiet may recover a separable abandoned prefix.
        // It cannot issue an action or drop an unresolved fragment at the end of the buffer.
        if check.input.quietRecheck, !hasSnapshotSuffix {
            return record(.wait, check: check, at: at)
        }
        let end = pending.index(pending.startIndex, offsetBy: prefix.count, limitedBy: pending.endIndex)
        guard let end, pending[..<end].utf8.elementsEqual(prefix.utf8) else {
            return record(.stale, check: check, at: at)
        }

        if kind == .ignore {
            deferredWordEdgeCheck = nil
            clearPreparation()
            if let closedIgnoreBytes, !Self.hasWords(prefix.utf8.dropFirst(closedIgnoreBytes)) {
                waitingOffset = check.endOffset
                return record(.wait, check: check, at: at)
            }
            if hasSnapshotSuffix {
                // Check a larger separable prefix without accepting or discarding it yet.
                proposedIgnoreBytes = prefixBytes
                firstUnchecked = at.advanced(by: .zero - timing.fallbackDelay)
            } else {
                closeIgnoredSpeech(prefix, bytes: prefixBytes)
            }
            return record(.ignore, check: check, at: at)
        }

        if let ignoredBytes = check.input.proposedIgnoreBytes {
            // The scope result must name the ignored words and the complete fresh action together.
            proposedIgnoreBytes = nil
            guard prefixBytes > ignoredBytes,
                  let boundary = prefix.utf8.index(prefix.utf8.startIndex, offsetBy: ignoredBytes,
                                                   limitedBy: prefix.utf8.endIndex),
                  let split = String.Index(boundary, within: prefix), Self.hasWords(String(prefix[split...]))
            else {
                waitingOffset = check.endOffset
                return record(.wait, check: check, at: at)
            }
            let recovery = Recovery(kind: kind, prefix: prefix, end: end, ignoredPrefix: String(prefix[..<split]),
                                    text: String(prefix[split...]))
            // Judge the same complete snapshot without suggesting which words to ignore.
            recoveryCheck = (VoiceBoundaryInput(recentContext: check.input.recentContext,
                                                pending: check.input.pending, pauseOffsets: check.input.pauseOffsets),
                             recovery)
            return record(.wait, check: check, at: at)
        }
        commit(kind, prefix: prefix, end: end, text: prefix, start: consumed, check: check, at: at,
               allowsDetachedComma: allowsDetachedComma)
    }

    private func closeIgnoredSpeech(_ prefix: String, bytes: Int) {
        let closedThrough = consumed + bytes
        let replyLimit = 384
        if bytes > replyLimit {
            var split = prefix.endIndex
            var suffixBytes = 0
            while split > prefix.startIndex {
                let previous = prefix.index(before: split)
                let characterBytes = prefix[previous..<split].utf8.count
                guard suffixBytes + characterBytes <= replyLimit else { break }
                suffixBytes += characterBytes
                split = previous
            }
            // Prefer a word break within the bounded, character-aligned suffix. Keep all preceding text as scope.
            if let space = prefix[split...].firstIndex(where: \.isWhitespace), Self.hasWords(prefix[space...].utf8) {
                split = space
            }
            guard Self.hasWords(prefix[split...].utf8) else { return fail(.transcriptLimit) }
            let olderSpeech = prefix[..<split]
            archivedClosedSpeech.append(contentsOf: olderSpeech)
            pending = String(pending.dropFirst(olderSpeech.count))
            consumed += olderSpeech.utf8.count
            pauses.removeAll { $0 <= consumed }
        }
        closedIgnoreBytes = closedThrough - consumed
        pendingWords.removeAll { $0.endOffset <= closedThrough }
        updateExpiry()
    }

    private func verify(_ proposal: VoiceBoundaryProposal?, recovery: Recovery, check: Check,
                        at: ContinuousClock.Instant) {
        guard endOffset == check.endOffset, pending.utf8.elementsEqual(check.input.pending.utf8) else {
            if firstUnchecked == nil { firstUnchecked = at }
            return record(.stale, check: check, at: at)
        }
        guard let proposal else { return retry(.failed, check: check, at: at) }
        classifierFailures = 0
        if expiredSpeech == nil, archivedClosedSpeech.isEmpty, proposal.kind == recovery.kind,
           proposal.kind == .cancel || proposal.kind == .correction,
           proposal.prefix.utf8.elementsEqual(check.input.pending.utf8),
           proposal.prefix.utf8.elementsEqual(recovery.prefix.utf8) {
            // Both checks agree on the action, and the ordinary check explicitly authorizes all original words.
            return commit(recovery.kind, prefix: recovery.prefix, end: recovery.end, text: recovery.prefix,
                          start: consumed, check: check, at: at)
        }
        guard proposal.kind == .ignore,
              Self.matchesIgnoreBoundary(proposal.prefix, expected: recovery.ignoredPrefix, in: check.input.pending)
        else {
            // A disagreement leaves the full speech pending until new input or expiry.
            quietCheckedOffset = check.endOffset
            return record(.wait, check: check, at: at)
        }
        let start = consumed + recovery.ignoredPrefix.utf8.count
        commit(recovery.kind, prefix: recovery.prefix, end: recovery.end, text: recovery.text,
               start: start, check: check, at: at)
    }

    private static func matchesIgnoreBoundary(_ prefix: String, expected: String, in snapshot: String) -> Bool {
        // Character prefixes enforce both a valid split and a verbatim match in the checked snapshot.
        guard snapshot.prefix(prefix.count).utf8.elementsEqual(prefix.utf8),
              snapshot.prefix(expected.count).utf8.elementsEqual(expected.utf8)
        else { return false }
        let prefixBytes = prefix.utf8.count
        let expectedBytes = expected.utf8.count
        let start = min(prefixBytes, expectedBytes)
        let length = abs(prefixBytes - expectedBytes)
        // Treat only actual ASCII spaces between the two splits as equivalent. The caller keeps its original split.
        return snapshot.utf8.dropFirst(start).prefix(length).allSatisfy { $0 == 0x20 }
    }

    private func commit(_ kind: VoiceBoundaryProposal.Kind, prefix: String, end: String.Index, text: String,
                        start: Int, check: Check, at: ContinuousClock.Instant, reportResult: Bool = true,
                        allowsDetachedComma: Bool = false) {
        if mode == .minimalDelay, !hasMinimalWordEnd(prefix: prefix, end: end) {
            // A check can begin on a partial word. Only its whole-tail approval can be held
            // for later evidence. An interior split without a delimiter needs a new check.
            if end == pending.endIndex {
                heldApproval = HeldApproval(kind: kind, prefix: prefix, text: text, start: start, check: check,
                                            allowsDetachedComma: allowsDetachedComma)
                return record(.held, check: check, at: at)
            }
            return record(.wait, check: check, at: at)
        }
        heldApproval = nil
        deferredWordEdgeCheck = nil
        closedIgnoreBytes = nil
        expiredSpeech = nil
        let instructionDeadline = expiryAt
        consumed += prefix.utf8.count
        pending = String(pending[end...])
        pauses.removeAll { $0 <= consumed }
        // Words left from a partially consumed delta keep their original arrival time.
        pendingWords.removeAll { $0.endOffset <= consumed }
        // Any unresolved suffix may qualify the instruction about to be handed off.
        pendingBeganIdle = false
        updateExpiry()
        recentContext = Self.contextTail(recentContext + archivedClosedSpeech + prefix)
        archivedClosedSpeech = ""
        // Even a newer flight used the pre-commit pending text and context.
        resolvedThrough = lastCheckID
        firstUnchecked = pendingWords.isEmpty ? nil : at.advanced(by: .zero - timing.fallbackDelay)
        decisionDue = nil
        let instruction = Instruction(text: text, startOffset: start, endOffset: consumed, at: at)
        let event: Event, outcome: BoundaryOutcome
        switch kind {
        case .append: (event, outcome) = (.append(instruction), .append)
        case .correction: (event, outcome) = (.correction(instruction), .correction)
        case .cancel: (event, outcome) = (.cancel(instruction), .cancel)
        case .ignore, .wait, .appendBeforeComma, .freshAppend, .freshCorrection, .freshCancel:
            return
        }
        if reportResult { record(outcome, check: check, at: at) }
        deliver(event, before: instructionDeadline)
        if state == .listening { observe(.metric(.committed(endOffset: consumed, at: at))) }
        if kind == .append, !check.exclusive {
            prunePreparation(at: at)
            onPreparationCandidate?(nil)
        } else {
            clearPreparation()
        }
    }

    private func releaseHeldApproval(at: ContinuousClock.Instant) -> Bool {
        guard let held = heldApproval else { return false }
        heldApproval = nil
        guard held.check.id == resolvedThrough, !expirePending(at: .now),
              let end = pending.index(pending.startIndex, offsetBy: held.prefix.count, limitedBy: pending.endIndex),
              pending[..<end].utf8.elementsEqual(held.prefix.utf8),
              hasMinimalWordEnd(prefix: held.prefix, end: end) else { return false }
        commit(held.kind, prefix: held.prefix, end: end, text: held.text, start: held.start, check: held.check,
               at: at, reportResult: false)
        return true
    }

    private func hasMinimalWordEnd(prefix: String, end: String.Index) -> Bool {
        if minimalItemEnd == consumed + prefix.utf8.count { return true }
        return [prefix.last, pending[end...].first].contains { edge in
            guard let edge else { return false }
            return edge.isWhitespace || String(edge).range(of: #"^\p{Terminal_Punctuation}$"#, options: .regularExpression) != nil
        }
    }

    private func recheckEndedWordEdge(at: ContinuousClock.Instant) -> Bool {
        guard let check = deferredWordEdgeCheck, minimalItemEnd == check.endOffset else { return false }
        deferredWordEdgeCheck = nil
        guard check.endOffset == endOffset, waitingOffset == endOffset, firstUnchecked == nil,
              recoveryCheck == nil, proposedIgnoreBytes == nil, closedIgnoreBytes == nil, archivedClosedSpeech.isEmpty,
              !pendingWords.isEmpty, pending.utf8.elementsEqual(check.input.pending.utf8) else { return false }
        // Use the ordinary scheduler, including the existing minimum interval, budget and flight limits.
        firstUnchecked = at.advanced(by: .zero - timing.fallbackDelay)
        return true
    }

    private func deliver(_ event: Event, before deadline: ContinuousClock.Instant?) {
        guard state == .listening else { return }
        if let deadline, deadline <= .now { return fail(.pendingSpeechExpired) }
        observe(event)
    }

    private func retry(_ outcome: BoundaryOutcome, check: Check, at: ContinuousClock.Instant) {
        classifierFailures += 1
        record(outcome, check: check, at: at)
        guard state == .listening else { return }
        if classifierFailures >= 2 { return fail(.classifierUnavailable) }
        if let recovery = check.recovery {
            recoveryCheck = (check.input, recovery)
        } else if firstUnchecked == nil, !check.input.quietRecheck {
            firstUnchecked = at
        }
    }

    private func record(_ outcome: BoundaryOutcome, check: Check, at: ContinuousClock.Instant) {
        guard state == .listening else { return }
        observe(.metric(.boundaryResult(id: check.id, endOffset: check.endOffset, outcome: outcome, at: at)))
    }

    private static func hasWords(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isWordBearing)
    }

    private static func lastWordEnd(in text: String, totalBytes: Int) -> Int? {
        var offset = totalBytes
        for scalar in text.unicodeScalars.reversed() {
            if isWordBearing(scalar) { return offset }
            offset -= scalar.utf8.count
        }
        return nil
    }

    private static func isWordBearing(_ scalar: Unicode.Scalar) -> Bool {
        !CharacterSet.whitespacesAndNewlines.contains(scalar) && !CharacterSet.punctuationCharacters.contains(scalar)
    }

    private static func hasWords(_ bytes: some Collection<UInt8>) -> Bool {
        hasWords(String(decoding: bytes, as: UTF8.self))
    }

    private static func isASCIIWhitespace(_ bytes: some Collection<UInt8>) -> Bool {
        bytes.allSatisfy { $0 == 0x20 || (0x09...0x0D).contains($0) }
    }

    private static func contextTail(_ context: String) -> String {
        let bytes = context.utf8.suffix(768)
        // Move a byte cutoff forward to the next scalar so context remains valid UTF-8.
        return String(decoding: bytes.drop(while: { $0 & 0xC0 == 0x80 }), as: UTF8.self)
    }
}
