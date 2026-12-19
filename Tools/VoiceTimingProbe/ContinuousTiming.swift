import Foundation
import LiveBrain
import Providers
import SkySteerCore

/// Adapter for the app's baseline speech tickets. The gate decides which words can enter LiveBrain.
private final class ProbeSpeechTarget: SpeechTarget, @unchecked Sendable {
    private let gate: LiveGate
    @MainActor private weak var brain: LiveBrain?

    @MainActor init(_ brain: LiveBrain) { (self.gate, self.brain) = (brain.gate, brain) }

    private func forward(_ work: @escaping @MainActor @Sendable (LiveBrain) -> Void) {
        DispatchQueue.main.async { [weak self] in
            if let brain = self?.brain { work(brain) }
        }
    }

    var speechTicket: Int { gate.ticket }
    func holdForSpeech() -> Int? { hold(gate.advance(held: true)) }

    func holdAgain(ticket: Int?) -> Int? {
        guard let next = ticket.flatMap(gate.hold(again:)) else { return nil }
        return hold(next)
    }

    private func hold(_ ticket: Int) -> Int {
        forward { $0.holdForSpeech(ticket: ticket) }
        return ticket
    }

    func submit(_ text: String, stillSpeaking: Bool, ticket: Int?) -> Bool {
        guard let ticket else { return false }
        if let next = gate.advance(from: ticket, accept: true) {
            forward { $0.hear(text: text, ticket: next) }
        } else if !gate.isDiscarded(ticket) {
            forward { $0.hearEarlier(text: text, ticket: ticket) }
        } else {
            return false
        }
        return true
    }

    func stop(_ reason: String, ticket: Int?) {
        if let stopped = ticket.flatMap(gate.stop(losing:)) {
            forward { $0.stopTask(.speechLost, advance: false, ticket: stopped) }
        }
    }

    func heardNothing(ticket: Int?) {
        if let released = ticket.flatMap(gate.release(holding:)) {
            forward { $0.resumeAfterNoise(ticket: released) }
        }
    }
}

private final class ProbeSink: InputSink, Sendable {
    let observer: StreamObserver
    let stopPlanner: (@Sendable () -> Void)?

    init(observer: StreamObserver, stopPlanner: (@Sendable () -> Void)?) {
        (self.observer, self.stopPlanner) = (observer, stopPlanner)
    }

    func perform(_ action: InputAction) throws {
        try observer.post(action, limit: stopPlanner == nil ? nil : 1)
        stopPlanner?()
    }
}

struct ContinuousTrial {
    let evidence: StreamEvidence
    let stimulus: ContinuousStimulus
    let playback: PairedAudio
    let audio: AudioMeter.Snapshot

    var offlinePassed: Bool {
        evidence.ready && !evidence.voiceClosed && evidence.reasons.isEmpty
            && evidence.deliveries.map(\.labels) == BrowserStep.allCases.map { [$0] }
            && evidence.deliveries.allSatisfy(\.accepted)
            && evidence.posts.first?.labels == [.newTab]
            && evidence.posts.flatMap(\.labels) == BrowserStep.allCases
            && evidence.posts.first.map { post in playback.timing.map {
                post.at >= $0.firstEnd && post.at < $0.origin + PairedAudio.duration(bytes: stimulus.ends.last!)
            } ?? false } == true
            && evidence.requests.first?.labels == [.newTab]
            && evidence.requests.count == evidence.sends
            && audio.bytes == playback.expectedBytes && playback.dropped == 0
    }

    @MainActor
    static func run(_ stimulus: ContinuousStimulus, frame: ProbeFrame, voiceKey: String?, actualPlanner: Bool) async throws -> Self {
        let playback = stimulus.playback()
        let observer = StreamObserver()
        let planner = try ProbePlanner(key: actualPlanner ? voiceKey : nil, observer: observer)
        let halt: (@Sendable () -> Void)?
        if actualPlanner { halt = { planner.close() } } else { halt = nil }
        var options = LiveOptions()
        if actualPlanner {
            options.maxTurns = 1
            options.maxTurnsWithNotes = 1
        }
        let brain = LiveBrain(options: options, key: "", frames: frame, desktop: ProbeDesktop(),
                              sink: ProbeSink(observer: observer, stopPlanner: halt), log: nil, onEvent: { event in
            guard !actualPlanner || observer.evidence.posts.isEmpty else { return }
            if let reason = event.reason, event.kind == .failed || event.kind == .rejected {
                observer.reason("brain_" + reason.rawValue)
            }
        }, reader: { _, _, _, _ in
            if observer.evidence.posts.isEmpty { observer.reason("planner_ws_unavailable") }
            throw ProviderError.streamEnded
        }, connect: { try planner.connect() })
        defer {
            brain.shutdown()
            planner.close()
            playback.stop()
        }

        let socket: any TranscriptionSocket
        if let voiceKey { socket = try OpenAITranscriptionSocket(apiKey: voiceKey) }
        else { socket = ScriptedTranscription(stimulus) }
        let meter = AudioMeter(socket: socket, appendType: "input_audio_buffer.append", pair: playback)
        defer { meter.close() }
        let once = ConnectionAllowance()
        let voice = VoiceInput(target: ProbeSpeechTarget(brain), audio: playback.source(.baseline), connect: {
            guard once.take() else {
                observer.reason("voice_reconnect")
                throw ProviderError.streamEnded
            }
            return meter
        }, onStatus: { _ in }, onEvent: { event in
            observer.voice(event)
            if case .connected = event { playback.baselineReady() }
        })

        brain.start()
        do {
            try await voice.start(continuous: true)
            let readyDeadline = ContinuousClock.now + .seconds(7)
            var plannerExpired = false
            while !Task.isCancelled {
                let now = ContinuousClock.now, state = observer.evidence
                if state.voiceClosed { break }
                if actualPlanner, !plannerExpired, state.posts.isEmpty, let request = state.requests.first,
                   now >= request.at + .seconds(8) {
                    plannerExpired = true
                    observer.reason("planner_timeout")
                    planner.close()
                }
                if let timing = playback.timing {
                    let allAudio = timing.origin + PairedAudio.duration(bytes: playback.expectedBytes)
                    let voiceDeadline = allAudio + .milliseconds(1500)
                    let requestDeadline = actualPlanner && state.posts.isEmpty && !plannerExpired
                        ? state.requests.first.map { $0.at + .seconds(8) } : nil
                    if voiceKey == nil, state.completed.count == BrowserStep.allCases.count,
                       meter.snapshot.bytes == playback.expectedBytes { break }
                    if now >= max(voiceDeadline, requestDeadline ?? voiceDeadline) {
                        if meter.snapshot.bytes < playback.expectedBytes { observer.reason("audio_timeout") }
                        if state.deliveries.isEmpty { observer.reason("delivery_timeout") }
                        break
                    }
                } else if now >= readyDeadline {
                    observer.reason("ready_timeout")
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        } catch {
            observer.reason("voice_" + ProviderError.from(error).code)
        }
        let report = Self(evidence: observer.evidence, stimulus: stimulus, playback: playback, audio: meter.snapshot)
        await voice.abort()
        return report
    }
}

private final class ConnectionAllowance: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false

    func take() -> Bool {
        lock.withLock {
            guard !used else { return false }
            used = true
            return true
        }
    }
}
