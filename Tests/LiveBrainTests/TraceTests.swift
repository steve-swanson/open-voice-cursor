import CoreGraphics
import XCTest
import SkySteerCore
@testable import LiveBrain

/// The local history: written by a real run of the brain, or made up line by line. No user log is read.
@MainActor final class TraceTests: XCTestCase {
    private var folder = ""

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("trace-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: folder) }

    private func brain(_ replies: [[String]], sink: any InputSink, log: LiveRunLog, events: Collector, error: Error? = nil) -> LiveBrain {
        let calls = Counter()
        let brain = LiveBrain(options: LiveOptions(), key: "k", frames: FakeFrames(makeFrame(id: 1)), desktop: FakeDesktop(), sink: sink,
                              log: log, onEvent: { events.add($0) }, reader: { _, log, first, line in
            let call = calls.next()
            log?.write("request_sent")
            if let error { throw error }
            first()
            log?.write("first_output")
            for text in call <= replies.count ? replies[call - 1] : ["done"] { line(text) }
            log?.write("response_done", ["input_tokens": 10])
        })
        brain.start()
        return brain
    }

    private func write(_ name: String, _ lines: [String]) throws {
        try (lines.joined(separator: "\n") + "\n").write(toFile: folder + "/" + name, atomically: true, encoding: .utf8)
    }

    // MARK: Written by the brain

    func testContinuousVoiceTraceKeepsOnlyStageTimeAndFixedFailure() throws {
        let log = try LiveRunLog(folder: folder)
        let scoped = log.scoped(["task": 42, "request": 5, "offset": 18, "sequence": 50,
                                 "transcript": "Fixture private words", "payload": "Fixture data"])
        scoped.write("continuous_voice", ["stage": "commitAcknowledged", "failure": "commitStalled"])
        scoped.write("continuous_voice", ["stage": "ended", "failure": "commitStalled"])
        scoped.write("continuous_voice", ["stage": "ended", "failure": "Fixture private error"])
        let lines = try String(contentsOfFile: log.path, encoding: .utf8).split(separator: "\n")
        let rows = try lines.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        XCTAssertEqual(rows.compactMap { $0["stage"] as? String }, ["commitAcknowledged", "ended", "ended"])
        XCTAssertEqual(rows.compactMap { $0["failure"] as? String }, ["commitStalled", "other"])
        XCTAssertEqual(rows.map { Set($0.keys) }, [
            ["event", "brain", "t_ms", "stage"],
            ["event", "brain", "t_ms", "stage", "failure"],
            ["event", "brain", "t_ms", "stage", "failure"],
        ])
    }

    func testPreparationTraceAcceptsOnlyFixedReuseAndMissFields() throws {
        let log = try LiveRunLog(folder: folder)
        let scoped = log.scoped(["task": 42, "request": 5, "offset": 18, "frame_ms": 341, "text_length": 30,
                                 "transcript": "Fixture private words", "screen": "Fixture image data"])
        scoped.planPreparation(miss: nil)
        scoped.planPreparation(miss: .sceneMismatch)
        scoped.write("plan_preparation_missed", ["reason": "Fixture private reason"])
        scoped.write("plan_preparation_reused", ["reason": "scene_mismatch"])
        let lines = try String(contentsOfFile: log.path, encoding: .utf8).split(separator: "\n")
        let rows = try lines.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        XCTAssertEqual(rows.compactMap { $0["event"] as? String }, [
            "plan_preparation_reused", "plan_preparation_missed", "plan_preparation_missed", "plan_preparation_reused",
        ])
        XCTAssertEqual(rows.compactMap { $0["reason"] as? String }, ["scene_mismatch", "other"])
        XCTAssertEqual(rows.map { Set($0.keys) }, [
            ["event", "brain", "t_ms"],
            ["event", "brain", "t_ms", "reason"],
            ["event", "brain", "t_ms", "reason"],
            ["event", "brain", "t_ms"],
        ])
    }

    func testTheLogCountsCommandsOnWhatCouldNotBeRead() async throws {
        let log = try LiveRunLog(folder: folder), events = Collector(), desktop = FakeDesktop()
        desktop.targets = [LiveTarget()]
        let brain = LiveBrain(options: LiveOptions(), key: "k", frames: FakeFrames(makeFrame(id: 1)), desktop: desktop, sink: RecordingSink(),
                              log: log, onEvent: { events.add($0) }, reader: { _, _, first, line in
            first()
            for text in ["click 20 20", "click 40 20", "done"] { line(text) }
        })
        brain.start()
        brain.submit("Open it")
        _ = await waitUntil { events.kinds().filter { $0 == .posted }.count >= 2 }
        brain.stopTask(.cancelled)
        let lines = try String(contentsOfFile: log.path, encoding: .utf8).split(separator: "\n").filter { $0.contains("command_executed") }
        XCTAssertEqual(lines.prefix(2).map { $0.contains("\"unreadable\":true") }, [true, false])
    }

    func testTasksKeepTheirOwnLinesTimesAndEnds() async throws {
        let log = try LiveRunLog(folder: folder), events = Collector()
        let brain = brain([["click 20 20", "click 40 20"], ["done"], ["wait 3000", "click 60 20"], ["done"]], sink: RecordingSink(), log: log, events: events)
        // The warm-up belongs to no task.
        log.write("prime_done", ["first_output_ms": 900])
        let sentAt = nowMs() - 150
        brain.hear(text: "Open it", sent: Sent(at: sentAt, waitMs: 150, focusReady: true))
        _ = await waitUntil { !brain.isTaskOpen && events.saidDone() }
        brain.submit("Wait for it")
        _ = await waitUntil { events.kinds().filter { $0 == .command }.count == 3 }
        XCTAssertEqual(TraceHistory.load(folder: folder).first?.outcome, .running)
        brain.stopTask(.takeoverClick)
        _ = await waitUntil { !brain.isTaskOpen }

        let tasks = TraceHistory.load(folder: folder)
        XCTAssertEqual(tasks.map(\.outcome), [.stopped, .finished])
        XCTAssertEqual(tasks[0].reason, "takeoverClick")
        XCTAssertEqual(tasks[0].actionMs, [])
        let first = tasks[1]
        XCTAssertEqual(first.mode, .execute)
        XCTAssertFalse(first.isOlderLog)
        XCTAssertEqual(first.actionMs.count, 2)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(first.firstActionMs), 150, "the wait for focus is part of it")
        XCTAssertGreaterThan(try XCTUnwrap(first.durationMs), first.actionMs[1])
        XCTAssertLessThan(abs(first.startedAt.timeIntervalSinceNow), 10)
        XCTAssertFalse(tasks.flatMap(\.events).contains { $0.name == "prime_done" })
        XCTAssertEqual(tasks.map { $0.events.filter { $0.name == "request_sent" }.count }, [1, 2])
    }

    func testFailureAndDroppedSendAreToldApart() async throws {
        let events = Collector(), log = try LiveRunLog(folder: folder)
        let offline = brain([], sink: RecordingSink(), log: log, events: events, error: URLError(.notConnectedToInternet))
        offline.logDropped(Sent(at: nowMs(), waitMs: 20, focusReady: false), .cancelled)
        offline.submit("Open it")
        _ = await waitUntil { events.kinds().contains(.failed) }
        let tasks = TraceHistory.load(folder: folder)
        XCTAssertEqual(Set(tasks.map(\.outcome)), [.failed, .stopped])
        XCTAssertEqual(tasks.first { $0.outcome == .failed }?.failure, "network")
        XCTAssertTrue(tasks.allSatisfy { $0.mode == .execute })
    }

    /// Logs of versions that could preview and ask for approval are still read.
    func testPreviewsAndApprovalsOfOlderVersionsAreStillRead() throws {
        try write("20261201-101500-live-12.jsonl", [
            #"{"event":"task_started","t_ms":1000,"sent_ms":1000,"wall_ms":1800000000000,"dry_run":true,"task":1}"#,
            #"{"event":"approval_asked","t_ms":1050,"task":1}"#, #"{"event":"approval_answered","t_ms":1060,"allowed":true,"task":1}"#,
            #"{"event":"command_executed","t_ms":1100,"name":"click","dry_run":true,"confirmed":false,"task":1}"#,
            #"{"event":"task_ended","t_ms":1200,"outcome":"previewed","reason":"declined","task":1}"#,
        ])
        let task = try XCTUnwrap(TraceHistory.load(folder: folder).first)
        XCTAssertEqual(task.mode, .rehearsal)
        XCTAssertEqual(task.outcome, .previewed)
        XCTAssertEqual(task.reason, "declined")
        XCTAssertEqual(task.previewCount, 1)
        XCTAssertNil(task.firstActionMs)
        XCTAssertEqual(task.events.count, 5)
    }

    func testInputOfACommandStoppedHalfwayCountsAsInput() async throws {
        let events = Collector(), log = try LiveRunLog(folder: folder), sink = RecordingSink()
        let brain = brain([["type " + String(repeating: "word ", count: 200)]], sink: sink, log: log, events: events)
        brain.submit("Write it")
        _ = await waitUntil { sink.actions.count > 2 }
        brain.stopTask(.takeoverClick)
        _ = await waitUntil { !brain.isTaskOpen }
        let task = try XCTUnwrap(TraceHistory.load(folder: folder).first)
        XCTAssertEqual(task.actionMs.count, 1)
        XCTAssertEqual(task.events.first { $0.name == "command_refused" }?.number("posts"), Double(sink.actions.count))
    }

    /// The end of a sentence that a newer one interrupted can open a task of its own, under the run of the last task.
    func testATaskOpenedByAnEarlierSentenceIsStoppedNotReplaced() async throws {
        let events = Collector(), log = try LiveRunLog(folder: folder), sink = RecordingSink()
        let brain = brain([["done"]], sink: sink, log: log, events: events)
        brain.submit("Open it")
        _ = await waitUntil { !brain.isTaskOpen && events.saidDone() }
        let sentence = brain.gate.advance()
        brain.holdForSpeech(ticket: brain.gate.advance())
        brain.hearEarlier(text: "Open the report", ticket: sentence)
        XCTAssertTrue(brain.isTaskOpen)
        brain.stopTask(.takeoverClick)
        _ = await waitUntil { !brain.isTaskOpen }
        let tasks = TraceHistory.load(folder: folder)
        XCTAssertEqual(tasks.map(\.outcome), [.stopped, .noAction])
        XCTAssertEqual(tasks.first?.reason, "takeoverClick")
        XCTAssertEqual(tasks.first?.events.filter { $0.name == "task_ended" }.count, 1)
        XCTAssertEqual(sink.actions, [])
    }

    // MARK: Damaged or cut logs

    func testANewLogWithoutItsFirstLineIsNotReadAsAnOlderOne() throws {
        try write("20261201-101500-live-12.jsonl", [
            #"{"event":"words_used","t_ms":1093,"sent_ms":1000,"wait_ms":92,"typed":true,"task":1}"#,
            #"{"event":"text_submitted","t_ms":1500,"utterance":3}"#,
            #"{"event":"request_sent","t_ms":1510,"task":1,"request":2}"#,
            #"{"event":"command_executed","t_ms":2302,"started_ms":2300,"name":"click","task":1,"request":2}"#,
            #"{"event":"task_ended","t_ms":2400,"outcome":"finished","task":1}"#,
        ])
        XCTAssertEqual(TraceHistory.load(folder: folder), [], "it can be neither dated nor timed")
    }

    func testOnlyInputTheLogConfirmsIsCounted() throws {
        func task(_ command: String) -> [String] {
            [#"{"event":"task_started","t_ms":1000,"sent_ms":1000,"wall_ms":1800000000000,"dry_run":false,"task":1}"#,
             #"{"event":"\#(command),"name":"click","task":1}"#]
        }
        let posted = #""started_ms":1100,"posted_ms":1105,"posts":1"#
        for (command, actions) in [
            (#"command_executed","t_ms":1110,"dry_run":false,\#(posted)"#, [105.0]),
            (#"command_refused","t_ms":1110,"dry_run":false,\#(posted)"#, [105]),
            (#"command_executed","t_ms":1110,\#(posted)"#, []),
            (#"command_refused","t_ms":1110,\#(posted)"#, []),
            (#"command_executed","t_ms":1110,"dry_run":false,"started_ms":1100"#, []),
        ] {
            try write("20261201-101500-live-12.jsonl", task(command))
            let read = try XCTUnwrap(TraceHistory.load(folder: folder).first)
            XCTAssertEqual(read.actionMs, actions, command)
            XCTAssertEqual(read.previewCount, 0, command)
        }
        try write("20261201-101500-live-12.jsonl", [
            #"{"event":"text_submitted","t_ms":1000,"utterance":1}"#, #"{"event":"request_sent","t_ms":1010}"#,
            #"{"event":"command_executed","t_ms":1110,"started_ms":1100,"name":"click","utterance":1}"#,
        ])
        XCTAssertEqual(try XCTUnwrap(TraceHistory.load(folder: folder).first).actionMs, [], "an older log that does not say it was real")
    }

    // MARK: Older logs

    private let older = [
        #"{"event":"prime_done","t_ms":500,"first_output_ms":900,"brain":"live"}"#,
        #"{"event":"text_submitted","t_ms":1000,"utterance":1}"#,
        #"{"event":"request_sent","t_ms":1010}"#,
        #"{"event":"first_output","t_ms":2000}"#,
        #"{"event":"command_executed","t_ms":2110,"started_ms":2100,"name":"click","dry_run":false,"stale":true}"#,
        #"{"event":"request_sent","t_ms":2400}"#,
        #"{"event":"text_submitted","t_ms":3000,"utterance":5}"#,
        #"{"event":"stream_cancelled","t_ms":3001,"reason":"words"}"#,
        #"{"event":"first_output","t_ms":3002}"#,
        #"{"event":"request_sent","t_ms":3010}"#,
        #"{"event":"command_executed","t_ms":4000,"started_ms":3990,"name":"click","dry_run":false}"#,
        #"{"event":"command_executed","t_ms":4500,"started_ms":4400,"name":"wait","dry_run":false}"#,
        #"{"event":"command_executed","t_ms":5000,"started_ms":4990,"name":"key","dry_run":false}"#,
        #"{"event":"text_submitted","t_ms":9000,"utterance":7}"#,
        #"{"event":"request_sent","t_ms":9010}"#,
        #"{"event":"task_stopped","t_ms":9500,"reason":"takeover"}"#,
    ]

    func testOlderLogsShowWhatTheyKnowAndNoMore() throws {
        try write("20261201-101500-live-12.jsonl", older)
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.setAttributes([.modificationDate: end], ofItemAtPath: folder + "/20261201-101500-live-12.jsonl")
        let tasks = TraceHistory.load(folder: folder)
        XCTAssertEqual(tasks.map(\.outcome), [.stopped, .unknown, .replaced], "no end in the log is not a success")
        XCTAssertTrue(tasks.allSatisfy(\.isOlderLog))
        XCTAssertEqual(tasks.map(\.durationMs), [500, nil, nil])
        XCTAssertEqual(tasks.map(\.mode), [.unknown, .execute, .execute])
        XCTAssertEqual(tasks[1].actionMs, [990, 1990], "a wait is not an action")
        XCTAssertEqual(tasks[1].medianGapMs, 1000)
        XCTAssertFalse(tasks[1].events.contains { ["stream_cancelled", "first_output"].contains($0.name) }, "those belong to the task before")
        XCTAssertEqual(tasks[2].events.last?.name, "stream_cancelled")
        XCTAssertEqual(tasks[0].startedAt.timeIntervalSince1970, 1_800_000_000 - 0.5, accuracy: 0.01)
    }

    func testAnOlderCommandStaysWithTheWordsItRanFor() throws {
        func run(_ utterance: Int, started: Int) -> String {
            #"{"event":"command_executed","t_ms":3005,"ready_ms":2880,"started_ms":\#(started),"name":"click","dry_run":false,"utterance":\#(utterance)}"#
        }
        func log(_ late: String) -> [String] {
            [#"{"event":"text_submitted","t_ms":1000,"utterance":1}"#, #"{"event":"request_sent","t_ms":1010}"#,
             #"{"event":"command_ready","t_ms":2880,"name":"click","utterance":1}"#,
             #"{"event":"text_submitted","t_ms":3000,"utterance":5}"#, #"{"event":"stream_cancelled","t_ms":3001,"reason":"words"}"#,
             late, #"{"event":"request_sent","t_ms":3010}"#, #"{"event":"task_stopped","t_ms":3500,"reason":"takeover"}"#]
        }
        try write("20261201-101500-live-12.jsonl", log(run(1, started: 2900)))
        var tasks = TraceHistory.load(folder: folder)
        XCTAssertEqual(tasks.map(\.outcome), [.stopped, .replaced])
        XCTAssertEqual(tasks.map(\.actionMs), [[], [1900]], "the click was for the words before")
        XCTAssertEqual(tasks[0].events.map(\.name), ["text_submitted", "request_sent", "task_stopped"])
        XCTAssertFalse(String(decoding: TraceHistory.export(tasks[0]), as: UTF8.self).contains("click"))

        // Words the log does not have, or a start before the words it names: it belongs to no task we can name.
        for late in [run(3, started: 2900), run(5, started: 2900)] {
            try write("20261201-101500-live-12.jsonl", log(late))
            tasks = TraceHistory.load(folder: folder)
            XCTAssertEqual(tasks.map(\.actionMs), [[], []])
            XCTAssertFalse(tasks.flatMap(\.events).contains { $0.name == "command_executed" })
        }
    }

    // MARK: Safety

    func testNothingButFixedNamesIsReadShownOrExported() throws {
        let secret = "sk-SECRET open /Users/me/plan.txt"
        func line(_ extra: String) -> String { #"{"t_ms":1000,"task":1,\#(extra)}"# }
        try write("20261201-101500-live-12.jsonl", [
            line(#""event":"task_started","sent_ms":900,"wall_ms":1800000000000,"dry_run":false,"text":"\#(secret)""#),
            line(#""event":"command_refused","name":"\#(secret)","reason":"\#(secret)","path":"\#(secret)","posts":"\#(secret)""#),
            line(#""event":"\#(secret)""#), "{ damaged \(secret)",
            line(#""event":"task_ended","outcome":"failed","failure":"\#(secret)","nested":{"a":"\#(secret)"}"#),
        ])
        let task = try XCTUnwrap(TraceHistory.load(folder: folder).first)
        XCTAssertEqual(task.events.map(\.name), ["task_started", "command_refused", "task_ended"])
        XCTAssertEqual(task.failure, "other")
        XCTAssertFalse("\(task)".contains("SECRET"))
        let exported = String(decoding: TraceHistory.export(task), as: UTF8.self)
        for text in ["SECRET", "/Users", "live-12", "wall_ms", "text\""] { XCTAssertFalse(exported.contains(text), text) }
        XCTAssertTrue(exported.contains(#""at_ms" : 100"#))
    }

    func testTheLogItselfRefusesAnythingElse() throws {
        let log = try LiveRunLog(folder: folder)
        log.write("my secret event")
        log.write("command_refused", ["reason": "secret words", "name": "click", "url": "https://secret", "posts": 2])
        log.write("socket_closed", ["reason": "The secret host went away", "error": "secret", "alive_ms": "secret", "requests": 3])
        log.write("late_result_checked", ["started_ms": 123, "outcome": "unverified", "reply": "secret", "window_id": 456])
        let text = try String(contentsOfFile: log.path, encoding: .utf8)
        XCTAssertFalse(text.contains("secret"))
        XCTAssertTrue(text.contains(#""reason":"other""#) && text.contains(#""posts":2"#))
        XCTAssertTrue(text.contains(#""event":"socket_closed","reason":"other","requests":3"#))
        XCTAssertTrue(text.contains(#""event":"late_result_checked","outcome":"unverified","started_ms":123"#))
        XCTAssertFalse(text.contains("window_id"))
    }

    func testAnExportHoldsOnlyTheChosenTask() throws {
        try write("20261201-101500-live-12.jsonl", older)
        let tasks = TraceHistory.load(folder: folder)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: TraceHistory.export(tasks[2])) as? [String: Any])
        let events = try XCTUnwrap(document["events"] as? [[String: Any]])
        XCTAssertEqual(events.count, tasks[2].events.count)
        XCTAssertEqual(events.compactMap { $0["started_ms"] as? Double }, [1100])
        XCTAssertEqual(events.compactMap { $0["screen_changed"] as? Bool }, [true], "not called stale: the click ran")
        XCTAssertNil(events.first { $0["stale"] != nil })
    }

    func testReadingIsBoundedAndIgnoresLinksAndOtherFiles() throws {
        let outside = folder + "-outside.jsonl"
        try older.joined(separator: "\n").write(toFile: outside, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: outside) }
        try FileManager.default.createSymbolicLink(atPath: folder + "/20261203-101500-live-1.jsonl", withDestinationPath: outside)
        try FileManager.default.createDirectory(atPath: folder + "/20261204-101500-live-1.jsonl", withIntermediateDirectories: true)
        XCTAssertEqual(mkfifo(folder + "/20261205-101500-live-1.jsonl", 0o600), 0)
        try write("2026-12-01.jsonl", older)
        try write("notes.txt", older)
        XCTAssertEqual(TraceHistory.load(folder: folder), [])
        XCTAssertEqual(TraceHistory.load(folder: folder + "/missing"), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/missing"))

        for day in 10..<20 { try write("202612\(day)-101500-live-1.jsonl", older) }
        var limits = TraceHistory.Limits()
        limits.tasks = 5
        XCTAssertEqual(TraceHistory.load(folder: folder, limits: limits).count, 5)
        limits = TraceHistory.Limits()
        limits.files = 2
        XCTAssertEqual(TraceHistory.load(folder: folder, limits: limits).count, 6)
        // Only the end of a long file: the first words are cut off, and nothing is made up for them.
        (limits.files, limits.fileBytes) = (1, 300)
        XCTAssertEqual(TraceHistory.load(folder: folder, limits: limits).map(\.outcome), [.stopped])
    }

    func testTwoLogsInOneSecondKeepBoth() throws {
        let logs = try (0..<3).map { _ in try LiveRunLog(folder: folder) }
        XCTAssertEqual(Set(logs.map(\.path)).count, 3)
        let mode = try FileManager.default.attributesOfItem(atPath: logs[0].path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }
}
