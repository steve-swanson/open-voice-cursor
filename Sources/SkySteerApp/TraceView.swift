import AppKit
import LiveBrain
import SkySteerCore
import SwiftUI

/// The tasks read back from the local logs. Reading happens off the main thread; the latest request wins.
@MainActor final class TraceModel: ObservableObject {
    @Published private(set) var tasks: [TraceTask] = []
    @Published private(set) var loaded = false
    @Published var problem: String?
    private let folder: String
    private var loading: Task<Void, Never>?

    init(folder: String = LiveRunLog.defaultFolder) { self.folder = folder }

    @discardableResult
    func reload() -> Task<Void, Never> {
        loading?.cancel()
        let folder = folder
        let task = Task { [weak self] in
            let tasks = await Task.detached(priority: .utility) { TraceHistory.load(folder: folder) }.value
            guard !Task.isCancelled, let self else { return }
            (self.tasks, self.loaded) = (tasks, true)
        }
        loading = task
        return task
    }
}

/// Recent tasks, one row each. A row opens to its timeline and the export of that one task.
struct TraceHistoryView: View {
    @ObservedObject var history: TraceModel
    let export: (TraceTask) -> Void
    @State var open: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if history.tasks.isEmpty {
                Text(history.loaded ? "No tasks yet. Each task you send is listed here." : "Reading the local log…")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(history.tasks) { task in
                            TraceRow(task: task, isOpen: open.contains(task.id),
                                     toggle: { if open.remove(task.id) == nil { open.insert(task.id) } }, export: { export(task) })
                            Divider()
                        }
                    }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 2) {
                if let problem = history.problem { Text(problem).foregroundStyle(.red) }
                Label("Kept on this Mac and never uploaded. Holds times, action names and results, not your words or your screen.",
                      systemImage: "lock")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(10)
        }
        .frame(minWidth: 460, idealWidth: 540, maxWidth: .infinity, minHeight: 320, idealHeight: 520, maxHeight: .infinity)
    }
}

struct TraceRow: View {
    let task: TraceTask
    let isOpen: Bool
    let toggle: () -> Void
    let export: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: toggle) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right").font(.caption).foregroundStyle(.secondary)
                        .frame(width: 10)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(TraceText.date(task)).monospacedDigit()
                            Text(TraceText.mode(task.mode)).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(TraceText.actions(task)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(TraceText.outcome(task)).foregroundStyle(tint).multilineTextAlignment(.trailing)
                        Text(task.durationMs.map { "Took " + TraceText.seconds($0) } ?? "Length not recorded")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(isOpen ? "Hides the timeline." : "Shows the timeline.")
            if isOpen { details }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            if task.isOlderLog {
                Text("From an older log. Times start after the wait for focus, the date is estimated, and a normal end was not recorded.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(TraceText.timeline(task).enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(TraceText.seconds(line.ms)).monospacedDigit().foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
                    Text(line.text).fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption)
                .accessibilityElement(children: .combine)
            }
            Button("Export This Task…", action: export).controlSize(.small).padding(.top, 4)
        }
        .padding(.leading, 18)
    }

    private var tint: Color {
        switch task.outcome {
        case .failed: return .red
        case .stopped, .unverified, .asked: return .orange
        case .finished, .noAction, .previewed, .running: return .primary
        case .replaced, .unknown: return .secondary
        }
    }
}

/// Words for what the log holds as fixed names and numbers.
enum TraceText {
    struct Line: Equatable { let ms: Double, text: String }

    static func seconds(_ ms: Double) -> String { String(format: "%.2f s", ms / 1000) }

    static func date(_ task: TraceTask) -> String {
        (task.isOlderLog ? "About " : "") + task.startedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute().second())
    }

    static func mode(_ mode: TraceTask.Mode) -> String {
        switch mode {
        case .rehearsal: return "Rehearsal"
        case .execute: return "Execute"
        case .unknown: return "Mode not recorded"
        }
    }

    static func actions(_ task: TraceTask) -> String {
        guard let first = task.firstActionMs else {
            let unconfirmed = task.events.contains {
                $0.name == "command_executed" && $0.word("name") != "wait" && $0.flag("dry_run") != true
            }
            return task.previewCount > 0 && !unconfirmed ? "Previewed \(task.previewCount) step\(task.previewCount == 1 ? "" : "s"), no real input"
                : task.isOlderLog || unconfirmed ? "No real input recorded" : "No real input"
        }
        var parts = ["First input \(seconds(first)) into task", "\(task.actionMs.count) action\(task.actionMs.count == 1 ? "" : "s")"]
        if let gap = task.medianGapMs { parts.append("\(seconds(gap)) apart") }
        return parts.joined(separator: " · ")
    }

    static func outcome(_ task: TraceTask) -> String {
        switch task.outcome {
        case .finished: return "Finished"
        case .noAction: return "Ended without an action"
        case .unverified: return "Sent, not verified"
        case .asked: return "Asked you a question"
        case .previewed: return "Previewed"
        case .running: return "Running"
        case .replaced: return "Replaced by new words"
        case .unknown: return "End not recorded"
        case .stopped: return "Stopped" + (task.reason.map { ": " + name($0) } ?? "")
        case .failed: return "Failed" + ((task.failure ?? task.reason).map { ": " + name($0) } ?? "")
        }
    }

    private static let names = [
        "takeover": "you took over", "takeoverEscape": "you pressed Esc", "takeoverKey": "you typed", "takeoverClick": "you clicked",
        "typing": "you opened the task field", "speechLost": "your words were not understood",
        "noInstruction": "no complete instruction", "cancelledByUser": "you asked to stop", "stuck": "the model could not go on",
        "takeoverDrag": "you dragged", "takeoverScroll": "you scrolled",
        "cancelled": "cancelled", "declined": "not approved", "listeningLost": "input monitor lost",
        "superseded": "replaced by a newer task", "modelFailed": "request failed", "maxTurns": "too many turns",
        "invalid": "unreadable command", "streamStalled": "no screen picture",
        "unauthorized": "API key rejected (401)", "forbidden": "key not allowed (403)", "model_not_found": "model not found (404)",
        "rate_limited": "rate limited (429)", "quota_exceeded": "out of quota (429)", "server_error": "provider error (5xx)",
        "network": "no connection", "stream_ended": "connection ended early", "timeout": "timed out", "other": "unknown reason",
        "stale": "target changed", "staleTarget": "target changed", "not_a_command": "not a command", "bad_number": "number expected",
        "words": "new words", "speech": "you started speaking", "stop": "stopped", "screen": "the screen changed",
        "open_app": "open app", "text_only": "only text", "empty_reply": "empty reply", "no_command": "no command",
    ]

    /// Fixed names only, so splitting one into words is enough for those without their own text.
    static func name(_ code: String) -> String {
        if let known = names[code] { return known }
        return code.reduce(into: "") { $0 += $1 == "_" ? " " : $1.isUppercase ? " " + $1.lowercased() : String($1) }
    }

    static func timeline(_ task: TraceTask) -> [Line] {
        var lines: [Line] = [], sentAt: [Double: Double] = [:], numbers: [Double: Int] = [:], count = 0, heard = false
        func add(_ event: TraceEvent, _ text: String, at ms: Double? = nil) { lines.append(Line(ms: ms ?? event.ms, text: text)) }
        for event in task.events {
            let verb = event.word("name").map(name) ?? "command", reason = event.word("reason").map(name) ?? "unknown reason"
            if event.name == "request_sent", event.number("request").map({ numbers[$0] == nil }) ?? true {
                count += 1
                numbers[event.number("request") ?? Double(count)] = count
            }
            let key = event.number("request") ?? Double(count), request = "Request \(numbers[key] ?? count)"
            switch event.name {
            case "words_used":
                if heard { add(event, "Took in new words") } else {
                    add(event, event.flag("typed") == true ? "Pressed Send" : "Heard the task", at: 0)
                    if let wait = event.number("wait_ms") {
                        add(event, event.flag("focus_ready") == true ? "Your app had the keyboard back" : "Went on without confirming focus", at: wait)
                    }
                }
                heard = true
            case "text_submitted" where task.isOlderLog, "partial_submitted" where task.isOlderLog: add(event, "Took in the task")
            case "send_dropped": add(event, "Stopped before it began: \(reason)")
            case "speech_hold": add(event, "Paused while you spoke or typed")
            case "speech_released": add(event, "Heard no words and went on")
            case "request_sent":
                sentAt[key] = event.ms
                add(event, "\(request) sent")
            case "request_retried": add(event, "\(request) had to be sent again: \(reason)")
            case "transport_fallback": add(event, "\(request) goes over HTTPS instead: \(reason)")
            case "first_output": add(event, "\(request): first output" + (sentAt[key].map { " after " + seconds(event.ms - $0) } ?? ""))
            case "response_done": add(event, "\(request) complete")
            case "request_failed": add(event, "\(request) failed: \(event.word("failure").map(name) ?? "unknown reason")")
            case "stream_cancelled": add(event, "\(request) cancelled: \(reason)")
            case "command_executed":
                if event.word("name") == "wait" {
                    add(event, event.flag("woke_early") == true ? "Wait ended: the screen changed" : "Wait ended")
                } else if event.flag("dry_run") == true { add(event, "Previewed \(verb)") } else if event.inputMs == nil {
                    add(event, "Ran \(verb), but the log does not confirm real input")
                } else {
                    add(event, "Did \(verb)", at: event.number("posted_ms").map { $0 - event.number("t_ms")! + event.ms })
                }
            case "command_refused":
                add(event, "Did not do \(verb): \(reason)" + (event.inputMs == nil ? "" : ", after part of it was sent"))
            case "line_rejected": add(event, "Could not read a \(event.word("name") == "other" ? "line" : verb + " line"): \(reason)")
            case "no_command": add(event, "Reply had nothing to do: \(reason)")
            case "approval_asked": add(event, "Asked for your approval")
            case "approval_answered": add(event, event.flag("allowed") == true ? "You allowed it" : "Not approved")
            case "checking_result": add(event, "Checking the result on a new picture")
            case "stuck_pushed_back": add(event, "Said it was stuck; asked to try another way" + (event.word("effort").map { ", effort \($0)" } ?? ""))
            case "looked_closer": add(event, "Looked at a part of the screen closely")
            case "note_kept": add(event, "Noted what it read")
            case "task_ended": add(event, outcome(task))
            case "task_stopped" where task.isOlderLog, "done_without_action" where task.isOlderLog: add(event, outcome(task))
            default: break
            }
        }
        // Stable, so lines of the same moment stay in the order they were written.
        return lines.enumerated().sorted { ($0.element.ms, $0.offset) < ($1.element.ms, $1.offset) }.map(\.element)
    }
}
