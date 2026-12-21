import Foundation
import XCTest
@testable import Providers

@MainActor
final class ContinuousVoiceInputTests: XCTestCase {
    private let started = #"{"type":"session.started"}"#
    private let closed = #"{"type":"session.closed","reason":"close_requested"}"#

    func testMinimalDelayRechecksADeferredPayloadOnceAfterReconciledItemEnd() async throws {
        for itemEndsFirst in [true, false] {
            let trial = Trial(minimalDelay: true)
            let phrase = "Type return the library books"
            await startMinimal(trial)
            trial.socket.push(minimalDelta(1, phrase))
            await waitUntil { await trial.classifier.inputs.count == 1 }
            let strict = await trial.classifier.inputs.first
            XCTAssertEqual(strict?.allowsDetachedCommaAppend, true)
            if itemEndsFirst {
                await finishMinimalItem(trial, text: phrase)
                await waitUntil { trial.socket.awaitingMessage }
                XCTAssertEqual(trial.requestTimes.count, 1, "The result of the in-flight strict check still matters")
            }
            await trial.classifier.answer(.init(kind: .wait, prefix: ""), request: 1)
            await waitUntil { trial.outcomes == [.wait] }
            if !itemEndsFirst {
                XCTAssertEqual(trial.requestTimes.count, 1)
                await finishMinimalItem(trial, text: phrase)
            }
            await waitUntil { await trial.classifier.inputs.count == 2 }
            let ordinary = await trial.classifier.inputs.last
            XCTAssertEqual(ordinary?.pending, phrase)
            XCTAssertNil(ordinary?.allowsDetachedCommaAppend)
            XCTAssertEqual(ordinary?.quietRecheck, false)
            XCTAssertTrue(trial.instructions.isEmpty)
            trial.socket.push(minimalFinal(phrase, event: "duplicate-final"))
            await waitUntil { trial.socket.awaitingMessage }
            await trial.classifier.answer(.init(kind: .append, prefix: phrase), request: 2)
            await waitUntil { trial.instructions.map(\.text) == [phrase] }
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(trial.requestTimes.count, 2)
            XCTAssertEqual(trial.instructions.map(\.text), [phrase])
            await trial.input.teardown()
        }
    }

    func testMinimalDelayVerifiedItemEndCanUseTheInFlightStrictApprovalWithoutRecheck() async throws {
        let trial = Trial(minimalDelay: true)
        await startMinimal(trial)
        let phrase = "Hide all guides"
        trial.socket.push(minimalDelta(1, phrase))
        await waitUntil { await trial.classifier.inputs.count == 1 }
        await finishMinimalItem(trial, text: phrase)
        await waitUntil { trial.socket.awaitingMessage }
        XCTAssertEqual(trial.requestTimes.count, 1)
        XCTAssertTrue(trial.instructions.isEmpty)
        await trial.classifier.answer(.init(kind: .appendBeforeComma, prefix: phrase), request: 1)
        await waitUntil { trial.instructions.map(\.text) == [phrase] }
        trial.socket.push(minimalFinal(phrase, event: "duplicate-final"))
        await waitUntil { trial.socket.awaitingMessage }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(trial.requestTimes.count, 1)
        XCTAssertEqual(trial.instructions.map(\.text), [phrase])
        await trial.input.teardown()
    }

    func testMinimalDelayStopFencesTheOrdinaryRecheckAfterItemEnd() async {
        let trial = Trial(minimalDelay: true)
        await startMinimal(trial)
        let phrase = "Type notes about the garden"
        trial.socket.push(minimalDelta(1, phrase))
        await answer(trial, 1, pending: phrase, kind: .wait)
        await waitUntil { trial.outcomes == [.wait] }
        await finishMinimalItem(trial, text: phrase)
        await waitUntil { await trial.classifier.inputs.count == 2 }
        trial.input.abort()
        await trial.classifier.answer(.init(kind: .append, prefix: phrase), request: 2)
        await trial.input.teardown()
        XCTAssertTrue(trial.instructions.isEmpty)
        XCTAssertEqual(trial.requestTimes.count, 2)
    }

    func testMinimalDelayItemEndDoesNotReopenACurrentClosedIgnore() async throws {
        let trial = Trial(minimalDelay: true)
        await startMinimal(trial)
        let phrase = "The gallery closes at noon"
        trial.socket.push(minimalDelta(1, phrase))
        await answer(trial, 1, pending: phrase, kind: .ignore, prefix: phrase)
        await waitUntil { trial.outcomes == [.ignore] }
        await finishMinimalItem(trial, text: phrase)
        await waitUntil { trial.socket.awaitingMessage }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(trial.requestTimes.count, 1)
        XCTAssertTrue(trial.instructions.isEmpty)
        await trial.input.teardown()
    }

    func testMinimalDelayDetachedCommaReleasesOnlyTheAlreadyApprovedExactAppend() async {
        let trial = Trial(minimalDelay: true)
        let candidates = Recorder<ContinuousVoiceInput.PreparationCandidate>()
        trial.input.onPreparationCandidate = { if let candidate = $0 { candidates.add(candidate) } }
        await startMinimal(trial)
        let first = "Hide the drawing guides"
        let second = ", then enlarge the canvas."
        trial.socket.push(minimalDelta(1, first))
        await answer(trial, 1, pending: first, kind: .appendBeforeComma, prefix: first)
        await waitUntil { trial.outcomes == [.held] }
        XCTAssertTrue(trial.instructions.isEmpty)
        let allowsDetachedComma = await trial.classifier.inputs.first?.allowsDetachedCommaAppend
        XCTAssertEqual(allowsDetachedComma, true)

        trial.socket.push(minimalDelta(2, ","))
        await waitUntil { trial.instructions.map(\.text) == [first] }
        XCTAssertEqual(trial.requestTimes.count, 1, "The comma releases the existing approval without another check")
        XCTAssertEqual(candidates.all.map(\.text), [first], "The comma must not replace the exact preparation snapshot")
        XCTAssertEqual(trial.instructions.map(\.endOffset), [first.utf8.count])

        trial.socket.push(minimalDelta(3, String(second.dropFirst())))
        await answer(trial, 2, pending: second, kind: .append, prefix: second)
        await waitUntil { trial.instructions.map(\.text) == [first, second] }
        XCTAssertEqual(trial.instructions.map(\.startOffset), [0, first.utf8.count])
        XCTAssertEqual(trial.instructions.map(\.endOffset), [first.utf8.count, (first + second).utf8.count])
        await trial.input.teardown()
    }

    func testMinimalDelayDetachedCommaRetainsTheLeadingSeparatorForASecondIndependentAppend() async {
        let trial = Trial(minimalDelay: true)
        await startMinimal(trial)
        let first = "Toggle the grid"
        let second = ", fit the drawing to the viewport"
        trial.socket.push(minimalDelta(1, first))
        await answer(trial, 1, pending: first, kind: .appendBeforeComma, prefix: first)
        await waitUntil { trial.outcomes == [.held] }
        trial.socket.push(minimalDelta(2, ","))
        await waitUntil { trial.instructions.map(\.text) == [first] }

        trial.socket.push(minimalDelta(3, String(second.dropFirst())))
        await answer(trial, 2, pending: second, kind: .appendBeforeComma, prefix: second)
        await waitUntil { trial.outcomes == [.held, .held] }
        XCTAssertEqual(trial.instructions.map(\.text), [first])
        let secondIsEligible = await trial.classifier.inputs.last?.allowsDetachedCommaAppend
        XCTAssertEqual(secondIsEligible, true)

        trial.socket.push(minimalDelta(4, ","))
        await waitUntil { trial.instructions.map(\.text) == [first, second] }
        XCTAssertEqual(trial.requestTimes.count, 2)
        XCTAssertEqual(trial.instructions.map(\.startOffset), [0, first.utf8.count])
        XCTAssertEqual(trial.instructions.map(\.endOffset), [first.utf8.count, (first + second).utf8.count])
        await trial.input.teardown()
    }

    func testMinimalDelayDetachedCommaDoesNotUpgradeANegativeJudgment() async {
        for phrase in ["Don't duplicate that layer", "Imagine rotating the canvas", "Read the margin if"] {
            let trial = Trial(minimalDelay: true)
            await startMinimal(trial)
            trial.socket.push(minimalDelta(1, phrase))
            await answer(trial, 1, pending: phrase, kind: .wait)
            await waitUntil { trial.outcomes == [.wait] }
            trial.socket.push(minimalDelta(2, ","))
            await answer(trial, 2, pending: phrase + ",", kind: .wait)
            await waitUntil { trial.outcomes == [.wait, .wait] }
            XCTAssertTrue(trial.instructions.isEmpty)
            await trial.input.teardown()
        }
    }

    func testMinimalDelayRejectsDetachedCommaShortcutWithoutExactBoundaryEvidence() async {
        let phrase = "Hide the drawing guides"
        for (text, approval, suffix) in [
            (phrase, VoiceBoundaryProposal.Kind.append, ","),
            (phrase, .correction, ","),
            (phrase, .appendBeforeComma, "."),
            (phrase, .appendBeforeComma, ", unless the grid is locked"),
            (phrase, .appendBeforeComma, "s"),
            (phrase, .appendBeforeComma, "\u{301}"),
            (phrase, .appendBeforeComma, "，"),
            ("Set the canvas width to 120", .appendBeforeComma, ","),
        ] {
            let trial = Trial(minimalDelay: true)
            await startMinimal(trial)
            trial.socket.push(minimalDelta(1, text))
            await answer(trial, 1, pending: text, kind: approval, prefix: text)
            await waitUntil { trial.outcomes.count == 1 }
            trial.socket.push(minimalDelta(2, suffix))
            await answer(trial, 2, pending: text + suffix, kind: .wait)
            XCTAssertTrue(trial.instructions.isEmpty, "\(approval.rawValue) with \(suffix.debugDescription)")
            await trial.input.teardown()
        }
    }

    func testMinimalDelayCommaDoesNotRescueAStaleOrSupersededApproval() async {
        let text = "Restore the layout"
        for lateReply in [false, true] {
            let trial = Trial(minimalDelay: true)
            await startMinimal(trial)
            trial.socket.push(minimalDelta(1, text))
            await waitUntil { await trial.classifier.inputs.count == 1 }
            if !lateReply {
                await trial.classifier.answer(.init(kind: .appendBeforeComma, prefix: text), request: 1)
                await waitUntil { trial.outcomes == [.held] }
                trial.socket.push(minimalDelta(2, " preview"))
                await answer(trial, 2, pending: text + " preview", kind: .wait)
            }
            trial.socket.push(minimalDelta(lateReply ? 2 : 3, ","))
            await waitUntil { trial.deltaOffsets.last == (text + (lateReply ? "," : " preview,")).utf8.count }
            if lateReply {
                await trial.classifier.answer(.init(kind: .appendBeforeComma, prefix: text), request: 1)
                await waitUntil { trial.outcomes.contains(.stale) }
            }
            let finalCheck = lateReply ? 2 : 3
            await waitUntil { await trial.classifier.inputs.count == finalCheck }
            await trial.classifier.answer(.init(kind: .wait, prefix: ""), request: finalCheck)
            await waitUntil { trial.outcomes.last == .wait }
            XCTAssertTrue(trial.instructions.isEmpty)
            await trial.input.teardown()
        }
    }

    func testMinimalDelayCommaCannotReleaseAnExpiredOrAbortedApproval() async {
        for abort in [true, false] {
            let trial = Trial(minimalDelay: true, timing: .init(minimumInterval: .milliseconds(10),
                                                             fallbackDelay: .milliseconds(15),
                                                             pendingSpeechTimeout: .milliseconds(250)))
            await startMinimal(trial)
            let phrase = "Restore the layout"
            trial.socket.push(minimalDelta(1, phrase))
            await answer(trial, 1, pending: phrase, kind: .appendBeforeComma, prefix: phrase)
            await waitUntil { trial.outcomes == [.held] }
            if abort { trial.input.abort() }
            else { await waitUntil { trial.failures == [.pendingSpeechExpired] } }
            trial.socket.push(minimalDelta(2, ","))
            await trial.input.teardown()
            XCTAssertTrue(trial.instructions.isEmpty)
        }
    }

    func testMinimalDelayHoldsAFastApprovalAcrossAnUnfinishedWord() async {
        let trial = Trial(minimalDelay: true)
        await startMinimal(trial)
        let first = "Select the Sky"
        let complete = first + "dive folder"
        let next = " Rename the selection"
        trial.socket.push(minimalDelta(1, first))
        await answer(trial, 1, pending: first, kind: .append, prefix: first)
        await waitUntil { trial.outcomes == [.held] }
        XCTAssertTrue(trial.instructions.isEmpty)

        trial.socket.push(minimalDelta(2, "dive folder"))
        // Even a newer approval for the prefix must not split the now-visible word.
        await answer(trial, 2, pending: complete, kind: .append, prefix: first)
        await waitUntil { trial.outcomes == [.held, .wait] }
        XCTAssertTrue(trial.instructions.isEmpty)
        trial.socket.push(minimalDelta(3, next))
        await answer(trial, 3, pending: complete + next, kind: .append, prefix: complete)
        await waitUntil { trial.instructions.map(\.text) == [complete] }
        let eligibleSplit = await trial.classifier.inputs[2].allowsDetachedCommaAppend
        XCTAssertEqual(eligibleSplit, true, "A shorter independent append keeps the ordinary split rule")
        await answer(trial, 4, pending: next, kind: .append, prefix: next)
        await waitUntil { trial.outcomes == [.held, .wait, .append, .held] }
        XCTAssertEqual(trial.instructions.count, 1)
        await finishMinimalItem(trial, text: complete + next)
        await waitUntil { trial.instructions.map(\.text) == [complete, next] }
        XCTAssertEqual(trial.instructions.map(\.startOffset), [0, complete.utf8.count])
        await trial.input.teardown()
    }

    func testMinimalDelayWhitespaceReleasesAnAppendAndCorrectionWaitsForTheReconciledItem() async {
        let trial = Trial(minimalDelay: true)
        await startMinimal(trial)
        let append = "Collapse the left sidebar"
        let partial = " Instead show the Mar"
        let correction = partial + "ket folder"
        trial.socket.push(minimalDelta(1, append))
        await answer(trial, 1, pending: append, kind: .append, prefix: append)
        await waitUntil { trial.outcomes == [.held] }
        trial.socket.push(minimalDelta(2, " "))
        await waitUntil { trial.instructions.map(\.text) == [append] }
        trial.socket.push(minimalDelta(3, String(partial.dropFirst())))
        await answer(trial, 2, pending: partial, kind: .correction, prefix: partial)
        await waitUntil { trial.outcomes == [.held, .held] }
        trial.socket.push(minimalDelta(4, "ket folder"))
        await answer(trial, 3, pending: correction, kind: .correction, prefix: correction)
        await waitUntil { trial.outcomes == [.held, .held, .held] }
        XCTAssertEqual(trial.instructions.map(\.text), [append])
        await finishMinimalItem(trial, text: append + correction)
        await waitUntil {
            trial.events.all.contains { if case .correction(let instruction) = $0 { return instruction.text == correction }; return false }
        }
        XCTAssertEqual(trial.instructions.map(\.text), [append, correction])
        await trial.input.teardown()
    }

    func testMinimalDelayDiscardsHeldApprovalWhenTheFinalTranscriptDisagrees() async {
        let trial = Trial(minimalDelay: true)
        await startMinimal(trial)
        let phrase = "Find the archive folder"
        trial.socket.push(minimalDelta(1, phrase))
        await answer(trial, 1, pending: phrase, kind: .append, prefix: phrase)
        await waitUntil { trial.outcomes == [.held] }
        await finishMinimalItem(trial, text: "Find the active folder")
        await waitUntil { trial.failures == [.invalidTranscript] }
        XCTAssertTrue(trial.instructions.isEmpty)
        await trial.input.teardown()
    }

    func testMinimalDelayExpiryCannotAuthorizeAHeldApproval() async {
        let trial = Trial(minimalDelay: true, timing: .init(minimumInterval: .milliseconds(10),
                                                         fallbackDelay: .milliseconds(15),
                                                         pendingSpeechTimeout: .milliseconds(250)))
        await startMinimal(trial)
        let phrase = "Find the archive folder"
        trial.socket.push(minimalDelta(1, phrase))
        await answer(trial, 1, pending: phrase, kind: .append, prefix: phrase)
        await waitUntil { trial.outcomes == [.held] }
        await waitUntil { trial.failures == [.pendingSpeechExpired] }
        trial.socket.push(minimalDelta(2, " "))
        await trial.input.teardown()
        XCTAssertTrue(trial.instructions.isEmpty)
    }

    private func startMinimal(_ trial: Trial) async {
        trial.input.start()
        trial.socket.push(#"{"type":"session.updated","session":{"type":"transcription","audio":{"input":{"format":{"type":"audio/pcm","rate":24000},"transcription":{"model":"gpt-live-transcribe","delay":"minimal"},"turn_detection":null}}}}"#)
        await waitUntil { trial.audio.starts == 1 }
    }

    func testIdleExpiryFencesAnOldCheckAndRequiresSeparatelyConfirmedSpeech() async {
        let trial = Trial(minimalDelay: true, timing: .init(minimumInterval: .milliseconds(10),
                                                           fallbackDelay: .milliseconds(10), quietPeriod: .milliseconds(25),
                                                           pendingSpeechTimeout: .milliseconds(300)))
        trial.input.canRecoverIdleExpiry = { true }
        await startMinimal(trial)
        let fragment = "While the sample"
        let tail = " is open"
        trial.socket.push(minimalDelta(1, fragment))
        await waitUntil { await trial.classifier.inputs.count == 1 }
        await waitUntil { trial.events.all.contains { if case .awaitingSpeechBoundary = $0 { return true }; return false } }
        XCTAssertTrue(trial.failures.isEmpty)
        guard trial.failures.isEmpty else {
            await trial.classifier.answer(.init(kind: .append, prefix: fragment))
            return
        }

        trial.socket.push(minimalDelta(2, tail))
        await finishMinimalItem(trial, text: fragment + tail)
        await waitUntil { trial.events.all.contains { if case .speechBoundaryReconciled(true) = $0 { return true }; return false } }
        trial.socket.push(minimalDelta(3, " never", item: "first"))
        let next = " Select the sample."
        let snapshot = fragment + tail + next
        trial.socket.push(minimalDelta(4, String(next.dropFirst()), item: "second"))
        await waitUntil { await trial.classifier.inputs.count == 2 }
        let scoped = await trial.classifier.inputs.last
        XCTAssertEqual(scoped?.pending, snapshot)
        XCTAssertEqual(scoped?.proposedIgnoreBytes, (fragment + tail).utf8.count)
        XCTAssertTrue(trial.instructions.isEmpty)
        await trial.classifier.answer(.init(kind: .freshAppend, prefix: snapshot), request: 2)
        await waitUntil { await trial.classifier.inputs.count == 3 }
        let unhinted = await trial.classifier.inputs.last
        XCTAssertEqual(unhinted?.pending, snapshot)
        XCTAssertNil(unhinted?.proposedIgnoreBytes)
        await trial.classifier.answer(.init(kind: .ignore, prefix: fragment + tail), request: 3)
        await waitUntil { trial.instructions.count == 1 }
        await trial.classifier.answer(.init(kind: .append, prefix: fragment), request: 1)
        XCTAssertEqual(trial.instructions.map(\.text), [next])
        XCTAssertTrue(trial.failures.isEmpty)
        await trial.input.teardown()
    }

    func testOpenExpiredItemStopsWhenBackgroundNoisePreventsABoundary() async {
        let trial = Trial(minimalDelay: true, timing: .init(minimumInterval: .milliseconds(10),
                                                           fallbackDelay: .milliseconds(10), quietPeriod: .milliseconds(25),
                                                           pendingSpeechTimeout: .milliseconds(200),
                                                           speechBoundaryTimeout: .milliseconds(450)))
        trial.input.canRecoverIdleExpiry = { true }
        await startMinimal(trial)
        trial.audio.feed(pcm(loud: true, seconds: 0.5))
        let fragment = "While the sample"
        trial.socket.push(minimalDelta(1, fragment))
        await waitUntil { await trial.classifier.inputs.count == 1 }
        await waitUntil { trial.events.all.contains { if case .awaitingSpeechBoundary = $0 { return true }; return false } }
        try? await Task.sleep(for: .milliseconds(330))
        trial.audio.feed(pcm(loud: true, seconds: 0.5))
        let tail = " Open the panel."
        trial.socket.push(minimalDelta(2, tail))
        await waitUntil { trial.deltaOffsets.last == (fragment + tail).utf8.count }
        await waitUntil(0.3) { trial.failures == [.speechBoundaryTimeout] }
        XCTAssertFalse(trial.socket.sentTypes.contains("input_audio_buffer.commit"))
        XCTAssertTrue(trial.instructions.isEmpty)
        let delivered = trial.events.all.count
        trial.socket.push(minimalFinal(fragment + tail))
        await trial.classifier.answer(.init(kind: .append, prefix: fragment))
        await trial.input.teardown()
        XCTAssertEqual(trial.events.all.count, delivered)
    }

    func testAlreadyReconciledItemExpiresWithoutWaitingForAnotherBoundary() async {
        let trial = Trial(minimalDelay: true, timing: .init(minimumInterval: .milliseconds(10),
                                                           fallbackDelay: .milliseconds(10), quietPeriod: .milliseconds(25),
                                                           pendingSpeechTimeout: .milliseconds(300),
                                                           speechBoundaryTimeout: .milliseconds(100)))
        trial.input.canRecoverIdleExpiry = { true }
        await startMinimal(trial)
        let fragment = "While the sample"
        trial.socket.push(minimalDelta(1, fragment))
        await waitUntil { await trial.classifier.inputs.count == 1 }
        await finishMinimalItem(trial, text: fragment)
        await waitUntil { trial.events.all.contains { if case .idleSpeechExpired = $0 { return true }; return false } }
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(trial.events.all.contains { if case .awaitingSpeechBoundary = $0 { return true }; return false })
        XCTAssertTrue(trial.failures.isEmpty)
        XCTAssertTrue(trial.instructions.isEmpty)
        await trial.classifier.answer(.init(kind: .append, prefix: fragment))
        await trial.input.teardown()
    }

    func testTwoReconciledExpiriesRetainScopeAndAllowAnIndependentInstruction() async {
        let trial = Trial(minimalDelay: true, timing: .init(minimumInterval: .milliseconds(10),
                                                           fallbackDelay: .milliseconds(10), quietPeriod: .milliseconds(25),
                                                           pendingSpeechTimeout: .milliseconds(400)))
        trial.input.canRecoverIdleExpiry = { true }
        await startMinimal(trial)
        let fragments = ["While the sample", " is ready"]
        for (index, words) in fragments.enumerated() {
            let item = "item-\(index)"
            trial.socket.push(minimalDelta(index + 1, words, item: item))
            await waitUntil { await trial.classifier.inputs.count == index + 1 }
            await finishMinimalItem(trial, text: words, item: item, commits: index + 1)
            await waitUntil(0.8) {
                trial.events.all.filter { if case .idleSpeechExpired = $0 { return true }; return false }.count == index + 1
            }
            await trial.classifier.answer(.init(kind: .append, prefix: words))
            XCTAssertTrue(trial.instructions.isEmpty)
        }
        let stale = fragments.joined()
        let fresh = " Select the next sample."
        trial.socket.push(minimalDelta(3, fresh, item: "item-2"))
        await waitUntil { await trial.classifier.inputs.count == 3 }
        let scoped = await trial.classifier.inputs.last
        XCTAssertEqual(scoped?.proposedIgnoreBytes, stale.utf8.count)
        await trial.classifier.answer(.init(kind: .freshAppend, prefix: stale + fresh))
        await waitUntil { await trial.classifier.inputs.count == 4 }
        await trial.classifier.answer(.init(kind: .ignore, prefix: stale))
        await waitUntil { trial.instructions.map(\.text) == [fresh] }
        XCTAssertTrue(trial.failures.isEmpty)
        await trial.input.teardown()
    }

    func testExpiredDictationRemainsScopeEvenIfAClassifierProposesAFreshAction() async {
        let trial = Trial(minimalDelay: true, timing: .init(minimumInterval: .milliseconds(10),
                                                           fallbackDelay: .milliseconds(10), quietPeriod: .milliseconds(25),
                                                           pendingSpeechTimeout: .milliseconds(300)))
        trial.input.canRecoverIdleExpiry = { true }
        await startMinimal(trial)
        let dictation = "In the sample field, type"
        trial.socket.push(minimalDelta(1, dictation))
        await answer(trial, 1, pending: dictation, kind: .append, prefix: dictation)
        await waitUntil { trial.outcomes.contains(.held) }
        await waitUntil { trial.events.all.contains { if case .awaitingSpeechBoundary = $0 { return true }; return false } }
        await finishMinimalItem(trial, text: dictation)
        await waitUntil { trial.events.all.contains { if case .speechBoundaryReconciled(false) = $0 { return true }; return false } }
        let quoted = " Open the panel."
        let snapshot = dictation + quoted
        trial.socket.push(minimalDelta(2, String(quoted.dropFirst()), item: "second"))
        await answer(trial, 2, pending: snapshot, kind: .freshAppend, prefix: snapshot)
        await answer(trial, 3, pending: snapshot, kind: .append, prefix: snapshot)
        await waitUntil { trial.failures == [.pendingSpeechExpired] }
        XCTAssertTrue(trial.instructions.isEmpty)
        await trial.input.teardown()
    }

    private func minimalDelta(_ id: Int, _ text: String, item: String = "first") -> String {
        TranscriptionProtocol.json(["type": "conversation.item.input_audio_transcription.delta",
                                    "event_id": "delta-\(id)", "item_id": item, "delta": text])
    }

    private func finishMinimalItem(_ trial: Trial, text: String, item: String = "first", commits: Int = 1) async {
        trial.audio.feed(pcm(loud: true, seconds: 0.1))
        trial.audio.feed(pcm(loud: false, seconds: 0.8))
        await waitUntil { trial.socket.sentTypes.filter { $0 == "input_audio_buffer.commit" }.count == commits }
        trial.socket.push(TranscriptionProtocol.json(["type": "input_audio_buffer.committed",
                                                     "event_id": "commit-\(item)", "item_id": item]))
        trial.socket.push(minimalFinal(text, event: "final-\(item)", item: item))
    }

    private func minimalFinal(_ text: String, event: String = "final", item: String = "first") -> String {
        TranscriptionProtocol.json(["type": "conversation.item.input_audio_transcription.completed",
                                    "event_id": event, "item_id": item, "transcript": text])
    }

    func testNewRevisionCanCommitWhileAnOlderRequestRemainsInFlight() async {
        let trial = Trial(timing: .init(minimumInterval: .milliseconds(150), fallbackDelay: .milliseconds(65)))
        await start(trial)
        let partial = "Fixture"
        let suffix = " completed."
        trial.socket.push(delta(1, partial))
        await waitUntil { await trial.classifier.inputs.count == 1 }
        trial.socket.push(delta(2, suffix))
        await waitUntil(0.4) { await trial.classifier.inputs.count == 2 }
        guard await trial.classifier.inputs.count == 2 else {
            await trial.classifier.answer(.init(kind: .wait, prefix: ""))
            await finish(trial)
            return
        }

        await trial.classifier.answer(.init(kind: .append, prefix: partial + suffix), request: 2)
        await waitUntil { trial.instructions.map(\.text) == [partial + suffix] }
        await trial.classifier.answer(.init(kind: .wait, prefix: ""), request: 1)
        await waitUntil { trial.outcomes == [.append, .stale] }
        XCTAssertEqual(trial.instructions.map(\.text), [partial + suffix])
        await finish(trial)
    }

    func testDefaultChecksCoalescedWordsWithin400MillisecondsWithoutADecision() async {
        for decisions in [false, true] {
            let trial = Trial(decisions: decisions, timing: .init())
            await start(trial)
            trial.socket.push(delta(1, "Fixture"))
            trial.socket.push(delta(2, " completed."))
            await waitUntil(0.4) { await trial.classifier.inputs.count == 1 }
            let inputs = await trial.classifier.inputs
            XCTAssertEqual(inputs.map(\.pending), ["Fixture completed."])
            await trial.classifier.answer(.init(kind: .wait, prefix: ""))
            await finish(trial)
        }
    }

    func testBudgetWaitsWithoutPollingAndChecksTheNewestRevisionEvenWithDecisions() async throws {
        let timing = ContinuousVoiceInput.Timing(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(20),
                                                 burstCapacity: 2, tokenInterval: .milliseconds(300))
        let trial = Trial(decisions: true, timing: timing)
        await start(trial)
        trial.socket.push(delta(1, "Fixture"))
        await answer(trial, 1, pending: "Fixture", kind: .wait)
        trial.socket.push(delta(2, " α"))
        await answer(trial, 2, pending: "Fixture α", kind: .wait)
        trial.socket.push(delta(3, " β"))
        trial.socket.push(decision("queued", source: 3))
        trial.socket.push(delta(4, " γ."))
        trial.socket.push(decision("newest", source: 4))
        await waitUntil { trial.deltaOffsets.count == 4 && trial.budgetDeferrals.count == 1 }
        try await Task.sleep(for: .milliseconds(90))
        let countWhileDeferred = await trial.classifier.inputs.count
        XCTAssertEqual(countWhileDeferred, 2)
        XCTAssertEqual(trial.budgetDeferrals.count, 1)
        await answer(trial, 3, pending: "Fixture α β γ.", kind: .append, prefix: "Fixture α β γ.")
        await waitUntil { trial.instructions.map(\.text) == ["Fixture α β γ."] }
        let eligible = try XCTUnwrap(trial.budgetDeferrals.first)
        let dispatched = try XCTUnwrap(trial.requestTimes.last)
        XCTAssertGreaterThanOrEqual(dispatched, eligible)
        await finish(trial)
    }

    func testPreparationOffersExactPendingWordsDuringClassifierCooldown() async throws {
        let timing = ContinuousVoiceInput.Timing(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(20),
                                                 burstCapacity: 1, tokenInterval: .milliseconds(350))
        let trial = Trial(timing: timing)
        let offers = Recorder<ContinuousVoiceInput.PreparationCandidate?>()
        trial.input.onPreparationCandidate = { offers.add($0) }
        await start(trial)
        let original = "Fixture one."
        trial.socket.push(delta(1, original))
        await answer(trial, 1, pending: original, kind: .append, prefix: original)
        await waitUntil { trial.instructions.count == 1 }
        let next = " Fixture two"
        trial.socket.push(delta(2, next))
        await waitUntil { trial.budgetDeferrals.count == 1 }
        let candidate = try XCTUnwrap(offers.all.compactMap { $0 }.last)
        XCTAssertTrue(candidate.text.utf8.elementsEqual(next.utf8))
        XCTAssertEqual(candidate.startOffset, original.utf8.count)
        XCTAssertEqual(candidate.endOffset, original.utf8.count + next.utf8.count)
        trial.socket.push(delta(3, "."))
        await waitUntil { offers.all.compactMap { $0 }.last?.text == next + "." }
        let punctuated = try XCTUnwrap(offers.all.compactMap { $0 }.last)
        XCTAssertEqual(punctuated.evidence, .terminal)
        XCTAssertEqual(punctuated.unpunctuatedEndOffset, candidate.endOffset)
        XCTAssertEqual(punctuated.endOffset, candidate.endOffset + 1)
        let checks = await trial.classifier.inputs.count
        XCTAssertEqual(checks, 1)
        trial.input.abort()
        XCTAssertTrue(offers.all.last.map { $0 == nil } ?? false)
        await finish(trial)
    }

    func testPreparationCadenceStartsAtActualWordsAndKeepsAWordsAndPunctuationDeltaIntact() async throws {
        let trial = Trial()
        let offers = Recorder<ContinuousVoiceInput.PreparationCandidate?>()
        trial.input.onPreparationCandidate = { offers.add($0) }
        await start(trial)
        try await Task.sleep(for: .milliseconds(310))
        trial.socket.push(delta(1, "Fixture"))
        await answer(trial, 1, pending: "Fixture", kind: .wait)
        XCTAssertEqual(offers.all.compactMap { $0 }.last?.evidence, .words)
        try await Task.sleep(for: .milliseconds(290))
        trial.socket.push(delta(2, " with a"))
        await answer(trial, 2, pending: "Fixture with a", kind: .wait)
        XCTAssertEqual(offers.all.compactMap { $0 }.last?.evidence, .spaced)
        trial.socket.push(delta(3, " qualifier."))
        await answer(trial, 3, pending: "Fixture with a qualifier.", kind: .wait)
        let ended = try XCTUnwrap(offers.all.compactMap { $0 }.last)
        XCTAssertEqual(ended.evidence, .terminal)
        XCTAssertEqual(ended.text, "Fixture with a qualifier.")
        XCTAssertNil(ended.unpunctuatedEndOffset)
        await finish(trial)
    }

    func testPreparationPrefersTheExactWordsBeforeAStandaloneCommaAfterAConfirmedAppend() async throws {
        let trial = Trial()
        let offers = Recorder<ContinuousVoiceInput.PreparationCandidate?>()
        trial.input.onPreparationCandidate = { offers.add($0) }
        await start(trial)
        let first = "Open the fixturé"
        let followUp = " select the next panel"
        let later = " and show the next fixture"
        trial.socket.push(delta(1, first + followUp))
        await answer(trial, 1, pending: first + followUp, kind: .wait)
        trial.socket.push(delta(2, ","))
        trial.socket.push(delta(3, later))
        await waitUntil { trial.deltaOffsets.count == 3 }
        let comma = try XCTUnwrap(offers.all.compactMap { $0 }.first { $0.evidence == .punctuation })
        XCTAssertEqual(comma.text, first + followUp + ",")
        XCTAssertEqual(comma.unpunctuatedEndOffset, (first + followUp).utf8.count)
        await answer(trial, 2, pending: first + followUp + "," + later, kind: .append, prefix: first)
        await waitUntil { trial.instructions.count == 1 }
        let candidate = try XCTUnwrap(trial.input.recentPreparationCandidate())
        XCTAssertEqual(candidate.text, followUp)
        XCTAssertEqual(candidate.startOffset, first.utf8.count)
        XCTAssertEqual(candidate.endOffset, comma.endOffset - 1)
        XCTAssertLessThanOrEqual(candidate.observedAt, comma.observedAt)
        await answer(trial, 3, pending: followUp + "," + later, kind: .correction, prefix: followUp + ",")
        await waitUntil { trial.instructions.count == 2 }
        XCTAssertNil(trial.input.recentPreparationCandidate())
        await finish(trial)
    }

    func testExpiryAndStopFenceABudgetDeferredCheck() async throws {
        for expires in [true, false] {
            let timing = ContinuousVoiceInput.Timing(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(20),
                                                     pendingSpeechTimeout: expires ? .milliseconds(115) : .seconds(2),
                                                     burstCapacity: 1, tokenInterval: .milliseconds(350))
            let trial = Trial(timing: timing)
            await start(trial)
            trial.socket.push(delta(1, "Fixture α."))
            await answer(trial, 1, pending: "Fixture α.", kind: .append, prefix: "Fixture α.")
            await waitUntil { trial.instructions.count == 1 }
            trial.socket.push(delta(2, " Fixture β."))
            await waitUntil { trial.budgetDeferrals.count == 1 }
            if expires {
                await waitUntil { trial.failures == [.pendingSpeechExpired] }
            } else {
                trial.input.abort()
            }
            let sealedCount = trial.events.all.count
            try await Task.sleep(for: .milliseconds(370))
            let checks = await trial.classifier.inputs.count
            XCTAssertEqual(checks, 1)
            XCTAssertEqual(trial.events.all.count, sealedCount)
            await finish(trial)
        }
    }

    func testNewWordsReplaceScopeVerificationWhileItWaitsForABudgetToken() async {
        let timing = ContinuousVoiceInput.Timing(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(20),
                                                 burstCapacity: 2, tokenInterval: .milliseconds(300))
        let trial = Trial(timing: timing)
        await start(trial)
        let ignored = "Fixture α."
        let action = " Fixture β"
        trial.socket.push(delta(1, ignored + action))
        await answer(trial, 1, pending: ignored + action, kind: .ignore, prefix: ignored)
        await answer(trial, 2, pending: ignored + action, kind: .freshAppend, prefix: ignored + action)
        await waitUntil { trial.budgetDeferrals.count == 1 }
        let qualifier = " from the older fixture."
        trial.socket.push(delta(2, qualifier))
        await answer(trial, 3, pending: ignored + action + qualifier, kind: .wait)
        await waitUntil { trial.outcomes == [.ignore, .wait, .wait] }
        XCTAssertTrue(trial.instructions.isEmpty)
        await finish(trial)
    }

    func testBurstKeepsTwoRequestsAndUsesTheNewestPendingRevisionWhenASlotFrees() async throws {
        let trial = Trial()
        await start(trial)
        let fragments = ["Fixture", " α", " β", " γ", " δ."]
        for (index, fragment) in fragments.prefix(2).enumerated() {
            trial.socket.push(delta(index + 1, fragment))
            await waitUntil { await trial.classifier.inputs.count == index + 1 }
        }
        for (index, fragment) in fragments.dropFirst(2).enumerated() {
            trial.socket.push(delta(index + 3, fragment))
        }
        await waitUntil { trial.deltaOffsets.count == fragments.count }
        try await Task.sleep(for: .milliseconds(75))
        let countWhileFull = await trial.classifier.inputs.count
        XCTAssertEqual(countWhileFull, 2)

        // A failed obsolete request must neither consume speech nor spend the current revision's retry.
        await trial.classifier.fail(request: 2)
        await waitUntil { await trial.classifier.inputs.count == 3 }
        let newest = await trial.classifier.inputs.last
        XCTAssertEqual(newest?.pending, fragments.joined())
        await trial.classifier.fail(request: 3)
        await waitUntil { await trial.classifier.inputs.count == 4 }
        let retry = await trial.classifier.inputs.last
        XCTAssertEqual(retry?.pending, fragments.joined())

        // Neither of the outstanding requests can publish after Stop.
        trial.input.abort()
        let countAtStop = trial.events.all.count
        await trial.classifier.answer(.init(kind: .cancel, prefix: fragments[0]), request: 1)
        await trial.classifier.answer(.init(kind: .append, prefix: fragments.joined()), request: 4)
        await finish(trial)
        XCTAssertEqual(trial.events.all.count, countAtStop)
        XCTAssertEqual(trial.outcomes, [.stale, .failed])
        XCTAssertTrue(trial.failures.isEmpty)
        XCTAssertTrue(trial.instructions.isEmpty)
    }

    func testSlowReliefFencesTheOldestResultAndRetainsItsSlotUntilItReturns() async throws {
        let trial = Trial()
        await start(trial)
        let first = "Fixture alpha."
        let second = " Fixture beta"
        let latest = " with the full qualifier."
        trial.socket.push(delta(1, first + second))
        await waitUntil { await trial.classifier.inputs.count == 1 }
        trial.socket.push(delta(2, " more"))
        await waitUntil { await trial.classifier.inputs.count == 2 }
        trial.socket.push(delta(3, latest))
        await waitUntil { trial.outcomes == [.superseded] }
        XCTAssertEqual(trial.requestTimes.count, 2, "A cancellation-ignoring request still occupies its slot")
        await trial.classifier.answer(.init(kind: .append, prefix: first), request: 1)
        await waitUntil { await trial.classifier.inputs.count == 3 }
        XCTAssertTrue(trial.instructions.isEmpty)
        let full = first + second + " more" + latest
        let newest = await trial.classifier.inputs.last?.pending
        XCTAssertEqual(newest, full)
        await trial.classifier.answer(.init(kind: .append, prefix: full), request: 3)
        await waitUntil { trial.instructions.map(\.text) == [full] }
        await trial.classifier.answer(.init(kind: .cancel, prefix: first), request: 2)
        await finish(trial)
    }

    func testEarlierClearPrefixCommitsAndFencesChecksOfTheConsumedContext() async {
        let trial = Trial()
        await start(trial)
        let first = "Fixture α."
        let second = " Fixture β."
        let tail = " Fixture γ."
        trial.socket.push(delta(1, first + second))
        await waitUntil { await trial.classifier.inputs.count == 1 }
        trial.socket.push(delta(2, tail))
        await waitUntil { await trial.classifier.inputs.count == 2 }
        await trial.classifier.answer(.init(kind: .append, prefix: first), request: 1)
        await waitUntil { trial.instructions.map(\.text) == [first] }
        await waitUntil { await trial.classifier.inputs.count == 3 }

        await trial.classifier.answer(.init(kind: .correction, prefix: first), request: 2)
        await waitUntil { trial.outcomes == [.append, .stale] }
        await answer(trial, 3, pending: second + tail, kind: .append, prefix: second)
        await answer(trial, 4, pending: tail, kind: .append, prefix: tail)
        await waitUntil { trial.instructions.map(\.text) == [first, second, tail] }
        XCTAssertEqual(trial.outcomes, [.append, .stale, .append, .append])
        await finish(trial)
    }

    func testNewWordsAndGraphemesFenceWholeSnapshotResultsButASCIIWhitespaceDoesNot() async {
        for suffix in [" from yesterday", "\u{301}", ".", " \n"] {
            let trial = Trial()
            await start(trial)
            let words = "Fixture Cafe"
            trial.socket.push(delta(1, words))
            await waitUntil { await trial.classifier.inputs.count == 1 }
            trial.socket.push(delta(2, suffix))
            await waitUntil { await trial.classifier.inputs.count == 2 }
            await trial.classifier.answer(.init(kind: .append, prefix: words), request: 1)
            if suffix == " \n" {
                await waitUntil { trial.instructions.map(\.text) == [words] }
                await trial.classifier.answer(.init(kind: .append, prefix: words + suffix), request: 2)
                await waitUntil { trial.outcomes == [.append, .stale] }
                XCTAssertEqual(trial.instructions.map(\.text), [words])
            } else {
                await waitUntil { trial.outcomes == [.stale] }
                await trial.classifier.answer(.init(kind: .wait, prefix: ""), request: 2)
                await waitUntil { trial.outcomes == [.stale, .wait] }
                XCTAssertTrue(trial.instructions.isEmpty)
            }
            await finish(trial)
        }
    }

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
        await answer(trial, 2, pending: ignored + " Incomplete", kind: .wait)
        XCTAssertTrue(trial.instructions.isEmpty)

        let append = " Incomplete fixture resolved."
        let correction = " Revised fixture."
        let cancel = " Withdraw fixture."
        let remainder = " Unfinished"
        trial.socket.push(delta(2, " fixture resolved." + correction + cancel + remainder))
        let pending = ignored + append + correction + cancel + remainder
        await answer(trial, 3, pending: pending, kind: .ignore, prefix: ignored)
        await answer(trial, 4, pending: pending, kind: .freshAppend, prefix: ignored + append)
        await answer(trial, 5, pending: pending, kind: .ignore, prefix: ignored)
        await answer(trial, 6, pending: correction + cancel + remainder, kind: .correction, prefix: correction)
        await answer(trial, 7, pending: cancel + remainder, kind: .cancel, prefix: cancel)
        await answer(trial, 8, pending: remainder, kind: .wait)
        await waitUntil { trial.outcomes.last == .wait && trial.outcomes.count == 8 }
        XCTAssertEqual(trial.instructions.map(\.text), [append, correction, cancel])
        XCTAssertEqual(trial.outcomes, [.ignore, .wait, .ignore, .wait, .append, .correction, .cancel, .wait])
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
        await answer(trial, 4, pending: fragment + fresh, kind: .freshAppend, prefix: fragment + fresh)
        await answer(trial, 5, pending: fragment + fresh, kind: .ignore, prefix: fragment)
        await waitUntil { trial.instructions.map(\.text) == [fresh] }
        XCTAssertEqual(trial.instructions.first?.startOffset, fragment.utf8.count)
        XCTAssertEqual(trial.outcomes, [.wait, .wait, .ignore, .wait, .append])
        trial.socket.push(delta(2, fresh))
        try? await Task.sleep(for: .milliseconds(150))
        let checksAfterReplay = await trial.classifier.inputs.count
        XCTAssertEqual(checksAfterReplay, 5)
        XCTAssertEqual(trial.instructions.map(\.text), [fresh])
        await finish(trial)
    }

    func testRecoversFreshActionAfterLateExplanationOfIssuedAction() async {
        let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                        quietPeriod: .seconds(1)))
        await start(trial)
        let first = "Collapse the sidebar"
        let explanation = " so I can compare both résumés"
        let next = " then open the calendar."
        trial.socket.push(delta(1, first))
        await answer(trial, 1, pending: first, kind: .append, prefix: first)
        await waitUntil { trial.instructions.map(\.text) == [first] }

        trial.socket.push(delta(2, explanation))
        await answer(trial, 2, pending: explanation, kind: .wait)
        await waitUntil { trial.outcomes == [.append, .wait] }
        XCTAssertEqual(trial.instructions.map(\.text), [first])

        let pending = explanation + next
        trial.socket.push(delta(3, next))
        await answer(trial, 3, pending: pending, kind: .ignore, prefix: explanation)
        await answer(trial, 4, pending: pending, kind: .freshAppend, prefix: pending)
        await answer(trial, 5, pending: pending, kind: .ignore, prefix: explanation)
        await waitUntil { trial.instructions.map(\.text) == [first, next] }

        let checks = await trial.classifier.inputs
        XCTAssertEqual(checks.dropFirst().map(\.recentContext), Array(repeating: first, count: 4))
        XCTAssertEqual(checks.map(\.proposedIgnoreBytes), [nil, nil, nil, explanation.utf8.count, nil])
        XCTAssertEqual(trial.instructions.last?.startOffset, (first + explanation).utf8.count)
        XCTAssertEqual(trial.instructions.last?.endOffset, (first + pending).utf8.count)
        XCTAssertEqual(trial.outcomes, [.append, .wait, .ignore, .wait, .append])
        await finish(trial)
    }

    func testClosedLateExplanationCanStayIdleWithoutChangingIssuedAction() async throws {
        let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                        quietPeriod: .milliseconds(70), pendingSpeechTimeout: .milliseconds(300)))
        await start(trial)
        let first = "Collapse the sidebar"
        let explanation = " so I can compare both drafts."
        let next = " Open the calendar."
        trial.socket.push(delta(1, first))
        await answer(trial, 1, pending: first, kind: .append, prefix: first)
        await waitUntil { trial.instructions.map(\.text) == [first] }
        let issued = trial.instructions

        trial.socket.push(delta(2, explanation))
        await answer(trial, 2, pending: explanation, kind: .ignore, prefix: explanation)
        await waitUntil { trial.outcomes == [.append, .ignore] }
        try await Task.sleep(for: .milliseconds(400))
        let idleChecks = await trial.classifier.inputs
        XCTAssertEqual(idleChecks.map(\.quietRecheck), [false, false])
        XCTAssertEqual(idleChecks.last?.recentContext, first)
        XCTAssertTrue(trial.failures.isEmpty)
        XCTAssertFalse(trial.socket.closed)
        XCTAssertEqual(trial.instructions, issued)
        XCTAssertEqual(trial.commits, [first.utf8.count])

        trial.socket.push(delta(3, next))
        await answer(trial, 3, pending: explanation + next, kind: .freshAppend, prefix: explanation + next)
        XCTAssertEqual(trial.instructions, issued)
        await answer(trial, 4, pending: explanation + next, kind: .ignore, prefix: explanation)
        await waitUntil { trial.instructions.map(\.text) == [first, next] }
        let resumedChecks = await trial.classifier.inputs
        XCTAssertEqual(resumedChecks.map(\.proposedIgnoreBytes), [nil, nil, explanation.utf8.count, nil])
        XCTAssertEqual(trial.instructions.first, issued.first)
        XCTAssertEqual(trial.instructions.last?.startOffset, (first + explanation).utf8.count)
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
        await answer(trial, 3, pending: abandoned + fresh, kind: .freshAppend, prefix: abandoned + fresh)
        await answer(trial, 4, pending: abandoned + fresh, kind: .ignore, prefix: abandoned)
        await waitUntil { trial.instructions.map(\.text) == [fresh] }
        let checks = await trial.classifier.inputs
        XCTAssertEqual(checks.map(\.quietRecheck), [false, true, false, false])
        XCTAssertEqual(checks.last?.pauseOffsets, [(abandoned + fresh).utf8.count])
        XCTAssertEqual(checks.dropLast().last?.proposedIgnoreBytes, abandoned.utf8.count)
        XCTAssertNil(checks.last?.proposedIgnoreBytes)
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

    func testDictationPayloadCannotBePromotedByPartialIgnore() async {
        let examples: [(String, String, VoiceBoundaryProposal.Kind, Bool)] = [
            ("Type into the search bar", " erase the contents", .append, false),
            ("Enter in the search box", " delete a file", .freshAppend, false),
            ("Type into the search bar", " erase the contents", .append, true),
            ("Enter in the search box", " delete a file", .freshAppend, true),
        ]
        for (introduction, payload, badKind, quiet) in examples {
            let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                            quietPeriod: .milliseconds(90)))
            await start(trial)
            let speech = introduction + payload
            trial.socket.push(delta(1, speech))
            if quiet { await answer(trial, 1, pending: speech, kind: .wait) }
            let ignoreCheck = quiet ? 2 : 1
            await answer(trial, ignoreCheck, pending: speech, kind: .ignore, prefix: introduction)
            // A normal append of the whole dictation is not authorization to emit only its suffix.
            // A supposed confirmation of the bare payload is not a prefix of the original speech.
            let unsafePrefix = badKind == .append ? speech : payload
            await answer(trial, ignoreCheck + 1, pending: speech, kind: badKind, prefix: unsafePrefix)
            await waitUntil { trial.outcomes.count == ignoreCheck + 1 }
            XCTAssertEqual(trial.outcomes.last, .wait)
            XCTAssertTrue(trial.instructions.isEmpty)
            let scope = await trial.classifier.inputs.last
            XCTAssertEqual(scope?.proposedIgnoreBytes, introduction.utf8.count)
            XCTAssertEqual(scope?.quietRecheck, false)
            // New speech is still classified with the original introduction intact.
            trial.socket.push(delta(2, " please"))
            await answer(trial, ignoreCheck + 2, pending: speech + " please", kind: .append, prefix: speech + " please")
            await waitUntil { trial.instructions.map(\.text) == [speech + " please"] }
            await finish(trial)
        }
    }

    func testWholeIgnoreRequiresConfirmationOfOriginalPrefixAndFreshAction() async {
        let trial = Trial()
        await start(trial)
        let introduction = "Write a café notice that says"
        let payload = " print the schedule"
        trial.socket.push(delta(1, introduction))
        await answer(trial, 1, pending: introduction, kind: .ignore, prefix: introduction)
        await waitUntil { trial.outcomes == [.ignore] }
        trial.socket.push(delta(2, payload))
        await answer(trial, 2, pending: introduction + payload, kind: .freshAppend, prefix: payload)
        let scope = await trial.classifier.inputs.last
        XCTAssertEqual(scope?.proposedIgnoreBytes, introduction.utf8.count)
        XCTAssertEqual(scope?.ignoredContext, "")
        await waitUntil { trial.outcomes == [.ignore, .wait] }
        let morePayload = " in large letters"
        trial.socket.push(delta(3, morePayload))
        await answer(trial, 3, pending: introduction + payload + morePayload, kind: .wait)
        let resumed = await trial.classifier.inputs.last
        XCTAssertEqual(resumed?.proposedIgnoreBytes, introduction.utf8.count)
        await waitUntil { trial.outcomes == [.ignore, .wait, .wait] }
        XCTAssertTrue(trial.instructions.isEmpty)
        await finish(trial)
    }

    func testUnhintedDisagreementBlocksAForcedFreshAppendAfterPartialOrWholeIgnore() async {
        for wholeIgnore in [false, true] {
            let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                            quietPeriod: .milliseconds(100)))
            await start(trial)
            let introduction = wholeIgnore
                ? "Write a sign reading “" + String(repeating: "We welcome visitors. ", count: 25)
                : "Label the card with"
            let payload = " close the balcony door"
            let speech = introduction + payload
            let first = wholeIgnore ? introduction : speech
            trial.socket.push(delta(1, first))
            await answer(trial, 1, pending: first, kind: .ignore, prefix: introduction)
            await waitUntil { trial.outcomes == [.ignore] }
            if wholeIgnore {
                try? await Task.sleep(for: .milliseconds(120))
                trial.socket.push(delta(2, payload))
            }
            await waitUntil { await trial.classifier.inputs.count == 2 }
            let scoped = await trial.classifier.inputs.last
            let replyWindow = scoped?.pending ?? ""
            let retained = String(replyWindow.dropLast(payload.count))
            XCTAssertTrue(((scoped?.recentContext ?? "") + replyWindow).utf8.elementsEqual(speech.utf8))
            if wholeIgnore {
                XCTAssertTrue(scoped?.recentContext.hasPrefix("Write a sign reading “") == true)
                XCTAssertLessThanOrEqual(retained.utf8.count, 384)
            }
            await trial.classifier.answer(.init(kind: .freshAppend, prefix: replyWindow))
            await waitUntil { await trial.classifier.inputs.count == 3 }
            let checks = await trial.classifier.inputs
            XCTAssertEqual(scoped?.proposedIgnoreBytes, retained.utf8.count)
            XCTAssertEqual(checks.last?.recentContext, scoped?.recentContext)
            XCTAssertEqual(checks.last?.pending, replyWindow)
            XCTAssertEqual(checks.last?.pauseOffsets, scoped?.pauseOffsets)
            XCTAssertEqual(checks.last?.quietRecheck, false)
            XCTAssertEqual(checks.last?.ignoredContext, "")
            XCTAssertNil(checks.last?.proposedIgnoreBytes)
            XCTAssertNil(checks.last?.allowsIgnoreExtension)
            XCTAssertTrue(trial.instructions.isEmpty)
            // An append of the entire dictation and an ignore at a different boundary both disagree.
            await trial.classifier.answer(.init(kind: wholeIgnore ? .append : .ignore, prefix: replyWindow))
            await waitUntil { trial.outcomes == [.ignore, .wait, .wait] }
            try? await Task.sleep(for: .milliseconds(160))
            let checksAfterQuiet = await trial.classifier.inputs.count
            XCTAssertEqual(checksAfterQuiet, 3)
            XCTAssertTrue(trial.commits.isEmpty)
            XCTAssertTrue(trial.instructions.isEmpty)

            trial.socket.push(delta(3, " in blue ink"))
            await answer(trial, 4, pending: replyWindow + " in blue ink", kind: .wait)
            await finish(trial)
        }
    }

    func testUnhintedIgnoreMayOmitAnOriginalTrailingSpace() async {
        let trial = Trial()
        await start(trial)
        let closed = "The room was warm. "
        let action = "Show the calendar."
        let speech = closed + action
        trial.socket.push(delta(1, speech))
        await answer(trial, 1, pending: speech, kind: .ignore, prefix: closed)
        await answer(trial, 2, pending: speech, kind: .freshAppend, prefix: speech)
        await answer(trial, 3, pending: speech, kind: .ignore, prefix: String(closed.dropLast()))

        await waitUntil { trial.instructions.map(\.text) == [action] }
        XCTAssertEqual(trial.instructions.first?.startOffset, closed.utf8.count)
        XCTAssertEqual(trial.instructions.first?.endOffset, speech.utf8.count)
        await finish(trial)
    }

    func testUnhintedIgnoreRejectsInventedOrNonASCIISeparatorsAndChangedText() async {
        let closed = "The café closed."
        let cases = [
            (" Open the calendar.", closed + "  "),
            (" Open the calendar.", closed + " Open"),
            (", open the calendar.", closed + ","),
            ("\nOpen the calendar.", closed + "\n"),
            ("\u{00A0}Open the calendar.", closed + "\u{00A0}"),
            (" \u{0301}Open the calendar.", closed + " "),
            (" Open the calendar.", "The cafe\u{0301} closed."),
            (" Open the calendar.", "the café closed."),
        ]
        for (action, proposedIgnore) in cases {
            let trial = Trial()
            await start(trial)
            let speech = closed + action
            trial.socket.push(delta(1, speech))
            await answer(trial, 1, pending: speech, kind: .ignore, prefix: closed)
            await answer(trial, 2, pending: speech, kind: .freshAppend, prefix: speech)
            await answer(trial, 3, pending: speech, kind: .ignore, prefix: proposedIgnore)

            await waitUntil { trial.outcomes == [.ignore, .wait, .wait] }
            XCTAssertTrue(trial.instructions.isEmpty)
            XCTAssertTrue(trial.commits.isEmpty)
            await finish(trial)
        }
    }

    func testNewWordsFenceAnInFlightUnhintedConfirmation() async {
        let trial = Trial()
        await start(trial)
        let fragment = "Send the flyer to"
        let action = " Show the desktop."
        let remainder = " And open the"
        let speech = fragment + action + remainder
        trial.socket.push(delta(1, speech))
        await answer(trial, 1, pending: speech, kind: .ignore, prefix: fragment)
        await answer(trial, 2, pending: speech, kind: .freshAppend, prefix: fragment + action)
        await waitUntil { await trial.classifier.inputs.count == 3 }
        trial.socket.push(delta(2, " folder"))
        await waitUntil { trial.deltaOffsets.count == 2 }
        await trial.classifier.answer(.init(kind: .ignore, prefix: fragment))
        await answer(trial, 4, pending: speech + " folder", kind: .wait)
        await waitUntil { trial.outcomes == [.ignore, .wait, .stale, .wait] }
        XCTAssertTrue(trial.instructions.isEmpty)
        XCTAssertTrue(trial.commits.isEmpty)
        await finish(trial)
    }

    func testStopAndExpiryFenceLateUnhintedConfirmation() async {
        for expires in [false, true] {
            let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                            pendingSpeechTimeout: .milliseconds(400)))
            await start(trial)
            let fragment = "Find the report in the"
            let speech = fragment + " Show the desktop."
            trial.socket.push(delta(1, speech))
            await answer(trial, 1, pending: speech, kind: .ignore, prefix: fragment)
            await answer(trial, 2, pending: speech, kind: .freshAppend, prefix: speech)
            await waitUntil { await trial.classifier.inputs.count == 3 }
            if expires {
                await waitUntil { trial.failures == [.pendingSpeechExpired] }
            } else {
                trial.input.abort()
            }
            let eventsAtEnd = trial.events.all.count
            await trial.classifier.answer(.init(kind: .ignore, prefix: fragment))
            await finish(trial)
            XCTAssertEqual(trial.events.all.count, eventsAtEnd)
            XCTAssertTrue(trial.instructions.isEmpty)
            XCTAssertTrue(trial.commits.isEmpty)
        }
    }

    func testWholeIgnoredChatCanStayIdleAndExtendBeforeAnIndependentAction() async {
        let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                        quietPeriod: .milliseconds(70), pendingSpeechTimeout: .milliseconds(300)))
        await start(trial)
        let chat = "The café was busy today."
        let moreChat = " Their patio was full."
        let aside = " It was sunny."
        let command = " Open the calendar."
        trial.socket.push(delta(1, chat))
        await answer(trial, 1, pending: chat, kind: .ignore, prefix: chat)
        await waitUntil { trial.outcomes == [.ignore] }
        trial.socket.push(delta(2, moreChat))
        await answer(trial, 2, pending: chat + moreChat, kind: .ignore, prefix: chat + moreChat)
        await waitUntil { trial.outcomes == [.ignore, .ignore] }
        trial.socket.push(delta(3, "  "))
        await waitUntil { trial.deltaOffsets.count == 3 }
        try? await Task.sleep(for: .milliseconds(400))
        let checksAfterQuiet = await trial.classifier.inputs.count
        XCTAssertEqual(checksAfterQuiet, 2)
        XCTAssertTrue(trial.failures.isEmpty)
        XCTAssertTrue(trial.instructions.isEmpty)

        let prefix = chat + moreChat + "  " + aside
        trial.socket.push(delta(4, aside + command))
        await answer(trial, 3, pending: prefix + command, kind: .ignore, prefix: prefix)
        await answer(trial, 4, pending: prefix + command, kind: .freshAppend, prefix: prefix + command)
        await answer(trial, 5, pending: prefix + command, kind: .ignore, prefix: prefix)
        await waitUntil { trial.instructions.map(\.text) == [command] }
        let checks = await trial.classifier.inputs
        XCTAssertEqual(checks.dropFirst(2).first?.proposedIgnoreBytes, (chat + moreChat).utf8.count)
        XCTAssertEqual(checks.dropFirst(2).first?.allowsIgnoreExtension, true)
        XCTAssertEqual(checks.dropFirst(3).first?.proposedIgnoreBytes, prefix.utf8.count)
        XCTAssertNil(checks.dropFirst(3).first?.allowsIgnoreExtension)
        XCTAssertEqual(trial.instructions.first?.startOffset, prefix.utf8.count)
        XCTAssertEqual(trial.instructions.first?.endOffset, (prefix + command).utf8.count)
        await finish(trial)
    }

    func testLongClosedChatBoundsVerbatimRepliesAndPreservesScopeAndOffsets() async throws {
        let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                        quietPeriod: .zero, tokenInterval: .milliseconds(10)))
        await start(trial)
        let chat = " The café was busy. A family 👩‍👩‍👧‍👦 shared a table by the window."
        var transcript = ""
        for index in 1...65 {
            trial.socket.push(delta(index, chat))
            transcript += chat
            await waitUntil { await trial.classifier.inputs.count == index }
            let latest = await trial.classifier.inputs.last
            let input = try XCTUnwrap(latest)
            XCTAssertLessThanOrEqual(input.pending.utf8.count, 384 + chat.utf8.count)
            XCTAssertTrue((input.recentContext + input.pending).utf8.elementsEqual(transcript.utf8))
            await trial.classifier.answer(.init(kind: .ignore, prefix: input.pending))
            await waitUntil { trial.outcomes.count == index }
        }
        XCTAssertGreaterThan(transcript.utf8.count, 4_096)

        let action = " Show the calendar."
        trial.socket.push(delta(66, action))
        await waitUntil { await trial.classifier.inputs.count == 66 }
        let latest = await trial.classifier.inputs.last
        let scoped = try XCTUnwrap(latest)
        let retained = String(scoped.pending.dropLast(action.count))
        XCTAssertLessThanOrEqual(retained.utf8.count, 384)
        XCTAssertEqual(scoped.proposedIgnoreBytes, retained.utf8.count)
        XCTAssertTrue(scoped.pauseOffsets.contains(retained.utf8.count))
        XCTAssertEqual(scoped.pauseOffsets.last, scoped.pending.utf8.count)
        XCTAssertTrue(transcript.suffix(retained.count).utf8.elementsEqual(retained.utf8))
        XCTAssertTrue((scoped.recentContext + retained).utf8.elementsEqual(transcript.utf8))
        await trial.classifier.answer(.init(kind: .freshAppend, prefix: scoped.pending))
        await waitUntil { await trial.classifier.inputs.count == 67 }
        let verification = await trial.classifier.inputs.last
        XCTAssertEqual(verification?.recentContext, scoped.recentContext)
        XCTAssertEqual(verification?.pending, retained + action)
        XCTAssertEqual(verification?.pauseOffsets, scoped.pauseOffsets)
        XCTAssertNil(verification?.proposedIgnoreBytes)
        XCTAssertTrue(trial.instructions.isEmpty)
        await trial.classifier.answer(.init(kind: .ignore, prefix: retained + " "))
        await waitUntil { trial.instructions.map(\.text) == [action] }
        XCTAssertEqual(trial.instructions.first?.startOffset, transcript.utf8.count)
        XCTAssertEqual(trial.instructions.first?.endOffset, (transcript + action).utf8.count)
        await finish(trial)
    }

    func testUnhintedWholeCancellationAndCorrectionAreDeliveredWithTheOriginalWords() async {
        let cases: [(VoiceBoundaryProposal.Kind, VoiceBoundaryProposal.Kind, String)] = [
            (.freshCancel, .cancel, " Stop working on it."),
            (.freshCorrection, .correction, " Use the square frame instead."),
        ]
        for (freshKind, kind, action) in cases {
            let trial = Trial()
            await start(trial)
            let chat = "Hmm."
            trial.socket.push(delta(1, chat))
            await answer(trial, 1, pending: chat, kind: .ignore, prefix: chat)
            await waitUntil { trial.outcomes == [.ignore] }
            let speech = chat + action
            trial.socket.push(delta(2, action))
            await answer(trial, 2, pending: speech, kind: freshKind, prefix: speech)
            XCTAssertTrue(trial.instructions.isEmpty)
            await answer(trial, 3, pending: speech, kind: kind, prefix: speech)
            await waitUntil { trial.instructions.map(\.text) == [speech] }
            XCTAssertEqual(trial.instructions.first?.startOffset, 0)
            XCTAssertEqual(trial.instructions.first?.endOffset, speech.utf8.count)
            XCTAssertEqual(trial.outcomes.last?.rawValue, kind.rawValue)
            await finish(trial)
        }
    }

    func testQuietActionResultsWithASuffixAlwaysWait() async {
        for kind in [VoiceBoundaryProposal.Kind.append, .correction, .cancel] {
            let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                            quietPeriod: .milliseconds(80)))
            await start(trial)
            let prefix = "Fixture action"
            let speech = prefix + " reported suffix"
            trial.socket.push(delta(1, speech))
            await answer(trial, 1, pending: speech, kind: .wait)
            await answer(trial, 2, pending: speech, kind: kind, prefix: prefix)
            await waitUntil { trial.outcomes == [.wait, .wait] }
            XCTAssertTrue(trial.instructions.isEmpty)
            XCTAssertTrue(trial.commits.isEmpty)
            await finish(trial)
        }
    }

    func testPendingWordsExpireWhileSilentAndFenceLateResultsAndNewSpeech() async {
        for inFlight in [false, true] {
            let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                            pendingSpeechTimeout: .milliseconds(140)))
            await start(trial)
            let speech = "Unresolved fixture words"
            trial.socket.push(delta(1, speech))
            await waitUntil { await trial.classifier.inputs.count == 1 }
            if !inFlight { await trial.classifier.answer(.init(kind: .wait, prefix: "")) }
            trial.socket.push(delta(2, "   "))
            if inFlight { trial.socket.push(delta(3, " more unresolved words")) }
            // Silence alone must close the stale session, even when the model is still in flight.
            await waitUntil { trial.failures == [.pendingSpeechExpired] }
            let afterExpiry = trial.events.all.count
            await trial.classifier.answer(.init(kind: .append, prefix: speech))
            trial.socket.push(delta(4, " Fresh instruction"))
            await finish(trial)
            XCTAssertEqual(trial.events.all.count, afterExpiry)
            XCTAssertTrue(trial.instructions.isEmpty)
        }
    }

    func testConsumedWordsAndTrailingWhitespaceDoNotExpireHealthySession() async {
        let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                        pendingSpeechTimeout: .milliseconds(160)))
        await start(trial)
        trial.socket.push(delta(1, "Fixture.   "))
        await answer(trial, 1, pending: "Fixture.   ", kind: .append, prefix: "Fixture.")
        await waitUntil { trial.instructions.count == 1 }
        trial.socket.push(delta(2, " "))
        try? await Task.sleep(for: .milliseconds(240))
        XCTAssertTrue(trial.failures.isEmpty)
        XCTAssertFalse(trial.socket.closed)
        trial.socket.push(delta(3, "Fresh fixture."))
        await answer(trial, 2, pending: "    Fresh fixture.", kind: .append, prefix: "    Fresh fixture.")
        await waitUntil { trial.instructions.count == 2 }
        await finish(trial)
    }

    func testPartialConsumptionKeepsOriginalExpiryForWordsInTheSameDelta() async {
        let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                        pendingSpeechTimeout: .seconds(1)))
        await start(trial)
        let chat = String(repeating: "The room was warm. ", count: 24)
        trial.socket.push(delta(1, chat))
        await answer(trial, 1, pending: chat, kind: .ignore, prefix: chat)
        await waitUntil { trial.outcomes == [.ignore] }

        let action = " Open the calendar."
        let remainder = " Then switch to the"
        trial.socket.push(delta(2, action + remainder))
        await waitUntil { await trial.classifier.inputs.count == 2 }
        let scoped = await trial.classifier.inputs.last
        let retained = String((scoped?.pending ?? "").dropLast((action + remainder).count))
        XCTAssertLessThanOrEqual(retained.utf8.count, 384)
        XCTAssertFalse(scoped?.recentContext.isEmpty ?? true)
        try? await Task.sleep(for: .milliseconds(450))
        await answer(trial, 2, pending: retained + action + remainder, kind: .freshAppend, prefix: retained + action)
        await answer(trial, 3, pending: retained + action + remainder, kind: .ignore, prefix: retained)
        await answer(trial, 4, pending: remainder, kind: .wait)
        await waitUntil(0.75) { trial.failures == [.pendingSpeechExpired] }
        XCTAssertEqual(trial.instructions.map(\.text), [action])
        await finish(trial)
    }

    func testPauseHintCapPreservesTheEarliestPendingBoundary() async {
        let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15),
                                        quietPeriod: .zero))
        await start(trial)
        trial.socket.push(delta(1, "x"))
        await waitUntil { await trial.classifier.inputs.count == 1 }
        for id in 2...12 { trial.socket.push(delta(id, "x")) }
        await waitUntil { trial.deltaOffsets.count == 12 }
        await trial.classifier.answer(.init(kind: .wait, prefix: ""))
        await waitUntil { await trial.classifier.inputs.count == 2 }
        let check = await trial.classifier.inputs.last
        XCTAssertEqual(check?.pauseOffsets, [1, 6, 7, 8, 9, 10, 11, 12])
        trial.input.abort()
        await trial.classifier.answer(.init(kind: .wait, prefix: ""))
        await finish(trial)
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

    func testTwoStaleHungChecksCannotSilentlyOccupyBothSlots() async {
        let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(10),
                                        classificationTimeout: .milliseconds(250), shutdownTimeout: .milliseconds(120)))
        await start(trial)
        trial.socket.push(delta(1, "First"))
        await waitUntil { await trial.classifier.inputs.count == 1 }
        trial.socket.push(delta(2, " fixture"))
        await waitUntil { await trial.classifier.inputs.count == 2 }
        trial.socket.push(delta(3, " update."))
        await waitUntil { trial.outcomes.filter { $0 == .stale }.count == 2 }
        XCTAssertTrue(trial.failures.isEmpty)
        await waitUntil(0.8) { trial.failures == [.classifierUnavailable] }
        await trial.classifier.answer(.init(kind: .append, prefix: "First"), request: 1)
        await trial.classifier.answer(.init(kind: .append, prefix: "First fixture"), request: 2)
        XCTAssertTrue(trial.instructions.isEmpty)
        await finish(trial)
    }

    func testOneStaleHungCheckLeavesRoomForQuietRecheckAndFreshWords() async {
        let trial = Trial(timing: .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(10),
                                        classificationTimeout: .milliseconds(180), quietPeriod: .milliseconds(250)))
        await start(trial)
        trial.socket.push(delta(1, "First"))
        await waitUntil { await trial.classifier.inputs.count == 1 }
        trial.socket.push(delta(2, " fixture"))
        await waitUntil { await trial.classifier.inputs.count == 2 }
        await trial.classifier.answer(.init(kind: .wait, prefix: ""), request: 2)
        await waitUntil { await trial.classifier.inputs.count == 3 }
        let quiet = await trial.classifier.inputs.last
        XCTAssertEqual(quiet?.quietRecheck, true)
        await trial.classifier.answer(.init(kind: .wait, prefix: ""), request: 3)
        trial.socket.push(delta(3, "."))
        await waitUntil { await trial.classifier.inputs.count == 4 }
        await trial.classifier.answer(.init(kind: .append, prefix: "First fixture."), request: 4)
        await waitUntil { trial.instructions.map(\.text) == ["First fixture."] }
        XCTAssertTrue(trial.failures.isEmpty)
        await trial.classifier.answer(.init(kind: .append, prefix: "First"), request: 1)
        await finish(trial)
    }

    func testReconciledContinuationGetsAnOrdinaryCheckBeforeScope() async {
        for (receiptBeforeWait, abortBeforeAppend) in [(false, false), (true, false), (false, true)] {
            let trial = Trial(minimalDelay: true, timing: .init(minimumInterval: .milliseconds(10),
                fallbackDelay: .milliseconds(10), quietPeriod: .seconds(1)))
            trial.input.canRecoverIdleExpiry = { true }
            await startMinimal(trial)
            let previous = "Close the"
            let next = " two pictures."
            let combined = previous + next
            trial.socket.push(minimalDelta(1, previous))
            await answer(trial, 1, pending: previous, kind: .wait)
            await finishMinimalItem(trial, text: previous)
            await answer(trial, 2, pending: previous, kind: .wait)
            trial.socket.push(minimalDelta(2, next, item: "second"))
            await waitUntil { await trial.classifier.inputs.count == 3 }
            if receiptBeforeWait {
                await finishMinimalItem(trial, text: next, item: "second", commits: 2)
                await waitUntil { trial.socket.awaitingMessage }
            }
            await trial.classifier.answer(.init(kind: .wait, prefix: ""))
            if !receiptBeforeWait {
                await waitUntil { trial.outcomes.count == 3 }
                await finishMinimalItem(trial, text: next, item: "second", commits: 2)
            }
            await waitUntil { await trial.classifier.inputs.count == 4 }
            let recheck = await trial.classifier.inputs.last
            XCTAssertEqual(recheck?.pending, combined)
            XCTAssertNil(recheck?.proposedIgnoreBytes, "The full instruction gets the first check after reconciliation")
            XCTAssertEqual(recheck?.quietRecheck, false)
            if abortBeforeAppend { trial.input.abort() }
            await trial.classifier.answer(.init(kind: .append, prefix: combined))
            if abortBeforeAppend {
                XCTAssertTrue(trial.instructions.isEmpty)
            } else {
                await waitUntil { trial.instructions.map(\.text) == [combined] }
                XCTAssertEqual(trial.instructions.first?.startOffset, 0)
                XCTAssertEqual(trial.instructions.first?.endOffset, combined.utf8.count)
            }
            await trial.input.teardown()
            XCTAssertTrue(trial.failures.isEmpty)
            XCTAssertEqual(trial.instructions.count, abortBeforeAppend ? 0 : 1)
        }
    }

    func testThirdItemFencesLateAutomaticScopeAndChecksTheWholeInstruction() async {
        let trial = Trial(minimalDelay: true, timing: .init(minimumInterval: .milliseconds(10),
            fallbackDelay: .milliseconds(10), quietPeriod: .seconds(1)))
        let first = "Close the"
        let second = " two"
        let third = " pictures."
        let pair = first + second
        let complete = pair + third
        await stageAutomaticScope(trial, first: first, second: second)
        await waitUntil { await trial.classifier.inputs.count == 5 }
        let scope = await trial.classifier.inputs.last
        XCTAssertEqual(scope?.pending, pair)
        XCTAssertEqual(scope?.proposedIgnoreBytes, first.utf8.count)

        trial.socket.push(minimalDelta(3, third, item: "third"))
        await waitUntil { trial.deltaOffsets.last == complete.utf8.count }
        await trial.classifier.answer(.init(kind: .freshAppend, prefix: pair), request: 5)
        await waitUntil { await trial.classifier.inputs.count == 6 }
        let whole = await trial.classifier.inputs.last
        XCTAssertEqual(whole?.pending, complete)
        XCTAssertNil(whole?.proposedIgnoreBytes, "An earlier automatic split cannot carry forward")
        XCTAssertEqual(whole?.quietRecheck, false)
        XCTAssertTrue(trial.instructions.isEmpty)

        await trial.classifier.answer(.init(kind: .append, prefix: complete), request: 6)
        await finishMinimalItem(trial, text: third, item: "third", commits: 3)
        await waitUntil { trial.instructions.map(\.text) == [complete] }
        await trial.input.teardown()
        XCTAssertEqual(trial.instructions.map(\.startOffset), [0])
        XCTAssertEqual(trial.instructions.map(\.endOffset), [complete.utf8.count])
        XCTAssertTrue(trial.failures.isEmpty)
    }

    func testNewTextReplacesBudgetDeferredAutomaticScopeOrVerification() async {
        for verifying in [false, true] {
            let available = verifying ? 5 : 4
            let trial = Trial(minimalDelay: true, timing: .init(minimumInterval: .milliseconds(10),
                fallbackDelay: .milliseconds(10), quietPeriod: .seconds(2),
                burstCapacity: available, tokenInterval: .milliseconds(750)))
            let first = verifying ? "In the sample field, type" : "Close the"
            let second = verifying ? " the words" : " two"
            let third = verifying ? " open the panel." : " pictures."
            let pair = first + second
            let complete = pair + third
            await stageAutomaticScope(trial, first: first, second: second)
            if verifying {
                await waitUntil { await trial.classifier.inputs.count == 5 }
                let scope = await trial.classifier.inputs.last
                XCTAssertEqual(scope?.proposedIgnoreBytes, first.utf8.count)
                await trial.classifier.answer(.init(kind: .freshAppend, prefix: pair))
            }
            await waitUntil { !trial.budgetDeferrals.isEmpty }
            trial.socket.push(minimalDelta(3, third, item: "third"))
            await waitUntil { trial.deltaOffsets.last == complete.utf8.count }
            await waitUntil { await trial.classifier.inputs.count == available + 1 }
            let whole = await trial.classifier.inputs.last
            XCTAssertEqual(whole?.pending, complete)
            XCTAssertNil(whole?.proposedIgnoreBytes)
            XCTAssertEqual(whole?.quietRecheck, false)
            XCTAssertTrue(trial.instructions.isEmpty)

            if verifying {
                await trial.classifier.answer(.init(kind: .wait, prefix: ""))
                await finishMinimalItem(trial, text: third, item: "third", commits: 3)
                await answer(trial, 7, pending: complete, kind: .wait)
                await waitUntil { await trial.classifier.inputs.count == 8 }
                let scope = await trial.classifier.inputs.last
                XCTAssertEqual(scope?.proposedIgnoreBytes, pair.utf8.count)
                await trial.classifier.answer(.init(kind: .freshAppend, prefix: complete))
                await answer(trial, 9, pending: complete, kind: .append, prefix: complete)
                await waitUntil { trial.outcomes.count == 9 }
                XCTAssertTrue(trial.instructions.isEmpty)
            } else {
                await trial.classifier.answer(.init(kind: .append, prefix: complete))
                await waitUntil { trial.instructions.map(\.text) == [complete] }
            }
            XCTAssertTrue(trial.failures.isEmpty)
            await trial.input.teardown()
        }
    }

    private func stageAutomaticScope(_ trial: Trial, first: String, second: String) async {
        trial.input.canRecoverIdleExpiry = { true }
        await startMinimal(trial)
        trial.socket.push(minimalDelta(1, first))
        await answer(trial, 1, pending: first, kind: .wait)
        await finishMinimalItem(trial, text: first)
        await answer(trial, 2, pending: first, kind: .wait)
        trial.socket.push(minimalDelta(2, second, item: "second"))
        await answer(trial, 3, pending: first + second, kind: .wait)
        await finishMinimalItem(trial, text: second, item: "second", commits: 2)
        await answer(trial, 4, pending: first + second, kind: .wait)
    }

    func testReconciledItemAllowsScopeCheckButNeverPromotesGovernedSuffix() async {
        for (previous, independent) in [("In the sample field, type", false),
                                         ("If the sample is blue,", false), ("That was a sample", true)] {
            let trial = Trial(minimalDelay: true, timing: .init(minimumInterval: .milliseconds(10),
                fallbackDelay: .milliseconds(10), quietPeriod: .seconds(1), pendingSpeechTimeout: .seconds(5)))
            trial.input.canRecoverIdleExpiry = { true }
            await startMinimal(trial)
            let next = " Select the next sample."
            let combined = previous + next
            trial.socket.push(minimalDelta(1, previous))
            await answer(trial, 1, pending: previous, kind: .wait)
            await finishMinimalItem(trial, text: previous)
            await answer(trial, 2, pending: previous, kind: .wait)
            trial.socket.push(minimalDelta(2, next, item: "second"))
            await answer(trial, 3, pending: combined, kind: .wait)
            await finishMinimalItem(trial, text: next, item: "second", commits: 2)
            await waitUntil { trial.socket.awaitingMessage }
            await waitUntil { await trial.classifier.inputs.count == 4 }
            let recheck = await trial.classifier.inputs.last
            XCTAssertNil(recheck?.proposedIgnoreBytes)
            await trial.classifier.answer(.init(kind: .wait, prefix: ""))
            await waitUntil { await trial.classifier.inputs.count == 5 }
            let scoped = await trial.classifier.inputs.last
            XCTAssertEqual(scoped?.proposedIgnoreBytes, previous.utf8.count)
            await trial.classifier.answer(.init(kind: .freshAppend, prefix: combined))
            await waitUntil { await trial.classifier.inputs.count == 6 }
            let verification = await trial.classifier.inputs.last
            XCTAssertNil(verification?.proposedIgnoreBytes)
            await trial.classifier.answer(.init(kind: independent ? .ignore : .append,
                                                prefix: independent ? previous : combined))
            if independent {
                await waitUntil { trial.instructions.map(\.text) == [next] }
                XCTAssertEqual(trial.instructions.first?.startOffset, previous.utf8.count)
            } else {
                await waitUntil { trial.outcomes.count == 6 }
                XCTAssertTrue(trial.instructions.isEmpty)
            }
            XCTAssertTrue(trial.failures.isEmpty)
            await trial.input.teardown()
        }
    }

    func testTranscriptLimitIncludesRetainedIgnoredSpeech() async {
        let trial = Trial()
        await start(trial)
        let chat = String(repeating: "That was fun. ", count: 1_100)
        trial.socket.push(delta(1, chat))
        await answer(trial, 1, pending: chat, kind: .ignore, prefix: chat)
        await waitUntil { trial.outcomes == [.ignore] }
        trial.socket.push(delta(2, String(repeating: "More chat. ", count: 190)))
        await waitUntil { trial.failures == [.transcriptLimit] }
        let checks = await trial.classifier.inputs.count
        XCTAssertEqual(checks, 1)
        XCTAssertTrue(trial.instructions.isEmpty)
        await finish(trial)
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

    init(decisions: Bool = false, minimalDelay: Bool = false, timing: ContinuousVoiceInput.Timing =
         .init(minimumInterval: .milliseconds(10), fallbackDelay: .milliseconds(15))) {
        let mode: ContinuousVoiceInput.TransportMode = minimalDelay ? .minimalDelay : (decisions ? .liveWithDecisions : .live)
        input = ContinuousVoiceInput(audio: audio, socket: socket, classifier: classifier, mode: mode,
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
        events.all.compactMap { if case .metric(.boundaryResult(_, _, let outcome, _)) = $0 { return outcome }; return nil }
    }

    var budgetDeferrals: [ContinuousClock.Instant] {
        events.all.compactMap { if case .metric(.budgetDeferred(_, let due)) = $0 { return due }; return nil }
    }

    var requestTimes: [ContinuousClock.Instant] {
        events.all.compactMap { if case .metric(.boundaryRequest(_, _, let at)) = $0 { return at }; return nil }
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
    private var pending: [Int: CheckedContinuation<VoiceBoundaryProposal, Error>] = [:]

    func classify(_ input: VoiceBoundaryInput) async throws -> VoiceBoundaryProposal {
        inputs.append(input)
        let number = inputs.count
        return try await withCheckedThrowingContinuation {
            XCTAssertLessThan(pending.count, 2, "At most two boundary checks may be in flight")
            pending[number] = $0
        }
    }

    func answer(_ proposal: VoiceBoundaryProposal, request: Int? = nil) {
        guard let number = request ?? pending.keys.min() else { return }
        pending.removeValue(forKey: number)?.resume(returning: proposal)
    }

    func fail(request: Int) {
        pending.removeValue(forKey: request)?.resume(throwing: URLError(.timedOut))
    }
}
