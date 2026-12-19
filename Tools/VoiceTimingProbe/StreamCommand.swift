import Foundation
import LiveBrain

extension VoiceTimingProbe {
    @MainActor
    static func runContinuous(_ arguments: [String]) async {
        guard let options = StreamOptions(arguments) else {
            print("usage: VoiceTimingProbe --check-stream [--gap-ms 0|500] or --live-stream [--gap-ms 0|500] [--trials 1...20] [--planner openai|deterministic]")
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
            let voice = options.live ? "gpt-transcribe" : "scripted"
            let planner = options.actualPlanner ? LiveOptions().model : "deterministic"
            print("mode=baseline voice=\(voice) planner=\(planner) trials=\(options.trials) gap_ms=\(stimulus.gapMilliseconds) sample_rate=\(Signal.sampleRate) clause_frames=\(zip(stimulus.starts, stimulus.ends).map { String(($1 - $0) / 2) }.joined(separator: ","))")
            var offlinePassed = true
            for number in 1...options.trials {
                let trial = try await ContinuousTrial.run(stimulus, frame: frame, voiceKey: key, actualPlanner: options.actualPlanner)
                print(trial.evidence.line(trial: number, stimulus: stimulus, playback: trial.playback, audio: trial.audio))
                offlinePassed = offlinePassed && trial.offlinePassed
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

private struct StreamOptions {
    let live: Bool
    var actualPlanner: Bool
    var trials = 1
    var gap = 0

    init?(_ arguments: [String]) {
        live = arguments.first == "--live-stream"
        actualPlanner = live
        var rest = arguments.dropFirst().makeIterator()
        var seen: Set<String> = []
        while let flag = rest.next() {
            guard seen.insert(flag).inserted, let value = rest.next() else { return nil }
            switch flag {
            case "--gap-ms" where value == "0" || value == "500":
                gap = Int(value)!
            case "--trials" where live:
                guard let count = Int(value), (1...20).contains(count) else { return nil }
                trials = count
            case "--planner" where live && (value == "openai" || value == "deterministic"):
                actualPlanner = value == "openai"
            default:
                return nil
            }
        }
    }
}
