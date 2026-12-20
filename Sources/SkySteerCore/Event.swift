import Foundation

public enum Rejection: String, Error, Sendable, Codable, CaseIterable {
    case staleTarget, windowChanged, focusChanged, streamStalled, displayChanged
    case outOfBounds, ownWindow, secureField, blockedApp, blockedKey, invalid
    case superseded, inputFailed, partialInput, unknownTarget, unavailable, modelFailed
    case maxTurns, noProgress, timeout, cancelled, listeningLost
    /// The user opened the task field while a task was running.
    case typing
    /// The user said something, but the words were lost: they may have been a correction, so nothing old goes on by itself.
    case speechLost
    /// There is no complete instruction to work on, so the user has to give it again.
    case noInstruction
    /// The user's own words ended the task.
    case cancelledByUser
    /// The model cannot go on.
    case stuck
    case targetUnavailable
    /// The user took over, and with what. Only the kind of input is known here, never where or which key.
    case takeoverEscape, takeoverKey, takeoverClick, takeoverDrag, takeoverScroll

    public var isTakeover: Bool {
        [.takeoverEscape, .takeoverKey, .takeoverClick, .takeoverDrag, .takeoverScroll].contains(self)
    }

    /// The task is only interrupted: it goes on when the user says so.
    public var isPause: Bool { isTakeover || self == .typing || self == .speechLost }

    public var isStale: Bool {
        [.staleTarget, .windowChanged, .focusChanged, .displayChanged].contains(self)
    }

    public var text: String {
        switch self {
        case .staleTarget: return "The target changed. Check the new screen."
        case .windowChanged: return "A different window is under the pointer."
        case .focusChanged: return "The focused field changed."
        case .streamStalled: return "A fresh screen image was not available."
        case .displayChanged: return "The display changed."
        case .outOfBounds: return "The coordinates are outside the image."
        case .ownWindow: return "Open Voice Cursor cannot control its own windows."
        case .secureField: return "Secure input is active or the target is a password field."
        case .blockedApp: return "This application does not allow automated input."
        case .blockedKey: return "This shortcut is disabled."
        case .invalid: return "The command was invalid."
        case .superseded: return "A new instruction replaced this task."
        case .inputFailed: return "The input could not be posted."
        case .partialInput: return "Only part of the input was sent. Check the result before retrying."
        case .unknownTarget: return "The target could not be verified."
        case .unavailable: return "This operation is unavailable."
        case .modelFailed: return "The model did not return a complete action."
        case .maxTurns: return "The task reached its turn limit."
        case .noProgress: return "The task made no progress."
        case .timeout: return "The request timed out."
        case .cancelled: return "The task was cancelled."
        case .takeoverEscape, .takeoverKey, .takeoverClick, .takeoverDrag, .takeoverScroll: return "The user took control of the Mac."
        case .typing: return "Paused while the user types."
        case .speechLost: return "The user said something that could not be understood."
        case .noInstruction: return "There is no complete instruction."
        case .cancelledByUser: return "The user asked to stop."
        case .stuck: return "The model could not go on."
        case .targetUnavailable: return "The requested target could not be confirmed."
        case .listeningLost: return "Watching for Esc stopped. Check Accessibility before resuming."
        }
    }
}

/// In-memory only: a note can hold the user's words or an answer. Never log it.
public struct LabEvent: Sendable {
    public enum Kind: String, Sendable, Codable {
        case instruction, speechStarted, speechEnded, transcriptFinal, preparing
        case request, firstDelta, command, rejected
        case posted, waitStarted, waitEnded, stopped, finished, failed
        /// The model called the task done, but no action ran for it.
        case finishedWithoutAction
        /// Input was sent, but nothing shows whether it worked.
        case finishedUnverified
        /// The model needs an answer. The task waits for the user's next words.
        case asked
        /// The model ended the task with a reply for the user, such as a summary.
        case answered
    }

    public let kind: Kind
    public let at: TimeInterval
    public let run: Int
    public let turn: Int
    public let frameID: Int?
    public let verb: String?
    public let reason: Rejection?
    public let ms: Double?
    public let changed: Double?
    public let note: String?
    /// What an answer is about, in global display points with the origin at the top left of the main display.
    public let point: CGPoint?

    public init(_ kind: Kind, at: TimeInterval = labNow(), run: Int, turn: Int = 0, frameID: Int? = nil,
                verb: String? = nil, reason: Rejection? = nil, ms: Double? = nil, changed: Double? = nil,
                note: String? = nil, point: CGPoint? = nil) {
        self.kind = kind
        self.at = at
        self.run = run
        self.turn = turn
        self.frameID = frameID
        self.verb = verb
        self.reason = reason
        self.ms = ms
        self.changed = changed
        self.note = note
        self.point = point
    }
}
