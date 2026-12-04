import Foundation

public struct ChatThread: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public var title: String
    public var isGroup: Bool
    public var participants: [AgentContact]
    public var activeIssueId: String?
    public var unreadCount: Int
    public var lastActivityAt: Date

    public var primaryAgent: AgentContact? {
        participants.first
    }

    public var hasRunningAgent: Bool {
        participants.contains { $0.status == .running }
    }

    public var hasWaitingReview: Bool {
        participants.contains { $0.status == .waitingReview }
    }

    public init(
        id: String,
        title: String,
        isGroup: Bool,
        participants: [AgentContact],
        activeIssueId: String? = nil,
        unreadCount: Int = 0,
        lastActivityAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.isGroup = isGroup
        self.participants = participants
        self.activeIssueId = activeIssueId
        self.unreadCount = unreadCount
        self.lastActivityAt = lastActivityAt
    }
}
