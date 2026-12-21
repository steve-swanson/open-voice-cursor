import AppKit
import LiveBrain
import MacDesktop
import Providers
import SkySteerCore

/// System permissions Open Voice Cursor can ask for, in the order the checklist shows them.
enum Permission: String, CaseIterable, Identifiable {
    case screen, accessibility, microphone

    /// What Execute cannot run without.
    static let required: [Permission] = [.screen, .accessibility]

    var id: String { rawValue }

    var access: Access {
        switch self {
        case .screen: return .screen
        case .accessibility: return .accessibility
        case .microphone: return .microphone
        }
    }

    var title: String {
        switch self {
        case .screen: return "Screen Recording"
        case .accessibility: return "Accessibility"
        case .microphone: return "Microphone"
        }
    }

    var symbol: String {
        switch self {
        case .screen: return "display"
        case .accessibility: return "cursorarrow"
        case .microphone: return "mic"
        }
    }

    var purpose: String {
        switch self {
        case .screen: return "Sees your main display. Allow it first: macOS may reopen Open Voice Cursor."
        case .accessibility: return "Clicks, types, checks targets, and notices Esc and the talk key."
        case .microphone: return "Optional. Sends what you say to OpenAI."
        }
    }
}

/// One live connection: capture, session and the takeover monitor.
@MainActor protocol LiveRun: AnyObject {
    /// Makes sure the connection for tasks is there or on its way. Sends nothing.
    func openConnection()
    /// `sentAt` is when the user pressed Send, before the keyboard went back to their app.
    func submit(_ text: String, sentAt: Double)
    func stop()
    /// The user is writing in the capsule: input stops, and the task waits with what it has done.
    func pauseForTyping()
    /// Goes on with an interrupted task from a new picture.
    func continueTask()
    /// Replaces any earlier voice. Throws when it was closed or replaced before the microphone opened.
    func startVoice(apiKey: String, onStatus: @escaping @Sendable (VoiceStatus) -> Void) async throws
    func startContinuousVoice(apiKey: String, mode: ContinuousVoiceInput.TransportMode, authorize: @escaping @MainActor () async -> Bool,
                              onStatus: @escaping @MainActor (ContinuousTalkStatus) -> Void) async
    var inputTicket: Int? { get }
    /// Takes effect before it returns, so a later start is never closed by an earlier stop.
    func stopVoice()
    /// Stops the task and releases capture, input monitoring, audio and network.
    func shutdown() async
}

struct LiveRequest {
    let config: ProviderConfig
    let recording: RecordingSwitch
    let talkKey: TalkKeySetting
    let preparePlansEarly: Bool
    weak var capsule: LiveCapsule?

    init(config: ProviderConfig, recording: RecordingSwitch = RecordingSwitch(), talkKey: TalkKeySetting = TalkKeySetting(),
         preparePlansEarly: Bool = false, capsule: LiveCapsule? = nil) {
        (self.config, self.recording, self.talkKey, self.capsule) = (config, recording, talkKey, capsule)
        self.preparePlansEarly = preparePlansEarly
    }
}

struct LiveCallbacks {
    let onEvent: @Sendable (LabEvent) -> Void
    let onCaptureStopped: @Sendable () -> Void
    let onTalkKey: @Sendable (TalkKeyEvent) -> Void
    let onAudioLevel: @Sendable (Double) -> Void

    init(onEvent: @escaping @Sendable (LabEvent) -> Void,
         onCaptureStopped: @escaping @Sendable () -> Void,
         onTalkKey: @escaping @Sendable (TalkKeyEvent) -> Void,
         onAudioLevel: @escaping @Sendable (Double) -> Void = { _ in }) {
        (self.onEvent, self.onCaptureStopped, self.onTalkKey, self.onAudioLevel) = (onEvent, onCaptureStopped, onTalkKey, onAudioLevel)
    }
}

/// A saved OpenAI speech preference, independent of the planning model and talk key.
enum HandsFreeSpeechMode: String, CaseIterable {
    case transcribe = "gpt-transcribe"
    case live = "gpt-live-1.2"
    case liveWithDecisions = "gpt-live-1.2-with-decisions"
    case minimalDelay = "gpt-live-transcribe-minimal"

    var transportMode: ContinuousVoiceInput.TransportMode? {
        switch self {
        case .transcribe: nil
        case .live: .live
        case .liveWithDecisions: .liveWithDecisions
        case .minimalDelay: .minimalDelay
        }
    }

    var isContinuous: Bool { transportMode != nil }
    var warning: String {
        "GPT-Live can take real actions while you’re still speaking. Incorrect actions can’t be recalled. While Talk is on, audio streams continuously to OpenAI. Frequent Responses boundary checks, fast service and optional Decisions can add cost."
    }

    var title: String {
        switch self {
        case .transcribe: return "GPT-Transcribe (Standard)"
        case .live: return "GPT-Live 1.2 without Decisions"
        case .liveWithDecisions: return "GPT-Live 1.2 with Decisions"
        case .minimalDelay: return "GPT-Live Transcribe (Minimal delay)"
        }
    }
}

enum ContinuousTalkStatus: Equatable {
    enum ListeningIssue: Equatable {
        case audioWithoutWords, wordsPending

        var message: String {
            switch self {
            case .audioWithoutWords:
                "The microphone is picking up sound but no words are coming through. Try speaking closer to the mic or reducing background noise."
            case .wordsPending:
                "Heard words but couldn’t verify a complete instruction. Pause briefly. Press Esc if you need to stop an active task."
            }
        }
    }

    case ready
    case awaitingSpeechBoundary
    case notice(String)
    case listeningIssue(ListeningIssue?)
    case audioQuiet
    case ended(String)
}

/// Everything the app touches outside its own windows. Tests swap in a fake.
@MainActor protocol Backend: AnyObject {
    var environment: [String: String] { get }
    /// Kept between launches.
    var talkKey: TalkKey { get set }
    var savedHandsFreeSpeechMode: String? { get set }
    var preparePlansEarly: Bool { get set }
    /// Whether sessions are recorded for review. Kept between launches, off until the user turns it on.
    var recordsSessions: Bool { get set }
    /// The provider, model, effort, and local settings last chosen in setup. Kept between launches; keys never go here.
    var savedProvider: String? { get set }
    var savedModel: String? { get set }
    var savedEffort: String? { get set }
    var savedLocalPort: String? { get set }
    var savedLocalModel: String? { get set }
    var savedLocalCoordinates: String? { get set }
    func check(_ permission: Permission, request: Bool) async -> Bool
    /// Known to be refused without asking. Only the microphone can say so; the others cannot tell it from never asked.
    func isRefused(_ permission: Permission) -> Bool
    func openSettings(for permission: Permission)
    func checkVision(_ config: ProviderConfig) async throws -> CoordinateSpace
    func prime(_ config: ProviderConfig)
    func makeLive(_ request: LiveRequest, callbacks: LiveCallbacks) async throws -> LiveRun
    /// The key saved after an earlier Check Model, if any.
    func savedKey() -> String?
    func saveKey(_ key: String)
    func deleteKey()
}

/// Every warm-up image the app sends goes through here. Each one costs money, so checking the model, starting a
/// session and opening the task field in a row send only one. The key is never part of the name.
enum WarmUp {
    static let interval: TimeInterval = 20

    static func run(_ config: ProviderConfig, now: TimeInterval = labNow(), send: () -> Void) {
        guard PrimeThrottle.claim("\(config.destinationHost)|\(config.model)", minInterval: interval, now: now) else { return }
        send()
    }
}

@MainActor final class SystemBackend: Backend {
    let environment: [String: String]

    init() {
        let name = ProviderDraft.environmentName
        environment = ProcessInfo.processInfo.environment.filter { $0.key == name }
        // Keep the key in this process only; nothing it starts should inherit it.
        unsetenv(name)
    }

    var talkKey: TalkKey {
        get { UserDefaults.standard.string(forKey: "talkKey").flatMap(TalkKey.init) ?? .standard }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "talkKey") }
    }

    var savedHandsFreeSpeechMode: String? {
        get { UserDefaults.standard.string(forKey: "handsFreeSpeechMode") }
        set { UserDefaults.standard.set(newValue, forKey: "handsFreeSpeechMode") }
    }

    var recordsSessions: Bool {
        get { UserDefaults.standard.bool(forKey: "recordSessions") }
        set { UserDefaults.standard.set(newValue, forKey: "recordSessions") }
    }

    var preparePlansEarly: Bool {
        get { UserDefaults.standard.bool(forKey: "preparePlansEarly") }
        set { UserDefaults.standard.set(newValue, forKey: "preparePlansEarly") }
    }

    var savedProvider: String? {
        get { UserDefaults.standard.string(forKey: "provider") }
        set { UserDefaults.standard.set(newValue, forKey: "provider") }
    }

    var savedModel: String? {
        get { UserDefaults.standard.string(forKey: "model") }
        set { UserDefaults.standard.set(newValue, forKey: "model") }
    }

    var savedEffort: String? {
        get { UserDefaults.standard.string(forKey: "effort") }
        set { UserDefaults.standard.set(newValue, forKey: "effort") }
    }

    var savedLocalPort: String? {
        get {
            guard let raw = UserDefaults.standard.object(forKey: "localPort") else { return nil }
            if let number = raw as? NSNumber { return String(number.intValue) }
            return raw as? String
        }
        set {
            guard let value = newValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
                UserDefaults.standard.removeObject(forKey: "localPort")
                return
            }
            if let port = Int(value), value.allSatisfy(\.isNumber) {
                UserDefaults.standard.set(port, forKey: "localPort")
            } else {
                UserDefaults.standard.set(value, forKey: "localPort")
            }
        }
    }

    var savedLocalModel: String? {
        get { UserDefaults.standard.string(forKey: "localModel") }
        set { UserDefaults.standard.set(newValue, forKey: "localModel") }
    }

    var savedLocalCoordinates: String? {
        get { UserDefaults.standard.string(forKey: "localCoordinates") }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: "localCoordinates")
            } else {
                UserDefaults.standard.removeObject(forKey: "localCoordinates")
            }
        }
    }

    func check(_ permission: Permission, request: Bool) async -> Bool {
        await Permissions.check(permission.access, request: request)
    }

    func isRefused(_ permission: Permission) -> Bool { permission == .microphone && Permissions.isMicrophoneRefused }

    func savedKey() -> String? { KeyStore.load() }
    func saveKey(_ key: String) { KeyStore.save(key) }
    func deleteKey() { KeyStore.delete() }

    func openSettings(for permission: Permission) {
        NSWorkspace.shared.open(Permissions.settingsURL(for: permission.access))
    }

    func checkVision(_ config: ProviderConfig) async throws -> CoordinateSpace {
        switch config.provider.wireFormat {
        case .responses:
            try await ProviderFactory.checkVision(config)
            return .pixels
        case .chatCompletions:
            return try await LiveBrain.checkVision(config: config)
        }
    }

    /// Warms the live brain's own connection with a synthetic image. Skipped for providers that do not use warm-up.
    func prime(_ config: ProviderConfig) {
        guard config.provider.supportsWarmUp, let key = config.apiKey, !key.isEmpty else { return }
        WarmUp.run(config) { LiveBrain.prime(options: LiveOptions(config: config), key: key) }
    }

    func makeLive(_ request: LiveRequest, callbacks: LiveCallbacks) async throws -> LiveRun {
        try await LiveBrainRun.make(config: request.config, recording: request.recording, talkKey: request.talkKey,
                                    preparePlansEarly: request.preparePlansEarly, capsule: request.capsule, callbacks: callbacks)
    }
}
