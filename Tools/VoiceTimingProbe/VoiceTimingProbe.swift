import Foundation
import Providers

@main
enum VoiceTimingProbe {
    private static let trials = 20

    @MainActor
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if let mode = arguments.first, ["--check-stream", "--live-stream"].contains(mode) {
            await runContinuous(arguments)
            return
        }
        if arguments == ["--check-audio"] {
            do {
                let signal = try await Signal.render()
                print("audio_check=ok clause1_frames=\(signal.first.count / 2) silence_frames=\(signal.gap.count / 2) clause2_frames=\(signal.second.count / 2)")
            } catch {
                print("audio_check=failed reason=\(audioReason(error))")
                exit(1)
            }
            return
        }
        guard arguments == ["--live"], let key = ProcessInfo.processInfo.environment["OPENAI_API_KEY"],
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            print("Use --check-audio or --check-stream offline, or --live or --live-stream with OPENAI_API_KEY in the process environment.")
            exit(2)
        }
        let signal: Signal
        do {
            signal = try await Signal.render()
        } catch {
            print("result=unable_to_measure audio=\(audioReason(error))")
            exit(1)
        }

        print("trials=\(trials) sample_rate=\(Signal.sampleRate) silence_frames=\(Signal.gapFrames) threshold=18")
        var measured = 0, hits = 0
        var clauses = 0, finals = 0, delegations = 0
        var earlyClauses = 0, earlyFinals = 0, earlyDelegations = 0
        for trial in 1...trials {
            let report = await run(signal, key: key)
            print(report.line(trial: trial))
            if report.measured {
                measured += 1
                if report.earlyHit { hits += 1 }
                if report.usableTranscript != nil { clauses += 1 }
                if report.baselineFinal != nil { finals += 1 }
                if report.delegation != nil { delegations += 1 }
                if report.beforeClauseTwo(report.usableTranscript) { earlyClauses += 1 }
                if report.beforeClauseTwo(report.baselineFinal) { earlyFinals += 1 }
                if report.beforeClauseTwo(report.delegation) { earlyDelegations += 1 }
            }
        }
        let result = measured < trials ? "incomplete" : hits >= 18 ? "met" : "missed"
        print("""
        result=\(result) pairs_measured=\(measured)/\(trials) early_hits=\(hits)/\(trials) \
        usable_live_clauses=\(clauses) matching_baseline_finals=\(finals) pairs_with_delegation=\(delegations) \
        early_usable_live_clauses=\(earlyClauses) early_matching_baseline_finals=\(earlyFinals) early_delegations=\(earlyDelegations)
        """)
    }

    private static func audioReason(_ error: Error) -> String { (error as? AudioFailure)?.rawValue ?? "audio_error" }

    private static func run(_ signal: Signal, key: String) async -> TrialReport {
        let pair = PairedAudio(signal)
        let observations = Observations()
        do {
            let liveSocket = try AudioMeter(
                socket: OpenAITranscriptionSocket(apiKey: key, endpoint: LiveHandsFreeInput.endpoint),
                appendType: "session.input_audio.append", pair: pair
            )
            let live = LiveHandsFreeInput(audio: pair.source(.live), socket: liveSocket, observe: { observations.observe($0) })
            let baseline = VoiceInput(target: ReadOnlyTarget(), audio: pair.source(.baseline),
                                      connect: { try observations.openBaseline(key: key, pair: pair) }, onStatus: { _ in },
                                      onEvent: { event in
                observations.observeBaseline(event)
                if case .connected = event { pair.baselineReady() }
                if case .closed = event, !observations.stopping { liveSocket.close() }
            })

            do {
                try await baseline.start(continuous: true)
                do { try await live.run() } catch { observations.failLive(error) }
            } catch {
                observations.failBaseline(error)
            }
            observations.setLiveMeter(liveSocket.snapshot)
            observations.stopBaseline()
            await baseline.abort()
            liveSocket.close()
        } catch {
            observations.failLive(error)
        }
        pair.stop()
        return observations.report(pair)
    }
}

/// A final may be delivered to this sink for measurement. It cannot perform input.
private final class ReadOnlyTarget: SpeechTarget, Sendable {
    var speechTicket: Int { 0 }
    func holdForSpeech() -> Int? { speechTicket }
    func submit(_ text: String, stillSpeaking: Bool, ticket: Int?) -> Bool { true }
    func stop(_ reason: String, ticket: Int?) {}
    func heardNothing(ticket: Int?) {}
    func holdAgain(ticket: Int?) -> Int? { speechTicket }
}

private struct TrialReport {
    var timing: PairedAudio.Timing?
    var slip: Duration
    var dropped: Int
    var expectedBytes = 0
    var liveAudio = AudioMeter.Snapshot()
    var baselineAudio = AudioMeter.Snapshot()
    var liveError: String?
    var baselineError: String?
    var liveReady: ContinuousClock.Instant?
    var baselineReady: ContinuousClock.Instant?
    var firstToken: ContinuousClock.Instant?
    var usableTranscript: ContinuousClock.Instant?
    var delegation: ContinuousClock.Instant?
    var baselineFirstFinal: ContinuousClock.Instant?
    var baselineFinal: ContinuousClock.Instant?
    var affirmative: ContinuousClock.Instant?
    var transcriptCount = 0, delegationCount = 0, positiveCount = 0, negativeCount = 0, prematureCount = 0
    var finalCount = 0, prematureCloseCount = 0
    var rejected: [LiveHandsFreeInput.Rejection: Int] = [:]

    var measured: Bool {
        timing != nil && liveReady != nil && baselineReady != nil && liveError == nil && baselineError == nil
            && prematureCloseCount == 0 && rejected[.undecodedEvent, default: 0] == 0
            && dropped == 0 && slip <= .milliseconds(50)
            && liveAudio.bytes == expectedBytes && baselineAudio.bytes == expectedBytes
    }

    var earlyHit: Bool { beforeClauseTwo(affirmative) }

    func beforeClauseTwo(_ event: ContinuousClock.Instant?) -> Bool {
        guard let event, let timing else { return false }
        return event < timing.secondStart
    }

    func line(trial: Int) -> String {
        func millis(_ duration: Duration) -> String {
            String(format: "%.1f", Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15)
        }
        func relative(_ time: ContinuousClock.Instant?) -> String {
            guard let time, let timing else { return "-" }
            return millis(timing.firstEnd.duration(to: time))
        }
        let rejects: [LiveHandsFreeInput.Rejection] = [.duplicate, .wrongTrigger, .unknownSource, .stale, .invalidAnswer, .undecodedEvent]
        let counts = rejects.map { "\($0.rawValue)=\(rejected[$0, default: 0])" }.joined(separator: " ")
        return """
        trial=\(trial) measured=\(measured) early_hit=\(measured && earlyHit) live_error=\(liveError ?? "-") baseline_error=\(baselineError ?? "-") \
        live_ready_ms=\(relative(liveReady)) baseline_ready_ms=\(relative(baselineReady)) clause2_start_ms=\(relative(timing?.secondStart)) \
        first_token_ms=\(relative(firstToken)) usable_clause_ms=\(relative(usableTranscript)) decision_ms=\(relative(affirmative)) \
        delegation_ms=\(relative(delegation)) baseline_first_final_ms=\(relative(baselineFirstFinal)) baseline_matching_final_ms=\(relative(baselineFinal)) \
        deltas=\(transcriptCount) delegations=\(delegationCount) yes=\(positiveCount) no=\(negativeCount) premature_yes=\(prematureCount) \
        expected_bytes=\(expectedBytes) live_bytes=\(liveAudio.bytes) baseline_bytes=\(baselineAudio.bytes) \
        live_max_send_lag_ms=\(millis(liveAudio.lag)) baseline_max_send_lag_ms=\(millis(baselineAudio.lag)) \
        baseline_finals=\(finalCount) max_schedule_slip_ms=\(millis(slip)) dropped=\(dropped) baseline_early_close=\(prematureCloseCount) \(counts)
        """
    }
}

private final class Observations: @unchecked Sendable {
    private let lock = NSLock()
    private var stats = TrialReport(timing: nil, slip: .zero, dropped: 0)
    private var transcript = ""
    private var usableSource: Int?
    private var baselineSocket: AudioMeter?
    private var baselineStopping = false

    var stopping: Bool { lock.withLock { baselineStopping } }
    func stopBaseline() { lock.withLock { baselineStopping = true } }

    func openBaseline(key: String, pair: PairedAudio) throws -> any TranscriptionSocket {
        try lock.withLock {
            guard baselineSocket == nil else {
                if stats.baselineError == nil { stats.baselineError = "unexpected_reconnect" }
                throw ProviderError.streamEnded
            }
            let meter = try AudioMeter(socket: OpenAITranscriptionSocket(apiKey: key),
                                       appendType: "input_audio_buffer.append", pair: pair)
            baselineSocket = meter
            return meter
        }
    }

    func setLiveMeter(_ snapshot: AudioMeter.Snapshot) { lock.withLock { stats.liveAudio = snapshot } }

    func failBaseline(_ error: Error) {
        lock.withLock { stats.baselineError = ProviderError.from(error).code }
    }

    func failLive(_ error: Error) {
        let reason = (error as? LiveHandsFreeInput.Failure)?.rawValue ?? ProviderError.from(error).code
        lock.withLock { stats.liveError = reason }
    }

    func observe(_ observation: LiveHandsFreeInput.Observation) {
        lock.withLock {
            switch observation {
            case .transcriptItemEnded, .progress: break
            case .ready(let at):
                stats.liveReady = at
            case .transcript(let sequence, let delta, let at):
                stats.transcriptCount += 1
                if stats.firstToken == nil, delta.contains(where: \.isLetter) { stats.firstToken = at }
                guard usableSource == nil else { break }
                transcript += delta
                if Self.matchesLabel(transcript) {
                    usableSource = sequence
                    stats.usableTranscript = at
                    transcript = ""
                }
            case .delegation(let at):
                if stats.delegation == nil { stats.delegation = at }
                stats.delegationCount += 1
            case .decision(let source, let affirmative, let at):
                if affirmative {
                    stats.positiveCount += 1
                    if let usableSource, source >= usableSource {
                        if stats.affirmative == nil { stats.affirmative = at }
                    } else {
                        stats.prematureCount += 1
                    }
                } else {
                    stats.negativeCount += 1
                }
            case .rejected(let reason):
                stats.rejected[reason, default: 0] += 1
            }
        }
    }

    func observeBaseline(_ event: VoiceEvent) {
        let at = ContinuousClock.now
        lock.withLock {
            switch event {
            case .connected: stats.baselineReady = at
            case .final(let text, _):
                stats.finalCount += 1
                if stats.baselineFirstFinal == nil { stats.baselineFirstFinal = at }
                if stats.baselineFinal == nil, Self.matchesLabel(text) { stats.baselineFinal = at }
            case .failed(let error): stats.baselineError = error.code
            case .closed where !baselineStopping: stats.prematureCloseCount += 1
            default: break
            }
        }
    }

    func report(_ pair: PairedAudio) -> TrialReport {
        lock.withLock {
            var result = stats
            result.timing = pair.timing
            result.slip = pair.scheduleSlip
            result.dropped = pair.dropped
            result.expectedBytes = pair.expectedBytes
            result.baselineAudio = baselineSocket?.snapshot ?? AudioMeter.Snapshot()
            return result
        }
    }

    // A label for the synthetic stimulus only. It never controls what Decisions returns.
    private static func matchesLabel(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter }.joined(separator: " ")
        return (" " + words + " ").contains(" open a blank browser tab ")
    }
}
