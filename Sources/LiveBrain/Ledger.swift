import Foundation

/// One command of a task and what became of it.
/// Holds the command's fixed name only, never its text. A wait is no input and is not listed.
struct ActionRecord: Equatable {
    /// `sent` says that macOS took the input, not that it did what was meant. `verified` needs proof of this very step
    /// from the Mac; that the model finds the whole task done on a new picture proves no single step.
    enum State: String, CaseIterable { case queued, sent, partial, refused, cancelled, verified }
    let id: Int, name: String
    var state = State.queued
}

/// What a task was asked and what it has really done. It outlives an interruption, so going on never starts over.
struct Ledger {
    private(set) var instructions: [String] = []
    private(set) var actions: [ActionRecord] = []

    /// What the model wrote down from screens it no longer sees. Task content: in memory only, never logged.
    private(set) var notes: [String] = []

    static let notesLimit = 6000, noteLimit = 600
    /// From here on every request says the notes are nearly full.
    static let notesWarning = 4800

    var notesLength: Int { notes.reduce(0) { $0 + $1.count } }

    enum NoteResult: Equatable { case kept, cut, full }

    /// A note longer than `noteLimit` is cut; one that does not fit is refused, so nothing older is lost.
    mutating func note(_ text: String) -> NoteResult {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let kept = String(text.prefix(Self.noteLimit))
        guard notesLength + kept.count <= Self.notesLimit else { return .full }
        notes.append(kept)
        return kept.count < text.count ? .cut : .kept
    }

    /// Replaces every note. Refused when the new version does not fit either.
    mutating func rewriteNotes(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= Self.notesLimit else { return false }
        notes = text.isEmpty ? [] : [text]
        return true
    }

    /// The block every full request carries. Nil while there are none.
    var notesBlock: String? {
        guard !notes.isEmpty else { return nil }
        var text = "Your notes from earlier screens of this task, oldest first:\n"
            + notes.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        let length = notesLength
        if length >= Self.notesWarning {
            text += "\nNotes are nearly full (\(length) of \(Self.notesLimit) characters): rewrite them shorter with notes_rewrite before you add more."
        }
        return text
    }

    mutating func told(_ text: String) { instructions.append(text) }

    mutating func queue(_ name: String) -> Int {
        let id = (actions.last?.id ?? 0) + 1
        actions.append(ActionRecord(id: id, name: name))
        return id
    }

    mutating func settle(_ id: Int, _ state: ActionRecord.State) {
        if let index = actions.lastIndex(where: { $0.id == id }) { actions[index].state = state }
    }

    func count(_ states: ActionRecord.State...) -> Int { actions.filter { states.contains($0.state) }.count }

    var hasSent: Bool { count(.sent, .partial, .verified) > 0 }

    /// For the model: the words so far and the latest steps. Short on purpose; the new picture says the rest.
    var summary: String {
        "Instruction: " + instructions.suffix(6).joined(separator: "\nThen: ") + "\n" + actionSummary
    }

    var actionSummary: String {
        func list(_ states: [ActionRecord.State]) -> String {
            let found = actions.filter { states.contains($0.state) }.suffix(20).map { "#\($0.id) \($0.name)\($0.state == .partial ? " (partly)" : "")" }
            return found.isEmpty ? "nothing" : found.joined(separator: ", ")
        }
        return "Sent to the Mac: " + list([.sent, .partial, .verified]) + ". Not done: " + list([.queued, .refused, .cancelled]) + "."
    }
}
