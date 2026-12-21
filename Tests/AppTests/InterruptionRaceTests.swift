import LiveBrain
import Providers
import XCTest
import SkySteerCore
@testable import SkySteerApp

/// What speech and the input monitor do while the main thread is still busy. Here it runs only when a test says so.
@MainActor final class InterruptionRaceTests: XCTestCase {
    private final class MainQueue: @unchecked Sendable {
        private let lock = NSLock()
        private var work: [@MainActor (LiveBrain) -> Void] = []
        func add(_ item: @escaping @MainActor (LiveBrain) -> Void) { lock.withLock { work.append(item) } }
        @MainActor func run(_ brain: LiveBrain) {
            lock.withLock { defer { work = [] }; return work }.forEach { $0(brain) }
        }
    }

    private static let takeovers: [Rejection] = [.takeoverEscape, .takeoverKey, .takeoverClick, .takeoverDrag, .takeoverScroll]
    private var model: ScriptedModel!, events: EventList!, sink: ListSink!, main: MainQueue!, brain: LiveBrain!, bridge: LiveBridge!

    override func setUp() async throws { start() }
    override func tearDown() async throws { brain.shutdown() }

    private func start() {
        brain?.shutdown()
        let (model, events, main) = (ScriptedModel(), EventList(), MainQueue())
        (self.model, self.events, self.main, sink) = (model, events, main, ListSink())
        brain = LiveBrain(options: LiveOptions(), key: "k", frames: StillScreen(), desktop: PlainDesktop(), sink: sink, log: nil,
                          onEvent: { events.add($0) },
                          reader: { request, _, first, line in try await model.reply(to: request, first: first, line: line) })
        brain.start()
        bridge = LiveBridge(gate: brain.gate) { main.add($0) }
    }

    private func deliver() { main.run(brain) }
    private func pause(_ ms: UInt64 = 60) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
    private func until(line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition() {
            if Date() > deadline { return XCTFail("Condition not met in time", line: line) }
            await pause(5)
        }
    }

    // MARK: Taking over before anything runs

    func testEscapeDropsWordsThatAreStillBeingSaidOrTranscribed() async throws {
        let sentence = try XCTUnwrap(bridge.holdForSpeech())
        bridge.stop(Rejection.takeoverEscape.rawValue)
        XCTAssertFalse(brain.gate.isSpeaking, "at once, on the thread of the monitor")
        XCTAssertFalse(bridge.submit("Open the report", stillSpeaking: false, ticket: sentence))
        deliver()
        await pause()
        XCTAssertEqual(model.calls, 0)
        XCTAssertFalse(brain.isTaskOpen || brain.isAwaitingSpeech)
        XCTAssertEqual(events.all.last?.kind, .stopped)
        XCTAssertFalse(events.all.last?.reason?.isPause == true, "there is nothing to continue")
    }

    func testUsingTheMacWhileDictatingIntoAnIdleSessionDropsNothing() async throws {
        for reason in Self.takeovers.dropFirst() {
            start()
            let sentence = try XCTUnwrap(bridge.holdForSpeech())
            bridge.stop(reason.rawValue)
            XCTAssertTrue(bridge.submit("Open the report", stillSpeaking: false, ticket: sentence), "\(reason)")
            deliver()
            await until { self.model.calls == 1 }
        }
        start()
        let ticket = brain.gate.ticket
        Self.takeovers.forEach { bridge.stop($0.rawValue) }
        XCTAssertEqual(brain.gate.ticket, ticket, "nothing is said and nothing runs")
    }

    func testEveryTakeoverCountsFromTheMomentWordsAreAccepted() async throws {
        for reason in Self.takeovers {
            start()
            let sentence = try XCTUnwrap(bridge.holdForSpeech())
            XCTAssertTrue(bridge.submit("Open the report", stillSpeaking: false, ticket: sentence))
            // The main thread has not heard of the words yet.
            bridge.stop(reason.rawValue)
            deliver()
            await pause()
            XCTAssertEqual(model.calls, 0, "\(reason)")
            XCTAssertFalse(brain.isTaskOpen)
            XCTAssertFalse(brain.gate.isWorking)

            model.script = [["click 100 60"], ["done"]]
            let next = try XCTUnwrap(bridge.holdForSpeech())
            XCTAssertTrue(bridge.submit("Open Notes", stillSpeaking: false, ticket: next))
            deliver()
            await until { self.events.kinds.contains(.finished) && !self.brain.isTaskOpen }
            XCTAssertEqual(sink.actions.count, 1)
            let ticket = brain.gate.ticket
            bridge.stop(Rejection.takeoverClick.rawValue)
            XCTAssertEqual(brain.gate.ticket, ticket, "the task is over, so a click is just a click")
        }
    }

    func testTheEndOfAnOldTaskDoesNotHideNewWordsFromATakeover() async throws {
        model.script = [["wait 3000"]]
        brain.submit("Wait")
        await until { self.events.kinds.contains(.command) }
        bridge.stop(Rejection.takeoverClick.rawValue)
        deliver()
        let sentence = try XCTUnwrap(bridge.holdForSpeech())
        XCTAssertTrue(bridge.submit("Open Notes", stillSpeaking: false, ticket: sentence))
        await until { !self.brain.isTaskOpen }
        bridge.stop(Rejection.takeoverKey.rawValue)
        deliver()
        await pause()
        XCTAssertEqual(model.calls, 1)
        XCTAssertFalse(brain.isTaskOpen)
    }

    /// Turning hands-free off in the middle of a sentence ends the sentence there. Its words still reach the task it
    /// held, and nothing the service hears after counts.
    func testTurningHandsFreeOffInTheMiddleOfASentenceDeliversWhatWasSaid() async throws {
        let socket = ScriptedSocket()
        let run = LiveBrainRun(brain: brain, bridge: bridge, screen: LiveScreen(onFailure: {}), takeover: nil, makeVoice: { target, _, status in
            VoiceInput(target: target, audio: SilentMicrophone(), connect: { socket }, onStatus: status)
        })
        model.script = [["wait 3000", "click 100 60"], ["click 20 20"], ["done"]]
        try await run.startVoice(apiKey: "k") { _ in }
        socket.push(#"{"type":"session.updated"}"#)
        run.submit("Open Notes")
        await until { self.events.kinds.contains(.command) }
        socket.push(#"{"type":"input_audio_buffer.speech_started","item_id":"i1"}"#)
        await until { self.brain.gate.isSpeaking }
        deliver()
        run.stopVoice()
        let ticket = brain.gate.ticket
        socket.push(#"{"type":"input_audio_buffer.speech_started","item_id":"i2"}"#)
        socket.push(#"{"type":"input_audio_buffer.committed","item_id":"i1"}"#)
        socket.push(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"i1","transcript":"The other one"}"#)
        await until {
            deliver()
            return events.kinds.contains(.finished)
        }
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 20), count: 1)])
        XCTAssertTrue(model.lastInput.contains("New words from the user: The other one"))
        XCTAssertFalse(events.kinds.contains(.stopped))
        XCTAssertEqual(brain.gate.ticket, ticket + 1, "the words, and no new sentence after turning off")
        await run.shutdown()
    }

    // MARK: Turning hands-free off

    private final class Inputs: @unchecked Sendable {
        private let lock = NSLock()
        private weak var input: VoiceInput?
        var last: VoiceInput? { lock.withLock { input } }
        func add(_ next: VoiceInput) -> VoiceInput { lock.withLock { input = next }; return next }
    }

    private enum Say {
        static let updated = #"{"type":"session.updated"}"#
        static func started(_ id: String) -> String { #"{"type":"input_audio_buffer.speech_started","item_id":"\#(id)"}"# }
        static func committed(_ id: String) -> String { #"{"type":"input_audio_buffer.committed","item_id":"\#(id)"}"# }
        static func completed(_ id: String, _ text: String) -> String {
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"\#(id)","transcript":"\#(text)"}"#
        }
    }

    /// Hands-free over `socket`, with a sentence begun. Later inputs connect with `next`.
    private func handsFreeSaying(_ socket: ScriptedSocket, inputs: Inputs, finalTimeout: TimeInterval = 5,
                                 next: @escaping @Sendable () throws -> any TranscriptionSocket = { throw URLError(.notConnectedToInternet) })
        async throws -> LiveBrainRun {
        var options = VoiceOptions()
        options.finalTimeout = finalTimeout
        var made = 0
        let run = LiveBrainRun(brain: brain, bridge: bridge, screen: LiveScreen(onFailure: {}), takeover: nil, makeVoice: { [options] target, _, status in
            made += 1
            let first = made == 1
            let input = VoiceInput(target: target, options: options, audio: SilentMicrophone(),
                                   connect: first ? { socket } : next, onStatus: status)
            return first ? inputs.add(input) : input
        })
        try await run.startVoice(apiKey: "k") { _ in }
        socket.push(Say.updated)
        socket.push(Say.started("i1"))
        await until { self.brain.gate.isSpeaking }
        deliver()
        return run
    }

    /// Turned off, with the commit for the open sentence sent and the closing over as far as it goes by itself.
    private func turnOff(_ run: LiveBrainRun, _ socket: ScriptedSocket) async {
        run.stopVoice()
        await until { socket.sentTypes.contains("input_audio_buffer.commit") }
        await pause(100)
    }

    /// The sentence said as hands-free is turned off still arrives after the microphone is closed, and only then is
    /// the input released, whether it had words, none, or no transcript at all.
    func testTurningHandsFreeOffKeepsItsInputUntilTheLastSentenceIsIn() async throws {
        for ending in ["words", "empty", "none"] {
            start()
            model.script = [["done"]]
            let socket = ScriptedSocket(), inputs = Inputs()
            let run = try await handsFreeSaying(socket, inputs: inputs, finalTimeout: 0.3)
            await turnOff(run, socket)
            XCTAssertNotNil(inputs.last, ending)
            switch ending {
            case "words":
                socket.push(Say.committed("i1"))
                socket.push(Say.completed("i1", "Open Notes"))
                await until {
                    deliver()
                    return model.calls == 1
                }
                XCTAssertTrue(model.lastInput.contains("Open Notes"), ending)
            case "empty":
                socket.push(Say.committed("i1"))
                socket.push(Say.completed("i1", ""))
            default: break
            }
            await until { !self.brain.gate.isSpeaking }
            await until { socket.closed }
            await until { inputs.last == nil }
            deliver()
            await run.shutdown()
        }
    }

    func testTheEndOfTheSessionAbortsAHandsFreeInputThatIsStillFinishing() async throws {
        let socket = ScriptedSocket(), inputs = Inputs()
        let run = try await handsFreeSaying(socket, inputs: inputs)
        await turnOff(run, socket)
        XCTAssertFalse(socket.closed)
        let started = Date()
        await run.shutdown()
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "it does not wait for the transcript")
        XCTAssertTrue(socket.closed)
        XCTAssertFalse(brain.gate.isSpeaking)
        await until { inputs.last == nil }
        socket.push(Say.committed("i1"))
        socket.push(Say.completed("i1", "Delete everything"))
        await pause()
        deliver()
        XCTAssertEqual(model.calls, 0)
    }

    /// A new hands-free input opens only once the last one is over, so its failure cannot cost the last sentence.
    func testANewHandsFreeThatFailsToStartDoesNotLoseTheSentenceOfTheOneBefore() async throws {
        model.script = [["done"]]
        let socket = ScriptedSocket(), inputs = Inputs()
        let run = try await handsFreeSaying(socket, inputs: inputs)
        await turnOff(run, socket)
        let again = Task { try await run.startVoice(apiKey: "k") { _ in } }
        await pause(100)
        socket.push(Say.committed("i1"))
        socket.push(Say.completed("i1", "Open Notes"))
        await until {
            deliver()
            return model.calls == 1
        }
        XCTAssertTrue(model.lastInput.contains("Open Notes"))
        do {
            try await again.value
            XCTFail("the new one cannot connect")
        } catch {}
        await run.shutdown()
    }

    /// Typed words replace a sentence still on its way. Its transcript, arriving after hands-free is off, is refused by
    /// its ticket and leaves the typed task alone.
    func testTypedWordsAreNotTouchedByTheLateSentenceOfHandsFreeTurnedOff() async throws {
        model.script = [["wait 300", "click 100 60"], ["done"]]
        let socket = ScriptedSocket(), inputs = Inputs()
        let run = try await handsFreeSaying(socket, inputs: inputs)
        run.submit("Open Mail")
        await until { self.events.kinds.contains(.command) }
        run.stopVoice()
        socket.push(Say.committed("i1"))
        socket.push(Say.completed("i1", "Delete everything"))
        await until { socket.closed }
        await until {
            deliver()
            return events.kinds.contains(.finished)
        }
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 100, y: 60), count: 1)])
        XCTAssertFalse(model.lastInput.contains("Delete everything"))
        XCTAssertFalse(events.kinds.contains(.stopped))
        await run.shutdown()
    }

    // MARK: A sentence without its end

    private var losses: [(String, (LiveBridge, Int) -> Void)] {
        [("escape", { bridge, _ in bridge.stop(Rejection.takeoverEscape.rawValue) }),
         ("failed", { $0.stop("Voice input failed.", ticket: $1) })]
    }

    /// The model never hears of half a sentence, so nothing of it can run or come back.
    func testALostSentenceReachesNoRequest() async throws {
        for (name, lose) in losses {
            start()
            let sentence = try XCTUnwrap(bridge.holdForSpeech())
            deliver()
            lose(bridge, sentence)
            deliver()
            XCTAssertFalse(bridge.submit("Delete the", stillSpeaking: false, ticket: sentence), name)
            brain.continueTask()
            deliver()
            await pause()
            XCTAssertEqual(model.calls, 0, name)
            XCTAssertFalse(brain.canContinue || brain.isTaskOpen || brain.isAwaitingSpeech, name)
        }
    }

    func testALostInterjectionLeavesTheTaskAsItWas() async throws {
        for (name, lose) in losses + Self.takeovers.map({ reason in ("\(reason)", { bridge, _ in bridge.stop(reason.rawValue) }) }) {
            start()
            model.script = [["click 20 20", "wait 3000"], ["done"]]
            brain.submit("Export it")
            await until { self.events.kinds.filter { $0 == .command }.count == 2 }
            let sentence = try XCTUnwrap(bridge.holdForSpeech())
            deliver()
            await pause(30)
            XCTAssertEqual(model.calls, 1, "nothing is planned while the user speaks")
            lose(bridge, sentence)
            deliver()
            await until { !self.brain.isTaskOpen }
            XCTAssertTrue(brain.canContinue, name)
            XCTAssertEqual(sink.actions.count, 1, name)

            brain.continueTask()
            XCTAssertFalse(bridge.submit("and delete the rest", stillSpeaking: false, ticket: sentence), name)
            deliver()
            await until { self.events.kinds.contains(.finished) }
            XCTAssertEqual(model.calls, 2, name)
            XCTAssertTrue(model.lastInput.contains("Instruction: Export it"), name)
            XCTAssertTrue(model.lastInput.contains("Sent to the Mac: #1 click."), name)
            XCTAssertFalse(model.lastInput.contains("delete"), name)
            XCTAssertEqual(sink.actions.count, 1, name)
        }
    }

    // MARK: Speech without words

    func testSpeechWithoutWordsLetsTheTaskGoOnFromANewPicture() async throws {
        model.script = [["click 20 20", "wait 300", "click 100 60"], ["click 40 20"], ["done"]]
        brain.submit("Export it")
        await until { self.events.kinds.filter { $0 == .command }.count == 2 }
        let noise = try XCTUnwrap(bridge.holdForSpeech())
        bridge.heardNothing(ticket: noise)
        // Both at once, so the brain never saw a moment of silence in between.
        deliver()
        await until { self.events.kinds.contains(.finished) && !self.brain.isTaskOpen }
        XCTAssertFalse(events.kinds.contains(.stopped))
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 20), count: 1), .click(CGPoint(x: 40, y: 20), count: 1)],
                       "the click of the old reply never lands")
        XCTAssertEqual(model.calls, 3)
        XCTAssertFalse(model.lastInput.contains("New words"))
        XCTAssertFalse(brain.canContinue || brain.gate.isWorking)
    }

    /// The main thread hears of the press only when it is over. The old reply ends as if it had heard in time.
    func testAPressThatIsOverAtOnceEndsTheOldWaitAndStream() async throws {
        for old in ["wait", "stream", "late error"] {
            start()
            model.script = old == "stream" ? [[], ["click 40 20"], ["done"]] : [["wait 20000", "click 100 60"], ["click 40 20"], ["done"]]
            model.hangs = old == "stream"
            model.failsAfterReply = old == "late error"
            brain.submit("Export it")
            if old == "stream" { await until { self.model.calls == 1 } } else { await until { self.events.kinds.contains(.command) } }
            await pause()
            let tap = try XCTUnwrap(bridge.holdForSpeech())
            bridge.heardNothing(ticket: tap)
            deliver()
            await until { self.events.kinds.contains(.finished) }
            XCTAssertEqual(sink.actions, [.click(CGPoint(x: 40, y: 20), count: 1)], old)
            XCTAssertFalse(events.kinds.contains(.failed), old)
            XCTAssertFalse(events.kinds.contains(.stopped), old)
        }
    }

    /// The first words can reach the brain after the noise behind them is over.
    func testWordsThatArriveAfterTheNoiseBehindThemRun() async throws {
        for typed in [false, true] {
            start()
            model.script = [["click 20 20"], ["done"]]
            let first = typed ? brain.holdForTyping() : try XCTUnwrap(bridge.holdForSpeech())
            let noise = try XCTUnwrap(bridge.holdForSpeech())
            bridge.heardNothing(ticket: noise)
            deliver()
            if typed { brain.hearEarlier(text: "Open the report", ticket: first, sent: Sent(at: nowMs(), waitMs: 1, focusReady: true)) } else {
                XCTAssertTrue(bridge.submit("Open the report", stillSpeaking: false, ticket: first))
                deliver()
            }
            await until { self.events.kinds.contains(.finished) }
            XCTAssertEqual(sink.actions.count, 1, "typed: \(typed)")
            XCTAssertTrue(model.lastInput.contains("Instruction: Open the report"))
        }
    }

    /// The same while a task runs, which the end of the noise has let go on.
    func testWordsThatArriveAfterTheNoiseBehindThemVoidTheRunningTask() async throws {
        for typed in [false, true] {
            start()
            model.script = [["wait 20000"], ["hold 20 20", "wait 20000", "click 100 60"], ["click 40 20"], ["done"]]
            brain.submit("Export it")
            await until { self.events.kinds.contains(.command) }
            let first = typed ? brain.holdForTyping() : try XCTUnwrap(bridge.holdForSpeech())
            let noise = try XCTUnwrap(bridge.holdForSpeech())
            bridge.heardNothing(ticket: noise)
            deliver()
            // The old task goes on and holds the mouse button down.
            await until { self.events.kinds.filter { $0 == .command }.count == 3 }
            XCTAssertEqual(sink.actions, [.dragDown(CGPoint(x: 20, y: 20))])
            let old = brain.gate.ticket
            if typed { brain.hearEarlier(text: "Open Notes", ticket: first, sent: Sent(at: nowMs(), waitMs: 1, focusReady: true)) } else {
                XCTAssertTrue(bridge.submit("Open Notes", stillSpeaking: false, ticket: first))
                deliver()
            }
            XCTAssertEqual(sink.actions.last, .dragUp(CGPoint(x: 20, y: 20)), "typed: \(typed)")
            XCTAssertThrowsError(try brain.gate.post(.move(.zero), run: old, sink: sink))
            XCTAssertEqual(events.all.last?.kind, .instruction)
            XCTAssertEqual(events.all.last?.note, "Open Notes")
            await until { self.events.kinds.contains(.finished) }
            XCTAssertEqual(sink.actions.last, .click(CGPoint(x: 40, y: 20), count: 1))
            XCTAssertFalse(sink.actions.contains(.click(CGPoint(x: 100, y: 60), count: 1)))
            XCTAssertTrue(model.lastInput.contains("New words from the user: Open Notes"))
            XCTAssertEqual(model.calls, 4)
        }
    }

    /// One long sound: the task goes on, and then it has words. They may come piece by piece or only at the end.
    func testWordsInASoundThatWasLetGoOfVoidTheRunningTask() async throws {
        for piecewise in [false, true] {
            start()
            model.script = [["wait 20000"], ["hold 20 20", "wait 20000", "click 100 60"], ["click 40 20"], ["done"]]
            brain.submit("Export it")
            await until { self.events.kinds.contains(.command) }
            var sound = try XCTUnwrap(bridge.holdForSpeech())
            bridge.heardNothing(ticket: sound)
            deliver()
            await until { self.events.kinds.filter { $0 == .command }.count == 3 }
            XCTAssertEqual(sink.actions, [.dragDown(CGPoint(x: 20, y: 20))], "it went on")
            let old = brain.gate.ticket
            // The voice engine holds again with the first word, or with the whole sentence when no part came before it.
            sound = try XCTUnwrap(bridge.holdAgain(ticket: sound))
            XCTAssertTrue(brain.gate.isSpeaking)
            XCTAssertEqual(sink.actions.last, .dragUp(CGPoint(x: 20, y: 20)), "before the main thread hears of it")
            XCTAssertThrowsError(try brain.gate.post(.move(.zero), run: old, sink: sink))
            if piecewise {
                deliver()
                await pause()
                XCTAssertEqual(model.calls, 2, "nothing is planned before the sentence is whole")
            }
            XCTAssertTrue(bridge.submit("Open Notes", stillSpeaking: false, ticket: sound))
            XCTAssertThrowsError(try brain.gate.post(.move(.zero), run: old, sink: sink), "before the main thread hears of it")
            deliver()
            await until { self.events.kinds.contains(.finished) }
            XCTAssertEqual(sink.actions, [.dragDown(CGPoint(x: 20, y: 20)), .dragUp(CGPoint(x: 20, y: 20)),
                                          .click(CGPoint(x: 40, y: 20), count: 1)], "piecewise: \(piecewise)")
            XCTAssertTrue(model.lastInput.contains("New words from the user: Open Notes"))
        }
    }

    func testWordsInASoundFromBeforeAStopOrTypedWordsHoldNothing() async throws {
        for newer in ["escape", "stop", "typed", "closed", "session ended"] {
            start()
            let sound = try XCTUnwrap(bridge.holdForSpeech())
            bridge.heardNothing(ticket: sound)
            deliver()
            switch newer {
            case "escape":
                model.script = [["wait 20000"]]
                brain.submit("Export it")
                bridge.stop(Rejection.takeoverEscape.rawValue)
            case "stop": brain.stopTask()
            case "typed": _ = brain.gate.advance(from: brain.holdForTyping(), accept: true)
            case "closed": brain.gate.close()
            default: bridge.setHearing(false)
            }
            let ticket = brain.gate.ticket
            XCTAssertNil(bridge.holdAgain(ticket: sound), newer)
            XCTAssertEqual(brain.gate.ticket, ticket, newer)
            XCTAssertFalse(brain.gate.isSpeaking, newer)
            XCTAssertFalse(bridge.submit("Open Notes", stillSpeaking: false, ticket: sound), newer)
            deliver()
        }
    }

    func testSpeechWithoutWordsChangesNothingWhileIdleOrPaused() async throws {
        let idle = try XCTUnwrap(bridge.holdForSpeech())
        deliver()
        bridge.heardNothing(ticket: idle)
        deliver()
        XCTAssertTrue(events.all.isEmpty)
        XCTAssertFalse(brain.isTaskOpen || brain.isAwaitingSpeech || brain.canContinue)

        let paused = try await pausedWhileSpeaking()
        deliver()
        let before = events.all.count
        bridge.heardNothing(ticket: paused)
        deliver()
        await pause()
        XCTAssertEqual(events.all.count, before)
        XCTAssertEqual(model.calls, 1)
        XCTAssertTrue(brain.canContinue)
        XCTAssertFalse(brain.isAwaitingSpeech)
    }

    func testATakeoverOrStopAroundSpeechWithoutWordsStillCounts() async throws {
        for after in [false, true] {
            for reason in Self.takeovers {
                start()
                model.script = [["wait 3000", "click 100 60"], ["wait 3000", "click 100 60"]]
                brain.submit("Export it")
                await until { self.events.kinds.contains(.command) }
                let noise = try XCTUnwrap(bridge.holdForSpeech())
                if after { bridge.heardNothing(ticket: noise) }
                bridge.stop(reason.rawValue)
                if !after { bridge.heardNothing(ticket: noise) }
                deliver()
                await until { !self.brain.isTaskOpen }
                XCTAssertEqual(events.all.last?.reason, reason, "after: \(after)")
                XCTAssertTrue(sink.actions.isEmpty)
                XCTAssertTrue(brain.canContinue)
            }
        }
    }

    /// The first sentence is whole, the second only noise.
    func testAnEarlierSentenceRunsWhenTheNextHadNoWords() async throws {
        model.script = [["click 20 20"], ["done"]]
        let first = try XCTUnwrap(bridge.holdForSpeech()), noise = try XCTUnwrap(bridge.holdForSpeech())
        XCTAssertTrue(bridge.submit("Open the report", stillSpeaking: true, ticket: first))
        bridge.heardNothing(ticket: noise)
        deliver()
        XCTAssertTrue(brain.gate.isWorking, "a click takes over from here on")
        await until { self.events.kinds.contains(.finished) }
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertTrue(model.lastInput.contains("Instruction: Open the report"))
    }

    func testAWholeSentenceCountsAlsoAfterAPause() async throws {
        model.script = [["wait 3000", "click 100 60"], ["done"]]
        let sentence = try XCTUnwrap(bridge.holdForSpeech())
        XCTAssertTrue(bridge.submit("Open the report", stillSpeaking: false, ticket: sentence))
        deliver()
        await until { self.events.kinds.contains(.command) }
        bridge.stop(Rejection.takeoverClick.rawValue)
        deliver()
        await until { !self.brain.isTaskOpen }
        XCTAssertTrue(brain.canContinue)
        brain.continueTask()
        await until { self.model.calls == 2 }
        XCTAssertTrue(model.lastInput.contains("Open the report"))
    }

    // MARK: Continue

    /// A paused task, and a sentence that began during the pause.
    private func pausedWhileSpeaking() async throws -> Int {
        start()
        model.script = [["click 20 20", "wait 3000"], ["wait 150", "click 100 60"], ["done"]]
        brain.submit("Export it")
        await until { self.events.kinds.filter { $0 == .command }.count == 2 }
        bridge.stop(Rejection.takeoverClick.rawValue)
        deliver()
        await until { !self.brain.isTaskOpen }
        return try XCTUnwrap(bridge.holdForSpeech())
    }

    func testNothingSaidBeforeContinueReachesTheContinuedTask() async throws {
        let late: [(String, (LiveBridge, Int) -> Void)] = [
            ("final", { XCTAssertFalse($0.submit("Delete it", stillSpeaking: false, ticket: $1)) }),
            ("empty", { $0.heardNothing(ticket: $1) }),
            ("failed", { $0.stop("Voice input failed.", ticket: $1) }),
        ]
        for (name, arrive) in late {
            for delivered in [false, true] {
                let sentence = try await pausedWhileSpeaking()
                if delivered { deliver() }
                brain.continueTask()
                XCTAssertFalse(brain.gate.isSpeaking, name)
                arrive(bridge, sentence)
                deliver()
                await until { self.events.kinds.contains(.finished) && !self.brain.isTaskOpen }
                XCTAssertEqual(events.kinds.filter { $0 == .stopped }.count, 1, "only the pause: \(name)")
                XCTAssertEqual(sink.actions.count, 2, name)
                XCTAssertFalse(model.lastInput.contains("Delete it"), name)
                // Later still, when the task is over.
                arrive(bridge, sentence)
                deliver()
                XCTAssertEqual(events.all.last?.kind, .finished, name)
            }
        }
    }

    /// Speech of the pause that has already reached the brain, but no request yet.
    private enum Queued: CaseIterable { case final, firstOfTwo, both }

    /// Pauses "Export it" and brings speech to the brain, while the old task is still ending or once it is gone.
    /// Returns the tickets whose end may still arrive.
    private func pausedWithQueued(_ queued: Queued, ending: Bool) async throws -> [Int] {
        start()
        model.script = [["click 20 20", "wait 3000"], ["wait 150", "click 100 60"], ["done"]]
        brain.submit("Export it")
        await until { self.events.kinds.filter { $0 == .command }.count == 2 }
        bridge.stop(Rejection.takeoverClick.rawValue)
        deliver()
        if !ending { await until { !self.brain.isTaskOpen } }
        // From here to the return the main thread does nothing else, so the old task cannot end in between.
        let first = try XCTUnwrap(bridge.holdForSpeech())
        var open = [first]
        switch queued {
        case .final: XCTAssertTrue(bridge.submit("Delete the report", stillSpeaking: false, ticket: first))
        case .firstOfTwo, .both:
            let second = try XCTUnwrap(bridge.holdForSpeech())
            XCTAssertTrue(bridge.submit("Delete the report", stillSpeaking: true, ticket: first))
            if queued == .both { XCTAssertTrue(bridge.submit("Delete the rest", stillSpeaking: false, ticket: second)) }
            open = [second]
        }
        deliver()
        XCTAssertTrue(brain.isTaskOpen, "the words, or the old task, hold it open")
        return open
    }

    func testContinueGoesBeforeSpeechThatIsAlreadyQueued() async throws {
        for ending in [true, false] {
            for queued in Queued.allCases {
                for late in ["none", "final", "empty", "failed"] {
                    let name = "\(queued), ending: \(ending), late: \(late)"
                    let open = try await pausedWithQueued(queued, ending: ending)
                    brain.continueTask()
                    brain.continueTask()
                    XCTAssertFalse(brain.isAwaitingSpeech, name)
                    for ticket in open {
                        switch late {
                        case "final": XCTAssertFalse(bridge.submit("Delete the lot", stillSpeaking: false, ticket: ticket), name)
                        case "empty": bridge.heardNothing(ticket: ticket)
                        case "failed": bridge.stop("Voice input failed.", ticket: ticket)
                        default: break
                        }
                    }
                    deliver()
                    await until { self.model.calls >= 2 }
                    XCTAssertTrue(model.lastInput.contains("Instruction: Export it"), name)
                    XCTAssertTrue(model.lastInput.contains("Sent to the Mac: #1 click."), name)
                    await until { self.events.kinds.contains(.finished) && !self.brain.isTaskOpen }
                    XCTAssertFalse(model.lastInput.contains("Delete"), name)
                    XCTAssertEqual(model.lastInput.components(separatedBy: "gives control back").count, 2, "once: \(name)")
                    XCTAssertEqual(sink.actions.count, 2, name)
                    await pause(30)
                    XCTAssertEqual(model.calls, 3, name)
                    XCTAssertEqual(events.kinds.filter { $0 == .stopped }.count, 1, name)
                    XCTAssertFalse(brain.canContinue, name)
                }
            }
        }
    }

    func testSpeechAfterContinueStillCountsWhateverWasQueuedBefore() async throws {
        for ending in [true, false] {
            for queued in Queued.allCases {
                let name = "\(queued), ending: \(ending)"
                _ = try await pausedWithQueued(queued, ending: ending)
                brain.continueTask()
                let one = try XCTUnwrap(bridge.holdForSpeech()), two = try XCTUnwrap(bridge.holdForSpeech())
                XCTAssertTrue(bridge.submit("As a PDF", stillSpeaking: true, ticket: one), name)
                deliver()
                XCTAssertTrue(bridge.submit("in colour", stillSpeaking: false, ticket: two), name)
                deliver()
                await until { self.events.kinds.contains(.finished) }
                let input = model.lastInput
                XCTAssertFalse(input.contains("Delete"), name)
                let order = ["Export it", "gives control back", "New words from the user: As a PDF", "New words from the user: in colour"]
                    .map { input.range(of: $0)?.lowerBound }
                XCTAssertFalse(order.contains(nil), "\(name): \(input)")
                XCTAssertEqual(order.compactMap { $0 }, order.compactMap { $0 }.sorted(), name)
            }
        }
    }

    /// Without Continue, whole sentences said during a pause go to the model in order, as before.
    func testSentencesDuringAPauseAreUsedInOrderWithoutContinue() async throws {
        for ending in [true, false] {
            let open = try await pausedWithQueued(.firstOfTwo, ending: ending)
            await pause()
            XCTAssertEqual(model.calls, 1, "waits for the second")
            XCTAssertTrue(bridge.submit("Then open Notes", stillSpeaking: false, ticket: open[0]))
            deliver()
            await until { self.model.calls == 2 }
            let ticket = brain.gate.ticket
            brain.continueTask()
            XCTAssertEqual(brain.gate.ticket, ticket, "they have begun, so there is nothing to continue")
            await until { self.events.kinds.contains(.finished) }
            XCTAssertTrue(model.lastInput.contains("was interrupted"))
            XCTAssertTrue(model.lastInput.contains("New words from the user: Delete the report\nNew words from the user: Then open Notes"), model.lastInput)
            XCTAssertFalse(model.lastInput.contains("gives control back"))
        }
    }

    /// A queued sentence that no request has used does not become part of the paused task by a second pause.
    func testAnUnusedSentenceIsNotKeptAsPartOfThePausedTask() async throws {
        for lose in ["failed", "click", "escape"] {
            for ending in [true, false] {
                let open = try await pausedWithQueued(.firstOfTwo, ending: ending)
                switch lose {
                case "failed": bridge.stop("Voice input failed.", ticket: open[0])
                case "click": bridge.stop(Rejection.takeoverClick.rawValue)
                default: bridge.stop(Rejection.takeoverEscape.rawValue)
                }
                deliver()
                if lose == "click" { brain.stopTask(.takeoverClick) }
                await until { !self.brain.isTaskOpen }
                XCTAssertEqual(model.calls, 1)
                XCTAssertTrue(brain.canContinue, lose)
                brain.continueTask()
                await until { self.events.kinds.contains(.finished) }
                XCTAssertTrue(model.lastInput.contains("Instruction: Export it"), lose)
                XCTAssertFalse(model.lastInput.contains("Delete"), "\(lose), ending: \(ending)")
            }
        }
    }

    func testStopAfterQueuedSpeechRunsNothing() async throws {
        for ending in [true, false] {
            for queued in Queued.allCases {
                let open = try await pausedWithQueued(queued, ending: ending)
                brain.stopTask(.cancelled)
                brain.continueTask()
                open.forEach { _ = bridge.submit("Delete the lot", stillSpeaking: false, ticket: $0) }
                deliver()
                await until { !self.brain.isTaskOpen }
                await pause()
                XCTAssertEqual(model.calls, 1, "\(queued) \(ending)")
                XCTAssertFalse(brain.canContinue)
            }
        }
    }

    /// Typed words already take the paused task up again. Continue right after Send neither drops nor repeats them.
    func testContinueRightAfterSendKeepsTheTypedWords() async throws {
        for arrived in [false, true] {
            for ending in [true, false] {
                for queued in [Queued.final, .firstOfTwo] {
                    let open = try await pausedWithQueued(queued, ending: ending)
                    let run = LiveBrainRun(brain: brain, bridge: bridge, screen: LiveScreen(onFailure: {}), takeover: nil)
                    run.submit("As a PDF")
                    if arrived {
                        // Off the main queue's own pace: until the words are with the brain, but not yet used.
                        let ticket = brain.gate.ticket
                        while brain.gate.ticket == ticket { await Task.yield() }
                    }
                    run.continueTask()
                    open.forEach { XCTAssertFalse(bridge.submit("Delete the lot", stillSpeaking: false, ticket: $0)) }
                    deliver()
                    await until { self.events.kinds.contains(.finished) && !self.brain.isTaskOpen }
                    XCTAssertTrue(model.lastInput.contains("New words from the user: As a PDF"), model.lastInput)
                    XCTAssertFalse(model.lastInput.contains("gives control back"))
                    XCTAssertFalse(model.lastInput.contains("Delete"))
                    XCTAssertEqual(model.calls, 3)
                    await run.shutdown()
                }
            }
        }
    }

    func testNewWordsAfterContinueStillCorrectTheTask() async throws {
        let old = try await pausedWhileSpeaking()
        brain.continueTask()
        let new = try XCTUnwrap(bridge.holdForSpeech())
        XCTAssertFalse(bridge.submit("Delete it", stillSpeaking: true, ticket: old))
        XCTAssertTrue(bridge.submit("As a PDF", stillSpeaking: false, ticket: new))
        deliver()
        await until { self.events.kinds.contains(.finished) }
        XCTAssertTrue(model.lastInput.contains("New words from the user: As a PDF"))
        XCTAssertFalse(model.lastInput.contains("Delete it"))
    }

    func testALostSentenceStillPausesWhatRuns() async throws {
        model.script = [["wait 3000", "click 100 60"]]
        brain.submit("Export it")
        await until { self.events.kinds.contains(.command) }
        let sentence = try XCTUnwrap(bridge.holdForSpeech())
        bridge.stop("Voice input failed.", ticket: sentence)
        deliver()
        await until { !self.brain.isTaskOpen }
        XCTAssertEqual(events.all.last?.reason, .speechLost)
        XCTAssertTrue(sink.actions.isEmpty)
    }
}

private final class SilentMicrophone: AudioSource, @unchecked Sendable {
    func start() throws -> AsyncStream<Data> { AsyncStream { _ in } }
    func stop() {}
}
