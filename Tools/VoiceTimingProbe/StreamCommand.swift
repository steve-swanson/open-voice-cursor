import Foundation
import LiveBrain

extension VoiceTimingProbe {
    @MainActor
    static func runContinuous(_ arguments: [String]) async {
        guard let options = StreamOptions(arguments) else {
            print("usage: VoiceTimingProbe --check-stream [--mode baseline|live|decisions|all] [--gap-ms 0|500] [--planner deterministic]")
            print("       VoiceTimingProbe --live-stream [--mode baseline|live|decisions|all] [--gap-ms 0|500] [--planner openai|deterministic] [--trials 1...20]")
            exit(2)
        }
        let key = options.live ? ProcessInfo.processInfo.environment["OPENAI_API_KEY"] : nil
        if options.live && (key?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            print("result=unable_to_measure reason=missing_key")
            exit(2)
        }

        do {
            let stimulus = try await ContinuousStimulus.render(gapMilliseconds: options.gap)
            let frame = try ProbeFrame()
            let planner = options.actualPlanner ? LiveOptions().model : "deterministic"
            var offlinePassed = true
            for mode in options.modes {
                let voice = options.live ? (mode == .baseline ? "gpt-transcribe" : "gpt-live-1.2") : "scripted"
                print("mode=\(mode.rawValue) voice=\(voice) planner=\(planner) trials=\(options.trials) gap_ms=\(stimulus.gapMilliseconds) sample_rate=\(Signal.sampleRate) clause_frames=\(zip(stimulus.starts, stimulus.ends).map { String(($1 - $0) / 2) }.joined(separator: ","))")
                for number in 1...options.trials {
                    let trial = try await ContinuousTrial.run(stimulus, frame: frame, mode: mode, voiceKey: key,
                                                              actualPlanner: options.actualPlanner)
                    print(trial.evidence.line(trial: number, actualPlanner: options.actualPlanner, stimulus: stimulus, playback: trial.playback, audio: trial.audio))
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
    case baseline, live, decisions
}

struct StreamOptions {
    let live: Bool
    var actualPlanner: Bool
    var trials = 1
    var gap = 0
    var modes: [StreamMode]

    init?(_ arguments: [String]) {
        guard let command = arguments.first, ["--check-stream", "--live-stream"].contains(command) else { return nil }
        live = command == "--live-stream"
        modes = live ? [.baseline] : StreamMode.allCases
        actualPlanner = live
        var rest = arguments.dropFirst().makeIterator()
        var seen: Set<String> = []
        while let flag = rest.next() {
            guard seen.insert(flag).inserted, let value = rest.next() else { return nil }
            switch flag {
            case "--mode":
                if value == "all" { modes = StreamMode.allCases }
                else if let mode = StreamMode(rawValue: value) { modes = [mode] }
                else { return nil }
            case "--gap-ms" where value == "0" || value == "500":
                gap = Int(value)!
            case "--trials" where live:
                guard let count = Int(value), (1...20).contains(count) else { return nil }
                trials = count
            case "--planner" where value == "deterministic" || (live && value == "openai"):
                actualPlanner = value == "openai"
            default:
                return nil
            }
        }
    }
}
