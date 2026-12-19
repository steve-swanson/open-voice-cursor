import Foundation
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
