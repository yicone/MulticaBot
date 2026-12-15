import Foundation

/// Agent snapshot stored with a locally pinned session.
///
/// Fields match the avatar and identity data already carried by `AgentContact`
/// so a pinned row can render without the source workspace being loaded.
public struct PinnedSessionAgent: Codable, Sendable, Equatable, Hashable {
    public var id: String
    public var name: String
    public var role: String
    public var avatarSymbol: String
    public var avatarUrl: String?
    public var avatarEmoji: String?
    public var status: AgentStatus

    public init(
        id: String,
        name: String,
        role: String = "",
        avatarSymbol: String = "sparkles",
        avatarUrl: String? = nil,
        avatarEmoji: String? = nil,
        status: AgentStatus = .idle
    ) {
        self.id = id
        self.name = name
        self.role = role
        self.avatarSymbol = avatarSymbol
        self.avatarUrl = avatarUrl
        self.avatarEmoji = avatarEmoji
        self.status = status
    }

    public init(agent: AgentContact) {
        self.init(
            id: agent.id,
            name: agent.name,
            role: agent.role,
            avatarSymbol: agent.avatarSymbol,
            avatarUrl: agent.avatarUrl,
            avatarEmoji: agent.avatarEmoji,
            status: agent.status
        )
    }

    /// Rebuilds a contact suitable for `AgentAvatarView`. Unused profile fields stay empty.
    public func asContact() -> AgentContact {
        AgentContact(
            id: id,
            name: name,
            role: role,
            model: "",
            runtimeId: "",
            status: status,
            avatarSymbol: avatarSymbol.isEmpty ? "sparkles" : avatarSymbol,
            avatarUrl: avatarUrl,
            avatarEmoji: avatarEmoji
        )
    }
}

/// A session pinned locally so it stays reachable across Workspace switches.
///
/// `sessionId` is the shell thread identifier (`ChatThread.id`), not a separate
/// server pin. Multica's own `ChatThread.isPinned` flag is unrelated and is left untouched.
public struct PinnedSession: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var sessionId: String
    public var workspaceId: String
    public var workspaceLabel: String
    public var title: String
    public var agent: PinnedSessionAgent?
    public var pinnedAt: Date
    /// Last unread count and status badge known for this pin's workspace.
    public var badge: PinnedSessionBadgeSnapshot?

    public var id: String {
        Self.compositeID(workspaceId: workspaceId, sessionId: sessionId)
    }

    public static func compositeID(workspaceId: String, sessionId: String) -> String {
        "\(workspaceId)\u{001F}\(sessionId)"
    }

    public init(
        sessionId: String,
        workspaceId: String,
        workspaceLabel: String,
        title: String,
        agent: PinnedSessionAgent? = nil,
        pinnedAt: Date = Date(),
        badge: PinnedSessionBadgeSnapshot? = nil
    ) {
        self.sessionId = sessionId
        self.workspaceId = workspaceId
        self.workspaceLabel = workspaceLabel
        self.title = title
        self.agent = agent
        self.pinnedAt = pinnedAt
        self.badge = badge
    }

    public static func workspaceLabel(for profile: ServerProfile) -> String {
        let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        return profile.workspaceDisplayLabel
    }

    public static func capture(
        thread: ChatThread,
        workspaceId: String,
        workspaceLabel: String,
        agent: AgentContact? = nil,
        pinnedAt: Date = Date(),
        badge: PinnedSessionBadgeSnapshot? = nil
    ) -> PinnedSession {
        let resolved = agent ?? thread.primaryAgent
        return PinnedSession(
            sessionId: thread.id,
            workspaceId: workspaceId,
            workspaceLabel: workspaceLabel,
            title: thread.title,
            agent: resolved.map(PinnedSessionAgent.init(agent:)),
            pinnedAt: pinnedAt,
            badge: badge
        )
    }

    /// Returns a copy with cached title, label, agent, and badge refreshed. `pinnedAt` is preserved.
    /// A nil `badge` keeps the snapshot already stored on the pin.
    public func refreshing(
        from thread: ChatThread,
        workspaceLabel: String,
        agent: AgentContact?,
        badge: PinnedSessionBadgeSnapshot? = nil
    ) -> PinnedSession {
        var copy = self
        copy.title = thread.title
        copy.workspaceLabel = workspaceLabel
        let resolved = agent ?? thread.primaryAgent
        if let resolved {
            copy.agent = PinnedSessionAgent(agent: resolved)
        }
        if let badge {
            copy.badge = badge
        }
        return copy
    }
}
