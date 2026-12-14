import Foundation

/// Semantic role of a node inside the 「会话目录」 outline tree.
public enum ConversationOutlineNodeKind: String, Codable, Sendable, Hashable {
    case userTurn
    case agentUpdate
    case runMilestone
    case reviewGate
    case blocker
    case systemEvent
}

/// Lightweight avatar descriptor displayed on parent and child outline rows.
public struct ConversationOutlineAvatar: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let isUser: Bool
    public let symbol: String
    public let avatarUrl: String?
    public let avatarEmoji: String?

    public init(
        id: String,
        name: String,
        isUser: Bool,
        symbol: String,
        avatarUrl: String? = nil,
        avatarEmoji: String? = nil
    ) {
        self.id = id
        self.name = name
        self.isUser = isUser
        self.symbol = symbol
        self.avatarUrl = avatarUrl
        self.avatarEmoji = avatarEmoji
    }

    public static let user = ConversationOutlineAvatar(
        id: "user",
        name: "你",
        isUser: true,
        symbol: "person.fill"
    )
}

/// A nested Agent progress / milestone / conclusion child node beneath a parent user turn.
public struct ConversationOutlineChildNode: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let messageId: UUID
    public let messageIndex: Int
    public let summary: String
    public let kind: ConversationOutlineNodeKind
    public let agentId: String?
    public let avatar: ConversationOutlineAvatar
    public let createdAt: Date
    public let relativeTimeText: String
    public let normalizedPosition: Double

    public init(
        messageId: UUID,
        messageIndex: Int,
        summary: String,
        kind: ConversationOutlineNodeKind,
        agentId: String? = nil,
        avatar: ConversationOutlineAvatar,
        createdAt: Date,
        relativeTimeText: String,
        normalizedPosition: Double
    ) {
        self.id = messageId
        self.messageId = messageId
        self.messageIndex = messageIndex
        self.summary = summary
        self.kind = kind
        self.agentId = agentId
        self.avatar = avatar
        self.createdAt = createdAt
        self.relativeTimeText = relativeTimeText
        self.normalizedPosition = normalizedPosition
    }
}

/// A top-level turn node (typically a user prompt/instruction, or an initial Issue root)
/// with nested Agent updates and participating avatars shown on the trailing edge.
public struct ConversationOutlineParentNode: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let messageId: UUID
    public let messageIndex: Int
    public let title: String
    public let kind: ConversationOutlineNodeKind
    public let createdAt: Date
    public let relativeTimeText: String
    public let participantAvatars: [ConversationOutlineAvatar]
    public let children: [ConversationOutlineChildNode]
    public let normalizedPosition: Double

    public init(
        messageId: UUID,
        messageIndex: Int,
        title: String,
        kind: ConversationOutlineNodeKind,
        createdAt: Date,
        relativeTimeText: String,
        participantAvatars: [ConversationOutlineAvatar],
        children: [ConversationOutlineChildNode],
        normalizedPosition: Double
    ) {
        self.id = messageId
        self.messageId = messageId
        self.messageIndex = messageIndex
        self.title = title
        self.kind = kind
        self.createdAt = createdAt
        self.relativeTimeText = relativeTimeText
        self.participantAvatars = participantAvatars
        self.children = children
        self.normalizedPosition = normalizedPosition
    }
}

/// Flat minimap tick entry mapping each outline node to its normalized vertical position (`0...1`).
public struct ConversationOutlineTick: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let messageId: UUID
    public let messageIndex: Int
    public let isParent: Bool
    public let normalizedPosition: Double

    public init(
        messageId: UUID,
        messageIndex: Int,
        isParent: Bool,
        normalizedPosition: Double
    ) {
        self.id = messageId
        self.messageId = messageId
        self.messageIndex = messageIndex
        self.isParent = isParent
        self.normalizedPosition = normalizedPosition
    }
}

/// Extracted conversation outline with hierarchical parent/child nodes, flat minimap ticks,
/// and deterministic active-node / position lookup helpers.
public struct ConversationOutline: Equatable, Sendable {
    public let sessionTitle: String
    public let parents: [ConversationOutlineParentNode]
    public let ticks: [ConversationOutlineTick]
    private let messageIndexByNodeId: [UUID: Int]

    public init(
        sessionTitle: String,
        parents: [ConversationOutlineParentNode],
        ticks: [ConversationOutlineTick]
    ) {
        self.sessionTitle = sessionTitle
        self.parents = parents
        self.ticks = ticks
        var indexMap: [UUID: Int] = [:]
        indexMap.reserveCapacity(ticks.count)
        for tick in ticks {
            indexMap[tick.messageId] = tick.messageIndex
        }
        self.messageIndexByNodeId = indexMap
    }

    public static func empty(sessionTitle: String = "") -> ConversationOutline {
        ConversationOutline(sessionTitle: sessionTitle, parents: [], ticks: [])
    }

    public var isEmpty: Bool {
        parents.isEmpty
    }

    public var totalNodeCount: Int {
        ticks.count
    }

    public func contains(nodeId: UUID) -> Bool {
        messageIndexByNodeId[nodeId] != nil
    }

    public func messageIndex(forNodeId nodeId: UUID) -> Int? {
        messageIndexByNodeId[nodeId]
    }

    public func normalizedPosition(forNodeId nodeId: UUID) -> Double? {
        ticks.first(where: { $0.messageId == nodeId })?.normalizedPosition
    }

    /// Resolves the active outline node for a target message index (e.g. derived from scroll offset).
    /// Picks the latest outline node at or before `messageIndex`, falling back to the first node
    /// when `messageIndex` precedes the first outline anchor.
    public func activeNodeId(forMessageIndex messageIndex: Int) -> UUID? {
        guard !ticks.isEmpty else { return nil }
        var candidate: ConversationOutlineTick?
        for tick in ticks {
            if tick.messageIndex <= messageIndex {
                candidate = tick
            } else {
                break
            }
        }
        return (candidate ?? ticks.first)?.messageId
    }

    /// Resolves the active outline node from a normalized scroll progress `0.0...1.0` over the
    /// currently mounted message slice `visibleWindowRange` (e.g. `MessageWindow.visibleRange(of:)`).
    public func activeNodeId(
        scrollProgress: Double,
        visibleWindowRange: Range<Int>
    ) -> UUID? {
        guard !ticks.isEmpty else { return nil }
        guard !visibleWindowRange.isEmpty else { return ticks.last?.messageId }
        let clamped = min(1.0, max(0.0, scrollProgress))
        let span = max(0, visibleWindowRange.count - 1)
        let estimatedIndex = visibleWindowRange.lowerBound + Int((clamped * Double(span)).rounded())
        return activeNodeId(forMessageIndex: estimatedIndex)
    }

    /// Resolves the active outline node given a set of currently visible message IDs.
    /// Prefers the topmost visible outline node in chronological order; if none of the visible
    /// messages are themselves outline nodes, maps from the first visible message's index.
    public func activeNodeId(
        forVisibleMessageIds visibleIds: Set<UUID>,
        orderedMessageIds: [UUID]
    ) -> UUID? {
        guard !ticks.isEmpty else { return nil }
        guard !visibleIds.isEmpty else { return ticks.last?.messageId }

        if let firstVisibleTick = ticks.first(where: { visibleIds.contains($0.messageId) }) {
            return firstVisibleTick.messageId
        }

        if let firstVisibleIndex = orderedMessageIds.firstIndex(where: { visibleIds.contains($0) }) {
            return activeNodeId(forMessageIndex: firstVisibleIndex)
        }
        return ticks.last?.messageId
    }
}

/// Pure, deterministic outline extractor handling both Direct Chats and Issue threads.
public enum ConversationOutlineExtractor: Sendable {
    private static let maxSummaryLength = 88

    /// Builds a structured `ConversationOutline` from a thread's raw chronological `messages`.
    /// Skips empty/noise rows while preserving user turns, Agent updates, run milestones,
    /// review gates, blockers, and meaningful webhook/wakeup events.
    public static func extract(
        sessionTitle: String,
        messages: [ChatMessageItem],
        thread: ChatThread? = nil,
        resolveAgent: ((String) -> AgentContact?)? = nil,
        referenceDate: Date = Date()
    ) -> ConversationOutline {
        let cleanSessionTitle = sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !messages.isEmpty else {
            return .empty(sessionTitle: cleanSessionTitle)
        }

        struct MutableParent {
            let messageId: UUID
            let messageIndex: Int
            let title: String
            let kind: ConversationOutlineNodeKind
            let createdAt: Date
            let relativeTimeText: String
            let normalizedPosition: Double
            let includesUser: Bool
            var initialAgentAvatar: ConversationOutlineAvatar?
            var children: [ConversationOutlineChildNode]
        }

        var mutableParents: [MutableParent] = []
        let totalCount = messages.count

        func position(for index: Int) -> Double {
            guard totalCount > 1 else { return 0.5 }
            return min(1.0, max(0.0, Double(index) / Double(totalCount - 1)))
        }

        func relativeTime(for date: Date) -> String {
            RelativeTimeFormatter.string(from: date, relativeTo: referenceDate)
        }

        func resolveOutlineAvatar(for item: ChatMessageItem) -> ConversationOutlineAvatar {
            let resolvedAgent: AgentContact? = {
                if let thread {
                    return AgentContact.resolveAgent(
                        senderAgentId: item.senderAgentId,
                        in: thread,
                        lookup: { resolveAgent?($0) }
                    )
                }
                if let senderId = item.senderAgentId {
                    return resolveAgent?(senderId)
                }
                return nil
            }()

            if let resolvedAgent {
                return ConversationOutlineAvatar(
                    id: "agent:\(resolvedAgent.id)",
                    name: resolvedAgent.name,
                    isUser: false,
                    symbol: resolvedAgent.avatarSymbol,
                    avatarUrl: resolvedAgent.avatarUrl,
                    avatarEmoji: resolvedAgent.avatarEmoji
                )
            }

            let fallbackName = item.senderName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (fallbackName?.isEmpty == false) ? fallbackName! : "Agent"
            let id = item.senderAgentId ?? "agent:\(name.lowercased())"
            return ConversationOutlineAvatar(
                id: id,
                name: name,
                isUser: false,
                symbol: "sparkles"
            )
        }

        for (index, item) in messages.enumerated() {
            switch item.content {
            case .userPrompt(let text, let attachments):
                let parentTitle: String
                let kind: ConversationOutlineNodeKind
                let includesUser: Bool

                if attachments.isEmpty,
                   let webhook = MessageRenderCache.shared.webhookEnvelope(for: text) {
                    let summary = singleLineSummary("Webhook · \(webhook.source): \(webhook.summary)")
                    guard !summary.isEmpty else { continue }
                    parentTitle = summary
                    kind = .systemEvent
                    includesUser = false
                } else {
                    let plain = singleLineSummary(MessageRenderCache.shared.plainPreviewText(for: text))
                    if !plain.isEmpty {
                        parentTitle = plain
                    } else if !attachments.isEmpty {
                        parentTitle = "\(attachments.count) 个附件"
                    } else {
                        continue
                    }
                    kind = .userTurn
                    includesUser = true
                }

                mutableParents.append(
                    MutableParent(
                        messageId: item.id,
                        messageIndex: index,
                        title: parentTitle,
                        kind: kind,
                        createdAt: item.createdAt,
                        relativeTimeText: relativeTime(for: item.createdAt),
                        normalizedPosition: position(for: index),
                        includesUser: includesUser,
                        initialAgentAvatar: nil,
                        children: []
                    )
                )

            case .agentText(let markdown, let isStreaming):
                let plain = singleLineSummary(
                    isStreaming
                        ? MessageRenderCache.stripInlineMarkdownToSingleLine(markdown)
                        : MessageRenderCache.shared.plainPreviewText(for: markdown)
                )
                let summary: String
                if !plain.isEmpty {
                    summary = plain
                } else if isStreaming {
                    summary = "正在生成回复…"
                } else {
                    continue
                }

                let avatar = resolveOutlineAvatar(for: item)
                if mutableParents.isEmpty {
                    mutableParents.append(
                        MutableParent(
                            messageId: item.id,
                            messageIndex: index,
                            title: summary,
                            kind: .agentUpdate,
                            createdAt: item.createdAt,
                            relativeTimeText: relativeTime(for: item.createdAt),
                            normalizedPosition: position(for: index),
                            includesUser: false,
                            initialAgentAvatar: avatar,
                            children: []
                        )
                    )
                } else {
                    let child = ConversationOutlineChildNode(
                        messageId: item.id,
                        messageIndex: index,
                        summary: summary,
                        kind: .agentUpdate,
                        agentId: item.senderAgentId,
                        avatar: avatar,
                        createdAt: item.createdAt,
                        relativeTimeText: relativeTime(for: item.createdAt),
                        normalizedPosition: position(for: index)
                    )
                    mutableParents[mutableParents.count - 1].children.append(child)
                }

            case .liveRunStatus(_, let currentStep, _, _, let isCompleted):
                let cleanStep = singleLineSummary(currentStep)
                guard !cleanStep.isEmpty else { continue }
                let summary = isCompleted ? cleanStep : "执行中 · \(cleanStep)"
                let avatar = resolveOutlineAvatar(for: item)

                if mutableParents.isEmpty {
                    mutableParents.append(
                        MutableParent(
                            messageId: item.id,
                            messageIndex: index,
                            title: summary,
                            kind: .runMilestone,
                            createdAt: item.createdAt,
                            relativeTimeText: relativeTime(for: item.createdAt),
                            normalizedPosition: position(for: index),
                            includesUser: false,
                            initialAgentAvatar: avatar,
                            children: []
                        )
                    )
                } else {
                    let child = ConversationOutlineChildNode(
                        messageId: item.id,
                        messageIndex: index,
                        summary: summary,
                        kind: .runMilestone,
                        agentId: item.senderAgentId,
                        avatar: avatar,
                        createdAt: item.createdAt,
                        relativeTimeText: relativeTime(for: item.createdAt),
                        normalizedPosition: position(for: index)
                    )
                    mutableParents[mutableParents.count - 1].children.append(child)
                }

            case .reviewGate(_, let title, _, _, _, _, let status):
                let cleanTitle = singleLineSummary(title)
                guard !cleanTitle.isEmpty else { continue }
                let prefix: String
                switch status {
                case .pending: prefix = "待审查"
                case .approved: prefix = "已通过"
                case .changesRequested: prefix = "请求修改"
                case .rejected: prefix = "已拒绝"
                }
                let summary = "\(prefix) · \(cleanTitle)"
                let avatar = resolveOutlineAvatar(for: item)

                if mutableParents.isEmpty {
                    mutableParents.append(
                        MutableParent(
                            messageId: item.id,
                            messageIndex: index,
                            title: summary,
                            kind: .reviewGate,
                            createdAt: item.createdAt,
                            relativeTimeText: relativeTime(for: item.createdAt),
                            normalizedPosition: position(for: index),
                            includesUser: false,
                            initialAgentAvatar: avatar,
                            children: []
                        )
                    )
                } else {
                    let child = ConversationOutlineChildNode(
                        messageId: item.id,
                        messageIndex: index,
                        summary: summary,
                        kind: .reviewGate,
                        agentId: item.senderAgentId,
                        avatar: avatar,
                        createdAt: item.createdAt,
                        relativeTimeText: relativeTime(for: item.createdAt),
                        normalizedPosition: position(for: index)
                    )
                    mutableParents[mutableParents.count - 1].children.append(child)
                }

            case .blockerQuestion(_, let prompt, _, let selectedOption):
                let cleanPrompt = singleLineSummary(MessageRenderCache.shared.plainPreviewText(for: prompt))
                guard !cleanPrompt.isEmpty else { continue }
                let summary = (selectedOption == nil ? "待决定 · " : "已回复 · ") + cleanPrompt
                let avatar = resolveOutlineAvatar(for: item)

                if mutableParents.isEmpty {
                    mutableParents.append(
                        MutableParent(
                            messageId: item.id,
                            messageIndex: index,
                            title: summary,
                            kind: .blocker,
                            createdAt: item.createdAt,
                            relativeTimeText: relativeTime(for: item.createdAt),
                            normalizedPosition: position(for: index),
                            includesUser: false,
                            initialAgentAvatar: avatar,
                            children: []
                        )
                    )
                } else {
                    let child = ConversationOutlineChildNode(
                        messageId: item.id,
                        messageIndex: index,
                        summary: summary,
                        kind: .blocker,
                        agentId: item.senderAgentId,
                        avatar: avatar,
                        createdAt: item.createdAt,
                        relativeTimeText: relativeTime(for: item.createdAt),
                        normalizedPosition: position(for: index)
                    )
                    mutableParents[mutableParents.count - 1].children.append(child)
                }

            case .wakeupDivider(_, let title):
                let cleanTitle = singleLineSummary(title ?? "")
                guard !cleanTitle.isEmpty else { continue }
                let summary = "回调唤醒 · \(cleanTitle)"
                mutableParents.append(
                    MutableParent(
                        messageId: item.id,
                        messageIndex: index,
                        title: summary,
                        kind: .systemEvent,
                        createdAt: item.createdAt,
                        relativeTimeText: relativeTime(for: item.createdAt),
                        normalizedPosition: position(for: index),
                        includesUser: false,
                        initialAgentAvatar: nil,
                        children: []
                    )
                )
            }
        }

        var parents: [ConversationOutlineParentNode] = []
        var ticks: [ConversationOutlineTick] = []
        parents.reserveCapacity(mutableParents.count)

        for entry in mutableParents {
            var avatars: [ConversationOutlineAvatar] = []
            var seenAvatarIds = Set<String>()

            if let initial = entry.initialAgentAvatar, seenAvatarIds.insert(initial.id).inserted {
                avatars.append(initial)
            }
            for child in entry.children {
                if seenAvatarIds.insert(child.avatar.id).inserted {
                    avatars.append(child.avatar)
                    if avatars.count >= 3 { break }
                }
            }
            if entry.includesUser, seenAvatarIds.insert(ConversationOutlineAvatar.user.id).inserted {
                avatars.append(.user)
            }

            let parent = ConversationOutlineParentNode(
                messageId: entry.messageId,
                messageIndex: entry.messageIndex,
                title: entry.title,
                kind: entry.kind,
                createdAt: entry.createdAt,
                relativeTimeText: entry.relativeTimeText,
                participantAvatars: avatars,
                children: entry.children,
                normalizedPosition: entry.normalizedPosition
            )
            parents.append(parent)
            ticks.append(
                ConversationOutlineTick(
                    messageId: parent.messageId,
                    messageIndex: parent.messageIndex,
                    isParent: true,
                    normalizedPosition: parent.normalizedPosition
                )
            )
            for child in parent.children {
                ticks.append(
                    ConversationOutlineTick(
                        messageId: child.messageId,
                        messageIndex: child.messageIndex,
                        isParent: false,
                        normalizedPosition: child.normalizedPosition
                    )
                )
            }
        }

        return ConversationOutline(
            sessionTitle: cleanSessionTitle,
            parents: parents,
            ticks: ticks
        )
    }

    private static func singleLineSummary(_ raw: String) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "" }
        if collapsed.count <= maxSummaryLength {
            return collapsed
        }
        return String(collapsed.prefix(maxSummaryLength - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }
}
