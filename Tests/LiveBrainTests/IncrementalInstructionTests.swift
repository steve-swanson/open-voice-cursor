import CoreGraphics
import XCTest
import SkySteerCore
@testable import LiveBrain

@MainActor final class IncrementalInstructionTests: XCTestCase {
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var inputs: [[String]] = []
        private var images: [[String]] = []
        private var instructions: [String] = []
        func add(_ request: URLRequest) -> [String] {
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let messages = body?["input"] as? [[String: Any]] ?? []
            let text = messages.compactMap { $0["content"] as? String }
            let urls = messages.flatMap { $0["content"] as? [[String: Any]] ?? [] }.compactMap { $0["image_url"] as? String }
            lock.withLock {
                inputs.append(text)
                images.append(urls)
                instructions.append(body?["instructions"] as? String ?? "")
            }
            return text
        }
        var all: [[String]] { lock.withLock { inputs } }
        var imageURLs: [[String]] { lock.withLock { images } }
        var prompts: [String] { lock.withLock { instructions } }
    }

    private final class LaggingFrames: LiveFrameSource, @unchecked Sendable {
        private let lock = NSLock()
        private var frame = makeFrame(id: 1, signature: [UInt8](repeating: 100, count: Signature.columns * Signature.rows))
        private var checked: Double?
        var latest: LiveFrame? { lock.withLock { frame } }
        var checkedAt: Double { lock.withLock { checked ?? nowMs() } }
        func freezeClock() { lock.withLock { checked = nowMs() } }
        func showClickResult() {
            lock.withLock {
                frame = makeFrame(id: 2, fill: 200, signature: [UInt8](repeating: 200, count: Signature.columns * Signature.rows),
                                  capturedAt: nowMs())
                checked = frame.capturedAt + 0.1
            }
        }
        func resumeClock() { lock.withLock { checked = nil } }
    }

    private func arm(frames: LiveFrameSource, sink: any InputSink, events: Collector, desktop: FakeDesktop? = nil,
                     options: LiveOptions = LiveOptions(),
                     reader: @escaping LiveReader) throws -> (LiveBrain, IncrementalSession) {
        let brain = LiveBrain(options: options, key: "", frames: frames, desktop: desktop ?? FakeDesktop(), sink: sink,
                              log: nil, onEvent: events.add, reader: reader)
        brain.start()
        return (brain, try XCTUnwrap(brain.beginIncremental(from: brain.gate.ticket)))
    }

    private nonisolated static func resultFrame(_ id: Int, fill: UInt8) -> LiveFrame {
        let frame = makeFrame(id: id, fill: fill)
        return LiveFrame(id: id, jpeg: frame.jpeg + Data([fill]), geometry: frame.geometry, capturedAt: nowMs(),
                         signature: [UInt8](repeating: fill, count: Signature.columns * Signature.rows),
                         pixels: frame.pixels, width: frame.width, height: frame.height)
    }

    func testLateResultPreservesQueueWhenFocusIsReplacedInTheSameWindow() async throws {
        for changeDuringReply in [false, true] {
            let frames = FakeFrames(Self.resultFrame(1, fill: 100)), sink = RecordingSink(), events = Collector()
            let desktop = FakeDesktop()
            let calls = Counter(), initialReplyDelivered = Counter(), requests = Requests()
            let (initialReply, releaseInitial) = AsyncStream<Void>.makeStream()
            let (lateReply, releaseLate) = AsyncStream<Void>.makeStream()
            let (brain, session) = try arm(frames: frames, sink: sink, events: events, desktop: desktop) { request, _, first, line in
                _ = requests.add(request)
                first()
                switch calls.next() {
                case 1:
                    line("type Sample")
                    line("key return")
                    line("done")
                case 2:
                    for await _ in initialReply { break }
                    line("finish unverified Still pending")
                    _ = initialReplyDelivered.next()
                case 3:
                    for await _ in lateReply { break }
                    line("done")
                case 4:
                    line("click 60 40")
                    line("done")
                default:
                    line("done")
                }
            }
            defer { releaseInitial.finish(); releaseLate.finish(); brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Submit the sample"), session: session))
            let checking = await waitUntil { calls.count == 2 }
            XCTAssertTrue(checking)
            XCTAssertTrue(brain.receiveIncremental(.append("Open the next sample"), session: session))
            let result: LiveFrame
            let oldField = desktop.focused.element
            if changeDuringReply {
                desktop.focused = known("", role: "AXTextField")
                result = Self.resultFrame(2, fill: 180)
                frames.latest = result
                releaseInitial.yield()
            } else {
                releaseInitial.yield()
                let delivered = await waitUntil { initialReplyDelivered.count == 1 }
                XCTAssertTrue(delivered)
                result = Self.resultFrame(2, fill: 180)
                frames.latest = result
            }
            let looking = await waitUntil { calls.count == 3 || !brain.isTaskOpen }
            XCTAssertTrue(looking)
            XCTAssertEqual(calls.count, 3)
            XCTAssertEqual(sink.actions, [.text("Sample"), .key(try XCTUnwrap(KeyChord("return")))])
            XCTAssertFalse(events.saidDone())
            XCTAssertTrue(brain.gate.isCurrent(session))
            guard calls.count == 3 else { continue }
            XCTAssertEqual(events.events.filter { $0.kind == .request }.map(\.frameID), [1, 1, 2])
            XCTAssertTrue(requests.all[2].contains { $0.contains("Read-only verification") && $0.contains("Sent to the Mac: #1 type, #2 key") })
            XCTAssertEqual(requests.imageURLs[2], [result.dataURL])
            if !changeDuringReply { desktop.focused = known("", role: "AXTextField") }
            XCTAssertNotEqual(desktop.focused.element, oldField)
            releaseLate.yield()
            let drained = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(drained)
            XCTAssertEqual(sink.actions, [.text("Sample"), .key(try XCTUnwrap(KeyChord("return"))),
                                          .click(CGPoint(x: 60, y: 40), count: 1)])
            XCTAssertEqual(events.kinds().filter { $0 == .finished }.count, 2)
            XCTAssertTrue(brain.gate.isCurrent(session))
        }
    }

    func testLateResultDoesNotCheckUnchangedScreenNoiseOrStalledFrames() async throws {
        let frames = FakeFrames(Self.resultFrame(1, fill: 100)), sink = RecordingSink(), events = Collector(), calls = Counter()
        let (brain, session) = try arm(frames: frames, sink: sink, events: events) { _, _, _, line in
            _ = calls.next()
            line("key return")
            line("finish unverified Still pending")
        }
        defer { brain.shutdown() }
        XCTAssertTrue(brain.receiveIncremental(.append("Submit the sample"), session: session))
        let sent = await waitUntil { sink.actions.count == 1 }
        XCTAssertTrue(sent)
        XCTAssertTrue(brain.receiveIncremental(.append("Open the next sample"), session: session))
        frames.latest = Self.resultFrame(2, fill: 105)
        let idle = await waitUntil(7) { !brain.isTaskOpen }
        XCTAssertTrue(idle)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(sink.actions, [.key(try XCTUnwrap(KeyChord("return")))])
        XCTAssertEqual(events.events.last?.kind, .finishedUnverified)
        XCTAssertFalse(brain.gate.isCurrent(session))
        XCTAssertTrue(brain.canContinue)

        let stalled = LaggingFrames(), stalledEvents = Collector(), stalledCalls = Counter(), stalledSink = RecordingSink()
        // A readable baseline lets the late check reach the stalled capture.
        let (other, otherSession) = try arm(frames: stalled, sink: stalledSink, events: stalledEvents) { _, _, _, line in
            _ = stalledCalls.next()
            line("key return")
            line("finish unverified Still pending")
        }
        defer { other.shutdown() }
        XCTAssertTrue(other.receiveIncremental(.append("Submit the sample"), session: otherSession))
        let stalledSent = await waitUntil { stalledSink.actions.count == 1 }
        XCTAssertTrue(stalledSent)
        stalled.showClickResult()
        let stalledIdle = await waitUntil(7) { !other.isTaskOpen }
        XCTAssertTrue(stalledIdle)
        XCTAssertEqual(stalledCalls.count, 1)
        XCTAssertEqual(stalledEvents.events.last?.kind, .finishedUnverified)
    }

    func testLateResultRechecksAfterLoadingOrAnOutdatedDone() async throws {
        for firstReply in ["finish unverified Loading", "wait 10000", "done"] {
            let frames = FakeFrames(Self.resultFrame(1, fill: 100)), sink = RecordingSink(), events = Collector(), calls = Counter()
            let (reply, release) = AsyncStream<Void>.makeStream()
            let (brain, session) = try arm(frames: frames, sink: sink, events: events) { _, _, _, line in
                switch calls.next() {
                case 1:
                    line("key return")
                    line("finish unverified Still pending")
                case 2:
                    for await _ in reply { break }
                    line(firstReply)
                default:
                    line("done")
                }
            }
            defer { release.finish(); brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Submit the sample"), session: session))
            let sent = await waitUntil { sink.actions.count == 1 }
            XCTAssertTrue(sent)
            frames.latest = Self.resultFrame(2, fill: 160)
            let checking = await waitUntil { calls.count == 2 }
            XCTAssertTrue(checking)
            frames.latest = Self.resultFrame(3, fill: 220)
            release.yield()
            let idle = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(idle)
            XCTAssertEqual(events.events.filter { $0.kind == .request }.map(\.frameID), [1, 2, 3])
            XCTAssertEqual(events.events.last?.kind, .finished)
            XCTAssertEqual(sink.actions, [.key(try XCTUnwrap(KeyChord("return")))])
        }
    }

    func testLateResultRejectsContradictoryRepliesEvenAfterDone() async throws {
        for forbidden in ["key return", "type Sample", "open_app Notes", "answer Sample"] {
            let frames = FakeFrames(Self.resultFrame(1, fill: 100)), sink = RecordingSink(), events = Collector()
            let desktop = FakeDesktop(), calls = Counter()
            let (brain, session) = try arm(frames: frames, sink: sink, events: events, desktop: desktop) { _, _, _, line in
                if calls.next() == 1 {
                    line("key return")
                    line("finish unverified Still pending")
                } else {
                    line("done")
                    line(forbidden)
                }
            }
            defer { brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Submit the sample"), session: session))
            let sent = await waitUntil { sink.actions.count == 1 }
            XCTAssertTrue(sent)
            XCTAssertTrue(brain.receiveIncremental(.append("Open the next sample"), session: session))
            frames.latest = Self.resultFrame(2, fill: 180)
            let idle = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(idle)
            XCTAssertEqual(calls.count, 2)
            XCTAssertEqual(events.events.last?.kind, .finishedUnverified, forbidden)
            XCTAssertEqual(sink.actions, [.key(try XCTUnwrap(KeyChord("return")))], forbidden)
            XCTAssertTrue(desktop.opened.isEmpty)
        }
    }

    func testLateResultCannotFinishAfterContextChangesOrInstructionIsReplaced() async throws {
        for change in ["app", "foreign focus", "unreadable focus", "password", "window", "display", "secure", "cancel", "correct", "escape"] {
            let frames = FakeFrames(Self.resultFrame(1, fill: 100)), sink = RecordingSink(), events = Collector()
            let desktop = FakeDesktop(), calls = Counter()
            let (reply, release) = AsyncStream<Void>.makeStream()
            let (brain, session) = try arm(frames: frames, sink: sink, events: events, desktop: desktop) { _, _, _, line in
                switch calls.next() {
                case 1:
                    line("key return")
                    line("finish unverified Still pending")
                case 2:
                    for await _ in reply { break }
                    line("done")
                default:
                    line("answer Sample")
                }
            }
            defer { release.finish(); brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Submit the sample"), session: session))
            let sent = await waitUntil { sink.actions.count == 1 }
            XCTAssertTrue(sent)
            XCTAssertTrue(brain.receiveIncremental(.append("Open the next sample"), session: session))
            frames.latest = Self.resultFrame(2, fill: 180)
            let checking = await waitUntil { calls.count == 2 }
            XCTAssertTrue(checking, change)
            switch change {
            case "app": desktop.front = (99, "com.example.other")
            case "foreign focus": desktop.focused = known("", role: "AXTextField", pid: 99)
            case "unreadable focus": desktop.focused = LiveTarget()
            case "password": desktop.focused = known("", role: "AXTextField", isPassword: true)
            case "window": desktop.windowList = [WindowStamp(id: 2, pid: 42, bounds: desktop.display(), isOwn: false)]
            case "display": desktop.displayRect.origin.x += 20
            case "secure": desktop.secureInput = true
            case "cancel": XCTAssertTrue(brain.receiveIncremental(.cancel, session: session))
            case "correct": XCTAssertTrue(brain.receiveIncremental(.correct("Read the sample"), session: session))
            default:
                let ticket = try XCTUnwrap(brain.gate.takeOver(escape: true))
                brain.stopTask(.takeoverEscape, advance: false, ticket: ticket)
            }
            release.yield()
            let idle = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(idle, change)
            XCTAssertFalse(events.saidDone(), change)
            XCTAssertEqual(calls.count, change == "correct" ? 3 : 2, change)
            XCTAssertEqual(sink.actions, [.key(try XCTUnwrap(KeyChord("return")))], change)
            if change == "correct" { XCTAssertEqual(events.events.last?.kind, .answered) }
        }
    }

    func testLateResultStaysBoundToTheWindowWhereInputWasSent() async throws {
        let frames = FakeFrames(Self.resultFrame(1, fill: 100)), sink = RecordingSink(), events = Collector()
        let desktop = FakeDesktop(), calls = Counter()
        let (actionReply, finishAction) = AsyncStream<Void>.makeStream()
        let (verificationReply, finishVerification) = AsyncStream<Void>.makeStream()
        let (brain, session) = try arm(frames: frames, sink: sink, events: events, desktop: desktop) { _, _, _, line in
            if calls.next() == 1 {
                line("key return")
                for await _ in actionReply { break }
                line("done")
            } else {
                for await _ in verificationReply { break }
                line("finish unverified Still pending")
            }
        }
        defer { finishAction.finish(); finishVerification.finish(); brain.shutdown() }
        XCTAssertTrue(brain.receiveIncremental(.append("Submit the sample"), session: session))
        let sent = await waitUntil { sink.actions.count == 1 }
        XCTAssertTrue(sent)
        desktop.windowList = [WindowStamp(id: 2, pid: 42, bounds: desktop.display(), isOwn: false)]
        finishAction.yield()
        let checking = await waitUntil { calls.count == 2 }
        XCTAssertTrue(checking)
        frames.latest = Self.resultFrame(2, fill: 180)
        finishVerification.yield()
        let idle = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(idle)
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(events.events.last?.kind, .finishedUnverified)
        XCTAssertEqual(sink.actions, [.key(try XCTUnwrap(KeyChord("return")))])
    }

    func testLateResultPromptDoesNotCarryOverToContinue() async throws {
        let frames = FakeFrames(Self.resultFrame(1, fill: 100)), sink = RecordingSink(), events = Collector()
        let calls = Counter(), requests = Requests()
        let (brain, session) = try arm(frames: frames, sink: sink, events: events) { request, _, _, line in
            _ = requests.add(request)
            switch calls.next() {
            case 1:
                line("key return")
                line("finish unverified Still pending")
            case 2: line("key return")
            default: line("done")
            }
        }
        defer { brain.shutdown() }
        XCTAssertTrue(brain.receiveIncremental(.append("Submit the sample"), session: session))
        let sent = await waitUntil { sink.actions.count == 1 }
        XCTAssertTrue(sent)
        frames.latest = Self.resultFrame(2, fill: 180)
        let paused = await waitUntil { !brain.isTaskOpen && brain.canContinue }
        XCTAssertTrue(paused)
        XCTAssertEqual(calls.count, 2)
        brain.continueTask()
        let finished = await waitUntil { events.saidDone() }
        XCTAssertTrue(finished)
        let prompt = try XCTUnwrap(requests.all.last)
        XCTAssertTrue(prompt.contains { $0.contains("Sent to the Mac: #1 key") })
        XCTAssertFalse(prompt.contains { $0.contains("Read-only verification") })
        XCTAssertEqual(sink.actions, [.key(try XCTUnwrap(KeyChord("return")))])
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

    func testTransportErrorAndUnsafeInputAbortTheQueue() async throws {
        for mode in ["transport", "invalidCommand", "secureField"] {
            let sink = RecordingSink(), events = Collector(), requests = Requests(), desktop = FakeDesktop()
            desktop.secureInput = mode == "secureField"
            let (brain, session) = try arm(frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events, desktop: desktop) {
                request, _, _, line in
                _ = requests.add(request)
                switch mode {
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
            XCTAssertEqual(events.events.last?.kind, mode == "secureField" ? .stopped : .failed)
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

    func testEarlyClickResultIsFreshWithLaggingCaptureClock() async throws {
        let frames = LaggingFrames(), sink = RecordingSink(), events = Collector(), calls = Counter()
        var options = LiveOptions()
        options.settle = 500
        let (brain, session) = try arm(frames: frames, sink: sink, events: events, options: options) { _, _, _, line in
            switch calls.next() {
            case 1: line("click 20 40")
            case 2:
                frames.resumeClock()
                line("done")
            case 3: line("click 60 40")
            default: line("done")
            }
        }
        defer { brain.shutdown() }
        brain.onIncrementalTiming = {
            if $0.stage == .inputHandoff, $0.sequence == 1 { frames.freezeClock() }
        }
        XCTAssertTrue(brain.receiveIncremental(.append("Open the sample"), session: session))
        XCTAssertTrue(brain.receiveIncremental(.append("Open the next sample"), session: session))
        let posted = await waitUntil { events.kinds().contains(.posted) }
        XCTAssertTrue(posted)
        frames.showClickResult()
        let done = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(done)
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 40), count: 1), .click(CGPoint(x: 60, y: 40), count: 1)])
        XCTAssertEqual(events.events.filter { $0.kind == .request }.map(\.frameID), [1, 2, 2, 2])
    }

    func testLiveTerminalWithNoWindowOrChangedFocusAcceptsOnlyFreshSpeech() async throws {
        for (windowPID, changesFocus, changesScreen, command, terminal, expectedNote) in [
            (nil as Int32?, false, false, "finish unavailable The sample is not visible.", LabEvent.Kind.failed,
             "The sample is not visible."),
            (99, false, false, "ask_user Which sample should I open?", .asked, "Which sample should I open?"),
            (42, true, false, "ask_user Which sample should I open?", .asked, "Which sample should I open?"),
            (42, true, true, "ask_user Which sample should I open?", .asked, "What action and target did you mean?")
        ] {
            let desktop = FakeDesktop(), sink = RecordingSink(), events = Collector(), calls = Counter()
            desktop.front = (42, "com.apple.finder")
            desktop.windowList = windowPID.map { [WindowStamp(id: 1, pid: $0, bounds: desktop.display(), isOwn: false)] } ?? []
            let frames = FakeFrames(Self.resultFrame(1, fill: 100))
            let (reply, release) = AsyncStream<Void>.makeStream()
            let (brain, session) = try arm(frames: frames, sink: sink, events: events, desktop: desktop) { _, _, _, line in
                if calls.next() == 1 {
                    for await _ in reply { break }
                    line(command)
                    line("key return")
                } else {
                    line("done")
                }
            }
            defer { release.finish(); brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Open a sample"), session: session))
            XCTAssertTrue(brain.receiveIncremental(.append("Activate its default control"), session: session))
            let started = await waitUntil { calls.count == 1 }
            XCTAssertTrue(started)
            if changesFocus { desktop.focused = known("Other field", role: "AXTextField") }
            if changesScreen { frames.latest = Self.resultFrame(2, fill: 180) }
            release.yield()
            let idle = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(idle)
            XCTAssertEqual(events.events.last?.kind, terminal)
            XCTAssertEqual(events.events.last?.note, expectedNote)
            XCTAssertTrue(brain.gate.isCurrent(session))
            if terminal != .asked { XCTAssertFalse(brain.canContinue) }
            XCTAssertEqual(calls.count, 1)
            XCTAssertTrue(sink.actions.isEmpty)
            guard brain.receiveIncremental(.append("Check the current selection"), session: session) else {
                XCTFail("The stream rejected fresh speech")
                continue
            }
            let completed = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(completed)
            XCTAssertEqual(events.events.last?.kind, .finishedWithoutAction)
            XCTAssertEqual(calls.count, 2)
        }
    }

    func testDelayedFinderOpenShortcutAcrossAppsAcceptsOnlyFreshSpeech() async throws {
        for (shortcut, finder, oldKeyInOpenReply, keepsTalk) in [
            ("cmd+o", true, false, true), ("cmd+o", true, true, true), ("cmd+down", true, false, true),
            ("cmd+o", false, false, false), ("cmd+p", true, false, false)
        ] {
            let frames = FakeFrames(Self.resultFrame(1, fill: 100)), sink = RecordingSink(), events = Collector()
            let desktop = FakeDesktop(), calls = Counter(), requests = Requests()
            if finder { desktop.front = (42, "com.apple.finder") }
            let (openingReply, releaseOpening) = AsyncStream<Void>.makeStream()
            let (verificationReply, releaseVerification) = AsyncStream<Void>.makeStream()
            let (brain, session) = try arm(frames: frames, sink: sink, events: events, desktop: desktop) { request, _, _, line in
                _ = requests.add(request)
                switch calls.next() {
                case 1:
                    line("click 20 40")
                    line("key " + shortcut)
                    for await _ in openingReply { break }
                    if oldKeyInOpenReply { line("key return") }
                    line("done")
                case 2 where !oldKeyInOpenReply:
                    for await _ in verificationReply { break }
                    line("finish unverified Still opening.")
                    line("key return")
                case 2 where oldKeyInOpenReply, 3 where !oldKeyInOpenReply: line("click 60 40")
                default: line("done")
                }
            }
            defer { releaseOpening.finish(); releaseVerification.finish(); brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Open the selected sample"), session: session))
            XCTAssertTrue(brain.receiveIncremental(.append("Activate its default control"), session: session))
            let sent = await waitUntil { sink.actions.count == 2 }
            XCTAssertTrue(sent)
            if !oldKeyInOpenReply {
                frames.latest = Self.resultFrame(2, fill: 150)
                releaseOpening.yield()
                let verifying = await waitUntil { calls.count == 2 }
                XCTAssertTrue(verifying)
            }
            desktop.front = (99, "com.example.viewer")
            desktop.windowList = [WindowStamp(id: 2, pid: 99, bounds: desktop.display(), isOwn: false)]
            desktop.focused = known("", role: "AXTextField", pid: 99)
            desktop.targets = [known("Sample control", pid: 99)]
            frames.latest = Self.resultFrame(3, fill: 200)
            if oldKeyInOpenReply { releaseOpening.yield() } else { releaseVerification.yield() }
            let idle = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(idle)
            XCTAssertEqual(events.events.last?.kind, .finishedUnverified)
            XCTAssertEqual(events.events.last?.reason, keepsTalk ? .windowChanged : nil)
            XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 40), count: 1), .key(try XCTUnwrap(KeyChord(shortcut)))])
            XCTAssertEqual(brain.canContinue, !keepsTalk)
            XCTAssertEqual(brain.gate.isCurrent(session), keepsTalk)
            let requestsBeforeFollowUp = oldKeyInOpenReply ? 1 : 2
            XCTAssertEqual(calls.count, requestsBeforeFollowUp)
            if !keepsTalk {
                XCTAssertFalse(brain.receiveIncremental(.append("Select the sample control"), session: session))
                continue
            }
            guard brain.receiveIncremental(.append("Select the sample control"), session: session) else {
                XCTFail("The stream rejected fresh speech")
                continue
            }
            let completed = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(completed)
            XCTAssertEqual(sink.actions.count, 3)
            XCTAssertEqual(sink.actions.last, .click(CGPoint(x: 60, y: 40), count: 1))
            XCTAssertEqual(requests.imageURLs[requestsBeforeFollowUp], [try XCTUnwrap(frames.latest?.dataURL)])
            XCTAssertFalse(requests.all.flatMap { $0 }.contains { $0.contains("Activate its default control") })
        }
    }

    func testFinderOpenBoundsTheWaitForTheSameSafeViewer() async throws {
        for outcome in ["ready", "timeout", "escape", "new speech", "secure", "foreign focus", "another window"] {
            let frames = FakeFrames(Self.resultFrame(1, fill: 100)), sink = RecordingSink(), events = Collector()
            let desktop = FakeDesktop(), calls = Counter(), requests = Requests()
            desktop.front = (42, "com.apple.finder")
            let (opening, releaseOpening) = AsyncStream<Void>.makeStream()
            let (verification, releaseVerification) = AsyncStream<Void>.makeStream()
            let (brain, session) = try arm(frames: frames, sink: sink, events: events, desktop: desktop) { request, _, _, line in
                _ = requests.add(request)
                switch calls.next() {
                case 1:
                    line("key cmd+o")
                    for await _ in opening { break }
                    line("done")
                case 2:
                    for await _ in verification { break }
                    line("finish unverified Still opening.")
                    line("key return")
                default: line("done")
                }
            }
            defer { releaseOpening.finish(); releaseVerification.finish(); brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Open the selected sample"), session: session))
            XCTAssertTrue(brain.receiveIncremental(.append("Activate its default control"), session: session))
            let sent = await waitUntil { sink.actions.count == 1 }
            XCTAssertTrue(sent)
            frames.latest = Self.resultFrame(2, fill: 150)
            releaseOpening.yield()
            let verifying = await waitUntil { calls.count == 2 }
            XCTAssertTrue(verifying)

            desktop.front = (99, "com.example.viewer")
            desktop.windowList = [WindowStamp(id: 2, pid: 99, bounds: desktop.display(), isOwn: false)]
            desktop.focused = LiveTarget()
            var focusReads = 0
            desktop.onFocus = { focusReads += 1 }
            let started = nowMs()
            releaseVerification.yield()
            let checked = await waitUntil { focusReads > 0 }
            XCTAssertTrue(checked, outcome)
            XCTAssertTrue(brain.isTaskOpen, outcome)
            XCTAssertTrue(brain.gate.isCurrent(session), outcome)
            switch outcome {
            case "ready":
                desktop.focused = known("", role: "AXTextField", pid: 99)
                let checkedWithoutFrame = await waitUntil { focusReads >= 2 }
                XCTAssertTrue(checkedWithoutFrame)
                XCTAssertTrue(brain.isTaskOpen)
                frames.latest = Self.resultFrame(3, fill: 200)
            case "escape":
                let ticket = brain.gate.advance(stop: true)
                let readsAtRevocation = focusReads
                try await Task.sleep(for: .milliseconds(80))
                XCTAssertEqual(focusReads, readsAtRevocation)
                XCTAssertTrue(brain.isTaskOpen, "The bridge still owns the stop event")
                XCTAssertFalse(events.kinds().contains(.finishedUnverified))
                brain.stopTask(.takeoverEscape, advance: false, ticket: ticket)
            case "new speech":
                XCTAssertTrue(brain.receiveIncremental(.append("Select another sample"), session: session))
            case "secure":
                desktop.secureInput = true
            case "foreign focus":
                desktop.focused = known("", role: "AXTextField", pid: 42)
            case "another window":
                desktop.windowList = [WindowStamp(id: 3, pid: 99, bounds: desktop.display(), isOwn: false)]
                desktop.focused = known("", role: "AXTextField", pid: 99)
                frames.latest = Self.resultFrame(3, fill: 200)
            default: break
            }
            let idle = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(idle, outcome)
            XCTAssertEqual(sink.actions, [.key(try XCTUnwrap(KeyChord("cmd+o")))], outcome)
            XCTAssertEqual(calls.count, 2, outcome)
            XCTAssertEqual(brain.gate.isCurrent(session), outcome == "ready", outcome)
            switch outcome {
            case "ready":
                XCTAssertEqual(events.events.last?.kind, .finishedUnverified)
                XCTAssertEqual(events.events.last?.reason, .windowChanged)
                XCTAssertFalse(brain.canContinue)
                if brain.receiveIncremental(.append("Check the current selection"), session: session) {
                    let completed = await waitUntil { !brain.isTaskOpen }
                    XCTAssertTrue(completed)
                    XCTAssertEqual(requests.imageURLs.last, [try XCTUnwrap(frames.latest?.dataURL)])
                    XCTAssertFalse(requests.all.flatMap { $0 }.contains { $0.contains("Activate its default control") })
                } else { XCTFail("The stream rejected fresh speech") }
            case "timeout":
                XCTAssertGreaterThanOrEqual(nowMs() - started, 550)
                XCTAssertLessThan(nowMs() - started, 1_250)
                XCTAssertEqual(events.events.last?.kind, .finishedUnverified)
            case "escape":
                XCTAssertLessThan(nowMs() - started, 550)
                XCTAssertEqual(events.events.last?.reason, .takeoverEscape)
            default:
                XCTAssertLessThan(nowMs() - started, 550)
                XCTAssertNotEqual(events.events.last?.reason, .windowChanged, outcome)
            }
        }
    }

    func testLiveTerminalStopsForSecureFocusOrHeldButtonWithAnExplanation() async throws {
        for (holdsButton, asksQuestion) in [(false, false), (true, false), (false, true)] {
            let desktop = FakeDesktop(), sink = RecordingSink(), events = Collector(), calls = Counter()
            let (reply, release) = AsyncStream<Void>.makeStream()
            let (brain, session) = try arm(frames: FakeFrames(Self.resultFrame(1, fill: 100)), sink: sink,
                                          events: events, desktop: desktop) { _, _, _, line in
                _ = calls.next()
                if holdsButton { line("hold 20 40") }
                for await _ in reply { break }
                line(asksQuestion ? "ask_user Which sample should I open?" : "finish unavailable Only the first sample is visible.")
                line("key return")
            }
            defer { release.finish(); brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Select a sample"), session: session))
            XCTAssertTrue(brain.receiveIncremental(.append("Activate its default control"), session: session))
            let ready = await waitUntil { holdsButton ? sink.actions.count == 1 : calls.count == 1 }
            XCTAssertTrue(ready)
            if !holdsButton { desktop.secureInput = true }
            release.yield()
            let idle = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(idle)
            let stopped = try XCTUnwrap(events.events.last)
            XCTAssertEqual(stopped.kind, .stopped)
            let reason: Rejection = holdsButton ? .invalid : .secureField
            XCTAssertEqual(stopped.reason, reason)
            let explanation = holdsButton ? "The reply ended with a mouse button held." : reason.text
            let fallback = asksQuestion ? "The instruction needs clarification. Check the screen before trying again."
                : Rejection.targetUnavailable.text
            XCTAssertEqual(stopped.note, explanation + " " + fallback)
            let point = CGPoint(x: 20, y: 40)
            XCTAssertEqual(sink.actions, holdsButton ? [.dragDown(point), .dragUp(point)] : [])
            XCTAssertEqual(calls.count, 1)
            XCTAssertFalse(brain.gate.isHolding)
            XCTAssertFalse(brain.gate.isCurrent(session))
            XCTAssertFalse(brain.canContinue)
        }
    }

    func testUnverifiedDoubleClickAcrossWindowsAcceptsOnlyFreshSpeech() async throws {
        for destination in ["window", "app", "secure", "old key"] {
            let frames = FakeFrames(Self.resultFrame(1, fill: 100)), sink = RecordingSink(), events = Collector()
            let desktop = FakeDesktop(), calls = Counter(), requests = Requests()
            let (reply, release) = AsyncStream<Void>.makeStream()
            let (brain, session) = try arm(frames: frames, sink: sink, events: events, desktop: desktop) { request, _, _, line in
                _ = requests.add(request)
                switch calls.next() {
                case 1:
                    line("click 20 40 double")
                    for await _ in reply { break }
                    if destination == "old key" { line("key return") }
                    line("done")
                case 2 where destination != "old key": line("finish unverified The result is unclear.")
                case 2 where destination == "old key", 3 where destination != "old key": line("click 60 40")
                default: line("done")
                }
            }
            defer { release.finish(); brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Open the sample"), session: session))
            XCTAssertTrue(brain.receiveIncremental(.append("Activate its default control"), session: session))
            let sent = await waitUntil { sink.actions.count == 2 }
            XCTAssertTrue(sent)
            let pid: Int32 = destination == "app" ? 99 : 42
            if pid == 99 { desktop.front = (pid, "com.example.other") }
            desktop.windowList = [WindowStamp(id: 2, pid: pid, bounds: desktop.display(), isOwn: false)]
            desktop.focused = known("", role: "AXTextField", pid: pid)
            desktop.targets = [known("Sample control", pid: pid)]
            desktop.secureInput = destination == "secure"
            frames.latest = Self.resultFrame(2, fill: 180)
            release.yield()
            let idle = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(idle)
            XCTAssertEqual(events.events.last?.kind, .finishedUnverified)
            let requestsBeforeFollowUp = destination == "old key" ? 1 : 2
            XCTAssertEqual(calls.count, requestsBeforeFollowUp)
            XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 40), count: 1), .click(CGPoint(x: 20, y: 40), count: 2)])
            XCTAssertEqual(brain.gate.isCurrent(session), destination != "secure")
            guard destination != "secure" else { continue }
            XCTAssertEqual(brain.canContinue, false)
            XCTAssertTrue(events.events.last?.note?.contains("different window") == true)
            guard brain.receiveIncremental(.append("Select the sample control"), session: session) else { continue }
            let done = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(done)
            XCTAssertEqual(sink.actions.last, .click(CGPoint(x: 60, y: 40), count: 1))
            XCTAssertEqual(sink.actions.count, 3)
            XCTAssertEqual(requests.imageURLs[requestsBeforeFollowUp], [frames.latest?.dataURL].compactMap { $0 })
            XCTAssertFalse(requests.all.flatMap { $0 }.contains { $0.contains("Activate its default control") })
        }
    }

    func testConfirmedOpenAppPlansFollowOnFromTheNewApp() async throws {
        let frames = FakeFrames(Self.resultFrame(1, fill: 100)), sink = RecordingSink(), events = Collector()
        let desktop = FakeDesktop(), calls = Counter(), requests = Requests()
        let opened = Self.resultFrame(2, fill: 180)
        desktop.beforeOpening = {
            desktop.front = (99, "com.example.other")
            desktop.windowList = [WindowStamp(id: 2, pid: 99, bounds: desktop.display(), isOwn: false)]
            desktop.focused = known("", role: "AXTextField", pid: 99)
            desktop.targets = [known("Sample control", pid: 99)]
            frames.latest = opened
        }
        defer { desktop.beforeOpening = nil }
        let (brain, session) = try arm(frames: frames, sink: sink, events: events, desktop: desktop) { request, _, _, line in
            _ = requests.add(request)
            switch calls.next() {
            case 1:
                line("open_app Sample Viewer")
                line("click 20 40")
            case 3: line("click 60 40")
            default: line("done")
            }
        }
        defer { brain.shutdown() }
        XCTAssertTrue(brain.receiveIncremental(.append("Switch to the viewer"), session: session))
        XCTAssertTrue(brain.receiveIncremental(.append("Select the sample control"), session: session))
        let idle = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(idle)
        XCTAssertEqual(desktop.opened, ["Sample Viewer"])
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 60, y: 40), count: 1)])
        XCTAssertEqual(events.events.filter { $0.kind == .request }.map(\.frameID), [1, 2, 2, 2])
        XCTAssertEqual(requests.imageURLs[2], [opened.dataURL])
        XCTAssertTrue(brain.gate.isCurrent(session))
    }

    func testStaleClickReplansTheSameInstructionBeforeDrainingTheQueue() async throws {
        let frames = LaggingFrames(), sink = RecordingSink(), events = Collector(), calls = Counter(), requests = Requests()
        let (brain, session) = try arm(frames: frames, sink: sink, events: events) { request, _, _, line in
            _ = requests.add(request)
            switch calls.next() {
            case 1: line("key cmd+f")
            case 3: line("key pagedown")
                line("wait 300")
            case 4: frames.showClickResult()
                line("click 20 40")
                line("click 40 40")
                line("done")
                return
            case 5: line("click 70 40")
            case 7: line("click 90 40")
            default: line("done")
            }
        }
        defer { brain.shutdown() }
        XCTAssertTrue(brain.receiveIncremental(.append("Find the sample"), session: session))
        let found = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(found)
        XCTAssertTrue(brain.receiveIncremental(.append("Move the view and select the sample"), session: session))
        XCTAssertTrue(brain.receiveIncremental(.append("Select the next sample"), session: session))
        let refused = await waitUntil { events.events.contains { $0.kind == .command && $0.verb == "click" } }
        XCTAssertTrue(refused)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(calls.count, 4, "A stale capture must not be sent back to the planner")
        frames.resumeClock()
        let idle = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(idle)
        XCTAssertEqual(sink.actions, [.key(try XCTUnwrap(KeyChord("cmd+f"))), .key(try XCTUnwrap(KeyChord("pagedown"))),
                                      .click(CGPoint(x: 70, y: 40), count: 1), .click(CGPoint(x: 90, y: 40), count: 1)])
        XCTAssertTrue(brain.gate.isCurrent(session))
        XCTAssertFalse(events.kinds().contains(.stopped))
        let recovered = requests.all.dropFirst(4).first ?? []
        XCTAssertTrue(recovered.contains("Instruction: Move the view and select the sample"))
        XCTAssertTrue(recovered.contains { $0.contains("key: sent") })
        XCTAssertTrue(recovered.contains { $0.contains("click: not done") })
    }

    func testUnreadableStaleClickEndsOnlyTheInstructionAndExplainsFromFreshScreen() async throws {
        let frames = FakeFrames(Self.resultFrame(1, fill: 100)), sink = RecordingSink(), events = Collector()
        let desktop = FakeDesktop(), calls = Counter(), requests = Requests()
        desktop.targets = [LiveTarget(), LiveTarget(), LiveTarget()]
        let update = Self.resultFrame(2, fill: 200)
        let (brain, session) = try arm(frames: frames, sink: sink, events: events, desktop: desktop) { request, _, _, line in
            _ = requests.add(request)
            switch calls.next() {
            case 1: line("key pagedown")
            case 2:
                frames.latest = update
                line("click 20 40")
                line("key return")
            case 3: line("finish unavailable Only the first sample is visible.")
            case 4: line("click 60 40")
            default: line("done")
            }
        }
        defer { brain.shutdown() }
        XCTAssertTrue(brain.receiveIncremental(.append("Select the missing sample"), session: session))
        XCTAssertTrue(brain.receiveIncremental(.append("Activate that selection"), session: session))
        let idle = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(idle)
        XCTAssertEqual(events.events.last?.kind, .failed)
        XCTAssertEqual(events.events.last?.note, "Only the first sample is visible.")
        XCTAssertEqual(sink.actions, [.key(try XCTUnwrap(KeyChord("pagedown")))])
        XCTAssertFalse(brain.canContinue)
        XCTAssertTrue(brain.gate.isCurrent(session))
        let explanation = try XCTUnwrap(requests.all.dropFirst(2).first)
        XCTAssertTrue(explanation.contains { $0.contains("Read-only explanation") && $0.contains("Not done: #2 click") })
        XCTAssertTrue(requests.prompts.first?.contains("finish unavailable <brief explanation>") == true)
        XCTAssertTrue(requests.prompts.first?.contains("do not claim it is the end") == true)
        XCTAssertTrue(requests.prompts.first?.contains("Speech can spell out punctuation") == true)
        XCTAssertTrue(requests.prompts.first?.contains("such as Cmd+O") == true)
        XCTAssertTrue(requests.prompts.first?.contains("A vague acknowledgement does not identify a target") == true)
        XCTAssertEqual(requests.imageURLs[2], [update.dataURL])
        XCTAssertTrue(brain.receiveIncremental(.append("Select the first sample"), session: session))
        let done = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(done)
        XCTAssertEqual(sink.actions, [.key(try XCTUnwrap(KeyChord("pagedown"))), .click(CGPoint(x: 60, y: 40), count: 1)])
        XCTAssertFalse(requests.all.flatMap { $0 }.contains { $0.contains("Activate that selection") })
        XCTAssertTrue(requests.all[3].contains { $0.contains("Only the first sample is visible.") && $0.contains("Do not repeat earlier input") })
    }

    func testStaleClickAfterRetryLimitNeverActsOnExplanationReply() async throws {
        for stop in [nil, Rejection.secureField, .takeoverEscape] {
            let frames = FakeFrames(Self.resultFrame(1, fill: 100)), sink = RecordingSink(), events = Collector()
            let desktop = FakeDesktop(), calls = Counter()
            let (reply, release) = AsyncStream<Void>.makeStream()
            let (brain, session) = try arm(frames: frames, sink: sink, events: events, desktop: desktop) { _, _, _, line in
                let call = calls.next()
                switch call {
                case 1: line("key pagedown")
                case 2...4:
                    frames.latest = Self.resultFrame(call, fill: call.isMultiple(of: 2) ? 200 : 100)
                    line("click 20 40")
                default:
                    for await _ in reply { break }
                    line("finish unavailable The target is missing.")
                    line("click 60 40")
                }
            }
            defer { release.finish(); brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Select the sample"), session: session))
            XCTAssertTrue(brain.receiveIncremental(.append("Activate that selection"), session: session))
            let explaining = await waitUntil { calls.count == 5 }
            XCTAssertTrue(explaining)
            switch stop {
            case .secureField: desktop.secureInput = true
            case .takeoverEscape:
                let ticket = try XCTUnwrap(brain.gate.takeOver(escape: true))
                brain.stopTask(.takeoverEscape, advance: false, ticket: ticket)
            default: break
            }
            release.yield()
            let idle = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(idle)
            XCTAssertEqual(calls.count, 5)
            XCTAssertEqual(events.events.last?.reason, stop ?? .targetUnavailable)
            XCTAssertEqual(brain.gate.isCurrent(session), stop == nil)
            XCTAssertEqual(sink.actions, [.key(try XCTUnwrap(KeyChord("pagedown")))])
            if stop == nil {
                XCTAssertEqual(events.events.last?.note, "The screen changed before I could click the target. I couldn't confirm where to click.")
                XCTAssertFalse(brain.canContinue)
            }
        }
    }

    func testSameAppWindowChangeAfterTwoKeysKeepsTheQueue() async throws {
        let desktop = FakeDesktop(), sink = RecordingSink(), events = Collector(), calls = Counter()
        desktop.onFocus = {
            if sink.actions.count == 2, desktop.windowList.count == 1 {
                desktop.windowList.insert(WindowStamp(id: 2, pid: 42, bounds: desktop.displayRect, isOwn: false), at: 0)
            }
        }
        defer { desktop.onFocus = nil }
        let (brain, session) = try arm(frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events, desktop: desktop) { _, _, _, line in
            switch calls.next() {
            case 1:
                line("key cmd+f")
                line("key tab")
                line("type obsolete")
                line("click 40 40")
            case 2: line("type sample")
            case 4: line("click 60 40")
            default: line("done")
            }
        }
        defer { brain.shutdown() }
        XCTAssertTrue(brain.receiveIncremental(.append("Fill the sample field"), session: session))
        XCTAssertTrue(brain.receiveIncremental(.append("Select the next sample"), session: session))
        let idle = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(idle)
        XCTAssertEqual(sink.actions, [.key(try XCTUnwrap(KeyChord("cmd+f"))), .key(try XCTUnwrap(KeyChord("tab"))),
                                      .text("sample"), .click(CGPoint(x: 60, y: 40), count: 1)])
        XCTAssertTrue(brain.gate.isCurrent(session))
        XCTAssertFalse(events.kinds().contains(.stopped))
    }

    func testRecoveryRequiresAnExplicitFieldWhenAButtonLeavesFocusUnclear() async throws {
        let desktop = FakeDesktop(), sink = RecordingSink(), events = Collector(), calls = Counter()
        let field = known("Sample field", role: "AXTextField")
        desktop.targets = [known("Open panel"), field]
        desktop.onFocus = {
            if sink.actions.count == 2 { desktop.focused = field }
        }
        defer { desktop.onFocus = nil }
        let (brain, session) = try arm(frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events, desktop: desktop) { _, _, _, line in
            switch calls.next() {
            case 1:
                line("click 20 40")
                line("type obsolete")
            case 2: line("type wrong")
            case 3:
                line("click 70 40")
                line("type sample")
            default: line("done")
            }
        }
        defer { brain.shutdown() }
        XCTAssertTrue(brain.receiveIncremental(.append("Open the panel and fill the sample field"), session: session))
        let retry = await waitUntil { events.events.contains { $0.note == "Looking at the changed screen" } }
        XCTAssertTrue(retry)
        desktop.focused = known("Unrelated field", role: "AXTextField")
        let idle = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(idle)
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 40), count: 1),
                                      .click(CGPoint(x: 70, y: 40), count: 1), .text("sample")])
        XCTAssertTrue(brain.gate.isCurrent(session))
    }

    func testRepeatedStalenessOrEscapeDuringRecoveryDoesNotPost() async throws {
        for escape in [false, true] {
            let frames = FakeFrames(makeFrame(id: 1)), sink = RecordingSink(), events = Collector(), calls = Counter()
            let (brain, session) = try arm(frames: frames, sink: sink, events: events) { _, _, _, line in
                let call = calls.next()
                frames.latest = makeFrame(id: call + 1, fill: call.isMultiple(of: 2) ? 100 : 200)
                line("click 20 40")
                line("click 40 40")
            }
            defer { brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Select the sample"), session: session))
            XCTAssertTrue(brain.receiveIncremental(.append("Select the next sample"), session: session))
            if escape {
                let retry = await waitUntil { events.events.contains { $0.note == "Looking at the changed screen" } }
                XCTAssertTrue(retry)
                let ticket = try XCTUnwrap(brain.gate.takeOver(escape: true))
                brain.stopTask(.takeoverEscape, advance: false, ticket: ticket)
            }
            let idle = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(idle)
            XCTAssertTrue(sink.actions.isEmpty)
            XCTAssertEqual(calls.count, escape ? 1 : 3)
            XCTAssertEqual(events.events.last?.reason, escape ? .takeoverEscape : .staleTarget)
            XCTAssertFalse(brain.gate.isCurrent(session))
        }
    }

    func testRecoveryScreenStallStopsWithoutOfferingContinue() async throws {
        let frames = LaggingFrames(), sink = RecordingSink(), events = Collector(), calls = Counter()
        let (brain, session) = try arm(frames: frames, sink: sink, events: events) { _, _, _, line in
            _ = calls.next()
            frames.showClickResult()
            line("click 20 40")
            line("click 40 40")
        }
        defer { brain.shutdown() }
        XCTAssertTrue(brain.receiveIncremental(.append("Select the sample"), session: session))
        XCTAssertTrue(brain.receiveIncremental(.append("Select the next sample"), session: session))
        let idle = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(idle)
        XCTAssertEqual(events.events.last?.kind, .stopped)
        XCTAssertEqual(events.events.last?.reason, .streamStalled)
        XCTAssertFalse(brain.canContinue)
        XCTAssertFalse(brain.gate.isCurrent(session))
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testUnsafeRecoveryContextAndStopDropTheQueueWithoutContinue() async throws {
        for reason: Rejection in [.secureField, .blockedApp, .displayChanged, .unknownTarget, .focusChanged, .cancelled] {
            let frames = LaggingFrames(), desktop = FakeDesktop(), sink = RecordingSink(), events = Collector(), calls = Counter()
            let (brain, session) = try arm(frames: frames, sink: sink, events: events, desktop: desktop) { _, _, _, line in
                if calls.next() == 1 { frames.showClickResult() }
                line("click 20 40")
                line("click 40 40")
            }
            defer { brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Select the sample"), session: session))
            XCTAssertTrue(brain.receiveIncremental(.append("Select the next sample"), session: session))
            let waiting = await waitUntil { events.events.contains { $0.note == "Looking at the changed screen" } }
            XCTAssertTrue(waiting)
            switch reason {
            case .secureField: desktop.focused = known("Password", role: "AXTextField", isPassword: true)
            case .blockedApp: desktop.front = (42, "com.apple.keychainaccess")
            case .displayChanged: desktop.displayRect.size.width += 100
            case .unknownTarget: desktop.targets = [LiveTarget()]
            case .focusChanged: desktop.front = (43, "com.example.other")
            case .cancelled: brain.stopTask()
            default: XCTFail("Unexpected fixture")
            }
            frames.resumeClock()
            let idle = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(idle)
            XCTAssertEqual(events.events.filter { $0.kind == .stopped }.map(\.reason), [reason])
            XCTAssertFalse(events.kinds().contains(.failed))
            XCTAssertFalse(brain.canContinue)
            XCTAssertFalse(brain.gate.isCurrent(session))
            XCTAssertEqual(calls.count, reason == .unknownTarget ? 2 : 1)
            XCTAssertTrue(sink.actions.isEmpty)
        }
    }

    func testRefusalWithHeldDragReleasesOnceAndDropsTheTailAndQueue() async throws {
        let sink = RecordingSink(), events = Collector(), calls = Counter()
        let (brain, session) = try arm(frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events) { _, _, _, line in
            _ = calls.next()
            line("hold 20 40")
            line("click 40 40")
            line("release 80 40")
        }
        defer { brain.shutdown() }
        XCTAssertTrue(brain.receiveIncremental(.append("Move the sample"), session: session))
        XCTAssertTrue(brain.receiveIncremental(.append("Select the next sample"), session: session))
        let idle = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(idle)
        let held = CGPoint(x: 20, y: 40)
        XCTAssertEqual(sink.actions, [.dragDown(held), .dragUp(held)])
        XCTAssertEqual(events.events.filter { $0.kind == .stopped }.map(\.reason), [.invalid])
        XCTAssertFalse(brain.gate.isHolding)
        XCTAssertFalse(brain.canContinue)
        XCTAssertEqual(calls.count, 1)
    }

    func testPartialTypingAndAppChangeNeverReplan() async throws {
        for partial in [false, true] {
            let desktop = FakeDesktop(), sink = RecordingSink(), events = Collector(), calls = Counter()
            desktop.onFocus = {
                if partial, sink.actions.count == 1 { desktop.focused = known("Other field", role: "AXTextField") }
                if !partial, sink.actions.count == 1 { desktop.front = (43, "com.example.other") }
            }
            defer { desktop.onFocus = nil }
            let (brain, session) = try arm(frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events, desktop: desktop) { _, _, _, line in
                _ = calls.next()
                if !partial { line("key tab") }
                line("type 1234567890")
            }
            defer { brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Fill the sample field"), session: session))
            XCTAssertTrue(brain.receiveIncremental(.append("Select the next sample"), session: session))
            let idle = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(idle)
            let expected: InputAction = partial ? .text("12345678") : .key(try XCTUnwrap(KeyChord("tab")))
            XCTAssertEqual(sink.actions, [expected])
            XCTAssertEqual(calls.count, 1)
            XCTAssertEqual(events.events.last?.reason, .focusChanged)
            XCTAssertFalse(brain.gate.isCurrent(session))
        }
    }

    func testStaleInitialScreenStillCannotStartPlanning() async throws {
        let frames = LaggingFrames(), sink = RecordingSink(), events = Collector(), calls = Counter()
        frames.freezeClock()
        let (brain, session) = try arm(frames: frames, sink: sink, events: events) { _, _, _, line in
            _ = calls.next()
            line("click 60 40")
        }
        defer { brain.shutdown() }
        XCTAssertTrue(brain.receiveIncremental(.append("Open the sample"), session: session))
        let idle = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(idle)
        XCTAssertEqual(events.events.last?.reason, .streamStalled)
        XCTAssertEqual(calls.count, 0)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testReplyAfterGateRevocationWaitsForBridgeStop() async throws {
        // Nil represents an ordinary speech hold arriving without any words yet.
        for reason: Rejection? in [.cancelled, .speechLost, .takeoverEscape, nil] {
            let (reply, release) = AsyncStream<Void>.makeStream()
            let sink = RecordingSink(), events = Collector(), started = Counter(), yielded = Counter()
            let (brain, session) = try arm(frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events) { _, _, _, line in
                _ = started.next()
                for await _ in reply { break }
                line("click 60 40")
                line("done")
                _ = yielded.next()
                if reason == .speechLost { throw URLError(.timedOut) }
            }
            defer { release.finish(); brain.shutdown() }
            XCTAssertTrue(brain.receiveIncremental(.append("Open the sample"), session: session))
            XCTAssertTrue(brain.receiveIncremental(.append("Open the next sample"), session: session))
            let waiting = await waitUntil { started.count == 1 }
            XCTAssertTrue(waiting)
            let ticket: Int
            switch reason {
            case .takeoverEscape: ticket = try XCTUnwrap(brain.gate.takeOver(escape: true))
            case nil: ticket = brain.gate.advance(held: true)
            default: ticket = try XCTUnwrap(brain.gate.revokeIncremental(session))
            }
            release.yield()
            let delivered = await waitUntil { yielded.count == 1 }
            XCTAssertTrue(delivered)
            let endedEarly = await waitUntil(0.05) { !brain.isTaskOpen }
            XCTAssertFalse(endedEarly, reason?.rawValue ?? "ordinary speech")
            XCTAssertTrue(sink.actions.isEmpty)
            if let reason {
                brain.stopTask(reason, advance: false, ticket: ticket)
            } else {
                brain.holdForSpeech(ticket: ticket)
                brain.resumeAfterNoise(ticket: try XCTUnwrap(brain.gate.release(holding: ticket)))
            }
            let idle = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(idle)
            let stopped = reason ?? .cancelled
            XCTAssertEqual(events.events.filter { $0.kind == .stopped }.map(\.reason), [stopped])
            XCTAssertEqual(brain.canContinue, stopped.isPause)
            XCTAssertEqual(started.count, 1)
            if !stopped.isPause { XCTAssertNotNil(brain.beginIncremental(from: brain.gate.ticket)) }
        }
    }

    func testEscapeBetweenCorrectionAndNextRunCannotResumeSupersededInstruction() async throws {
        let sink = RecordingSink(), events = Collector(), requests = Requests()
        let (brain, session) = try arm(frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events) { request, _, _, line in
            _ = requests.add(request)
            line("click 20 40")
            line("wait 2000")
        }
        defer { brain.shutdown() }
        XCTAssertTrue(brain.receiveIncremental(.append("Open the first sample"), session: session))
        let waiting = await waitUntil { events.events.contains { $0.kind == .command && $0.verb == "wait" } }
        XCTAssertTrue(waiting)
        XCTAssertTrue(brain.receiveIncremental(.correct("Open the second sample"), session: session))
        let ticket = try XCTUnwrap(brain.gate.takeOver(escape: true))
        brain.stopTask(.takeoverEscape, advance: false, ticket: ticket)
        let idle = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(idle)
        XCTAssertFalse(brain.canContinue)
        brain.continueTask()
        XCTAssertFalse(brain.isTaskOpen)
        XCTAssertEqual(requests.all.count, 1)
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 40), count: 1)])
    }
}
