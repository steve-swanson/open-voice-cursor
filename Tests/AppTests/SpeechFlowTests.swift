import CoreGraphics
import LiveBrain
import Providers
import XCTest
import SkySteerCore
@testable import SkySteerApp

/// Microphone to input, offline: real voice engine, bridge and brain; scripted transcription, model, screen and sink.
@MainActor final class SpeechFlowTests: XCTestCase {
    private var socket: ScriptedSocket!
    private var audio: ScriptedAudio!
    private var sink: ListSink!
    private var model: ScriptedModel!
    private var events: EventList!
    private var brain: LiveBrain!
    private var bridge: LiveBridge!
    private var voice: VoiceInput!

    override func setUp() async throws {
        socket = ScriptedSocket()
        audio = ScriptedAudio()
        sink = ListSink()
        model = ScriptedModel()
        events = EventList()
        let (model, events, socket) = (self.model!, self.events!, self.socket!)
        brain = LiveBrain(options: LiveOptions(), key: "k", frames: StillScreen(), desktop: PlainDesktop(), sink: sink, log: nil,
                          onEvent: { events.add($0) },
                          reader: { request, _, first, line in try await model.reply(to: request, first: first, line: line) })
        brain.start()
        let brain = self.brain!
        bridge = LiveBridge(gate: brain.gate) { work in
            DispatchQueue.main.async { MainActor.assumeIsolated { work(brain) } }
        }
        voice = VoiceInput(target: bridge, audio: audio, connect: { socket }, onStatus: { _ in })
        try await voice.start(continuous: true)
        socket.push(#"{"type":"session.updated"}"#)
    }

    override func tearDown() async throws {
        await voice.abort()
        brain.shutdown()
    }

    private func delta(_ id: String, _ text: String) {
        socket.push(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"\#(id)","delta":"\#(text)"}"#)
    }
    private func final(_ id: String, _ text: String) {
        socket.push(#"{"type":"input_audio_buffer.committed","item_id":"\#(id)"}"#)
        socket.push(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"\#(id)","transcript":"\#(text)"}"#)
    }

    /// The service hears that a sentence starts, and holds what runs.
    private func start(_ id: String) async {
        let before = brain.gate.ticket
        audio.feed(loud: true, chunks: 4)
        socket.push(#"{"type":"input_audio_buffer.speech_started","item_id":"\#(id)"}"#)
        await until { self.brain.gate.ticket > before }
    }

    /// The service hears that the sentence is over.
    private func endSentence(_ id: String) {
        socket.push(#"{"type":"input_audio_buffer.speech_stopped","item_id":"\#(id)"}"#)
        socket.push(#"{"type":"input_audio_buffer.committed","item_id":"\#(id)"}"#)
    }

    func testNothingIsAskedBeforeTheFinalAndThenOnce() async {
        model.script = [["type ALPHA-43"], ["done"]]
        await start("a")
        endSentence("a")
        delta("a", "Type ALPHA-42")
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(model.calls, 0, "a partial is no instruction")
        final("a", "Type ALPHA-43")
        await until { self.events.kinds.contains(.finished) }
        XCTAssertEqual(sink.actions, [.text("ALPHA-43")])
        XCTAssertEqual(model.calls, 2)
        XCTAssertFalse(model.lastInput.contains("ALPHA-42"))
    }

    /// Speaking stops a running task at once, also its request, and the words then correct it.
    func testSpeakingStopsTheRunningPlanBeforeItsNextAction() async {
        model.script = [["wait 400", "click 100 60"], ["click 20 20"], ["done"]]
        brain.submit("Open the report")
        await until { self.events.kinds.contains(.command) }
        await start("a")
        XCTAssertTrue(brain.gate.isSpeaking)
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(sink.actions.isEmpty, "the old click never lands, with no final yet")
        XCTAssertEqual(model.calls, 1, "and nothing is planned while the user talks")
        endSentence("a")
        final("a", "No, the folder")
        await until { self.events.kinds.contains(.finished) }
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 20), count: 1)])
    }

    func testALostConnectionPausesTheRunningTask() async {
        model.script = [["wait 400", "click 100 60"]]
        brain.submit("Open the report")
        await until { self.events.kinds.contains(.command) }
        await start("a")
        socket.drop()
        await until { self.events.kinds.contains(.stopped) && !self.brain.isTaskOpen }
        XCTAssertFalse(brain.isAwaitingSpeech)
        try? await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(events.all.last?.reason, .speechLost)
        XCTAssertTrue(brain.canContinue)
    }

    /// Music, a cough or typing near the microphone: loud enough to hold the task, no words in it.
    func testSoundWithoutWordsLetsTheTaskGoOn() async {
        model.script = [["wait 400", "click 100 60"], ["click 20 20"], ["done"]]
        brain.submit("Open the report")
        await until { self.events.kinds.contains(.command) }
        await start("a")
        endSentence("a")
        try? await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(model.calls, 1, "nothing is planned before the transcript is back")
        final("a", "")
        await until { self.events.kinds.contains(.finished) }
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 20), count: 1)], "what was voided stays void")
        XCTAssertFalse(events.kinds.contains(.stopped))
        XCTAssertFalse(brain.isAwaitingSpeech)
    }

    /// Music that a click started: the service keeps the sentence open.
    func testMusicWithoutWordsDoesNotKeepTheTaskWaiting() async throws {
        await voice.abort()
        let (socket, audio, clock) = (ScriptedSocket(), ScriptedAudio(), HandClock())
        voice = VoiceInput(target: bridge, audio: audio, connect: { socket }, clock: { clock.now }, onStatus: { _ in })
        try await voice.start(continuous: true)
        socket.push(#"{"type":"session.updated"}"#)
        model.script = [["wait 3000", "click 100 60"], ["click 20 20"], ["done"]]
        brain.submit("Play some music")
        await until { self.events.kinds.contains(.command) }
        socket.push(#"{"type":"input_audio_buffer.speech_started","item_id":"m"}"#)
        await until { self.brain.gate.isSpeaking }
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(model.calls, 1, "held at first: it may be the user")
        clock.advance(VoiceOptions().releaseAfter)
        await until { self.events.kinds.contains(.finished) }
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 20), count: 1)], "what the sound cancelled is not sent")
        XCTAssertFalse(events.kinds.contains(.stopped))
    }

    func testEscapeDropsTheFinalThatFollows() async {
        await start("a")
        bridge.stop(Rejection.takeoverEscape.rawValue)
        endSentence("a")
        final("a", "Open the report from Friday")
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertFalse(brain.isTaskOpen)
        XCTAssertEqual(model.calls, 0)
    }

    func testTwoSentencesInARowAreBothHeard() async {
        model.script = [["done"]]
        await start("a")
        endSentence("a")
        await start("b")
        XCTAssertEqual(brain.gate.ticket, 2)
        final("a", "Open the report")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(model.calls, 0, "nothing runs while the second sentence is being said")
        endSentence("b")
        final("b", "Then save it")
        await until { self.events.kinds.contains(.finishedWithoutAction) }
        XCTAssertTrue(model.lastInput.contains("Instruction: Open the report"))
        XCTAssertTrue(model.lastInput.contains("New words from the user: Then save it"))
    }

    func testTypedWordsReplaceSpeechThatNoRequestUsed() async {
        model.script = [["done"]]
        await start("a")
        endSentence("a")
        await start("b")
        final("a", "Open the report")
        await until { self.brain.isTaskOpen }
        let typed = brain.holdForTyping()
        brain.hearEarlier(text: "Then delete it", ticket: 2)
        let next = brain.gate.advance(from: typed)
        brain.hear(text: "Open Notes", ticket: next)
        await until { self.events.kinds.contains(.finishedWithoutAction) }
        XCTAssertEqual(model.lastInput, "Instruction: Open Notes")
    }

    /// Typed words replace a sentence that is still being said. Whatever its end turns out to be changes nothing.
    func testTheLateEndOfAReplacedSentenceDoesNotTouchTheTypedTask() async {
        for ending in ["Open the report", ""] {
            model.script = Array(repeating: ["done"], count: model.calls) + [["wait 200", "click 100 60"], ["done"]]
            let before = sink.actions.count, finals = events.kinds.filter { $0 == .finished }.count, ticket = brain.gate.ticket
            await start("late\(ending.count)")
            XCTAssertGreaterThan(brain.gate.ticket, ticket)
            let typed = brain.holdForTyping()
            brain.hear(text: "Open Notes", ticket: brain.gate.advance(from: typed))
            endSentence("late\(ending.count)")
            final("late\(ending.count)", ending)
            await until { self.events.kinds.filter { $0 == .finished }.count == finals + 1 }
            XCTAssertEqual(sink.actions.count, before + 1)
            XCTAssertFalse(events.kinds.contains(.stopped))
            XCTAssertFalse(model.lastInput.contains("Open the report"))
        }
    }

    func testTheUsersClicksDoNotSwallowWordsWhileNothingRuns() async {
        model.script = [["done"]]
        await start("a")
        bridge.stop(Rejection.takeoverClick.rawValue)
        endSentence("a")
        final("a", "Open the report")
        await until { self.model.calls == 1 }
        XCTAssertTrue(model.lastInput.contains("Instruction: Open the report"))
    }

    func testLosingTheMonitorWhileIdleIsReported() async {
        bridge.stop(Rejection.listeningLost.rawValue)
        await until { self.events.all.last?.reason == .listeningLost }
    }

    func testClosedHearingIgnoresLateSpeech() async {
        bridge.setHearing(false)
        XCTAssertNil(bridge.holdForSpeech())
        XCTAssertFalse(bridge.submit("Open the report", stillSpeaking: false, ticket: brain.gate.ticket))
        XCTAssertEqual(brain.gate.ticket, 0)
    }

    private func until(_ timeout: Double = 3, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Condition not met in time", line: line) }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

// MARK: Scripted parts

private final class HandClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1000
    var now: TimeInterval { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

final class ScriptedSocket: TranscriptionSocket, @unchecked Sendable {
    private let stream: AsyncThrowingStream<String, Error>
    private let input: AsyncThrowingStream<String, Error>.Continuation
    private let lock = NSLock()
    private var packets: [String] = [], isClosed = false
    init() { (stream, input) = AsyncThrowingStream<String, Error>.makeStream() }
    /// The type of every client event sent, in order.
    var sentTypes: [String] {
        sentPackets.map {
            let object = (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
            return object?["type"] as? String ?? ""
        }
    }
    var sentPackets: [String] { lock.withLock { packets } }
    var closed: Bool { lock.withLock { isClosed } }
    func push(_ text: String) { input.yield(text) }
    func drop() { input.finish(throwing: URLError(.networkConnectionLost)) }
    func send(_ text: String) async throws {
        lock.withLock { packets.append(text) }
    }
    func receive() async throws -> String {
        for try await text in stream { return text }
        throw URLError(.cancelled)
    }
    func close() {
        lock.withLock { isClosed = true }
        input.finish()
    }
}

private final class ScriptedAudio: AudioSource, @unchecked Sendable {
    private let stream: AsyncStream<Data>
    private let input: AsyncStream<Data>.Continuation
    init() { (stream, input) = AsyncStream<Data>.makeStream() }
    func start() throws -> AsyncStream<Data> { stream }
    func stop() { input.finish() }
    /// 50 ms chunks of 24 kHz PCM.
    func feed(loud: Bool, chunks: Int) {
        let samples = (0..<1200).map { Int16(loud ? 8000 * sin(Double($0) / 17) : 0) }
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        for _ in 0..<chunks { input.yield(data) }
    }
}

final class ScriptedModel: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [[String]] = [], count = 0, input = ""
    var script: [[String]] {
        get { lock.withLock { replies } }
        set { lock.withLock { replies = newValue } }
    }
    var calls: Int { lock.withLock { count } }
    var lastInput: String { lock.withLock { input } }
    /// Of the first reply only: it never ends by itself, or its connection breaks once the lines are in.
    var hangs = false, failsAfterReply = false

    func reply(to request: URLRequest, first: () -> Void, line: (String) -> Void) async throws {
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
        let words = (body?["input"] as? [[String: Any]] ?? []).compactMap { $0["content"] as? String }.joined(separator: "\n")
        let lines: [String] = lock.withLock {
            count += 1
            input = words
            return count <= replies.count ? replies[count - 1] : ["done"]
        }
        first()
        lines.forEach(line)
        guard calls == 1 else { return }
        if hangs { try await Task.sleep(nanoseconds: 20_000_000_000) }
        if failsAfterReply { throw URLError(.networkConnectionLost) }
    }
}

final class ListSink: InputSink, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [InputAction] = []
    var actions: [InputAction] { lock.withLock { list } }
    func perform(_ action: InputAction) throws { lock.withLock { list.append(action) } }
}

final class EventList: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [LabEvent] = []
    func add(_ event: LabEvent) { lock.withLock { list.append(event) } }
    var all: [LabEvent] { lock.withLock { list } }
    var kinds: [LabEvent.Kind] { all.map(\.kind) }
}

final class StillScreen: LiveFrameSource, @unchecked Sendable {
    let latest: LiveFrame? = LiveFrame(id: 1, jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                                       geometry: LiveGeometry(display: CGRect(x: 0, y: 0, width: 200, height: 120),
                                                              pixels: CGSize(width: 200, height: 120)), capturedAt: 1)
    var checkedAt: Double { nowMs() }
}

@MainActor final class PlainDesktop: LiveDesktop {
    private var field = ElementRef(pid: 42, role: "AXTextField", object: NSObject())
    func replaceFocus() { field = ElementRef(pid: 42, role: "AXTextField", object: NSObject()) }
    func target(at point: CGPoint) -> LiveTarget { LiveTarget(isPassword: false, pid: 42, element: field) }
    func focus() -> LiveTarget { LiveTarget(isPassword: false, pid: 42, element: field) }
    func focusedElement() -> ElementRef? { field }
    func display() -> CGRect { CGRect(x: 0, y: 0, width: 200, height: 120) }
    func frontApp() -> (pid: Int32, bundleID: String?)? { (42, "com.example.editor") }
    func bundleID(pid: Int32) -> String? { "com.example.editor" }
    func windows() -> [WindowStamp] { [WindowStamp(id: 1, pid: 42, bounds: display(), isOwn: false)] }
    var secureInput: Bool { false }
    var ownsKeyboard: Bool { false }
    func text(of field: ElementRef) -> String? { nil }
    func apps() -> [String] { [] }
    func openApp(_ name: String, commit: (() -> Void) throws -> Void) async throws {}
}
