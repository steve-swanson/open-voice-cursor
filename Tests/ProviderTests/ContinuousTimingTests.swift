import Foundation
import SkySteerCore
import Providers
import XCTest
@testable import VoiceTimingProbe

final class ContinuousTimingTests: XCTestCase {
    private func fixture(gap: Int) -> ContinuousStimulus {
        let pcm = Data(repeating: 1, count: Signal.bytesPerSecond / 3)
        return ContinuousStimulus(clauses: BrowserStep.allCases.map { _ in pcm },
                                  gapMilliseconds: gap, leadMilliseconds: 40, tailMilliseconds: 300)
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
        XCTAssertEqual(StreamOptions(["--check-stream"])?.modes, StreamMode.allCases)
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
        let steps = BrowserStep.allCases + [.newTab]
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
        let combined = "Instruction: " + BrowserStep.allCases.map(\.speech).joined(separator: " ")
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

    @MainActor
    func testSingleBaselineFinalPostsAllFiveAcrossPlannerTurns() async throws {
        let stimulus = fixture(gap: 0)
        let trial = try await ContinuousTrial.run(stimulus, frame: ProbeFrame(), voiceKey: nil,
                                                  actualPlanner: false, combinedBaselineFinal: true)
        let report = trial.evidence.line(trial: 1, stimulus: stimulus, playback: trial.playback, audio: trial.audio)
        XCTAssertEqual(trial.evidence.deliveries.map(\.labels), [BrowserStep.allCases], report)
        XCTAssertEqual(trial.evidence.deliveries.map(\.accepted), [true], report)
        XCTAssertEqual(trial.evidence.posts.flatMap(\.labels), BrowserStep.allCases, report)
        XCTAssertGreaterThanOrEqual(trial.evidence.sends, 2, report)
        let final = try XCTUnwrap(trial.evidence.deliveries.first)
        let first = try XCTUnwrap(trial.evidence.posts.first)
        XCTAssertLessThanOrEqual(final.at, first.at)
    }

    @MainActor
    func testBothIncrementalModesDeliverAndPostAllStepsWhileOpen() async throws {
        let stimulus = fixture(gap: 0)
        let frame = try ProbeFrame()
        for mode in [StreamMode.live, .decisions] {
            let trial = try await ContinuousTrial.run(stimulus, frame: frame, mode: mode, voiceKey: nil, actualPlanner: false)
            let report = trial.evidence.line(trial: 1, stimulus: stimulus, playback: trial.playback, audio: trial.audio)
            XCTAssertEqual(trial.evidence.deliveries.map(\.labels), BrowserStep.allCases.map { [$0] }, report)
            XCTAssertEqual(trial.evidence.posts.flatMap(\.labels), BrowserStep.allCases, report)
            XCTAssertTrue(trial.evidence.deliveries.allSatisfy { $0.kind == "append" && $0.accepted }, report)
            XCTAssertEqual(trial.evidence.incremental.count, BrowserStep.allCases.count, report)
            XCTAssertTrue(trial.evidence.incremental.values.allSatisfy { $0.handoff != nil }, report)
            XCTAssertEqual(trial.evidence.boundaries.compactMap { $0.result?.0.rawValue }.filter { $0 == "append" }.count, 5)
        }
    }

    @MainActor
    func testScriptedVoiceDeliversEachBaselineFinalThroughLiveBrain() async throws {
        let stimulus = fixture(gap: 0)
        let trial = try await ContinuousTrial.run(stimulus, frame: ProbeFrame(), voiceKey: nil, actualPlanner: false)
        let report = trial.evidence.line(trial: 1, stimulus: stimulus, playback: trial.playback, audio: trial.audio)
        XCTAssertEqual(trial.evidence.deliveries.map(\.labels), BrowserStep.allCases.map { [$0] }, report)
        XCTAssertTrue(trial.evidence.deliveries.allSatisfy(\.accepted), report)
        XCTAssertEqual(trial.evidence.posts.flatMap(\.labels), BrowserStep.allCases, report)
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
