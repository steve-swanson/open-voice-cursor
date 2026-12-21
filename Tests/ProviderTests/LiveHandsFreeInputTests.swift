import Foundation
import XCTest
@testable import Providers

final class LiveHandsFreeInputTests: XCTestCase {
    private let started = #"{"type":"session.started"}"#
    private let closed = #"{"type":"session.closed","reason":"close_requested"}"#

    func testWaitsForStartupAndSendsOnlyPCMAndClose() async throws {
        let socket = FakeSocket()
        let audio = FakeAudio()
        let finish = Task { try await LiveHandsFreeInput(audio: audio, socket: socket, observe: { _ in }).run() }
        await waitUntil { socket.sentTypes == ["session.start"] }

        let start = try XCTUnwrap(socket.sent.first)
        let packet = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(start.utf8)) as? [String: Any])
        let session = try XCTUnwrap(packet["session"] as? [String: Any])
        XCTAssertEqual(LiveHandsFreeInput.endpoint.absoluteString, "wss://api.openai.com/v1/live/sessions")
        XCTAssertEqual(session["model"] as? String, "gpt-live-1.2")
        XCTAssertEqual(session["speech_eagerness"] as? String, "high")
        XCTAssertEqual(session["store"] as? Bool, false)
        let delegation = try XCTUnwrap(session["delegation"] as? [String: String])
        XCTAssertEqual(delegation["type"], "client")
        let audioSettings = try XCTUnwrap(session["audio"] as? [String: Any])
        let format = try XCTUnwrap(audioSettings["format"] as? [String: Any])
        XCTAssertEqual(format["type"] as? String, "audio/pcm")
        XCTAssertEqual(format["rate"] as? Int, 24_000)
        let triggers = try XCTUnwrap(session["triggers"] as? [[String: Any]])
        XCTAssertEqual(triggers.count, 1)
        XCTAssertEqual(triggers.first?["event_type"] as? String, "session.input_transcript.delta")
        socket.push(Server.updated)
        XCTAssertEqual(audio.starts, 0)

        socket.push(started)
        await waitUntil { audio.starts == 1 }
        audio.feed(Data([0, 1, 2, 3]))
        audio.end()
        await waitUntil { socket.sentTypes == ["session.start", "session.input_audio.append", "session.close"] }
        let append = try XCTUnwrap(socket.sent.dropFirst().first)
        let audioPacket = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(append.utf8)) as? [String: String])
        XCTAssertEqual(audioPacket["audio"], Data([0, 1, 2, 3]).base64EncodedString())
        socket.push(closed)
        try await finish.value
        XCTAssertTrue(socket.closed)
        XCTAssertEqual(audio.stops, 1)
    }

    func testCorrelatesKnownSourcesAndAuditsRejectedReceipts() async throws {
        let socket = FakeSocket()
        let audio = FakeAudio()
        let observations = Recorder<LiveHandsFreeInput.Observation>()
        let finish = Task {
            try await LiveHandsFreeInput(audio: audio, socket: socket, observe: { observations.add($0) }).run()
        }

        socket.push(started)
        await waitUntil { audio.starts == 1 }
        socket.push(#"{"type":"session.input_transcript.delta","delta":123}"#)
        socket.push(delta("first", 100.5, "A synthetic"))
        socket.push(decision("unknown", source: "future"))
        socket.push(delta("second", 200, " phrase."))
        socket.push(delta("backdated", 99, "Old"))
        socket.push(decision("wrong-source-type", source: "second", sourceType: "session.output_transcript.delta"))
        socket.push(decision("wrong-question", source: "second", question: "other"))
        socket.push(decision("invalid-answer", source: "second", choice: "maybe"))
        socket.push(decision("valid", source: "second"))
        socket.push(decision("valid", source: "second"))
        socket.push(decision("same-source", source: "second"))
        socket.push(decision("older-source", source: "first", choice: "no"))
        socket.push(#"{"type":"session.delegation.created"}"#)
        socket.push(delta("third", 300, " Still synthetic."))
        socket.push(decision("valid-negative", source: "third", choice: "no"))
        await waitUntil { observations.all.count == 16 }

        var receipts: [String] = []
        var transcriptReceived: ContinuousClock.Instant?
        for observation in observations.all {
            switch observation {
            case .ready: receipts.append("ready")
            case .transcript(let sequence, _, let at):
                receipts.append("delta-\(sequence)")
                transcriptReceived = at
            case .decision(let source, let affirmative, let at):
                receipts.append("decision-\(source)-\(affirmative)")
                if let transcriptReceived { XCTAssertGreaterThanOrEqual(at, transcriptReceived) }
            case .delegation: receipts.append("delegation")
            case .transcriptItemEnded, .progress: XCTFail("Live 1.2 must not emit Minimal delay transport events")
            case .rejected(let reason): receipts.append(reason.rawValue)
            }
        }
        XCTAssertEqual(receipts, [
            "ready", "undecodedEvent", "delta-1", "unknownSource", "delta-2", "stale", "wrongTrigger", "wrongTrigger",
            "invalidAnswer", "decision-2-true", "duplicate", "duplicate", "stale", "delegation", "delta-3", "decision-3-false",
        ])
        XCTAssertEqual(socket.sentTypes, ["session.start"])
        audio.end()
        await waitUntil { socket.sentTypes.last == "session.close" }
        socket.push(closed)
        try await finish.value
    }

    func testTransportCloseStopsAudioAndReleasesReceiver() async {
        let socket = FakeSocket()
        let audio = FakeAudio()
        let finish = Task { try await LiveHandsFreeInput(audio: audio, socket: socket, observe: { _ in }).run() }
        socket.push(started)
        await waitUntil { audio.starts == 1 }

        socket.drop()
        do {
            try await finish.value
            XCTFail("Expected the transport to fail")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
        }
        audio.feed(Data([0, 1]))
        XCTAssertEqual(audio.stops, 1)
        XCTAssertTrue(socket.closed)
        XCTAssertEqual(socket.sentTypes, ["session.start"])
    }

    func testUnexpectedSessionCloseIsNotSuccessfulFinalization() async {
        let socket = FakeSocket()
        let audio = FakeAudio()
        let finish = Task { try await LiveHandsFreeInput(audio: audio, socket: socket, observe: { _ in }).run() }
        socket.push(started)
        await waitUntil { audio.starts == 1 }
        audio.end()
        await waitUntil { socket.sentTypes.last == "session.close" }

        socket.push(#"{"type":"session.closed","reason":"connection_lost"}"#)
        do {
            try await finish.value
            XCTFail("Expected abnormal finalization to fail")
        } catch {
            XCTAssertEqual(error as? LiveHandsFreeInput.Failure, .closedEarly)
        }
        XCTAssertTrue(socket.closed)
        XCTAssertEqual(audio.stops, 1)
    }

    func testHandshakeAndRunningTimeoutsReleaseWaitingIO() async {
        let socket = FakeSocket()
        let audio = FakeAudio()
        do {
            try await LiveHandsFreeInput(audio: audio, socket: socket, observe: { _ in })
                .run(handshakeTimeout: .milliseconds(50))
            XCTFail("Expected the handshake to time out")
        } catch {
            XCTAssertEqual(error as? LiveHandsFreeInput.Failure, .handshakeTimeout)
        }
        XCTAssertTrue(socket.closed)
        XCTAssertEqual(audio.starts, 0)

        let readySocket = FakeSocket()
        readySocket.push(started)
        do {
            try await LiveHandsFreeInput(audio: audio, socket: readySocket, observe: { _ in })
                .run(trialTimeout: .milliseconds(50))
            XCTFail("Expected the trial to time out")
        } catch {
            XCTAssertEqual(error as? LiveHandsFreeInput.Failure, .trialTimeout)
        }
        XCTAssertTrue(readySocket.closed)
        XCTAssertEqual(audio.starts, 1)
        XCTAssertEqual(audio.stops, 1)
    }

    private func delta(_ id: String, _ start: Double, _ text: String) -> String {
        #"{"type":"session.input_transcript.delta","event_id":"\#(id)","start_ms":\#(start),"delta":"\#(text)"}"#
    }

    private func decision(_ id: String, source: String, sourceType: String = "session.input_transcript.delta",
                          question: String = "blank_browser_tab_request", choice: String = "yes") -> String {
        """
        {"type":"decision.event","event_id":"\(id)","delegation_id":null,"trigger_id":"firing-\(id)",
         "source_event_type":"\(sourceType)","source_event_id":"\(source)",
         "event":{"type":"decision.completed","decision":{"answers":[{"type":"choice","name":"\(question)","choice":"\(choice)"}]}}}
        """
    }
}
