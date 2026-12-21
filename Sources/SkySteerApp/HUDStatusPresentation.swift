import Foundation
import SkySteerCore

/// Interactive controls on the floating pill.
enum HUDControl: Equatable {
    case type
    case microphone
    case endSession
}

/// Visual tone for the lower status bubble's indicator dot and label.
enum HUDTone: Equatable {
    case accent
    case warning
    case success
    case danger
    case neutral
}

/// Inline action button shown inside the lower status bubble when user action is helpful.
enum HUDBubbleAction: Equatable {
    case continueTask
    case answer
    case openSettings
    case dismissNotice

    var title: String {
        switch self {
        case .continueTask: return "Continue"
        case .answer: return "Answer"
        case .openSettings: return "Open Settings"
        case .dismissNotice: return "Dismiss"
        }
    }
}

/// What renders in the compact bubble beneath the floating pill when the typing composer is closed.
enum HUDBubbleContent: Equatable {
    case status(label: String, detail: String?, tone: HUDTone, action: HUDBubbleAction?)
    case hint(String)
}

/// What renders next to the Viki icon inside the main pill.
enum HUDActivityKind: Equatable {
    case voiceBars(listening: Bool, holding: Bool)
    case loadingDots(tone: HUDTone)
}

/// Pure presentation model for the floating pill and lower status bubble so every state can be unit-tested.
struct HUDPresentation: Equatable {
    let vikiMood: VikiMood
    let activity: HUDActivityKind
    let showsLiveControls: Bool
    let microphoneActive: Bool
    let microphoneHolding: Bool
    let microphonePending: Bool
    let showsRecordingDot: Bool
    let bubble: HUDBubbleContent?

    static func make(
        hud: HUDState,
        mode: AppModel.Mode,
        starting: Bool,
        talking: Bool,
        holding: Bool,
        talkPending: Bool,
        microphoneRefused: Bool,
        voiceAvailable: Bool = true,
        voiceActivity: AppModel.VoiceActivity = .idle,
        continuousTalk: Bool = false,
        speechBoundaryStatus: AppModel.SpeechBoundaryStatus? = nil,
        isRecording: Bool,
        notice: String?,
        talkHint: String?,
        talkKeyName: String,
        typing: Bool,
        answerOpen: Bool,
        doneDismissed: Bool = false,
        canContinue: Bool,
        hovered: HUDControl?
    ) -> HUDPresentation {
        let isLive = mode == .live
        let micActive = talking || holding
        let isTaskBusy = [.planning, .checking, .blocked].contains(hud.phase)
        let activeVoice: AppModel.VoiceActivity = (isLive && !starting && !isTaskBusy) ? voiceActivity : .idle

        let mood: VikiMood
        if starting {
            mood = .starting
        } else if activeVoice == .transcribing {
            mood = .thinking
        } else if activeVoice == .speaking {
            mood = .listening
        } else {
            switch hud.phase {
            case .planning, .checking, .blocked:
                mood = .thinking
            case .asking:
                mood = .speaking
            case .answered:
                mood = answerOpen ? .speaking : .listening
            case .ready, .listening, .paused, .stopped, .failed, .targetUnavailable, .done, .noAction, .unverified, .unverifiedTransition:
                mood = .listening
            }
        }

        let activity: HUDActivityKind
        if starting {
            activity = .loadingDots(tone: .accent)
        } else if continuousTalk && talking {
            activity = .voiceBars(listening: true, holding: false)
        } else if hud.phase == .blocked {
            activity = .loadingDots(tone: .warning)
        } else if hud.phase == .planning || hud.phase == .checking || activeVoice == .transcribing {
            activity = .loadingDots(tone: .accent)
        } else {
            activity = .voiceBars(listening: micActive || activeVoice == .speaking, holding: holding)
        }

        let bubble: HUDBubbleContent?
        if typing {
            bubble = nil
        } else if continuousTalk && talkPending {
            bubble = .status(label: "Connecting GPT-Live", detail: "Waiting for microphone access and the connection…", tone: .accent, action: nil)
        } else if continuousTalk && talking, let speechBoundaryStatus {
            let outcomeLabel: String?
            switch hud.phase {
            case .asking: outcomeLabel = "Question"
            case .targetUnavailable: outcomeLabel = hud.title
            case .unverifiedTransition: outcomeLabel = "Not Verified"
            case .planning, .checking, .blocked:
                if case .issue = speechBoundaryStatus { outcomeLabel = hud.title }
                else { outcomeLabel = nil }
            default: outcomeLabel = nil
            }
            let outcome = outcomeLabel == nil ? nil : hud.detail
            switch speechBoundaryStatus {
            case .waiting:
                let detail = [outcome, speechBoundaryStatus.message].compactMap { $0 }.joined(separator: " ")
                bubble = .status(label: "Waiting for a speech break", detail: detail, tone: .accent, action: nil)
            case .resumed, .issue:
                let message = speechBoundaryStatus.message
                if let outcomeLabel {
                    let detail = [outcome, message].compactMap { $0 }.joined(separator: " ")
                    bubble = .status(label: outcomeLabel, detail: detail, tone: .warning, action: hud.phase == .asking ? .answer : nil)
                } else {
                    bubble = .status(label: "Listening", detail: message, tone: .accent, action: nil)
                }
            }
        } else {
            bubble = resolveBubble(
                hud: hud,
                isLive: isLive,
                starting: starting,
                talking: talking,
                holding: holding,
                talkPending: talkPending,
                microphoneRefused: microphoneRefused,
                voiceAvailable: voiceAvailable,
                activeVoice: activeVoice,
                notice: notice,
                talkHint: talkHint,
                talkKeyName: talkKeyName,
                canAnswerAloud: continuousTalk && talking,
                answerOpen: answerOpen,
                doneDismissed: doneDismissed,
                canContinue: canContinue,
                hovered: hovered
            )
        }

        return HUDPresentation(
            vikiMood: mood,
            activity: activity,
            showsLiveControls: isLive,
            microphoneActive: micActive,
            microphoneHolding: holding,
            microphonePending: talkPending,
            showsRecordingDot: isLive && isRecording,
            bubble: bubble
        )
    }

    static func controlHint(
        _ control: HUDControl,
        hud: HUDState,
        talking: Bool,
        holding: Bool,
        talkPending: Bool,
        voiceAvailable: Bool = true,
        talkKeyName: String
    ) -> String {
        switch control {
        case .microphone:
            if !voiceAvailable { return AppModel.localVoiceNotice }
            if holding { return "Listening while holding \(talkKeyName)" }
            if talking { return "Turn off hands-free" }
            if talkPending { return "Cancel microphone request" }
            return "Turn on hands-free"
        case .type:
            if hud.phase == .asking { return "Answer question" }
            if hud.isActive || hud.phase == .paused { return "Add to task" }
            return "Type a task"
        case .endSession:
            return "End Execute session"
        }
    }

    private static func resolveBubble(
        hud: HUDState,
        isLive: Bool,
        starting: Bool,
        talking: Bool,
        holding: Bool,
        talkPending: Bool,
        microphoneRefused: Bool,
        voiceAvailable: Bool,
        activeVoice: AppModel.VoiceActivity,
        notice: String?,
        talkHint: String?,
        talkKeyName: String,
        canAnswerAloud: Bool,
        answerOpen: Bool,
        doneDismissed: Bool,
        canContinue: Bool,
        hovered: HUDControl?
    ) -> HUDBubbleContent? {
        if starting {
            return .status(label: "Starting", detail: "Connecting Execute session…", tone: .accent, action: nil)
        }

        // The microphone is closed and nothing runs, so the capsule says how to speak, unless macOS would not allow it.
        let canHold = isLive && voiceAvailable && !talking && !holding && !talkPending && !microphoneRefused
        let howToTalk: HUDBubbleContent? = canHold ? .hint("Hold \(talkKeyName) to talk") : nil

        let extraNotice = notice.flatMap { value in
            value == hud.detail ? nil : value
        }
        let terminalDetail = [hud.detail, extraNotice].compactMap { $0 }.joined(separator: " ")

        if hud.phase != .targetUnavailable, activeVoice == .speaking {
            if let hovered {
                return .hint(controlHint(hovered, hud: hud, talking: talking, holding: holding, talkPending: talkPending, voiceAvailable: voiceAvailable, talkKeyName: talkKeyName))
            }
            let detail = holding ? "Holding \(talkKeyName)…" : (hud.phase == .asking ? hud.detail : extraNotice)
            return .status(label: "Listening", detail: detail, tone: holding ? .warning : .accent, action: nil)
        }

        if hud.phase != .targetUnavailable, activeVoice == .transcribing {
            if let hovered {
                return .hint(controlHint(hovered, hud: hud, talking: talking, holding: holding, talkPending: talkPending, voiceAvailable: voiceAvailable, talkKeyName: talkKeyName))
            }
            return .status(label: "Transcribing", detail: extraNotice, tone: .accent, action: nil)
        }

        switch hud.phase {
        case .listening:
            if let hovered {
                return .hint(controlHint(hovered, hud: hud, talking: talking, holding: holding, talkPending: talkPending, voiceAvailable: voiceAvailable, talkKeyName: talkKeyName))
            }
            let detail = holding ? "Holding \(talkKeyName)…" : extraNotice
            return .status(label: "Listening", detail: detail, tone: holding ? .warning : .accent, action: nil)

        case .planning:
            return .status(label: "Thinking", detail: hud.detail ?? extraNotice, tone: .accent, action: nil)

        case .checking:
            return .status(label: "Working", detail: hud.detail ?? extraNotice, tone: .accent, action: nil)

        case .blocked:
            return .status(label: "Re-looking", detail: hud.detail ?? extraNotice, tone: .warning, action: nil)

        case .paused:
            return .status(
                label: "Paused",
                detail: terminalDetail.isEmpty ? nil : terminalDetail,
                tone: .warning,
                action: canContinue ? .continueTask : nil
            )

        case .asking:
            let detail = canAnswerAloud ? [hud.detail, "Say the action and target."].compactMap { $0 }.joined(separator: " ") : terminalDetail
            return .status(
                label: "Question",
                detail: detail.isEmpty ? nil : detail,
                tone: .warning,
                action: isLive ? .answer : nil
            )

        case .failed:
            return .status(
                label: "Failed",
                detail: terminalDetail.isEmpty ? nil : terminalDetail,
                tone: .danger,
                action: isLive ? (canContinue ? .continueTask : nil) : .openSettings
            )

        case .targetUnavailable:
            return .status(label: hud.title, detail: terminalDetail.isEmpty ? nil : terminalDetail, tone: .warning, action: nil)

        case .unverified, .unverifiedTransition:
            return .status(
                label: "Not Verified",
                detail: terminalDetail.isEmpty ? nil : terminalDetail,
                tone: .warning,
                action: canContinue ? .continueTask : nil
            )

        case .noAction:
            return .status(label: "No Action", detail: terminalDetail.isEmpty ? nil : terminalDetail, tone: .neutral, action: nil)

        case .stopped:
            if let hovered, extraNotice == nil {
                return .hint(controlHint(hovered, hud: hud, talking: talking, holding: holding, talkPending: talkPending, voiceAvailable: voiceAvailable, talkKeyName: talkKeyName))
            }
            return .status(label: "Stopped", detail: terminalDetail.isEmpty ? talkHint : terminalDetail, tone: .neutral, action: nil)

        case .done:
            if let hovered {
                return .hint(controlHint(hovered, hud: hud, talking: talking, holding: holding, talkPending: talkPending, voiceAvailable: voiceAvailable, talkKeyName: talkKeyName))
            }
            if doneDismissed {
                if let extraNotice {
                    return .status(label: "Notice", detail: extraNotice, tone: .accent, action: .dismissNotice)
                }
                if let talkHint {
                    return .status(label: "No words heard", detail: talkHint, tone: .warning, action: nil)
                }
                return howToTalk
            }
            let doneDetail = hud.detail.flatMap { value -> String? in
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                let bare = trimmed.trimmingCharacters(in: .punctuationCharacters)
                return bare.isEmpty || bare.caseInsensitiveCompare("done") == .orderedSame ? nil : trimmed
            }
            return .status(label: "Done", detail: doneDetail ?? extraNotice ?? talkHint, tone: .success, action: nil)

        case .answered:
            if let hovered {
                return .hint(controlHint(hovered, hud: hud, talking: talking, holding: holding, talkPending: talkPending, voiceAvailable: voiceAvailable, talkKeyName: talkKeyName))
            }
            if !answerOpen {
                if let extraNotice {
                    return .status(label: "Notice", detail: extraNotice, tone: .accent, action: .dismissNotice)
                }
                if let talkHint {
                    return .status(label: "No words heard", detail: talkHint, tone: .warning, action: nil)
                }
            }
            return nil

        case .ready:
            if !isLive {
                return nil
            }
            if let hovered {
                return .hint(controlHint(hovered, hud: hud, talking: talking, holding: holding, talkPending: talkPending, voiceAvailable: voiceAvailable, talkKeyName: talkKeyName))
            }
            if let notice {
                return .status(label: "Notice", detail: notice, tone: .accent, action: .dismissNotice)
            }
            if let talkHint {
                return .status(label: "No words heard", detail: talkHint, tone: .warning, action: nil)
            }
            if talking || holding {
                return .status(label: "Listening", detail: holding ? "Holding \(talkKeyName)…" : nil, tone: holding ? .warning : .accent, action: nil)
            }
            return howToTalk
        }
    }
}
