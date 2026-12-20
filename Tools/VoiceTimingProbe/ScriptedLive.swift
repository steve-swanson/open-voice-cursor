import Foundation
import Providers

/// Delivers a partial prefix during each clause and the remaining words after its last sample.
final class ScriptedLive: TranscriptionSocket, @unchecked Sendable {
    private let inbox = ProbeInbox()
    private let stimulus: ContinuousStimulus
    private let clauses: [String]
    // Only the production transport's ordered sender touches these fields.
    private var bytes = 0
    private var next = 0
    private var partial = false
    private var decisions = false
    private var realtime = false
    private var item = 1
    private var itemText = ""

    init(_ stimulus: ContinuousStimulus) {
        self.stimulus = stimulus
        clauses = stimulus.scenario.clauses
    }

    func send(_ text: String) async throws {
        guard let event = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        switch event["type"] as? String {
        case "session.start":
            let session = event["session"] as? [String: Any]
            decisions = session?["triggers"] != nil
            try inbox.push(["type": "session.started"])
        case "session.update":
            realtime = true
            try inbox.push(["type": "session.updated", "session": event["session"] ?? [:]])
        case "session.close":
            try inbox.push(["type": "session.closed", "reason": "close_requested"])
        case "input_audio_buffer.commit":
            let id = "item-\(item)"
            try inbox.push(["type": "input_audio_buffer.committed", "event_id": "commit-\(id)", "item_id": id])
            try inbox.push(["type": "conversation.item.input_audio_transcription.completed", "event_id": "final-\(id)",
                            "item_id": id, "transcript": itemText.trimmingCharacters(in: .whitespacesAndNewlines)])
            item += 1
            itemText = ""
        case "session.input_audio.append", "input_audio_buffer.append":
            guard let audio = event["audio"] as? String, let pcm = Data(base64Encoded: audio) else { return }
            bytes += pcm.count
            try emitTranscript()
        default: break
        }
    }

    private func emitTranscript() throws {
        while next < clauses.count {
            let start = stimulus.starts[next], end = stimulus.ends[next]
            let speech = (next == 0 ? "" : " ") + clauses[next]
            let wordEnd = speech.drop(while: \.isWhitespace).firstIndex(where: \.isWhitespace)!
            if !partial, bytes >= start + (end - start) / 2 {
                try delta(String(speech[..<wordEnd]), id: "partial-\(next)", complete: false)
                partial = true
            }
            guard partial, bytes >= end else { return }
            try delta(String(speech[wordEnd...]), id: "complete-\(next)", complete: true)
            next += 1
            partial = false
        }
    }

    private func delta(_ text: String, id: String, complete: Bool) throws {
        if realtime {
            itemText += text
            try inbox.push(["type": "conversation.item.input_audio_transcription.delta",
                            "event_id": id, "item_id": "item-\(item)", "delta": text])
            return
        }
        let type = "session.input_transcript.delta"
        try inbox.push(["type": type, "event_id": id, "delta": text])
        if decisions {
            try inbox.push([
                "type": "decision.event", "event_id": "decision-\(id)", "trigger_id": "fixture-trigger",
                "source_event_id": id, "source_event_type": type,
                "event": ["type": "decision.completed", "decision": ["answers": [[
                    "type": "choice", "name": "check_instruction_boundary", "choice": complete ? "yes" : "no",
                ]]]],
            ])
        }
    }

    func receive() async throws -> String { try await inbox.receive() }
    func ping(_ pong: @escaping @Sendable (Error?) -> Void) { pong(nil) }
    func close() { inbox.close() }
}

/// The fixture recognizes only a full verbatim clause prefix. Production still schedules and validates every result.
struct ScriptedBoundaryClassifier: VoiceBoundaryClassifier {
    let clauses: [String]
    var latency: Duration = .zero

    func classify(_ input: VoiceBoundaryInput) async throws -> VoiceBoundaryProposal {
        if latency > .zero { try await Task.sleep(for: latency) }
        let clause = input.pending.drop(while: \.isWhitespace)
        guard !input.quietRecheck, input.proposedIgnoreBytes == nil, input.ignoredContext.isEmpty,
              let speech = clauses.first(where: { clause.hasPrefix($0) }) else {
            return .init(kind: .wait, prefix: "")
        }
        let leadingSpace = input.pending.count - clause.count
        return .init(kind: .append, prefix: String(input.pending.prefix(leadingSpace + speech.count)))
    }
}
