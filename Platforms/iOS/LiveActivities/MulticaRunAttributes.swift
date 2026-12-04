#if os(iOS)
import ActivityKit
import Foundation
import MulticaCore

/// Live Activity attributes for one Multica agent run, shown on the Lock Screen and in the
/// Dynamic Island (SPEC.md §5.1).
///
/// Compiled into both the app, which starts and updates the activity, and the Widget
/// Extension, which renders it. Beyond Foundation and ActivityKit it uses only the stage
/// and outcome types from MulticaCore, which hold the status wording.
public struct MulticaRunAttributes: ActivityAttributes, Sendable {
    public struct ContentState: Codable, Hashable, Sendable {
        public enum Phase: String, Codable, Hashable, Sendable {
            case running
            /// The run produced a review gate that is waiting for a decision (`in_review`).
            case waitingReview
            case completed
        }

        public var phase: Phase
        /// The command or step the agent is on.
        public var currentStep: String
        /// When the run started, so the elapsed time ticks without an update per second.
        public var startedAt: Date
        /// Elapsed time frozen once the run is no longer running.
        public var elapsedSeconds: Int
        /// The issue under review, once the run has produced one.
        public var issueId: String?
        /// How the run ended, once `phase` is `completed`. Optional so that the state of an
        /// activity started by an earlier build still decodes.
        public var outcome: RunActivityOutcome?

        public init(
            phase: Phase,
            currentStep: String,
            startedAt: Date,
            elapsedSeconds: Int,
            issueId: String? = nil,
            outcome: RunActivityOutcome? = nil
        ) {
            self.phase = phase
            self.currentStep = currentStep
            self.startedAt = startedAt
            self.elapsedSeconds = elapsedSeconds
            self.issueId = issueId
            self.outcome = outcome
        }

        /// What the activity shows: the phase, and for an ended run its outcome.
        public var stage: RunActivityStage {
            switch phase {
            case .running: return .running
            case .waitingReview: return .waitingReview
            case .completed: return RunActivityStage(outcome: outcome ?? .completed)
            }
        }
    }

    public let runId: String
    public let threadId: String
    /// The issue title once known, else the request that started the run.
    public let taskTitle: String
    public let agentName: String
    /// SF Symbol name of the agent's avatar.
    public let agentSymbol: String

    public init(
        runId: String,
        threadId: String,
        taskTitle: String,
        agentName: String,
        agentSymbol: String
    ) {
        self.runId = runId
        self.threadId = threadId
        self.taskTitle = taskTitle
        self.agentName = agentName
        self.agentSymbol = agentSymbol
    }

    /// Where a tap on the activity lands: the review's diff once there is one to decide on,
    /// else the run's thread. Matches the `multicabot://` links `ShellDeepLink` parses.
    public func deepLink(for state: ContentState) -> URL? {
        var components = URLComponents()
        components.scheme = "multicabot"
        components.queryItems = [URLQueryItem(name: "thread", value: threadId)]

        if state.phase == .waitingReview, let issueId = state.issueId {
            components.host = "review"
            components.path = "/\(issueId)"
        } else {
            components.host = "run"
            components.path = "/\(runId)"
        }
        return components.url
    }
}
#endif
