import Foundation

public enum MulticaAPIError: Error, Sendable, Equatable {
    case notImplemented
    case invalidURL
    case unauthorized
    case networkFailure(String)
    case decodingFailure(String)
}

public enum ChatStreamUpdate: Sendable, Equatable {
    case upsertMessage(ChatMessageItem)
    case appendAgentTextDelta(messageId: UUID, delta: String, isStreaming: Bool)
    case updateRunStatus(
        messageId: UUID,
        runId: String,
        currentStep: String,
        elapsedSeconds: Int,
        appendLog: String?,
        isCompleted: Bool
    )
    case agentStatusChanged(agentId: String, status: AgentStatus)
}

public protocol MulticaServiceProtocol: Sendable {
    func fetchAgents() async throws -> [AgentContact]
    func fetchRuntimes() async throws -> [RuntimeNode]
    func fetchThreads() async throws -> [ChatThread]
    func fetchMessages(for threadId: String) async throws -> [ChatMessageItem]
    func sendMessage(
        text: String,
        attachments: [URL],
        in threadId: String
    ) async throws -> AsyncStream<ChatStreamUpdate>
    func submitReviewDecision(
        _ decision: ReviewDecision,
        for issueId: String,
        in threadId: String,
        comment: String?
    ) async throws
    func answerBlocker(
        option: String,
        for issueId: String,
        in threadId: String
    ) async throws
}

/// Live HTTP client stub for connecting to a Multica Cloud or self-hosted backend.
///
/// TODO: Step 2 - Implement REST endpoints, Keychain token injection via
/// `AuthTokenStoring`, and SSE synchronization via `SSEEventStreaming`.
public final class MulticaAPIClient: MulticaServiceProtocol, Sendable {
    public let profile: ServerProfile
    private let tokenStore: any AuthTokenStoring

    public init(
        profile: ServerProfile,
        tokenStore: any AuthTokenStoring = KeychainAuthManager()
    ) {
        self.profile = profile
        self.tokenStore = tokenStore
    }

    public func fetchAgents() async throws -> [AgentContact] {
        _ = tokenStore
        throw MulticaAPIError.notImplemented
    }

    public func fetchRuntimes() async throws -> [RuntimeNode] {
        throw MulticaAPIError.notImplemented
    }

    public func fetchThreads() async throws -> [ChatThread] {
        throw MulticaAPIError.notImplemented
    }

    public func fetchMessages(for threadId: String) async throws -> [ChatMessageItem] {
        _ = threadId
        throw MulticaAPIError.notImplemented
    }

    public func sendMessage(
        text: String,
        attachments: [URL],
        in threadId: String
    ) async throws -> AsyncStream<ChatStreamUpdate> {
        _ = (text, attachments, threadId)
        throw MulticaAPIError.notImplemented
    }

    public func submitReviewDecision(
        _ decision: ReviewDecision,
        for issueId: String,
        in threadId: String,
        comment: String?
    ) async throws {
        _ = (decision, issueId, threadId, comment)
        throw MulticaAPIError.notImplemented
    }

    public func answerBlocker(
        option: String,
        for issueId: String,
        in threadId: String
    ) async throws {
        _ = (option, issueId, threadId)
        throw MulticaAPIError.notImplemented
    }
}
