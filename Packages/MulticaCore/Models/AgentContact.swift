import Foundation

public enum AgentStatus: String, Codable, Sendable, Hashable, CaseIterable {
    case idle
    case running
    case waitingReview
    case offline

    public var displayLabel: String {
        switch self {
        case .idle:
            return "Idle"
        case .running:
            return "Running"
        case .waitingReview:
            return "Waiting Review"
        case .offline:
            return "Offline"
        }
    }
}

public struct AgentContact: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public var name: String
    public var role: String
    public var model: String
    public var runtimeId: String
    public var status: AgentStatus
    public var avatarSymbol: String
    public var avatarUrl: String?
    public var avatarEmoji: String?

    public init(
        id: String,
        name: String,
        role: String,
        model: String,
        runtimeId: String,
        status: AgentStatus,
        avatarSymbol: String,
        avatarUrl: String? = nil,
        avatarEmoji: String? = nil
    ) {
        self.id = id
        self.name = name
        self.role = role
        self.model = model
        self.runtimeId = runtimeId
        self.status = status
        self.avatarSymbol = avatarSymbol
        self.avatarUrl = avatarUrl
        self.avatarEmoji = avatarEmoji
    }

    /// Returns `true` when `name` is empty or a generic placeholder like `"Agent"` / `"assistant"`.
    public static func isGenericDisplayName(_ name: String?) -> Bool {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return true
        }
        switch trimmed.lowercased() {
        case "agent", "assistant", "bot", "ai":
            return true
        default:
            return false
        }
    }

    /// Returns a normalized non-generic agent identifier, or `nil` when absent or placeholder-like.
    public static func normalizedAgentId(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        switch trimmed.lowercased() {
        case "agent", "assistant", "system", "bot", "ai":
            return nil
        default:
            return trimmed
        }
    }

    /// Resolves the `AgentContact` responsible for a message using `senderAgentId`, falling back
    /// to `thread.primaryAgent` only when `senderAgentId` is absent on a non-group thread.
    public static func resolveAgent(
        senderAgentId: String?,
        in thread: ChatThread?,
        lookup: (String) -> AgentContact?
    ) -> AgentContact? {
        if let normalizedId = normalizedAgentId(senderAgentId) {
            return lookup(normalizedId) ?? thread?.participants.first(where: { $0.id == normalizedId })
        }
        if let thread, !thread.isGroup {
            return thread.primaryAgent
        }
        return nil
    }

    /// Resolves the best human-readable Agent author name for a message:
    /// 1. Lookup by `senderAgentId` in `AgentStore` / thread participants
    /// 2. Explicit non-generic `senderName` from the wire payload
    /// 3. Thread's `primaryAgent?.name` when `senderAgentId` was omitted on a non-group thread
    /// Returns `nil` when unknown so the UI falls back to `"Agent"`.
    public static func resolveDisplayName(
        senderAgentId: String?,
        explicitSenderName: String?,
        in thread: ChatThread?,
        lookup: (String) -> AgentContact?
    ) -> String? {
        if let normalizedId = normalizedAgentId(senderAgentId) {
            if let agent = lookup(normalizedId) ?? thread?.participants.first(where: { $0.id == normalizedId }) {
                let candidate = agent.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    return candidate
                }
            }
            if !isGenericDisplayName(explicitSenderName) {
                return explicitSenderName?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return nil
        }

        if !isGenericDisplayName(explicitSenderName) {
            return explicitSenderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let thread, !thread.isGroup,
           let primaryName = thread.primaryAgent?.name.trimmingCharacters(in: .whitespacesAndNewlines),
           !primaryName.isEmpty {
            return primaryName
        }

        return nil
    }
}
