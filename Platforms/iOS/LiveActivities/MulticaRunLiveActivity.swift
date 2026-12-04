#if os(iOS)
#if canImport(ActivityKit)
import ActivityKit
import Foundation

/// Live Activity attributes for tracking active Multica agent runs on Dynamic Island
/// and the iOS Lock Screen (SPEC.md §5.1).
///
/// TODO: Step 4 - Build the `WidgetConfiguration` / `ActivityConfiguration` UI
/// in the iOS Widget Extension target and wire SSE updates to `Activity.update`.
public struct MulticaRunAttributes: ActivityAttributes, Sendable {
    public struct ContentState: Codable, Hashable, Sendable {
        public var currentStep: String
        public var elapsedSeconds: Int
        public var isWaitingReview: Bool
        public var isCompleted: Bool

        public init(
            currentStep: String,
            elapsedSeconds: Int,
            isWaitingReview: Bool = false,
            isCompleted: Bool = false
        ) {
            self.currentStep = currentStep
            self.elapsedSeconds = elapsedSeconds
            self.isWaitingReview = isWaitingReview
            self.isCompleted = isCompleted
        }
    }

    public let runId: String
    public let issueId: String
    public let issueTitle: String
    public let agentName: String

    public init(
        runId: String,
        issueId: String,
        issueTitle: String,
        agentName: String
    ) {
        self.runId = runId
        self.issueId = issueId
        self.issueTitle = issueTitle
        self.agentName = agentName
    }
}
#endif
#endif
