import Foundation

public enum ReviewDecision: String, Codable, Sendable, Hashable, CaseIterable {
    case pending
    case approved
    case changesRequested
    case rejected

    public var isResolved: Bool {
        self != .pending
    }

    public var displayLabel: String {
        switch self {
        case .pending:
            return "Pending Review"
        case .approved:
            return "Approved"
        case .changesRequested:
            return "Changes Requested"
        case .rejected:
            return "Rejected"
        }
    }
}

/// Polymorphic message item rendered inside a conversation stream.
///
/// Wraps a stable `id` and metadata around `Content` so streaming updates,
/// elapsed-time ticks, and review status transitions mutate cleanly in-place
/// without breaking SwiftUI list identity.
public struct ChatMessageItem: Identifiable, Codable, Sendable, Hashable {
    public enum Content: Codable, Sendable, Hashable {
        case userPrompt(text: String, attachments: [URL])
        case agentText(markdown: String, isStreaming: Bool)
        case liveRunStatus(
            runId: String,
            currentStep: String,
            elapsedSeconds: Int,
            logs: [String],
            isCompleted: Bool
        )
        case reviewGate(
            issueId: String,
            title: String,
            filesChanged: Int,
            additions: Int,
            deletions: Int,
            summary: String,
            status: ReviewDecision
        )
        case blockerQuestion(
            issueId: String,
            prompt: String,
            options: [String],
            selectedOption: String?
        )
        case wakeupDivider(
            wakeupId: String?,
            title: String?
        )
    }

    public let id: UUID
    public var createdAt: Date
    public var senderAgentId: String?
    public var senderName: String?
    public var content: Content
    public var messageKind: ChatMessageKind?
    public var taskId: String?
    public var wakeupId: String?
    public var quickActions: [ChatQuickAction]?
    /// Multica issue comment id. Nil for chat messages, the issue description, and local cards.
    public var sourceCommentId: String?
    /// Direct parent comment id. Nil for a thread root.
    public var parentCommentId: String?

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        senderAgentId: String? = nil,
        senderName: String? = nil,
        content: Content,
        messageKind: ChatMessageKind? = nil,
        taskId: String? = nil,
        wakeupId: String? = nil,
        quickActions: [ChatQuickAction]? = nil,
        sourceCommentId: String? = nil,
        parentCommentId: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.senderAgentId = senderAgentId
        self.senderName = senderName
        self.content = content
        self.messageKind = messageKind
        self.taskId = taskId
        self.wakeupId = wakeupId
        self.quickActions = quickActions
        self.sourceCommentId = sourceCommentId
        self.parentCommentId = parentCommentId
    }

    public static func userPrompt(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        text: String,
        attachments: [URL] = [],
        messageKind: ChatMessageKind? = nil,
        taskId: String? = nil,
        wakeupId: String? = nil,
        sourceCommentId: String? = nil,
        parentCommentId: String? = nil
    ) -> ChatMessageItem {
        ChatMessageItem(
            id: id,
            createdAt: createdAt,
            senderAgentId: nil,
            senderName: "You",
            content: .userPrompt(text: text, attachments: attachments),
            messageKind: messageKind,
            taskId: taskId,
            wakeupId: wakeupId,
            sourceCommentId: sourceCommentId,
            parentCommentId: parentCommentId
        )
    }

    public static func agentText(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        senderAgentId: String? = nil,
        senderName: String? = nil,
        markdown: String,
        isStreaming: Bool = false,
        messageKind: ChatMessageKind? = nil,
        taskId: String? = nil,
        wakeupId: String? = nil,
        quickActions: [ChatQuickAction]? = nil,
        sourceCommentId: String? = nil,
        parentCommentId: String? = nil
    ) -> ChatMessageItem {
        ChatMessageItem(
            id: id,
            createdAt: createdAt,
            senderAgentId: senderAgentId,
            senderName: senderName,
            content: .agentText(markdown: markdown, isStreaming: isStreaming),
            messageKind: messageKind,
            taskId: taskId,
            wakeupId: wakeupId,
            quickActions: quickActions,
            sourceCommentId: sourceCommentId,
            parentCommentId: parentCommentId
        )
    }

    public static func wakeupDivider(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        wakeupId: String?,
        title: String? = nil,
        taskId: String? = nil
    ) -> ChatMessageItem {
        ChatMessageItem(
            id: id,
            createdAt: createdAt,
            senderAgentId: nil,
            senderName: nil,
            content: .wakeupDivider(wakeupId: wakeupId, title: title),
            messageKind: .wakeup,
            taskId: taskId,
            wakeupId: wakeupId
        )
    }

    public static func liveRunStatus(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        senderAgentId: String? = nil,
        senderName: String? = nil,
        runId: String,
        currentStep: String,
        elapsedSeconds: Int,
        logs: [String] = [],
        isCompleted: Bool = false
    ) -> ChatMessageItem {
        ChatMessageItem(
            id: id,
            createdAt: createdAt,
            senderAgentId: senderAgentId,
            senderName: senderName,
            content: .liveRunStatus(
                runId: runId,
                currentStep: currentStep,
                elapsedSeconds: elapsedSeconds,
                logs: logs,
                isCompleted: isCompleted
            )
        )
    }

    public static func reviewGate(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        senderAgentId: String? = nil,
        senderName: String? = nil,
        issueId: String,
        title: String,
        filesChanged: Int,
        additions: Int,
        deletions: Int,
        summary: String,
        status: ReviewDecision = .pending
    ) -> ChatMessageItem {
        ChatMessageItem(
            id: id,
            createdAt: createdAt,
            senderAgentId: senderAgentId,
            senderName: senderName,
            content: .reviewGate(
                issueId: issueId,
                title: title,
                filesChanged: filesChanged,
                additions: additions,
                deletions: deletions,
                summary: summary,
                status: status
            )
        )
    }

    public static func blockerQuestion(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        senderAgentId: String? = nil,
        senderName: String? = nil,
        issueId: String,
        prompt: String,
        options: [String],
        selectedOption: String? = nil
    ) -> ChatMessageItem {
        ChatMessageItem(
            id: id,
            createdAt: createdAt,
            senderAgentId: senderAgentId,
            senderName: senderName,
            content: .blockerQuestion(
                issueId: issueId,
                prompt: prompt,
                options: options,
                selectedOption: selectedOption
            )
        )
    }
}
