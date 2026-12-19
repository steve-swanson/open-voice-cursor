import LiveBrain
import MacDesktop
import Providers
import XCTest
import SkySteerCore
@testable import SkySteerApp

/// The talk key from the input monitor to the Mac, offline: real session, voice engine and brain; scripted microphone,
/// transcription, model, screen and sink.
@MainActor final class HoldToTalkTests: XCTestCase {
    private var model: ScriptedModel!, events: EventList!, sink: ListSink!, desk: Desk!, brain: LiveBrain!, bridge: LiveBridge!
    private var run: LiveBrainRun!, keys: KeyEvents!, allowed: Flag!, folder: String!, log: LiveRunLog!

    override func setUp() async throws {
        let (model, events, desk, keys, allowed) = (ScriptedModel(), EventList(), Desk(), KeyEvents(), Flag(true))
        (self.model, self.events, self.desk, self.keys, self.allowed, sink) = (model, events, desk, keys, allowed, ListSink())
        folder = NSTemporaryDirectory() + "hold-\(UUID().uuidString)"
        log = try LiveRunLog(folder: folder)
        brain = LiveBrain(options: LiveOptions(), key: "k", frames: StillScreen(), desktop: PlainDesktop(), sink: sink, log: log,
                          onEvent: { events.add($0) },
                          reader: { request, _, first, line in try await model.reply(to: request, first: first, line: line) })
        brain.start()
        let brain = self.brain!
        bridge = LiveBridge(gate: brain.gate) { work in DispatchQueue.main.async { MainActor.assumeIsolated { work(brain) } } }
        run = LiveBrainRun(brain: brain, bridge: bridge, screen: LiveScreen(onFailure: {}), takeover: nil, makeVoice: { target, _, status in
            var options = VoiceOptions()
            options.reconnectAfter = 0.02
            return VoiceInput(target: target, options: options, audio: desk.microphone(), connect: { try desk.connect() }, onStatus: status)
        })
        run.listenToTalkKey(apiKey: "k", log: log, mayListen: { allowed.isOn }, notify: { keys.add($0) })
        // The connection of the talk key is the first.
        await until { self.desk.sockets.count == 1 }
    }

    override func tearDown() async throws {
        await run.shutdown()
        try? FileManager.default.removeItem(atPath: folder)
    }

    /// Holds the key and speaks, then lets go.
    private func say() async {
        bridge.talk(.pressed)
        await until { self.desk.open == 1 }
        for _ in 0..<6 {
            desk.feed()
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        bridge.talk(.released)
    }

    private func startTask() async {
        brain.submit("Export it")
        await until { self.events.kinds.contains(.command) }
    }

    func testHoldingStartsATaskOnlyOnceTheWordsAreBack() async throws {
        model.script = [["click 20 20"], ["done"]]
        XCTAssertEqual([desk.sockets.count, desk.open], [1, 0], "a session opens a connection but no microphone")
        await say()
        await until { self.desk.commits == 1 && self.desk.open == 0 }
        XCTAssertEqual(model.calls, 0)
        desk.final("a", "Open the report")
        await until { self.events.kinds.contains(.finished) }
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertTrue(model.lastInput.contains("Instruction: Open the report"))
        XCTAssertEqual(keys.statuses, [.speaking, .transcribing, .listening])
        XCTAssertEqual(desk.sockets.count, 1)

        let names = try String(contentsOfFile: log.path, encoding: .utf8).split(separator: "\n").compactMap {
            (try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["event"] as? String
        }
        let order = ["talk_pressed", "talk_released", "talk_final", "text_submitted"]
        XCTAssertEqual(names.filter(order.contains), order)
    }

    func testHeldWordsCorrectTheRunningTask() async {
        model.script = [["wait 3000", "click 100 60"], ["click 20 20"], ["done"]]
        await startTask()
        await say()
        XCTAssertTrue(brain.gate.isSpeaking)
        await until { self.desk.commits == 1 }
        desk.final("a", "No, the folder")
        await until { self.events.kinds.contains(.finished) }
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 20), count: 1)])
        XCTAssertTrue(model.lastInput.contains("New words from the user: No, the folder"))
        XCTAssertFalse(events.kinds.contains(.stopped), "holding the key is no takeover")
    }

    func testATapAHoldWithoutWordsAndAShortcutLeaveTheTaskGoing() async {
        for ending in ["tap", "empty", "shortcut", "shortcut while the connection drops"] {
            try? await tearDown()
            try? await setUp()
            model.script = [["wait 3000", "click 100 60"], ["click 20 20"], ["done"]]
            await startTask()
            switch ending {
            case "tap":
                bridge.talk(.pressed)
                await until { self.brain.gate.isSpeaking }
                bridge.talk(.tapped)
            case "empty":
                await say()
                await until { self.desk.commits == 1 }
                desk.final("a", "")
            case "shortcut while the connection drops":
                bridge.talk(.pressed)
                await until { self.desk.open == 1 }
                desk.sockets[0].drop()
                try? await Task.sleep(nanoseconds: 50_000_000)
                bridge.talk(.cancelled)
                await until { self.desk.sockets.count == 2 }
            default:
                await say(thenCancel: true)
            }
            await until { self.events.kinds.contains(.finished) }
            XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 20), count: 1)], ending)
            XCTAssertFalse(events.kinds.contains(.stopped), ending)
            XCTAssertFalse(model.lastInput.contains("New words"), ending)
            XCTAssertEqual(keys.statuses.contains(.unheard), ending == "empty", ending)
            XCTAssertFalse(keys.statuses.contains(.failed), ending)
            XCTAssertEqual(desk.open, 0, ending)
        }
    }

    private func say(thenCancel: Bool) async {
        bridge.talk(.pressed)
        await until { self.desk.open == 1 }
        bridge.talk(.cancelled)
        bridge.talk(.released)
    }

    func testThePressItselfHoldsInputHoweverLongTheMicrophoneTakes() async {
        for fails in [false, true] {
            if fails {
                try? await tearDown()
                try? await setUp()
            }
            model.script = [["wait 3000", "click 100 60"], ["click 20 20"], ["done"]]
            await startTask()
            let stuck = DispatchSemaphore(value: 0)
            desk.setStuck(stuck, microphoneFails: fails)
            let ticket = brain.gate.ticket
            bridge.talk(.pressed)
            XCTAssertTrue(brain.gate.isSpeaking, "before the call returns")
            XCTAssertEqual(brain.gate.ticket, ticket + 1)
            XCTAssertEqual(desk.open, 0)
            desk.setStuck(nil, microphoneFails: fails)
            stuck.signal()
            bridge.talk(.tapped)
            await until { self.events.kinds.contains(.finished) }
            XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 20), count: 1)], "fails: \(fails)")
            XCTAssertFalse(brain.gate.isSpeaking)
        }
    }

    func testWhileHandsFreeIsOnTheKeyOpensNoSecondMicrophone() async throws {
        try await run.startVoice(apiKey: "k") { _ in }
        bridge.talk(.pressed)
        bridge.talk(.released)
        bridge.talk(.doubleTapped)
        await until { self.keys.toggles == 1 }
        XCTAssertEqual(desk.mostOpen, 1)
        XCTAssertTrue(keys.statuses.isEmpty)
        run.stopVoice()
        // Also after hands-free: what it heard is void from here on, what the key hears is not.
        await until { self.desk.open == 0 }
        model.script = [["done"]]
        await say()
        await until { self.desk.commits == 1 }
        desk.final("a", "Open Notes")
        await until { self.model.calls == 1 }
        XCTAssertEqual(desk.mostOpen, 1)
    }

    func testWhileHandsFreeIsOnThereIsOneConnectionAndAfterwardsTheKeyHasItsOwnAgain() async throws {
        for failed in [false, true] {
            try? await tearDown()
            try? await setUp()
            try await run.startVoice(apiKey: "k") { _ in }
            // Several times as long as a lost connection waits.
            try? await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertEqual(desk.sockets.map(\.isClosed), [true, false])
            if failed { await failHandsFree() } else { run.stopVoice() }
            let all = failed ? 4 : 3
            await until { self.desk.sockets.count == all && self.desk.sockets[1].isClosed }
            XCTAssertEqual(desk.sockets.map(\.isClosed), Array(repeating: true, count: all - 1) + [false])
            XCTAssertEqual(desk.open, 0)
        }
    }

    /// Hands-free turned off and on quickly: the two hand-overs may run in either order, and the older one, cancelled,
    /// ends only itself.
    func testAnOlderHandOverNeverGivesTheKeyBackWhileANewerOneHasIt() async {
        let desk = Desk(), speech = HeldSpeech(bridge: bridge, log: nil)
        let input = VoiceInput(target: speech, audio: desk.microphone(), connect: { try desk.connect() }, onStatus: { _ in })
        let hold = HoldToTalk(input: input, speech: speech, mayListen: { true }, log: nil, notify: { _ in })
        await until { desk.sockets.count == 1 }
        await hold.handOver(to: 2)
        await hold.handOver(to: 1)
        hold.handsFreeEnded(1)
        hold.take(.pressed)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual([desk.sockets.count, desk.mostOpen], [1, 0], "hands-free still has the microphone")
        XCTAssertTrue(desk.sockets[0].isClosed)
        hold.take(.released)
        hold.handsFreeEnded(2)
        await until { desk.sockets.count == 2 }
        hold.take(.pressed)
        await until { desk.open == 1 }
        hold.take(.tapped)
        await until { desk.open == 0 }
        await hold.close()
    }

    /// Turned off, or on again, while it waits for the key to hand over: the key has its own connection again, or the
    /// newer hands-free has the only microphone.
    func testHandsFreeCalledOffWhileItWaitsGivesTheKeyBack() async throws {
        for replaced in [false, true] {
            try? await tearDown()
            try? await setUp()
            let first = Task { try await run.startVoice(apiKey: "k") { _ in } }
            await Task.yield()
            if replaced { try await run.startVoice(apiKey: "k") { _ in } } else { run.stopVoice() }
            do {
                try await first.value
                XCTFail("replaced: \(replaced)")
            } catch {
                XCTAssertTrue(error is CancellationError, "replaced: \(replaced)")
            }
            if replaced {
                XCTAssertEqual([desk.mostOpen, desk.open], [1, 1])
                bridge.talk(.pressed)
                bridge.talk(.released)
                try? await Task.sleep(nanoseconds: 50_000_000)
                XCTAssertEqual(desk.mostOpen, 1, "the key opens no second microphone")
                run.stopVoice()
            }
            await until { self.desk.open == 0 && self.desk.sockets.last?.isClosed == false }
            model.script = [["done"]]
            await say()
            await until { self.desk.commits == 1 }
            desk.final("a", "Open Notes")
            await until { self.model.calls == 1 }
            XCTAssertEqual(desk.mostOpen, 1, "replaced: \(replaced)")
        }
    }

    func testWithoutMicrophoneAccessThereIsNoConnectionBeforeAHoldThatHasIt() async {
        await run.shutdown()
        let desk = Desk(), allowed = Flag(false)
        run = LiveBrainRun(brain: brain, bridge: bridge, screen: LiveScreen(onFailure: {}), takeover: nil, makeVoice: { target, _, status in
            VoiceInput(target: target, audio: desk.microphone(), connect: { try desk.connect() }, onStatus: status)
        })
        run.listenToTalkKey(apiKey: "k", log: log, mayListen: { allowed.isOn }, notify: { _ in })
        bridge.talk(.pressed)
        bridge.talk(.released)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(desk.sockets.count, 0)
        allowed.isOn = true
        bridge.talk(.pressed)
        await until { desk.sockets.count == 1 && desk.open == 1 }
        bridge.talk(.tapped)
        await until { desk.open == 0 }
        XCTAssertFalse(desk.sockets[0].isClosed, "kept for the next hold")
    }

    /// The sentence is let go of and its last word still coming in. It counts once, and there is only ever one microphone.
    func testHandsFreeWaitsForTheLastWordOfAHeldSentence() async throws {
        model.script = [["done"]]
        await say()
        try await run.startVoice(apiKey: "k") { _ in }
        XCTAssertEqual([desk.mostOpen, desk.open, desk.commits, desk.sockets.count], [1, 1, 1, 2])
        XCTAssertFalse(desk.sockets[0].isClosed)
        desk.final("a", "Open the report", on: 0)
        await until { self.model.calls == 1 && self.desk.sockets[0].isClosed }
        XCTAssertTrue(model.lastInput.contains("Instruction: Open the report"))
        XCTAssertEqual(desk.open, 1, "the old connection leaves the new microphone alone")
    }

    func testHandsFreeTakesOverFromAPressAndClosesItsIdleConnection() async throws {
        for pressed in [false, true] {
            try? await tearDown()
            try? await setUp()
            bridge.talk(.pressed)
            await until { self.desk.open == 1 }
            if !pressed { bridge.talk(.tapped) }
            let start = Task { try await run.startVoice(apiKey: "k") { _ in } }
            await Task.yield()
            // While it opens, the key opens nothing either.
            bridge.talk(.pressed)
            bridge.talk(.released)
            try await start.value
            XCTAssertEqual([desk.mostOpen, desk.open, desk.sockets.count], [1, 1, 2], "pressed: \(pressed)")
            XCTAssertTrue(desk.sockets[0].isClosed)
            XCTAssertFalse(brain.gate.isSpeaking)
        }
    }

    func testAHeldSentenceOutlivesHandsFreeAndTheNextPress() async throws {
        model.script = [["done"]]
        await say()
        try await run.startVoice(apiKey: "k") { _ in }
        run.stopVoice()
        await until { self.desk.open == 0 }
        try? await Task.sleep(nanoseconds: 50_000_000)
        await say()
        await until { self.desk.sockets.count == 3 && self.desk.sockets[2].commits == 1 }
        XCTAssertEqual(model.calls, 0)
        desk.final("a", "Open the report", on: 0)
        await until { self.desk.sockets[0].isClosed }
        desk.final("b", "Then save it", on: 2)
        await until { self.model.calls == 1 }
        XCTAssertTrue(model.lastInput.contains("Instruction: Open the report"))
        XCTAssertTrue(model.lastInput.contains("New words from the user: Then save it"))
        XCTAssertFalse(events.kinds.contains(.stopped))
        XCTAssertEqual(desk.mostOpen, 1)
    }

    func testHandsFreeOnceMoreAfterAFailureKeepsAHeldSentence() async throws {
        let failed = Flag(false)
        try await run.startVoice(apiKey: "k") { if $0 == .failed { failed.isOn = true } }
        await failHandsFree()
        await until { failed.isOn }
        model.script = [["wait 3000"], ["done"]]
        await startTask()
        await say()
        await until { self.desk.commits == 1 && self.brain.isAwaitingSpeech }
        try await run.startVoice(apiKey: "k") { _ in }
        desk.final("a", "No, the folder", on: 3)
        await until { self.model.calls == 2 }
        XCTAssertTrue(model.lastInput.contains("New words from the user: No, the folder"))
        XCTAssertFalse(events.kinds.contains(.stopped))
        XCTAssertEqual(desk.mostOpen, 1)
    }

    func testHandsFreeThatFailedGivesTheKeyBack() async throws {
        let failed = Flag(false)
        try await run.startVoice(apiKey: "k") { if $0 == .failed { failed.isOn = true } }
        await failHandsFree()
        await until { failed.isOn }
        bridge.talk(.pressed)
        await until { self.desk.open == 1 }
        bridge.talk(.tapped)
        await until { self.desk.open == 0 }
    }

    /// Hands-free connects again once by itself when its connection is lost between two sentences, not twice.
    private func failHandsFree() async {
        desk.sockets[1].drop()
        await until { self.desk.sockets.count == 3 }
        desk.sockets[2].drop()
    }

    func testOnlyAHoldAsksForTheMicrophone() async {
        allowed.isOn = false
        for gesture in [TalkGesture.pressed, .cancelled, .pressed, .tapped] { bridge.talk(gesture) }
        bridge.talk(.doubleTapped)
        await until { self.keys.toggles == 1 }
        XCTAssertEqual(keys.questions, 0)
        bridge.talk(.pressed)
        bridge.talk(.released)
        await until { self.keys.questions == 1 }
        XCTAssertEqual(desk.mostOpen, 0)
        XCTAssertFalse(brain.gate.isSpeaking)
    }

    func testTheEndOfTheSessionClosesTheHeldMicrophone() async {
        bridge.talk(.pressed)
        await until { self.desk.open == 1 }
        await run.shutdown()
        XCTAssertEqual(desk.open, 0)
        XCTAssertTrue(desk.sockets.allSatisfy(\.isClosed))
        bridge.talk(.pressed)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(desk.open, 0)
    }

    private func until(_ timeout: Double = 5, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Condition not met in time", line: line) }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

/// The capsule's side of the talk key.
@MainActor final class TalkKeyModelTests: XCTestCase {
    private func executing(_ backend: FakeBackend) async -> AppModel {
        let model = await connectedModel(backend)
        await model.startExecute()
        return model
    }

    func testTheCapsuleTellsHoldingFromHandsFree() async {
        let backend = FakeBackend(grants: .executeAndTalk), model = await executing(backend), key = backend.callbacks[0].onTalkKey
        XCTAssertFalse(model.talking || model.holding, "the microphone is off until the user asks")
        XCTAssertEqual(backend.runs[0].voiceStarts, 0)
        XCTAssertNil(model.talkHint)
        key(.voice(.speaking))
        await drainMain()
        XCTAssertTrue(model.holding && model.isBusy && !model.talking)
        XCTAssertEqual(model.hud.phase, .listening)
        key(.voice(.transcribing))
        key(.voice(.unheard))
        key(.voice(.listening))
        await drainMain()
        XCTAssertFalse(model.holding)
        XCTAssertEqual(model.hud.phase, .ready)
        XCTAssertEqual(model.talkHint?.contains("No words heard"), true)

        key(.toggleHandsFree)
        await drainMain()
        XCTAssertTrue(model.talking)
        XCTAssertNil(model.talkHint)
        key(.toggleHandsFree)
        await drainMain()
        XCTAssertFalse(model.talking)
        XCTAssertEqual([backend.runs[0].voiceStarts, backend.runs[0].voiceStops], [1, 1])
    }

    /// The user's key is remembered, and a running session follows a change without ending.
    func testTheTalkKeyIsKeptAndReachesTheRunningSession() async throws {
        let backend = FakeBackend(grants: .executeAndTalk)
        backend.talkKey = .rightOption
        let model = await executing(backend), setting = try XCTUnwrap(backend.liveRequests.last).talkKey
        XCTAssertEqual(setting.key, .rightOption)
        model.talkKey = .leftControl
        XCTAssertEqual([setting.key, backend.talkKey], [.leftControl, .leftControl])
        XCTAssertTrue(model.hasLive)
    }

    func testAHeldSentenceCanBeStoppedWhileItIsTranscribed() async {
        let backend = FakeBackend(grants: .executeAndTalk), model = await executing(backend), key = backend.callbacks[0].onTalkKey
        model.receive(LabEvent(.instruction, run: 1, note: "Open Notes"), generation: model.generation)
        key(.voice(.speaking))
        await drainMain()
        XCTAssertTrue(model.holding && model.canStop)
        key(.voice(.transcribing))
        await drainMain()
        XCTAssertFalse(model.holding)
        XCTAssertTrue(model.canStop)
        XCTAssertEqual(model.hud.phase, .planning)
        model.stop()
        XCTAssertEqual(backend.runs[0].stops, 1)
    }

    func testTheNextThingTheUserDoesClearsTheUnheardHint() async {
        let actions: [(String, @MainActor (AppModel) -> Void)] = [
            ("type", { $0.pauseForTyping() }), ("send", { $0.submitTask("Open Notes") }), ("stop", { $0.stop() }), ("continue", { $0.continueTask() }),
        ]
        for (name, act) in actions {
            let backend = FakeBackend(grants: .executeAndTalk), model = await executing(backend), key = backend.callbacks[0].onTalkKey
            model.receive(LabEvent(.stopped, run: 1, reason: .takeoverClick), generation: model.generation)
            key(.voice(.unheard))
            key(.voice(.listening))
            await drainMain()
            XCTAssertTrue(model.unheard, name)
            act(model)
            XCTAssertFalse(model.unheard, name)
        }
    }

    /// A tap reports no more than that the connection listens.
    func testATapLeavesTheResultOnTheCapsule() async {
        let backend = FakeBackend(grants: .executeAndTalk), model = await executing(backend)
        model.receive(LabEvent(.finished, run: 1, note: "Saved"), generation: model.generation)
        backend.callbacks[0].onTalkKey(.voice(.listening))
        await drainMain()
        XCTAssertEqual(model.hud.phase, .done)
        XCTAssertEqual(model.hud.detail, "Saved")
    }

    func testAHoldWithoutPermissionAsksOnceAndSaysWhatToDo() async {
        for granted in [true, false] {
            let backend = FakeBackend(grants: granted ? .executeAndTalk : .execute), model = await executing(backend)
            backend.callbacks[0].onTalkKey(.needsMicrophone)
            await drainMain()
            XCTAssertEqual(backend.permissionCalls.filter { $0.0 == .microphone }.map(\.1), [true])
            XCTAssertTrue(model.notice?.hasPrefix("Microphone access is \(granted ? "on" : "off")") == true)
            XCTAssertFalse(model.talking)
        }
    }

    func testOnlyARefusedMicrophoneCountsAsRefused() async {
        let backend = FakeBackend(grants: .execute), model = await executing(backend)
        await model.refreshPermissions()
        XCTAssertEqual(model.permissions[.microphone], false)
        XCTAssertFalse(model.wasRefused(.microphone), "never asked for, so the capsule still says how to talk")
        backend.callbacks[0].onTalkKey(.needsMicrophone)
        await drainMain()
        XCTAssertTrue(model.wasRefused(.microphone))
        backend.callbacks[0].onTalkKey(.voice(.speaking))
        await drainMain()
        XCTAssertFalse(model.wasRefused(.microphone), "allowed in System Settings since")
    }

    func testAMicrophoneRefusedBeforeThisLaunchOrTakenAwaySinceIsKnownWithoutAsking() async {
        let backend = FakeBackend(grants: .execute), model = await executing(backend)
        backend.refusedBySystem = [.microphone]
        await model.refreshPermissions()
        XCTAssertTrue(model.wasRefused(.microphone), "the capsule must not say to hold a key that cannot work")
        XCTAssertEqual(backend.permissionCalls.filter { $0.0 == .microphone }.map(\.1), [false], "looked, never asked")
        (backend.refusedBySystem, backend.grants[.microphone]) = ([], true)
        await model.refreshPermissions()
        XCTAssertFalse(model.wasRefused(.microphone))
    }

    func testAHoldThatHasTheMicrophoneEndsTheOpenQuestion() async {
        let (backend, model) = await asking()
        backend.callbacks[0].onTalkKey(.voice(.speaking))
        await drainMain()
        XCTAssertTrue(model.holding)
        XCTAssertFalse(model.talkPending, "allowed in System Settings while macOS still showed the question")
        backend.callbacks[0].onTalkKey(.voice(.listening))
        await drainMain()
        backend.releasePermission()
        await drainMain()
        XCTAssertNil(model.notice, "no late advice about a microphone that already worked")
    }

    /// A model whose first hold made macOS ask for the microphone.
    private func asking() async -> (FakeBackend, AppModel) {
        let backend = FakeBackend(grants: .executeAndTalk), model = await executing(backend)
        backend.holdPermission = .microphone
        backend.callbacks[0].onTalkKey(.needsMicrophone)
        while !backend.isHoldingPermission { await Task.yield() }
        XCTAssertTrue(model.talkPending && model.isBusy)
        return (backend, model)
    }

    func testASecondHoldWhileMacOSAsksStartsNoSecondQuestion() async {
        let (backend, model) = await asking()
        backend.callbacks[0].onTalkKey(.needsMicrophone)
        await drainMain()
        XCTAssertEqual(backend.permissionCalls.filter { $0.0 == .microphone }.count, 1)
        XCTAssertTrue(model.talkPending)
        backend.releasePermission()
        await drainMain()
        XCTAssertFalse(model.talkPending || model.isBusy)
        XCTAssertEqual(model.notice, "Microphone access is on. Hold Right Command and speak.")
    }

    func testHandsFreeTurnedOnWhileMacOSAsksGetsNoLateNotice() async {
        let (backend, model) = await asking()
        await model.toggleTalk()
        XCTAssertFalse(model.talkPending, "the first press takes the question back, as the button says")
        // Only the question of the hold is still held.
        backend.holdPermission = nil
        await model.toggleTalk()
        XCTAssertTrue(model.talking)
        backend.releasePermission()
        await drainMain()
        XCTAssertTrue(model.talking)
        XCTAssertNil(model.notice)
    }

    func testEndingTheSessionWhileMacOSAsksLeavesNothingBehind() async {
        let (backend, model) = await asking()
        model.endSession()
        XCTAssertFalse(model.talkPending || model.isBusy)
        backend.releasePermission()
        await drainMain()
        XCTAssertNil(model.notice)
        XCTAssertFalse(model.talkPending || model.talking)
    }

    func testTheKeyOfAnOldSessionChangesNothing() async {
        let backend = FakeBackend(grants: .executeAndTalk), model = await executing(backend), old = backend.callbacks[0].onTalkKey
        old(.voice(.speaking))
        await drainMain()
        model.endSession()
        XCTAssertFalse(model.holding)
        old(.voice(.speaking))
        old(.toggleHandsFree)
        await drainMain()
        XCTAssertFalse(model.holding || model.talking)
        XCTAssertEqual(model.hud.phase, .ready)
    }
}

/// An answer on the screen and the next instruction spoken: real app state, session, voice engine and brain. No window
/// is made; the desktop has the bubble in its list for as long as the answer is shown.
@MainActor final class TalkAfterAnswerTests: XCTestCase {
    /// The bubble covers the app.
    private final class BubbleDesktop: LiveDesktop {
        private let app = PlainDesktop()
        weak var model: AppModel?
        func target(at point: CGPoint) -> LiveTarget { app.target(at: point) }
        func focus() -> LiveTarget { app.focus() }
        func focusedElement() -> ElementRef? { app.focusedElement() }
        func display() -> CGRect { app.display() }
        func frontApp() -> (pid: Int32, bundleID: String?)? { app.frontApp() }
        func bundleID(pid: Int32) -> String? { app.bundleID(pid: pid) }
        func windows() -> [WindowStamp] {
            let bubble = WindowStamp(id: 9, pid: getpid(), bounds: CGRect(x: 0, y: 0, width: 200, height: 100), isOwn: true, layer: 25)
            return (model?.hud.phase == .answered ? [bubble] : []) + app.windows()
        }
        var secureInput: Bool { false }
        var ownsKeyboard: Bool { false }
        func text(of field: ElementRef) -> String? { nil }
        func apps() -> [String] { [] }
        func openApp(_ name: String, commit: (() -> Void) throws -> Void) async throws {}
    }

    private let script = ScriptedModel(), events = EventList(), sink = ListSink(), desk = Desk(), desktop = BubbleDesktop()
    private var model: AppModel!, bridge: LiveBridge!

    override func setUp() async throws {
        let backend = FakeBackend(grants: .executeAndTalk)
        backend.makeRun = { [unowned self, unowned backend] in
            let (script, events, desk, callbacks) = (script, events, desk, backend.callbacks[0])
            let brain = LiveBrain(options: LiveOptions(), key: "k", frames: StillScreen(), desktop: desktop, sink: sink, log: nil,
                                  onEvent: { events.add($0); callbacks.onEvent($0) },
                                  reader: { request, _, first, line in try await script.reply(to: request, first: first, line: line) })
            brain.start()
            bridge = LiveBridge(gate: brain.gate) { work in DispatchQueue.main.async { MainActor.assumeIsolated { work(brain) } } }
            let run = LiveBrainRun(brain: brain, bridge: bridge, screen: LiveScreen(onFailure: {}), takeover: nil, makeVoice: { target, _, status in
                VoiceInput(target: target, audio: desk.microphone(), connect: { try desk.connect() }, onStatus: status)
            })
            run.listenToTalkKey(apiKey: "k", log: nil, mayListen: { true }, notify: callbacks.onTalkKey)
            return run
        }
        model = await connectedModel(backend)
        await model.startExecute()
        desktop.model = model
    }

    override func tearDown() async throws {
        model.endSession()
        await drainMain()
    }

    private func until(line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline { return XCTFail("Condition not met in time", line: line) }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func showAnswer(then next: [[String]]) async {
        script.script = [["answer " + String(repeating: "Line\\n", count: 30)]] + next
        model.submitTask("Summarize this")
        await until { self.model.hud.phase == .answered }
    }

    private func say() async {
        bridge.talk(.pressed)
        await until { self.desk.open == 1 }
        desk.feed()
        await until { self.model.holding }
        for _ in 0..<4 { desk.feed() }
        bridge.talk(.released)
        await until { self.desk.commits == 1 && !self.model.holding }
        XCTAssertEqual(model.hud.phase, .answered, "it can be read while asking about it")
    }

    func testTheFirstCommandsOfASpokenTaskAreNotRefused() async {
        await showAnswer(then: [["type hello", "click 100 60"], ["done"]])
        await say()
        desk.final("a", "Write hello")
        await until { self.events.kinds.contains(.finished) }
        XCTAssertFalse(events.kinds.contains(.rejected), "\(events.all.compactMap(\.reason))")
        XCTAssertEqual(sink.actions, [.text("hello"), .click(CGPoint(x: 100, y: 60), count: 1)])
    }

    func testSpeechWithoutWordsLeavesTheAnswer() async {
        await showAnswer(then: [])
        await say()
        desk.final("a", "")
        await until { self.model.unheard }
        await drainMain()
        XCTAssertEqual(model.hud.phase, .answered)
        XCTAssertEqual(script.calls, 1)
    }
}

// MARK: Scripted parts

/// Hands out microphones and connections, and knows how many microphones are open.
private final class Desk: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [DeskSocket] = [], inputs: [ObjectIdentifier: AsyncStream<Data>.Continuation] = [:], most = 0
    var sockets: [DeskSocket] { lock.withLock { made } }
    var open: Int { lock.withLock { inputs.count } }
    var mostOpen: Int { lock.withLock { most } }
    var commits: Int { sockets.reduce(0) { $0 + $1.commits } }

    func microphone() -> any AudioSource { DeskMicrophone(desk: self) }
    private var stuck: DispatchSemaphore?, fails = false
    /// The next microphone waits, and then may not open.
    func setStuck(_ semaphore: DispatchSemaphore?, microphoneFails: Bool) { lock.withLock { (stuck, fails) = (semaphore, microphoneFails) } }
    func waitForMicrophone() throws {
        let (stuck, fails) = lock.withLock { (self.stuck, self.fails) }
        stuck?.wait()
        if fails { throw ProviderError.invalidConfig("No microphone.") }
    }
    func connect() throws -> any TranscriptionSocket {
        let socket = DeskSocket()
        socket.push(#"{"type":"session.updated"}"#)
        lock.withLock { made.append(socket) }
        return socket
    }
    func set(_ id: ObjectIdentifier, _ input: AsyncStream<Data>.Continuation?) {
        lock.withLock {
            inputs[id]?.finish()
            inputs[id] = input
            most = max(most, inputs.count)
        }
    }
    /// 50 ms of sound for every open microphone.
    func feed() { lock.withLock { inputs.values.forEach { $0.yield(Data(repeating: 20, count: 2400)) } } }
    func final(_ id: String, _ text: String, on index: Int? = nil) {
        let socket = index.map { sockets[$0] } ?? sockets.last
        socket?.push(#"{"type":"input_audio_buffer.committed","item_id":"\#(id)"}"#)
        socket?.push(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"\#(id)","transcript":"\#(text)"}"#)
    }
}

private final class DeskMicrophone: AudioSource, @unchecked Sendable {
    private let desk: Desk
    init(desk: Desk) { self.desk = desk }
    func start() throws -> AsyncStream<Data> {
        try desk.waitForMicrophone()
        let (stream, input) = AsyncStream<Data>.makeStream()
        desk.set(ObjectIdentifier(self), input)
        return stream
    }
    func stop() { desk.set(ObjectIdentifier(self), nil) }
}

private final class DeskSocket: TranscriptionSocket, @unchecked Sendable {
    private let inner = ScriptedSocket(), lock = NSLock()
    private var count = 0, closed = false
    var commits: Int { lock.withLock { count } }
    var isClosed: Bool { lock.withLock { closed } }
    func push(_ text: String) { inner.push(text) }
    func drop() { inner.drop() }
    func send(_ text: String) async throws { if text.contains("input_audio_buffer.commit") { lock.withLock { count += 1 } } }
    func receive() async throws -> String { try await inner.receive() }
    func close() {
        lock.withLock { closed = true }
        inner.close()
    }
}

private final class KeyEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [TalkKeyEvent] = []
    func add(_ event: TalkKeyEvent) { lock.withLock { list.append(event) } }
    private var all: [TalkKeyEvent] { lock.withLock { list } }
    var statuses: [VoiceStatus] { all.compactMap { if case .voice(let status) = $0 { return status } else { return nil } } }
    var toggles: Int { all.filter { if case .toggleHandsFree = $0 { return true } else { return false } }.count }
    var questions: Int { all.filter { if case .needsMicrophone = $0 { return true } else { return false } }.count }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ value: Bool) { self.value = value }
    var isOn: Bool { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
}
