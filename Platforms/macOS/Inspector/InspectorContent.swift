#if os(macOS)
import Foundation
import MulticaCore

/// What the Inspector shows for an `InspectorTarget`, resolved against live store data:
/// the tapped run or review gate plus its sibling in the same thread, so the Diff and log
/// tabs both have content and a streaming run keeps updating while it is inspected.
struct InspectorContent {
    struct RunLog: Equatable {
        let runId: String
        let currentStep: String
        let elapsedSeconds: Int
        let logs: [String]
        let isLive: Bool
    }

    var title = "检视器"
    var subtitle: String?
    var review: ReviewDiffContext?
    var run: RunLog?

    @MainActor
    init(target: InspectorTarget?, chatStore: ChatStore) {
        guard let target else { return }
        let messages = chatStore.messages(for: target.threadId)

        var runItem: ChatMessageItem?
        var reviewItem: ChatMessageItem?

        switch target {
        case .run(_, let messageId):
            guard let index = messages.firstIndex(where: { $0.id == messageId }) else { return }
            runItem = messages[index]
            reviewItem = messages[index...].first(where: \.isReviewGate)
        case .review(_, let messageId):
            guard let index = messages.firstIndex(where: { $0.id == messageId }) else { return }
            reviewItem = messages[index]
            runItem = messages[...index].last(where: \.isLiveRun)
        }

        if let runItem, case .liveRunStatus(let runId, let currentStep, let elapsedSeconds, let logs, let isCompleted) = runItem.content {
            run = RunLog(
                runId: runId,
                currentStep: currentStep,
                elapsedSeconds: elapsedSeconds,
                logs: logs,
                isLive: !isCompleted
            )
            if case .run = target {
                title = "Run \(runId)"
                subtitle = currentStep
            }
        }

        if let reviewItem, let context = ReviewDiffContext(item: reviewItem, threadId: target.threadId) {
            review = context
            if case .review = target {
                title = context.issueId
                subtitle = context.title
            }
        }
    }
}

private extension ChatMessageItem {
    var isReviewGate: Bool {
        if case .reviewGate = content { return true }
        return false
    }

    var isLiveRun: Bool {
        if case .liveRunStatus = content { return true }
        return false
    }
}
#endif
