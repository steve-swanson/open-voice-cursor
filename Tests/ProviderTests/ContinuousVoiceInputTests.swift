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
                                        quietPeriod: .zero))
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
