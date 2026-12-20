import CoreGraphics
import Foundation
import Providers
import SkySteerCore
@testable import SkySteerApp

@MainActor final class FakeLiveRun: LiveRun {
    var submits: [String] = []
    var stops = 0
    var voiceStarts = 0
    var voiceStops = 0
    var shutdowns = 0
    /// The status callback of each start, in order.
    var statuses: [@Sendable (VoiceStatus) -> Void] = []
    var holdVoice = false
    var heldVoices: [CheckedContinuation<Void, Never>] = []
    var voiceError: Error?
    var continuousModes: [ContinuousVoiceInput.TransportMode] = []
    var continuousStatuses: [@MainActor (ContinuousTalkStatus) -> Void] = []
    var inputTicket: Int?

    func submit(_ text: String, sentAt: Double) { submits.append(text) }
    var pauses = 0, continues = 0
    func stop() { stops += 1 }
    var connects = 0
    func openConnection() { connects += 1 }
    func pauseForTyping() { pauses += 1 }
    func continueTask() { continues += 1 }
    func startVoice(apiKey: String, onStatus: @escaping @Sendable (VoiceStatus) -> Void) async throws {
        voiceStarts += 1
        statuses.append(onStatus)
        if holdVoice { await withCheckedContinuation { heldVoices.append($0) } }
        if let voiceError { throw voiceError }
    }
    func stopVoice() { voiceStops += 1 }
    func startContinuousVoice(apiKey: String, mode: ContinuousVoiceInput.TransportMode, authorize: @escaping @MainActor () async -> Bool,
                              onStatus: @escaping @MainActor (ContinuousTalkStatus) -> Void) async {
        continuousModes.append(mode)
        continuousStatuses.append(onStatus)
        if !(await authorize()) { onStatus(.ended("Microphone access is off. You can still type a task.")) }
    }
    func shutdown() async { shutdowns += 1 }
}

extension [Permission: Bool] {
    static let execute: Self = [.screen: true, .accessibility: true]
    static let executeAndTalk = execute.merging([.microphone: true]) { $1 }
}

@MainActor final class FakeBackend: Backend {
    var environment: [String: String]
    var grants: [Permission: Bool]
    var talkKey = TalkKey.standard
    var savedHandsFreeSpeechMode: String?
    var preparePlansEarly = false
    var recordsSessions = false
    var savedProvider: String?
    var savedModel: String?
    var savedEffort: String?
    var savedLocalPort: String?
    var savedLocalModel: String?
    var savedLocalCoordinates: String?
    var detectedCoordinates = CoordinateSpace.pixels
    var visionError: Error?
    var liveError: Error?
    var holdLive = false
    var holdPermission: Permission?
    var holdVision = false
    /// What macOS says is refused without being asked.
    var refusedBySystem: Set<Permission> = []

    private(set) var permissionCalls: [(Permission, Bool)] = []
    private(set) var settingsOpened: [Permission] = []
    private(set) var visionCalls = 0
    private(set) var primedModels: [String] = []
    private(set) var liveRequests: [LiveRequest] = []
    private(set) var callbacks: [LiveCallbacks] = []
    private(set) var runs: [FakeLiveRun] = []
    /// Replaces the fake session with one built by the test.
    var makeRun: (() -> LiveRun)?
    private var pending: CheckedContinuation<Void, Never>?
    private var pendingPermission: CheckedContinuation<Void, Never>?
    private var pendingVision: [CheckedContinuation<Error?, Never>] = []
    private final class CancelCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }
    private let visionCancelCounter = CancelCounter()
    var cancelledVisionChecks: Int { visionCancelCounter.count }

    init(environment: [String: String] = [:], grants: [Permission: Bool] = [:]) {
        self.environment = environment
        self.grants = grants
    }

    /// The Keychain, in memory.
    var keychain: String?
    private(set) var keyReads = 0
    func savedKey() -> String? { keyReads += 1; return keychain }
    func saveKey(_ key: String) { keychain = key }
    func deleteKey() { keychain = nil }

    var isHoldingLive: Bool { pending != nil }

    func releaseLive() {
        pending?.resume()
        pending = nil
    }

    var isHoldingPermission: Bool { pendingPermission != nil }
    var heldVisionChecks: Int { pendingVision.count }

    func releasePermission() {
        holdPermission = nil
        pendingPermission?.resume()
        pendingPermission = nil
    }

    /// Answers the oldest held check.
    func releaseVision(_ error: Error? = nil) {
        pendingVision.removeFirst().resume(returning: error)
    }

    func check(_ permission: Permission, request: Bool) async -> Bool {
        permissionCalls.append((permission, request))
        if holdPermission == permission { await withCheckedContinuation { pendingPermission = $0 } }
        return grants[permission] ?? false
    }

    func isRefused(_ permission: Permission) -> Bool { refusedBySystem.contains(permission) }

    func openSettings(for permission: Permission) { settingsOpened.append(permission) }

    func checkVision(_ config: ProviderConfig) async throws -> CoordinateSpace {
        visionCalls += 1
        if holdVision {
            let counter = visionCancelCounter
            let error: Error? = await withTaskCancellationHandler {
                await withCheckedContinuation { pendingVision.append($0) }
            } onCancel: {
                counter.increment()
            }
            if let error { throw error }
        }
        if let visionError { throw visionError }
        return detectedCoordinates
    }

    func prime(_ config: ProviderConfig) { primedModels.append(config.model) }

    func makeLive(_ request: LiveRequest, callbacks: LiveCallbacks) async throws -> LiveRun {
        liveRequests.append(request)
        self.callbacks.append(callbacks)
        if holdLive { await withCheckedContinuation { pending = $0 } }
        if let liveError { throw liveError }
        if let makeRun { return makeRun() }
        let run = FakeLiveRun()
        runs.append(run)
        return run
    }
}

/// Lets queued main-queue work, such as session callbacks, run before checking results.
@MainActor func drainMain() async {
    for _ in 0..<3 {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        await Task.yield()
    }
}

/// A model already through Connect a Model and the vision check, with screen access granted.
@MainActor func connectedModel(_ backend: FakeBackend) async -> AppModel {
    let model = AppModel(backend: backend)
    model.draft.key = "test-key"
    await model.verifyModel()
    return model
}
