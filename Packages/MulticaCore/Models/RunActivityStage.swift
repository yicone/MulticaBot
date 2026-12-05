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

    /// Ultra-compact status text for the Dynamic Island compact trailing slot, where only
    /// high-attention stages carry text next to their glyph.
    public var compactLabel: String? {
        switch self {
        case .waitingReview: return "审批"
        case .running, .completed, .approved, .changesRequested, .rejected: return nil
        }
    }

    /// Descriptive accessibility label for icon-only Dynamic Island `minimal` presentations.
    public func minimalAccessibilityLabel(agentName: String) -> String {
        let trimmed = agentName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return label }
        return "\(trimmed)，\(label)"
    }

    /// Compact elapsed duration string (`m:ss` or `h:mm:ss`) shared by Dynamic Island and Lock Screen.
    public static func elapsedString(seconds: Int) -> String {
        let clamped = max(0, seconds)
        return clamped < 3600
            ? String(format: "%d:%02d", clamped / 60, clamped % 60)
            : String(format: "%d:%02d:%02d", clamped / 3600, (clamped % 3600) / 60, clamped % 60)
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

/// Priority, eligibility, and dismissal rules for concurrent iOS Live Activities.
/// Kept in `MulticaCore` so concurrent-run behaviour is verified by `swift test`.
public enum RunLiveActivityPolicy {
    public enum DismissalStrategy: Sendable, Equatable {
        case immediate
        case afterDelay(TimeInterval)
    }

    /// Base relevance score bands. Each active band reserves `[base, base + 49]` so a
    /// `waitingReview` run strictly outranks any `running` run, which strictly outranks
    /// any ended run, regardless of tie-breaking order.
    public static let waitingReviewBaseScore: Double = 100
    public static let runningBaseScore: Double = 50
    public static let endedBaseScore: Double = 0
    public static let maxTierBonus: Int = 49

    public static func relevanceScore(for stage: RunActivityStage, priorityRank: Int = 0) -> Double {
        let bonus = Double(min(max(0, priorityRank), maxTierBonus))
        switch stage {
        case .waitingReview:
            return waitingReviewBaseScore + bonus
        case .running:
            return runningBaseScore + bonus
        case .completed, .approved, .changesRequested, .rejected:
            return endedBaseScore
        }
    }

    /// Computes deterministic per-run relevance scores for a list of snapshots ordered
    /// newest-first (as returned by `ChatStore.runActivitySnapshots`).
    ///
    /// - Any `.waitingReview` snapshot scores in `[100, 149]`, strictly above every
    ///   `.running` snapshot (`[50, 99]`), so a secondary running task never steals focus
    ///   from a review gate awaiting user action.
    /// - Within the same stage, newer snapshots receive a slightly higher rank so ordering
    ///   between two concurrent runs in the same stage is deterministic.
    public static func relevanceScores(for snapshots: [RunActivitySnapshot]) -> [String: Double] {
        var scores: [String: Double] = [:]
        let total = snapshots.count
        for (index, snapshot) in snapshots.enumerated() {
            // Earlier index = newer snapshot = higher rank within its stage tier.
            let recencyRank = max(0, total - 1 - index)
            scores[snapshot.id] = relevanceScore(for: snapshot.stage, priorityRank: recencyRank)
        }
        return scores
    }

    /// Whether a snapshot should start a new Live Activity.
    /// Both `.running` and newly-arrived `.waitingReview` runs qualify (protecting runs
    /// that reached review while the app was briefly backgrounded), while pre-existing
    /// baseline runs and already-tracked runs are skipped.
    public static func shouldStartActivity(
        for snapshot: RunActivitySnapshot,
        baselineKeys: Set<String>,
        trackedKeys: Set<String>
    ) -> Bool {
        guard !baselineKeys.contains(snapshot.id), !trackedKeys.contains(snapshot.id) else {
            return false
        }
        switch snapshot.phase {
        case .running, .waitingReview:
            return true
        case .finished:
            return false
        }
    }

    /// When another active or waiting-review activity remains tracked, dismiss the finished
    /// activity immediately so it cannot stack on top of and obscure the remaining run.
    public static func dismissalStrategy(
        remainingActiveCount: Int,
        defaultDelay: TimeInterval = 120
    ) -> DismissalStrategy {
        remainingActiveCount == 0 ? .afterDelay(defaultDelay) : .immediate
    }
}
