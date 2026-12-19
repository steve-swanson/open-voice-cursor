import XCTest
@testable import SkySteerApp

@MainActor final class HandsFreeSpeechModeTests: XCTestCase {
    func testMissingAndUnknownPreferencesUseStandardSpeech() {
        let backend = FakeBackend()
        XCTAssertEqual(AppModel(backend: backend).handsFreeSpeechMode, .transcribe)
        XCTAssertNil(backend.savedHandsFreeSpeechMode)

        backend.savedHandsFreeSpeechMode = "unknown-mode"
        let model = AppModel(backend: backend)
        XCTAssertEqual(model.handsFreeSpeechMode, .transcribe)
        XCTAssertFalse(model.talking)
    }

    func testChoicesPersistAcrossLaunchesWithoutStartingVoiceOrChangingTalkKey() {
        let backend = FakeBackend()
        backend.talkKey = .rightOption
        let model = AppModel(backend: backend)
        let planningModel = model.draft.model

        for (mode, rawValue) in [
            (HandsFreeSpeechMode.live, "gpt-live-1.2"),
            (.liveWithDecisions, "gpt-live-1.2-with-decisions"),
            (.transcribe, "gpt-transcribe"),
        ] {
            model.setHandsFreeSpeechMode(mode)
            XCTAssertEqual(model.handsFreeSpeechMode, mode)
            XCTAssertEqual(backend.savedHandsFreeSpeechMode, rawValue)
            let restored = AppModel(backend: backend)
            XCTAssertEqual(restored.handsFreeSpeechMode, mode)
            XCTAssertEqual(restored.talkKey, .rightOption)
            XCTAssertEqual(restored.draft.model, planningModel)
            XCTAssertFalse(restored.talking)
            XCTAssertFalse(restored.talkPending)
        }
        XCTAssertEqual(backend.keyReads, 0)
        XCTAssertTrue(backend.permissionCalls.isEmpty)
        XCTAssertEqual(backend.visionCalls, 0)
        XCTAssertTrue(backend.primedModels.isEmpty)
        XCTAssertTrue(backend.liveRequests.isEmpty)
    }

    func testChangingModeIsBlockedWhileStartingAndDuringExecute() async {
        let backend = FakeBackend(grants: .executeAndTalk)
        let model = await connectedModel(backend)
        model.setHandsFreeSpeechMode(.live)
        backend.holdLive = true
        let starting = Task { await model.startExecute() }
        while !backend.isHoldingLive { await Task.yield() }
        XCTAssertTrue(model.starting)
        XCTAssertFalse(model.canChangeHandsFreeSpeechMode)
        model.setHandsFreeSpeechMode(.transcribe)
        XCTAssertEqual(model.handsFreeSpeechMode, .live)

        backend.releaseLive()
        let started = await starting.value
        XCTAssertTrue(started)
        XCTAssertFalse(model.talking)
        XCTAssertEqual(backend.runs[0].voiceStarts, 0)
        XCTAssertFalse(model.canChangeHandsFreeSpeechMode)
        model.setHandsFreeSpeechMode(.liveWithDecisions)
        XCTAssertEqual(model.handsFreeSpeechMode, .live)
        XCTAssertEqual(backend.savedHandsFreeSpeechMode, HandsFreeSpeechMode.live.rawValue)

        model.endSession()
        XCTAssertTrue(model.canChangeHandsFreeSpeechMode)
        model.setHandsFreeSpeechMode(.transcribe)
        XCTAssertEqual(model.handsFreeSpeechMode, .transcribe)
    }

    func testReturningToOpenAIRestoresItsSavedChoice() {
        let backend = FakeBackend()
        let model = AppModel(backend: backend)
        model.setHandsFreeSpeechMode(.liveWithDecisions)
        model.draft.provider = .local
        XCTAssertNil(model.handsFreeSpeechMode)
        XCTAssertEqual(backend.keyReads, 0)

        model.draft.provider = .openAI
        XCTAssertEqual(model.handsFreeSpeechMode, .liveWithDecisions)
        XCTAssertFalse(model.talking)
        XCTAssertTrue(backend.liveRequests.isEmpty)
    }
}
