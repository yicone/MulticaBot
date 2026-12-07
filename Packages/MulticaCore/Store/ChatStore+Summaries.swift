import Foundation

/// A run and where it stands, for surfaces outside the conversation: the macOS menu bar,
/// iOS Live Activities, and notifications.
public struct RunActivitySnapshot: Identifiable, Sendable, Hashable {
    public enum Phase: String, Sendable, Hashable, Codable {
        case running
        /// The run finished and its review gate is waiting for a decision.
        case waitingReview
        case finished
    }

    public let runId: String
    public let threadId: String
    public let runMessageId: UUID
    public let threadTitle: String
    public let agentName: String
    public let agentSymbol: String
    /// The issue under review once a gate exists for this run.
    public let issueId: String?
    /// The gate title, else the request that started the run, else the thread title.
    public let taskTitle: String
    public let currentStep: String
    public let elapsedSeconds: Int
    public let phase: Phase
    public let reviewMessageId: UUID?
    /// The status of this run's review gate, when it has one.
    public let reviewDecision: ReviewDecision?

    public var id: String { "\(threadId)/\(runId)" }

    /// How the run ended: what was decided on its review, or plain completion when it had
    /// none. Nil while the run is going or its review is still waiting.
    public var outcome: RunActivityOutcome? {
        guard phase == .finished else { return nil }
        return reviewDecision.flatMap(RunActivityOutcome.init(reviewDecision:)) ?? .completed
    }

    public var stage: RunActivityStage {
        switch phase {
        case .running: return .running
        case .waitingReview: return .waitingReview
        case .finished: return RunActivityStage(outcome: outcome ?? .completed)
        }
    }
}

/// A review gate that is waiting for a decision.
public struct PendingReviewSummary: Identifiable, Sendable, Hashable {
    public let threadId: String
    public let messageId: UUID
    public let threadTitle: String
    public let issueId: String
    public let title: String
    public let summary: String
    public let filesChanged: Int
    public let additions: Int
    public let deletions: Int
    public let createdAt: Date

    public var id: UUID { messageId }
}

public extension ChatStore {
    /// Every run across threads, newest first, with its lifecycle phase (revision-cached).
    var runActivitySnapshots: [RunActivitySnapshot] {
        let _ = (threads.count, messagesByThread.count, summaryRevision)
        if let cached = cachedRunActivitySnapshots, cached.revision == leadDispatchDataRevision {
            return cached.items
        }
        let computed = threads
            .flatMap { thread in
                Self.snapshots(
                    in: thread,
                    messages: messages(for: thread.id),
                    lookupAgent: { self.lookupAgent(byId: $0) }
                )
            }
            .sorted { $0.createdAt > $1.createdAt }
            .map(\.snapshot)
        cachedRunActivitySnapshots = (leadDispatchDataRevision, computed)
        return computed
    }

    /// Runs that are still executing.
    var activeRuns: [RunActivitySnapshot] {
        runActivitySnapshots.filter { $0.phase == .running }
    }

    /// Pending review gates across threads, newest first (revision-cached).
    var pendingReviews: [PendingReviewSummary] {
        let _ = (threads.count, messagesByThread.count, summaryRevision)
        if let cached = cachedPendingReviews, cached.revision == leadDispatchDataRevision {
            return cached.items
        }
        let computed = threads
            .flatMap { thread in
                messages(for: thread.id).compactMap { item -> PendingReviewSummary? in
                    guard case .reviewGate(
                        let issueId,
                        let title,
                        let filesChanged,
                        let additions,
                        let deletions,
                        let summary,
                        let status
                    ) = item.content, status == .pending else {
                        return nil
                    }
                    return PendingReviewSummary(
                        threadId: thread.id,
                        messageId: item.id,
                        threadTitle: thread.title,
                        issueId: issueId,
                        title: title,
                        summary: summary,
                        filesChanged: filesChanged,
                        additions: additions,
                        deletions: deletions,
                        createdAt: item.createdAt
                    )
                }
            }
            .sorted { $0.createdAt > $1.createdAt }
        cachedPendingReviews = (leadDispatchDataRevision, computed)
        return computed
    }

    /// The default Lead Agent thread that quick dispatch targets.
    var leadThread: ChatThread? {
        threads.leadThread
    }

    /// Sends `prompt` to the Lead Agent thread without waiting for the run to finish.
    /// Returns the thread it went to, or nil when there is no thread or the prompt is empty.
    @discardableResult
    func dispatchQuickTask(_ prompt: String) -> ChatThread? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let target = leadThread ?? selectedThread ?? threads.first else {
            return nil
        }
        Task {
            await sendPrompt(trimmed, in: target.id)
        }
        return target
    }

    /// Applies a review decision by issue id, for callers that do not hold the card's
    /// message id (notification actions, the menu bar). Falls back to a direct service
    /// call when the gate is not loaded. Returns whether the decision was accepted.
    @discardableResult
    func resolveReview(
        issueId: String,
        in threadId: String? = nil,
        decision: ReviewDecision,
        comment: String? = nil
    ) async -> Bool {
        let candidateThreadIds = threadId.map { [$0] } ?? threads.map(\.id)
        for candidate in candidateThreadIds {
            guard let item = messages(for: candidate).last(where: { item in
                if case .reviewGate(let existingIssueId, _, _, _, _, _, _) = item.content {
                    return existingIssueId == issueId
                }
                return false
            }) else {
                continue
            }

            switch decision {
            case .approved:
                await approveReview(messageId: item.id, in: candidate)
            case .rejected:
                await rejectReview(messageId: item.id, in: candidate, reason: comment)
            case .changesRequested:
                await requestChanges(messageId: item.id, in: candidate, comment: comment)
            case .pending:
                return false
            }
            return reviewStatus(messageId: item.id, in: candidate) == decision
        }

        guard decision != .pending else { return false }
        return await submitReviewDecisionWithoutCard(
            decision,
            forIssueId: issueId,
            in: threadId ?? "",
            comment: comment
        )
    }

    private func reviewStatus(messageId: UUID, in threadId: String) -> ReviewDecision? {
        guard let item = messages(for: threadId).first(where: { $0.id == messageId }),
              case .reviewGate(_, _, _, _, _, _, let status) = item.content else {
            return nil
        }
        return status
    }

    private struct DatedSnapshot {
        let snapshot: RunActivitySnapshot
        let createdAt: Date
    }

    /// A run owns the first review gate that follows it, up to the next run.
    private static func snapshots(
        in thread: ChatThread,
        messages: [ChatMessageItem],
        lookupAgent: (String) -> AgentContact?
    ) -> [DatedSnapshot] {
        var result: [DatedSnapshot] = []
        var lastPrompt: String?

        for (index, item) in messages.enumerated() {
            if case .userPrompt(let text, _) = item.content, !text.isEmpty {
                lastPrompt = text
                continue
            }
            guard case .liveRunStatus(let runId, let currentStep, let elapsedSeconds, _, let isCompleted) = item.content else {
                continue
            }

            var gate: (messageId: UUID, issueId: String, title: String, status: ReviewDecision)?
            for later in messages[(index + 1)...] {
                if case .liveRunStatus = later.content {
                    break
                }
                if case .reviewGate(let issueId, let title, _, _, _, _, let status) = later.content {
                    gate = (later.id, issueId, title, status)
                    break
                }
            }

            let phase: RunActivitySnapshot.Phase
            if !isCompleted {
                phase = .running
            } else if gate?.status == .pending {
                phase = .waitingReview
            } else {
                phase = .finished
            }

            let agent = AgentContact.resolveAgent(
                senderAgentId: item.senderAgentId,
                in: thread,
                lookup: lookupAgent
            )
            let resolvedAgentName = AgentContact.resolveDisplayName(
                senderAgentId: item.senderAgentId,
                explicitSenderName: item.senderName,
                in: thread,
                lookup: lookupAgent
            )
            result.append(
                DatedSnapshot(
                    snapshot: RunActivitySnapshot(
                        runId: runId,
                        threadId: thread.id,
                        runMessageId: item.id,
                        threadTitle: thread.title,
                        agentName: resolvedAgentName ?? thread.title,
                        agentSymbol: agent?.avatarSymbol ?? "sparkles",
                        issueId: gate?.issueId,
                        taskTitle: gate?.title ?? lastPrompt ?? thread.title,
                        currentStep: currentStep,
                        elapsedSeconds: elapsedSeconds,
                        phase: phase,
                        reviewMessageId: gate?.messageId,
                        reviewDecision: gate?.status
                    ),
                    createdAt: item.createdAt
                )
            )
        }
        return result
    }
}
