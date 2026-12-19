import Foundation

/// The caller holds one token per opt-in semantic input stream. It is never reused after revocation.
package struct IncrementalSession: Equatable, Sendable {
    private let id = UUID()
    init() {}
}

package enum IncrementalInstruction: Sendable {
    case append(String)
    /// Replaces the active instruction and every append still waiting. Already posted input is part of the context.
    case correct(String)
    case cancel
}

package struct IncrementalTiming: Sendable {
    package enum Stage: Sendable {
        case accepted
        /// Each planner turn, including verification. Use the earliest timestamp per sequence for initial latency.
        case plannerRequest
        /// First real post of each command that hands off input. Use the earliest per sequence for first input latency.
        case inputHandoff
    }
    package let stage: Stage
    package let sequence: Int
    /// Milliseconds on the same monotonic clock as the LiveBrain trace.
    package let at: Double
}
