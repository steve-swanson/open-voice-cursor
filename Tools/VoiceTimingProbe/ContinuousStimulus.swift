import Foundation
import SkySteerCore

enum StreamScenario: String, Sendable {
    case five, short

    var steps: [BrowserStep] {
        switch self {
        case .five: [.newTab, .google, .reload, .zoom, .previousTab]
        case .short: [.newTab, .google, .search]
        }
    }

    func speech(for step: BrowserStep) -> String {
        switch (self, step) {
        case (.short, .newTab): "Open a new Chrome tab"
        case (.short, .google): "go to Google"
        default: step.speech
        }
    }

    var clauses: [String] { steps.map(speech(for:)) }
}

enum BrowserStep: Int, Sendable {
    case newTab = 1, google, reload, zoom, previousTab
    case search

    var speech: String {
        switch self {
        case .newTab: "Open a new tab"
        case .google: "and go to Google"
        case .reload: "then reload the current page so I can see the latest version of the search page in this tab"
        case .zoom: "after that zoom in once so the words on the page are a little bigger and easier for me to read"
        case .previousTab: "finally switch back to the previous tab so I can see the page I was on before opening this one"
        case .search: "and search for news"
        }
    }

    private var label: String {
        switch self {
        case .newTab: "open a new tab"
        case .google: "go to google"
        case .reload: "reload the current page"
        case .zoom: "zoom in once"
        case .previousTab: "switch back to the previous tab"
        case .search: "search for news"
        }
    }

    // Fixed stimulus labels for scoring and the offline planner. Live voice and planning receive the original words.
    static func words(in text: String) -> [Substring] { text.lowercased().split { !$0.isLetter && !$0.isNumber } }

    static func labels(in text: String, scenario: StreamScenario = .five) -> [Self] {
        let words = words(in: text)
        var labels = scenario.steps.map { ($0, $0.label.split(separator: " ")) }
        if scenario == .short {
            labels.append((.newTab, Self.words(in: scenario.speech(for: .newTab))))
        }
        return words.indices.compactMap { index in
            labels.first { words[index...].starts(with: $0.1) }?.0
        }
    }

    var commands: [String] {
        switch self {
        case .newTab: ["key cmd+t"]
        case .google: ["key cmd+l", "type https://www.google.com", "key return"]
        case .reload: ["key cmd+r"]
        case .zoom: ["key cmd+plus"]
        case .previousTab: ["key ctrl+shift+tab"]
        case .search: ["key cmd+l", "type news", "key return"]
        }
    }

    var completionKey: KeyChord {
        switch self {
        case .newTab: KeyChord("cmd+t")!
        case .google, .search: KeyChord("return")!
        case .reload: KeyChord("cmd+r")!
        case .zoom: KeyChord("cmd+plus")!
        case .previousTab: KeyChord("ctrl+shift+tab")!
        }
    }
}

struct ContinuousStimulus: Sendable {
    let scenario: StreamScenario
    let segments: [Data]
    let starts: [Int]
    let ends: [Int]
    let gapMilliseconds: Int
    let connected: Bool

    init(clauses: [Data], gapMilliseconds: Int, scenario: StreamScenario = .five,
         leadMilliseconds: Int = 250, tailMilliseconds: Int = 4_000, connected: Bool = false) {
        precondition(clauses.count == scenario.steps.count && clauses.allSatisfy { !$0.isEmpty && $0.count.isMultiple(of: 2) })
        precondition(!connected || (scenario == .short && gapMilliseconds == 0))
        self.scenario = scenario
        self.connected = connected
        self.gapMilliseconds = gapMilliseconds
        func silence(_ ms: Int) -> Data { Data(count: ms * Signal.bytesPerSecond / 1000) }

        var segments = [silence(leadMilliseconds)]
        var offset = segments[0].count
        var starts: [Int] = [], ends: [Int] = []
        let gap = silence(gapMilliseconds)
        for clause in clauses {
            if !starts.isEmpty, !gap.isEmpty {
                segments.append(gap)
                offset += gap.count
            }
            starts.append(offset)
            segments.append(clause)
            offset += clause.count
            ends.append(offset)
        }
        (self.segments, self.starts, self.ends) = (segments + [silence(tailMilliseconds)], starts, ends)
    }

    @MainActor
    static func render(gapMilliseconds: Int, scenario: StreamScenario = .five, connected: Bool = false,
                       pace: Float? = nil) async throws -> Self {
        let renderer = SpeechRenderer()
        if connected {
            precondition(scenario == .short && gapMilliseconds == 0)
            let utterance = "Open a new Chrome tab, go to Google, and search for news."
            let words = [("go", "go to Google"), ("and", "and search for news")].map { word, clause in
                NSRange(location: (utterance as NSString).range(of: clause).location, length: word.utf16.count)
            }
            let take = try await renderer.render(utterance, wordRanges: words, pace: pace)
            let boundaries = [0] + take.wordOnsets + [take.pcm.count]
            let pieces = zip(boundaries, boundaries.dropFirst()).map { take.pcm.subdata(in: $0..<$1) }
            return Self(clauses: pieces, gapMilliseconds: 0, scenario: .short, connected: true)
        }
        var clauses: [Data] = []
        for speech in scenario.clauses {
            clauses.append(try await renderer.render(speech))
        }
        return Self(clauses: clauses, gapMilliseconds: gapMilliseconds, scenario: scenario)
    }

    func playback() -> PairedAudio {
        PairedAudio(segments: segments, firstEndBytes: ends[0], secondStartBytes: starts[1])
    }
}
