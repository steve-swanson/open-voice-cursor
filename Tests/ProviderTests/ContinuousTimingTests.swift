import Foundation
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

    @MainActor
    func testBothIncrementalModesDeliverAndPostAllStepsWhileOpen() async throws {
        let stimulus = fixture(gap: 0)
        let frame = try ProbeFrame()
        for mode in [StreamMode.live, .decisions] {
            let trial = try await ContinuousTrial.run(stimulus, frame: frame, mode: mode, voiceKey: nil, actualPlanner: false)
            let report = trial.evidence.line(trial: 1, stimulus: stimulus, playback: trial.playback, audio: trial.audio)
            XCTAssertTrue(trial.offlinePassed, "\(mode): \(report)")
            XCTAssertTrue(report.contains("five_while_open=true"), report)
            XCTAssertTrue(trial.evidence.deliveries.allSatisfy { $0.kind == "append" })
            XCTAssertEqual(trial.evidence.boundaries.compactMap { $0.result?.0.rawValue }.filter { $0 == "append" }.count, 5)
        }
    }

    @MainActor
    func testScriptedVoiceDrivesFiveStepsThroughLiveBrainBeforeAndAfterSpeechEnds() async throws {
        let fixture = fixture(gap: 0)
        let trial = try await ContinuousTrial.run(fixture, frame: ProbeFrame(), voiceKey: nil, actualPlanner: false)
        XCTAssertTrue(trial.offlinePassed, trial.evidence.line(trial: 1, stimulus: fixture, playback: trial.playback, audio: trial.audio))

        let timing = try XCTUnwrap(trial.playback.timing)
        let request = try XCTUnwrap(trial.evidence.requests.first)
        let post = try XCTUnwrap(trial.evidence.posts.first)
        let final = try XCTUnwrap(trial.evidence.deliveries.first)
        let speechEnd = timing.origin + PairedAudio.duration(bytes: fixture.ends.last!)
        XCTAssertGreaterThanOrEqual(final.at, timing.firstEnd)
        XCTAssertGreaterThanOrEqual(request.at, final.at)
        XCTAssertGreaterThanOrEqual(post.at, request.at)
        XCTAssertLessThan(post.at, speechEnd)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(trial.evidence.posts.last?.at), speechEnd)
        XCTAssertEqual(trial.evidence.completed, Set(BrowserStep.allCases))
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
