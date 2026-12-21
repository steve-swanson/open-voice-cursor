import LiveBrain
import MacDesktop
import Providers
import SkySteerCore
import XCTest
@testable import SkySteerApp

@MainActor final class ContinuousTalkTests: XCTestCase {
    func testContinuousModesSendFiveOrderedInstructionsWhileMicrophoneStaysOpen() async throws {
        for mode in [HandsFreeSpeechMode.live, .liveWithDecisions, .minimalDelay] {
            let trial = await makeTrial(mode)
            XCTAssertTrue(trial.connections.isEmpty)
            try await trial.startTalk()
            let connection = try XCTUnwrap(trial.connections.first)
            let packet = try XCTUnwrap(connection.socket.sentPackets.first)
            let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(packet.utf8)) as? [String: Any])
            let session = try XCTUnwrap(envelope["session"] as? [String: Any])
            if mode == .minimalDelay {
                XCTAssertEqual(envelope["type"] as? String, "session.update")
                XCTAssertEqual(session["type"] as? String, "transcription")
            } else {
                XCTAssertEqual(session["model"] as? String, "gpt-live-1.2")
                XCTAssertEqual(session["store"] as? Bool, false)
            }
            XCTAssertEqual(session["triggers"] != nil, mode == .liveWithDecisions)

            let points = [20, 35, 50, 65, 80]
            trial.planner.script = points.flatMap { [["click \($0) 50"], ["done"]] }
            let text = ["Select the first sample.", " Select the second sample.", " Select the third sample.",
                        " Select the fourth sample.", " Select the fifth sample."]
            connection.delta(1, text[0] + text[1])
            await until { await connection.boundary.pending == text[0] + text[1] }
            await connection.boundary.answer(.append, text[0])
            await until { trial.sink.actions.count == 1 }
            XCTAssertTrue(trial.app.talking)
            XCTAssertFalse(connection.socket.closed)

            // Noise and a silent talk-key hold leave the input ticket alone. Audio continues while work runs.
            let ticket = trial.brain.gate.ticket
            trial.bridge.talk(.pressed)
            connection.audio.feed()
            await until { trial.app.audioLevel > 0 }
            trial.bridge.talk(.released)
            XCTAssertEqual(trial.brain.gate.ticket, ticket)
            XCTAssertFalse(trial.brain.gate.isSpeaking)
            await until { await connection.boundary.pending == text[1] }
            connection.delta(2, text[2...].joined())
            // An edge guess for the earlier snapshot must wait for the latest transcript after the delta.
            await until { connection.offsets.last == text.joined().utf8.count }
            await connection.boundary.answer(.append, text[1])
            for index in 1..<text.count {
                await until { await connection.boundary.pending == text[index...].joined() }
                await connection.boundary.answer(.append, text[index])
            }
            await until { trial.sink.actions.count == 5 }
            XCTAssertEqual(trial.sink.actions, points.map { .click(CGPoint(x: $0, y: 50), count: 1) })
            XCTAssertEqual(trial.events.all.filter { $0.kind == .instruction }.compactMap(\.note),
                           text)
            XCTAssertTrue(trial.app.talking)
            trial.app.stop()
            await trial.close(connection)
            XCTAssertFalse(trial.app.talking)
            XCTAssertEqual(connection.audio.stops, 1)
        }
    }

    func testEscapeDuringHandshakeAndLateStopDoNotRestartTalkOrContinue() async throws {
        let trial = await makeTrial(.live)
        await trial.app.toggleTalk()
        let old = try XCTUnwrap(trial.connections.first)
        await until { old.socket.sentTypes == ["session.start"] }
        XCTAssertTrue(trial.app.talkPending)
        XCTAssertTrue(trial.app.canStop)
        trial.bridge.stop(Rejection.takeoverEscape.rawValue)
        old.ready()
        await until { !trial.app.continuousTalk }
        trial.app.stop()
        trial.deliverBridge()
        trial.app.continueTask()
        await until { old.socket.closed }
        XCTAssertEqual(old.audio.starts, 0)
        XCTAssertFalse(trial.app.canContinue)
        XCTAssertEqual(trial.planner.calls, 0)
        try await trial.startTalk()
        let new = try XCTUnwrap(trial.connections.last)
        XCTAssertFalse(old === new)
        trial.app.stop()
        await trial.close(new)
    }

    func testStopDiscardsAnInflightClassificationAndTypedTaskStillWorks() async throws {
        for mode in [HandsFreeSpeechMode.liveWithDecisions, .minimalDelay] {
            let trial = await makeTrial(mode)
            try await trial.startTalk()
            let old = try XCTUnwrap(trial.connections.first)
            old.delta(1, "Select the old sample.")
            await until { await old.boundary.pending != nil }
            trial.app.stop()
            old.delta(2, " Stale fixture.")
            await old.boundary.answer(.append, "Select the old sample.")
            XCTAssertFalse(trial.app.canContinue)
            XCTAssertFalse(trial.app.talking)
            await trial.close(old)
            XCTAssertEqual(trial.planner.calls, 0)
            trial.app.submitTask("Open the example")
            await until { trial.planner.calls == 1 }
            XCTAssertTrue(trial.planner.lastInput.contains("Open the example"))
        }
    }

    func testNeutralTerminalEndsTalkWithoutAnotherMicrophoneEvent() async throws {
        let trial = await makeTrial(.live)
        trial.planner.script = [["finish unverified Example"]]
        try await trial.startTalk()
        let connection = try XCTUnwrap(trial.connections.first)
        connection.delta(1, "Open the example.")
        await until { await connection.boundary.pending != nil }
        await connection.boundary.answer(.append, "Open the example.")
        await until { !trial.app.continuousTalk }
        XCTAssertEqual(trial.app.hud.phase, .noAction)
        XCTAssertEqual(trial.app.notice, "GPT-Live ended. Pending speech was dropped.")
        await trial.close(connection)
    }

    func testUnavailableTargetLeavesNoteAndAcceptsFreshSpeechWithoutReopeningMic() async throws {
        let trial = await makeTrial(.live)
        let note = "I couldn't find the requested sample. The first sample is visible."
        trial.planner.script = [["finish unavailable " + note, "click 20 50"], ["click 60 50"], ["done"]]
        try await trial.startTalk()
        let voice = try XCTUnwrap(trial.connections.first)
        let unavailable = "Select the missing sample."
        voice.delta(1, unavailable)
        await until { await voice.boundary.pending == unavailable }
        await voice.boundary.answer(.append, unavailable)
        await until { trial.app.hud.detail == note || !trial.app.talking }
        let app = trial.app
        let presentation = HUDPresentation.make(
            hud: app.hud, mode: app.mode, starting: app.starting, talking: app.talking, holding: app.holding,
            talkPending: app.talkPending, microphoneRefused: false, continuousTalk: app.continuousTalk,
            isRecording: app.isRecording, notice: app.notice, talkHint: app.talkHint, talkKeyName: app.talkKey.name,
            typing: false, answerOpen: false, canContinue: app.canContinue, hovered: nil
        )
        XCTAssertEqual(presentation.bubble, .status(label: "Not Completed", detail: note, tone: .warning, action: nil))
        XCTAssertTrue(presentation.microphoneActive)
        XCTAssertTrue(trial.sink.actions.isEmpty)
        XCTAssertFalse(app.canContinue)
        XCTAssertFalse(voice.socket.closed)
        guard app.talking else { return }
        let followUp = " Select the first sample."
        voice.delta(2, followUp)
        await until { await voice.boundary.pending == followUp }
        await voice.boundary.answer(.append, followUp)
        await until { trial.sink.actions.count == 1 && !trial.brain.isTaskOpen }
        XCTAssertEqual(trial.sink.actions, [.click(CGPoint(x: 60, y: 50), count: 1)])
        XCTAssertEqual(trial.connections.count, 1)
        XCTAssertEqual(voice.audio.starts, 1)
        XCTAssertTrue(app.talking)
        app.stop()
        await trial.close(voice)
    }

    func testQuestionLeavesTalkOpenForSpokenClarification() async throws {
        let trial = await makeTrial(.live)
        let question = "Which of the two matching files should I open?"
        trial.planner.script = [["ask_user " + question, "click 20 50"], ["click 60 50"], ["key cmd+o"], ["done"]]
        try await trial.startTalk()
        let voice = try XCTUnwrap(trial.connections.first)
        let ambiguous = "Open the sample file."
        voice.delta(1, ambiguous)
        await until { await voice.boundary.pending == ambiguous }
        await voice.boundary.answer(.append, ambiguous)
        await until { trial.app.hud.phase == .asking || !trial.app.talking }
        let app = trial.app
        let presentation = HUDPresentation.make(
            hud: app.hud, mode: app.mode, starting: app.starting, talking: app.talking, holding: app.holding,
            talkPending: app.talkPending, microphoneRefused: false, continuousTalk: app.continuousTalk,
            isRecording: app.isRecording, notice: app.notice, talkHint: app.talkHint, talkKeyName: app.talkKey.name,
            typing: false, answerOpen: false, canContinue: app.canContinue, hovered: nil
        )
        XCTAssertEqual(presentation.bubble, .status(label: "Question", detail: question + " Say the action and target.",
                                                    tone: .warning, action: .answer))
        XCTAssertTrue(presentation.microphoneActive)
        XCTAssertTrue(trial.sink.actions.isEmpty)
        guard app.talking else { return }
        let clarification = " I mean open the sample in the second row."
        voice.delta(2, clarification)
        await until { await voice.boundary.pending == clarification }
        await voice.boundary.answer(.correction, clarification)
        await until { trial.sink.actions.count == 2 && !trial.brain.isTaskOpen }
        XCTAssertEqual(trial.sink.actions, [.click(CGPoint(x: 60, y: 50), count: 1), .key(try XCTUnwrap(KeyChord("cmd+o")))])
        XCTAssertTrue(trial.planner.lastInput.contains(question))
        XCTAssertTrue(trial.planner.lastInput.contains(clarification.trimmingCharacters(in: .whitespaces)))
        XCTAssertEqual(voice.audio.starts, 1)
        XCTAssertTrue(app.talking)
        app.stop()
        await trial.close(voice)
    }

    func testUnavailableTargetFencesInFlightSpeechClassification() async throws {
        let trial = await makeTrial(.live)
        trial.planner.script = [["wait 450"], ["finish unavailable The requested sample isn't visible."], ["click 60 50"], ["done"]]
        try await trial.startTalk()
        let voice = try XCTUnwrap(trial.connections.first)
        let instruction = "Select the missing sample."
        let stale = " Activate that selection."
        let followUp = " Select the first sample."
        voice.delta(1, instruction)
        await until { await voice.boundary.pending == instruction }
        await voice.boundary.answer(.append, instruction)
        await until { trial.planner.calls == 1 }
        voice.delta(2, stale)
        await until { await voice.boundary.pending == stale }
        await until { trial.app.hud.phase == .targetUnavailable }
        await voice.boundary.answer(.append, stale)
        XCTAssertEqual(trial.app.speechBoundaryStatus, .resumed("Still listening. Check what already happened, then give any remaining instruction."))
        XCTAssertTrue(trial.app.talking)
        XCTAssertTrue(trial.sink.actions.isEmpty)

        voice.delta(3, followUp)
        await until { await voice.boundary.pending == stale + followUp }
        await voice.boundary.answer(.freshAppend, stale + followUp)
        await until { await voice.boundary.pending == stale + followUp }
        await voice.boundary.answer(.ignore, stale)
        await until { trial.sink.actions.count == 1 && !trial.brain.isTaskOpen }
        XCTAssertEqual(trial.sink.actions, [.click(CGPoint(x: 60, y: 50), count: 1)])
        XCTAssertEqual(trial.events.all.filter { $0.kind == .instruction }.compactMap(\.note), [instruction, followUp])
        XCTAssertTrue(trial.app.talking)
        trial.app.stop()
        await trial.close(voice)
    }

    func testTerminalDetailStaysVisibleWithSpeechBoundaryAndMicrophoneNotices() {
        let waiting = "Wait for Still listening before giving any remaining instruction."
        let resumed = "Still listening. Check what already happened, then give any remaining instruction."
        let disconnected = "The microphone stopped. GPT-Live ended."
        let outcomes: [(LabEvent, String, HUDBubbleAction?)] = [
            (LabEvent(.asked, run: 1, note: "Which sample do you mean?"), "Question", .answer),
            (LabEvent(.finishedUnverified, run: 1, reason: .windowChanged, note: "The result could not be checked."),
             "Not Verified", nil),
            (LabEvent(.failed, run: 1, reason: .targetUnavailable, note: "The sample is missing."), "Not Completed", nil)
        ]
        for (event, label, action) in outcomes {
            var hud = HUDState()
            hud.apply(event)
            let note = event.note ?? ""
            func presentation(talking: Bool, boundary: AppModel.SpeechBoundaryStatus? = nil, notice: String? = nil)
                -> HUDPresentation {
                HUDPresentation.make(
                    hud: hud, mode: .live, starting: false, talking: talking, holding: false, talkPending: false,
                    microphoneRefused: false, continuousTalk: talking, speechBoundaryStatus: boundary,
                    isRecording: false, notice: notice, talkHint: nil, talkKeyName: "Right Command", typing: false,
                    answerOpen: false, canContinue: false, hovered: .microphone
                )
            }

            let duringWait = presentation(talking: true, boundary: .waiting)
            XCTAssertTrue(duringWait.microphoneActive)
            XCTAssertEqual(duringWait.bubble, .status(label: "Waiting for a speech break", detail: note + " " + waiting,
                                                      tone: .accent, action: nil))
            let afterWait = presentation(talking: true, boundary: .resumed(resumed))
            XCTAssertTrue(afterWait.microphoneActive)
            XCTAssertEqual(afterWait.bubble, .status(label: label, detail: note + " " + resumed, tone: .warning, action: action))
            let afterDisconnect = presentation(talking: false, notice: disconnected)
            XCTAssertFalse(afterDisconnect.microphoneActive)
            XCTAssertEqual(afterDisconnect.bubble,
                           .status(label: label, detail: note + " " + disconnected, tone: .warning, action: action))
        }
    }

    func testMonitorLossKeepsRecoveryStepsAlongsideTheTerminalExplanation() {
        var hud = HUDState()
        let reason = Rejection.listeningLost
        let explanation = "The instruction needs clarification. Check the screen before trying again. GPT-Live ended."
        hud.apply(LabEvent(.stopped, run: 1, reason: reason, note: reason.text + " " + explanation))
        XCTAssertEqual(hud.phase, .failed)
        XCTAssertEqual(hud.detail, reason.userText + " " + explanation)
    }

    func testLateResultKeepsMinimalDelayTalkAndItsMicrophoneOpenWithPreparationEnabled() async throws {
        let screen = ResultScreen()
        let trial = await makeTrial(.minimalDelay, prepare: true, screen: screen)
        trial.planner.script = [["type Sample", "key return", "done"], ["finish unverified Still pending"],
                                ["done"], ["key space", "done"], ["done"]]
        var accepted = 0
        trial.brain.onIncrementalTiming = { if $0.stage == .accepted { accepted += 1 } }
        try await trial.startTalk()
        let voice = try XCTUnwrap(trial.connections.first)
        let first = "Submit the sample."
        voice.delta(1, first)
        await until { trial.preparation.sends == 1 }
        await until { await voice.boundary.pending == first }
        await voice.boundary.answer(.append, first)
        await until { trial.planner.calls == 2 }
        XCTAssertTrue(trial.planner.lastInput.contains("Only look now"))

        let second = " Select the next sample."
        voice.delta(2, second)
        await until { await voice.boundary.pending == second }
        await voice.boundary.answer(.append, second)
        await until { accepted == 2 }
        let firstInput: [InputAction] = [.text("Sample"), .key(try XCTUnwrap(KeyChord("return")))]
        XCTAssertEqual(trial.sink.actions, firstInput)
        trial.desktop.replaceFocus()
        screen.showResult()
        await until { trial.events.kinds.filter { $0 == .finished }.count == 2 }
        XCTAssertEqual(trial.sink.actions, firstInput + [.key(try XCTUnwrap(KeyChord("space")))])
        XCTAssertEqual(trial.events.all.filter { $0.kind == .instruction }.compactMap(\.note), [first, second])
        XCTAssertTrue(trial.app.talking)
        XCTAssertTrue(trial.app.continuousTalk)
        XCTAssertFalse(voice.socket.closed)
        XCTAssertEqual(trial.connections.count, 1)
        XCTAssertEqual(voice.audio.starts, 1)
        XCTAssertEqual(voice.audio.stops, 0)
        trial.app.stop()
        await trial.close(voice)
    }

    func testExpiredWordsAndProviderDisconnectEndTalkVisibly() async throws {
        let trial = await makeTrial(.live, pendingTimeout: .milliseconds(200))
        try await trial.startTalk()
        let expired = try XCTUnwrap(trial.connections.first)
        expired.delta(1, "An incomplete")
        await until { await expired.boundary.pending != nil }
        await until { !trial.app.talking }
        XCTAssertTrue(trial.app.notice?.contains("20 seconds") == true)
        await expired.boundary.answer(.append, "An incomplete")
        await trial.close(expired)
        XCTAssertEqual(trial.planner.calls, 0)

        try await trial.startTalk()
        let failed = try XCTUnwrap(trial.connections.last)
        failed.socket.drop()
        await until { !trial.app.talking && failed.socket.closed }
        XCTAssertTrue(trial.app.notice?.contains("connection") == true)
        XCTAssertEqual(trial.planner.calls, 0)
    }

    func testMinimalDelayShowsDifferentListeningFeedbackAndAcceptsLaterWords() async throws {
        let trial = await makeTrial(.minimalDelay, quietPeriod: .milliseconds(150), prepare: true)
        trial.planner.script = [["click 50 50"], ["done"]]
        try await trial.startTalk()
        let voice = try XCTUnwrap(trial.connections.last)
        for _ in 0..<3 { voice.audio.feed(Data(repeating: 0, count: 48_000)) }
        await until { voice.socket.sentTypes.count == 4 }
        XCTAssertNil(trial.app.speechBoundaryStatus)
        for _ in 0..<2 { voice.audio.feed(Data(repeating: 8, count: 48_000)) }
        await until { trial.app.speechBoundaryStatus == .issue(.audioWithoutWords) }
        XCTAssertEqual(trial.planner.calls, 0)
        XCTAssertEqual(trial.preparation.sends, 0)
        let partial = "Select the sam"
        voice.delta(1, partial)
        await until { await voice.boundary.pending == partial }
        await voice.boundary.answer(.append, partial)
        await until { trial.app.speechBoundaryStatus == .issue(.wordsPending) }
        XCTAssertEqual(trial.planner.calls, 0)

        voice.delta(2, "ple.")
        let full = partial + "ple."
        await until { await voice.boundary.pending == full }
        await voice.boundary.answer(.append, full)
        await until { trial.sink.actions.count == 1 }
        XCTAssertNil(trial.app.speechBoundaryStatus)
        XCTAssertTrue(trial.app.talking)
        XCTAssertEqual(trial.connections.count, 1)
        trial.app.stop()
        await trial.close(voice)
    }

    func testMinimalDelayReceiptStallStopsActiveAndQueuedWorkWithAHeldCancel() async throws {
        let trial = await makeTrial(.minimalDelay, transportTimeout: .milliseconds(250))
        trial.planner.script = [["wait 800"], ["click 30 50"], ["done"], ["click 70 50"], ["done"]]
        try await trial.startTalk()
        let voice = try XCTUnwrap(trial.connections.last)
        let first = "Select the first sample.", next = " Select the next sample."
        voice.delta(1, first)
        await until { await voice.boundary.pending == first }
        await voice.boundary.answer(.append, first)
        await until { trial.events.kinds.contains(.command) }
        voice.delta(2, next)
        await until { await voice.boundary.pending == next }
        await voice.boundary.answer(.append, next)
        await until { voice.boundaryOutcomes.filter { $0 == .append }.count == 2 }

        let cancellation = " Stop the task"
        voice.delta(3, cancellation)
        await until { await voice.boundary.pending == cancellation }
        await voice.boundary.answer(.cancel, cancellation)
        await until { voice.boundaryOutcomes.last == .held }
        voice.finishAudioItem()
        await until { !trial.app.talking && voice.socket.closed && trial.events.kinds.contains(.stopped) }
        XCTAssertTrue(trial.app.notice?.contains("Check what already happened. When idle, choose Talk") == true)

        voice.reconcileItem(text: first + next + cancellation)
        voice.delta(4, " Select another sample.", item: "new")
        try await Task.sleep(for: .milliseconds(850))
        XCTAssertTrue(trial.sink.actions.isEmpty)
        XCTAssertEqual(trial.planner.calls, 1)
        XCTAssertEqual(trial.events.all.filter { $0.kind == .instruction }.compactMap(\.note), [first])
        XCTAssertEqual(trial.connections.count, 1)
        XCTAssertFalse(trial.brain.gate.isWorking)
    }

    func testMinimalDelayClearsPendingWordsNoticeAfterWholeIgnore() async throws {
        let trial = await makeTrial(.minimalDelay, quietPeriod: .milliseconds(100))
        try await trial.startTalk()
        let voice = try XCTUnwrap(trial.connections.last)
        let pending = "This is just a sam"
        voice.delta(1, pending)
        await until { await voice.boundary.pending == pending }
        await voice.boundary.answer(.append, pending)
        await until { trial.app.speechBoundaryStatus == .issue(.wordsPending) }

        voice.delta(2, "ple.")
        let complete = pending + "ple."
        await until { await voice.boundary.pending == complete }
        await voice.boundary.answer(.ignore, complete)
        await until { voice.boundaryOutcomes.last == .ignore }
        XCTAssertNil(trial.app.speechBoundaryStatus)
        XCTAssertTrue(trial.app.talking)
        XCTAssertEqual(trial.planner.calls, 0)
        trial.app.stop()
        await trial.close(voice)
    }

    func testMinimalDelayExpiryKeepsOnlyIdleTalkOpen() async throws {
        for working in [false, true] {
            let trial = await makeTrial(.minimalDelay, pendingTimeout: .milliseconds(250), quietPeriod: .milliseconds(30))
            trial.planner.script = [["wait 3000", "click 40 40"]]
            try await trial.startTalk()
            let voice = try XCTUnwrap(trial.connections.first)
            if working {
                for (index, words) in ["Review the sample.", " Select a sample."].enumerated() {
                    voice.delta(index + 1, words)
                    await until { await voice.boundary.pending == words }
                    await voice.boundary.answer(.append, words)
                }
                await until { trial.events.kinds.contains(.command) }
            }
            let fragment = working ? " While the panel" : "While the panel"
            voice.delta(3, fragment)
            await until { await voice.boundary.pending == fragment }
            if working {
                await until { !trial.app.talking }
                XCTAssertTrue(trial.app.notice?.contains("20 seconds") == true)
                XCTAssertEqual(trial.planner.calls, 1)
            } else {
                await until { trial.app.speechBoundaryStatus == .waiting }
                XCTAssertTrue(trial.app.talking)
                XCTAssertEqual(trial.app.hud.phase, .listening)
                XCTAssertEqual(trial.planner.calls, 0)
                XCTAssertEqual(voice.audio.starts, 1)
                XCTAssertEqual(voice.audio.stops, 0)
                trial.app.stop()
            }
            await voice.boundary.answer(.append, fragment)
            await trial.close(voice)
            XCTAssertFalse(trial.app.talking)
            XCTAssertNil(trial.app.speechBoundaryStatus)
            XCTAssertTrue(trial.sink.actions.isEmpty)
            XCTAssertEqual(trial.connections.count, 1)
        }
    }

    func testExpiredPreparedReplyStaysFencedWhileHUDWaitsForTheReceipt() async throws {
        let trial = await makeTrial(.minimalDelay, pendingTimeout: .milliseconds(250), quietPeriod: .milliseconds(30), prepare: true)
        try await trial.startTalk()
        let voice = try XCTUnwrap(trial.connections.first)
        let fragment = "Open the sample panel."
        voice.delta(1, fragment)
        await until { trial.preparation.sends == 1 }
        await until { await voice.boundary.pending == fragment }
        await until { trial.app.speechBoundaryStatus == .waiting }

        let app = trial.app
        func bubble() -> HUDBubbleContent? {
            HUDPresentation.make(
                hud: app.hud, mode: app.mode, starting: app.starting, talking: app.talking, holding: app.holding,
                talkPending: app.talkPending, microphoneRefused: false, continuousTalk: app.continuousTalk,
                speechBoundaryStatus: app.speechBoundaryStatus, isRecording: app.isRecording, notice: app.notice,
                talkHint: app.talkHint, talkKeyName: app.talkKey.name, typing: false, answerOpen: false,
                canContinue: app.canContinue, hovered: .microphone
            ).bubble
        }
        XCTAssertEqual(bubble(), .status(label: "Waiting for a speech break", detail: "Wait for Still listening before giving any remaining instruction.",
                                           tone: .accent, action: nil))
        trial.preparation.complete()
        await voice.boundary.answer(.append, fragment)
        let tail = " Select the sample."
        voice.delta(2, tail)
        await until { voice.offsets.last == (fragment + tail).utf8.count }
        voice.finishAudioItem()
        await until { voice.socket.sentTypes.last == "input_audio_buffer.commit" }
        voice.reconcileItem(text: fragment + tail)
        let resumed = "Still listening. Check what already happened, then give any remaining instruction."
        await until { app.speechBoundaryStatus == .resumed(resumed) }
        XCTAssertEqual(bubble(), .status(label: "Listening", detail: resumed, tone: .accent, action: nil))
        XCTAssertTrue(app.talking)
        XCTAssertEqual(trial.connections.count, 1)
        XCTAssertFalse(trial.preparations.contains(.reused))
        XCTAssertFalse(trial.events.kinds.contains(.instruction))
        XCTAssertEqual(trial.planner.calls, 0)
        XCTAssertTrue(trial.sink.actions.isEmpty)

        trial.planner.script = [["wait 3000"]]
        let fresh = "Open the drawing tools."
        let expired = fragment + tail
        let snapshot = expired + " " + fresh
        voice.delta(3, fresh, item: "next")
        await until { await voice.boundary.pending == snapshot }
        await voice.boundary.answer(.freshAppend, snapshot)
        await until { await voice.boundary.pending == snapshot }
        await voice.boundary.answer(.ignore, expired)
        await until { app.hud.phase == .checking }
        XCTAssertEqual(trial.events.all.filter { $0.kind == .instruction }.compactMap(\.note), [" " + fresh])
        XCTAssertNil(app.speechBoundaryStatus)
        XCTAssertEqual(bubble(), .status(label: "Working", detail: app.hud.detail, tone: .accent, action: nil))
        app.stop()
        XCTAssertNil(app.speechBoundaryStatus)
        await trial.close(voice)
    }

    func testStopTypingAndEndSessionFenceALateBoundaryReceipt() async throws {
        for close in [{ (app: AppModel) in app.stop() }, { $0.pauseForTyping() }, { $0.endSession() }] {
            let trial = await makeTrial(.minimalDelay, pendingTimeout: .milliseconds(250), quietPeriod: .milliseconds(30))
            try await trial.startTalk()
            let voice = try XCTUnwrap(trial.connections.first)
            let fragment = "While the panel"
            voice.delta(1, fragment)
            await until { await voice.boundary.pending == fragment }
            voice.finishAudioItem()
            await until { voice.socket.sentTypes.last == "input_audio_buffer.commit" }
            await until { trial.app.speechBoundaryStatus == .waiting }
            close(trial.app)
            voice.reconcileItem(text: fragment)
            await voice.boundary.answer(.append, fragment)
            await trial.close(voice)
            XCTAssertFalse(trial.app.talking)
            XCTAssertNil(trial.app.speechBoundaryStatus)
            XCTAssertFalse(trial.app.notice?.contains("Still listening") == true)
            XCTAssertEqual(trial.connections.count, 1)
            XCTAssertEqual(trial.planner.calls, 0)
            XCTAssertTrue(trial.sink.actions.isEmpty)
        }
    }

    func testEscapeWhileWorkingKeepsRealPauseContext() async throws {
        let trial = await makeTrial(.live)
        trial.planner.script = [["wait 3000"], ["done"]]
        try await trial.startTalk()
        let connection = try XCTUnwrap(trial.connections.first)
        connection.delta(1, "Wait for the sample.")
        await until { await connection.boundary.pending != nil }
        await connection.boundary.answer(.append, "Wait for the sample.")
        await until { trial.events.kinds.contains(.command) }
        trial.bridge.stop(Rejection.takeoverEscape.rawValue)
        trial.deliverBridge()
        await until { trial.app.canContinue && !trial.app.continuousTalk }
        trial.app.continueTask()
        await until { trial.planner.calls == 2 }
        XCTAssertFalse(trial.app.talking)
        await trial.close(connection)
    }

    func testStopWhilePermissionIsPendingNeverOpensTransport() async {
        let trial = await makeTrial(.live, prepare: true)
        trial.backend.holdPermission = .microphone
        let connecting = Task { await trial.app.toggleTalk() }
        await until { trial.backend.isHoldingPermission }
        XCTAssertTrue(trial.app.canStop)
        trial.app.stop()
        trial.backend.releasePermission()
        await connecting.value
        XCTAssertFalse(trial.app.continuousTalk)
        XCTAssertTrue(trial.connections.isEmpty)
        XCTAssertEqual(trial.preparation.openings, 0)
        XCTAssertEqual(trial.planner.calls, 0)
    }

    func testOptedInTalkPreparesOnlyAfterReadyAndPostsOnlyAfterExactConfirmation() async throws {
        let trial = await makeTrial(.minimalDelay, prepare: true)
        XCTAssertEqual(trial.preparation.openings, 0)
        await trial.app.toggleTalk()
        let voice = try XCTUnwrap(trial.connections.last)
        await until { !voice.socket.sentTypes.isEmpty }
        XCTAssertEqual(trial.preparation.openings, 0)
        voice.ready()
        await until { trial.app.talking }
        let phrase = "Open the sample panel."
        voice.delta(1, phrase)
        await until { trial.preparation.sends == 1 }
        XCTAssertFalse(trial.events.kinds.contains(.instruction))
        trial.preparation.complete()
        await until { trial.preparations.contains(.finished) }
        XCTAssertEqual(trial.sink.actions.count, 0)
        XCTAssertEqual(trial.planner.calls, 0)
        await until { await voice.boundary.pending == phrase }
        await voice.boundary.answer(.append, phrase)
        await until { trial.sink.actions.count == 1 }
        XCTAssertEqual(trial.sink.actions, [.key(try XCTUnwrap(KeyChord("cmd+t")))])
        XCTAssertEqual(trial.preparations.filter { $0 == .reused }.count, 1)
        trial.app.stop()
        await trial.close(voice)
    }

    func testMinimalDelayDetachedCommaReusesTheExactPreparedInstruction() async throws {
        let trial = await makeTrial(.minimalDelay, prepare: true)
        try await trial.startTalk()
        let voice = try XCTUnwrap(trial.connections.last)
        let phrase = "Open the drawing tools"
        voice.delta(1, phrase)
        await until { trial.preparation.sends == 1 && voice.offsets.last == phrase.utf8.count }
        trial.preparation.complete()
        await until { trial.preparations.contains(.finished) }
        await voice.boundary.answer(.appendBeforeComma, phrase)
        await until { voice.boundaryOutcomes.contains(.held) }
        XCTAssertTrue(trial.sink.actions.isEmpty)
        voice.delta(2, ",")
        await until { trial.sink.actions.count == 1 }
        XCTAssertEqual(trial.events.all.filter { $0.kind == .instruction }.compactMap(\.note), [phrase])
        XCTAssertEqual(trial.preparations.filter { $0 == .reused }.count, 1)
        XCTAssertEqual(trial.preparation.sends, 1)
        trial.app.stop()
        await trial.close(voice)
    }

    func testRecordingAndDefaultOffNeverOpenPreparationAndEscapeFencesALateReply() async throws {
        for (prepare, record) in [(false, false), (true, true), (true, false)] {
            let trial = await makeTrial(.live, prepare: prepare)
            trial.app.recording.isOn = record
            try await trial.startTalk()
            let voice = try XCTUnwrap(trial.connections.last)
            let phrase = "Open the next sample."
            voice.delta(1, phrase)
            await until { await voice.boundary.pending == phrase }
            if prepare && !record {
                await until { trial.preparation.sends == 1 }
                trial.bridge.stop(Rejection.takeoverEscape.rawValue)
                trial.deliverBridge()
                trial.preparation.complete()
            } else {
                try await Task.sleep(for: .milliseconds(80))
                XCTAssertEqual(trial.preparation.openings, 0)
                trial.app.stop()
            }
            await voice.boundary.answer(.append, phrase)
            await trial.close(voice)
            XCTAssertTrue(trial.sink.actions.isEmpty)
            XCTAssertFalse(trial.preparations.contains(.reused))
        }
    }

    func testRevokedMicrophoneDropsPendingSpeechAndDoesNotRestart() async throws {
        let trial = await makeTrial(.live)
        try await trial.startTalk()
        let connection = try XCTUnwrap(trial.connections.first)
        connection.delta(1, "An unfinished example")
        await until { await connection.boundary.pending != nil }
        trial.backend.grants[.microphone] = false
        await trial.app.refreshPermissions()
        XCTAssertFalse(trial.app.continuousTalk)
        XCTAssertTrue(trial.app.notice?.contains("turned off") == true)
        await connection.boundary.answer(.append, "An unfinished example")
        await trial.close(connection)
        trial.backend.grants[.microphone] = true
        await trial.app.refreshPermissions()
        XCTAssertEqual(trial.connections.count, 1)
        XCTAssertEqual(trial.planner.calls, 0)
    }

    func testCorrectionReplacesQueuedWordsAndVoiceCancelClosesStream() async throws {
        let trial = await makeTrial(.live)
        trial.planner.script = [["wait 3000"], ["wait 3000"]]
        try await trial.startTalk()
        let connection = try XCTUnwrap(trial.connections.first)
        for (index, part) in [
            (VoiceBoundaryProposal.Kind.append, "Wait for the example."),
            (.append, " Open the queued example."),
            (.correction, " Instead wait for the replacement."),
        ].enumerated() {
            connection.delta(index + 1, part.1)
            await until { await connection.boundary.pending == part.1 }
            await connection.boundary.answer(part.0, part.1)
        }
        await until { trial.planner.calls == 2 }
        XCTAssertEqual(trial.events.all.filter { $0.kind == .instruction }.compactMap(\.note),
                       ["Wait for the example.", " Instead wait for the replacement."])
        connection.delta(4, " Stop the task.")
        await until { await connection.boundary.pending != nil }
        await connection.boundary.answer(.cancel, " Stop the task.")
        await until { !trial.app.continuousTalk }
        XCTAssertEqual(trial.app.notice, "GPT-Live stopped by voice.")
        XCTAssertFalse(trial.app.canContinue)
        await trial.close(connection)
    }

    func testMicrophoneHandoffAndMonitorLossRestoreHoldToTalk() async throws {
        let trial = await makeTrial(.live, allowHold: true)
        await until { trial.heldTransport.sockets.count == 1 }
        let warmed = try XCTUnwrap(trial.heldTransport.sockets.first)
        XCTAssertEqual(trial.heldAudio.starts, 0)
        try await trial.startTalk()
        let live = try XCTUnwrap(trial.connections.first)
        XCTAssertTrue(warmed.closed)
        trial.bridge.talk(.pressed)
        trial.bridge.talk(.released)
        XCTAssertEqual(trial.heldAudio.starts, 0)
        trial.bridge.stop(Rejection.listeningLost.rawValue)
        trial.deliverBridge()
        await until { !trial.app.continuousTalk }
        await trial.close(live)
        await until { trial.heldTransport.sockets.count == 2 }
        trial.bridge.talk(.pressed)
        await until { trial.heldAudio.starts == 1 }
        trial.bridge.talk(.cancelled)
        XCTAssertEqual(live.audio.stops, 1)
    }

    private func makeTrial(_ mode: HandsFreeSpeechMode, pendingTimeout: Duration = .seconds(20),
                           quietPeriod: Duration = .milliseconds(1_250),
                           transportTimeout: Duration = .seconds(8),
                           allowHold: Bool = false, prepare: Bool = false, screen: any LiveFrameSource = StillScreen()) async -> Trial {
        let trial = await Trial(mode, pendingTimeout: pendingTimeout, quietPeriod: quietPeriod, allowHold: allowHold,
                                prepare: prepare, screen: screen, transportTimeout: transportTimeout)
        addTeardownBlock { await trial.run.shutdown() }
        return trial
    }

    private func until(line: UInt = #line, _ condition: () async -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await condition()) {
            if ContinuousClock.now >= deadline { return XCTFail("Condition did not arrive", line: line) }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor private final class Trial {
        let backend = FakeBackend(grants: .executeAndTalk)
        let app: AppModel
        let planner = ScriptedModel()
        let sink = ListSink()
        let events = EventList()
        let desktop = PlainDesktop()
        let brain: LiveBrain
        let bridge: LiveBridge
        let queue = BridgeQueue()
        let heldTransport = HeldTransport()
        let heldAudio = FakeAudio()
        let preparation = PreparationTransport()
        private let preparationMarks = PreparationMarks()
        var preparations: [PlanPreparationEvent] { preparationMarks.events }
        var connections: [Connection] = []
        var run: LiveBrainRun!

        init(_ mode: HandsFreeSpeechMode, pendingTimeout: Duration, quietPeriod: Duration,
             allowHold: Bool, prepare: Bool, screen: any LiveFrameSource, transportTimeout: Duration) async {
            backend.savedHandsFreeSpeechMode = mode.rawValue
            backend.preparePlansEarly = prepare
            app = await connectedModel(backend)
            let planner = planner, backend = backend, events = events
            brain = LiveBrain(options: LiveOptions(), key: "fixture", frames: screen, desktop: desktop,
                              sink: PreparedSink(sink: sink), log: nil, onEvent: { [weak backend] event in
                events.add(event)
                backend?.callbacks.last?.onEvent(event)
            }, reader: { request, _, first, line in try await planner.reply(to: request, first: first, line: line) },
                              connect: prepare ? { @Sendable in throw URLError(.cannotConnectToHost) } : nil,
                              recorder: prepare ? SessionRecorder(toggle: app.recording, folder: "/dev/null", trace: nil) : nil)
            if prepare {
                brain.enablePlanPreparation(connect: { [preparation] in preparation.connect() }, prewarm: true,
                                            observe: { [preparationMarks] in preparationMarks.events.append($0) })
            }
            brain.start()
            let queue = queue
            bridge = LiveBridge(gate: brain.gate) { queue.add($0) }
            run = LiveBrainRun(brain: brain, bridge: bridge, screen: LiveScreen(onFailure: {}), takeover: nil,
                               onContinuousLevel: { [weak backend] in backend?.callbacks.last?.onAudioLevel($0) },
                               makeContinuousVoice: { [weak self] _, mode, canCapture, observe in
                let connection = Connection(mode: mode)
                self?.connections.append(connection)
                let audio = GatedContinuousAudio(audio: connection.audio, canCapture: canCapture)
                return ContinuousVoiceInput(audio: audio, socket: connection.socket, classifier: connection.boundary,
                                            mode: mode, timing: .init(minimumInterval: .milliseconds(10),
                                                fallbackDelay: .milliseconds(15), shutdownTimeout: .milliseconds(100),
                                                quietPeriod: quietPeriod, pendingSpeechTimeout: pendingTimeout,
                                                transportProgressTimeout: transportTimeout)) { event in
                    if case .metric(.delta(let offset, _, _)) = event { connection.offsets.append(offset) }
                    if case .metric(.boundaryResult(_, _, let outcome, _)) = event { connection.boundaryOutcomes.append(outcome) }
                    observe(event)
                }
            }, makeVoice: { [heldTransport, heldAudio] target, _, status in
                VoiceInput(target: target, audio: heldAudio, connect: { heldTransport.connect() }, onStatus: status)
            })
            run.listenToTalkKey(apiKey: "fixture", log: nil, mayListen: { allowHold }, notify: { _ in })
            backend.makeRun = { [run] in run! }
            await app.startExecute()
        }

        func deliverBridge() { queue.deliver(to: brain) }

        func startTalk() async throws {
            await app.toggleTalk()
            let connection = try XCTUnwrap(connections.last)
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while connection.socket.sentTypes.isEmpty && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(app.talkPending)
            connection.ready()
            while !app.talking && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(app.talking)
        }

        func close(_ connection: Connection) async {
            connection.socket.push(#"{"type":"session.closed","reason":"close_requested"}"#)
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !connection.socket.closed && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(connection.socket.closed)
        }
    }

    private final class ResultScreen: LiveFrameSource, @unchecked Sendable {
        private let lock = NSLock()
        private var frame = ResultScreen.makeFrame(id: 1, fill: 100)
        var latest: LiveFrame? { lock.withLock { frame } }
        var checkedAt: Double { nowMs() }

        func showResult() { lock.withLock { frame = Self.makeFrame(id: 2, fill: 180) } }

        private static func makeFrame(id: Int, fill: UInt8) -> LiveFrame {
            let baseline = StillScreen().latest!
            return LiveFrame(id: id, jpeg: baseline.jpeg, geometry: baseline.geometry, capturedAt: nowMs(),
                             signature: [UInt8](repeating: fill, count: Signature.columns * Signature.rows))
        }
    }

    @MainActor private final class PreparationMarks {
        var events: [PlanPreparationEvent] = []
    }

    private final class PreparedSink: PreparedInputSink, Sendable {
        let sink: ListSink
        init(sink: ListSink) { self.sink = sink }
        func checkListening() throws {}
        func prepare(_ action: InputAction) throws -> @Sendable () throws -> Void { { try self.sink.perform(action) } }
        func perform(_ action: InputAction) throws { try sink.perform(action) }
    }

    private final class PreparationTransport: @unchecked Sendable {
        private let lock = NSLock()
        private var channels: [Channel] = []
        private var sent: Channel?
        private var sendCount = 0
        var openings: Int { lock.withLock { channels.count } }
        var sends: Int { lock.withLock { sendCount } }
        func connect() -> Channel {
            lock.withLock {
                let channel = Channel(owner: self)
                channels.append(channel)
                return channel
            }
        }
        func complete() { lock.withLock { sent }?.complete() }

        final class Channel: ResponsesChannel, @unchecked Sendable {
            private weak var owner: PreparationTransport?
            private let pipe = AsyncThrowingStream<String, Error>.makeStream()
            private var iterator: AsyncThrowingStream<String, Error>.Iterator
            init(owner: PreparationTransport) {
                self.owner = owner
                iterator = pipe.stream.makeAsyncIterator()
            }
            func opened() async throws {}
            func send(_ text: String) async throws {
                if let owner {
                    owner.lock.withLock {
                        owner.sent = self
                        owner.sendCount += 1
                    }
                }
            }
            func receive() async throws -> String {
                guard let event = try await iterator.next() else { throw ProviderError.streamEnded }
                return event
            }
            func complete() {
                pipe.continuation.yield(#"{"type":"response.output_text.delta","stream_id":"lane-1","item_id":"fixture","content_index":0,"delta":"key cmd+t\ndone\n"}"#)
                pipe.continuation.yield(#"{"type":"response.completed","stream_id":"lane-1","response":{"id":"fixture","status":"completed"}}"#)
                pipe.continuation.finish()
            }
            func close() { pipe.continuation.finish() }
        }
    }

    @MainActor private final class Connection {
        let socket = ScriptedSocket()
        let audio = FakeAudio()
        let boundary = Boundary()
        let mode: ContinuousVoiceInput.TransportMode
        var offsets: [Int] = []
        var boundaryOutcomes: [ContinuousVoiceInput.BoundaryOutcome] = []
        init(mode: ContinuousVoiceInput.TransportMode) { self.mode = mode }
        func ready() {
            if mode == .minimalDelay {
                socket.push(#"{"type":"session.updated","session":{"type":"transcription","audio":{"input":{"format":{"type":"audio/pcm","rate":24000},"transcription":{"model":"gpt-live-transcribe","delay":"minimal"},"turn_detection":null}}}}"#)
            } else {
                socket.push(#"{"type":"session.started"}"#)
            }
        }
        func delta(_ index: Int, _ text: String, item: String = "fixture") {
            var packet: [String: Any] = ["type": "session.input_transcript.delta", "event_id": "sample-\(index)",
                                         "start_ms": index * 100, "end_ms": index * 100 + 99, "delta": text]
            if mode == .minimalDelay {
                packet["type"] = "conversation.item.input_audio_transcription.delta"
                packet["item_id"] = item
            }
            socket.push(String(decoding: try! JSONSerialization.data(withJSONObject: packet), as: UTF8.self))
        }
        func finishAudioItem() {
            audio.feed(Data(repeating: 127, count: 4_800))
            audio.feed(Data(repeating: 0, count: 38_400))
        }
        func reconcileItem(text: String) {
            socket.push(#"{"type":"input_audio_buffer.committed","event_id":"commit","item_id":"fixture"}"#)
            let packet = ["type": "conversation.item.input_audio_transcription.completed", "event_id": "final",
                          "item_id": "fixture", "transcript": text]
            socket.push(String(decoding: try! JSONSerialization.data(withJSONObject: packet), as: UTF8.self))
        }
    }

    private actor Boundary: VoiceBoundaryClassifier {
        var pending: String?
        var waiting: CheckedContinuation<VoiceBoundaryProposal, Never>?
        func classify(_ input: VoiceBoundaryInput) async throws -> VoiceBoundaryProposal {
            await withCheckedContinuation {
                waiting = $0
                pending = input.pending
            }
        }
        func answer(_ kind: VoiceBoundaryProposal.Kind, _ text: String) {
            waiting?.resume(returning: .init(kind: kind, prefix: text))
            waiting = nil
            pending = nil
        }
    }

    private final class FakeAudio: AudioSource, @unchecked Sendable {
        private let pipe = AsyncStream<Data>.makeStream()
        private let lock = NSLock()
        private var stopCount = 0
        private var startCount = 0
        var starts: Int { lock.withLock { startCount } }
        var stops: Int { lock.withLock { stopCount } }
        func start() throws -> AsyncStream<Data> {
            lock.withLock { startCount += 1 }
            return pipe.stream
        }
        func stop() {
            lock.withLock { stopCount += 1 }
            pipe.continuation.finish()
        }
        func feed(_ data: Data = Data([0, 127])) { pipe.continuation.yield(data) }
    }

    private final class HeldTransport: @unchecked Sendable {
        private let lock = NSLock()
        private var opened: [ScriptedSocket] = []
        var sockets: [ScriptedSocket] { lock.withLock { opened } }
        func connect() -> ScriptedSocket {
            let socket = ScriptedSocket()
            socket.push(#"{"type":"session.updated"}"#)
            lock.withLock { opened.append(socket) }
            return socket
        }
    }

    private final class BridgeQueue: @unchecked Sendable {
        private let lock = NSLock()
        private var work: [@MainActor (LiveBrain) -> Void] = []
        func add(_ callback: @escaping @MainActor (LiveBrain) -> Void) { lock.withLock { work.append(callback) } }
        @MainActor func deliver(to brain: LiveBrain) {
            let queued = lock.withLock { defer { work.removeAll() }; return work }
            queued.forEach { $0(brain) }
        }
    }
}
