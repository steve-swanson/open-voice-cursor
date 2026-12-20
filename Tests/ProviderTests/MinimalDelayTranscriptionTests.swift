import Foundation
import XCTest
@testable import Providers

final class MinimalDelayTranscriptionTests: XCTestCase {
    private let updated = #"{"type":"session.updated","session":{"type":"transcription","audio":{"input":{"format":{"type":"audio/pcm","rate":24000},"transcription":{"model":"gpt-live-transcribe","delay":"minimal"},"turn_detection":null}}}}"#

    func testWaitsForSettingsAndPreservesDeltaOrderAcrossManualCommit() async throws {
        let trial = Trial()
        defer { trial.stop() }
        await waitUntil { trial.socket.sentTypes == ["session.update"] }
        let request = try XCTUnwrap(trial.socket.sent.first)
        XCTAssertTrue(request.contains(#""model":"gpt-live-transcribe""#))
        XCTAssertTrue(request.contains(#""delay":"minimal""#))
        XCTAssertTrue(request.contains(#""turn_detection":null"#))
        XCTAssertTrue(request.contains(#""rate":24000"#))
        XCTAssertFalse(request.contains("server_vad"))
        XCTAssertFalse(request.contains("triggers"))
        trial.socket.push(#"{"type":"session.created"}"#)
        XCTAssertEqual(trial.audio.starts, 0)
        trial.socket.push(updated)
        await waitUntil { trial.audio.starts == 1 }

        trial.audio.feed(pcm(loud: true, seconds: 0.1))
        trial.socket.push(delta(1, item: "first", text: " Fixt"))
        trial.socket.push(delta(2, item: "first", text: "ure"))
        await waitUntil { trial.text == [" Fixt", "ure"] }
        trial.audio.feed(pcm(loud: false, seconds: 0.7))
        await waitUntil { trial.socket.sentTypes.count == 3 }
        XCTAssertFalse(trial.socket.sentTypes.contains("input_audio_buffer.commit"))
        trial.audio.feed(pcm(loud: false, seconds: 0.1))
        await waitUntil { trial.socket.sentTypes.last == "input_audio_buffer.commit" }

        trial.socket.push(committed("first"))
        trial.socket.push(delta(3, item: "second", text: "Next"))
        trial.socket.push(delta(3, item: "second", text: "Next"))
        trial.socket.push(delta(4, item: "first", text: " one"))
        await waitUntil { trial.text == [" Fixt", "ure", " one"] }
        trial.socket.push(final("first", text: "Fixture one"))
        trial.socket.push(delta(5, item: "first", text: " old"))
        trial.socket.push(#"{"type":"conversation.item.input_audio_transcription.failed","event_id":"failed-replay","item_id":"first"}"#)
        trial.socket.push(delta(6, item: "second", text: " phrase"))
        await waitUntil { trial.text.count == 5 }
        XCTAssertEqual(trial.text, [" Fixt", "ure", " one", " Next", " phrase"])
        XCTAssertEqual(trial.itemBoundaries, [3], "The reconciled boundary must precede the withheld successor")
        trial.stop()
        try await trial.task.value
        XCTAssertTrue(trial.socket.closed)
        XCTAssertEqual(trial.audio.stops, 1)
        XCTAssertEqual(trial.socket.sentTypes.filter { $0 == "input_audio_buffer.commit" }.count, 1)
    }

    func testSubstantiveFinalMismatchFencesTheWithheldItem() async throws {
        let trial = Trial()
        defer { trial.stop() }
        trial.socket.push(updated)
        await waitUntil { trial.audio.starts == 1 }
        trial.socket.push(delta(1, item: "first", text: "Fixture"))
        await waitUntil { trial.text == ["Fixture"] }
        trial.audio.feed(pcm(loud: true, seconds: 0.1))
        trial.audio.feed(pcm(loud: false, seconds: 0.8))
        await waitUntil { trial.socket.sentTypes.last == "input_audio_buffer.commit" }
        trial.socket.push(committed("first"))
        trial.socket.push(delta(2, item: "second", text: "Withheld fixture"))
        trial.socket.push(final("first", text: "Different fixture"))
        do {
            try await trial.task.value
            XCTFail("Expected a mismatched transcript to end listening")
        } catch {
            XCTAssertEqual(error as? ContinuousVoiceInput.Failure, .invalidTranscript)
        }
        XCTAssertEqual(trial.text, ["Fixture"])
        XCTAssertTrue(trial.itemBoundaries.isEmpty)
        XCTAssertTrue(trial.socket.closed)
        XCTAssertEqual(trial.audio.stops, 1)
    }

    func testWrongSettingsAndInvalidPCMFailClosed() async throws {
        let wrong = Trial()
        defer { wrong.stop() }
        wrong.socket.push(updated.replacingOccurrences(of: "minimal", with: "high"))
        do {
            try await wrong.task.value
            XCTFail("Expected mismatched settings to end startup")
        } catch { XCTAssertEqual(error as? ContinuousVoiceInput.Failure, .invalidTranscript) }
        XCTAssertEqual(wrong.audio.starts, 0)

        let invalid = Trial()
        defer { invalid.stop() }
        invalid.socket.push(updated)
        await waitUntil { invalid.audio.starts == 1 }
        invalid.audio.feed(Data([1]))
        do {
            try await invalid.task.value
            XCTFail("Expected invalid PCM to end listening")
        } catch { XCTAssertEqual(error as? ContinuousVoiceInput.Failure, .invalidPCM) }
        XCTAssertEqual(invalid.socket.sentTypes, ["session.update"])
        XCTAssertEqual(invalid.audio.stops, 1)
    }

    func testLongUnbrokenAudioEndsWithoutForcingACommitThroughSound() async throws {
        let trial = Trial()
        defer { trial.stop() }
        trial.socket.push(updated)
        await waitUntil { trial.audio.starts == 1 }
        let loudFrame = pcm(loud: true, seconds: 1)
        for _ in 0...120 { trial.audio.feed(loudFrame) }
        do {
            try await trial.task.value
            XCTFail("Expected the uncommitted audio limit to end the stream")
        } catch { XCTAssertEqual(error as? ContinuousVoiceInput.Failure, .audioLimit) }
        XCTAssertFalse(trial.socket.sentTypes.contains("input_audio_buffer.commit"))
        XCTAssertEqual(trial.socket.sentTypes.filter { $0 == "input_audio_buffer.append" }.count, 120)
        XCTAssertEqual(trial.audio.stops, 1)
    }

    private func delta(_ number: Int, item: String, text: String) -> String {
        TranscriptionProtocol.json(["type": "conversation.item.input_audio_transcription.delta", "event_id": "delta-\(number)",
                                    "item_id": item, "delta": text])
    }

    private func committed(_ item: String) -> String {
        TranscriptionProtocol.json(["type": "input_audio_buffer.committed", "event_id": "commit-\(item)", "item_id": item])
    }

    private func final(_ item: String, text: String) -> String {
        TranscriptionProtocol.json(["type": "conversation.item.input_audio_transcription.completed", "event_id": "final-\(item)",
                                    "item_id": item, "transcript": text])
    }
}

private final class Trial {
    let socket = FakeSocket()
    let audio = FakeAudio()
    private let events = Recorder<LiveHandsFreeInput.Observation>()
    private let stopping = AsyncStream<Void>.makeStream()
    let task: Task<Void, Error>

    init() {
        task = Task { [socket, audio, stopping, events] in
            try await MinimalDelayTranscription(audio: audio, socket: socket).run(
                stopping: stopping.stream, handshakeTimeout: .seconds(1), level: { _ in },
                receive: { events.add($0) })
        }
    }

    func stop() { stopping.continuation.finish() }

    var text: [String] {
        events.all.compactMap { if case .transcript(_, let text, _) = $0 { return text }; return nil }
    }

    var itemBoundaries: [Int] {
        var deltas = 0
        return events.all.compactMap {
            if case .transcript = $0 { deltas += 1 }
            if case .transcriptItemEnded = $0 { return deltas }
            return nil
        }
    }
}
