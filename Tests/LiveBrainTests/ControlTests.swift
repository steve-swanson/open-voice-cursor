import CoreGraphics
import XCTest
import SkySteerCore
@testable import LiveBrain

/// Who is in control and what counts as done. The model is scripted: these tests show what it is told and what happens
/// with its answer, not whether a real model understands the words.
@MainActor final class ControlTests: XCTestCase {
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [[String: Any]] = []
        func add(_ request: URLRequest) -> Int {
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            return lock.withLock { bodies.append(body); return bodies.count }
        }
        var count: Int { lock.withLock { bodies.count } }
        func content(_ index: Int) -> [[String: Any]] { lock.withLock { bodies[index]["input"] as? [[String: Any]] ?? [] } }
        func effort(_ index: Int) -> String? { lock.withLock { (bodies[index]["reasoning"] as? [String: Any])?["effort"] as? String } }
        func text(_ index: Int) -> String { content(index).compactMap { $0["content"] as? String }.joined(separator: "\n") }
        func pictures(_ index: Int) -> [String] {
            (content(index).last?["content"] as? [[String: Any]] ?? []).compactMap { $0["image_url"] as? String }
        }
    }

    /// Checks of the screen stop, as when the capture has stalled.
    private final class Stalling: LiveFrameSource, @unchecked Sendable {
        let latest: LiveFrame? = makeFrame(id: 1)
        private let at = nowMs()
        var checkedAt: Double { at }
    }

    private static let calm = [UInt8](repeating: 100, count: 2560)
    private let server = Server(), events = Collector(), sink = RecordingSink(), desktop = FakeDesktop()
    private let frames = FakeFrames(makeFrame(id: 1, signature: calm))

    private func start(_ replies: [[String]], frames source: LiveFrameSource? = nil, log: LiveRunLog? = nil,
                       before: @escaping @Sendable (Int) async throws -> Void = { _ in }) -> LiveBrain {
        let (server, events) = (server, events)
        var options = LiveOptions()
        options.settle = 20
        let brain = LiveBrain(options: options, key: "k", frames: source ?? frames, desktop: desktop, sink: sink, log: log,
                              onEvent: { events.add($0) }, reader: { request, _, first, line in
            let call = server.add(request)
            first()
            try await before(call)
            for text in call <= replies.count ? replies[call - 1] : ["done"] { line(text) }
        })
        brain.start()
        return brain
    }

    private var ends: [LabEvent] {
        events.events.filter { [.finished, .finishedWithoutAction, .finishedUnverified, .asked, .failed, .stopped].contains($0.kind) }
    }
    private func ended(_ brain: LiveBrain, _ count: Int = 1, line: UInt = #line) async {
        let ok = await waitUntil { self.ends.count >= count && !brain.isTaskOpen }
        XCTAssertTrue(ok, line: line)
    }

    // MARK: The user's words

    func testWordsInAnyLanguageReachTheRequestUnchanged() async {
        for words in ["取消訂單，然後寫「你好」。", "¿Puedes cancelar la reunión del señor Núñez?", "para Juan escribe hola", "type stop", "停"] {
            let brain = start([]), before = server.count
            brain.submit(words)
            _ = await waitUntil { self.server.count > before }
            XCTAssertTrue(server.text(before).hasSuffix("Instruction: " + words), words)
            XCTAssertTrue(sink.actions.isEmpty)
            brain.shutdown()
        }
    }

    func testCancelEndsTheTaskDropsTheRestAndTheSessionGoesOn() async {
        let brain = start([["wait 2000", "click 20 20"], ["cancel_current_task", "click 100 60"], ["click 40 20"], ["done"]])
        brain.submit("打开报告")
        _ = await waitUntil { self.events.kinds().contains(.command) }
        brain.submit("算了，不用了")
        await ended(brain)
        XCTAssertTrue(server.text(1).contains("New words from the user: 算了，不用了"))
        XCTAssertEqual(ends.map(\.reason), [.cancelledByUser])
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertFalse(brain.canContinue, "a cancelled task is over")

        brain.submit("Abre Notas")
        await ended(brain, 2)
        XCTAssertEqual(ends.last?.kind, .finished)
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testClickingACancelButtonIsOrdinaryWork() async {
        let brain = start([["click 100 60"], ["done"]])
        brain.submit("Cancela el pedido")
        await ended(brain)
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertEqual(ends.map(\.kind), [.finished])
    }

    func testALateCancelNeverEndsTheNewerTask() async {
        // The cancel was written for the first words and arrives after the second ones.
        let brain = start([["cancel_current_task"], ["click 20 20"], ["done"]], before: { if $0 == 1 { try? await Task.sleep(nanoseconds: 150_000_000) } })
        brain.submit("Stop that")
        _ = await waitUntil { self.server.count == 1 }
        brain.submit("No, open the report")
        await ended(brain)
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(ends.map(\.kind), [.finished])
        XCTAssertEqual(sink.actions.count, 1)
    }

    // MARK: Taking over and going on

    func testContinueSeesTheNewScreenAndWhatWasSentAndRepeatsNothing() async {
        let brain = start([["type hello", "wait 3000", "key return"], ["done"]])
        brain.submit("Write hello and send it")
        _ = await waitUntil { self.sink.actions.count == 1 && self.events.kinds().filter { $0 == .command }.count == 2 }
        brain.stopTask(.takeoverKey)
        await ended(brain)
        XCTAssertEqual(ends.map(\.reason), [.takeoverKey])
        XCTAssertTrue(brain.canContinue)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(server.count, 1, "nothing goes on by itself")

        // The user changed the text meanwhile.
        let changed = LiveFrame(id: 9, jpeg: Data([1, 2, 3]), geometry: frames.latest!.geometry, capturedAt: nowMs(), signature: Self.calm,
                                pixels: frames.latest!.pixels, width: 200, height: 120)
        frames.latest = changed
        brain.continueTask()
        await ended(brain, 2)
        XCTAssertEqual(server.pictures(1), [changed.dataURL])
        let told = server.text(1)
        XCTAssertTrue(told.contains("Instruction: Write hello and send it"))
        XCTAssertTrue(told.contains("Sent to the Mac: #1 type."), told)
        XCTAssertTrue(told.contains("The user gives control back"))
        XCTAssertFalse(told.contains("New words from the user: Write hello"))
        XCTAssertEqual(sink.actions, [.text("hello")], "neither typed again nor the old Return sent")
        XCTAssertEqual(ends.last?.kind, .finished)
    }

    func testTextInterruptedHalfwayIsRememberedAsPartlySent() async {
        let brain = start([["type " + String(repeating: "word ", count: 100)], ["done"]])
        brain.submit("Write it")
        _ = await waitUntil { self.sink.actions.count > 2 }
        brain.stopTask(.takeoverClick)
        await ended(brain)
        brain.continueTask()
        await ended(brain, 2)
        XCTAssertTrue(server.text(1).contains("#1 type (partly)"), server.text(1))
        XCTAssertFalse(server.text(1).contains("Not done: #1"))
    }

    func testOnlyAWaitBeforeThePauseIsNoWorkDone() async {
        let brain = start([["wait 20", "wait 3000"], ["done"]])
        brain.submit("Wait for it")
        _ = await waitUntil { self.events.kinds().filter { $0 == .command }.count == 2 }
        brain.stopTask(.takeoverScroll)
        await ended(brain)
        brain.continueTask()
        await ended(brain, 2)
        XCTAssertTrue(server.text(1).contains("Sent to the Mac: nothing."))
        XCTAssertEqual(ends.last?.kind, .finishedWithoutAction)
    }

    func testStopIsFinalAlsoForAPausedTask() async {
        let brain = start([["type " + String(repeating: "word ", count: 100)]])
        brain.submit("Write it")
        _ = await waitUntil { self.sink.actions.count > 2 }
        brain.stopTask(.takeoverClick)
        brain.stopTask(.cancelled)
        _ = await waitUntil { !brain.isTaskOpen }
        XCTAssertFalse(brain.canContinue)
        let sent = sink.actions.count
        brain.continueTask()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(server.count, 1)
        XCTAssertEqual(sink.actions.count, sent)
    }

    func testWordsAfterAPauseComeWithWhatWasAlreadyDone() async {
        let brain = start([["click 20 20", "wait 3000"], ["done"], ["done"]])
        brain.submit("Export the report")
        _ = await waitUntil { self.events.kinds().filter { $0 == .command }.count == 2 }
        brain.stopTask(.typing)
        await ended(brain)
        brain.submit("as a PDF")
        await ended(brain, 2)
        XCTAssertTrue(server.text(1).contains("Sent to the Mac: #1 click."))
        XCTAssertTrue(server.text(1).contains("New words from the user: as a PDF"))
        XCTAssertFalse(brain.canContinue)
        brain.submit("Open Notes")
        await ended(brain, 3)
        XCTAssertEqual(server.text(server.count - 1).components(separatedBy: "was interrupted").count, 2, "told once")
    }

    func testALostConnectionCanBeContinuedButNeverGoesOnByItself() async {
        let brain = start([["click 20 20"], [], ["done"]], before: { if $0 == 2 { throw URLError(.networkConnectionLost) } })
        brain.submit("Open it")
        await ended(brain)
        XCTAssertEqual(ends.map(\.kind), [.failed])
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(server.count, 2)
        brain.continueTask()
        await ended(brain, 2)
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertEqual(ends.last?.kind, .finished)
    }

    func testAHeldButtonIsReleasedAtTheEndOfTheReplyAndOnTakeover() async {
        let brain = start([["hold 20 20"], ["done"], ["hold 20 20", "wait 3000"]])
        brain.submit("Press it")
        await ended(brain)
        XCTAssertEqual(sink.actions, [.dragDown(CGPoint(x: 20, y: 20)), .dragUp(CGPoint(x: 20, y: 20))])
        brain.submit("Again")
        _ = await waitUntil { self.sink.actions.count == 3 }
        brain.stopTask(.takeoverDrag)
        XCTAssertEqual(sink.actions.last, .dragUp(CGPoint(x: 20, y: 20)), "at once")
    }

    // MARK: The gate under pressure

    /// The thread of a lost capture closes the gate while a command is in the middle of its input.
    func testClosingTheGateEndsInputHalfwayAndForGood() async {
        for (line, isDrag) in [("type " + String(repeating: "word ", count: 100), false), ("drag 10 10 150 90", true), ("hold 10 10", true)] {
            let first = sink.actions.count, gate = LiveGate(), frames = FakeFrames(makeFrame(id: 1)), events = events
            let brain = LiveBrain(options: LiveOptions(), key: "k", frames: frames, desktop: desktop, sink: sink, gate: gate, log: nil,
                                  onEvent: { events.add($0) }, reader: { _, _, begin, reply in begin(); reply(line); reply("wait 3000") })
            brain.start()
            brain.submit("Do it")
            _ = await waitUntil { self.sink.actions.count > first }
            frames.latest = nil
            await Task.detached { gate.close() }.value
            let sent = sink.actions.count
            if isDrag, case .dragUp? = sink.actions.last {} else if isDrag { XCTFail("the button is let go at once: \(line)") }
            brain.submit("Go on")
            brain.continueTask()
            let ticket = brain.holdForTyping()
            brain.hear(text: "Typed", ticket: gate.advance(from: ticket, accept: true) ?? ticket)
            brain.hearEarlier(text: "Earlier", ticket: ticket)
            XCTAssertThrowsError(try gate.post(.text("x"), run: gate.ticket, sink: sink))
            XCTAssertThrowsError(try gate.start(run: gate.ticket, sink: sink) { XCTFail("no app is opened") })
            try? await Task.sleep(nanoseconds: 80_000_000)
            XCTAssertEqual(sink.actions.count, sent, line)
            XCTAssertFalse(gate.isWorking || gate.isHolding)
            brain.shutdown()
        }
    }

    func testNoInputWithoutAPicture() async throws {
        let gate = LiveGate(), executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(nil))
        for line in ["click 100 60", "type hello", "scroll 100 60 down", "open_app Notes"] {
            let context = StepContext(run: gate.ticket, turn: 1, frame: makeFrame(id: 1), windows: desktop.windowList)
            guard case .refused(_, _, let reason, _) = await executor.perform(try Step(line: line), context) else { XCTFail(line); continue }
            XCTAssertEqual(reason, .streamStalled, line)
        }
        XCTAssertTrue(sink.actions.isEmpty && desktop.opened.isEmpty)
    }

    /// Continue and the loss of an older sentence at the same moment: the loss is either first or has no effect.
    func testALostSentenceNeverStopsWhatHasReplacedIt() {
        final class Answers: @unchecked Sendable { var replaced: Int?, stopped: Int? }
        for round in 0..<2000 {
            let gate = LiveGate(), sentence = gate.advance(held: true), answers = Answers()
            DispatchQueue.concurrentPerform(iterations: 2) { index in
                if (index + round) % 2 == 0 { answers.replaced = gate.replaceSpeech(held: false) } else { answers.stopped = gate.stop(losing: sentence) }
            }
            let replaced = answers.replaced!
            XCTAssertTrue(gate.isCurrent(replaced))
            XCTAssertTrue(gate.isWorking)
            XCTAssertFalse(gate.wasStopped(since: replaced))
            if let stopped = answers.stopped { XCTAssertLessThan(stopped, replaced) }
            XCTAssertNil(gate.stop(losing: sentence))
        }
    }

    // MARK: What counts as done

    func testDoneRightAfterACommandIsCheckedOnceOnANewPicture() async {
        let brain = start([["click 20 20", "click 40 20", "done"], ["done Saved"]])
        brain.submit("Save it")
        await ended(brain)
        XCTAssertEqual(server.count, 2, "one look for the task, not one for each click")
        XCTAssertTrue(server.text(1).contains("#1 click: sent\n#2 click: sent"))
        XCTAssertTrue(server.text(1).contains("You wrote done before the result could be seen."))
        XCTAssertEqual(ends.last?.kind, .finished)
        XCTAssertEqual(ends.last?.note, "Saved")
    }

    func testNothingIsSentAgainWhileTheResultIsChecked() async {
        let brain = start([["type hello", "done"], ["type hello", "done"], ["type hello"], ["done"]])
        brain.submit("Send hello")
        await ended(brain)
        XCTAssertEqual(server.count, 2)
        XCTAssertEqual(sink.actions, [.text("hello")])
        XCTAssertEqual(ends.last?.kind, .finishedUnverified)
        XCTAssertTrue(brain.canContinue)
        // New words are a new reason to act.
        brain.submit("Once more, please")
        await ended(brain, 2)
        XCTAssertEqual(sink.actions, [.text("hello"), .text("hello")])
        XCTAssertEqual(ends.last?.kind, .finished)
    }

    func testCheckingMayLookCloserButNotForever() async {
        let brain = start([["click 20 20", "done"], ["inspect"], ["done Saved"], ["click 20 20", "done"]] + Array(repeating: ["inspect"], count: 10))
        brain.submit("Save it")
        await ended(brain)
        XCTAssertEqual(ends.last?.kind, .finished)
        XCTAssertEqual(server.count, 3)
        brain.submit("Save it again")
        await ended(brain, 2)
        XCTAssertEqual(ends.last?.kind, .finishedUnverified)
        XCTAssertEqual(server.count, 7)
        XCTAssertEqual(sink.actions.count, 2)
    }

    func testAResultThatCannotBeSeenIsNotShownAsDone() async {
        let brain = start([["click 20 20", "done"], ["finish unverified no sign of it"]])
        brain.submit("Send it")
        await ended(brain)
        XCTAssertEqual(ends.last?.kind, .finishedUnverified)
        XCTAssertTrue(ends.last?.note?.contains("no sign of it") == true)
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testAStalledCaptureNeverVerifiesAnything() async {
        for replies in [[["click 20 20", "done"]], [["click 20 20"], ["done"]]] as [[[String]]] {
            let before = ends.count, calls = server.count
            let brain = start(Array(repeating: [], count: calls) + replies, frames: Stalling())
            brain.submit("Send it")
            await ended(brain, before + 1)
            XCTAssertEqual(ends.last?.kind, .finishedUnverified, "\(replies)")
            brain.shutdown()
        }
    }

    func testTalkKeyHoldDuringStalledTextVerificationKeepsTheStandardResult() async throws {
        let field = try XCTUnwrap(desktop.focused.element)
        desktop.texts[field] = ""
        let brain = start([["type one"], ["type two", "done"]], frames: Stalling())
        defer { desktop.onText = nil; brain.shutdown() }
        var hold: Int?
        desktop.onText = {
            switch self.sink.actions.count {
            case 1:
                self.desktop.texts[field] = "one"
            case 2 where hold == nil:
                let ticket = brain.gate.advance(held: true)
                hold = ticket
                brain.holdForSpeech(ticket: ticket)
            default: break
            }
        }

        brain.submit("Write both samples in the field")
        let idle = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(idle)
        XCTAssertEqual(ends.map(\.kind), [.finishedUnverified])
        XCTAssertTrue(brain.canContinue)
        let ticket = try XCTUnwrap(hold, "The hold must start during field verification")
        brain.resumeAfterNoise(ticket: try XCTUnwrap(brain.gate.release(holding: ticket)))
        XCTAssertTrue(brain.canContinue)
        XCTAssertEqual(server.count, 2)
        XCTAssertEqual(sink.actions, [.text("one"), .text("two")])
    }

    func testTextFoundInItsOwnFieldNeedsNoOtherLook() async {
        let field = known("", role: "AXTextField"), other = known("", role: "AXTextField")
        for (arrives, expected) in [(field, 1), (other, 2)] {
            let before = ends.count, calls = server.count, typed = sink.actions.count
            desktop.focused = field
            desktop.texts = [field.element!: "", other.element!: ""]
            let brain = start(Array(repeating: [], count: calls) + [["type hola", "done"], ["done"]])
            brain.submit("Escribe hola")
            _ = await waitUntil { self.sink.actions.count > typed }
            desktop.texts[arrives.element!] = "hola"
            desktop.focused = arrives
            await ended(brain, before + 1)
            XCTAssertEqual(server.count - calls, expected, "the same text in another field proves nothing")
            XCTAssertEqual(ends.last?.kind, .finished)
            brain.shutdown()
        }
    }

    func testDoneWithoutAnyActionSaysSo() async {
        let brain = start([["done Already open"], ["wait 1", "done"]])
        brain.submit("Open the report")
        await ended(brain)
        XCTAssertEqual(ends.last?.kind, .finishedWithoutAction)
        XCTAssertEqual(ends.last?.note, "No action was taken. The model replied: “Already open”")
        XCTAssertEqual(server.count, 1, "and nothing is tried again")
        brain.submit("Wait")
        await ended(brain, 2)
        XCTAssertEqual(ends.last?.kind, .finishedWithoutAction)
    }

    func testAQuestionWaitsForTheAnswerAndStuckSaysWhy() async {
        let brain = start([["click 20 20"], ["ask_user ¿Cuál?", "click 40 20"],
                           ["finish stuck no button"], ["finish stuck no button"], ["finish stuck no button"]])
        brain.submit("Ábrelo")
        await ended(brain)
        XCTAssertEqual(ends.last?.kind, .asked)
        XCTAssertEqual(ends.last?.note, "¿Cuál?")
        XCTAssertEqual(sink.actions.count, 1)
        brain.submit("El segundo")
        await ended(brain, 2)
        XCTAssertTrue(server.text(2).contains("You asked the user: ¿Cuál?"))
        XCTAssertTrue(server.text(2).contains("New words from the user: El segundo"))
        XCTAssertEqual(ends.last?.reason, .stuck)
        XCTAssertEqual(ends.last?.note, "no button")
    }

    // MARK: Keeping at it

    func testStuckIsSentBackTwiceWithMoreEffortThenEndsAndTheNextTaskStartsAtTheSessionEffort() async {
        let brain = start([["finish stuck no export item"], ["finish stuck still none"], ["finish stuck nothing left"], ["done"]])
        brain.submit("Export it as PDF")
        await ended(brain)
        XCTAssertEqual(server.count, 3)
        XCTAssertEqual((0..<3).map { server.effort($0) }, ["low", "medium", "high"])
        XCTAssertTrue(server.text(1).contains("You wrote finish stuck, but the task is not finished"))
        XCTAssertFalse(server.text(1).contains("last chance"))
        XCTAssertTrue(server.text(2).contains("This is the last chance. You wrote finish stuck"))
        XCTAssertEqual(ends.map(\.reason), [.stuck])
        XCTAssertEqual(ends.last?.note, "nothing left")

        brain.submit("Then just save it")
        await ended(brain, 2)
        XCTAssertEqual(server.effort(3), "low")
    }

    func testEscDuringAPushbackEndsTheTask() async {
        let brain = start([["finish stuck no export item"], ["wait 3000", "click 20 20"]])
        brain.submit("Export it as PDF")
        _ = await waitUntil { self.server.count == 2 && self.events.kinds().contains(.command) }
        brain.stopTask(.takeoverEscape)
        await ended(brain)
        XCTAssertEqual(ends.map(\.reason), [.takeoverEscape])
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(server.count, 2)
    }

    // MARK: Looking

    func testAppsAndInspectEndTheReplyAndAnswerInTheNext() async {
        let brain = start([["list_apps", "click 20 20"], ["inspect", "click 20 20"], ["done"]])
        brain.submit("What is open?")
        await ended(brain)
        XCTAssertTrue(server.text(1).contains("list_apps: Editor, Notes"))
        XCTAssertTrue(server.text(2).contains("inspect: see the new image"))
        XCTAssertTrue(sink.actions.isEmpty)
        let screen = server.content(0).last?["content"] as? [[String: Any]]
        XCTAssertTrue((screen?.first?["text"] as? String)?.contains("In front: com.example.editor. Keyboard focus: AXTextField.") == true)
    }

    /// What moves on the screen while the model thinks costs no request. The commands themselves are checked.
    func testNothingOnTheScreenCancelsARequest() async {
        func moving(_ level: UInt8, cells: Range<Int>) -> [UInt8] { Self.calm.enumerated().map { cells.contains($0) ? level : $1 } }
        let brain = start([["click 20 20"], ["key cmd+s"]], before: { _ in try await Task.sleep(nanoseconds: 250_000_000) })
        let video = Task { @MainActor in
            for id in 2..<200 {
                frames.latest = makeFrame(id: id, signature: moving(id % 2 == 0 ? 200 : 20, cells: 0..<600))
                try await Task.sleep(nanoseconds: 30_000_000)
            }
        }
        brain.submit("Save it")
        _ = await waitUntil { self.server.count == 1 }
        // A window of another app, away from the target, as a notification would be.
        desktop.windowList.insert(WindowStamp(id: 77, pid: 90, bounds: CGRect(x: 150, y: 0, width: 50, height: 30), isOwn: false, layer: 8), at: 0)
        await ended(brain)
        video.cancel()
        XCTAssertEqual(ends.last?.kind, .finished)
        XCTAssertEqual(server.count, 3)
        XCTAssertEqual(sink.actions.count, 2)
    }

    private static let another = [UInt8](repeating: 220, count: 2560)

    func testDoneOnAScreenThatIsGoneIsLookedAtAgain() async {
        // Nothing done yet: another look, which may act.
        let frames = frames
        var brain = start([["done"], ["click 20 20"], ["done"]], before: { if $0 == 1 { frames.latest = makeFrame(id: 2, signature: Self.another) } })
        brain.submit("Close the warning if there is one")
        await ended(brain)
        XCTAssertEqual(ends.last?.kind, .finished)
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertEqual(server.count, 3)
        brain.shutdown()

        // A screen that never rests is not called done, and not asked about for ever.
        for script in [[], [["click 20 20"]]] as [[[String]]] {
            let calls = server.count, count = ends.count
            brain = start(Array(repeating: [], count: calls) + script, before: { call in
                if call > calls + script.count { frames.latest = makeFrame(id: 10 + call, signature: (call - calls) % 2 == 0 ? Self.another : Self.calm) }
            })
            brain.submit("Read it")
            await ended(brain, count + 1)
            XCTAssertEqual(ends.last?.kind, script.isEmpty ? .finishedWithoutAction : .finishedUnverified)
            XCTAssertEqual(server.count - calls, script.isEmpty ? 3 : 5, "the click, the done that starts the check, and three looks")
            brain.shutdown()
        }
    }

    /// The page was still loading when the result was checked and was there before the model had answered.
    func testAResultThatAppearsWhileItIsCheckedIsLookedAtAgain() async {
        let frames = frames
        let brain = start([["click 20 20", "done"], ["done"], ["done Loaded"]], before: {
            if $0 == 2 { frames.latest = makeFrame(id: 2, signature: Self.another) }
        })
        brain.submit("Open the page")
        await ended(brain)
        XCTAssertEqual(ends.map(\.kind), [.finished])
        XCTAssertEqual(ends.last?.note, "Loaded")
        XCTAssertEqual(server.count, 3)
        XCTAssertTrue(server.text(2).contains("Much of the screen changed while you replied."))
        XCTAssertEqual(sink.actions.count, 1, "looking again sends nothing")
    }

    /// Waits, inspects and a changing screen share the three looks of the final check.
    func testEveryLookOfTheFinalCheckCountsAgainstOneLimit() async {
        let frames = frames
        for look in ["wait 1", "inspect"] {
            let calls = server.count, count = ends.count
            frames.latest = makeFrame(id: 1, signature: Self.calm)
            let script = [["click 20 20", "done"], [look], [look], ["done"], ["done"], ["done"]]
            let brain = start(Array(repeating: [], count: calls) + script, before: {
                if $0 == calls + 4 { frames.latest = makeFrame(id: 20 + calls, signature: Self.another) }
            })
            brain.submit("Open the page")
            await ended(brain, count + 1)
            XCTAssertEqual(ends.last?.kind, .finishedUnverified, look)
            XCTAssertEqual(server.count - calls, 4, look)
            brain.shutdown()
        }
    }

    /// Notes comes to the front and covers the screen.
    private func openingNotes() {
        desktop.beforeOpening = { [desktop, frames] in
            desktop.front = (43, "com.example.notes")
            desktop.focused = known("", role: "AXTextArea", pid: 43)
            frames.latest = makeFrame(id: 2, signature: Self.another)
        }
    }

    /// An app draws its window while the reply waits for it. The change ends the wait early, but the keys were meant for it.
    func testKeysAfterOpeningAnAppAndWaitingNeedNoOtherRequest() async {
        let opened = nowMs()
        openingNotes()
        let brain = start([["open_app Notes", "wait 200", "key cmd+l", "type hello", "scroll 100 60 down", "key return"], ["done"]])
        brain.submit("Write hello in Notes")
        await ended(brain)
        XCTAssertEqual(ends.map(\.kind), [.finished])
        XCTAssertEqual(sink.actions, [.key(KeyChord("cmd+l")!), .text("hello")], "a point from the old picture ends the reply")
        XCTAssertEqual(server.count, 2)
        XCTAssertTrue(server.text(1).contains("#1 open_app: sent\nwait: sent\n#2 key: sent\n#3 type: sent"))
        XCTAssertGreaterThanOrEqual(nowMs() - opened, 200, "the app got the time the model asked for")
    }

    func testAPointAfterOpeningAnAppEndsTheReplyWithoutAWaitToo() async {
        openingNotes()
        for line in ["scroll 100 60 down", "move 100 60", "click 100 60", "drag 10 10 100 60", "inspect 10 10 50 50", "answer 100 60 Here it is"] {
            for keys in [[], ["key cmd+l", "type hello"]] {
                (desktop.front, desktop.focused) = ((42, "com.example.editor"), known("", role: "AXTextField"))
                frames.latest = makeFrame(id: 1, signature: Self.calm)
                let calls = server.count, count = ends.count, sent = sink.actions.count
                let brain = start(Array(repeating: [], count: calls) + [["open_app Notes"] + keys + [line, "key return"], ["done"]])
                brain.submit("Write hello in Notes")
                await ended(brain, count + 1)
                XCTAssertEqual(ends.last?.kind, .finished, line)
                XCTAssertEqual(Array(sink.actions.dropFirst(sent)), keys.isEmpty ? [] : [.key(KeyChord("cmd+l")!), .text("hello")], line)
                XCTAssertEqual(server.count - calls, 2, line)
                XCTAssertTrue(server.text(calls + 1).contains(": not done: the point is from the image before the app opened"), line)
                brain.shutdown()
            }
        }
    }

    func testAPointStaysGoodWhenTheOpenedAppWasAlreadyInFront() async {
        let brain = start([["open_app Editor", "click 100 60"], ["done"]])
        brain.submit("Press the button in the editor")
        await ended(brain)
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 100, y: 60), count: 1)])
    }

    func testOtherLinesAfterOpeningAnAppAndWaitingAreDropped() async {
        openingNotes()
        let brain = start([["open_app Notes", "wait 3000", "click 100 60", "key return"], ["done"]]), began = nowMs()
        brain.submit("Open Notes and press the button")
        await ended(brain)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(server.count, 2)
        XCTAssertTrue(server.text(1).contains("wait: the screen changed, so the lines after it did not run"))
        XCTAssertLessThan(nowMs() - began, 2000, "without a key the wait still ends early")
    }

    /// A task whose shortcut is waiting for Notes to open.
    private func startWithAKeyWaiting() async -> LiveBrain {
        openingNotes()
        let brain = start([["open_app Notes", "wait 400", "key cmd+l"], ["done"]])
        brain.submit("Open Notes")
        let waits = await waitUntil { self.events.kinds().filter { $0 == .command }.count == 3 }
        XCTAssertTrue(waits)
        XCTAssertTrue(sink.actions.isEmpty)
        return brain
    }

    func testStopWhileAKeyWaitsForAnOpeningAppSendsNothing() async {
        let brain = await startWithAKeyWaiting()
        brain.stopTask()
        await ended(brain)
        try? await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(ends.map(\.kind), [.stopped])
    }

    func testEscWhileAKeyWaitsForAnOpeningAppSendsNothingAlsoAfterContinue() async {
        let brain = await startWithAKeyWaiting()
        brain.stopTask(.takeoverKey)
        await ended(brain)
        try? await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(ends.map(\.reason), [.takeoverKey])
        XCTAssertEqual(server.count, 1)
        brain.continueTask()
        await ended(brain, 2)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(server.count, 2)
        XCTAssertTrue(server.text(1).contains("Never repeat what was sent"))
    }

    func testNewWordsWhileAKeyWaitsForAnOpeningAppDropTheKey() async {
        let brain = await startWithAKeyWaiting()
        brain.submit("No, leave it")
        await ended(brain)
        try? await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(server.count, 2)
        XCTAssertTrue(server.text(1).contains("New words from the user: No, leave it"))
    }

    func testSpeechWhileAKeyWaitsForAnOpeningAppDropsTheKey() async {
        let brain = await startWithAKeyWaiting()
        brain.holdForSpeech(ticket: brain.gate.advance(held: true))
        try? await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(server.count, 1, "nothing goes on before the words")
        brain.hear(text: "Leave it", ticket: brain.gate.advance())
        await ended(brain)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(server.count, 2)
    }

    func testALongTaskSendsASummaryInsteadOfEverything() async {
        let brain = start(Array(repeating: ["key down"], count: 26) + [["done"]])
        brain.submit("Go down")
        await ended(brain)
        let last = server.content(server.count - 1)
        XCTAssertLessThanOrEqual(last.count, 42)
        XCTAssertTrue(server.text(server.count - 1).contains("Instruction: Go down"))
        XCTAssertEqual(sink.actions.count, 26)
    }

    func testTheLogNamesStatesAndNothingElse() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("control-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let log = try LiveRunLog(folder: folder)
        let brain = start([["type secreto", "wait 3000"], ["ask_user ¿Qué secreto?"]], log: log)
        brain.submit("Escribe secreto")
        _ = await waitUntil { self.events.kinds().filter { $0 == .command }.count == 2 }
        brain.stopTask(.takeoverKey)
        await ended(brain)
        brain.continueTask()
        await ended(brain, 2)
        let text = try String(contentsOfFile: log.path, encoding: .utf8)
        for word in [#""reason":"takeoverKey""#, #""state":"sent""#, #""outcome":"asked""#, "task_continued"] { XCTAssertTrue(text.contains(word), word) }
        XCTAssertFalse(text.contains("secreto"))
    }
}
