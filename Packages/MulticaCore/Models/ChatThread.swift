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

public extension Array where Element == ChatThread {
    /// `ChatThread` has no lead flag, so the Lead Agent thread is inferred: the first 1:1
    /// thread whose agent id or name mentions "lead", else the first 1:1 thread.
    var leadThread: ChatThread? {
        let direct = filter { !$0.isGroup }
        return direct.first { thread in
            guard let agent = thread.primaryAgent else { return false }
            return agent.id.localizedCaseInsensitiveContains("lead")
                || agent.name.localizedCaseInsensitiveContains("lead")
        } ?? direct.first
    }
}
