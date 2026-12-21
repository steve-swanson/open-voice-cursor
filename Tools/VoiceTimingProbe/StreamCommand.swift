import Foundation
import LiveBrain
import Providers

extension VoiceTimingProbe {
    @MainActor
    static func runContinuous(_ arguments: [String]) async {
        guard let options = StreamOptions(arguments) else {
            print("usage: VoiceTimingProbe --check-stream [--scenario five|short] [--mode baseline|live|decisions|fast|all] [--gap-ms 0|500] [--planner deterministic]")
            print("       VoiceTimingProbe --live-stream [--scenario five|short] [--mode baseline|live|decisions|fast|all] [--gap-ms 0|500] [--planner openai|deterministic] [--trials 1...20]")
            print("       VoiceTimingProbe --live-stream --scenario short --mode live|decisions|fast --planner openai-short [--gap-ms 0|500]")
            print("       Add --connected to --scenario short with --gap-ms 0 to synthesize one utterance [--pace 0.2|0.5].")
            print("       Add --prepare to short continuous trials. Live preparation requires --planner openai-short.")
            exit(2)
        }
        let key = options.live ? ProcessInfo.processInfo.environment["OPENAI_API_KEY"] : nil
        if options.live && (key?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            print("result=unable_to_measure reason=missing_key")
            exit(2)
        }

        do {
            let stimulus = try await ContinuousStimulus.render(gapMilliseconds: options.gap, scenario: options.scenario,
                                                               connected: options.connected, pace: options.pace)
            let frame = try ProbeFrame(simulateNavigation: options.multiStepPlanner)
            let planner = options.actualPlanner ? LiveOptions().model : "deterministic"
            var offlinePassed = true
            for mode in options.modes {
                let voice = options.live ? mode.voiceModel : "scripted"
                let scenario = options.scenario == .short ? " scenario=short" : ""
                let shape = stimulus.connected
                    ? " connected=true pace=\(options.pace ?? SpeechRenderer.defaultPace) timing_origin=followup_1_word_onset" : ""
                let preparation = options.prepare ? " prepare=true paid_preparation_cap=\(options.live ? "6" : "-")" : ""
                let unit = stimulus.connected ? "onset_window_frames" : "clause_frames"
                print("mode=\(mode.rawValue) voice=\(voice) planner=\(planner) trials=\(options.trials) gap_ms=\(stimulus.gapMilliseconds) sample_rate=\(Signal.sampleRate) \(unit)=\(zip(stimulus.starts, stimulus.ends).map { String(($1 - $0) / 2) }.joined(separator: ","))\(scenario)\(shape)\(preparation)")
                for number in 1...options.trials {
                    let trial = try await ContinuousTrial.run(stimulus, frame: frame, mode: mode, voiceKey: key,
                                                              actualPlanner: options.actualPlanner, multiStepPlanner: options.multiStepPlanner,
                                                              prepare: options.prepare)
                    print(trial.evidence.line(trial: number, plannerBudget: options.plannerBudget,
                                              stimulus: stimulus, playback: trial.playback, audio: trial.audio))
                    offlinePassed = offlinePassed && trial.offlinePassed
                }
            }
            if !options.live {
                print("stream_check=\(offlinePassed ? "ok" : "failed")")
                if !offlinePassed { exit(1) }
            }
        } catch {
            let reason = (error as? AudioFailure)?.rawValue ?? "setup_failed"
            print("result=unable_to_measure reason=\(reason)")
            exit(1)
        }
    }
}

enum StreamMode: String, CaseIterable, Sendable {
    case baseline, live, decisions, fast

    static let comparison: [Self] = [.baseline, .live, .decisions]

    var transportMode: ContinuousVoiceInput.TransportMode? {
        switch self {
        case .baseline: nil
        case .live: .live
        case .decisions: .liveWithDecisions
        case .fast: .minimalDelay
        }
    }

    var voiceModel: String {
        switch self {
        case .baseline: "gpt-transcribe"
        case .live, .decisions: "gpt-live-1.2"
        case .fast: "gpt-live-transcribe"
        }
    }
}

struct StreamOptions {
    let live: Bool
    var actualPlanner: Bool
    var multiStepPlanner = false
    var plannerBudget: Int? { actualPlanner ? (multiStepPlanner ? ProbePlanner.shortBudget : 1) : nil }
    var trials = 1
    var gap = 0
    var scenario: StreamScenario = .five
    var connected = false
    var pace: Float?
    var prepare = false
    var modes: [StreamMode]

    init?(_ arguments: [String]) {
        guard let command = arguments.first, ["--check-stream", "--live-stream"].contains(command) else { return nil }
        live = command == "--live-stream"
        modes = live ? [.baseline] : StreamMode.comparison
        actualPlanner = live
        var rest = arguments.dropFirst().makeIterator()
        var seen: Set<String> = []
        while let flag = rest.next() {
            guard seen.insert(flag).inserted else { return nil }
            if flag == "--connected" {
                connected = true
                continue
            }
            if flag == "--prepare" {
                prepare = true
                continue
            }
            guard let value = rest.next() else { return nil }
            switch flag {
            case "--mode":
                if value == "all" { modes = StreamMode.comparison }
                else if let mode = StreamMode(rawValue: value) { modes = [mode] }
                else { return nil }
            case "--gap-ms" where value == "0" || value == "500":
                gap = Int(value)!
            case "--scenario":
                guard let scenario = StreamScenario(rawValue: value) else { return nil }
                self.scenario = scenario
            case "--pace" where value == "0.2" || value == "0.5":
                pace = Float(value)
            case "--trials" where live:
                guard let count = Int(value), (1...20).contains(count) else { return nil }
                trials = count
            case "--planner" where value == "deterministic" || (live && ["openai", "openai-short"].contains(value)):
                actualPlanner = value != "deterministic"
                multiStepPlanner = value == "openai-short"
            default:
                return nil
            }
        }
        guard !connected || (scenario == .short && gap == 0) else { return nil }
        guard pace == nil || connected else { return nil }
        guard !prepare || (scenario == .short && modes.count == 1 && modes[0] != .baseline && (!live || multiStepPlanner)) else {
            return nil
        }
        guard !multiStepPlanner || (scenario == .short && trials == 1 && modes.count == 1 && modes[0] != .baseline) else {
            return nil
        }
    }
}
