import Foundation
import LiveBrain
import MacDesktop
import Providers
import SkySteerCore

/// What the talk key means for the app.
enum TalkKeyEvent: Sendable {
    /// Of the microphone that is open while the key is held.
    case voice(VoiceStatus)
    case toggleHandsFree
    /// The user held the key, but macOS has not allowed the microphone.
    case needsMicrophone
    /// Voice is not available for the active model provider.
    case unavailable
    case failed(Error)
}

/// Speaks for the talk key: the microphone is open only while it is held. If it is allowed, a connection for transcription
/// is kept ready meanwhile, except while hands-free has its own. Input is held on the thread of the monitor; the microphone
/// opens off the main thread, so also while that is busy.
final class HoldToTalk: @unchecked Sendable {
    private let input: VoiceInput
    private let speech: HeldSpeech
    private let mayListen: @Sendable () -> Bool
    private let log: LiveRunLog?
    private let notify: @Sendable (TalkKeyEvent) -> Void
    private enum Work {
        case gesture(TalkGesture, at: Double, ticket: Int?), handOver(CheckedContinuation<Void, Never>), keepReady
    }
    private let queue = AsyncStream<Work>.makeStream()
    private let lock = NSLock()
    /// The request that turned hands-free on. Its microphone hears everything, so the key opens no second one.
    private var handsFree: Int?
    private var worker: Task<Void, Never>?

    init(input: VoiceInput, speech: HeldSpeech, mayListen: @escaping @Sendable () -> Bool, log: LiveRunLog?,
         notify: @escaping @Sendable (TalkKeyEvent) -> Void) {
        (self.input, self.speech, self.mayListen, self.log, self.notify) = (input, speech, mayListen, log, notify)
        let stream = queue.stream
        worker = Task.detached { [weak self] in
            var isOpen = false
            for await work in stream {
                switch work {
                case .gesture(let gesture, let at, let ticket):
                    guard let self else { return }
                    isOpen = await self.handle(gesture, at: at, ticket: ticket, isOpen: isOpen)
                case .handOver(let done):
                    await input.retire()
                    isOpen = false
                    done.resume()
                case .keepReady:
                    guard let self else { return }
                    if !self.isHandsFree { await input.keepReady(if: self.mayListen) }
                }
            }
        }
        queue.continuation.yield(.keepReady)
    }

    /// Called on the thread of the input monitor. Nothing is sent to the Mac from here on, however long the microphone
    /// and the connection take. Whether the microphone is allowed is looked up later, as that can wait for macOS.
    func take(_ gesture: TalkGesture) {
        let ticket = lock.withLock { gesture == .pressed && handsFree == nil ? speech.hold() : nil }
        queue.continuation.yield(.gesture(gesture, at: nowMs(), ticket: ticket))
    }

    /// From here on the key opens nothing. Returns once the microphone it had is closed, in order with every press
    /// before. A sentence let go of is still delivered.
    func handOver(to request: Int) async {
        reserveHandsFree(request)
        await retireForHandsFree()
    }

    func reserveHandsFree(_ request: Int) {
        lock.withLock { if handsFree.map({ request > $0 }) ?? true { handsFree = request } }
    }

    func retireForHandsFree() async {
        await withCheckedContinuation { done in
            if case .enqueued = queue.continuation.yield(.handOver(done)) { return }
            done.resume()
        }
    }
    /// Its microphone is closed.
    func handsFreeEnded(_ request: Int) {
        let ended = lock.withLock { () -> Bool in
            guard request == handsFree else { return false }
            handsFree = nil
            return true
        }
        if ended { queue.continuation.yield(.keepReady) }
    }
    private var isHandsFree: Bool { lock.withLock { handsFree != nil } }

    /// Returns whether the microphone is open for the key.
    private func handle(_ gesture: TalkGesture, at time: Double, ticket: Int?, isOpen: Bool) async -> Bool {
        switch gesture {
        case .pressed:
            guard let ticket else { return false }
            guard !isHandsFree, mayListen() else {
                speech.heardNothing(ticket: ticket)
                return false
            }
            log?.write("talk_pressed", at: time)
            speech.prepare(ticket)
            // A press that never got as far as a sentence.
            defer { speech.releasePrepared() }
            do { try await input.start(continuous: false) } catch {
                notify(.failed(error))
                return false
            }
            // Turned on while this microphone was opening.
            guard isHandsFree else { return true }
            await input.cancelSpeaking()
        case .released:
            if isOpen {
                log?.write("talk_released", at: time)
                await input.finishSpeaking()
            } else if !isHandsFree, !mayListen() {
                // Only a real hold asks: the key is also part of everyday shortcuts.
                notify(.needsMicrophone)
            }
        case .tapped, .doubleTapped, .cancelled:
            if isOpen {
                log?.write("talk_cancelled", at: time)
                await input.cancelSpeaking()
            }
            if gesture == .doubleTapped { notify(.toggleHandsFree) }
        }
        return false
    }

    func close() async {
        // Presses still waiting open nothing.
        lock.withLock { handsFree = .max }
        queue.continuation.finish()
        await worker?.value
        await input.abort()
    }
}

/// The way of held speech to the brain. Closing hands-free closes only its own microphone's way.
final class HeldSpeech: SpeechTarget, @unchecked Sendable {
    private let bridge: LiveBridge
    private let log: LiveRunLog?
    private let lock = NSLock()
    private var prepared: Int?
    init(bridge: LiveBridge, log: LiveRunLog?) { (self.bridge, self.log) = (bridge, log) }

    var speechTicket: Int { bridge.speechTicket }
    func hold() -> Int? { bridge.holdForSpeech(byKey: true) }
    /// The next sentence belongs to the hold its press has already taken.
    func prepare(_ ticket: Int) { lock.withLock { prepared = ticket } }
    func releasePrepared() { if let ticket = takePrepared() { heardNothing(ticket: ticket) } }
    private func takePrepared() -> Int? {
        lock.withLock {
            defer { prepared = nil }
            return prepared
        }
    }

    func holdForSpeech() -> Int? { takePrepared() ?? hold() }
    func stop(_ reason: String, ticket: Int?) { bridge.stop(reason, ticket: ticket, byKey: true) }
    func holdAgain(ticket: Int?) -> Int? { bridge.holdAgain(ticket: ticket, byKey: true) }
    func heardNothing(ticket: Int?) { bridge.heardNothing(ticket: ticket, byKey: true) }
    func submit(_ text: String, stillSpeaking: Bool, ticket: Int?) -> Bool {
        log?.write("talk_final")
        return bridge.submit(text, ticket: ticket, byKey: true)
    }
}
