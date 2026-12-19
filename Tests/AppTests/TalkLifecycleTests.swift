import LiveBrain
import Providers
import XCTest
import SkySteerCore
@testable import SkySteerApp

/// Each press of Talk has its own microphone. What an older one still delivers never reaches a newer one.
@MainActor final class TalkLifecycleTests: XCTestCase {
    private let grants: [Permission: Bool] = .executeAndTalk

    private func executing(_ backend: FakeBackend) async -> AppModel {
        let model = await connectedModel(backend)
        await model.startExecute()
        return model
    }

    // MARK: Late results in the app

    func testLateStatusOfAnOldMicrophoneDoesNotTouchTheNewOne() async {
        for late in [VoiceStatus.off, .failed, .transcribing] {
            let backend = FakeBackend(grants: grants), model = await executing(backend), run = backend.runs[0]
            await model.toggleTalk()
            await model.toggleTalk()
            await model.toggleTalk()
            run.statuses[1](.listening)
            await drainMain()
            let notice = model.notice
            run.statuses[0](late)
            await drainMain()
            XCTAssertTrue(model.talking, "\(late)")
            XCTAssertEqual(model.hud.phase, .listening, "\(late)")
            XCTAssertEqual(model.notice, notice, "\(late)")

            run.statuses[1](.off)
            await drainMain()
            XCTAssertFalse(model.talking, "the current one still reports")
        }
    }

    func testAnOldStartThatFailsLateDoesNotTouchTheNewOne() async {
        let backend = FakeBackend(grants: grants), model = await executing(backend), run = backend.runs[0]
        run.holdVoice = true
        let first = Task { await model.toggleTalk() }
        while run.heldVoices.count < 1 { await Task.yield() }
        await model.toggleTalk()
        XCTAssertFalse(model.talking)
        XCTAssertEqual(run.voiceStops, 1, "closed before the press returns")
        let second = Task { await model.toggleTalk() }
        while run.heldVoices.count < 2 { await Task.yield() }
        let notice = model.notice
        run.voiceError = Rejection.unavailable
        run.heldVoices[0].resume()
        await first.value
        XCTAssertTrue(model.talking)
        XCTAssertEqual(model.notice, notice)
        run.voiceError = nil
        run.heldVoices[1].resume()
        await second.value
        XCTAssertTrue(model.talking)
    }

    func testNothingThatReplacesTalkLetsAWaitingPermissionOpenIt() async {
        let changes: [(String, @MainActor (AppModel) async -> Void)] = [
            ("press again", { await $0.toggleTalk() }),
            ("end", { $0.endSession() }), ("forget", { $0.forgetKey() }),
        ]
        for (name, change) in changes {
            let backend = FakeBackend(grants: grants), model = await executing(backend)
            backend.holdPermission = .microphone
            let talk = Task { await model.toggleTalk() }
            while !backend.isHoldingPermission { await Task.yield() }
            XCTAssertTrue(model.talkPending)
            XCTAssertFalse(model.talking, "the microphone is not open yet")
            await change(model)
            XCTAssertFalse(model.talkPending, name)
            backend.releasePermission()
            await talk.value
            XCTAssertFalse(model.talking, name)
            XCTAssertEqual(backend.runs[0].voiceStarts, 0, name)
        }
    }

    func testTypingLeavesTalkOnAndAStopToo() async {
        let backend = FakeBackend(grants: grants), model = await executing(backend), run = backend.runs[0]
        await model.toggleTalk()
        model.submitTask("Open Notes.")
        model.stop()
        XCTAssertTrue(model.talking)
        XCTAssertEqual(run.submits, ["Open Notes."])
        XCTAssertEqual([run.voiceStarts, run.voiceStops], [1, 0], "neither closed nor opened again")
    }

    // MARK: Real session, scripted microphone

    private func makeRun(_ room: Room, _ model: ScriptedModel = ScriptedModel(), events: EventList = EventList()) -> LiveBrainRun {
        let brain = LiveBrain(options: LiveOptions(), key: "k", frames: StillScreen(), desktop: PlainDesktop(), sink: ListSink(), log: nil,
                              onEvent: { events.add($0) },
                              reader: { request, _, first, line in try await model.reply(to: request, first: first, line: line) })
        brain.start()
        let bridge = LiveBridge(gate: brain.gate) { work in DispatchQueue.main.async { MainActor.assumeIsolated { work(brain) } } }
        return LiveBrainRun(brain: brain, bridge: bridge, screen: LiveScreen(onFailure: {}), takeover: nil, makeVoice: { target, _, status in
            VoiceInput(target: target, audio: room.microphone(), connect: { ScriptedSocket() }, onStatus: status)
        })
    }

    private func settle() async {
        await drainMain()
        try? await Task.sleep(nanoseconds: 80_000_000)
        await drainMain()
    }

    func testOffAndOnAgainKeepsTheNewMicrophoneOpen() async {
        let room = Room(), backend = FakeBackend(grants: grants)
        let run = makeRun(room)
        backend.makeRun = { run }
        let model = await executing(backend)
        await model.toggleTalk()
        for _ in 0..<3 {
            await model.toggleTalk()
            await model.toggleTalk()
        }
        await settle()
        XCTAssertTrue(model.talking)
        XCTAssertEqual(room.open, [4])
        XCTAssertEqual(room.mostOpen, 1, "never two at once")

        await model.toggleTalk()
        await settle()
        XCTAssertFalse(model.talking)
        XCTAssertEqual(room.open, [])
        model.endSession()
        await settle()
    }

    func testAStartWaitingForTheOldMicrophoneStaysClosedAfterACloseOrTypedWords() async throws {
        let closes: [(String, @MainActor (LiveBrainRun) async -> Void)] = [
            ("stop", { $0.stopVoice() }), ("end", { await $0.shutdown() }),
        ]
        for (name, close) in closes {
            let room = Room(), run = makeRun(room)
            try await run.startVoice(apiKey: "k") { _ in }
            let next = Task { try await run.startVoice(apiKey: "k") { _ in } }
            await Task.yield()
            await close(run)
            let result = await next.result
            await settle()
            XCTAssertThrowsError(try result.get(), name)
            XCTAssertEqual(room.open, [], name)
            XCTAssertLessThanOrEqual(room.mostOpen, 1, name)
            await run.shutdown()
        }
    }

    func testATypedTaskKeepsTheMicrophoneOpen() async throws {
        let room = Room(), model = ScriptedModel(), events = EventList()
        let run = makeRun(room, model, events: events)
        try await run.startVoice(apiKey: "k") { _ in }
        run.submit("Open Notes")
        await settle()
        XCTAssertEqual(room.open, [1], "the microphone the user opened stays open")
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(model.lastInput.contains("Instruction: Open Notes"))
        await run.shutdown()
        XCTAssertEqual(room.open, [])
    }

    func testSpeakingBeforeATypedTaskStartsDoesNotLoseIt() async throws {
        let events = EventList(), model = ScriptedModel()
        let brain = LiveBrain(options: LiveOptions(), key: "k", frames: StillScreen(), desktop: PlainDesktop(), sink: ListSink(), log: nil,
                              onEvent: { events.add($0) },
                              reader: { request, _, first, line in try await model.reply(to: request, first: first, line: line) })
        brain.start()
        let bridge = LiveBridge(gate: brain.gate) { work in DispatchQueue.main.async { MainActor.assumeIsolated { work(brain) } } }
        let run = LiveBrainRun(brain: brain, bridge: bridge, screen: LiveScreen(onFailure: {}), takeover: nil)
        run.submit("Open Notes")
        bridge.setHearing(true)
        let sentence = try XCTUnwrap(bridge.holdForSpeech())
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.calls, 0, "waits for the rest")
        XCTAssertTrue(bridge.submit("Then write hello", stillSpeaking: false, ticket: sentence))
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(model.lastInput.contains("Instruction: Open Notes"))
        XCTAssertTrue(model.lastInput.contains("New words from the user: Then write hello"))
        await run.shutdown()
    }
}

/// Hands out numbered microphones and knows which are open.
private final class Room: @unchecked Sendable {
    private let lock = NSLock()
    private var made = 0, live: Set<Int> = [], most = 0
    var open: Set<Int> { lock.withLock { live } }
    var mostOpen: Int { lock.withLock { most } }
    func microphone() -> any AudioSource { lock.withLock { made += 1; return RoomMicrophone(room: self, id: made) } }
    func set(_ id: Int, open: Bool) {
        lock.withLock {
            if open { live.insert(id) } else { live.remove(id) }
            most = max(most, live.count)
        }
    }
}

private final class RoomMicrophone: AudioSource, @unchecked Sendable {
    let room: Room, id: Int
    init(room: Room, id: Int) { (self.room, self.id) = (room, id) }
    func start() throws -> AsyncStream<Data> { room.set(id, open: true); return AsyncStream { _ in } }
    func stop() { room.set(id, open: false) }
}
