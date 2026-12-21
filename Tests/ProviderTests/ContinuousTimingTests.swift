import Foundation
import SkySteerCore
import Providers
import XCTest
@testable import VoiceTimingProbe

final class ContinuousTimingTests: XCTestCase {
    private func fixture(gap: Int, scenario: StreamScenario = .five, finalizesMinimalDelay: Bool = false) -> ContinuousStimulus {
        let audio = finalizesMinimalDelay ? pcm(loud: true, seconds: 1.0 / 3)
            : Data(repeating: 1, count: Signal.bytesPerSecond / 3)
        return ContinuousStimulus(clauses: scenario.steps.map { _ in audio }, gapMilliseconds: gap, scenario: scenario,
                                  leadMilliseconds: 40, tailMilliseconds: finalizesMinimalDelay ? 900 : 300)
    }

    func testConnectedOptInIsLimitedToUnspacedShortScenario() {
        XCTAssertEqual(StreamOptions(["--check-stream", "--scenario", "short"])?.connected, false)
        XCTAssertEqual(StreamOptions(["--check-stream", "--connected", "--scenario", "short"])?.connected, true)
        XCTAssertNil(StreamOptions(["--check-stream", "--connected"]))
        XCTAssertNil(StreamOptions(["--check-stream", "--scenario", "five", "--connected"]))
        XCTAssertNil(StreamOptions(["--check-stream", "--scenario", "short", "--connected", "--gap-ms", "500"]))
        XCTAssertNil(StreamOptions(["--check-stream", "--scenario", "short", "--connected", "--connected"]))
    }

    func testPreparationIsExplicitAndRequiresTheBoundedShortPlannerForPaidRuns() {
        XCTAssertEqual(StreamOptions(["--check-stream", "--scenario", "short", "--mode", "fast"])?.prepare, false)
        XCTAssertEqual(StreamOptions(["--check-stream", "--scenario", "short", "--mode", "fast", "--prepare"])?.prepare, true)
        XCTAssertNil(StreamOptions(["--check-stream", "--scenario", "short", "--mode", "baseline", "--prepare"]))
        XCTAssertNil(StreamOptions(["--check-stream", "--mode", "fast", "--prepare"]))
        let paid = ["--live-stream", "--scenario", "short", "--mode", "fast", "--prepare"]
        XCTAssertNil(StreamOptions(paid))
        XCTAssertEqual(StreamOptions(paid + ["--planner", "openai-short"])?.plannerBudget, 6)
    }

    @MainActor
    func testConnectedSynthesisSuppliesOrderedWordOnsetsAndFailsWithoutMarkers() async throws {
        let stimulus = try await ContinuousStimulus.render(gapMilliseconds: 0, scenario: .short, connected: true)
        XCTAssertTrue(stimulus.connected)
        XCTAssertEqual(stimulus.starts.dropFirst(), stimulus.ends.dropLast())
        XCTAssertEqual(stimulus.segments.count, 5)
        for (start, end) in zip(stimulus.starts, stimulus.ends) {
            XCTAssertGreaterThan(end, start)
            XCTAssertTrue(start.isMultiple(of: 2))
            XCTAssertTrue(end.isMultiple(of: 2))
        }
        let beforeFirstFollowup = ContinuousClock.now
        let origin = beforeFirstFollowup - PairedAudio.duration(bytes: stimulus.ends[0] - 2)
        let timing = PairedAudio.Timing(origin: origin, firstEnd: origin + PairedAudio.duration(bytes: stimulus.ends[0]),
                                       secondStart: origin + PairedAudio.duration(bytes: stimulus.starts[1]))
        let post = StreamEvidence.Receipt(at: beforeFirstFollowup, labels: [.newTab])
        XCTAssertEqual(StreamEvidence.Score([post], stimulus: stimulus, timing: timing).early, 0)

        do {
            _ = try await SpeechRenderer().render("Fixture", wordRanges: [NSRange(location: 20, length: 2)])
            XCTFail("Expected synthesis with missing markers to fail closed")
        } catch { XCTAssertEqual(error as? AudioFailure, .missingWordMarkers) }
    }

    func testShortScenarioIsExplicitAndKeepsExactGapAndLabels() throws {
        let options = try XCTUnwrap(StreamOptions(["--check-stream", "--scenario", "short"]))
        XCTAssertEqual(options.scenario, .short)
        XCTAssertEqual(options.gap, 0)
        XCTAssertEqual(StreamOptions(["--check-stream"])?.scenario, .five)
        XCTAssertNil(StreamOptions(["--check-stream", "--scenario", "unknown"]))

        let contiguous = fixture(gap: 0, scenario: .short)
        let spaced = fixture(gap: 500, scenario: .short)
        XCTAssertEqual(contiguous.starts.dropFirst(), contiguous.ends.dropLast())
        XCTAssertEqual(zip(spaced.starts.dropFirst(), spaced.ends.dropLast()).map { $0 - $1 },
                       [Signal.bytesPerSecond / 2, Signal.bytesPerSecond / 2])
        XCTAssertEqual(BrowserStep.labels(in: options.scenario.clauses.joined(separator: " "), scenario: .short),
                       [.newTab, .google, .search])
    }

    @MainActor
    func testShortScenarioMeasuresContinuousVoiceThroughEveryInertPost() async throws {
        let stimulus = fixture(gap: 0, scenario: .short)
        let frame = try ProbeFrame(simulateNavigation: true)
        let initialFrame = try XCTUnwrap(frame.latest)
        let trial = try await ContinuousTrial.run(stimulus, frame: frame, mode: .decisions,
                                                  voiceKey: nil, actualPlanner: false)
        let report = trial.evidence.line(trial: 1, stimulus: stimulus, playback: trial.playback, audio: trial.audio)
        XCTAssertTrue(trial.offlinePassed, report)
        XCTAssertEqual(trial.evidence.deltas.count, 6, report)
        XCTAssertEqual(trial.evidence.deltas.last?.offset, stimulus.scenario.clauses.joined(separator: " ").utf8.count)
        XCTAssertEqual(trial.evidence.posts.filter { $0.kind != "address_text" }.map(\.kind),
                       ["new_tab_key", "address", "address_submit", "address", "address_submit"])
        XCTAssertGreaterThanOrEqual(trial.evidence.posts.filter { $0.kind == "address_text" }.count, 2)
        XCTAssertEqual(trial.evidence.posts.compactMap(\.startedStep), [.google, .search])
        XCTAssertEqual(frame.latest?.id, initialFrame.id + 3)
        XCTAssertNotEqual(frame.latest?.jpeg, initialFrame.jpeg)
        XCTAssertEqual(trial.audio.markerSends.count, Set(stimulus.starts + stimulus.ends).count)
        XCTAssertFalse(report.contains("cmd+t"))
        XCTAssertFalse(report.contains("https://"))
        XCTAssertFalse(report.contains("Open a new"))
    }

    func testClauseMarkersKeepExactPCMOffsetsInBothConditions() {
        let continuous = fixture(gap: 0), spaced = fixture(gap: 500)
        XCTAssertEqual(continuous.starts.dropFirst(), continuous.ends.dropLast())
        XCTAssertEqual(zip(spaced.starts.dropFirst(), spaced.ends.dropLast()).map { $0 - $1 },
                       Array(repeating: Signal.bytesPerSecond / 2, count: 4))
        XCTAssertEqual(spaced.ends.last! - continuous.ends.last!, Signal.bytesPerSecond * 2)
        XCTAssertEqual(continuous.segments.filter { $0.first == 1 }, spaced.segments.filter { $0.first == 1 })
    }

    func testScoringRecognizesCombinedAndRepeatedLabelsWithoutCountingPartialWords() {
        XCTAssertEqual(BrowserStep.labels(in: "Open a new TAB, and go to Google."), [.newTab, .google])
        XCTAssertEqual(BrowserStep.labels(in: "Open a new table and go to Googleplex."), [])
        XCTAssertEqual(BrowserStep.labels(in: "Zoom in once and zoom in once!"), [.zoom, .zoom])
    }

    func testStreamOptionsKeepPaidRunsExplicitAndBounded() throws {
        XCTAssertEqual(StreamOptions(["--check-stream"])?.modes, StreamMode.comparison)
        XCTAssertEqual(StreamOptions(["--live-stream", "--mode", "all"])?.modes, [.baseline, .live, .decisions])
        XCTAssertEqual(StreamOptions(["--check-stream", "--mode", "fast"])?.modes, [.fast])
        XCTAssertEqual(StreamOptions(["--live-stream"])?.modes, [.baseline])
        XCTAssertEqual(StreamOptions(["--live-stream"])?.actualPlanner, true)
        let options = try XCTUnwrap(StreamOptions([
            "--live-stream", "--mode", "decisions", "--gap-ms", "500", "--planner", "deterministic", "--trials", "20",
        ]))
        XCTAssertEqual(options.modes, [.decisions])
        XCTAssertEqual(options.gap, 500)
        XCTAssertEqual(options.trials, 20)
        XCTAssertFalse(options.actualPlanner)
        XCTAssertNil(StreamOptions(["--check-stream", "--planner", "openai"]))
        XCTAssertNil(StreamOptions(["--live-stream", "--trials", "21"]))
        XCTAssertNil(StreamOptions(["--live-stream", "--mode", "live", "--mode", "baseline"]))
        XCTAssertNil(StreamOptions(["--live-stream", "--gap-ms"]))
        XCTAssertNil(StreamOptions(["--check-stream", "--mode", "unknown"]))
        XCTAssertNil(StreamOptions([]))
    }

    func testShortPaidPlannerRequiresOneContinuousTrialAndHasSeparateCap() throws {
        let base = ["--live-stream", "--planner", "openai-short", "--scenario", "short"]
        let options = try XCTUnwrap(StreamOptions(base + ["--mode", "decisions", "--trials", "1"]))
        XCTAssertTrue(options.multiStepPlanner)
        XCTAssertEqual(options.plannerBudget, 6)
        XCTAssertNil(StreamOptions(base + ["--mode", "all"]))
        XCTAssertNil(StreamOptions(base + ["--mode", "baseline"]))
        XCTAssertNil(StreamOptions(base + ["--mode", "live", "--trials", "2"]))
        XCTAssertNil(StreamOptions(["--live-stream", "--planner", "openai-short", "--mode", "live"]))
        XCTAssertEqual(StreamOptions(base + ["--mode", "fast"])?.plannerBudget, 6)
        XCTAssertNil(StreamOptions(["--check-stream", "--planner", "openai-short", "--scenario", "short", "--mode", "live"]))
        XCTAssertEqual(StreamOptions(["--live-stream", "--scenario", "short"])?.plannerBudget, 1)
    }

    func testDeterministicPlannerUsesCurrentWordsInOrderIncludingDuplicates() {
        let prior: [String: Any] = ["role": "user", "content": "Instruction: Open a new tab"]
        let context: [String: Any] = ["role": "user", "content": "Earlier instruction: reload the current page"]
        let current: [String: Any] = ["role": "user", "content": "New words from the user: zoom in once and go to Google and zoom in once"]
        let verify: [String: Any] = ["role": "user", "content": "Only look now and verify"]
        let screen: [String: Any] = ["role": "user", "content": [["type": "input_image"]]]
        XCTAssertEqual(ProbePlanner.currentLabels(in: [prior, context, current, screen]), [.zoom, .google, .zoom])
        XCTAssertEqual(ProbePlanner.currentLabels(in: [prior, context, current, verify, screen]), [])
        XCTAssertEqual(ProbePlanner.currentLabels(in: [context, screen]), [])
    }

    func testPlannerContinuesUnsentRepeatAndConsumesTheRemainderOnce() async throws {
        let planner = try ProbePlanner(key: nil, observer: StreamObserver())
        defer { planner.close() }
        planner.beginRun(1)
        let steps = StreamScenario.five.steps + [.newTab]
        let combined = "Instruction: " + steps.map(\.speech).joined(separator: " ") + " extra fixture words"
        let commands = steps.flatMap(\.commands)
        let first = try await reply(planner, message: combined)
        XCTAssertEqual(first.lines, Array(commands.prefix(6)))

        let continuation = try await reply(planner, message: sentResults, previous: first.id)
        XCTAssertEqual(continuation.lines, Array(commands.dropFirst(6)) + ["done"])
        let replay = try await reply(planner, message: sentResults, previous: first.id)
        XCTAssertEqual(replay.lines, ["done"])
    }

    func testPlannerDropsRemainderAfterRefusalOrSupersedingRun() async throws {
        let planner = try ProbePlanner(key: nil, observer: StreamObserver())
        defer { planner.close() }
        planner.beginRun(1)
        let combined = "Instruction: " + StreamScenario.five.steps.map(\.speech).joined(separator: " ")
        let first = try await reply(planner, message: combined)
        let refusedResults = sentResults.replacingOccurrences(of: "#6 key: sent", with: "#6 key: not done")
        let refused = try await reply(planner, message: refusedResults, previous: first.id)
        XCTAssertEqual(refused.lines, ["done"])
        let retry = try await reply(planner, message: sentResults, previous: first.id)
        XCTAssertEqual(retry.lines, ["done"])

        let unsent = try await reply(planner, message: combined)
        planner.beginRun(2)
        let replacement = try await reply(planner, message: "Instruction: " + BrowserStep.zoom.speech)
        XCTAssertEqual(replacement.lines, BrowserStep.zoom.commands + ["done"])
        let stale = try await reply(planner, message: sentResults, previous: unsent.id)
        XCTAssertEqual(stale.lines, ["done"])
    }

    func testIntentionalPlannerCutoffKeepsGenuineFailuresAndRefusalsVisible() {
        let observer = StreamObserver()
        let ended = LabEvent(.failed, run: 1, reason: .modelFailed, note: ProviderError.streamEnded.hint)
        observer.brain(ended)
        observer.plannerStoppedAfterPost()
        observer.brain(ended)
        observer.brain(LabEvent(.failed, run: 1, reason: .modelFailed, note: ProviderError.timeout.hint))
        observer.brain(LabEvent(.rejected, run: 1, reason: .secureField))

        XCTAssertTrue(observer.evidence.plannerStoppedAfterPost)
        XCTAssertEqual(observer.evidence.reasons, ["brain_modelFailed": 2, "brain_secureField": 1])
    }

    private var sentResults: String {
        "Results:\n" + (1...6).map { "#\($0) key: sent" }.joined(separator: "\n")
    }

    private func reply(_ planner: ProbePlanner, message: String, previous: String? = nil) async throws
        -> (id: String, lines: [String]) {
        var wire: [String: Any] = [
            "type": "response.create", "stream_id": "fixture",
            "input": [["role": "user", "content": message], ["role": "user", "content": [["type": "input_image"]]]],
        ]
        wire["previous_response_id"] = previous
        try await planner.send(String(decoding: JSONSerialization.data(withJSONObject: wire), as: UTF8.self))
        let delta = try await planner.receive()
        let event = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(delta.utf8)) as? [String: Any])
        _ = try await planner.receive()
        let id = try XCTUnwrap(event["item_id"] as? String)
        let text = try XCTUnwrap(event["delta"] as? String)
        return (id, text.split(separator: "\n").map(String.init))
    }

    func testPlannerChannelAdmitsOnlyOneRemoteSend() async throws {
        let observer = StreamObserver()
        let channel = CountingChannel()
        let planner = ProbePlanner(socket: channel, observer: observer)
        defer { planner.close() }
        let wire = #"{"type":"response.create","stream_id":"fixture","input":[]}"#
        try await planner.send(wire)
        do {
            try await planner.send(wire)
            XCTFail("A second remote request was admitted")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .cancelled)
        }
        let sends = await channel.sends
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(observer.evidence.sends, 1)
        XCTAssertEqual(observer.evidence.requests.count, 1)
        XCTAssertEqual(observer.evidence.capBlocks, 1)
    }

    func testShortPlannerChannelDeniesSeventhSend() async throws {
        let observer = StreamObserver(scenario: .short)
        let channel = CountingChannel()
        let planner = ProbePlanner(socket: channel, observer: observer, scenario: .short, multiStep: true)
        defer { planner.close() }
        let wire = #"{"type":"response.create","stream_id":"fixture","input":[]}"#
        for _ in 1...6 { try await planner.send(wire) }
        do {
            try await planner.send(wire)
            XCTFail("A seventh remote request was admitted")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .cancelled)
        }
        let sends = await channel.sends
        XCTAssertEqual(sends, 6)
        XCTAssertEqual(observer.evidence.capBlocks, 1)
    }

    func testScoringCountsRawDefectsAlongsideMissingSteps() {
        let stimulus = fixture(gap: 0)
        let origin = ContinuousClock.now
        let firstEnd = origin + PairedAudio.duration(bytes: stimulus.ends[0])
        let timing = PairedAudio.Timing(origin: origin, firstEnd: firstEnd, secondStart: firstEnd)
        let deliveries: [StreamEvidence.Receipt] = [
            .init(at: origin, labels: [.newTab, .google], accepted: false),
            .init(at: firstEnd, labels: [.newTab]),
            .init(at: firstEnd, labels: [], kind: "correct"),
            .init(at: firstEnd, labels: [.zoom]),
        ]
        let score = StreamEvidence.Score(deliveries, stimulus: stimulus, timing: timing)
        XCTAssertEqual(score.missing, [.reload, .previousTab])
        XCTAssertEqual(score.repeated, 1)
        XCTAssertEqual(score.combined, 1)
        XCTAssertEqual(score.early, 3)
        XCTAssertEqual(score.extra, 1)
        XCTAssertEqual(score.refused, 1)
        XCTAssertFalse(score.ordered)
        XCTAssertFalse(score.exact)
    }

    func testScoringKeepsRepeatedAndUnmatchedInertPosts() throws {
        let observer = StreamObserver()
        try observer.post(.key(BrowserStep.newTab.completionKey), limit: nil)
        try observer.post(.key(BrowserStep.newTab.completionKey), limit: nil)
        try observer.post(.key(try XCTUnwrap(KeyChord("cmd+p"))), limit: nil)
        let score = StreamEvidence.Score(observer.evidence.posts, stimulus: fixture(gap: 0), timing: nil)
        XCTAssertEqual(score.repeated, 1)
        XCTAssertEqual(score.extra, 1)
        XCTAssertFalse(score.exact)
    }

    func testProbeScoresGoogleSearchFieldOnlyOnHomepageWithAnExactEnteredQuery() throws {
        let field = ProbeFrame.googleSearchField
        let center = CGPoint(x: field.midX, y: field.midY)
        let outside = CGPoint(x: field.maxX + 1, y: field.midY)
        let enter = InputAction.key(try XCTUnwrap(KeyChord("return")))
        let positive = StreamObserver(scenario: .short, simulateNavigation: true)
        try openGoogle(in: positive)
        XCTAssertTrue(positive.onGoogleHomepage)
        try positive.post(.click(center, count: 1), limit: nil)
        XCTAssertTrue(positive.googleSearchFocused)
        try positive.post(.text("ne"), limit: nil)
        try positive.post(.text("ws"), limit: nil)
        XCTAssertEqual(try positive.post(enter, limit: nil), .search)
        XCTAssertEqual(positive.evidence.posts.suffix(4).map(\.kind),
                       ["search_field", "search_field_text", "search_field_text", "search_field_submit"])
        XCTAssertEqual(positive.evidence.posts.first(where: { $0.kind == "search_field" })?.startedStep, .search)
        XCTAssertFalse(positive.onGoogleHomepage)
        try positive.post(.click(center, count: 1), limit: nil)
        try positive.post(.text("news"), limit: nil)
        XCTAssertNil(try positive.post(enter, limit: nil), "Results page is not the homepage")

        for (point, query, openHomepage, blur) in [
            (outside, "news", true, false), (center, "old news", true, false),
            (center, "news", false, false), (center, "news", true, true),
            (center, "news" + String(repeating: " ", count: 64) + "archive", true, false),
        ] {
            let observer = StreamObserver(scenario: .short, simulateNavigation: true)
            if openHomepage { try openGoogle(in: observer) }
            try observer.post(.click(point, count: 1), limit: nil)
            try observer.post(.text(query), limit: nil)
            if blur { try observer.post(.click(outside, count: 1), limit: nil) }
            XCTAssertNil(try observer.post(enter, limit: nil))
            XCTAssertFalse(observer.evidence.completed.contains(.search))
        }
    }

    private func openGoogle(in observer: StreamObserver) throws {
        try observer.post(.key(try XCTUnwrap(KeyChord("cmd+t"))), limit: nil)
        try observer.post(.key(try XCTUnwrap(KeyChord("cmd+l"))), limit: nil)
        try observer.post(.text("https://www.google.com"), limit: nil)
        XCTAssertEqual(try observer.post(.key(try XCTUnwrap(KeyChord("return"))), limit: nil), .google)
    }

    @MainActor
    func testSingleBaselineFinalPostsAllFiveAcrossPlannerTurns() async throws {
        let stimulus = fixture(gap: 0)
        let trial = try await ContinuousTrial.run(stimulus, frame: ProbeFrame(), voiceKey: nil,
                                                  actualPlanner: false, combinedBaselineFinal: true)
        let report = trial.evidence.line(trial: 1, stimulus: stimulus, playback: trial.playback, audio: trial.audio)
        XCTAssertEqual(trial.evidence.deliveries.map(\.labels), [StreamScenario.five.steps], report)
        XCTAssertEqual(trial.evidence.deliveries.map(\.accepted), [true], report)
        XCTAssertEqual(trial.evidence.posts.flatMap(\.labels), StreamScenario.five.steps, report)
        XCTAssertGreaterThanOrEqual(trial.evidence.sends, 2, report)
        let final = try XCTUnwrap(trial.evidence.deliveries.first)
        let first = try XCTUnwrap(trial.evidence.posts.first)
        XCTAssertLessThanOrEqual(final.at, first.at)
    }

    @MainActor
    func testBothIncrementalModesDeliverAndPostAllStepsWhileOpen() async throws {
        let frame = try ProbeFrame()
        for mode in [StreamMode.live, .decisions, .fast] {
            // Minimal delay needs a reconciled final item for the last unpunctuated clause.
            let stimulus = fixture(gap: 0, finalizesMinimalDelay: mode == .fast)
            let trial = try await ContinuousTrial.run(stimulus, frame: frame, mode: mode, voiceKey: nil, actualPlanner: false)
            let report = trial.evidence.line(trial: 1, stimulus: stimulus, playback: trial.playback, audio: trial.audio)
            XCTAssertEqual(trial.evidence.deliveries.map(\.labels), StreamScenario.five.steps.map { [$0] }, report)
            XCTAssertEqual(trial.evidence.posts.flatMap(\.labels), StreamScenario.five.steps, report)
            XCTAssertTrue(trial.evidence.deliveries.allSatisfy { $0.kind == "append" && $0.accepted }, report)
            XCTAssertEqual(trial.evidence.incremental.count, StreamScenario.five.steps.count, report)
            XCTAssertTrue(trial.evidence.incremental.values.allSatisfy { $0.handoff != nil }, report)
            let approvals = trial.evidence.boundaries.compactMap { $0.result?.0 }.filter { $0 == .append || $0 == .held }
            if mode == .fast {
                // A later delta can supersede a held approval and require another check.
                XCTAssertGreaterThanOrEqual(approvals.count, StreamScenario.five.steps.count, report)
            } else {
                XCTAssertEqual(approvals, Array(repeating: .append, count: StreamScenario.five.steps.count), report)
            }
        }
    }

    @MainActor
    func testScriptedVoiceDeliversEachBaselineFinalThroughLiveBrain() async throws {
        let stimulus = fixture(gap: 0)
        let trial = try await ContinuousTrial.run(stimulus, frame: ProbeFrame(), voiceKey: nil, actualPlanner: false)
        let report = trial.evidence.line(trial: 1, stimulus: stimulus, playback: trial.playback, audio: trial.audio)
        XCTAssertEqual(trial.evidence.deliveries.map(\.labels), StreamScenario.five.steps.map { [$0] }, report)
        XCTAssertTrue(trial.evidence.deliveries.allSatisfy(\.accepted), report)
        XCTAssertEqual(trial.evidence.posts.flatMap(\.labels), StreamScenario.five.steps, report)
        XCTAssertEqual(trial.audio.bytes, trial.playback.expectedBytes, report)
    }
}

private actor CountingChannel: ResponsesChannel {
    private(set) var sends = 0

    func opened() async throws {}
    func send(_ text: String) async throws { sends += 1 }
    func receive() async throws -> String { throw ProviderError.streamEnded }
    nonisolated func ping(_ pong: @escaping @Sendable (Error?) -> Void) { pong(nil) }
    nonisolated func close() {}
}
