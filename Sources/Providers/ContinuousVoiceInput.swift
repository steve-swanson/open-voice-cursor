import Foundation

/// A single opt-in listening session. Main-actor callbacks are ordered and can synchronously abort the session.
/// The caller owns microphone permission, Execute consent, and the handling of each instruction.
/// On Stop or Takeover, invalidate the action gate and call `abort()` synchronously. Await `teardown()`
/// before opening a fresh instance under new consent. An ended session never resumes or replays its buffer.
/// There is no client-side listening deadline. Provider closure, exhausted classification attempts, and the
/// 16 KiB combined limit on pending and archived ignored speech end the session. Unresolved words expire
/// after 20 seconds by default. Closed speech can stay for scope without an expiry. Only its last 384 UTF-8
/// bytes can remain in the verbatim reply window. Earlier bytes accompany classification as context.
@MainActor
package final class ContinuousVoiceInput {
    package struct Instruction: Sendable, Equatable {
        /// Exactly the consumed transcript bytes, including any leading whitespace.
        package let text: String
        package let startOffset: Int
        package let endOffset: Int
        package let at: ContinuousClock.Instant
    }

    package enum BoundaryOutcome: String, Sendable {
        case wait, append, correction, cancel, ignore, stale, invalid, failed
    }

    package enum Metric: Sendable {
        case delta(endOffset: Int, hasWords: Bool, at: ContinuousClock.Instant)
        case boundaryRequest(endOffset: Int, at: ContinuousClock.Instant)
        case boundaryResult(endOffset: Int, outcome: BoundaryOutcome, at: ContinuousClock.Instant)
        case committed(endOffset: Int, at: ContinuousClock.Instant)
    }

    package enum Failure: String, Error, Sendable {
        case handshakeTimeout, providerError, disconnected, invalidPCM, microphone, audioEnded
        case invalidTranscript, transcriptLimit, classifierUnavailable, pendingSpeechExpired
    }

    package enum Event: Sendable {
        case ready(ContinuousClock.Instant)
        case level(Double)
        case append(Instruction)
        case correction(Instruction)
        case cancel(Instruction)
        case metric(Metric)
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

        package init(minimumInterval: Duration = .milliseconds(300), fallbackDelay: Duration = .milliseconds(550),
                     decisionDelay: Duration = .milliseconds(120), classificationTimeout: Duration = .seconds(7),
                     handshakeTimeout: Duration = .seconds(8), shutdownTimeout: Duration = .seconds(2),
                     quietPeriod: Duration = .milliseconds(1_250), pendingSpeechTimeout: Duration = .seconds(20)) {
            self.minimumInterval = minimumInterval
            self.fallbackDelay = fallbackDelay
            self.decisionDelay = decisionDelay
            self.classificationTimeout = classificationTimeout
            self.handshakeTimeout = handshakeTimeout
            self.shutdownTimeout = shutdownTimeout
            self.quietPeriod = quietPeriod
            self.pendingSpeechTimeout = pendingSpeechTimeout
        }
    }

    private enum State { case idle, listening, ended }
    private struct Check {
        let input: VoiceBoundaryInput
        let endOffset: Int
        let recovery: Recovery?
    }
    private struct Recovery {
        let kind: VoiceBoundaryProposal.Kind
        let prefix: String
        let end: String.Index
        let ignoredPrefix: String
        let text: String
    }
    private struct PendingWords {
        let endOffset: Int
        let receivedAt: ContinuousClock.Instant
    }

    private let audio: any AudioSource
    private let makeSocket: @Sendable () throws -> any TranscriptionSocket
    private let classifier: any VoiceBoundaryClassifier
    private let decisions: Bool
    private let timing: Timing
    private let observe: @MainActor (Event) -> Void
    private let stopping = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    private var state = State.idle
    private var ready = false
    private var runner: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var scheduledFor: ContinuousClock.Instant?
    private var classification: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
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
    private var recoveryCheck: Check?
    private var pendingWords: [PendingWords] = []
    private var expiryAt: ContinuousClock.Instant?
    private var consumed = 0
    private var endOffset = 0
    private var lastDeltaAt: ContinuousClock.Instant?
    private var pauses: [Int] = []
    /// Absolute transcript offsets identify the text revision independently of prefix consumption.
    private var waitingOffset: Int?
    private var quietCheckedOffset: Int?
    private var latestSource = 0
    private var lastCheckedSource = 0
    private var firstUnchecked: ContinuousClock.Instant?
    private var decisionDue: ContinuousClock.Instant?
    private var lastRequest: ContinuousClock.Instant?
    private var classifierFailures = 0

    package convenience init(apiKey: String, decisions: Bool, audio: any AudioSource = Microphone(),
                             observe: @escaping @MainActor (Event) -> Void) throws {
        let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: apiKey)
        self.init(audio: audio, makeSocket: {
            try OpenAITranscriptionSocket(apiKey: apiKey, endpoint: LiveHandsFreeInput.endpoint)
        }, classifier: classifier, decisions: decisions, timing: .init(), observe: observe)
    }

    package convenience init(audio: any AudioSource, socket: any TranscriptionSocket,
                             classifier: any VoiceBoundaryClassifier, decisions: Bool, timing: Timing = .init(),
                             observe: @escaping @MainActor (Event) -> Void) {
        self.init(audio: audio, makeSocket: { socket }, classifier: classifier, decisions: decisions,
                  timing: timing, observe: observe)
    }

    private init(audio: any AudioSource, makeSocket: @escaping @Sendable () throws -> any TranscriptionSocket,
                 classifier: any VoiceBoundaryClassifier, decisions: Bool, timing: Timing,
                 observe: @escaping @MainActor (Event) -> Void) {
        self.audio = audio
        self.makeSocket = makeSocket
        self.classifier = classifier
        self.decisions = decisions
        self.timing = timing
        self.observe = observe
    }

    deinit {
        stopping.continuation.finish()
        runner?.cancel()
        timer?.cancel()
        classification?.cancel()
        watchdog?.cancel()
        expiryTimer?.cancel()
    }

    package func start() {
        guard state == .idle else { return }
        state = .listening
        runner = Task.detached { [weak self, audio, makeSocket, timing, decisions, stopping] in
            do {
                try Task.checkCancellation()
                let socket = try makeSocket()
                let live = LiveHandsFreeInput(audio: audio, socket: socket, observe: { _ in })
                try await live.runContinuously(decisions: decisions, stopping: stopping.stream,
                                               handshakeTimeout: timing.handshakeTimeout,
                                               shutdownTimeout: timing.shutdownTimeout, level: { [weak self] level in
                    await self?.receivedLevel(level)
                }, receive: { [weak self] event in
                    await self?.receive(event)
                })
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
        pending = ""
        recentContext = ""
        archivedClosedSpeech = ""
        closedIgnoreBytes = nil
        proposedIgnoreBytes = nil
        recoveryCheck = nil
        pendingWords.removeAll()
        expiryTimer?.cancel()
        expiryTimer = nil
        expiryAt = nil
        pauses.removeAll()
        timer?.cancel()
        timer = nil
        watchdog?.cancel()
        watchdog = nil
        classification?.cancel()
        classification = nil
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
        switch error as? LiveHandsFreeInput.Failure {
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
        guard state == .listening, !expirePending(at: .now) else { return }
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
            endOffset += bytes
            pending += delta
            let lastWordEnd = Self.lastWordEnd(in: delta, totalBytes: bytes)
            if let lastWordEnd {
                pendingWords.append(.init(endOffset: endOffset - bytes + lastWordEnd, receivedAt: at))
                updateExpiry()
                guard !expirePending(at: .now) else { return }
            }
            observe(.metric(.delta(endOffset: endOffset, hasWords: lastWordEnd != nil, at: at)))
            guard state == .listening, !pendingWords.isEmpty else { return }
            if firstUnchecked == nil { firstUnchecked = at }
            schedule()
        case .decision(let source, let affirmative, let at):
            // A result can arrive after later deltas. It may advance a check only while the source
            // still belongs to the unchecked input. The classifier sees all current text.
            guard source > lastCheckedSource, firstUnchecked != nil else { return }
            decisionDue = affirmative ? at.advanced(by: timing.decisionDelay) : nil
            schedule()
        case .delegation, .rejected:
            break
        }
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
        let due = pendingWords.first?.receivedAt.advanced(by: timing.pendingSpeechTimeout)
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
        fail(.pendingSpeechExpired)
        return true
    }

    private var quietCheckDue: ContinuousClock.Instant? {
        guard waitingOffset == endOffset, quietCheckedOffset != endOffset else { return nil }
        return lastDeltaAt?.advanced(by: timing.quietPeriod)
    }

    private func schedule() {
        guard state == .listening, classification == nil else { return }
        let earliest: ContinuousClock.Instant
        if recoveryCheck != nil {
            earliest = .now
        } else if let firstUnchecked {
            let fallback = firstUnchecked.advanced(by: timing.fallbackDelay)
            earliest = min(fallback, decisionDue ?? fallback)
        } else if let quietCheckDue {
            earliest = quietCheckDue
        } else {
            return
        }
        let due = max(earliest, lastRequest?.advanced(by: timing.minimumInterval) ?? earliest)
        guard due != scheduledFor else { return }
        timer?.cancel()
        scheduledFor = due
        timer = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: due) }
            catch { return }
            guard !Task.isCancelled, self?.scheduledFor == due else { return }
            self?.beginCheck()
        }
    }

    private func beginCheck() {
        timer = nil
        scheduledFor = nil
        let at = ContinuousClock.now
        guard state == .listening, classification == nil, !expirePending(at: at), !pendingWords.isEmpty else { return }
        let check: Check
        if let verification = recoveryCheck {
            recoveryCheck = nil
            check = verification
        } else {
            let quietRecheck = firstUnchecked == nil
            if quietRecheck {
                guard let quietCheckDue, quietCheckDue <= at else { return }
                quietCheckedOffset = endOffset
            }
            if isQuiet(at: at) { rememberPause() }
            let allowsIgnoreExtension = closedIgnoreBytes != nil && proposedIgnoreBytes == nil
            check = Check(input: VoiceBoundaryInput(recentContext: recentContext + archivedClosedSpeech,
                                                    pending: pending,
                                                    pauseOffsets: pauses.map { $0 - consumed },
                                                    quietRecheck: quietRecheck,
                                                    proposedIgnoreBytes: proposedIgnoreBytes ?? closedIgnoreBytes,
                                                    allowsIgnoreExtension: allowsIgnoreExtension ? true : nil),
                          endOffset: endOffset, recovery: nil)
        }
        lastRequest = at
        lastCheckedSource = latestSource
        firstUnchecked = nil
        decisionDue = nil
        observe(.metric(.boundaryRequest(endOffset: check.endOffset, at: at)))
        guard state == .listening, !expirePending(at: .now) else { return }
        classification = Task { [weak self, classifier] in
            let result: VoiceBoundaryProposal?
            do { result = try await classifier.classify(check.input) }
            catch { result = nil }
            guard !Task.isCancelled else { return }
            self?.apply(result, to: check)
        }
        watchdog = Task { [weak self, timing] in
            do { try await ContinuousClock().sleep(until: at.advanced(by: timing.classificationTimeout)) }
            catch { return }
            guard !Task.isCancelled else { return }
            guard self?.expirePending(at: .now) == false else { return }
            self?.record(.failed, check: check, at: .now)
            self?.fail(.classifierUnavailable)
        }
    }

    private func apply(_ proposal: VoiceBoundaryProposal?, to check: Check) {
        let at = ContinuousClock.now
        guard state == .listening, !expirePending(at: at) else { return }
        classification = nil
        watchdog?.cancel()
        watchdog = nil
        defer { schedule() }
        if let recovery = check.recovery {
            return verify(proposal, recovery: recovery, check: check, at: at)
        }
        guard let proposal else { return retry(.failed, check: check, at: at) }
        if proposal.kind == .wait {
            guard proposal.prefix.isEmpty else { return retry(.invalid, check: check, at: at) }
            classifierFailures = 0
            proposedIgnoreBytes = nil
            waitingOffset = check.endOffset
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
        let kind = scopeCheck ? (proposal.kind.confirmedAction ?? proposal.kind) : proposal.kind
        if !scopeCheck, proposal.kind.confirmedAction != nil { return retry(.invalid, check: check, at: at) }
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
        guard let end, pending[..<end].utf8.elementsEqual(prefix.utf8),
              // Recovery requires a stable snapshot. Ordinary results can survive newer words when already
              // followed by other words in the snapshot, which could establish the boundary.
              endOffset == check.endOffset || (hasSnapshotSuffix && proposal.kind.confirmedAction == nil)
        else {
            if firstUnchecked == nil { firstUnchecked = at }
            return record(.stale, check: check, at: at)
        }

        if kind == .ignore {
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
            recoveryCheck = Check(input: VoiceBoundaryInput(recentContext: check.input.recentContext,
                                                            pending: check.input.pending,
                                                            pauseOffsets: check.input.pauseOffsets),
                                  endOffset: check.endOffset, recovery: recovery)
            return record(.wait, check: check, at: at)
        }
        commit(kind, prefix: prefix, end: end, text: prefix, start: consumed, check: check, at: at)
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
        if archivedClosedSpeech.isEmpty, proposal.kind == recovery.kind,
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
                        start: Int, check: Check, at: ContinuousClock.Instant) {
        closedIgnoreBytes = nil
        let instructionDeadline = expiryAt
        consumed += prefix.utf8.count
        pending = String(pending[end...])
        pauses.removeAll { $0 <= consumed }
        // Words left from a partially consumed delta keep their original arrival time.
        pendingWords.removeAll { $0.endOffset <= consumed }
        updateExpiry()
        recentContext = Self.contextTail(recentContext + archivedClosedSpeech + prefix)
        archivedClosedSpeech = ""
        if Self.hasWords(pending), firstUnchecked == nil { firstUnchecked = at.advanced(by: .zero - timing.fallbackDelay) }
        let instruction = Instruction(text: text, startOffset: start, endOffset: consumed, at: at)
        switch kind {
        case .append:
            record(.append, check: check, at: at)
            deliver(.append(instruction), before: instructionDeadline)
        case .correction:
            record(.correction, check: check, at: at)
            deliver(.correction(instruction), before: instructionDeadline)
        case .cancel:
            record(.cancel, check: check, at: at)
            deliver(.cancel(instruction), before: instructionDeadline)
        case .ignore, .wait, .freshAppend, .freshCorrection, .freshCancel:
            return
        }
        if state == .listening { observe(.metric(.committed(endOffset: consumed, at: at))) }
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
        if check.recovery != nil {
            recoveryCheck = check
        } else if firstUnchecked == nil, !check.input.quietRecheck {
            firstUnchecked = at
        }
    }

    private func record(_ outcome: BoundaryOutcome, check: Check, at: ContinuousClock.Instant) {
        guard state == .listening else { return }
        observe(.metric(.boundaryResult(endOffset: check.endOffset, outcome: outcome, at: at)))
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

    private static func contextTail(_ context: String) -> String {
        let bytes = context.utf8.suffix(768)
        // Move a byte cutoff forward to the next scalar so context remains valid UTF-8.
        return String(decoding: bytes.drop(while: { $0 & 0xC0 == 0x80 }), as: UTF8.self)
    }
}
