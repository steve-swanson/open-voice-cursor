import CoreGraphics
import XCTest
import SkySteerCore
@testable import LiveBrain

@MainActor final class IncrementalInstructionTests: XCTestCase {
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var inputs: [[String]] = []
        func add(_ request: URLRequest) -> [String] {
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let messages = body?["input"] as? [[String: Any]] ?? []
            let text = messages.compactMap { $0["content"] as? String }
            lock.withLock { inputs.append(text) }
            return text
        }
        var all: [[String]] { lock.withLock { inputs } }
    }

    private func arm(frames: FakeFrames, sink: any InputSink, events: Collector, desktop: FakeDesktop? = nil,
                     reader: @escaping LiveReader) throws -> (LiveBrain, IncrementalSession) {
        let brain = LiveBrain(options: LiveOptions(), key: "", frames: frames, desktop: desktop ?? FakeDesktop(), sink: sink,
                              log: nil, onEvent: events.add, reader: reader)
        brain.start()
        return (brain, try XCTUnwrap(brain.beginIncremental(from: brain.gate.ticket)))
    }

    func testFiveInstructionsPostInOrderWhileStreamStaysOpen() async throws {
        let frames = FakeFrames(makeFrame(id: 1)), sink = RecordingSink(), events = Collector(), requests = Requests()
        let steps = ["Open a sample tab", "Navigate in that tab", "Find the sample panel there",
                     "Open its details", "Select the last detail"]
        let (brain, session) = try arm(frames: frames, sink: sink, events: events) { request, _, first, line in
            let text = requests.add(request)
            first()
            if let index = steps.firstIndex(where: { text.contains("Instruction: " + $0) }),
               !text.contains(where: { $0.hasPrefix("Results:") }) {
                line("click \((index + 1) * 20) 40")
            }
            line("done")
        }
        defer { brain.shutdown() }
        var timing: [IncrementalTiming] = []
        brain.onIncrementalTiming = { timing.append($0) }

        for number in 1...5 {
            frames.latest = makeFrame(id: number)
            XCTAssertTrue(brain.receiveIncremental(.append(steps[number - 1]), session: session))
            let posted = await waitUntil { sink.actions.count == number }
            XCTAssertTrue(posted, "Input for item \(number) posted while the classifier could still deliver more words")
            let finished = await waitUntil {
                events.kinds().filter { $0 == .finished }.count == number && !brain.isTaskOpen
            }
            XCTAssertTrue(finished)
            XCTAssertTrue(brain.gate.isCurrent(session))
        }
        let expected = (1...5).map { InputAction.click(CGPoint(x: $0 * 20, y: 40), count: 1) }
        XCTAssertEqual(sink.actions, expected)
        let started = events.events.filter { $0.kind == .instruction }.map(\.run)
        XCTAssertEqual(Set(started).count, 5)
        XCTAssertEqual(started.compactMap { run in events.events.first { $0.kind == .request && $0.run == run }?.frameID },
                       [1, 2, 3, 4, 5])
        let initialRequests = requests.all.filter { !$0.contains { $0.hasPrefix("Results:") } }
        XCTAssertEqual(initialRequests.count, 5)
        for (index, request) in initialRequests.enumerated() {
            XCTAssertEqual(request.filter { $0.hasPrefix("Instruction: ") }, ["Instruction: " + steps[index]])
            if index > 0 {
                XCTAssertTrue(request.contains { $0.contains("for reference only") && $0.contains(steps[index - 1])
                    && $0.contains("Sent to the Mac: #1 click") && $0.contains("Outcome: Done") })
            }
        }
        for sequence in 1...5 {
            let relevant = timing.filter { $0.sequence == sequence }
            XCTAssertEqual(relevant.first?.stage, .accepted)
            let handoff = try XCTUnwrap(relevant.first { $0.stage == .inputHandoff })
            XCTAssertEqual(relevant.filter { $0.stage == .inputHandoff }.count, 1)
            let request = try XCTUnwrap(relevant.first { $0.stage == .plannerRequest })
            XCTAssertGreaterThanOrEqual(handoff.at, request.at)
        }
        let firstHandoff = try XCTUnwrap(timing.first { $0.stage == .inputHandoff })
        let lastAccepted = try XCTUnwrap(timing.last { $0.stage == .accepted })
        XCTAssertLessThan(firstHandoff.at, lastAccepted.at)
    }

    func testAppendsQueueDuringAnActionWithoutCancellingTheTurn() async throws {
        let sink = RecordingSink(), events = Collector(), requests = Requests(), frames = FakeFrames(makeFrame(id: 1))
        let (brain, session) = try arm(frames: frames, sink: sink, events: events) { request, _, _, line in
            let text = requests.add(request)
            if let active = text.last(where: { $0.hasPrefix("Instruction: ") }),
               let number = Int(active.suffix(1)), !text.contains(where: { $0.hasPrefix("Results:") }) {
                if number == 1 { line("wait 200") }
                line("click \(number * 20) 40")
            }
            line("done")
        }
        defer { brain.shutdown() }
        brain.onIncrementalTiming = {
            if $0.stage == .inputHandoff { frames.latest = makeFrame(id: $0.sequence + 1) }
        }
        XCTAssertTrue(brain.receiveIncremental(.append("Select sample item 1"), session: session))
        let waiting = await waitUntil { events.events.contains { $0.kind == .command && $0.verb == "wait" } }
        XCTAssertTrue(waiting)
        for number in 2...5 {
            XCTAssertTrue(brain.receiveIncremental(.append("Select sample item \(number)"), session: session))
        }
        XCTAssertEqual(requests.all.count, 1)
        XCTAssertTrue(sink.actions.isEmpty)
        let drained = await waitUntil { sink.actions.count == 5 && !brain.isTaskOpen }
        XCTAssertTrue(drained)
        XCTAssertEqual(sink.actions, (1...5).map { .click(CGPoint(x: $0 * 20, y: 40), count: 1) })
        let runs = events.events.filter { $0.kind == .instruction }.map(\.run)
        XCTAssertEqual(runs.compactMap { run in events.events.first { $0.kind == .request && $0.run == run }?.frameID },
                       [1, 2, 3, 4, 5])
        XCTAssertTrue(brain.gate.isCurrent(session))
    }

    func testCorrectionDuringDragReleasesItAndDropsQueuedWords() async throws {
        let sink = RecordingSink(), events = Collector(), requests = Requests()
        let (brain, session) = try arm(frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events) { request, _, _, line in
            let text = requests.add(request)
            switch text.last(where: { $0.hasPrefix("Instruction:") || $0.hasPrefix("New words from the user:") }) {
            case "Instruction: Drag the sample": line("drag 20 20 180 90")
            case "New words from the user: Select the other item":
                if !text.contains(where: { $0.hasPrefix("Results:") }) { line("click 60 40") }
            default: XCTFail("Unexpected instruction")
            }
            line("done")
        }
        defer { brain.shutdown() }
        XCTAssertTrue(brain.receiveIncremental(.append("Drag the sample"), session: session))
        XCTAssertTrue(brain.receiveIncremental(.append("Select the discarded item"), session: session))
        let dragging = await waitUntil { sink.actions.first == .dragDown(CGPoint(x: 20, y: 20)) }
        XCTAssertTrue(dragging)
        XCTAssertTrue(brain.receiveIncremental(.correct("Select the other item"), session: session))
        let afterCorrection = sink.actions.count
        XCTAssertFalse(brain.gate.isHolding)
        let finished = await waitUntil { events.saidDone() }
        XCTAssertTrue(finished)
        XCTAssertEqual(Array(sink.actions.dropFirst(afterCorrection)), [.click(CGPoint(x: 60, y: 40), count: 1)])
        XCTAssertFalse(requests.all.flatMap { $0 }.contains { $0.contains("Select the discarded item") })
        XCTAssertTrue(requests.all.flatMap { $0 }.contains { $0.contains("#1 drag (partly)") && $0.contains("Follow the correction") })
    }

    func testRevocationRejectsLateClassificationBeforeAnyCompleteWords() async throws {
        let frames = FakeFrames(makeFrame(id: 1)), sink = RecordingSink(), events = Collector(), calls = Counter()
        let (brain, session) = try arm(frames: frames, sink: sink, events: events) { _, _, _, line in
            _ = calls.next()
            line("done")
        }
        defer { brain.shutdown() }
        let stopped = try XCTUnwrap(brain.gate.takeOver(escape: true))
        XCTAssertFalse(brain.receiveIncremental(.append("Select a sample"), session: session))
        XCTAssertNil(brain.beginIncremental(from: stopped - 1))
        brain.stopTask(.takeoverEscape, advance: false, ticket: stopped)
        let second = try XCTUnwrap(brain.beginIncremental(from: brain.gate.ticket))
        let typing = brain.holdForTyping()
        XCTAssertFalse(brain.receiveIncremental(.correct("Select something else"), session: second))
        let typed = try XCTUnwrap(brain.gate.advance(from: typing, accept: true))
        brain.hear(text: "Describe the sample", ticket: typed)
        let finished = await waitUntil { events.saidDone() && !brain.isTaskOpen }
        XCTAssertTrue(finished)
        let third = try XCTUnwrap(brain.beginIncremental(from: brain.gate.ticket))
        brain.continueTask()
        XCTAssertFalse(brain.receiveIncremental(.append("Continue the sample"), session: third))
        let fourth = try XCTUnwrap(brain.beginIncremental(from: brain.gate.ticket))
        brain.shutdown()
        XCTAssertFalse(brain.receiveIncremental(.append("Select a late sample"), session: fourth))
        XCTAssertNil(brain.beginIncremental(from: brain.gate.ticket))
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testStopEscapeTypingAndMonitorLossDropPendingWork() async throws {
        for mode in ["stop", "escape", "typing", "monitor", "switchOff", "ordinarySpeech", "cancel", "shutdown"] {
            let sink = RecordingSink(), events = Collector(), requests = Requests()
            let (brain, session) = try arm(frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events) { request, _, _, line in
                let text = requests.add(request)
                if text.last(where: { $0.hasPrefix("Instruction:") || $0.hasPrefix("New words from the user:") })
                    == "Instruction: Wait on the sample" {
                    line("wait 2000")
                    line("click 60 40")
                }
                line("done")
            }
            defer { brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Wait on the sample"), session: session))
            XCTAssertTrue(brain.receiveIncremental(.append("Select the queued sample"), session: session))
            let waiting = await waitUntil { events.events.contains { $0.kind == .command && $0.verb == "wait" } }
            XCTAssertTrue(waiting, mode)
            switch mode {
            case "escape":
                let ticket = try XCTUnwrap(brain.gate.takeOver(escape: true))
                XCTAssertFalse(brain.receiveIncremental(.append("A callback before the stop arrives"), session: session))
                brain.stopTask(.takeoverEscape, advance: false, ticket: ticket)
            case "typing":
                let ticket = brain.holdForTyping()
                let typed = try XCTUnwrap(brain.gate.advance(from: ticket, accept: true))
                brain.hear(text: "Describe the typed sample", ticket: typed)
            case "monitor":
                let ticket = brain.gate.advance(stop: true)
                brain.stopTask(.listeningLost, advance: false, ticket: ticket)
            case "switchOff":
                let ticket = try XCTUnwrap(brain.gate.revokeIncremental(session))
                brain.stopTask(.cancelled, advance: false, ticket: ticket)
            case "ordinarySpeech":
                let ticket = brain.gate.advance(held: true)
                brain.holdForSpeech(ticket: ticket)
                let final = try XCTUnwrap(brain.gate.advance(from: ticket, accept: true))
                brain.hear(text: "Describe the spoken sample", ticket: final)
            case "cancel":
                XCTAssertTrue(brain.receiveIncremental(.cancel, session: session))
            case "shutdown": brain.shutdown()
            default: brain.stopTask()
            }
            XCTAssertFalse(brain.receiveIncremental(.append("Select a late sample"), session: session))
            let idle = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(idle, mode)
            XCTAssertTrue(sink.actions.isEmpty, mode)
            XCTAssertFalse(requests.all.flatMap { $0 }.contains { $0.contains("Select the queued sample") }, mode)
        }
    }

    func testClarificationTransportErrorAndUnsafeInputAbortTheQueue() async throws {
        for mode in ["clarification", "transport", "invalidCommand", "secureField"] {
            let sink = RecordingSink(), events = Collector(), requests = Requests(), desktop = FakeDesktop()
            desktop.secureInput = mode == "secureField"
            let (brain, session) = try arm(frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events, desktop: desktop) {
                request, _, _, line in
                _ = requests.add(request)
                switch mode {
                case "clarification": line("ask_user Which sample?")
                case "transport": throw URLError(.timedOut)
                case "invalidCommand": line("click nowhere")
                default: line("type sample value")
                }
            }
            defer { brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Check the sample"), session: session))
            XCTAssertTrue(brain.receiveIncremental(.append("Select the next sample"), session: session))
            let idle = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(idle, mode)
            XCTAssertFalse(brain.receiveIncremental(.append("Select a late sample"), session: session), mode)
            XCTAssertTrue(sink.actions.isEmpty, mode)
            XCTAssertEqual(requests.all.count, 1, mode)
            XCTAssertEqual(events.events.last?.kind, mode == "clarification" ? .asked : mode == "secureField" ? .stopped : .failed)
        }
    }

    func testContinueAfterEscapeKeepsPostedInputAndDropsQueuedInstructions() async throws {
        let sink = RecordingSink(), events = Collector(), requests = Requests()
        let (brain, session) = try arm(frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events) {
            request, _, _, line in
            let text = requests.add(request)
            if text.contains(where: { $0.hasPrefix("The user gives control back:") }) {
                line("done")
            } else {
                line("click 20 40")
                line("wait 2000")
                line("click 40 40")
            }
        }
        defer { brain.shutdown() }
        XCTAssertTrue(brain.receiveIncremental(.append("Review the sample"), session: session))
        XCTAssertTrue(brain.receiveIncremental(.append("Select the queued sample"), session: session))
        let waiting = await waitUntil { events.events.contains { $0.kind == .command && $0.verb == "wait" } }
        XCTAssertTrue(waiting)
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 40), count: 1)])
        let ticket = try XCTUnwrap(brain.gate.takeOver(escape: true))
        brain.stopTask(.takeoverEscape, advance: false, ticket: ticket)
        let resumable = await waitUntil { brain.canContinue }
        XCTAssertTrue(resumable)
        brain.continueTask()
        let finished = await waitUntil { events.saidDone() && !brain.isTaskOpen }
        XCTAssertTrue(finished)
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 40), count: 1)])
        XCTAssertFalse(brain.receiveIncremental(.append("Select a late sample"), session: session))
        let resumed = try XCTUnwrap(requests.all.last)
        XCTAssertTrue(resumed.contains { $0.contains("Sent to the Mac: #1 click") && $0.contains("Never repeat") })
        XCTAssertFalse(requests.all.flatMap { $0 }.contains { $0.contains("Select the queued sample") })
    }
}
