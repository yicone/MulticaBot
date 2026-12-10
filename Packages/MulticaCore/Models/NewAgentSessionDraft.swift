import Foundation

/// Ephemeral draft state while the user is configuring a brand-new Agent session.
///
/// Kept completely outside `ChatStore.threads` until committed so cancelling or switching
/// away leaves zero ghost threads, dirty drafts, or stale errors.
public struct NewAgentSessionDraft: Equatable, Sendable {
    public var selectedAgentId: String
    public var title: String
    public var initialMessage: String

    public init(
        selectedAgentId: String,
        title: String = "",
        initialMessage: String = ""
    ) {
        self.selectedAgentId = selectedAgentId
        self.title = title
        self.initialMessage = initialMessage
    }

    public var trimmedTitle: String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public var trimmedInitialMessage: String? {
        let trimmed = initialMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Pure default-agent selection policy for 「新建 Agent 会话」.
public enum AgentSessionCreationPolicy: Sendable {
    /// Selects the default target Agent when opening the new-session flow:
    /// 1. When currently viewing a 1:1 Direct Chat, defaults to that conversation's Agent
    ///    (preferring the freshest record from `agents` if present).
    /// 2. Otherwise defaults to the first available Agent in `agents`.
    public static func defaultAgent(
        selectedThread: ChatThread?,
        agents: [AgentContact]
    ) -> AgentContact? {
        if let selectedThread,
           !selectedThread.isGroup,
           selectedThread.kind == .directChat,
           let currentAgent = selectedThread.primaryAgent {
            if let fresh = agents.first(where: { $0.id == currentAgent.id }) {
                return fresh
            }
            return currentAgent
        }
        return agents.first
    }
}
