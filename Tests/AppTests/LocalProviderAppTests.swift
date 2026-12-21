import LiveBrain
import Providers
import SwiftUI
import XCTest
@testable import SkySteerApp

@MainActor final class LocalProviderAppTests: XCTestCase {
    /// Amendment A: with Local selected, Open Voice Cursor never reads an OpenAI key (Keychain or env),
    /// never primes, never starts voice (even if an OpenAI key exists), and keeps typing working.
    func testLocalNeverReadsOpenAIKeyPrimesOrStartsVoiceEvenWhenOpenAIKeyExists() async {
        let backend = FakeBackend(environment: ["OPENAI_API_KEY": "sk-env-secret"], grants: .executeAndTalk)
        backend.keychain = "sk-keychain-secret"
        backend.savedProvider = "local"
        backend.savedHandsFreeSpeechMode = HandsFreeSpeechMode.liveWithDecisions.rawValue
        backend.savedLocalPort = "11434"
        backend.savedLocalModel = "qwen2.5-vl"
        backend.detectedCoordinates = .thousandths

        let model = AppModel(backend: backend)
        model.loadSavedKey()

        XCTAssertEqual(backend.keyReads, 0, "local launch must never touch the Keychain")
        XCTAssertEqual(model.draft.key, "")
        XCTAssertNil(model.draft.resolvedKey(environment: model.environment), "local must ignore OPENAI_API_KEY")
        XCTAssertFalse(model.supportsVoice)
        XCTAssertNil(model.handsFreeSpeechMode)
        XCTAssertFalse(model.canChangeHandsFreeSpeechMode)
        model.setHandsFreeSpeechMode(.transcribe)
        XCTAssertEqual(backend.savedHandsFreeSpeechMode, HandsFreeSpeechMode.liveWithDecisions.rawValue)
        XCTAssertNil(model.detectedLocalCoordinates)

        await model.verifyModel()
        XCTAssertEqual(model.vision, .passed)
        XCTAssertEqual(model.detectedLocalCoordinates, .thousandths)
        XCTAssertEqual(backend.savedLocalCoordinates, "thousandths")
        XCTAssertEqual(backend.visionCalls, 1)
        XCTAssertTrue(backend.primedModels.isEmpty, "local skips warm-up")

        let started = await model.startExecute()
        XCTAssertTrue(started)
        let liveConfig = backend.liveRequests.last?.config
        XCTAssertEqual(liveConfig?.provider, .local(port: 11434))
        XCTAssertEqual(liveConfig?.model, "qwen2.5-vl")
        XCTAssertEqual(liveConfig?.coordinates, .thousandths)
        XCTAssertNil(liveConfig?.apiKey)
        if let liveConfig {
            let profile = LiveOptions(config: liveConfig).profile
            XCTAssertEqual(profile, .local(coordinates: .thousandths))
        }

        model.primeForTask()
        XCTAssertTrue(backend.primedModels.isEmpty, "local never primes on task start")

        // Voice stays off with a clear notice, even though an OpenAI key exists in env + Keychain.
        await model.toggleTalk()
        XCTAssertFalse(model.talking)
        XCTAssertEqual(backend.runs[0].voiceStarts, 0)
        XCTAssertEqual(model.notice, AppModel.localVoiceNotice)

        // Holding/double-tapping the talk key reports unavailable without starting voice.
        model.dismissNotice()
        backend.callbacks[0].onTalkKey(.unavailable)
        await drainMain()
        XCTAssertEqual(model.notice, AppModel.localVoiceNotice)

        // Typing works normally.
        model.submitTask("Open Notes")
        XCTAssertEqual(backend.runs[0].submits, ["Open Notes"])
        XCTAssertEqual(backend.keyReads, 0)
        XCTAssertFalse(backend.permissionCalls.contains { $0.0 == .microphone })
    }

    /// Changing provider, port, or model name invalidates the check, drops the detected coordinate unit,
    /// ends any running session, and cancels and drops an in-flight check.
    func testChangingLocalSettingsInvalidatesCheckDropsDetectedUnitEndsSessionAndDropsLateCallbacks() async {
        let mutations: [(String, (AppModel) -> Void)] = [
            ("provider", { $0.draft.provider = .openAI }),
            ("port", { $0.draft.localPort = "9000" }),
            ("model", { $0.draft.localModel = "other-vl" }),
        ]
        for (name, mutate) in mutations {
            let backend = FakeBackend(grants: .execute)
            backend.savedProvider = "local"
            backend.savedLocalPort = "8080"
            backend.savedLocalModel = "qwen-vl"
            backend.detectedCoordinates = .thousandths

            let model = AppModel(backend: backend)
            await model.verifyModel()
            XCTAssertEqual(model.vision, .passed, name)
            XCTAssertEqual(model.detectedLocalCoordinates, .thousandths, name)
            XCTAssertEqual(backend.savedLocalCoordinates, "thousandths", name)
            await model.startExecute()
            XCTAssertEqual(model.mode, .live, name)

            mutate(model)
            await drainMain()
            XCTAssertEqual(model.vision, .unchecked, "\(name) invalidates check")
            XCTAssertNil(model.detectedLocalCoordinates, "\(name) drops detected coordinates")
            XCTAssertNil(backend.savedLocalCoordinates, "\(name) clears persisted coordinates")
            XCTAssertEqual(model.mode, .idle, "\(name) ends running session")
            XCTAssertEqual(backend.runs[0].shutdowns, 1, "\(name) shuts down old run")

            // Late callback from an in-flight check must be cancelled and dropped after mutation.
            let backend2 = FakeBackend(grants: .execute)
            backend2.savedProvider = "local"
            backend2.savedLocalPort = "8080"
            backend2.savedLocalModel = "qwen-vl"
            backend2.detectedCoordinates = .thousandths
            backend2.holdVision = true
            let model2 = AppModel(backend: backend2)
            let checking = Task { await model2.verifyModel() }
            while backend2.heldVisionChecks == 0 { await Task.yield() }
            XCTAssertEqual(model2.vision, .checking, name)

            mutate(model2)
            XCTAssertEqual(model2.vision, .unchecked, "\(name) resets in-flight check")
            XCTAssertEqual(backend2.cancelledVisionChecks, 1, "\(name) cancels in-flight check")
            backend2.releaseVision(nil)
            await checking.value
            XCTAssertEqual(model2.vision, .unchecked, "\(name) drops late check completion")
            XCTAssertNil(model2.detectedLocalCoordinates, "\(name) never stores unit from a late check")
            XCTAssertNil(backend2.savedLocalCoordinates, "\(name) never persists unit from a late check")
        }
    }

    func testDetectedCoordinateUnitReachesTaskProfileAndIsNotTrustedBeforeCheck() async {
        let backend = FakeBackend(grants: .execute)
        backend.savedProvider = "local"
        backend.savedLocalPort = "8080"
        backend.savedLocalModel = "qwen-vl"
        // A leftover value from an earlier launch must not be trusted before Check Model passes.
        backend.savedLocalCoordinates = "thousandths"
        backend.detectedCoordinates = .pixels

        let model = AppModel(backend: backend)
        XCTAssertNil(model.detectedLocalCoordinates)
        XCTAssertFalse(model.canStart)
        let startedBeforeCheck = await model.startExecute()
        XCTAssertFalse(startedBeforeCheck)
        XCTAssertTrue(backend.liveRequests.isEmpty)

        await model.verifyModel()
        XCTAssertEqual(model.detectedLocalCoordinates, .pixels)
        XCTAssertEqual(backend.savedLocalCoordinates, "pixels")
        let startedPixels = await model.startExecute()
        XCTAssertTrue(startedPixels)
        XCTAssertEqual(backend.liveRequests.last?.config.coordinates, .pixels)
        if let config = backend.liveRequests.last?.config {
            XCTAssertEqual(LiveOptions(config: config).profile, .local(coordinates: .pixels))
        }

        // Changing the model name drops the previous model's unit; a new check detects the new model's unit.
        model.draft.localModel = "qwen3-vl"
        XCTAssertNil(model.detectedLocalCoordinates)
        XCTAssertNil(backend.savedLocalCoordinates)
        XCTAssertFalse(model.canStart)

        backend.detectedCoordinates = .thousandths
        await model.verifyModel()
        XCTAssertEqual(model.detectedLocalCoordinates, .thousandths)
        XCTAssertEqual(backend.savedLocalCoordinates, "thousandths")
        let startedThousandths = await model.startExecute()
        XCTAssertTrue(startedThousandths)
        XCTAssertEqual(backend.liveRequests.last?.config.coordinates, .thousandths)
        if let config = backend.liveRequests.last?.config {
            XCTAssertEqual(LiveOptions(config: config).profile, .local(coordinates: .thousandths))
        }
    }

    func testStartingASecondLocalCheckCancelsTheFirst() async {
        let backend = FakeBackend(grants: .execute)
        backend.savedProvider = "local"
        backend.savedLocalPort = "8080"
        backend.savedLocalModel = "qwen-vl"
        backend.holdVision = true

        let model = AppModel(backend: backend)
        let first = Task { await model.verifyModel() }
        while backend.heldVisionChecks < 1 { await Task.yield() }
        XCTAssertEqual(backend.cancelledVisionChecks, 0)

        backend.detectedCoordinates = .thousandths
        let second = Task { await model.verifyModel() }
        while backend.heldVisionChecks < 2 { await Task.yield() }
        XCTAssertEqual(backend.cancelledVisionChecks, 1, "starting a second check must cancel the first")

        backend.releaseVision(nil)
        await first.value
        XCTAssertEqual(model.vision, .checking, "first check result is dropped")
        XCTAssertNil(model.detectedLocalCoordinates)

        backend.releaseVision(nil)
        await second.value
        XCTAssertEqual(model.vision, .passed)
        XCTAssertEqual(model.detectedLocalCoordinates, .thousandths)
        XCTAssertEqual(backend.savedLocalCoordinates, "thousandths")
    }

    func testLocalDefaultsPersistAndValidatePortAndModel() {
        let backend = FakeBackend()
        let model = AppModel(backend: backend)
        model.draft.provider = .local
        model.draft.localPort = "11434"
        model.draft.localModel = "llava"

        XCTAssertEqual(backend.savedProvider, "local")
        XCTAssertEqual(backend.savedLocalPort, "11434")
        XCTAssertEqual(backend.savedLocalModel, "llava")

        let restored = AppModel(backend: backend)
        XCTAssertEqual(restored.draft.provider, .local)
        XCTAssertEqual(restored.draft.localPort, "11434")
        XCTAssertEqual(restored.draft.localModel, "llava")

        for badPort in ["", "0", "-1", "65536", "70000", "abc", "8080/v1"] {
            restored.draft.localPort = badPort
            XCTAssertEqual(restored.draft.config(environment: [:]), .failure(.invalidLocalPort), badPort)
        }
        // A bad port is still reported as a port problem even when the model field is empty.
        restored.draft.localPort = "0"
        restored.draft.localModel = ""
        XCTAssertEqual(restored.draft.config(environment: [:]), .failure(.invalidLocalPort))

        restored.draft.localPort = "8080"
        restored.draft.localModel = "  "
        XCTAssertEqual(restored.draft.config(environment: [:]), .failure(.missingLocalModel))

        // Validation failures from ProviderConfig.validate() report the actual problem, not missingLocalModel.
        for badModel in ["model\nname", String(repeating: "m", count: 201)] {
            restored.draft.localModel = badModel
            let result = restored.draft.config(environment: [:])
            XCTAssertNotEqual(result, .failure(.missingLocalModel), badModel)
            XCTAssertEqual(result, .failure(.invalidConfig("The model name is empty or not valid.")), badModel)
        }
    }

    func testHUDPresentationHidesHoldHintWhenVoiceUnavailable() {
        let idle = HUDPresentation.make(
            hud: HUDState(),
            mode: .live,
            starting: false,
            talking: false,
            holding: false,
            talkPending: false,
            microphoneRefused: false,
            voiceAvailable: false,
            isRecording: false,
            notice: nil,
            talkHint: nil,
            talkKeyName: "Right Command",
            typing: false,
            answerOpen: false,
            canContinue: false,
            hovered: nil
        )
        XCTAssertNil(idle.bubble, "local mode does not prompt to hold the talk key")

        let hovered = HUDPresentation.controlHint(
            .microphone,
            hud: HUDState(),
            talking: false,
            holding: false,
            talkPending: false,
            voiceAvailable: false,
            talkKeyName: "Right Command"
        )
        XCTAssertEqual(hovered, AppModel.localVoiceNotice)
    }

    func testDrawsConnectViewForLocalModel() async throws {
        let backend = FakeBackend(grants: .execute)
        backend.savedProvider = "local"
        backend.savedLocalPort = "8080"
        backend.savedLocalModel = "qwen2.5-vl"
        let model = AppModel(backend: backend)
        await model.refreshPermissions()
        for dark in [false, true] {
            let size = try render(ConnectView(model: model, start: {}), dark: dark,
                                  name: "setup-local-\(dark ? "dark" : "light")")
            XCTAssertEqual(size.width, 460)
            XCTAssertLessThan(size.height, 700)
        }
    }
}
