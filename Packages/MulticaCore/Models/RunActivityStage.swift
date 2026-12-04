import Foundation

/// How a run ended, for surfaces that keep showing it afterwards (the iOS Live Activity).
public enum RunActivityOutcome: String, Codable, Sendable, Hashable, CaseIterable {
    /// The run finished and there was no review to decide on.
    case completed
    case approved
    case changesRequested
    case rejected

    /// The outcome a decided review gives its run. A pending review has none yet.
    public init?(reviewDecision: ReviewDecision) {
        switch reviewDecision {
        case .pending: return nil
        case .approved: self = .approved
        case .changesRequested: self = .changesRequested
        case .rejected: self = .rejected
        }
    }
}

/// Where a run stands, as the one value a status surface labels: still going, waiting for
/// a review decision, or ended with an outcome.
///
/// The copy lives here rather than in the Live Activity's views so that every surface
/// words an outcome the same way and the wording is covered by the package's tests.
public enum RunActivityStage: String, Sendable, Hashable, CaseIterable {
    case running
    case waitingReview
    case completed
    case approved
    case changesRequested
    case rejected

    /// The colour role of a stage. Each surface maps it to its own palette.
    public enum Tone: String, Sendable, Hashable {
        /// Work is going on, or has gone back to the agent.
        case progress
        /// Waiting for the user.
        case attention
        case success
        case failure
    }

    public init(outcome: RunActivityOutcome) {
        switch outcome {
        case .completed: self = .completed
        case .approved: self = .approved
        case .changesRequested: self = .changesRequested
        case .rejected: self = .rejected
        }
    }

    /// Whether the run is over and the stage is its final outcome.
    public var isEnded: Bool {
        switch self {
        case .running, .waitingReview: return false
        case .completed, .approved, .changesRequested, .rejected: return true
        }
    }

    /// Short status word, shown next to the task title.
    public var label: String {
        switch self {
        case .running: return "执行中"
        case .waitingReview: return "待审批"
        case .completed: return "已完成"
        case .approved: return "已批准"
        case .changesRequested: return "已请求修改"
        case .rejected: return "已拒绝"
        }
    }

    /// SF Symbol name. Each stage has its own, so the icon-only presentations (Dynamic
    /// Island compact and minimal) tell the outcomes apart without text.
    public var symbolName: String {
        switch self {
        case .running: return "terminal"
        case .waitingReview: return "exclamationmark.bubble.fill"
        case .completed: return "checkmark.circle.fill"
        case .approved: return "checkmark.seal.fill"
        case .changesRequested: return "arrow.uturn.backward.circle.fill"
        case .rejected: return "xmark.circle.fill"
        }
    }

    public var tone: Tone {
        switch self {
        case .running, .changesRequested: return .progress
        case .waitingReview: return .attention
        case .completed, .approved: return .success
        case .rejected: return .failure
        }
    }

    /// The line under the title: the command while running, what the user should do while
    /// a review waits, and afterwards what was decided. A run that ended without a review
    /// keeps its last step, which is its result line.
    public func detail(currentStep: String, issueId: String?) -> String {
        let subject = issueId.map { "\($0) " } ?? ""
        switch self {
        case .running, .completed:
            return currentStep
        case .waitingReview:
            return issueId == nil ? "等待审批" : "\(subject)等待审批，轻点查看 Diff"
        case .approved:
            return "\(subject)已批准并合并"
        case .changesRequested:
            return "\(subject)已退回修改"
        case .rejected:
            return "\(subject)已拒绝，未合并"
        }
    }
}
