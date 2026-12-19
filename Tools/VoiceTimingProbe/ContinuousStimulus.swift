import Foundation
import SkySteerCore

enum BrowserStep: Int, CaseIterable, Sendable {
    case newTab = 1, google, reload, zoom, previousTab

    var speech: String {
        switch self {
        case .newTab: "Open a new tab"
        case .google: "and go to Google"
        case .reload: "then reload the current page so I can see the latest version of the search page in this tab"
        case .zoom: "after that zoom in once so the words on the page are a little bigger and easier for me to read"
        case .previousTab: "finally switch back to the previous tab so I can see the page I was on before opening this one"
        }
    }

    private var label: String {
        switch self {
        case .newTab: "open a new tab"
        case .google: "go to google"
        case .reload: "reload the current page"
        case .zoom: "zoom in once"
        case .previousTab: "switch back to the previous tab"
        }
    }

    // Fixed stimulus labels for scoring and the offline planner. Live voice and planning receive the original words.
    static func words(in text: String) -> [Substring] { text.lowercased().split { !$0.isLetter && !$0.isNumber } }

    static func labels(in text: String) -> [Self] {
        let words = words(in: text)
        let labels = allCases.map { ($0, $0.label.split(separator: " ")) }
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
        }
    }

    var completionKey: KeyChord {
        switch self {
        case .newTab: KeyChord("cmd+t")!
        case .google: KeyChord("return")!
        case .reload: KeyChord("cmd+r")!
        case .zoom: KeyChord("cmd+plus")!
        case .previousTab: KeyChord("ctrl+shift+tab")!
        }
    }
}

struct ContinuousStimulus: Sendable {
    let segments: [Data]
    let starts: [Int]
    let ends: [Int]
    let gapMilliseconds: Int

    init(clauses: [Data], gapMilliseconds: Int, leadMilliseconds: Int = 250, tailMilliseconds: Int = 4_000) {
        precondition(clauses.count == BrowserStep.allCases.count && clauses.allSatisfy { !$0.isEmpty && $0.count.isMultiple(of: 2) })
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
    static func render(gapMilliseconds: Int) async throws -> Self {
        let renderer = SpeechRenderer()
        var clauses: [Data] = []
        for step in BrowserStep.allCases {
            clauses.append(try await renderer.render(step.speech))
        }
        return Self(clauses: clauses, gapMilliseconds: gapMilliseconds)
    }

    func playback() -> PairedAudio {
        PairedAudio(segments: segments, firstEndBytes: ends[0], secondStartBytes: starts[1])
    }
}
