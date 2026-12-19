import Foundation
import XCTest
@testable import VoiceTimingProbe

final class PairedAudioTests: XCTestCase {
    func testStoppingLiveLeavesBaselineSubscribed() async throws {
        let signal = Signal(first: Data([1, 0]), second: Data([2, 0]))
        let pair = PairedAudio(signal)
        defer { pair.stop() }
        let live = pair.source(.live)
        let baseline = pair.source(.baseline)
        _ = try live.start()
        var frames = try baseline.start().makeAsyncIterator()
        pair.baselineReady()

        let first = await frames.next()
        live.stop()
        var received = first ?? Data()
        while received.count < pair.expectedBytes, let frame = await frames.next() {
            received.append(frame)
        }
        XCTAssertEqual(received, signal.segments.reduce(into: Data()) { $0.append($1) })
    }
}
