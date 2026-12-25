import Foundation

/// One Multica issue comment thread: a root comment plus every reply under it.
public struct IssueCommentThread: Identifiable, Equatable, Sendable, Hashable {
    public var id: String { rootCommentId }
    public let rootCommentId: String
    public let rootMessageId: UUID
    /// Agent that authored the root comment. Nil when a person started the thread.
    public let initiatorAgentId: String?
    public let initiatorName: String?
    public let initiatorIsAgent: Bool
    public let lastActivityAt: Date
    public let messageIds: [UUID]

    public init(
        rootCommentId: String,
        rootMessageId: UUID,
        initiatorAgentId: String?,
        initiatorName: String?,
        initiatorIsAgent: Bool,
        lastActivityAt: Date,
        messageIds: [UUID]
    ) {
        self.rootCommentId = rootCommentId
        self.rootMessageId = rootMessageId
        self.initiatorAgentId = initiatorAgentId
        self.initiatorName = initiatorName
        self.initiatorIsAgent = initiatorIsAgent
        self.lastActivityAt = lastActivityAt
        self.messageIds = messageIds
    }
}

/// Composer target for an issue comment.
public enum IssueReplyTarget: Equatable, Sendable, Hashable {
    /// Post a new top-level comment. Does not carry `parent_id`.
    case newThread
    /// Reply inside an existing thread. `parent_id` is that thread's root comment.
    case thread(rootCommentId: String)
}

/// Groups issue comments into threads and chooses the default reply target.
public enum IssueCommentThreads: Sendable {
    public static func isIssueComment(_ item: ChatMessageItem) -> Bool {
        guard item.sourceCommentId != nil else { return false }
        switch item.content {
        case .userPrompt, .agentText:
            return true
        default:
            return false
        }
    }

    /// Threads in root-comment order. Replies stay with their root even when they arrived later.
    public static func threads(in messages: [ChatMessageItem]) -> [IssueCommentThread] {
        let comments = messages.filter(isIssueComment)
        guard !comments.isEmpty else { return [] }

        var byCommentId: [String: ChatMessageItem] = [:]
        for item in comments {
            if let id = item.sourceCommentId {
                byCommentId[id] = item
            }
        }

        func rootId(for item: ChatMessageItem) -> String? {
            guard var current = item.sourceCommentId else { return nil }
            var guardCount = 0
            while guardCount < 32 {
                guard let parent = byCommentId[current]?.parentCommentId, !parent.isEmpty else {
                    return current
                }
                if byCommentId[parent] == nil {
                    // Parent fell outside the loaded window; treat the known ancestor as the root.
                    return parent
                }
                current = parent
                guardCount += 1
            }
            return current
        }

        var grouped: [String: [ChatMessageItem]] = [:]
        var rootOrder: [String] = []
        for item in comments {
            guard let root = rootId(for: item) else { continue }
            if grouped[root] == nil {
                rootOrder.append(root)
                grouped[root] = []
            }
            grouped[root, default: []].append(item)
        }

        return rootOrder.compactMap { root in
            guard let members = grouped[root], !members.isEmpty else { return nil }
            let ordered = members.sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            let rootItem = byCommentId[root] ?? ordered[0]
            let initiatorIsAgent: Bool = {
                if case .agentText = rootItem.content { return true }
                return rootItem.senderAgentId != nil
            }()
            return IssueCommentThread(
                rootCommentId: root,
                rootMessageId: rootItem.id,
                initiatorAgentId: initiatorIsAgent ? rootItem.senderAgentId : nil,
                initiatorName: initiatorIsAgent ? rootItem.senderName : nil,
                initiatorIsAgent: initiatorIsAgent,
                lastActivityAt: ordered.map(\.createdAt).max() ?? rootItem.createdAt,
                messageIds: ordered.map(\.id)
            )
        }
    }

    /// Most recently active thread whose root comment was posted by an agent.
    public static func defaultReplyTarget(in messages: [ChatMessageItem]) -> IssueReplyTarget {
        let agentThreads = threads(in: messages).filter(\.initiatorIsAgent)
        guard let latest = agentThreads.max(by: { lhs, rhs in
            if lhs.lastActivityAt != rhs.lastActivityAt {
                return lhs.lastActivityAt < rhs.lastActivityAt
            }
            return lhs.rootCommentId < rhs.rootCommentId
        }) else {
            return .newThread
        }
        return .thread(rootCommentId: latest.rootCommentId)
    }

    public static func parentCommentId(for target: IssueReplyTarget) -> String? {
        switch target {
        case .newThread:
            return nil
        case .thread(let rootCommentId):
            return rootCommentId
        }
    }

    /// Keeps non-comment rows in time order, and emits each comment thread as one block
    /// at the position of its first comment.
    public static func groupedTimeline(_ messages: [ChatMessageItem]) -> [ChatMessageItem] {
        let commentThreads = threads(in: messages)
        guard !commentThreads.isEmpty else { return messages }

        var membersByRoot: [String: [ChatMessageItem]] = [:]
        var rootByMessageId: [UUID: String] = [:]
        let byId = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        for thread in commentThreads {
            let members = thread.messageIds.compactMap { byId[$0] }
            membersByRoot[thread.rootCommentId] = members
            for id in thread.messageIds {
                rootByMessageId[id] = thread.rootCommentId
            }
        }

        var emittedRoots = Set<String>()
        var result: [ChatMessageItem] = []
        result.reserveCapacity(messages.count)
        for item in messages {
            if let root = rootByMessageId[item.id] {
                if emittedRoots.insert(root).inserted {
                    result.append(contentsOf: membersByRoot[root] ?? [item])
                }
                continue
            }
            result.append(item)
        }
        return result
    }

    public static func thread(containing messageId: UUID, in messages: [ChatMessageItem]) -> IssueCommentThread? {
        threads(in: messages).first { $0.messageIds.contains(messageId) }
    }
}
