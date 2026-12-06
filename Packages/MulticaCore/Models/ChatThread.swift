import Foundation

/// Distinguishes dual-track Live conversations from Squad group chats.
public enum ChatThreadKind: String, Codable, Sendable, Hashable {
    case directChat
    case issue
    case squad
}

public struct ChatThread: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public var title: String
    public var isGroup: Bool
    public var kind: ChatThreadKind
    public var participants: [AgentContact]
    public var activeIssueId: String?
    /// Human-readable issue key (for example `MUL-42`) when `kind == .issue`.
    public var issueIdentifier: String?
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

    /// Underlying backend resource ID (`chat:<id>` -> `<id>`, `issue:<id>` -> `<id>`).
    public var backendResourceId: String {
        Self.extractResourceId(from: id)
    }

    public static let directChatIDPrefix = "chat:"
    public static let issueIDPrefix = "issue:"

    public static func directChatThreadId(sessionId: String) -> String {
        sessionId.hasPrefix(directChatIDPrefix) ? sessionId : "\(directChatIDPrefix)\(sessionId)"
    }

    public static func issueThreadId(issueId: String) -> String {
        issueId.hasPrefix(issueIDPrefix) ? issueId : "\(issueIDPrefix)\(issueId)"
    }

    public static func extractResourceId(from threadId: String) -> String {
        if threadId.hasPrefix(directChatIDPrefix) {
            return String(threadId.dropFirst(directChatIDPrefix.count))
        }
        if threadId.hasPrefix(issueIDPrefix) {
            return String(threadId.dropFirst(issueIDPrefix.count))
        }
        return threadId
    }

    public init(
        id: String,
        title: String,
        isGroup: Bool,
        kind: ChatThreadKind? = nil,
        participants: [AgentContact],
        activeIssueId: String? = nil,
        issueIdentifier: String? = nil,
        unreadCount: Int = 0,
        lastActivityAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.isGroup = isGroup
        if let kind {
            self.kind = kind
        } else if id.hasPrefix(Self.issueIDPrefix) {
            self.kind = .issue
        } else {
            self.kind = isGroup ? .squad : .directChat
        }
        self.participants = participants
        self.activeIssueId = activeIssueId
        self.issueIdentifier = issueIdentifier
        self.unreadCount = unreadCount
        self.lastActivityAt = lastActivityAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case isGroup
        case kind
        case participants
        case activeIssueId
        case issueIdentifier
        case unreadCount
        case lastActivityAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        let isGroup = try container.decode(Bool.self, forKey: .isGroup)
        self.id = id
        self.title = try container.decode(String.self, forKey: .title)
        self.isGroup = isGroup
        self.kind = try container.decodeIfPresent(ChatThreadKind.self, forKey: .kind)
            ?? (id.hasPrefix(Self.issueIDPrefix) ? .issue : (isGroup ? .squad : .directChat))
        self.participants = try container.decode([AgentContact].self, forKey: .participants)
        self.activeIssueId = try container.decodeIfPresent(String.self, forKey: .activeIssueId)
        self.issueIdentifier = try container.decodeIfPresent(String.self, forKey: .issueIdentifier)
        self.unreadCount = try container.decodeIfPresent(Int.self, forKey: .unreadCount) ?? 0
        self.lastActivityAt = try container.decodeIfPresent(Date.self, forKey: .lastActivityAt) ?? Date()
    }
}

public extension Array where Element == ChatThread {
    /// Returns all 1:1 direct chat threads belonging to a Lead/Coordinator agent
    /// (`AgentContact.isLeadAgent`, e.g. `system_key == "mika"` or Lead agent), ordered by
    /// most recent activity first. Keeping every session of the Lead agent together ensures
    /// the same agent is never split between "总调度" and "Agent 会话".
    func leadThreads(resolvingAgent: ((String) -> AgentContact?)? = nil) -> [ChatThread] {
        filter { thread in
            guard !thread.isGroup, thread.kind != .issue, let participant = thread.primaryAgent else {
                return false
            }
            let resolved = resolvingAgent?(participant.id) ?? participant
            return resolved.isLeadAgent
        }
        .sorted { $0.lastActivityAt > $1.lastActivityAt }
    }

    /// All direct chat threads for a Lead agent using embedded participant metadata.
    var leadThreads: [ChatThread] {
        leadThreads(resolvingAgent: nil)
    }

    /// Primary quick-dispatch target thread: prefers the most recent explicit Lead Agent
    /// direct chat thread, falling back to the first 1:1 direct chat thread when no Lead
    /// agent is present in the workspace.
    var leadThread: ChatThread? {
        if let lead = leadThreads.first {
            return lead
        }
        return filter { !$0.isGroup && $0.kind != .issue }.first
    }
}
