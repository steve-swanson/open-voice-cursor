import Foundation
import Providers
import SkySteerCore
import XCTest
@testable import LiveBrain

@MainActor final class PlanPreparationTests: XCTestCase {
    private let instruction = "Open the sample panel"

    func testFinishedExactReplyDoesNothingUntilConfirmedAndUsesTheOrdinaryGate() async throws {
        let trial = try Trial()
        defer { trial.brain.shutdown() }
        try await trial.prepare(instruction)
        XCTAssertFalse(trial.brain.isTaskOpen)
        XCTAssertTrue(trial.sink.actions.isEmpty)
        XCTAssertTrue(trial.events.kinds().isEmpty)
        XCTAssertTrue(trial.accept(instruction))
        let posted = await waitUntil { trial.sink.actions.count == 1 }
        XCTAssertTrue(posted)
        XCTAssertEqual(trial.sink.actions.first, .key(try XCTUnwrap(KeyChord("cmd+t"))))
        XCTAssertEqual(trial.marks.filter { $0 == .reused }.count, 1)
        XCTAssertTrue(trial.events.kinds().contains(.instruction))
        XCTAssertTrue(trial.events.kinds().contains(.request))
    }

    func testPreparedClickDoesNotRepeatWhenItsFieldAcquiresFocusLate() async throws {
        let calls = Counter()
        let trial = try Trial(reply: .complete("click 20 40\\ntype obsolete\\nclick 40 40"), useHTTP: true, reader: { _, _, _, line in
            if calls.next() == 1 { line("type sample") }
            line("done")
        })
        defer { trial.brain.shutdown() }
        let field = known("Sample field", role: "AXTextField")
        trial.desktop.targets = [field]
        try await trial.prepare(instruction)
        XCTAssertTrue(trial.accept(instruction))
        let retry = await waitUntil { trial.events.events.contains { $0.note == "Looking at the changed screen" } }
        XCTAssertTrue(retry)
        XCTAssertEqual(trial.sink.actions, [.click(CGPoint(x: 20, y: 40), count: 1)])
        trial.desktop.focused = field
        let idle = await waitUntil { !trial.brain.isTaskOpen }
        XCTAssertTrue(idle)
        XCTAssertEqual(trial.sink.actions, [.click(CGPoint(x: 20, y: 40), count: 1), .text("sample")])
        XCTAssertEqual(trial.marks.filter { $0 == .reused }.count, 1)
        XCTAssertFalse(trial.events.kinds().contains(.stopped))
        XCTAssertFalse(trial.events.kinds().contains(.rejected))
    }

    func testChangedTextFocusScreenOrExpiredReplyFallsBackWithoutWaiting() async throws {
        for change in ["text", "offset", "focus", "screen", "expiry", "correction"] {
            let trial = try Trial()
            try await trial.prepare(instruction)
            let accepted: Bool
            switch change {
            case "text":
                accepted = trial.accept(instruction + " from yesterday")
            case "offset":
                accepted = trial.accept(instruction, offset: 10)
            case "focus":
                trial.desktop.focused = known("Other field", role: "AXTextField")
                accepted = trial.accept(instruction)
            case "screen":
                let frame = try XCTUnwrap(trial.frames.latest)
                trial.frames.latest = LiveFrame(id: 2, jpeg: Data([1, 2, 3]), geometry: frame.geometry, capturedAt: nowMs())
                accepted = trial.accept(instruction)
            case "expiry":
                try await Task.sleep(for: .milliseconds(2100))
                accepted = trial.accept(instruction)
            default:
                accepted = trial.brain.receiveIncremental(.correct(instruction), session: trial.session,
                                                          offsets: 0..<instruction.utf8.count)
            }
            XCTAssertTrue(accepted, change)
            let posted = await waitUntil { trial.sink.actions.count == 1 }
            XCTAssertTrue(posted, change)
            XCTAssertEqual(trial.sink.actions.first, .key(try XCTUnwrap(KeyChord("cmd+l"))), change)
            XCTAssertFalse(trial.marks.contains(.reused), change)
            trial.brain.shutdown()
        }
    }

    func testUnfinishedPreparationCannotBlockOrdinaryPlanningAndStopFencesTheReply() async throws {
        let trial = try Trial(reply: .held)
        defer { trial.brain.shutdown() }
        trial.offer(instruction)
        let sent = await waitUntil { trial.transport.sends == 1 }
        XCTAssertTrue(sent)
        XCTAssertTrue(trial.accept(instruction))
        let posted = await waitUntil(0.5) { trial.sink.actions.count == 1 }
        XCTAssertTrue(posted)
        XCTAssertEqual(trial.sink.actions.first, .key(try XCTUnwrap(KeyChord("cmd+l"))))
        trial.brain.stopTask(.cancelled)
        trial.transport.finishHeld()
        let closed = await waitUntil { trial.transport.closes == 1 }
        XCTAssertTrue(closed)
        XCTAssertEqual(trial.sink.actions.count, 1)
        XCTAssertFalse(trial.marks.contains(.reused))
        XCTAssertFalse(trial.marks.contains(.graceStarted))
    }

    func testMatureExactReplyCanFinishDuringGraceWithLaterAppendStillInOrder() async throws {
        let trial = try Trial(reply: .held, useHTTP: true, reader: { request, _, first, line in
            first()
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            if !body.contains("Only look now") { line("key cmd+l") }
            line("done")
        })
        defer { trial.brain.shutdown() }
        try await startMatureFlight(trial)
        XCTAssertTrue(trial.accept(instruction))
        trial.brain.offerPlanPreparation(nil, session: trial.session)
        let waiting = await waitUntil(0.3) { trial.marks.contains(.graceStarted) }
        XCTAssertTrue(waiting)
        XCTAssertTrue(trial.accept(" Select the next sample.", offset: instruction.utf8.count))
        XCTAssertTrue(trial.sink.actions.isEmpty)
        trial.transport.finishHeld()
        let posted = await waitUntil { trial.sink.actions.count == 2 }
        XCTAssertTrue(posted)
        XCTAssertEqual(trial.sink.actions, [.key(try XCTUnwrap(KeyChord("cmd+t"))), .key(try XCTUnwrap(KeyChord("cmd+l")))])
        XCTAssertEqual(trial.marks.filter { $0 == .graceReady }.count, 1)
        XCTAssertEqual(trial.marks.filter { $0 == .reused }.count, 1)
    }

    func testGraceDeadlineFallsBackEvenIfTheTransportIgnoresCancellation() async throws {
        let trial = try Trial(reply: .heldIgnoringCancellation)
        defer { trial.transport.finishHeld(); trial.brain.shutdown() }
        try await startMatureFlight(trial)
        let at = ContinuousClock.now
        XCTAssertTrue(trial.accept(instruction))
        let posted = await waitUntil(0.5) { trial.sink.actions.count == 1 }
        XCTAssertTrue(posted)
        XCTAssertGreaterThanOrEqual(at.duration(to: .now), .milliseconds(140))
        XCTAssertTrue(trial.marks.contains(.graceStarted))
        XCTAssertTrue(trial.marks.contains(.graceMissed))
        trial.transport.finishHeld()
        XCTAssertEqual(trial.sink.actions, [.key(try XCTUnwrap(KeyChord("cmd+l")))])
        XCTAssertFalse(trial.marks.contains(.reused))
    }

    func testGraceRechecksTheRecapturedFrameAndRejectsAPlanForAnEarlierFrame() async throws {
        let trial = try Trial(reply: .held)
        defer { trial.brain.shutdown() }
        try await startMatureFlight(trial)
        XCTAssertTrue(trial.accept(instruction))
        let waiting = await waitUntil(0.3) { trial.marks.contains(.graceStarted) }
        XCTAssertTrue(waiting)
        let frame = try XCTUnwrap(trial.frames.latest)
        trial.frames.latest = LiveFrame(id: 2, jpeg: Data([3, 2, 1]), geometry: frame.geometry, capturedAt: nowMs())
        trial.transport.finishHeld()
        let posted = await waitUntil { trial.sink.actions.count == 1 }
        XCTAssertTrue(posted)
        XCTAssertEqual(trial.sink.actions, [.key(try XCTUnwrap(KeyChord("cmd+l")))])
        XCTAssertEqual(trial.diagnostics.last?.miss, .sceneMismatch)
    }

    func testGraceNeverWaitsForDifferentBytesAChangedSceneOrAnOldFlight() async throws {
        for change in ["text", "focus", "age"] {
            let trial = try Trial(reply: .held)
            defer { trial.brain.shutdown() }
            try await startMatureFlight(trial)
            if change == "focus" { trial.desktop.focused = known("Other field", role: "AXTextField") }
            if change == "age" { try await Task.sleep(for: .milliseconds(540)) }
            XCTAssertTrue(trial.accept(change == "text" ? instruction + "." : instruction))
            let posted = await waitUntil { trial.sink.actions.count == 1 }
            XCTAssertTrue(posted)
            XCTAssertEqual(trial.sink.actions, [.key(try XCTUnwrap(KeyChord("cmd+l")))])
            XCTAssertFalse(trial.marks.contains(.graceStarted))
        }
    }

    func testGraceDoesNotReuseAfterEscapeStopCorrectionTypingRecorderOrPermissionLoss() async throws {
        for change in ["escape", "stop", "correct", "typing", "recording", "permission"] {
            let recording = RecordingSwitch()
            let permission = RecordingSwitch()
            let trial = try Trial(reply: .heldIgnoringCancellation, recording: recording, allowed: { !permission.isOn })
            defer { trial.transport.finishHeld(); trial.brain.shutdown() }
            try await startMatureFlight(trial)
            XCTAssertTrue(trial.accept(instruction))
            let waiting = await waitUntil(0.3) { trial.marks.contains(.graceStarted) }
            XCTAssertTrue(waiting, change)
            switch change {
            case "escape":
                let ticket = try XCTUnwrap(trial.brain.gate.takeOver(escape: true))
                trial.brain.stopTask(.takeoverEscape, advance: false, ticket: ticket)
            case "stop":
                trial.brain.stopTask(.cancelled)
            case "correct":
                XCTAssertTrue(trial.brain.receiveIncremental(.correct("Select the replacement."), session: trial.session))
            case "typing":
                trial.brain.submit("Select the typed fixture.")
            case "recording":
                recording.isOn = true
                trial.brain.disarmPlanPreparation(session: trial.session, ifRevoked: true)
                recording.isOn = false
            default:
                permission.isOn = true
                trial.brain.stopTask(.speechLost)
            }
            let interrupted = await waitUntil(0.3) { trial.marks.contains(.graceMissed) }
            XCTAssertTrue(interrupted, change)
            trial.transport.finishHeld()
            if ["correct", "typing", "recording"].contains(change) {
                let posted = await waitUntil { trial.sink.actions.count == 1 }
                XCTAssertTrue(posted, change)
                XCTAssertEqual(trial.sink.actions, [.key(try XCTUnwrap(KeyChord("cmd+l")))], change)
            } else {
                let idle = await waitUntil { !trial.brain.isTaskOpen }
                XCTAssertTrue(idle, change)
                XCTAssertTrue(trial.sink.actions.isEmpty, change)
            }
            XCTAssertFalse(trial.marks.contains(.reused), change)
        }
    }

    private func startMatureFlight(_ trial: Trial) async throws {
        trial.offer(instruction, evidence: .spaced)
        let sent = await waitUntil { trial.transport.sends == 1 }
        XCTAssertTrue(sent)
        try await Task.sleep(for: .milliseconds(420))
    }

    func testRevocationBeforeAcceptanceDropsACompletedReply() async throws {
        let trial = try Trial()
        defer { trial.brain.shutdown() }
        try await trial.prepare(instruction)
        XCTAssertNotNil(trial.brain.gate.takeOver(escape: true))
        XCTAssertFalse(trial.accept(instruction))
        XCTAssertTrue(trial.sink.actions.isEmpty)
        XCTAssertFalse(trial.marks.contains(.reused))
    }

    func testTruncatedReplyNeverBecomesReusable() async throws {
        let trial = try Trial(reply: .truncated)
        defer { trial.brain.shutdown() }
        trial.offer(instruction)
        let closed = await waitUntil { trial.transport.closes == 1 }
        XCTAssertTrue(closed)
        XCTAssertEqual(trial.transport.sends, 1)
        XCTAssertFalse(trial.marks.contains(.finished))
        XCTAssertTrue(trial.accept(instruction))
        let posted = await waitUntil { trial.sink.actions.count == 1 }
        XCTAssertTrue(posted)
        XCTAssertEqual(trial.sink.actions.first, .key(try XCTUnwrap(KeyChord("cmd+l"))))
    }

    func testRecordingBlocksPreparationAndAnInterveningRecordingToggleInvalidatesAReply() async throws {
        let recording = RecordingSwitch()
        recording.isOn = true
        let recorded = try Trial(recording: recording, prewarm: true)
        defer { recorded.brain.shutdown() }
        recorded.offer(instruction, evidence: .spaced)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recorded.transport.openings, 0)
        recording.isOn = false
        let trial = try Trial(recording: recording)
        defer { trial.brain.shutdown() }
        try await trial.prepare(instruction)
        recording.isOn = true
        recording.isOn = false
        XCTAssertTrue(trial.accept(instruction))
        let posted = await waitUntil { trial.sink.actions.count == 1 }
        XCTAssertTrue(posted)
        XCTAssertEqual(trial.sink.actions.first, .key(try XCTUnwrap(KeyChord("cmd+l"))))
        XCTAssertFalse(trial.marks.contains(.reused))
    }

    func testCapsuleCanMoveWhileExternalSceneMustMatch() async throws {
        let trial = try Trial()
        defer { trial.brain.shutdown() }
        try await trial.prepare(instruction, evidence: .spaced)
        let capsule = WindowStamp(id: 2, pid: 43, bounds: CGRect(x: 20, y: 20, width: 50, height: 10), isOwn: true, layer: 25)
        trial.desktop.windowList.insert(capsule, at: 0)
        XCTAssertTrue(trial.accept(instruction))
        let reused = await waitUntil { trial.marks.contains(.reused) }
        XCTAssertTrue(reused)
    }

    func testSharedBudgetRefillsAndCapsAdmissionsInTheRollingWindow() async throws {
        let trial = try Trial()
        defer { trial.brain.shutdown() }
        for index in 0..<12 {
            trial.offer(instruction, evidence: .spaced, offset: index * instruction.utf8.count)
            let ready = await waitUntil { trial.marks.filter { $0 == .finished }.count == index + 1 }
            XCTAssertTrue(ready)
        }
        trial.offer(instruction, evidence: .spaced, offset: 12 * instruction.utf8.count)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(trial.transport.sends, 12)
        let times = trial.sendTimes
        XCTAssertEqual(times.count, 12)
        if times.count == 12 {
            // The first two have burst capacity. The third waits for the first refill.
            XCTAssertGreaterThanOrEqual(times[0].duration(to: times[2]), .milliseconds(730))
            XCTAssertGreaterThanOrEqual(times[0].duration(to: times[11]), .milliseconds(7_480))
        }
        XCTAssertTrue(trial.sink.actions.isEmpty)
    }

    func testBlockedSecureOrUnmonitoredScenesNeverSendARequest() async throws {
        for change in ["blocked", "secure", "password", "listener"] {
            let trial = try Trial()
            switch change {
            case "blocked": trial.desktop.front = (42, "com.apple.ScriptEditor2")
            case "secure": trial.desktop.secureInput = true
            case "password": trial.desktop.focused = known("Password", role: "AXTextField", isPassword: true)
            default: trial.sink.listening = false
            }
            trial.offer(instruction, evidence: .spaced)
            try await Task.sleep(for: .milliseconds(320))
            XCTAssertEqual(trial.transport.sends, 0, change)
            XCTAssertTrue(trial.marks.isEmpty, change)
            trial.brain.shutdown()
        }
    }

    func testPreparedBlockedShortcutStillReachesOrdinarySafetyChecks() async throws {
        let trial = try Trial(reply: .complete("key cmd+shift+q"))
        defer { trial.brain.shutdown() }
        try await trial.prepare(instruction)
        XCTAssertTrue(trial.accept(instruction))
        let rejected = await waitUntil { trial.events.events.contains { $0.reason == .blockedKey } }
        XCTAssertTrue(rejected)
        XCTAssertTrue(trial.sink.actions.isEmpty)
    }

    func testRollingPreviewsHavePerInstructionAndConcurrentBounds() async throws {
        let ready = try Trial()
        defer { ready.brain.shutdown() }
        var growing = instruction
        for count in 1...3 {
            try await ready.prepare(growing, finished: count, evidence: count == 3 ? .terminal : .spaced)
            growing += " words"
        }
        ready.offer(growing)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(ready.transport.sends, 3)

        let held = try Trial(reply: .held)
        defer { held.brain.shutdown() }
        held.offer(instruction, evidence: .spaced)
        let first = await waitUntil { held.transport.sends == 1 }
        XCTAssertTrue(first)
        held.offer(instruction + " more", evidence: .spaced)
        let second = await waitUntil { held.transport.sends == 2 }
        XCTAssertTrue(second)
        held.offer(instruction + " more.", evidence: .terminal, unpunctuatedEnd: (instruction + " more").utf8.count)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(held.transport.sends, 2)
        held.transport.finishFirst()
        let third = await waitUntil { held.transport.sends == 3 }
        XCTAssertTrue(third, "The queued candidate uses the freed slot without another transcript delta")
    }

    func testObservedCadenceReservesSendsForExactAndPunctuatedCandidates() async throws {
        let trial = try Trial(reply: .delayed(.milliseconds(620)))
        defer { trial.brain.shutdown() }
        let dense = "Open fixture"
        let partial = dense + " sample"
        let complete = partial + " tab"
        let punctuated = complete + "."
        trial.offer(dense)
        try await Task.sleep(for: .milliseconds(220))
        trial.offer(partial)
        try await Task.sleep(for: .milliseconds(385))
        trial.offer(complete, evidence: .spaced)
        try await Task.sleep(for: .milliseconds(395))
        trial.offer(punctuated, evidence: .terminal, unpunctuatedEnd: complete.utf8.count)
        let ready = await waitUntil {
            trial.diagnostics.contains { $0.stage == .ready && $0.offsets?.upperBound == punctuated.utf8.count }
        }
        XCTAssertTrue(ready)
        XCTAssertEqual(trial.diagnostics.filter { $0.stage == .sending }.compactMap { $0.offsets?.upperBound },
                       [complete.utf8.count, punctuated.utf8.count])
        XCTAssertTrue(trial.sink.actions.isEmpty)
        XCTAssertTrue(trial.accept(punctuated))
        let post = await waitUntil { trial.sink.actions.count == 1 }
        XCTAssertTrue(post)
        XCTAssertTrue(trial.marks.contains(.reused))
    }

    func testSlowerCadenceKeepsBothSpacedSnapshotsBeforePunctuation() async throws {
        let trial = try Trial(reply: .delayed(.milliseconds(620)))
        defer { trial.brain.shutdown() }
        let full = "Open fixture sample tab"
        trial.offer(String(full.prefix(6)))
        try await Task.sleep(for: .milliseconds(408))
        trial.offer(String(full.prefix(8)), evidence: .spaced)
        trial.offer(String(full.prefix(12)))
        try await Task.sleep(for: .milliseconds(587))
        trial.offer(String(full.prefix(19)), evidence: .spaced)
        try await Task.sleep(for: .milliseconds(399))
        trial.offer(full, evidence: .spaced)
        let ready = await waitUntil {
            trial.diagnostics.contains { $0.stage == .ready && $0.offsets?.upperBound == full.utf8.count }
        }
        XCTAssertTrue(ready)
        XCTAssertEqual(trial.diagnostics.filter { $0.stage == .sending }.compactMap { $0.offsets?.upperBound }, [19, 23])
        XCTAssertTrue(trial.accept(full))
        let reused = await waitUntil { trial.marks.contains(.reused) }
        XCTAssertTrue(reused)
    }

    func testDenseFallbackDoesNotConsumeTheSecondSpacedOpportunity() async throws {
        let trial = try Trial()
        defer { trial.brain.shutdown() }
        let partial = "Open fixture"
        let spaced = partial + " sample"
        let full = spaced + " tab"
        try await trial.prepare(partial)
        try await trial.prepare(spaced, finished: 2, evidence: .spaced)
        try await trial.prepare(full, finished: 3, evidence: .spaced)
        trial.offer(full + ".", evidence: .terminal, unpunctuatedEnd: full.utf8.count)
        XCTAssertTrue(trial.accept(full))
        let reused = await waitUntil { trial.marks.contains(.reused) }
        XCTAssertTrue(reused)
        XCTAssertEqual(trial.diagnostics.filter { $0.stage == .sending }.compactMap { $0.offsets?.upperBound },
                       [partial.utf8.count, spaced.utf8.count, full.utf8.count])
    }

    func testCommaSnapshotSurvivesTheNextDeltaDuringItsAdmissionWindow() async throws {
        let trial = try Trial()
        defer { trial.brain.shutdown() }
        try await trial.prepare(instruction, evidence: .spaced)
        let punctuation = instruction + ","
        trial.offer(punctuation, evidence: .punctuation, unpunctuatedEnd: instruction.utf8.count)
        trial.offer(punctuation + " if requested")
        let ready = await waitUntil {
            trial.diagnostics.contains { $0.stage == .ready && $0.offsets?.upperBound == punctuation.utf8.count }
        }
        XCTAssertTrue(ready)
        XCTAssertEqual(trial.transport.sends, 2)
        XCTAssertTrue(trial.sink.actions.isEmpty)
    }

    func testFollowUpWaitsForSuccessThenUsesTheFreshScreenAndExactRange() async throws {
        let hold = AsyncStream<Void>.makeStream()
        let requests = Counter()
        let trial = try Trial(useHTTP: true, reader: { _, _, first, line in
            first()
            if requests.next() == 1 {
                line("key cmd+l")
                for await _ in hold.stream { break }
            }
            line("done")
        })
        defer { hold.continuation.finish(); trial.brain.shutdown() }
        let followUp = " select the next panel"
        let start = instruction.utf8.count
        let candidate = ContinuousVoiceInput.PreparationCandidate(text: followUp, startOffset: start,
                                                                 endOffset: start + followUp.utf8.count, evidence: .spaced)
        trial.brain.setPreparationFollowUp(session: trial.session) { candidate }
        XCTAssertTrue(trial.accept(instruction))
        let firstPost = await waitUntil { trial.sink.actions.count == 1 }
        XCTAssertTrue(firstPost)
        trial.offer(followUp + " and show the next fixture", evidence: .spaced, offset: start)
        let preceding = try XCTUnwrap(trial.frames.latest)
        trial.frames.latest = LiveFrame(id: 2, jpeg: Data([3, 2, 1]), geometry: preceding.geometry, capturedAt: nowMs())
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(trial.transport.sends, 0)
        hold.continuation.yield()
        let ready = await waitUntil { trial.marks.contains(.finished) }
        XCTAssertTrue(ready)
        XCTAssertEqual(trial.diagnostics.first { $0.stage == .sending }?.offsets, start..<candidate.endOffset)
        XCTAssertEqual(trial.sink.actions.count, 1)
        XCTAssertTrue(trial.accept(followUp, offset: start))
        let secondPost = await waitUntil { trial.sink.actions.count == 2 }
        XCTAssertTrue(secondPost)
        XCTAssertEqual(trial.sink.actions.last, .key(try XCTUnwrap(KeyChord("cmd+t"))))
        XCTAssertEqual(trial.marks.filter { $0 == .reused }.count, 1)
    }

    func testUnpunctuatedCandidateCannotStandInForPunctuatedApproval() async throws {
        let trial = try Trial()
        defer { trial.brain.shutdown() }
        try await trial.prepare(instruction, evidence: .spaced)
        XCTAssertTrue(trial.accept(instruction + "."))
        let miss = await waitUntil { trial.diagnostics.last?.stage == .miss }
        XCTAssertTrue(miss)
        XCTAssertEqual(trial.diagnostics.last?.miss, .noMatch)
        XCTAssertEqual(trial.diagnostics.last?.offsets?.upperBound, instruction.utf8.count + 1)
    }

    func testAServiceTierChangeAcrossPreparationAndApprovalIsDiagnosedAndFallsBack() async throws {
        TierMemory.reset()
        defer { TierMemory.reset() }
        let trial = try Trial()
        defer { trial.brain.shutdown() }
        try await trial.prepare(instruction, evidence: .spaced)
        TierMemory.markUnsupported(TierMemory.key(host: "api.openai.com", model: LiveOptions().model))
        XCTAssertTrue(trial.accept(instruction))
        let miss = await waitUntil { trial.diagnostics.last?.stage == .miss }
        XCTAssertTrue(miss)
        XCTAssertEqual(trial.diagnostics.last?.miss, .serviceTier)
        let posted = await waitUntil { trial.sink.actions.count == 1 }
        XCTAssertTrue(posted)
        XCTAssertEqual(trial.sink.actions.first, .key(try XCTUnwrap(KeyChord("cmd+l"))))
    }

    func testPreopenedConnectionCarriesNoContentAndIsConsumedOnce() async throws {
        let trial = try Trial(prewarm: true)
        defer { trial.brain.shutdown() }
        let opened = await waitUntil { trial.transport.openings == 1 }
        XCTAssertTrue(opened)
        XCTAssertEqual(trial.transport.sends, 0)
        try await trial.prepare(instruction, evidence: .spaced)
        XCTAssertEqual(trial.transport.firstChannelSends, 1)
        XCTAssertEqual(trial.transport.sends, 1)
    }

    @MainActor private final class Trial {
        let frames = FakeFrames(makeFrame(id: 1))
        let desktop = FakeDesktop()
        let sink = Sink()
        let events = Collector()
        let transport: Transport
        var marks: [PlanPreparationEvent] { markSource.events }
        var diagnostics: [PlanPreparationDiagnostic] { markSource.diagnostics }
        var sendTimes: [ContinuousClock.Instant] { markSource.sendTimes }
        let brain: LiveBrain
        let session: IncrementalSession

        init(reply: Transport.Reply = .complete("key cmd+t"), recording: RecordingSwitch? = nil, prewarm: Bool = false,
             useHTTP: Bool = false, allowed: @escaping @Sendable () -> Bool = { true },
             reader: @escaping LiveReader = { _, _, first, line in
                 first()
                 line("key cmd+l")
                 line("done")
             }) throws {
            let transport = Transport(reply: reply)
            self.transport = transport
            let ordinary = Transport(reply: .complete("key cmd+l"))
            brain = LiveBrain(options: LiveOptions(), key: "", frames: frames, desktop: desktop, sink: sink, log: nil,
                              onEvent: events.add, reader: reader, connect: {
                                  if useHTTP { throw URLError(.cannotConnectToHost) }
                                  return ordinary.channel()
                              },
                              recorder: recording.map { SessionRecorder(toggle: $0, trace: nil) })
            let marks = Marks()
            brain.enablePlanPreparation(connect: { transport.channel() }, prewarm: prewarm, observe: {
                marks.events.append($0)
                if $0 == .sending { marks.sendTimes.append(.now) }
            }, diagnose: { marks.diagnostics.append($0) })
            brain.start()
            session = try XCTUnwrap(brain.beginIncremental(from: brain.gate.ticket))
            brain.armPlanPreparation(session: session, allowed: allowed)
            self.markSource = marks
        }

        private let markSource: Marks
        private final class Marks {
            var events: [PlanPreparationEvent] = []
            var diagnostics: [PlanPreparationDiagnostic] = []
            var sendTimes: [ContinuousClock.Instant] = []
        }

        func offer(_ text: String, evidence: ContinuousVoiceInput.PreparationCandidate.Evidence = .words,
                   unpunctuatedEnd: Int? = nil, offset: Int = 0) {
            brain.offerPlanPreparation(.init(text: text, startOffset: offset, endOffset: offset + text.utf8.count,
                                             evidence: evidence, unpunctuatedEndOffset: unpunctuatedEnd), session: session)
        }

        func prepare(_ text: String, finished: Int = 1,
                     evidence: ContinuousVoiceInput.PreparationCandidate.Evidence = .words) async throws {
            offer(text, evidence: evidence)
            let done = await waitUntil { self.markSource.events.filter { $0 == .finished }.count == finished }
            XCTAssertTrue(done)
        }

        func accept(_ text: String, offset: Int = 0) -> Bool {
            brain.receiveIncremental(.append(text), session: session, offsets: offset..<(offset + text.utf8.count))
        }
    }

    private final class Sink: PreparedInputSink, @unchecked Sendable {
        let recorded = RecordingSink()
        var listening = true
        var actions: [InputAction] { recorded.actions }
        func checkListening() throws { if !listening { throw Rejection.listeningLost } }
        func prepare(_ action: InputAction) throws -> @Sendable () throws -> Void {
            try checkListening()
            return { [recorded] in try recorded.perform(action) }
        }
        func perform(_ action: InputAction) throws { try prepare(action)() }
    }

    private final class Transport: @unchecked Sendable {
        enum Reply { case complete(String), delayed(Duration), held, heldIgnoringCancellation, truncated }
        let reply: Reply
        private let lock = NSLock()
        private var channels: [Channel] = []
        private var sent = 0, closed = 0
        var sends: Int { lock.withLock { sent } }
        var closes: Int { lock.withLock { closed } }
        var openings: Int { lock.withLock { channels.count } }
        var firstChannelSends: Int { lock.withLock { channels.first?.sent ?? 0 } }
        init(reply: Reply) { self.reply = reply }
        func channel() -> Channel {
            let channel = Channel(owner: self)
            lock.withLock { channels.append(channel) }
            return channel
        }
        func finishHeld() {
            for channel in lock.withLock({ channels }) { channel.complete("key cmd+t") }
        }
        func finishFirst() { lock.withLock { channels.first }?.complete("key cmd+t") }

        final class Channel: ResponsesChannel, @unchecked Sendable {
            private let owner: Transport
            private let pipe = AsyncThrowingStream<String, Error>.makeStream()
            private var iterator: AsyncThrowingStream<String, Error>.Iterator
            private let lock = NSLock()
            private var didClose = false
            private var released = false
            private var receiver: CheckedContinuation<Void, Never>?
            fileprivate var sent = 0
            init(owner: Transport) {
                self.owner = owner
                iterator = pipe.stream.makeAsyncIterator()
            }
            func opened() async throws {}
            func send(_ text: String) async throws {
                owner.lock.withLock { owner.sent += 1; sent += 1 }
                if case .complete(let line) = owner.reply { complete(line) }
                if case .delayed(let delay) = owner.reply {
                    Task { [weak self] in
                        do { try await Task.sleep(for: delay) } catch { return }
                        self?.complete("key cmd+t")
                    }
                }
                if case .truncated = owner.reply {
                    pipe.continuation.yield(#"{"type":"response.output_text.delta","stream_id":"lane-1","item_id":"fixture","content_index":0,"delta":"key cmd+t\n"}"#)
                    pipe.continuation.finish()
                }
            }
            func complete(_ line: String) {
                pipe.continuation.yield(#"{"type":"response.output_text.delta","stream_id":"lane-1","item_id":"fixture","content_index":0,"delta":"\#(line)\ndone\n"}"#)
                pipe.continuation.yield(#"{"type":"response.completed","stream_id":"lane-1","response":{"id":"fixture","status":"completed"}}"#)
                pipe.continuation.finish()
                let waiting = lock.withLock {
                    released = true
                    let waiting = receiver
                    receiver = nil
                    return waiting
                }
                waiting?.resume()
            }
            func receive() async throws -> String {
                if case .heldIgnoringCancellation = owner.reply {
                    // Deliberately keep this receive suspended through task cancellation and close().
                    await withCheckedContinuation { continuation in
                        let resume = lock.withLock {
                            if released { return true }
                            receiver = continuation
                            return false
                        }
                        if resume { continuation.resume() }
                    }
                }
                guard let text = try await iterator.next() else { throw ProviderError.streamEnded }
                return text
            }
            func close() {
                let first = lock.withLock {
                    guard !didClose else { return false }
                    didClose = true
                    return true
                }
                if first { owner.lock.withLock { owner.closed += 1 } }
                if case .heldIgnoringCancellation = owner.reply { return }
                pipe.continuation.finish(throwing: ProviderError.streamEnded)
            }
        }
    }
}
