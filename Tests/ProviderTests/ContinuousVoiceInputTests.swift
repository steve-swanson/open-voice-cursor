import Foundation
import XCTest
@testable import Providers

@MainActor
final class ContinuousVoiceInputTests: XCTestCase {
    private let started = #"{"type":"session.started"}"#
    private let closed = #"{"type":"session.closed","reason":"close_requested"}"#

    func testConsumesFiveInstructionsDuringOneOpenAudioStreamInBothModes() async throws {
        for decisions in [false, true] {
            let trial = Trial(decisions: decisions)
            await start(trial)
            let startup = try packet(XCTUnwrap(trial.socket.sent.first))
            let session = try XCTUnwrap(startup["session"] as? [String: Any])
            XCTAssertEqual(session["model"] as? String, "gpt-live-1.2")
            XCTAssertEqual(session["store"] as? Bool, false)
            XCTAssertEqual(session["speech_eagerness"] as? String, "low")
            XCTAssertTrue((session["instructions"] as? String)?.contains("processes the input transcript directly") ?? false)
            XCTAssertEqual((session["delegation"] as? [String: String])?["type"], "client")
            XCTAssertEqual(session["triggers"] != nil, decisions)
            XCTAssertNotNil(startup["event_id"] as? String)
            let audio = try XCTUnwrap(session["audio"] as? [String: Any])
            XCTAssertEqual((audio["format"] as? [String: Any])?["rate"] as? Int, 24_000)
            XCTAssertEqual(audio.keys.sorted(), ["format"])
            if decisions {
                let triggers = try XCTUnwrap(session["triggers"] as? [[String: Any]])
                XCTAssertEqual(triggers.count, 1)
                XCTAssertEqual(triggers.first?["event_type"] as? String, "session.input_transcript.delta")
            }

            let instructions = ["Fixture α,", " and fixture β.", " Fixture γ.", " Fixture δ.", " Fixture ε."]
            trial.audio.feed(Data([0, 127]))
            trial.socket.push(delta(1, "Fixture"))
            await answer(trial, 1, pending: "Fixture", kind: .wait)
            trial.socket.push(delta(2, " α,"))
            await waitUntil { await trial.classifier.inputs.count == 2 }
            trial.socket.push(delta(3, instructions[1]))
            trial.socket.push(delta(3, instructions[1]))
            await waitUntil { trial.deltaOffsets.count == 3 }
            // A snapshot-edge guess is stale when more speech arrives before the result.
            await trial.classifier.answer(.init(kind: .append, prefix: instructions[0]))
            await answer(trial, 3, pending: instructions[0] + instructions[1], kind: .append, prefix: instructions[0])
            await answer(trial, 4, pending: instructions[1], kind: .append, prefix: instructions[1])
            await waitUntil { trial.instructions.map(\.text) == Array(instructions.prefix(2)) }
            XCTAssertFalse(trial.socket.closed)
            XCTAssertEqual(trial.audio.stops, 0)

            // One delta contains three more independent units. The retained suffix is checked each time.
            trial.socket.push(delta(4, instructions[2...].joined()))
            for index in 2..<5 {
                await answer(trial, index + 3, pending: instructions[index...].joined(),
                             kind: .append, prefix: instructions[index])
            }
            await waitUntil { trial.instructions.count == 5 }
            let received = trial.instructions
            XCTAssertEqual(received.map(\.text), instructions)
            var offset = 0
            for (instruction, original) in zip(received, instructions) {
                XCTAssertEqual(instruction.startOffset, offset)
                offset += original.utf8.count
                XCTAssertEqual(instruction.endOffset, offset)
            }
            XCTAssertEqual(trial.deltaOffsets.last, offset)
            XCTAssertEqual(trial.commits, received.map(\.endOffset))
            XCTAssertTrue(trial.outcomes.contains(.stale))
            XCTAssertTrue(trial.events.all.contains { if case .level(let value) = $0 { return value > 0 }; return false })
            let analyzed = await trial.classifier.inputs
            XCTAssertEqual(analyzed.last?.recentContext, instructions.dropLast().joined())
            XCTAssertFalse(trial.socket.sent.joined().contains("Fixture"))
            XCTAssertEqual(trial.socket.sentTypes, ["session.start", "session.input_audio.append"])
            await finish(trial)
        }
    }

    func testDecisionsRequiresKnownUncheckedSourceAndNeverCommitsDirectly() async {
        let timing = ContinuousVoiceInput.Timing(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(400),
                                                 decisionDelay: .zero)
        let trial = Trial(decisions: true, timing: timing)
        await start(trial)
        trial.socket.push(decision("unknown", source: 3))
        trial.socket.push(delta(1, "Fixture"))
        trial.socket.push(delta(2, " conditional"))
        trial.socket.push(decision("other", source: 2, sourceType: "session.output_transcript.delta"))
        trial.socket.push(decision("bad", source: 2, choice: "maybe"))
        trial.socket.push(#"{"type":"decision.event","event_id":"malformed","event":{"type":1}}"#)
        trial.socket.push(decision("false", source: 2, choice: "no"))
        try? await Task.sleep(for: .milliseconds(70))
        let classifiedEarly = await trial.classifier.inputs.count
        XCTAssertEqual(classifiedEarly, 0)
        await answer(trial, 1, pending: "Fixture conditional", kind: .wait)
        trial.socket.push(delta(3, " extra"))
        trial.socket.push(delta(4, " words"))
        // The correlated result arrived after a newer delta. Both now need checking.
        trial.socket.push(decision("true", source: 3))
        await waitUntil(0.3) { await trial.classifier.inputs.count == 2 }
        XCTAssertTrue(trial.instructions.isEmpty)
        await trial.classifier.answer(.init(kind: .wait, prefix: ""))
        await waitUntil { trial.outcomes.count == 2 }

        // An old duplicate and an absent hint cannot strand the last words.
        trial.socket.push(delta(5, " tail"))
        trial.socket.push(decision("true", source: 3))
        await answer(trial, 3, pending: "Fixture conditional extra words tail", kind: .ignore,
                     prefix: "Fixture conditional extra words tail")
        await waitUntil { trial.outcomes.last == .ignore }
        XCTAssertTrue(trial.instructions.isEmpty)
        await finish(trial)
    }

    func testRetainsNegationAndIncompleteSpeechAndDeliversCorrectionAndCancelInOrder() async {
        let trial = Trial()
        await start(trial)
        let ignored = "Negated fixture."
        trial.socket.push(delta(1, ignored + " Incomplete"))
        await answer(trial, 1, pending: ignored + " Incomplete", kind: .ignore, prefix: ignored)
        await answer(trial, 2, pending: " Incomplete", kind: .wait)
        XCTAssertTrue(trial.instructions.isEmpty)

        let append = " Incomplete fixture resolved."
        let correction = " Revised fixture."
        let cancel = " Withdraw fixture."
        let remainder = " Unfinished"
        trial.socket.push(delta(2, " fixture resolved." + correction + cancel + remainder))
        await answer(trial, 3, pending: append + correction + cancel + remainder, kind: .append, prefix: append)
        await answer(trial, 4, pending: correction + cancel + remainder, kind: .correction, prefix: correction)
        await answer(trial, 5, pending: cancel + remainder, kind: .cancel, prefix: cancel)
        await answer(trial, 6, pending: remainder, kind: .wait)
        await waitUntil { trial.outcomes.last == .wait && trial.outcomes.count == 6 }
        XCTAssertEqual(trial.instructions.map(\.text), [append, correction, cancel])
        XCTAssertEqual(trial.outcomes, [.ignore, .wait, .append, .correction, .cancel, .wait])
        await finish(trial)
    }

    func testQuietRecheckRunsOnceAndRecoversAbandonedPrefixBeforeFreshSpeech() async {
        let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                        quietPeriod: .milliseconds(120)))
        await start(trial)
        let fragment = "Move the window to the"
        let fresh = " Open Safari."
        trial.socket.push(delta(1, fragment))
        await answer(trial, 1, pending: fragment, kind: .wait)
        await answer(trial, 2, pending: fragment, kind: .append, prefix: fragment)
        let quiet = await trial.classifier.inputs.last
        XCTAssertEqual(quiet?.quietRecheck, true)
        XCTAssertEqual(quiet?.pauseOffsets, [fragment.utf8.count])
        await waitUntil { trial.outcomes == [.wait, .wait] }
        try? await Task.sleep(for: .milliseconds(260))
        let checksDuringSilence = await trial.classifier.inputs.count
        XCTAssertEqual(checksDuringSilence, 2)
        XCTAssertTrue(trial.instructions.isEmpty)

        trial.socket.push(delta(2, fresh))
        await answer(trial, 3, pending: fragment + fresh, kind: .ignore, prefix: fragment)
        let resumed = await trial.classifier.inputs.last
        XCTAssertEqual(resumed?.quietRecheck, false)
        XCTAssertEqual(resumed?.pauseOffsets, [fragment.utf8.count])
        await answer(trial, 4, pending: fresh, kind: .append, prefix: fresh)
        await waitUntil { trial.instructions.map(\.text) == [fresh] }
        XCTAssertEqual(trial.instructions.first?.startOffset, fragment.utf8.count)
        XCTAssertEqual(trial.outcomes, [.wait, .wait, .ignore, .append])
        trial.socket.push(delta(2, fresh))
        try? await Task.sleep(for: .milliseconds(150))
        let checksAfterReplay = await trial.classifier.inputs.count
        XCTAssertEqual(checksAfterReplay, 4)
        XCTAssertEqual(trial.instructions.map(\.text), [fresh])
        await finish(trial)
    }

    func testQuietRecheckCanSeparateAFreshCommandAlreadyBuffered() async {
        let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                        quietPeriod: .milliseconds(120)))
        await start(trial)
        let abandoned = "Move the window to the."
        let fresh = " Open Safari."
        trial.socket.push(delta(1, abandoned + fresh))
        await answer(trial, 1, pending: abandoned + fresh, kind: .wait)
        await answer(trial, 2, pending: abandoned + fresh, kind: .ignore, prefix: abandoned)
        XCTAssertTrue(trial.instructions.isEmpty)
        await answer(trial, 3, pending: fresh, kind: .append, prefix: fresh)
        await waitUntil { trial.instructions.map(\.text) == [fresh] }
        let checks = await trial.classifier.inputs
        XCTAssertEqual(checks.map(\.quietRecheck), [false, true, false])
        XCTAssertEqual(checks.last?.pauseOffsets, [fresh.utf8.count])
        await finish(trial)
    }

    func testQuietRecheckKeepsUnfinishedArgumentAndFencesItsLateResultAfterAbort() async {
        let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                        quietPeriod: .milliseconds(120)))
        await start(trial)
        let fragment = "Move the window to the"
        let complete = fragment + " right"
        trial.socket.push(delta(1, fragment))
        await answer(trial, 1, pending: fragment, kind: .wait)
        // Even a mistaken whole-span ignore during quiet must retain a lone unfinished instruction.
        await answer(trial, 2, pending: fragment, kind: .ignore, prefix: fragment)
        await waitUntil { trial.outcomes == [.wait, .wait] }
        trial.socket.push(delta(2, " right"))
        await answer(trial, 3, pending: complete, kind: .append, prefix: complete)
        await waitUntil { trial.instructions.map(\.text) == [complete] }

        let unresolved = " Enter the words"
        trial.socket.push(delta(3, unresolved))
        await answer(trial, 4, pending: unresolved, kind: .wait)
        await waitUntil { await trial.classifier.inputs.count == 5 }
        let checkBeforeAbort = await trial.classifier.inputs.last
        XCTAssertEqual(checkBeforeAbort?.quietRecheck, true)
        trial.input.abort()
        let atAbort = trial.events.all.count
        await trial.classifier.answer(.init(kind: .append, prefix: unresolved))
        await finish(trial)
        XCTAssertEqual(trial.events.all.count, atAbort)
        XCTAssertEqual(trial.instructions.map(\.text), [complete])
    }

    func testAbortFencesLateResultsAndWaitsForCloseAfterStoppingAudio() async throws {
        let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                        shutdownTimeout: .seconds(1)))
        await start(trial)
        trial.socket.push(delta(1, "Fixture candidate."))
        await waitUntil { await trial.classifier.inputs.count == 1 }
        trial.input.abort()
        let atAbort = trial.events.all.count
        trial.socket.push(delta(2, "Fixture after abort."))
        await trial.classifier.answer(.init(kind: .append, prefix: "Fixture candidate."))
        await waitUntil { trial.socket.sentTypes.last == "session.close" }
        XCTAssertEqual(trial.audio.stops, 1)
        XCTAssertFalse(trial.socket.closed)
        let close = try packet(XCTUnwrap(trial.socket.sent.last))
        let id = try XCTUnwrap(close["event_id"] as? String)
        trial.socket.push(#"{"type":"session.closed","reason":"close_requested","client_event_id":"\#(id)"}"#)
        await trial.input.teardown()
        XCTAssertTrue(trial.socket.closed)
        XCTAssertEqual(trial.events.all.count, atAbort)
        XCTAssertTrue(trial.instructions.isEmpty)
    }

    func testRejectsNonverbatimProposalAndReportsBoundedClassifierFailure() async {
        let trial = Trial()
        await start(trial)
        trial.socket.push(delta(1, "Fixture Café"))
        // Canonically equivalent Swift strings have different source bytes.
        await answer(trial, 1, pending: "Fixture Café", kind: .append, prefix: "Fixture Cafe\u{301}")
        await answer(trial, 2, pending: "Fixture Café", kind: .append, prefix: "Invented fixture")
        await waitUntil { trial.failures == [.classifierUnavailable] }
        XCTAssertEqual(trial.outcomes, [.invalid, .invalid])
        XCTAssertTrue(trial.instructions.isEmpty)
        await finish(trial)
    }

    func testClassifierWatchdogFencesHungModelAndOverflowFailsClosed() async {
        let timed = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(10),
                                        classificationTimeout: .milliseconds(90)))
        await start(timed)
        timed.socket.push(delta(1, "Fixture"))
        await waitUntil { timed.failures == [.classifierUnavailable] }
        await timed.classifier.answer(.init(kind: .append, prefix: "Fixture"))
        XCTAssertEqual(timed.outcomes, [.failed])
        XCTAssertTrue(timed.instructions.isEmpty)
        await finish(timed)

        let large = Trial()
        await start(large)
        large.socket.push(delta(1, String(repeating: "x", count: 16_385)))
        await waitUntil { large.failures == [.transcriptLimit] }
        let oversizedChecks = await large.classifier.inputs.count
        XCTAssertEqual(oversizedChecks, 0)
        await finish(large)
    }

    func testCorrelatedReadinessAndMissingTranscriptIDFailClosed() async throws {
        let trial = Trial()
        trial.input.start()
        await waitUntil { trial.socket.sentTypes == ["session.start"] }
        let start = try packet(XCTUnwrap(trial.socket.sent.first))
        let id = try XCTUnwrap(start["event_id"] as? String)
        trial.socket.push(#"{"type":"session.started","client_event_id":"unrelated"}"#)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(trial.audio.starts, 0)
        trial.socket.push(#"{"type":"session.started","client_event_id":"\#(id)"}"#)
        await waitUntil { trial.audio.starts == 1 }
        trial.socket.push(#"{"type":"session.output_audio.delta","delta":"AAA="}"#)
        trial.socket.push(#"{"type":"session.delegation.created","delta":"Fixture metadata"}"#)
        trial.socket.push(#"{"type":"session.input_transcript.delta","delta":"Fixture missing ID"}"#)
        await waitUntil { trial.failures == [.invalidTranscript] }
        await trial.input.teardown()
        XCTAssertTrue(trial.socket.closed)
        XCTAssertEqual(trial.audio.stops, 1)
        XCTAssertEqual(trial.socket.sentTypes, ["session.start"])
        let checks = await trial.classifier.inputs.count
        XCTAssertEqual(checks, 0)
    }

    func testRejectsReplayBeyondBoundedReceiptWindow() async {
        let trial = Trial(timing: .init(fallbackDelay: .seconds(4)))
        await start(trial)
        for id in 1...513 { trial.socket.push(delta(id, " ")) }
        // Distinct IDs can share an approximate timestamp, even after the receipt window has rolled over.
        trial.socket.push(delta(514, " ", start: 51_300))
        await waitUntil { trial.deltaOffsets.count == 514 }
        trial.socket.push(delta(1, "Fixture replay"))
        await waitUntil { trial.failures == [.invalidTranscript] }
        await trial.input.teardown()
        XCTAssertTrue(trial.instructions.isEmpty)
    }

    func testListensPastTheLegacyTrialDeadline() async throws {
        let trial = Trial()
        await start(trial)
        try await Task.sleep(for: .milliseconds(18_100))
        XCTAssertFalse(trial.socket.closed)
        XCTAssertEqual(trial.audio.stops, 0)
        trial.socket.push(delta(1, "Fixture after eighteen seconds."))
        await answer(trial, 1, pending: "Fixture after eighteen seconds.", kind: .append,
                     prefix: "Fixture after eighteen seconds.")
        await waitUntil { trial.instructions.count == 1 }
        await finish(trial)
    }

    private func start(_ trial: Trial) async {
        trial.input.start()
        trial.socket.push(started)
        await waitUntil { trial.events.all.contains { if case .ready = $0 { return true }; return false } }
    }

    private func finish(_ trial: Trial) async {
        trial.input.abort()
        await waitUntil { trial.socket.sentTypes.last == "session.close" }
        trial.socket.push(closed)
        await trial.input.teardown()
        XCTAssertTrue(trial.socket.closed)
    }

    private func answer(_ trial: Trial, _ count: Int, pending: String,
                        kind: VoiceBoundaryProposal.Kind, prefix: String = "",
                        file: StaticString = #filePath, line: UInt = #line) async {
        await waitUntil(file: file, line: line) { await trial.classifier.inputs.count == count }
        let input = await trial.classifier.inputs.last
        XCTAssertEqual(input?.pending, pending, file: file, line: line)
        await trial.classifier.answer(.init(kind: kind, prefix: prefix))
    }

    private func packet(_ raw: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
    }

    private func delta(_ id: Int, _ text: String, start: Int? = nil) -> String {
        let start = start ?? id * 100
        return TranscriptionProtocol.json(["type": "session.input_transcript.delta", "event_id": "delta-\(id)",
                                           "start_ms": start, "end_ms": start + 99, "delta": text])
    }

    private func decision(_ id: String, source: Int, sourceType: String = "session.input_transcript.delta",
                          choice: String = "yes") -> String {
        """
        {"type":"decision.event","event_id":"\(id)","delegation_id":null,"trigger_id":"firing-\(id)",
         "source_event_type":"\(sourceType)","source_event_id":"delta-\(source)",
         "event":{"type":"decision.completed","decision":{"answers":[
            {"type":"choice","name":"check_instruction_boundary","choice":"\(choice)"}]}}}
        """
    }
}

@MainActor
private final class Trial {
    let socket = FakeSocket()
    let audio = FakeAudio()
    let classifier = HeldClassifier()
    let events = Recorder<ContinuousVoiceInput.Event>()
    let input: ContinuousVoiceInput

    init(decisions: Bool = false, timing: ContinuousVoiceInput.Timing =
         .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15))) {
        input = ContinuousVoiceInput(audio: audio, socket: socket, classifier: classifier, decisions: decisions,
                                     timing: timing, observe: { [events] in events.add($0) })
    }

    var instructions: [ContinuousVoiceInput.Instruction] {
        events.all.compactMap {
            switch $0 {
            case .append(let value), .correction(let value), .cancel(let value): value
            default: nil
            }
        }
    }

    var deltaOffsets: [Int] {
        events.all.compactMap { if case .metric(.delta(let end, _, _)) = $0 { return end }; return nil }
    }

    var outcomes: [ContinuousVoiceInput.BoundaryOutcome] {
        events.all.compactMap { if case .metric(.boundaryResult(_, let outcome, _)) = $0 { return outcome }; return nil }
    }

    var commits: [Int] {
        events.all.compactMap { if case .metric(.committed(let end, _)) = $0 { return end }; return nil }
    }

    var failures: [ContinuousVoiceInput.Failure] {
        events.all.compactMap { if case .failed(let failure) = $0 { return failure }; return nil }
    }
}

private actor HeldClassifier: VoiceBoundaryClassifier {
    private(set) var inputs: [VoiceBoundaryInput] = []
    private var pending: CheckedContinuation<VoiceBoundaryProposal, Never>?

    func classify(_ input: VoiceBoundaryInput) async -> VoiceBoundaryProposal {
        inputs.append(input)
        return await withCheckedContinuation {
            XCTAssertNil(pending, "Only one boundary check may be in flight")
            pending = $0
        }
    }

    func answer(_ proposal: VoiceBoundaryProposal) {
        let continuation = pending
        pending = nil
        continuation?.resume(returning: proposal)
    }
}
