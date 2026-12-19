import Foundation
import Providers

/// Delivers a partial prefix during each clause and the remaining words after its last sample.
final class ScriptedLive: TranscriptionSocket, @unchecked Sendable {
    private let inbox = ProbeInbox()
    private let stimulus: ContinuousStimulus
    // Only the production transport's ordered sender touches these fields.
    private var bytes = 0
    private var next = 0
    private var partial = false
    private var decisions = false

    init(_ stimulus: ContinuousStimulus) { self.stimulus = stimulus }

    func send(_ text: String) async throws {
        guard let event = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        switch event["type"] as? String {
        case "session.start":
            let session = event["session"] as? [String: Any]
            decisions = session?["triggers"] != nil
            try inbox.push(["type": "session.started"])
        case "session.close":
            try inbox.push(["type": "session.closed", "reason": "close_requested"])
        case "session.input_audio.append":
            guard let audio = event["audio"] as? String, let pcm = Data(base64Encoded: audio) else { return }
            bytes += pcm.count
            try emitTranscript()
        default: break
        }
    }

    private func emitTranscript() throws {
        let steps = BrowserStep.allCases
        while next < steps.count {
            let start = stimulus.starts[next], end = stimulus.ends[next]
            let speech = (next == 0 ? "" : " ") + steps[next].speech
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
    func classify(_ input: VoiceBoundaryInput) async throws -> VoiceBoundaryProposal {
        let clause = input.pending.drop(while: \.isWhitespace)
        guard !input.quietRecheck, input.proposedIgnoreBytes == nil, input.ignoredContext.isEmpty,
              let step = BrowserStep.allCases.first(where: { clause.hasPrefix($0.speech) }) else {
            return .init(kind: .wait, prefix: "")
        }
        let leadingSpace = input.pending.count - clause.count
        return .init(kind: .append, prefix: String(input.pending.prefix(leadingSpace + step.speech.count)))
    }
}
