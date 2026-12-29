import Foundation

public extension Error {
    /// Returns `true` for Swift structured-concurrency cancellation and Foundation `URLSession`
    /// request cancellation (`URLError.cancelled` / `NSURLErrorCancelled`), which are normal
    /// control-flow events (for example switching threads mid-fetch) rather than user-facing errors.
    var isCancellationError: Bool {
        if self is CancellationError {
            return true
        }
        if let urlError = self as? URLError, urlError.code == .cancelled {
            return true
        }
        let nsError = self as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return true
        }
        if let apiError = self as? MulticaAPIError,
           case .networkFailure(let detail) = apiError {
            let normalized = detail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return normalized == "cancelled" || normalized == "canceled"
        }
        return false
    }
}

public enum MulticaAPIError: Error, Sendable, Equatable, LocalizedError {
    case notImplemented
    case noActiveProfile
    case invalidURL(String)
    case missingToken
    case unauthorized(message: String?)
    case forbidden(message: String?)
    case notFound(message: String?)
    case rateLimited(retryAfterSeconds: Int?, message: String?)
    case serverError(statusCode: Int, code: String?, message: String?)
    case httpError(statusCode: Int, code: String?, message: String?)
    case invalidResponse
    case networkFailure(String)
    case encodingFailure(String)
    case decodingFailure(String)

    public var errorDescription: String? {
        switch self {
        case .notImplemented:
            return "API operation is not implemented."
        case .noActiveProfile:
            return "No active Multica server profile is configured."
        case .invalidURL(let detail):
            return "Invalid Multica API URL: \(detail)"
        case .missingToken:
            return "Missing API token for the active server profile."
        case .unauthorized(let message):
            return message ?? "Authentication failed (401 Unauthorized)."
        case .forbidden(let message):
            return message ?? "Access denied (403 Forbidden)."
        case .notFound(let message):
            return message ?? "Requested resource was not found (404)."
        case .rateLimited(let retryAfter, let message):
            if let retryAfter {
                return message ?? "Rate limited (429). Retry after \(retryAfter)s."
            }
            return message ?? "Rate limited (429)."
        case .serverError(let statusCode, _, let message):
            return message ?? "Server error (HTTP \(statusCode))."
        case .httpError(let statusCode, _, let message):
            return message ?? "HTTP request failed with status \(statusCode)."
        case .invalidResponse:
            return "Received an invalid or non-HTTP response from the server."
        case .networkFailure(let message):
            return "Network request failed: \(message)"
        case .encodingFailure(let message):
            return "Failed to encode request payload: \(message)"
        case .decodingFailure(let message):
            return "Failed to decode server response: \(message)"
        }
    }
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

    func sendMessage(
        text: String,
        attachments: [URL],
        in threadId: String,
        parentCommentId: String?
    ) async throws -> AsyncStream<ChatStreamUpdate>
    func steerAgent(
        text: String,
        attachments: [URL],
        in threadId: String,
        runId: String?
    ) async throws -> AsyncStream<ChatStreamUpdate>
    func submitReviewDecision(
        _ decision: ReviewDecision,
        for issueId: String,
        in threadId: String,
        comment: String?
    ) async throws
    /// Records that the current review round passed via an issue comment without forcing
    /// the issue into terminal `done` status.
    func confirmReviewPassed(
        for issueId: String,
        in threadId: String,
        comment: String?
    ) async throws
    func answerBlocker(
        option: String,
        for issueId: String,
        in threadId: String
    ) async throws
    func replyAndResumeBlocker(
        reply: String,
        for issueId: String,
        in threadId: String
    ) async throws
    /// Unified diff text for the changes under review on `issueId`.
    func fetchDiff(forIssueId issueId: String, in threadId: String) async throws -> String
    /// Pull requests linked to an issue (`GET /api/issues/{id}/pull-requests`).
    func fetchPullRequests(forIssueId issueId: String) async throws -> [MulticaPullRequest]
    /// PR summary + optional GitHub unified diff (`pr_plus_github_diff` strategy).
    func fetchIssueDiff(forIssueId issueId: String, in threadId: String) async throws -> IssueDiffResult
    /// Direct Chat wakeups (`GET /api/chat/sessions/{id}/wakeups`). Returns `[]` on 404 or non-Direct-Chat threads.
    func fetchChatWakeups(for threadId: String) async throws -> [ChatWakeupItem]
    /// Cancels an active Direct Chat wakeup (`POST /api/chat/sessions/{id}/wakeups/{wakeupId}/cancel`).
    func cancelChatWakeup(wakeupId: String, in threadId: String) async throws
    /// Retries a failed Direct Chat wakeup (`POST /api/chat/sessions/{id}/wakeups/{wakeupId}/retry`).
    func retryChatWakeup(wakeupId: String, in threadId: String) async throws
    /// Creates a new 1:1 Direct Chat session with `agentId` (`POST /api/chat/sessions`).
    func createChatSession(agentId: String, title: String?) async throws -> ChatThread
    /// Workspace projects available for Direct Chat `Project Context` (`GET /api/projects`).
    func fetchProjects() async throws -> [MulticaProject]
    /// Binds or clears the `project_id` on a Direct Chat session (`PATCH /api/chat/sessions/{id}`).
    func updateChatSessionProject(sessionId: String, projectId: String?) async throws
    /// Renames a Direct Chat session (`PATCH /api/chat/sessions/{id}` with `{ "title": "..." }`).
    func updateChatSessionTitle(sessionId: String, title: String) async throws
    /// Uploads a local image or file attachment (`POST /api/upload`), returning its remote URL if supported.
    func uploadAttachment(_ fileURL: URL) async throws -> String?
    /// Fetches one issue by UUID or identifier (`GET /api/issues/{id}`), including closed issues.
    func fetchIssueThread(identifierOrId: String) async throws -> ChatThread?
}

public extension MulticaServiceProtocol {
    func fetchIssueThread(identifierOrId: String) async throws -> ChatThread? {
        _ = identifierOrId
        return nil
    }

    func sendMessage(
        text: String,
        attachments: [URL],
        in threadId: String,
        parentCommentId: String?
    ) async throws -> AsyncStream<ChatStreamUpdate> {
        _ = parentCommentId
        return try await sendMessage(text: text, attachments: attachments, in: threadId)
    }
}

public extension MulticaServiceProtocol {
    func createChatSession(agentId: String, title: String?) async throws -> ChatThread {
        _ = (agentId, title)
        throw MulticaAPIError.notImplemented
    }

    func fetchProjects() async throws -> [MulticaProject] {
        []
    }

    func updateChatSessionProject(sessionId: String, projectId: String?) async throws {
        _ = (sessionId, projectId)
    }

    func updateChatSessionTitle(sessionId: String, title: String) async throws {
        _ = (sessionId, title)
        throw MulticaAPIError.notImplemented
    }

    func uploadAttachment(_ fileURL: URL) async throws -> String? {
        _ = fileURL
        return nil
    }

    func fetchDiff(forIssueId issueId: String, in threadId: String) async throws -> String {
        _ = (issueId, threadId)
        throw MulticaAPIError.notImplemented
    }

    func fetchPullRequests(forIssueId issueId: String) async throws -> [MulticaPullRequest] {
        _ = issueId
        return []
    }

    func fetchIssueDiff(forIssueId issueId: String, in threadId: String) async throws -> IssueDiffResult {
        let diffText = try await fetchDiff(forIssueId: issueId, in: threadId)
        return IssueDiffResult(files: DiffParser().parse(diffText), pullRequests: [], fallbackNotice: nil)
    }

    func fetchChatWakeups(for threadId: String) async throws -> [ChatWakeupItem] {
        _ = threadId
        return []
    }

    func cancelChatWakeup(wakeupId: String, in threadId: String) async throws {
        _ = (wakeupId, threadId)
        throw MulticaAPIError.notImplemented
    }

    func retryChatWakeup(wakeupId: String, in threadId: String) async throws {
        _ = (wakeupId, threadId)
        throw MulticaAPIError.notImplemented
    }

    func steerAgent(
        text: String,
        attachments: [URL],
        in threadId: String,
        runId: String?
    ) async throws -> AsyncStream<ChatStreamUpdate> {
        _ = runId
        return try await sendMessage(text: text, attachments: attachments, in: threadId)
    }

    func replyAndResumeBlocker(
        reply: String,
        for issueId: String,
        in threadId: String
    ) async throws {
        try await answerBlocker(option: reply, for: issueId, in: threadId)
    }

    func confirmReviewPassed(
        for issueId: String,
        in threadId: String,
        comment: String?
    ) async throws {
        _ = (issueId, threadId, comment)
    }
}

/// Injectable HTTP transport abstraction for deterministic unit testing.
public protocol HTTPTransporting: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

public final class URLSessionHTTPTransport: HTTPTransporting, Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

public struct MulticaAPIConfiguration: Sendable, Equatable {
    public var apiPathPrefix: String
    public var wsPath: String
    public var eventsPath: String
    public var requestTimeout: TimeInterval
    public var sendWorkspaceHeader: Bool
    public var includeWorkspaceQueryParam: Bool
    public var allowEmptyToken: Bool
    public var clientVersion: String

    public init(
        apiPathPrefix: String = "/api",
        wsPath: String = "/ws",
        eventsPath: String = "/api/v1/events/stream",
        requestTimeout: TimeInterval = 30,
        sendWorkspaceHeader: Bool = true,
        includeWorkspaceQueryParam: Bool = false,
        allowEmptyToken: Bool = false,
        clientVersion: String = "0.2.0"
    ) {
        self.apiPathPrefix = apiPathPrefix
        self.wsPath = wsPath
        self.eventsPath = eventsPath
        self.requestTimeout = requestTimeout
        self.sendWorkspaceHeader = sendWorkspaceHeader
        self.includeWorkspaceQueryParam = includeWorkspaceQueryParam
        self.allowEmptyToken = allowEmptyToken
        self.clientVersion = clientVersion
    }

    static var clientPlatformName: String {
        #if os(macOS)
        return "macos"
        #elseif os(iOS)
        return "ios"
        #else
        return "swift"
        #endif
    }
}

// MARK: - Typed API Response Models

public struct SendMessageResponse: Sendable, Equatable {
    public let threadId: String
    public let message: ChatMessageItem?
    public let runId: String?
    public let issueId: String?
    public let agentId: String?

    public init(
        threadId: String,
        message: ChatMessageItem? = nil,
        runId: String? = nil,
        issueId: String? = nil,
        agentId: String? = nil
    ) {
        self.threadId = threadId
        self.message = message
        self.runId = runId
        self.issueId = issueId
        self.agentId = agentId
    }
}

public struct SteerResponse: Sendable, Equatable {
    public let threadId: String
    public let runId: String?
    public let accepted: Bool
    public let message: ChatMessageItem?

    public init(
        threadId: String,
        runId: String? = nil,
        accepted: Bool = true,
        message: ChatMessageItem? = nil
    ) {
        self.threadId = threadId
        self.runId = runId
        self.accepted = accepted
        self.message = message
    }
}

public struct ReviewActionResponse: Sendable, Equatable {
    public let issueId: String
    public let decision: ReviewDecision
    public let updatedAt: Date?

    public init(
        issueId: String,
        decision: ReviewDecision,
        updatedAt: Date? = nil
    ) {
        self.issueId = issueId
        self.decision = decision
        self.updatedAt = updatedAt
    }
}

public struct BlockerAnswerResponse: Sendable, Equatable {
    public let issueId: String
    public let selectedOption: String
    public let accepted: Bool

    public init(
        issueId: String,
        selectedOption: String,
        accepted: Bool = true
    ) {
        self.issueId = issueId
        self.selectedOption = selectedOption
        self.accepted = accepted
    }
}

// MARK: - Deterministic UUID & Wire Coding Utilities

public enum MulticaIdentifierNormalizer: Sendable {
    /// Converts a wire identifier string into a `UUID`.
    /// If the string is already a valid UUID, returns it directly; otherwise derives
    /// a stable deterministic UUID so REST fetches and realtime updates match cleanly.
    public static func uuid(from raw: String) -> UUID {
        if let parsed = UUID(uuidString: raw) {
            return parsed
        }
        var h1: UInt64 = 0xcbf29ce484222325
        var h2: UInt64 = 0x100000001b3
        for byte in raw.utf8 {
            h1 ^= UInt64(byte)
            h1 = h1 &* 0x100000001b3
            h2 ^= UInt64(byte) &+ 0x9e3779b97f4a7c15
            h2 = (h2 << 13) | (h2 >> 51)
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[i] = UInt8((h1 >> (i * 8)) & 0xFF)
            bytes[i + 8] = UInt8((h2 >> (i * 8)) & 0xFF)
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

public enum MulticaJSONCoding: Sendable {
    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let epoch = try? container.decode(Double.self) {
                return Date(timeIntervalSince1970: epoch)
            }
            let raw = try container.decode(String.self)
            if let date = parseISO8601(raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unrecognized date format: \(raw)"
            )
        }
        return decoder
    }

    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            let formatted = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
            try container.encode(formatted)
        }
        return encoder
    }

    public static func parseISO8601(_ raw: String) -> Date? {
        if let withFraction = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw) {
            return withFraction
        }
        if let standard = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(raw) {
            return standard
        }
        return nil
    }
}

enum WireStatusParser: Sendable {
    static func agentStatus(from raw: String) -> AgentStatus {
        switch raw.lowercased().replacingOccurrences(of: "-", with: "_") {
        case "idle", "ready":
            return .idle
        case "working", "running", "in_progress", "busy", "executing":
            return .running
        case "blocked", "waiting_review", "waitingreview", "in_review", "review":
            return .waitingReview
        case "offline", "error", "disconnected", "stopped":
            return .offline
        default:
            return AgentStatus(rawValue: raw) ?? .offline
        }
    }

    static func runtimeStatus(from raw: String) -> RuntimeStatus {
        switch raw.lowercased().replacingOccurrences(of: "-", with: "_") {
        case "online", "healthy", "ready":
            return .online
        case "unstable", "degraded", "warning":
            return .unstable
        case "offline", "disconnected", "down":
            return .offline
        default:
            return RuntimeStatus(rawValue: raw) ?? .offline
        }
    }

    static func reviewDecision(from raw: String) -> ReviewDecision {
        switch raw.lowercased().replacingOccurrences(of: "-", with: "_") {
        case "pending", "in_review", "open":
            return .pending
        case "approved", "done", "completed", "merged":
            return .approved
        case "changes_requested", "changesrequested", "needs_changes", "in_progress":
            return .changesRequested
        case "rejected", "cancelled", "canceled", "closed", "declined":
            return .rejected
        default:
            return ReviewDecision(rawValue: raw) ?? .pending
        }
    }
}

// MARK: - Wire DTOs (Real Multica Contract)

struct WireAgentSkillDTO: Decodable, Sendable {
    let name: String
    let enabled: Bool?

    init(from decoder: any Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let raw = try? single.decode(String.self) {
            self.name = raw
            self.enabled = true
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled)
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case enabled
    }
}

struct WireAgentOwnerDTO: Decodable, Sendable {
    let id: String?
    let userId: String?
    let name: String?
    let displayName: String?
}

struct WireWorkspaceMemberDTO: Decodable, Sendable {
    let id: String?
    let userId: String?
    let name: String?
    let displayName: String?
    let user: WireAgentOwnerDTO?

    var resolvedUserId: String? {
        for candidate in [userId, user?.id, user?.userId, id] {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
               !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    var resolvedName: String? {
        for candidate in [name, displayName, user?.name, user?.displayName] {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
               !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }
}

struct WireAgentDTO: Decodable, Sendable {
    let id: String
    let name: String
    let role: String?
    let runtimeProvider: String?
    let systemKey: String?
    let model: String?
    let thinkingLevel: String?
    let description: String?
    let runtimeId: String?
    let runtimeMode: String?
    let runtimeAvailability: String?
    let status: String?
    let visibility: String?
    let avatarSymbol: String?
    let avatarUrl: String?
    let imageUrl: String?
    let avatar: String?
    let emoji: String?
    let icon: String?
    let skills: [WireAgentSkillDTO]?
    let ownerId: String?
    let ownerName: String?
    let owner: WireAgentOwnerDTO?
    let archivedAt: Date?

    func toDomain(
        baseURL: URL? = nil,
        ownerNamesByUserId: [String: String] = [:]
    ) -> AgentContact {
        let resolvedRole = nonEmpty(role)
            ?? nonEmpty(runtimeProvider)
            ?? nonEmpty(systemKey)
            ?? "agent"
        let resolvedModel = nonEmpty(model)
            ?? nonEmpty(runtimeProvider)
            ?? "Multica Agent"
        let avatarResolution = AgentContact.resolveAvatar(
            urlCandidates: [avatarUrl, imageUrl, avatar, icon],
            explicitEmoji: emoji,
            explicitSymbol: avatarSymbol,
            baseURL: baseURL
        )
        let resolvedSkills = (skills ?? [])
            .filter { $0.enabled != false }
            .compactMap { nonEmpty($0.name) }
        let resolvedOwnerId = nonEmpty(ownerId) ?? nonEmpty(owner?.userId) ?? nonEmpty(owner?.id)
        let resolvedOwnerName = nonEmpty(ownerName)
            ?? nonEmpty(owner?.name)
            ?? nonEmpty(owner?.displayName)
            ?? resolvedOwnerId.flatMap { nonEmpty(ownerNamesByUserId[$0]) }
        return AgentContact(
            id: id,
            name: name,
            role: resolvedRole,
            model: resolvedModel,
            runtimeId: runtimeId ?? "",
            status: WireStatusParser.agentStatus(from: status ?? "offline"),
            avatarSymbol: avatarResolution.explicitSymbol ?? Self.defaultSymbol(for: resolvedRole, model: resolvedModel),
            avatarUrl: avatarResolution.avatarUrl,
            avatarEmoji: avatarResolution.avatarEmoji,
            descriptionText: nonEmpty(description),
            thinkingLevel: nonEmpty(thinkingLevel),
            runtimeMode: nonEmpty(runtimeMode),
            runtimeAvailability: nonEmpty(runtimeAvailability),
            skills: resolvedSkills,
            ownerId: resolvedOwnerId,
            ownerName: resolvedOwnerName,
            visibility: nonEmpty(visibility),
            systemKey: nonEmpty(systemKey)
        )
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func defaultSymbol(for role: String, model: String) -> String {
        let combined = "\(role) \(model)".lowercased()
        if combined.contains("claude") || combined.contains("anthropic") { return "sparkles" }
        if combined.contains("codex") || combined.contains("openai") || combined.contains("gpt") { return "terminal" }
        if combined.contains("cursor") { return "chevron.left.forwardslash.chevron.right" }
        if combined.contains("opencode") || combined.contains("openclaw") { return "wrench.and.screwdriver" }
        if combined.contains("gemini") { return "sparkle" }
        return "cpu"
    }
}

struct WireRuntimeDTO: Decodable, Sendable {
    let id: String
    let name: String?
    let customName: String?
    let hostname: String?
    let deviceInfo: String?
    let os: String?
    let provider: String?
    let runtimeMode: String?
    let status: String?
    let activeRunCount: Int?
    let maxConcurrentTasks: Int?
    let maxConcurrency: Int?

    func toDomain(activeRunCountOverride: Int? = nil) -> RuntimeNode {
        let resolvedHost = nonEmpty(customName)
            ?? nonEmpty(name)
            ?? nonEmpty(hostname)
            ?? id
        let resolvedOS = nonEmpty(deviceInfo)
            ?? nonEmpty(os)
            ?? nonEmpty(provider)
            ?? (runtimeMode == "cloud" ? "Multica Cloud" : "Unknown OS")
        let resolvedActive = activeRunCountOverride ?? activeRunCount ?? 0
        let resolvedMax = max(1, maxConcurrentTasks ?? maxConcurrency ?? 1)
        return RuntimeNode(
            id: id,
            hostname: resolvedHost,
            os: resolvedOS,
            status: WireStatusParser.runtimeStatus(from: status ?? "offline"),
            activeRunCount: resolvedActive,
            maxConcurrency: resolvedMax
        )
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

struct WireAgentTaskDTO: Decodable, Sendable {
    let id: String
    let agentId: String?
    let runtimeId: String?
    let issueId: String?
    let chatSessionId: String?
    let status: String
    let error: String?
    let errorMessage: String?
    let createdAt: Date?
    let startedAt: Date?
    let completedAt: Date?
    let finishedAt: Date?
    let endedAt: Date?
    let updatedAt: Date?

    var isActive: Bool {
        switch status.lowercased() {
        case "queued", "dispatched", "waiting_local_directory", "running":
            return true
        default:
            return false
        }
    }

    var isCompleted: Bool { !isActive }

    var resolvedErrorMessage: String? {
        if let errorMessage, !errorMessage.isEmpty { return errorMessage }
        if let error, !error.isEmpty { return error }
        return nil
    }

    var stepLabel: String {
        switch status.lowercased() {
        case "queued": return "已加入执行队列"
        case "dispatched": return "正在派发到 Runtime"
        case "waiting_local_directory": return "等待本机工作目录就绪"
        case "running": return "Agent 执行中"
        case "completed": return "执行完成"
        case "failed": return resolvedErrorMessage.map { "执行失败：\($0)" } ?? "执行失败"
        case "cancelled", "canceled": return "任务已取消"
        default: return status
        }
    }

    var elapsedSeconds: Int {
        let finish = finishedAt ?? completedAt ?? endedAt ?? (isCompleted ? updatedAt : nil)
        return ExecutionDuration.seconds(
            reported: nil,
            startedAt: startedAt,
            createdAt: createdAt,
            finishedAt: finish,
            now: Date(),
            isCompleted: isCompleted
        )
    }
}

struct WireTaskMessageInputDTO: Decodable, Sendable {
    let text: String?
    let command: String?
    let path: String?

    var summary: String? {
        let candidate = text ?? command ?? path
        guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(120))
    }
}

struct WireTaskMessageDTO: Decodable, Sendable {
    let id: String?
    let callId: String?
    let taskId: String?
    let seq: Int?
    let type: String?
    let tool: String?
    let content: String?
    let output: String?
    let input: WireTaskMessageInputDTO?
    let createdAt: Date?

    private enum CodingKeys: String, CodingKey {
        case id, callId, taskId, seq, type, tool, content, output, input, createdAt
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id)
        self.callId = try container.decodeIfPresent(String.self, forKey: .callId)
        self.taskId = try container.decodeIfPresent(String.self, forKey: .taskId)
        self.seq = try container.decodeIfPresent(Int.self, forKey: .seq)
        self.type = try container.decodeIfPresent(String.self, forKey: .type)
        self.tool = try container.decodeIfPresent(String.self, forKey: .tool)
        self.content = try container.decodeIfPresent(String.self, forKey: .content)
        self.output = try container.decodeIfPresent(String.self, forKey: .output)
        self.input = try? container.decodeIfPresent(WireTaskMessageInputDTO.self, forKey: .input)
        self.createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
    }

    var formattedLogLine: String? {
        let kind = (type ?? "text").lowercased()
        switch kind {
        case "tool_use":
            if let summary = input?.summary {
                let singleLine = summary.replacingOccurrences(of: "\n", with: " ")
                return "[tool] \(tool ?? "tool"): \(singleLine)"
            }
            return "[tool] \(tool ?? "tool")"
        case "tool_result":
            let snippet = (output ?? content ?? "").replacingOccurrences(of: "\n", with: " ")
            return "[result \(tool ?? "tool")] \(String(snippet.prefix(140)))"
        case "thinking":
            let snippet = (content ?? input?.summary ?? "").replacingOccurrences(of: "\n", with: " ")
            guard !snippet.isEmpty else { return nil }
            return "[thinking] \(String(snippet.prefix(140)))"
        case "error":
            return "[error] \(content ?? output ?? "unknown error")"
        case "text":
            let snippet = (content ?? "").replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !snippet.isEmpty else { return nil }
            let clipped = snippet.count > 160 ? String(snippet.prefix(160)) + "…" : snippet
            return "[note] \(clipped)"
        default:
            return (content ?? output ?? input?.summary).map { "[\(kind)] \($0)" }
        }
    }
}

struct WireChatLastMessageDTO: Decodable, Sendable {
    let createdAt: Date?
}

struct WireChatSessionDTO: Decodable, Sendable {
    let id: String
    let agentId: String?
    let title: String?
    let status: String?
    let projectId: String?
    let unreadCount: Int?
    let pinned: Bool?
    let createdAt: Date?
    let updatedAt: Date?
    let lastMessageAt: Date?
    let lastMessage: WireChatLastMessageDTO?
}

struct WireProjectDTO: Decodable, Sendable {
    let id: String
    let name: String
    let icon: String?
    let status: String?
    let description: String?

    func toDomain() -> MulticaProject {
        MulticaProject(
            id: id,
            name: name,
            icon: icon,
            status: status,
            description: description
        )
    }
}

struct WireChatQuickActionDTO: Decodable, Sendable {
    let label: String
    let prompt: String?
    let primary: Bool?

    func toDomain() -> ChatQuickAction? {
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanLabel.isEmpty else { return nil }
        let rawPrompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedPrompt = rawPrompt.isEmpty ? cleanLabel : rawPrompt
        return ChatQuickAction(label: cleanLabel, prompt: resolvedPrompt, primary: primary ?? false)
    }
}

struct WireChatWakeupDTO: Decodable, Sendable {
    let id: String
    let chatSessionId: String?
    let agentId: String?
    let title: String?
    let instruction: String?
    let kind: String?
    let intervalSeconds: Int?
    let fireAt: Date?
    let nextEvalAt: Date?
    let expiresAt: Date?
    let status: String?
    let endReason: String?
    let endedAt: Date?
    let checkCount: Int?
    let lastCheckNote: String?
    let lastCheckedAt: Date?
    let lastTaskId: String?
    let lastTaskStatus: String?
    let lastFiredAt: Date?
    let lastError: String?
    let sourceMessageId: String?
    let sourceTaskId: String?
    let createdAt: Date?
    let updatedAt: Date?

    func toDomain(defaultSessionId: String) -> ChatWakeupItem {
        let resolvedSessionId = (chatSessionId?.isEmpty == false ? chatSessionId! : defaultSessionId)
        let resolvedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTitle = instruction?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle: String
        if let resolvedTitle, !resolvedTitle.isEmpty {
            displayTitle = resolvedTitle
        } else if let fallbackTitle, !fallbackTitle.isEmpty {
            displayTitle = String(fallbackTitle.prefix(48))
        } else {
            displayTitle = "回调唤醒"
        }
        return ChatWakeupItem(
            id: id,
            chatSessionId: resolvedSessionId,
            agentId: AgentContact.normalizedAgentId(agentId),
            title: displayTitle,
            instruction: instruction ?? "",
            kind: ChatWakeupKind.parse(kind),
            intervalSeconds: intervalSeconds,
            fireAt: fireAt,
            nextEvalAt: nextEvalAt,
            expiresAt: expiresAt,
            status: ChatWakeupStatus.parse(status) ?? .active,
            endReason: endReason?.trimmingCharacters(in: .whitespacesAndNewlines),
            endedAt: endedAt,
            checkCount: checkCount ?? 0,
            lastCheckNote: lastCheckNote?.trimmingCharacters(in: .whitespacesAndNewlines),
            lastCheckedAt: lastCheckedAt,
            lastTaskId: lastTaskId,
            lastTaskStatus: lastTaskStatus,
            lastFiredAt: lastFiredAt,
            lastError: lastError?.trimmingCharacters(in: .whitespacesAndNewlines),
            sourceMessageId: sourceMessageId,
            sourceTaskId: sourceTaskId,
            createdAt: createdAt ?? Date(),
            updatedAt: updatedAt ?? createdAt ?? Date()
        )
    }
}

struct WireChatMessageDTO: Decodable, Sendable {
    let id: String
    let sessionId: String?
    let chatSessionId: String?
    let role: String?
    let content: String?
    let agentId: String?
    let senderName: String?
    let taskId: String?
    let messageKind: String?
    let wakeupId: String?
    let quickActions: [WireChatQuickActionDTO]?
    let createdAt: Date?

    func toDomain(defaultAgent: AgentContact? = nil) -> ChatMessageItem {
        let normalizedRole = (role ?? "assistant").lowercased()
        let timestamp = createdAt ?? Date()
        let messageId = MulticaIdentifierNormalizer.uuid(from: id)
        let kind = ChatMessageKind.parse(messageKind)
        let resolvedQuickActions = quickActions?.compactMap { $0.toDomain() }

        if kind == .wakeup {
            return ChatMessageItem.wakeupDivider(
                id: messageId,
                createdAt: timestamp,
                wakeupId: wakeupId,
                title: nil,
                taskId: taskId
            )
        }

        if normalizedRole == "user" || normalizedRole == "member" {
            return ChatMessageItem.userPrompt(
                id: messageId,
                createdAt: timestamp,
                text: content ?? "",
                messageKind: kind,
                taskId: taskId,
                wakeupId: wakeupId
            )
        }
        let resolvedAgentId = AgentContact.normalizedAgentId(agentId) ?? defaultAgent?.id
        let resolvedName: String?
        if let agentName = defaultAgent?.name, !agentName.isEmpty {
            resolvedName = agentName
        } else if !AgentContact.isGenericDisplayName(senderName) {
            resolvedName = senderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            resolvedName = nil
        }
        return ChatMessageItem.agentText(
            id: messageId,
            createdAt: timestamp,
            senderAgentId: resolvedAgentId,
            senderName: resolvedName,
            markdown: content ?? "",
            isStreaming: false,
            messageKind: kind,
            taskId: taskId,
            wakeupId: wakeupId,
            quickActions: resolvedQuickActions
        )
    }
}

struct WireIssueDTO: Decodable, Sendable {
    let id: String
    let identifier: String?
    let title: String
    let description: String?
    let status: String
    let assigneeType: String?
    let assigneeId: String?
    let createdAt: Date?
    let updatedAt: Date?
}

struct WireIssueListEnvelope: Decodable, Sendable {
    let issues: [WireIssueDTO]
    let total: Int?
}

struct WireCommentAuthorDTO: Decodable, Sendable {
    let id: String?
    let name: String?
    let type: String?
}

struct WireCommentDTO: Decodable, Sendable {
    let id: String
    let issueId: String?
    let authorType: String?
    let authorId: String?
    let agentId: String?
    let authorName: String?
    let author: WireCommentAuthorDTO?
    let content: String
    let type: String?
    let parentId: String?
    let createdAt: Date?

    func toDomain(
        agentLookup: [String: AgentContact],
        fallbackAgent: AgentContact? = nil
    ) -> ChatMessageItem {
        let normalizedAuthor = (authorType ?? author?.type ?? "member").lowercased()
        let timestamp = createdAt ?? Date()
        let messageId = MulticaIdentifierNormalizer.uuid(from: id)
        if normalizedAuthor == "member" || normalizedAuthor == "user" {
            return ChatMessageItem.userPrompt(
                id: messageId,
                createdAt: timestamp,
                text: content,
                sourceCommentId: id,
                parentCommentId: parentId
            )
        }
        let explicitAgentId = AgentContact.normalizedAgentId(authorId ?? agentId ?? author?.id)
        let resolvedAgentId = explicitAgentId ?? fallbackAgent?.id
        let explicitName = authorName ?? author?.name
        let resolvedName: String?
        if let lookupId = explicitAgentId, let matched = agentLookup[lookupId], !matched.name.isEmpty {
            resolvedName = matched.name
        } else if !AgentContact.isGenericDisplayName(explicitName) {
            resolvedName = explicitName?.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if explicitAgentId == nil, let fallbackName = fallbackAgent?.name, !fallbackName.isEmpty {
            resolvedName = fallbackName
        } else {
            resolvedName = nil
        }
        return ChatMessageItem.agentText(
            id: messageId,
            createdAt: timestamp,
            senderAgentId: resolvedAgentId,
            senderName: resolvedName,
            markdown: content,
            isStreaming: false,
            sourceCommentId: id,
            parentCommentId: parentId
        )
    }
}

struct WirePullRequestDTO: Decodable, Sendable {
    let id: String
    let provider: String?
    let repoOwner: String?
    let repoName: String?
    let repoFullName: String?
    let number: Int
    let title: String
    let htmlUrl: String?
    let url: String?
    let state: String?
    let branch: String?
    let headBranch: String?
    let mergeable: Bool?
    let mergeableState: String?
    let mergeStateStatus: String?
    let checksRollup: String?
    let checksConclusion: String?
    let checksStatus: String?
    let checksTotal: Int?
    let checksPassed: Int?
    let checksFailed: Int?
    let checksRunning: Int?
    let additions: Int?
    let deletions: Int?
    let changedFiles: Int?

    private enum CodingKeys: String, CodingKey {
        case id, provider, repoOwner, repoName, repoFullName, number, title
        case htmlUrl, url, state, branch, headBranch
        case mergeable, mergeableState, mergeStateStatus
        case checksRollup, checksConclusion, checksStatus
        case checksTotal, checksPassed, checksFailed, checksRunning
        case additions, deletions, changedFiles
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.provider = try container.decodeIfPresent(String.self, forKey: .provider)
        self.repoOwner = try container.decodeIfPresent(String.self, forKey: .repoOwner)
        self.repoName = try container.decodeIfPresent(String.self, forKey: .repoName)
        self.repoFullName = try container.decodeIfPresent(String.self, forKey: .repoFullName)
        self.number = try container.decode(Int.self, forKey: .number)
        self.title = try container.decode(String.self, forKey: .title)
        self.htmlUrl = try container.decodeIfPresent(String.self, forKey: .htmlUrl)
        self.url = try container.decodeIfPresent(String.self, forKey: .url)
        self.state = try container.decodeIfPresent(String.self, forKey: .state)
        self.branch = try container.decodeIfPresent(String.self, forKey: .branch)
        self.headBranch = try container.decodeIfPresent(String.self, forKey: .headBranch)
        if let boolValue = try? container.decodeIfPresent(Bool.self, forKey: .mergeable) {
            self.mergeable = boolValue
        } else if let strValue = try? container.decodeIfPresent(String.self, forKey: .mergeable) {
            switch strValue.lowercased() {
            case "mergeable", "true", "clean":
                self.mergeable = true
            case "conflicting", "false", "dirty":
                self.mergeable = false
            default:
                self.mergeable = nil
            }
        } else {
            self.mergeable = nil
        }
        self.mergeableState = try container.decodeIfPresent(String.self, forKey: .mergeableState)
        self.mergeStateStatus = try container.decodeIfPresent(String.self, forKey: .mergeStateStatus)
        self.checksRollup = try container.decodeIfPresent(String.self, forKey: .checksRollup)
        self.checksConclusion = try container.decodeIfPresent(String.self, forKey: .checksConclusion)
        self.checksStatus = try container.decodeIfPresent(String.self, forKey: .checksStatus)
        self.checksTotal = try container.decodeIfPresent(Int.self, forKey: .checksTotal)
        self.checksPassed = try container.decodeIfPresent(Int.self, forKey: .checksPassed)
        self.checksFailed = try container.decodeIfPresent(Int.self, forKey: .checksFailed)
        self.checksRunning = try container.decodeIfPresent(Int.self, forKey: .checksRunning)
        self.additions = try container.decodeIfPresent(Int.self, forKey: .additions)
        self.deletions = try container.decodeIfPresent(Int.self, forKey: .deletions)
        self.changedFiles = try container.decodeIfPresent(Int.self, forKey: .changedFiles)
    }

    func toDomain() -> MulticaPullRequest {
        var resolvedOwner = repoOwner ?? ""
        var resolvedRepo = repoName ?? ""
        if (resolvedOwner.isEmpty || resolvedRepo.isEmpty),
           let full = repoFullName {
            let parts = full.split(separator: "/", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                if resolvedOwner.isEmpty { resolvedOwner = parts[0] }
                if resolvedRepo.isEmpty { resolvedRepo = parts[1] }
            }
        }
        let resolvedURLString = htmlUrl ?? url
        let resolvedURL = resolvedURLString.flatMap(URL.init(string:))
        if (resolvedOwner.isEmpty || resolvedRepo.isEmpty),
           let host = resolvedURL?.host?.lowercased(),
           host == "github.com",
           let pathComponents = resolvedURL?.pathComponents.filter({ $0 != "/" }),
           pathComponents.count >= 2 {
            if resolvedOwner.isEmpty { resolvedOwner = pathComponents[0] }
            if resolvedRepo.isEmpty { resolvedRepo = pathComponents[1] }
        }
        return MulticaPullRequest(
            id: id,
            provider: provider ?? "github",
            repoOwner: resolvedOwner,
            repoName: resolvedRepo,
            number: number,
            title: title,
            state: state ?? "open",
            htmlUrl: resolvedURL,
            branch: branch ?? headBranch,
            mergeable: mergeable,
            mergeStateStatus: mergeStateStatus ?? mergeableState,
            checksRollup: checksRollup ?? checksConclusion ?? checksStatus,
            checksTotal: checksTotal,
            checksPassed: checksPassed,
            checksFailed: checksFailed,
            checksRunning: checksRunning,
            additions: additions,
            deletions: deletions,
            changedFiles: changedFiles
        )
    }
}

struct WirePullRequestsEnvelope: Decodable, Sendable {
    let pullRequests: [WirePullRequestDTO]

    private enum CodingKeys: String, CodingKey {
        case pullRequests
    }
}

private struct WirePendingTaskEnvelope: Decodable, Sendable {
    let task: WireAgentTaskDTO?
}

struct WireAppRequestDTO: Decodable, Sendable {
    let id: String
    let status: String
    let issueId: String?
    let chatSessionId: String?
    let agentId: String?
    let appName: String?
    let connectorName: String?
    let toolName: String?
    let action: String?
    let summary: String?
    let description: String?
    let createdAt: Date?

    func toBlockerMessage() -> ChatMessageItem {
        let appLabel = appName ?? connectorName ?? "Connected App"
        let toolLabel = toolName ?? action ?? "tool call"
        let detail = summary ?? description
        let prompt: String
        if let detail, !detail.isEmpty {
            prompt = "[\(appLabel)] 请求执行 `\(toolLabel)`：\(detail)"
        } else {
            prompt = "[\(appLabel)] 请求审批执行 `\(toolLabel)`。"
        }
        let selected: String?
        switch status.lowercased() {
        case "approved": selected = "Approve"
        case "rejected": selected = "Reject"
        default: selected = nil
        }
        return ChatMessageItem.blockerQuestion(
            id: MulticaIdentifierNormalizer.uuid(from: "app-req-\(id)"),
            createdAt: createdAt ?? Date(),
            senderAgentId: agentId,
            senderName: appLabel,
            issueId: "app-request:\(id)",
            prompt: prompt,
            options: ["Approve", "Reject"],
            selectedOption: selected
        )
    }
}

struct WireMessageDTO: Decodable, Sendable {
    let id: String?
    let type: String?
    let kind: String?
    let createdAt: Date?
    let senderAgentId: String?
    let senderName: String?
    let text: String?
    let attachments: [URL]?
    let markdown: String?
    let isStreaming: Bool?
    let runId: String?
    let currentStep: String?
    let elapsedSeconds: Int?
    let logs: [String]?
    let isCompleted: Bool?
    let issueId: String?
    let title: String?
    let filesChanged: Int?
    let additions: Int?
    let deletions: Int?
    let summary: String?
    let status: String?
    let prompt: String?
    let options: [String]?
    let selectedOption: String?

    func toDomain() -> ChatMessageItem? {
        guard let rawType = (type ?? kind)?.lowercased().replacingOccurrences(of: "-", with: "_") else {
            return nil
        }
        let resolvedId = id.map(MulticaIdentifierNormalizer.uuid(from:)) ?? UUID()
        let timestamp = createdAt ?? Date()

        switch rawType {
        case "user_prompt", "userprompt", "user":
            return ChatMessageItem(
                id: resolvedId,
                createdAt: timestamp,
                senderAgentId: nil,
                senderName: senderName ?? "You",
                content: .userPrompt(text: text ?? "", attachments: attachments ?? [])
            )
        case "agent_text", "agenttext", "assistant", "agent":
            return ChatMessageItem(
                id: resolvedId,
                createdAt: timestamp,
                senderAgentId: senderAgentId,
                senderName: senderName,
                content: .agentText(markdown: markdown ?? text ?? "", isStreaming: false)
            )
        case "live_run_status", "liverunstatus", "run_status":
            return ChatMessageItem(
                id: resolvedId,
                createdAt: timestamp,
                senderAgentId: senderAgentId,
                senderName: senderName,
                content: .liveRunStatus(
                    runId: runId ?? "run-unknown",
                    currentStep: currentStep ?? "",
                    elapsedSeconds: elapsedSeconds ?? 0,
                    logs: logs ?? [],
                    isCompleted: isCompleted ?? false
                )
            )
        case "review_gate", "reviewgate":
            return ChatMessageItem(
                id: resolvedId,
                createdAt: timestamp,
                senderAgentId: senderAgentId,
                senderName: senderName,
                content: .reviewGate(
                    issueId: issueId ?? "ISS-UNKNOWN",
                    title: title ?? "Review Required",
                    filesChanged: filesChanged ?? 0,
                    additions: additions ?? 0,
                    deletions: deletions ?? 0,
                    summary: summary ?? "",
                    status: status.map(WireStatusParser.reviewDecision(from:)) ?? .pending
                )
            )
        case "blocker_question", "blockerquestion", "blocker":
            return ChatMessageItem(
                id: resolvedId,
                createdAt: timestamp,
                senderAgentId: senderAgentId,
                senderName: senderName,
                content: .blockerQuestion(
                    issueId: issueId ?? "ISS-UNKNOWN",
                    prompt: prompt ?? text ?? "",
                    options: options ?? [],
                    selectedOption: selectedOption
                )
            )
        default:
            return nil
        }
    }
}

// MARK: - Request / Response Payloads

private struct CreateChatSessionPostBody: Encodable, Sendable {
    let agentId: String
    let title: String?
}

private struct CreateChatSessionEnvelope: Decodable, Sendable {
    let session: WireChatSessionDTO?
    let chatSession: WireChatSessionDTO?
}

private struct ChatMessagePostBody: Encodable, Sendable {
    let content: String
    let steer: Bool
    let submissionId: String
}

private struct ChatMessagePostResponse: Decodable, Sendable {
    let message: WireChatMessageDTO?
    let task: WireAgentTaskDTO?
    let taskId: String?
    let messageId: String?
    let messageTaskId: String?
    let messageCreatedAt: Date?
    let createdAt: Date?
}

private struct IssueCommentPostBody: Encodable, Sendable {
    let content: String
    let type: String
    let parentId: String?
    let steerTaskIds: [String]?

    enum CodingKeys: String, CodingKey {
        case content, type, parentId, steerTaskIds
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(content, forKey: .content)
        try container.encode(type, forKey: .type)
        try container.encodeIfPresent(parentId, forKey: .parentId)
        try container.encodeIfPresent(steerTaskIds, forKey: .steerTaskIds)
    }
}

private struct TaskSupplementPostBody: Encodable, Sendable {
    let content: String
    let clientRequestId: String
}

private struct IssueStatusUpdateBody: Encodable, Sendable {
    let status: String
}

private struct WireErrorPayload: Decodable, Sendable {
    struct NestedError: Decodable, Sendable {
        let code: String?
        let message: String?
    }

    let error: NestedError?
    let errorString: String?
    let code: String?
    let message: String?
    let detail: String?

    private enum CodingKeys: String, CodingKey {
        case error, code, message, detail
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.code = try? container.decode(String.self, forKey: .code)
        self.message = try? container.decode(String.self, forKey: .message)
        self.detail = try? container.decode(String.self, forKey: .detail)
        if let nested = try? container.decode(NestedError.self, forKey: .error) {
            self.error = nested
            self.errorString = nil
        } else {
            self.error = nil
            self.errorString = try? container.decode(String.self, forKey: .error)
        }
    }

    var resolvedCode: String? { error?.code ?? code }
    var resolvedMessage: String? { error?.message ?? message ?? detail ?? errorString }
}

private struct GenericEnvelope<T: Decodable>: Decodable {
    let data: T?
    let items: T?
    let agents: T?
    let runtimes: T?
    let threads: T?
    let issues: T?
    let issue: T?
    let messages: T?
    let workspaces: T?
    let statuses: T?
    let appRequests: T?

    var value: T? {
        if let v = data { return v }
        if let v = items { return v }
        if let v = agents { return v }
        if let v = runtimes { return v }
        if let v = threads { return v }
        if let v = issues { return v }
        if let v = issue { return v }
        if let v = messages { return v }
        if let v = workspaces { return v }
        if let v = statuses { return v }
        if let v = appRequests { return v }
        return nil
    }
}

private actor MulticaClientCache {
    private var issueStatusesByWorkspace: [String: [MulticaIssueStatus]] = [:]
    private var cachedAgents: [String: AgentContact] = [:]
    private var sessionAgentIds: [String: String] = [:]
    private var memberNamesByWorkspace: [String: [String: String]] = [:]

    func statuses(for workspaceKey: String) -> [MulticaIssueStatus]? {
        issueStatusesByWorkspace[workspaceKey]
    }

    func setStatuses(_ statuses: [MulticaIssueStatus], for workspaceKey: String) {
        issueStatusesByWorkspace[workspaceKey] = statuses
    }

    func memberNames(for workspaceKey: String) -> [String: String]? {
        memberNamesByWorkspace[workspaceKey]
    }

    func setMemberNames(_ names: [String: String], for workspaceKey: String) {
        memberNamesByWorkspace[workspaceKey] = names
    }

    func agentsById() -> [String: AgentContact] {
        cachedAgents
    }

    func clearAgents() {
        cachedAgents = [:]
    }

    func setAgents(_ agents: [AgentContact]) {
        cachedAgents = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) })
    }

    func agentId(forSessionId sessionId: String) -> String? {
        sessionAgentIds[sessionId]
    }

    func setSessionAgentIds(_ mapping: [String: String]) {
        for (sessionId, agentId) in mapping {
            sessionAgentIds[sessionId] = agentId
        }
    }
}

// MARK: - MulticaAPIClient

/// Live HTTP client aligned with the official Multica REST API (`/api` prefix):
/// - `Authorization: Bearer <token>` + `X-Workspace-Slug` / `X-Workspace-ID`
/// - Dual-track sessions: Direct Chat (`/api/chat/sessions`) + Active/In-Review Issues (`/api/issues`)
/// - PR summary + optional GitHub unified diff (`pr_plus_github_diff`)
/// - Review transitions (`PUT /api/issues/{id}` + comments respecting `GET /api/issue-statuses`)
/// - Blocker resolution (`AppRequest` approve/reject + `blocked` issue comments)
public final class MulticaAPIClient: MulticaServiceProtocol, Sendable {
    public let configuration: MulticaAPIConfiguration
    private let authManager: any AuthManaging
    private let transport: any HTTPTransporting
    private let cache = MulticaClientCache()

    public init(
        authManager: any AuthManaging,
        transport: any HTTPTransporting = URLSessionHTTPTransport(),
        configuration: MulticaAPIConfiguration = MulticaAPIConfiguration()
    ) {
        self.authManager = authManager
        self.transport = transport
        self.configuration = configuration
    }

    public convenience init(
        profile: ServerProfile,
        tokenStore: any AuthTokenStoring = KeychainAuthManager(),
        transport: any HTTPTransporting = URLSessionHTTPTransport(),
        configuration: MulticaAPIConfiguration = MulticaAPIConfiguration()
    ) {
        let profileStore = InMemoryProfileStore(
            initialProfiles: [profile],
            activeProfileId: profile.id
        )
        let manager = AuthManager(tokenStore: tokenStore, profileStore: profileStore)
        self.init(authManager: manager, transport: transport, configuration: configuration)
    }

    public func currentProfile() async -> ServerProfile? {
        await authManager.activeProfile()
    }

    // MARK: - Authentication & Workspace Discovery

    public func fetchMe(baseURL: URL? = nil, apiToken: String? = nil) async throws -> MulticaUser {
        let request = try await buildAccountRequest(
            method: "GET",
            relativePath: "me",
            explicitBaseURL: baseURL,
            explicitToken: apiToken
        )
        let data = try await execute(request)
        return try decodeStrictObject(MulticaUser.self, from: data)
    }

    public func fetchWorkspaces(baseURL: URL? = nil, apiToken: String? = nil) async throws -> [MulticaWorkspace] {
        let request = try await buildAccountRequest(
            method: "GET",
            relativePath: "workspaces",
            explicitBaseURL: baseURL,
            explicitToken: apiToken
        )
        let data = try await execute(request)
        return try decodeStrictCollection(MulticaWorkspace.self, from: data)
    }

    /// Tests connectivity to a Multica Cloud or Self-hosted server, returning structured
    /// diagnostics distinguishing:
    /// 1. Network unreachable (DNS / refused / timeout / TLS / offline / ATS)
    /// 2. Authentication failed (401 / 403 / empty or invalid token)
    /// 3. JSON schema / decode mismatch (HTML / unexpected JSON shape)
    /// 4. Connected successfully (authenticated user + discovered Workspaces)
    public func testConnection(baseURL: URL, apiToken: String) async -> MulticaConnectionTestResult {
        guard let scheme = baseURL.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = baseURL.host,
              !host.isEmpty else {
            return .networkUnreachable(
                message: "无效的服务器地址：请填写完整的 http:// 或 https:// URL。",
                detail: baseURL.absoluteString
            )
        }

        let trimmedToken = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedToken.isEmpty && !configuration.allowEmptyToken {
            return .authenticationFailed(
                statusCode: nil,
                message: "缺少 Multica PAT Token，请先在下方输入以 mul_ 开头的访问令牌。"
            )
        }

        let user: MulticaUser
        do {
            user = try await fetchMe(baseURL: baseURL, apiToken: trimmedToken)
        } catch {
            return classifyConnectionError(error, endpoint: "/api/me")
        }

        do {
            let workspaces = try await fetchWorkspaces(baseURL: baseURL, apiToken: trimmedToken)
            return .success(user: user, workspaces: workspaces)
        } catch {
            return classifyConnectionError(error, endpoint: "/api/workspaces")
        }
    }

    public func fetchIssueStatuses(forceRefresh: Bool = false) async throws -> [MulticaIssueStatus] {
        let profile = try await resolveActiveProfile()
        let cacheKey = "\(profile.baseURL.absoluteString)|\(profile.workspaceSlug ?? profile.workspaceId)"
        if !forceRefresh, let cached = await cache.statuses(for: cacheKey) {
            return cached
        }
        let request = try makeJSONRequest(
            profile: profile,
            method: "GET",
            relativePath: "issue-statuses",
            extraQueryItems: [],
            bodyData: nil,
            includeWorkspaceHeaders: true
        )
        let data = try await execute(request)
        let statuses: [MulticaIssueStatus] = try decodeCollection(from: data)
        await cache.setStatuses(statuses, for: cacheKey)
        return statuses
    }

    // MARK: - Agents & Runtimes

    public func fetchAgents() async throws -> [AgentContact] {
        let profile = try await resolveActiveProfile()
        let request = try makeJSONRequest(
            profile: profile,
            method: "GET",
            relativePath: "agents",
            extraQueryItems: [],
            bodyData: nil,
            includeWorkspaceHeaders: true
        )
        let data = try await execute(request)
        let dtos: [WireAgentDTO] = try decodeCollection(from: data)

        let needsOwnerLookup = dtos.contains { dto in
            let hasOwnerId = nonEmpty(dto.ownerId) != nil || nonEmpty(dto.owner?.userId) != nil || nonEmpty(dto.owner?.id) != nil
            let hasInlineName = nonEmpty(dto.ownerName) != nil || nonEmpty(dto.owner?.name) != nil || nonEmpty(dto.owner?.displayName) != nil
            return hasOwnerId && !hasInlineName
        }
        let ownerNamesByUserId: [String: String]
        if needsOwnerLookup {
            ownerNamesByUserId = await fetchMemberNamesBestEffort(profile: profile)
        } else {
            ownerNamesByUserId = [:]
        }

        let allAgents = dtos.map {
            $0.toDomain(baseURL: profile.baseURL, ownerNamesByUserId: ownerNamesByUserId)
        }
        await cache.setAgents(allAgents)
        return dtos
            .filter { $0.archivedAt == nil }
            .map { $0.toDomain(baseURL: profile.baseURL, ownerNamesByUserId: ownerNamesByUserId) }
    }

    private func fetchMemberNamesBestEffort(profile: ServerProfile) async -> [String: String] {
        let trimmedWorkspaceId = profile.workspaceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedWorkspaceId.isEmpty else { return [:] }
        let cacheKey = "\(profile.baseURL.absoluteString)|\(trimmedWorkspaceId)"
        if let cached = await cache.memberNames(for: cacheKey) {
            return cached
        }
        guard let request = try? makeJSONRequest(
            profile: profile,
            method: "GET",
            relativePath: "workspaces/\(trimmedWorkspaceId)/members",
            extraQueryItems: [],
            bodyData: nil,
            includeWorkspaceHeaders: true
        ),
        let data = try? await execute(request),
        let members: [WireWorkspaceMemberDTO] = try? decodeCollection(from: data) else {
            return [:]
        }
        var names: [String: String] = [:]
        for member in members {
            if let userId = member.resolvedUserId, let name = member.resolvedName {
                names[userId] = name
            }
        }
        await cache.setMemberNames(names, for: cacheKey)
        return names
    }

    public func fetchRuntimes() async throws -> [RuntimeNode] {
        let runtimesRequest = try await buildRequest(method: "GET", relativePath: "runtimes")
        let runtimesData = try await execute(runtimesRequest)
        let dtos: [WireRuntimeDTO] = try decodeCollection(from: runtimesData)

        // Best-effort snapshot fetch to derive accurate per-runtime `activeRunCount`.
        var activeCountByRuntime: [String: Int] = [:]
        if let snapshotRequest = try? await buildRequest(method: "GET", relativePath: "agent-task-snapshot"),
           let snapshotData = try? await execute(snapshotRequest),
           let tasks: [WireAgentTaskDTO] = try? decodeCollection(from: snapshotData) {
            for task in tasks where task.isActive {
                if let runtimeId = task.runtimeId, !runtimeId.isEmpty {
                    activeCountByRuntime[runtimeId, default: 0] += 1
                }
            }
        }

        return dtos.map { dto in
            let overrideCount = activeCountByRuntime[dto.id] ?? (activeCountByRuntime.isEmpty ? dto.activeRunCount : 0)
            return dto.toDomain(activeRunCountOverride: overrideCount)
        }
    }

    // MARK: - Dual-Track Threads (`Direct Chat` + `Active/In-Review Issues`)

    private func participantsPreservingAgentId(agent: AgentContact?, agentId: String?) -> [AgentContact] {
        if let agent { return [agent] }
        if let id = AgentContact.normalizedAgentId(agentId) {
            return [AgentContact.unresolvedPlaceholder(id: id)]
        }
        return []
    }

    /// Drops the in-memory agent dictionary so the next workspace cannot reuse another workspace's roster.
    public func invalidateCachedAgents() async {
        await cache.clearAgents()
    }

    /// Seeds the agent dictionary from a restored workspace snapshot before the next thread fetch.
    public func primeCachedAgents(_ agents: [AgentContact]) async {
        await cache.setAgents(agents)
    }

    public func fetchThreads() async throws -> [ChatThread] {
        var agentLookup = await cache.agentsById()
        if agentLookup.isEmpty, let fetchedAgents = try? await fetchAgents() {
            agentLookup = Dictionary(uniqueKeysWithValues: fetchedAgents.map { ($0.id, $0) })
        }

        let chatRequest = try await buildRequest(
            method: "GET",
            relativePath: "chat/sessions",
            extraQueryItems: [URLQueryItem(name: "status", value: "active")]
        )
        let issuesRequest = try await buildRequest(
            method: "GET",
            relativePath: "issues",
            extraQueryItems: [
                URLQueryItem(name: "status", value: "in_review,in_progress,blocked,todo"),
                URLQueryItem(name: "limit", value: "50")
            ]
        )

        var threads: [ChatThread] = []
        var firstError: Error?

        // 1. Direct Chat Sessions (`/api/chat/sessions?status=active`)
        do {
            let chatData = try await execute(chatRequest)
            let sessions: [WireChatSessionDTO] = try decodeCollection(from: chatData)
            var sessionAgents: [String: String] = [:]
            var didRefreshAgents = false
            for session in sessions {
                if let agentId = AgentContact.normalizedAgentId(session.agentId) {
                    sessionAgents[session.id] = agentId
                    if agentLookup[agentId] == nil, !didRefreshAgents {
                        didRefreshAgents = true
                        if let fetchedAgents = try? await fetchAgents() {
                            agentLookup = Dictionary(uniqueKeysWithValues: fetchedAgents.map { ($0.id, $0) })
                        }
                    }
                }
                let agent = session.agentId.flatMap { agentLookup[$0] }
                let resolvedTitle = nonEmpty(session.title) ?? agent?.name ?? "Direct Chat"
                let participants = participantsPreservingAgentId(agent: agent, agentId: session.agentId)
                let lastActivity = session.lastMessage?.createdAt ?? session.lastMessageAt ?? session.updatedAt ?? session.createdAt ?? Date()
                threads.append(
                    ChatThread(
                        id: ChatThread.directChatThreadId(sessionId: session.id),
                        title: resolvedTitle,
                        isGroup: false,
                        kind: .directChat,
                        participants: participants,
                        activeIssueId: nil,
                        issueIdentifier: nil,
                        unreadCount: session.unreadCount ?? 0,
                        lastActivityAt: lastActivity,
                        isPinned: session.pinned ?? false,
                        projectId: nonEmpty(session.projectId)
                    )
                )
            }
            if !sessionAgents.isEmpty {
                await cache.setSessionAgentIds(sessionAgents)
            }
        } catch {
            firstError = error
        }

        // 2. Active / In-Review / Blocked Issues (`/api/issues`)
        do {
            let issuesData = try await execute(issuesRequest)
            let issues = try decodeIssues(from: issuesData)
            let relevantIssues = issues.filter { issue in
                let normalized = issue.status.lowercased()
                return normalized != "done" && normalized != "cancelled" && normalized != "canceled"
            }
            for issue in relevantIssues {
                let agent = issue.assigneeId.flatMap { agentLookup[$0] }
                let lastActivity = issue.updatedAt ?? issue.createdAt ?? Date()
                threads.append(
                    ChatThread(
                        id: ChatThread.issueThreadId(issueId: issue.id),
                        title: issue.title,
                        isGroup: false,
                        kind: .issue,
                        participants: participantsPreservingAgentId(agent: agent, agentId: issue.assigneeId),
                        activeIssueId: issue.id,
                        issueIdentifier: issue.identifier,
                        unreadCount: 0,
                        lastActivityAt: lastActivity
                    )
                )
            }
        } catch {
            if firstError == nil {
                firstError = error
            }
        }

        // Sessions and Issues must both succeed. Returning only one side would drop
        // 「待决策」 items that live on the missing track until the next full fetch.
        if let firstError {
            throw firstError
        }

        return threads.sorted { lhs, rhs in
            lhs.lastActivityAt > rhs.lastActivityAt
        }
    }

    /// Creates a new Direct Chat session (`POST /api/chat/sessions`) for `agentId`.
    public func createChatSession(agentId: String, title: String? = nil) async throws -> ChatThread {
        let trimmedAgentId = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAgentId.isEmpty else {
            throw MulticaAPIError.httpError(statusCode: 400, code: "invalid_agent_id", message: "请选择一个有效的 Agent")
        }

        let trimmedTitle = nonEmpty(title)
        let body = CreateChatSessionPostBody(agentId: trimmedAgentId, title: trimmedTitle)
        let request = try await buildRequest(
            method: "POST",
            relativePath: "chat/sessions",
            body: body
        )
        let data = try await execute(request)

        let sessionDTO: WireChatSessionDTO
        if let wrapped = try? MulticaJSONCoding.makeDecoder().decode(CreateChatSessionEnvelope.self, from: data),
           let nested = wrapped.session ?? wrapped.chatSession {
            sessionDTO = nested
        } else {
            sessionDTO = try decodeObject(WireChatSessionDTO.self, from: data)
        }

        var agentLookup = await cache.agentsById()
        if agentLookup[trimmedAgentId] == nil, let fetchedAgents = try? await fetchAgents() {
            agentLookup = Dictionary(uniqueKeysWithValues: fetchedAgents.map { ($0.id, $0) })
        }

        let resolvedAgentId = AgentContact.normalizedAgentId(sessionDTO.agentId) ?? trimmedAgentId
        await cache.setSessionAgentIds([sessionDTO.id: resolvedAgentId])

        let agent = agentLookup[resolvedAgentId] ?? agentLookup[trimmedAgentId]
        let participants = participantsPreservingAgentId(agent: agent, agentId: resolvedAgentId)
        let resolvedTitle = nonEmpty(sessionDTO.title) ?? trimmedTitle ?? agent?.name ?? "Direct Chat"
        let lastActivity = sessionDTO.lastMessage?.createdAt
            ?? sessionDTO.lastMessageAt
            ?? sessionDTO.updatedAt
            ?? sessionDTO.createdAt
            ?? Date()

        return ChatThread(
            id: ChatThread.directChatThreadId(sessionId: sessionDTO.id),
            title: resolvedTitle,
            isGroup: false,
            kind: .directChat,
            participants: participants,
            activeIssueId: nil,
            issueIdentifier: nil,
            unreadCount: sessionDTO.unreadCount ?? 0,
            lastActivityAt: lastActivity,
            isPinned: sessionDTO.pinned ?? false
        )
    }

    // MARK: - Dual-Track Messages

    public func fetchMessages(for threadId: String) async throws -> [ChatMessageItem] {
        var agentLookup = await cache.agentsById()
        if agentLookup.isEmpty, let fetchedAgents = try? await fetchAgents() {
            agentLookup = Dictionary(uniqueKeysWithValues: fetchedAgents.map { ($0.id, $0) })
        }

        if threadId.hasPrefix(ChatThread.directChatIDPrefix) {
            let sessionId = ChatThread.extractResourceId(from: threadId)
            return try await fetchDirectChatMessages(sessionId: sessionId, agentLookup: agentLookup)
        } else if threadId.hasPrefix(ChatThread.issueIDPrefix) {
            let issueId = ChatThread.extractResourceId(from: threadId)
            return try await fetchIssueMessages(issueId: issueId, agentLookup: agentLookup)
        } else {
            // Bare ID: try Direct Chat first, fallback to Issue if 404.
            do {
                return try await fetchDirectChatMessages(sessionId: threadId, agentLookup: agentLookup)
            } catch MulticaAPIError.notFound {
                return try await fetchIssueMessages(issueId: threadId, agentLookup: agentLookup)
            }
        }
    }

    // MARK: - Direct Chat Wakeups

    public func fetchChatWakeups(for threadId: String) async throws -> [ChatWakeupItem] {
        guard !threadId.hasPrefix(ChatThread.issueIDPrefix) else { return [] }
        let sessionId = ChatThread.extractResourceId(from: threadId)
        guard !sessionId.isEmpty else { return [] }
        let encodedId = encodePathSegment(sessionId)
        let request = try await buildRequest(method: "GET", relativePath: "chat/sessions/\(encodedId)/wakeups")
        do {
            let data = try await execute(request)
            guard !data.isEmpty else { return [] }
            let dtos: [WireChatWakeupDTO] = try decodeCollection(from: data)
            return dtos.map { $0.toDomain(defaultSessionId: sessionId) }
        } catch MulticaAPIError.notFound {
            // Older Multica backends predate chat wakeups; treat 404 as empty.
            return []
        }
    }

    public func cancelChatWakeup(wakeupId: String, in threadId: String) async throws {
        guard !threadId.hasPrefix(ChatThread.issueIDPrefix) else { return }
        let sessionId = ChatThread.extractResourceId(from: threadId)
        let encodedSession = encodePathSegment(sessionId)
        let encodedWakeup = encodePathSegment(wakeupId)
        let request = try await buildRequest(
            method: "POST",
            relativePath: "chat/sessions/\(encodedSession)/wakeups/\(encodedWakeup)/cancel"
        )
        _ = try await execute(request)
    }

    public func retryChatWakeup(wakeupId: String, in threadId: String) async throws {
        guard !threadId.hasPrefix(ChatThread.issueIDPrefix) else { return }
        let sessionId = ChatThread.extractResourceId(from: threadId)
        let encodedSession = encodePathSegment(sessionId)
        let encodedWakeup = encodePathSegment(wakeupId)
        let request = try await buildRequest(
            method: "POST",
            relativePath: "chat/sessions/\(encodedSession)/wakeups/\(encodedWakeup)/retry"
        )
        _ = try await execute(request)
    }

    private func fetchDirectChatMessages(
        sessionId: String,
        agentLookup: [String: AgentContact]
    ) async throws -> [ChatMessageItem] {
        let encodedId = encodePathSegment(sessionId)
        let request = try await buildRequest(method: "GET", relativePath: "chat/sessions/\(encodedId)/messages")
        let data = try await execute(request)
        let wireMessages: [WireChatMessageDTO] = try decodeCollection(from: data)
        let sessionAgent = await cache.agentId(forSessionId: sessionId).flatMap { agentLookup[$0] }
        var items = wireMessages.map { dto in
            let explicitAgent = AgentContact.normalizedAgentId(dto.agentId).flatMap { agentLookup[$0] }
            return dto.toDomain(defaultAgent: explicitAgent ?? sessionAgent)
        }

        // Best-effort pending task pill for active streaming / execution state.
        if let pendingRequest = try? await buildRequest(method: "GET", relativePath: "chat/sessions/\(encodedId)/pending-task"),
           let pendingData = try? await execute(pendingRequest),
           !pendingData.isEmpty {
            let pendingTask: WireAgentTaskDTO?
            if let envelope = try? decodeObject(WirePendingTaskEnvelope.self, from: pendingData),
               let wrappedTask = envelope.task {
                pendingTask = wrappedTask
            } else {
                pendingTask = try? decodeObject(WireAgentTaskDTO.self, from: pendingData)
            }
            if let pendingTask, pendingTask.isActive {
                let logs = await fetchTaskLogLines(taskId: pendingTask.id)
                let agent = pendingTask.agentId.flatMap { agentLookup[$0] }
                items.append(
                    ChatMessageItem.liveRunStatus(
                        id: MulticaIdentifierNormalizer.uuid(from: "task-run-\(pendingTask.id)"),
                        createdAt: pendingTask.startedAt ?? pendingTask.createdAt ?? Date(),
                        senderAgentId: pendingTask.agentId,
                        senderName: agent?.name,
                        runId: pendingTask.id,
                        currentStep: pendingTask.stepLabel,
                        elapsedSeconds: pendingTask.elapsedSeconds,
                        logs: logs,
                        isCompleted: false
                    )
                )
            }
        }

        // Best-effort pending AppRequests for this chat session.
        let appRequests = await fetchPendingAppRequests(matchingChatSessionId: sessionId, issueId: nil)
        items.append(contentsOf: appRequests.map { $0.toBlockerMessage() })

        var sorted = items.sorted { $0.createdAt < $1.createdAt }
        let activeRunId = sorted.compactMap { item -> String? in
            if case .liveRunStatus(let runId, _, _, _, false) = item.content { return runId }
            return nil
        }.last
        if let completed = await completedDirectChatRunPill(in: sorted, excludingRunId: activeRunId) {
            if let assistantIndex = sorted.lastIndex(where: { item in
                if case .agentText = item.content { return item.taskId == completed.runId }
                return false
            }) {
                sorted.insert(completed.message, at: assistantIndex)
            } else {
                sorted.append(completed.message)
            }
        }
        return sorted
    }

    /// Rebuilds the latest completed Direct Chat run pill. `pending-task` only returns an in-flight task,
    /// so a REST reload would otherwise drop the finished execution record.
    private func completedDirectChatRunPill(
        in items: [ChatMessageItem],
        excludingRunId: String?
    ) async -> (runId: String, message: ChatMessageItem)? {
        guard let assistant = items.last(where: { item in
            guard case .agentText = item.content, let taskId = item.taskId, !taskId.isEmpty else { return false }
            return taskId != excludingRunId
        }), let taskId = assistant.taskId else {
            return nil
        }

        let turnStart = items.last(where: { item in
            if case .userPrompt = item.content { return item.createdAt <= assistant.createdAt }
            return false
        })?.createdAt ?? assistant.createdAt
        let elapsed = ExecutionDuration.seconds(
            reported: nil,
            startedAt: turnStart,
            createdAt: nil,
            finishedAt: assistant.createdAt,
            now: assistant.createdAt,
            isCompleted: true
        )
        let logs = await fetchTaskLogLines(taskId: taskId)
        let message = ChatMessageItem.liveRunStatus(
            id: MulticaIdentifierNormalizer.uuid(from: "task-run-\(taskId)"),
            createdAt: turnStart,
            senderAgentId: assistant.senderAgentId,
            senderName: assistant.senderName,
            runId: taskId,
            currentStep: "执行完成",
            elapsedSeconds: elapsed,
            logs: logs,
            isCompleted: true
        )
        return (taskId, message)
    }

    /// Loads one issue thread by UUID or bare identifier, including `done` issues omitted from the sidebar list.
    public func fetchIssueThread(identifierOrId: String) async throws -> ChatThread? {
        let trimmed = identifierOrId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var agentLookup = await cache.agentsById()
        if agentLookup.isEmpty, let fetchedAgents = try? await fetchAgents() {
            agentLookup = Dictionary(uniqueKeysWithValues: fetchedAgents.map { ($0.id, $0) })
        }
        let encoded = encodePathSegment(trimmed)
        let request = try await buildRequest(method: "GET", relativePath: "issues/\(encoded)")
        let data: Data
        do {
            data = try await execute(request)
        } catch MulticaAPIError.notFound {
            return nil
        }
        let issue: WireIssueDTO = try decodeObject(WireIssueDTO.self, from: data)
        let agent = issue.assigneeId.flatMap { agentLookup[$0] }
        return ChatThread(
            id: ChatThread.issueThreadId(issueId: issue.id),
            title: issue.title,
            isGroup: false,
            kind: .issue,
            participants: participantsPreservingAgentId(agent: agent, agentId: issue.assigneeId),
            activeIssueId: issue.id,
            issueIdentifier: issue.identifier,
            unreadCount: 0,
            lastActivityAt: issue.updatedAt ?? issue.createdAt ?? Date()
        )
    }

    private func fetchIssueMessages(
        issueId: String,
        agentLookup: [String: AgentContact]
    ) async throws -> [ChatMessageItem] {
        let encodedId = encodePathSegment(issueId)
        let issueRequest = try await buildRequest(method: "GET", relativePath: "issues/\(encodedId)")
        let commentsRequest = try await buildRequest(method: "GET", relativePath: "issues/\(encodedId)/comments")

        let issueData = try await execute(issueRequest)
        let issue: WireIssueDTO = try decodeObject(WireIssueDTO.self, from: issueData)

        let commentsData = try await execute(commentsRequest)
        let comments: [WireCommentDTO] = try decodeCollection(from: commentsData)

        var items: [ChatMessageItem] = []

        // Issue description as opening context prompt.
        let headerText: String
        if let desc = nonEmpty(issue.description) {
            let prefix = issue.identifier.map { "**\($0)** — " } ?? ""
            headerText = "\(prefix)\(issue.title)\n\n\(desc)"
        } else {
            let prefix = issue.identifier.map { "**\($0)** — " } ?? ""
            headerText = "\(prefix)\(issue.title)"
        }
        items.append(
            ChatMessageItem.userPrompt(
                id: MulticaIdentifierNormalizer.uuid(from: "issue-desc-\(issue.id)"),
                createdAt: issue.createdAt ?? Date(),
                text: headerText
            )
        )

        let assignee = issue.assigneeId.flatMap { agentLookup[$0] }
        items.append(contentsOf: comments.map { $0.toDomain(agentLookup: agentLookup, fallbackAgent: assignee) })

        // Best-effort task runs (`GET /api/issues/{id}/task-runs`) + latest task logs.
        if let runsRequest = try? await buildRequest(method: "GET", relativePath: "issues/\(encodedId)/task-runs"),
           let runsData = try? await execute(runsRequest),
           let runs: [WireAgentTaskDTO] = try? decodeCollection(from: runsData) {
            let recentRuns = Array(runs.suffix(3))
            for run in recentRuns {
                let logs = (run.id == recentRuns.last?.id) ? await fetchTaskLogLines(taskId: run.id) : []
                let agent = run.agentId.flatMap { agentLookup[$0] }
                items.append(
                    ChatMessageItem.liveRunStatus(
                        id: MulticaIdentifierNormalizer.uuid(from: "task-run-\(run.id)"),
                        createdAt: run.startedAt ?? run.createdAt ?? Date(),
                        senderAgentId: run.agentId,
                        senderName: agent?.name,
                        runId: run.id,
                        currentStep: run.stepLabel,
                        elapsedSeconds: run.elapsedSeconds,
                        logs: logs,
                        isCompleted: run.isCompleted
                    )
                )
            }
        }

        // Best-effort pending AppRequests for this issue.
        let appRequests = await fetchPendingAppRequests(matchingChatSessionId: nil, issueId: issue.id)
        items.append(contentsOf: appRequests.map { $0.toBlockerMessage() })

        // Synthesize Review Gate card for `in_review` issues (enriched with PR stats if present).
        let normalizedStatus = issue.status.lowercased()
        if normalizedStatus == "in_review" {
            let prs = (try? await fetchPullRequests(forIssueId: issue.id)) ?? []
            let totalFiles = prs.compactMap(\.changedFiles).reduce(0, +)
            let totalAdditions = prs.compactMap(\.additions).reduce(0, +)
            let totalDeletions = prs.compactMap(\.deletions).reduce(0, +)
            let prSummary: String
            if let firstPR = prs.first {
                let ciSuffix = firstPR.checksSummaryText.map { "（\($0)）" } ?? ""
                prSummary = "关联 PR \(firstPR.displayReference)\(ciSuffix)，等待本轮代码审查。"
            } else {
                prSummary = "当前 Issue 处于 In Review，等待本轮审查确认。"
            }
            let displayTitle = issue.identifier.map { "\($0): \(issue.title)" } ?? issue.title
            items.append(
                ChatMessageItem.reviewGate(
                    id: MulticaIdentifierNormalizer.uuid(from: "review-\(issue.id)"),
                    createdAt: issue.updatedAt ?? Date(),
                    senderAgentId: issue.assigneeId,
                    senderName: assignee?.name,
                    issueId: issue.id,
                    title: displayTitle,
                    filesChanged: totalFiles,
                    additions: totalAdditions,
                    deletions: totalDeletions,
                    summary: prSummary,
                    status: .pending
                )
            )
        } else if normalizedStatus == "blocked" {
            let displayRef = issue.identifier ?? issue.id
            items.append(
                ChatMessageItem.blockerQuestion(
                    id: MulticaIdentifierNormalizer.uuid(from: "blocker-\(issue.id)"),
                    createdAt: issue.updatedAt ?? Date(),
                    senderAgentId: issue.assigneeId,
                    senderName: assignee?.name,
                    issueId: issue.id,
                    prompt: "Issue \(displayRef)（\(issue.title)）当前处于 Blocked 状态，等待你的反馈或指示。填写下方意见将发送评论并恢复执行。",
                    options: ["直接继续执行 (In Progress)", "取消任务"],
                    selectedOption: nil
                )
            )
        }

        return IssueCommentThreads.groupedTimeline(items.sorted { $0.createdAt < $1.createdAt })
    }

    private func fetchTaskLogLines(taskId: String) async -> [String] {
        let encoded = encodePathSegment(taskId)
        guard let req = try? await buildRequest(method: "GET", relativePath: "tasks/\(encoded)/messages"),
              let data = try? await execute(req),
              let wireMessages: [WireTaskMessageDTO] = try? decodeCollection(from: data) else {
            return []
        }
        return wireMessages.compactMap(\.formattedLogLine)
    }

    private func fetchPendingAppRequests(
        matchingChatSessionId chatSessionId: String?,
        issueId: String?
    ) async -> [WireAppRequestDTO] {
        guard let req = try? await buildRequest(method: "GET", relativePath: "app-requests"),
              let data = try? await execute(req),
              let requests: [WireAppRequestDTO] = try? decodeCollection(from: data) else {
            return []
        }
        return requests.filter { item in
            guard item.status.lowercased() == "pending" else { return false }
            if let chatSessionId, item.chatSessionId == chatSessionId { return true }
            if let issueId, item.issueId == issueId { return true }
            return false
        }
    }

    // MARK: - Dual-Track Send Message & Steer Running Agent

    public func postMessage(
        text: String,
        attachments: [URL] = [],
        in threadId: String,
        steer: Bool = false,
        parentCommentId: String? = nil
    ) async throws -> SendMessageResponse {
        let resolvedAttachments = await resolveOutgoingAttachments(attachments)
        let content = formattedContentWithAttachments(text: text, attachments: resolvedAttachments)

        if threadId.hasPrefix(ChatThread.issueIDPrefix) {
            let issueId = ChatThread.extractResourceId(from: threadId)
            return try await postIssueComment(
                content: content,
                issueId: issueId,
                threadId: threadId,
                parentCommentId: parentCommentId,
                steerTaskIds: nil
            )
        }

        let sessionId = ChatThread.extractResourceId(from: threadId)
        let encodedId = encodePathSegment(sessionId)
        let body = ChatMessagePostBody(
            content: content,
            steer: steer,
            submissionId: UUID().uuidString.lowercased()
        )
        let request = try await buildRequest(
            method: "POST",
            relativePath: "chat/sessions/\(encodedId)/messages",
            body: body
        )
        let data = try await execute(request)
        guard !data.isEmpty else {
            return SendMessageResponse(threadId: threadId)
        }
        if let wrapped = try? decodeObject(ChatMessagePostResponse.self, from: data),
           (wrapped.message != nil || wrapped.task != nil || wrapped.taskId != nil || wrapped.messageId != nil) {
            let resolvedMessage: ChatMessageItem?
            if let dto = wrapped.message {
                resolvedMessage = dto.toDomain()
            } else if let messageId = wrapped.messageId, !messageId.isEmpty {
                resolvedMessage = ChatMessageItem.userPrompt(
                    id: MulticaIdentifierNormalizer.uuid(from: messageId),
                    createdAt: wrapped.messageCreatedAt ?? wrapped.createdAt ?? Date(),
                    text: content
                )
            } else {
                resolvedMessage = nil
            }
            return SendMessageResponse(
                threadId: threadId,
                message: resolvedMessage,
                runId: wrapped.task?.id ?? wrapped.taskId ?? wrapped.messageTaskId,
                issueId: nil,
                agentId: wrapped.task?.agentId ?? wrapped.message?.agentId
            )
        }
        if let directMsg = try? decodeObject(WireChatMessageDTO.self, from: data) {
            return SendMessageResponse(
                threadId: threadId,
                message: directMsg.toDomain(),
                runId: nil,
                issueId: nil,
                agentId: directMsg.agentId
            )
        }
        return SendMessageResponse(threadId: threadId)
    }

    public func sendMessage(
        text: String,
        attachments: [URL],
        in threadId: String
    ) async throws -> AsyncStream<ChatStreamUpdate> {
        try await sendMessage(text: text, attachments: attachments, in: threadId, parentCommentId: nil)
    }

    public func sendMessage(
        text: String,
        attachments: [URL],
        in threadId: String,
        parentCommentId: String?
    ) async throws -> AsyncStream<ChatStreamUpdate> {
        let response = try await postMessage(
            text: text,
            attachments: attachments,
            in: threadId,
            steer: false,
            parentCommentId: parentCommentId
        )
        return AsyncStream { continuation in
            if let agentId = response.agentId {
                continuation.yield(.agentStatusChanged(agentId: agentId, status: .running))
            }
            if let runId = response.runId {
                continuation.yield(
                    .updateRunStatus(
                        messageId: MulticaIdentifierNormalizer.uuid(from: "task-run-\(runId)"),
                        runId: runId,
                        currentStep: "已加入执行队列",
                        elapsedSeconds: 0,
                        appendLog: "[queue] Task \(runId) queued",
                        isCompleted: false
                    )
                )
            }
            continuation.finish()
        }
    }

    public func steer(
        message: String,
        attachments: [URL] = [],
        in threadId: String,
        runId: String? = nil
    ) async throws -> SteerResponse {
        let content = formattedContentWithAttachments(text: message, attachments: attachments)

        if threadId.hasPrefix(ChatThread.issueIDPrefix) {
            let issueId = ChatThread.extractResourceId(from: threadId)
            // Primary Issue steering path: POST /api/issues/{id}/tasks/{taskId}/supplements
            if let runId, !runId.isEmpty {
                let encodedIssue = encodePathSegment(issueId)
                let encodedTask = encodePathSegment(runId)
                let body = TaskSupplementPostBody(
                    content: content,
                    clientRequestId: UUID().uuidString.lowercased()
                )
                let supplementReq = try await buildRequest(
                    method: "POST",
                    relativePath: "issues/\(encodedIssue)/tasks/\(encodedTask)/supplements",
                    body: body
                )
                do {
                    _ = try await execute(supplementReq)
                    return SteerResponse(threadId: threadId, runId: runId, accepted: true, message: nil)
                } catch let apiError as MulticaAPIError {
                    // Fallback to comment with `steer_task_ids` when turn ended (409), unsupported (412), or 404.
                    let shouldFallbackToComment: Bool
                    switch apiError {
                    case .httpError(let code, _, _) where code == 409 || code == 412:
                        shouldFallbackToComment = true
                    case .notFound:
                        shouldFallbackToComment = true
                    default:
                        shouldFallbackToComment = false
                    }
                    if shouldFallbackToComment {
                        let commentResp = try await postIssueComment(
                            content: content,
                            issueId: issueId,
                            threadId: threadId,
                            parentCommentId: nil,
                            steerTaskIds: [runId]
                        )
                        return SteerResponse(
                            threadId: threadId,
                            runId: runId,
                            accepted: true,
                            message: commentResp.message
                        )
                    }
                    throw apiError
                }
            }

            let commentResp = try await postIssueComment(
                content: content,
                issueId: issueId,
                threadId: threadId,
                parentCommentId: nil,
                steerTaskIds: runId.map { [$0] }
            )
            return SteerResponse(
                threadId: threadId,
                runId: runId,
                accepted: true,
                message: commentResp.message
            )
        }

        // Direct Chat steering: POST /api/chat/sessions/{id}/messages with `steer: true`
        let sent = try await postMessage(text: message, attachments: attachments, in: threadId, steer: true)
        return SteerResponse(
            threadId: threadId,
            runId: sent.runId ?? runId,
            accepted: true,
            message: sent.message
        )
    }

    public func steerAgent(
        text: String,
        attachments: [URL],
        in threadId: String,
        runId: String?
    ) async throws -> AsyncStream<ChatStreamUpdate> {
        let response = try await steer(message: text, attachments: attachments, in: threadId, runId: runId)
        return AsyncStream { continuation in
            if let runId = response.runId {
                continuation.yield(
                    .updateRunStatus(
                        messageId: MulticaIdentifierNormalizer.uuid(from: "task-run-\(runId)"),
                        runId: runId,
                        currentStep: "已发送实时纠偏指令",
                        elapsedSeconds: 0,
                        appendLog: "[steer] \(text)",
                        isCompleted: false
                    )
                )
            }
            continuation.finish()
        }
    }

    private func postIssueComment(
        content: String,
        issueId: String,
        threadId: String,
        parentCommentId: String?,
        steerTaskIds: [String]?
    ) async throws -> SendMessageResponse {
        let encodedIssue = encodePathSegment(issueId)
        let body = IssueCommentPostBody(
            content: content,
            type: "comment",
            parentId: parentCommentId,
            steerTaskIds: steerTaskIds
        )
        let request = try await buildRequest(
            method: "POST",
            relativePath: "issues/\(encodedIssue)/comments",
            body: body
        )
        let data = try await execute(request)
        var parsedMessage: ChatMessageItem?
        if !data.isEmpty, let commentDTO = try? decodeObject(WireCommentDTO.self, from: data) {
            let lookup = await cache.agentsById()
            parsedMessage = commentDTO.toDomain(agentLookup: lookup)
        }
        return SendMessageResponse(
            threadId: threadId,
            message: parsedMessage,
            runId: steerTaskIds?.first,
            issueId: issueId,
            agentId: nil
        )
    }

    // MARK: - Review Gate Actions (`PUT /api/issues/{id}` + `POST /api/issues/{id}/comments`)

    @discardableResult
    public func approveReviewGate(
        issueId: String,
        in threadId: String,
        comment: String? = nil
    ) async throws -> ReviewActionResponse {
        let cleanId = ChatThread.extractResourceId(from: issueId)
        if let note = nonEmpty(comment) {
            _ = try await postIssueComment(content: note, issueId: cleanId, threadId: threadId, parentCommentId: nil, steerTaskIds: nil)
        }
        let targetSlug = await resolveIssueStatusSlug(preferred: "done", category: "completed")
        try await updateIssueStatus(issueId: cleanId, statusSlug: targetSlug)
        return ReviewActionResponse(issueId: cleanId, decision: .approved, updatedAt: Date())
    }

    @discardableResult
    public func requestChangesOnReviewGate(
        issueId: String,
        in threadId: String,
        comment: String? = nil
    ) async throws -> ReviewActionResponse {
        let cleanId = ChatThread.extractResourceId(from: issueId)
        if let feedback = nonEmpty(comment) {
            _ = try await postIssueComment(content: feedback, issueId: cleanId, threadId: threadId, parentCommentId: nil, steerTaskIds: nil)
        }
        let targetSlug = await resolveIssueStatusSlug(preferred: "in_progress", category: "started")
        try await updateIssueStatus(issueId: cleanId, statusSlug: targetSlug)
        return ReviewActionResponse(issueId: cleanId, decision: .changesRequested, updatedAt: Date())
    }

    @discardableResult
    public func rejectReviewGate(
        issueId: String,
        in threadId: String,
        reason: String? = nil
    ) async throws -> ReviewActionResponse {
        let cleanId = ChatThread.extractResourceId(from: issueId)
        if let note = nonEmpty(reason) {
            _ = try await postIssueComment(content: note, issueId: cleanId, threadId: threadId, parentCommentId: nil, steerTaskIds: nil)
        }
        let targetSlug = await resolveIssueStatusSlug(preferred: "cancelled", category: "canceled")
        try await updateIssueStatus(issueId: cleanId, statusSlug: targetSlug)
        return ReviewActionResponse(issueId: cleanId, decision: .rejected, updatedAt: Date())
    }

    public func confirmReviewPassed(
        for issueId: String,
        in threadId: String,
        comment: String?
    ) async throws {
        let cleanId = ChatThread.extractResourceId(from: issueId)
        let note = nonEmpty(comment) ?? "本轮审查已通过，暂保留 In Review 状态等待后续流转或合并。"
        _ = try await postIssueComment(content: note, issueId: cleanId, threadId: threadId, parentCommentId: nil, steerTaskIds: nil)
    }

    public func submitReviewDecision(
        _ decision: ReviewDecision,
        for issueId: String,
        in threadId: String,
        comment: String?
    ) async throws {
        switch decision {
        case .approved:
            _ = try await approveReviewGate(issueId: issueId, in: threadId, comment: comment)
        case .rejected:
            _ = try await rejectReviewGate(issueId: issueId, in: threadId, reason: comment)
        case .changesRequested:
            _ = try await requestChangesOnReviewGate(issueId: issueId, in: threadId, comment: comment)
        case .pending:
            break
        }
    }

    private func resolveIssueStatusSlug(preferred: String, category: String) async -> String {
        guard let statuses = try? await fetchIssueStatuses(), !statuses.isEmpty else {
            return preferred
        }
        if let exact = statuses.first(where: { $0.slug.lowercased() == preferred.lowercased() }) {
            return exact.slug
        }
        if preferred == "cancelled",
           let usSpelling = statuses.first(where: { $0.slug.lowercased() == "canceled" }) {
            return usSpelling.slug
        }
        let categoryAliases: Set<String>
        switch category.lowercased() {
        case "completed", "done":
            categoryAliases = ["completed", "done"]
        case "started", "in_progress":
            categoryAliases = ["started", "in_progress"]
        case "canceled", "cancelled":
            categoryAliases = ["canceled", "cancelled"]
        default:
            categoryAliases = [category.lowercased()]
        }
        if let byCategory = statuses.first(where: { status in
            guard let cat = status.category?.lowercased() else { return false }
            return categoryAliases.contains(cat)
        }) {
            return byCategory.slug
        }
        return preferred
    }

    private func updateIssueStatus(issueId: String, statusSlug: String) async throws {
        let encodedIssue = encodePathSegment(issueId)
        let request = try await buildRequest(
            method: "PUT",
            relativePath: "issues/\(encodedIssue)",
            body: IssueStatusUpdateBody(status: statusSlug)
        )
        _ = try await execute(request)
    }

    // MARK: - Blocker Question Answer (`AppRequest` approve/reject + `blocked` issue comments)

    @discardableResult
    public func answerBlockerQuestion(
        option: String,
        for issueId: String,
        in threadId: String
    ) async throws -> BlockerAnswerResponse {
        // 1. AppRequest approval flow (`POST /api/app-requests/{id}/approve|reject`)
        if issueId.hasPrefix("app-request:") {
            let appRequestId = String(issueId.dropFirst("app-request:".count))
            let encodedId = encodePathSegment(appRequestId)
            let lower = option.lowercased()
            let action = (lower.contains("reject") || lower.contains("deny") || option.contains("拒绝") || option.contains("取消"))
                ? "reject"
                : "approve"
            let request = try await buildRequest(
                method: "POST",
                relativePath: "app-requests/\(encodedId)/\(action)"
            )
            _ = try await execute(request)
            return BlockerAnswerResponse(issueId: issueId, selectedOption: option, accepted: true)
        }

        // 2. Blocked Issue flow: post reply comment + transition status
        let cleanIssueId = ChatThread.extractResourceId(from: issueId)
        _ = try await postIssueComment(
            content: "阻塞回复：\(option)",
            issueId: cleanIssueId,
            threadId: threadId,
            parentCommentId: nil,
            steerTaskIds: nil
        )
        let lower = option.lowercased()
        let isCancel = lower.contains("cancel") || lower.contains("reject") || option.contains("取消") || option.contains("拒绝")
        let targetSlug = isCancel
            ? await resolveIssueStatusSlug(preferred: "cancelled", category: "canceled")
            : await resolveIssueStatusSlug(preferred: "in_progress", category: "started")
        try await updateIssueStatus(issueId: cleanIssueId, statusSlug: targetSlug)
        return BlockerAnswerResponse(issueId: cleanIssueId, selectedOption: option, accepted: true)
    }

    public func answerBlocker(
        option: String,
        for issueId: String,
        in threadId: String
    ) async throws {
        _ = try await answerBlockerQuestion(option: option, for: issueId, in: threadId)
    }

    /// Posts the user's explicit feedback comment on a blocked issue and transitions it back to `in_progress`,
    /// never misinterpreting keywords inside the user's feedback text as a cancellation.
    @discardableResult
    public func replyAndResumeBlockerQuestion(
        reply: String,
        for issueId: String,
        in threadId: String
    ) async throws -> BlockerAnswerResponse {
        if issueId.hasPrefix("app-request:") {
            return try await answerBlockerQuestion(option: reply, for: issueId, in: threadId)
        }
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return try await answerBlockerQuestion(option: "直接继续执行 (In Progress)", for: issueId, in: threadId)
        }
        let cleanIssueId = ChatThread.extractResourceId(from: issueId)
        _ = try await postIssueComment(
            content: trimmed,
            issueId: cleanIssueId,
            threadId: threadId,
            parentCommentId: nil,
            steerTaskIds: nil
        )
        let targetSlug = await resolveIssueStatusSlug(preferred: "in_progress", category: "started")
        try await updateIssueStatus(issueId: cleanIssueId, statusSlug: targetSlug)
        return BlockerAnswerResponse(issueId: cleanIssueId, selectedOption: trimmed, accepted: true)
    }

    public func replyAndResumeBlocker(
        reply: String,
        for issueId: String,
        in threadId: String
    ) async throws {
        _ = try await replyAndResumeBlockerQuestion(reply: reply, for: issueId, in: threadId)
    }

    // MARK: - Pull Requests & GitHub Unified Diff (`pr_plus_github_diff`)

    public func fetchPullRequests(forIssueId issueId: String) async throws -> [MulticaPullRequest] {
        let cleanIssueId = ChatThread.extractResourceId(from: issueId)
        let encodedIssue = encodePathSegment(cleanIssueId)
        let request = try await buildRequest(
            method: "GET",
            relativePath: "issues/\(encodedIssue)/pull-requests"
        )
        let data = try await execute(request)
        let decoder = MulticaJSONCoding.makeDecoder()
        if let envelope = try? decoder.decode(WirePullRequestsEnvelope.self, from: data) {
            return envelope.pullRequests.map { $0.toDomain() }
        }
        let dtos: [WirePullRequestDTO] = try decodeCollection(from: data)
        return dtos.map { $0.toDomain() }
    }

    /// Implements the `pr_plus_github_diff` strategy:
    /// 1. Fetches linked PRs from `GET /api/issues/{id}/pull-requests`
    /// 2. For GitHub PRs, attempts `GET https://api.github.com/repos/{owner}/{repo}/pulls/{number}`
    ///    with `Accept: application/vnd.github.v3.diff` (and optional Keychain GitHub PAT if configured)
    /// 3. Falls back cleanly to PR summary + CI status + external link when repo is private or unavailable.
    public func fetchIssueDiff(forIssueId issueId: String, in threadId: String) async throws -> IssueDiffResult {
        _ = threadId
        let pullRequests = try await fetchPullRequests(forIssueId: issueId)
        guard !pullRequests.isEmpty else {
            return IssueDiffResult(
                files: [],
                pullRequests: [],
                fallbackNotice: "该 Issue 暂未关联 Pull Request。Multica 后端不提供独立文件 Diff 接口，关联 PR 后可在此查看变更。"
            )
        }

        let preferredPR = pullRequests.first(where: { $0.isGitHub && $0.state.lowercased() == "open" })
            ?? pullRequests.first(where: { $0.isGitHub })
            ?? pullRequests[0]

        guard let diffAPIURL = preferredPR.githubDiffAPIURL else {
            return IssueDiffResult(
                files: [],
                pullRequests: pullRequests,
                fallbackNotice: "关联的 PR (\(preferredPR.displayReference)) 不是标准 GitHub PR 地址，请通过外部链接查看完整 Diff。"
            )
        }

        let githubPAT = try? await authManager.githubToken()
        var ghRequest = URLRequest(url: diffAPIURL)
        ghRequest.httpMethod = "GET"
        ghRequest.timeoutInterval = configuration.requestTimeout
        ghRequest.setValue("application/vnd.github.v3.diff", forHTTPHeaderField: "Accept")
        ghRequest.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        ghRequest.setValue("MulticaBot/\(configuration.clientVersion)", forHTTPHeaderField: "User-Agent")
        if let githubPAT, !githubPAT.isEmpty {
            ghRequest.setValue("Bearer \(githubPAT)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (data, response) = try await transport.data(for: ghRequest)
            guard let http = response as? HTTPURLResponse else {
                return IssueDiffResult(
                    files: [],
                    pullRequests: pullRequests,
                    fallbackNotice: "GitHub API 返回了无效响应，已降级为 PR 摘要视图。"
                )
            }
            if (200...299).contains(http.statusCode),
               let diffText = String(data: data, encoding: .utf8),
               !diffText.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty {
                let parsedFiles = DiffParser().parse(diffText)
                return IssueDiffResult(
                    files: parsedFiles,
                    pullRequests: pullRequests,
                    fallbackNotice: nil
                )
            }

            let hasPAT = !(githubPAT ?? "").isEmpty
            let fallbackNotice: String
            switch http.statusCode {
            case 401, 403:
                fallbackNotice = hasPAT
                    ? "GitHub PAT 权限不足或已触发限流 (HTTP \(http.statusCode))，已展示 PR 摘要；请检查设置中的 GitHub PAT 或直接打开 GitHub 查看。"
                    : "GitHub 拒绝匿名拉取 Diff (HTTP \(http.statusCode))。如为私有仓库，请在设置中配置可选的 GitHub PAT，或点击下方链接在浏览器中查看。"
            case 404:
                fallbackNotice = hasPAT
                    ? "未在 GitHub 找到 \(preferredPR.displayReference) (HTTP 404)，请确认 GitHub PAT 具备对应私有仓库的 repo/pull_requests 读取权限。"
                    : "仓库可能是私有的或 PR 不存在 (HTTP 404)。在设置中填入只读 GitHub PAT 即可内联查看私有仓库 Diff，或点击链接跳转 GitHub。"
            default:
                fallbackNotice = "从 GitHub 拉取 Diff 失败 (HTTP \(http.statusCode))，已降级展示 PR 摘要与外部链接。"
            }
            return IssueDiffResult(
                files: [],
                pullRequests: pullRequests,
                fallbackNotice: fallbackNotice
            )
        } catch {
            return IssueDiffResult(
                files: [],
                pullRequests: pullRequests,
                fallbackNotice: "无法连接 GitHub 获取 Diff（\(error.localizedDescription)），已降级展示 PR 摘要与外部链接。"
            )
        }
    }

    public func fetchDiff(forIssueId issueId: String, in threadId: String) async throws -> String {
        let pullRequests = try await fetchPullRequests(forIssueId: issueId)
        guard let preferredPR = pullRequests.first(where: { $0.isGitHub }),
              let diffAPIURL = preferredPR.githubDiffAPIURL else {
            throw MulticaAPIError.notFound(message: "该 Issue 暂未关联可拉取 Diff 的 GitHub PR。")
        }
        let githubPAT = try? await authManager.githubToken()
        var ghRequest = URLRequest(url: diffAPIURL)
        ghRequest.httpMethod = "GET"
        ghRequest.timeoutInterval = configuration.requestTimeout
        ghRequest.setValue("application/vnd.github.v3.diff", forHTTPHeaderField: "Accept")
        ghRequest.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        ghRequest.setValue("MulticaBot/\(configuration.clientVersion)", forHTTPHeaderField: "User-Agent")
        if let githubPAT, !githubPAT.isEmpty {
            ghRequest.setValue("Bearer \(githubPAT)", forHTTPHeaderField: "Authorization")
        }
        let data = try await execute(ghRequest)
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            throw MulticaAPIError.decodingFailure("GitHub Diff 响应为空或非 UTF-8 文本。")
        }
        return text
    }

    // MARK: - Realtime WebSocket Request Builder (`GET /ws`, First-Frame Auth)

    /// Builds the `GET /ws` URLRequest and resolves the Bearer token separately so the
    /// token is NEVER placed in the WebSocket URL query string.
    public func makeWebSocketConnectionRequest(
        for explicitProfile: ServerProfile? = nil
    ) async throws -> (request: URLRequest, token: String) {
        let profile: ServerProfile
        if let explicitProfile {
            profile = explicitProfile
        } else {
            profile = try await resolveActiveProfile()
        }

        var token = profile.apiToken
        if token.isEmpty {
            token = (try? await authManager.token(for: profile.id)) ?? ""
        }
        if token.isEmpty && !configuration.allowEmptyToken {
            throw MulticaAPIError.missingToken
        }

        var queryItems: [URLQueryItem] = []
        if let slug = nonEmpty(profile.workspaceSlug) {
            queryItems.append(URLQueryItem(name: "workspace_slug", value: slug))
        } else if !profile.workspaceId.isEmpty {
            queryItems.append(URLQueryItem(name: "workspace_id", value: profile.workspaceId))
        }
        queryItems.append(URLQueryItem(name: "client_platform", value: MulticaAPIConfiguration.clientPlatformName))
        queryItems.append(URLQueryItem(name: "client_version", value: configuration.clientVersion))
        queryItems.append(URLQueryItem(name: "client_os", value: MulticaAPIConfiguration.clientPlatformName))

        let httpURL = try buildURL(
            baseURL: profile.baseURL,
            fullPath: configuration.wsPath,
            queryItems: queryItems
        )

        guard var wsComponents = URLComponents(url: httpURL, resolvingAgainstBaseURL: false) else {
            throw MulticaAPIError.invalidURL(httpURL.absoluteString)
        }
        if wsComponents.scheme?.lowercased() == "https" {
            wsComponents.scheme = "wss"
        } else {
            wsComponents.scheme = "ws"
        }
        guard let wsURL = wsComponents.url else {
            throw MulticaAPIError.invalidURL(httpURL.absoluteString)
        }

        var request = URLRequest(url: wsURL)
        request.httpMethod = "GET"
        request.timeoutInterval = max(configuration.requestTimeout, 60)
        // Intentionally do not set Origin header (Multica hub accepts empty Origin for native clients).
        return (request, token)
    }

    // MARK: - Legacy SSE Request Builder (Retained for Compatibility)

    public func makeEventStreamRequest(
        for explicitProfile: ServerProfile? = nil,
        lastEventId: String? = nil,
        threadId: String? = nil
    ) async throws -> URLRequest {
        let profile: ServerProfile
        if let explicitProfile {
            profile = explicitProfile
        } else {
            profile = try await resolveActiveProfile()
        }

        var token = profile.apiToken
        if token.isEmpty {
            token = (try? await authManager.token(for: profile.id)) ?? ""
        }
        if token.isEmpty && !configuration.allowEmptyToken {
            throw MulticaAPIError.missingToken
        }

        var queryItems: [URLQueryItem] = []
        if !profile.workspaceId.isEmpty {
            queryItems.append(URLQueryItem(name: "workspace_id", value: profile.workspaceId))
        }
        if let threadId, !threadId.isEmpty {
            queryItems.append(URLQueryItem(name: "thread_id", value: threadId))
        }

        let url = try buildURL(
            baseURL: profile.baseURL,
            fullPath: configuration.eventsPath,
            queryItems: queryItems
        )

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = max(configuration.requestTimeout, 300)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if configuration.sendWorkspaceHeader {
            applyWorkspaceHeaders(from: profile, to: &request)
        }
        if let lastEventId, !lastEventId.isEmpty {
            request.setValue(lastEventId, forHTTPHeaderField: "Last-Event-ID")
        }
        return request
    }

    // MARK: - Internal Helpers

    private func resolveActiveProfile() async throws -> ServerProfile {
        guard let profile = try await authManager.activeProfileWithToken() else {
            throw MulticaAPIError.noActiveProfile
        }
        return profile
    }

    private func buildAccountRequest(
        method: String,
        relativePath: String,
        explicitBaseURL: URL?,
        explicitToken: String?
    ) async throws -> URLRequest {
        let profile: ServerProfile
        if let explicitBaseURL {
            profile = ServerProfile(
                name: "Connection Test",
                baseURL: explicitBaseURL,
                apiToken: explicitToken ?? "",
                workspaceId: "",
                workspaceSlug: nil
            )
        } else {
            var active = try await resolveActiveProfile()
            if let explicitToken {
                active.apiToken = explicitToken
            }
            profile = active
        }
        return try makeJSONRequest(
            profile: profile,
            method: method,
            relativePath: relativePath,
            extraQueryItems: [],
            bodyData: nil,
            includeWorkspaceHeaders: false
        )
    }

    private func buildRequest(
        method: String,
        relativePath: String,
        extraQueryItems: [URLQueryItem] = []
    ) async throws -> URLRequest {
        let profile = try await resolveActiveProfile()
        return try makeJSONRequest(
            profile: profile,
            method: method,
            relativePath: relativePath,
            extraQueryItems: extraQueryItems,
            bodyData: nil,
            includeWorkspaceHeaders: true
        )
    }

    private func buildRequest<Body: Encodable>(
        method: String,
        relativePath: String,
        extraQueryItems: [URLQueryItem] = [],
        body: Body
    ) async throws -> URLRequest {
        let profile = try await resolveActiveProfile()
        let encodedBody: Data
        do {
            encodedBody = try MulticaJSONCoding.makeEncoder().encode(body)
        } catch {
            throw MulticaAPIError.encodingFailure(error.localizedDescription)
        }
        return try makeJSONRequest(
            profile: profile,
            method: method,
            relativePath: relativePath,
            extraQueryItems: extraQueryItems,
            bodyData: encodedBody,
            includeWorkspaceHeaders: true
        )
    }

    private func makeJSONRequest(
        profile: ServerProfile,
        method: String,
        relativePath: String,
        extraQueryItems: [URLQueryItem],
        bodyData: Data?,
        includeWorkspaceHeaders: Bool
    ) throws -> URLRequest {
        if profile.apiToken.isEmpty && !configuration.allowEmptyToken {
            throw MulticaAPIError.missingToken
        }

        var queryItems = extraQueryItems
        if includeWorkspaceHeaders && configuration.includeWorkspaceQueryParam, !profile.workspaceId.isEmpty {
            queryItems.append(URLQueryItem(name: "workspace_id", value: profile.workspaceId))
        }

        let trimmedPrefix = configuration.apiPathPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let trimmedRelative = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let combinedPath = trimmedPrefix.isEmpty
            ? "/\(trimmedRelative)"
            : "/\(trimmedPrefix)/\(trimmedRelative)"

        let url = try buildURL(
            baseURL: profile.baseURL,
            fullPath: combinedPath,
            queryItems: queryItems
        )

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = configuration.requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(MulticaAPIConfiguration.clientPlatformName, forHTTPHeaderField: "X-Client-Platform")
        request.setValue(configuration.clientVersion, forHTTPHeaderField: "X-Client-Version")
        request.setValue(MulticaAPIConfiguration.clientPlatformName, forHTTPHeaderField: "X-Client-OS")
        if !profile.apiToken.isEmpty {
            request.setValue("Bearer \(profile.apiToken)", forHTTPHeaderField: "Authorization")
        }
        if includeWorkspaceHeaders && configuration.sendWorkspaceHeader {
            applyWorkspaceHeaders(from: profile, to: &request)
        }
        if let bodyData {
            request.httpBody = bodyData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func applyWorkspaceHeaders(from profile: ServerProfile, to request: inout URLRequest) {
        if let slug = nonEmpty(profile.workspaceSlug) {
            request.setValue(slug, forHTTPHeaderField: "X-Workspace-Slug")
        }
        if !profile.workspaceId.isEmpty {
            request.setValue(profile.workspaceId, forHTTPHeaderField: "X-Workspace-ID")
        }
    }

    private func buildURL(
        baseURL: URL,
        fullPath: String,
        queryItems: [URLQueryItem]
    ) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            throw MulticaAPIError.invalidURL(baseURL.absoluteString)
        }

        let basePath = components.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let targetPath = fullPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        if basePath.isEmpty {
            components.percentEncodedPath = "/\(targetPath)"
        } else if targetPath.isEmpty {
            components.percentEncodedPath = "/\(basePath)"
        } else {
            components.percentEncodedPath = "/\(basePath)/\(targetPath)"
        }

        if !queryItems.isEmpty {
            var existing = components.queryItems ?? []
            existing.append(contentsOf: queryItems)
            components.queryItems = existing
        }

        guard let finalURL = components.url else {
            throw MulticaAPIError.invalidURL("\(baseURL.absoluteString)\(fullPath)")
        }
        return finalURL
    }

    private func encodePathSegment(_ raw: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    private func execute(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch let apiError as MulticaAPIError {
            throw apiError
        } catch let error where error.isCancellationError {
            throw CancellationError()
        } catch {
            throw MulticaAPIError.networkFailure(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw MulticaAPIError.invalidResponse
        }

        try validateStatusCode(httpResponse, body: data)
        return data
    }

    private func validateStatusCode(_ response: HTTPURLResponse, body: Data) throws {
        let statusCode = response.statusCode
        guard !(200...299).contains(statusCode) else { return }

        let parsedError = try? MulticaJSONCoding.makeDecoder().decode(WireErrorPayload.self, from: body)
        let code = parsedError?.resolvedCode
        let message = parsedError?.resolvedMessage ?? {
            let text = String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : String(text.prefix(240))
        }()

        switch statusCode {
        case 401:
            throw MulticaAPIError.unauthorized(message: message)
        case 403:
            throw MulticaAPIError.forbidden(message: message)
        case 404:
            throw MulticaAPIError.notFound(message: message)
        case 429:
            let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
            throw MulticaAPIError.rateLimited(retryAfterSeconds: retryAfter, message: message)
        case 500...599:
            throw MulticaAPIError.serverError(statusCode: statusCode, code: code, message: message)
        default:
            throw MulticaAPIError.httpError(statusCode: statusCode, code: code, message: message)
        }
    }

    private func decodeIssues(from data: Data) throws -> [WireIssueDTO] {
        let decoder = MulticaJSONCoding.makeDecoder()
        if let wrapped = try? decoder.decode(WireIssueListEnvelope.self, from: data) {
            return wrapped.issues
        }
        return try decodeCollection(from: data)
    }

    private func decodeCollection<T: Decodable>(from data: Data) throws -> [T] {
        let decoder = MulticaJSONCoding.makeDecoder()
        if let direct = try? decoder.decode([T].self, from: data) {
            return direct
        }
        if let wrapped = try? decoder.decode(GenericEnvelope<[T]>.self, from: data),
           let value = wrapped.value {
            return value
        }
        do {
            return try decoder.decode([T].self, from: data)
        } catch {
            throw MulticaAPIError.decodingFailure(describeDecodingError(error, rawData: data))
        }
    }

    private func decodeObject<T: Decodable>(_ type: T.Type = T.self, from data: Data) throws -> T {
        let decoder = MulticaJSONCoding.makeDecoder()
        if let direct = try? decoder.decode(T.self, from: data) {
            return direct
        }
        if let wrapped = try? decoder.decode(GenericEnvelope<T>.self, from: data),
           let value = wrapped.value {
            return value
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw MulticaAPIError.decodingFailure(describeDecodingError(error, rawData: data))
        }
    }

    private func decodeStrictObject<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = MulticaJSONCoding.makeDecoder()
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            if let wrapped = try? decoder.decode(GenericEnvelope<T>.self, from: data),
               let value = wrapped.value {
                return value
            }
            throw MulticaAPIError.decodingFailure(describeDecodingError(error, rawData: data))
        }
    }

    private func decodeStrictCollection<T: Decodable>(_ type: T.Type, from data: Data) throws -> [T] {
        let decoder = MulticaJSONCoding.makeDecoder()
        do {
            return try decoder.decode([T].self, from: data)
        } catch {
            if let wrapped = try? decoder.decode(GenericEnvelope<[T]>.self, from: data),
               let value = wrapped.value {
                return value
            }
            throw MulticaAPIError.decodingFailure(describeDecodingError(error, rawData: data))
        }
    }

    private func classifyConnectionError(_ error: Error, endpoint: String) -> MulticaConnectionTestResult {
        if let apiError = error as? MulticaAPIError {
            switch apiError {
            case .networkFailure(let message):
                return .networkUnreachable(message: "无法访问 \(endpoint)，请检查网络、VPN/代理、TLS 证书或服务器地址。", detail: message)
            case .invalidURL(let detail):
                return .networkUnreachable(message: "服务器 URL 格式无效。", detail: detail)
            case .invalidResponse:
                return .networkUnreachable(message: "服务器返回了非 HTTP 响应。", detail: nil)
            case .noActiveProfile:
                return .authenticationFailed(statusCode: nil, message: "尚未配置有效的 Multica 服务器配置。")
            case .missingToken:
                return .authenticationFailed(statusCode: nil, message: "缺少 API Token。")
            case .unauthorized(let message):
                return .authenticationFailed(statusCode: 401, message: message ?? "Token 无效或已过期 (401 Unauthorized)。")
            case .forbidden(let message):
                return .authenticationFailed(statusCode: 403, message: message ?? "当前账号无访问权限 (403 Forbidden)。")
            case .decodingFailure(let detail):
                return .decodingMismatch(message: "\(endpoint) 响应结构与 Multica API 不匹配。", detail: detail)
            case .notFound(let message):
                return .serverError(statusCode: 404, message: message ?? "\(endpoint) 返回 404，请确认 Base URL 是否指向 Multica API 服务（如 https://api.multica.ai）。")
            case .rateLimited(_, let message):
                return .serverError(statusCode: 429, message: message ?? "请求过于频繁 (429)。")
            case .serverError(let code, _, let message):
                return .serverError(statusCode: code, message: message ?? "服务端内部错误 (HTTP \(code))。")
            case .httpError(let code, _, let message):
                return .serverError(statusCode: code, message: message ?? "HTTP 错误 (status \(code))。")
            case .encodingFailure(let detail):
                return .serverError(statusCode: 0, message: "请求编码失败：\(detail)")
            case .notImplemented:
                return .serverError(statusCode: 0, message: "接口未实现。")
            }
        }
        return .networkUnreachable(message: "无法连接到 \(endpoint)。", detail: error.localizedDescription)
    }

    private func describeDecodingError(_ error: Error, rawData: Data) -> String {
        let preview = String(decoding: rawData.prefix(120), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if preview.lowercased().hasPrefix("<!doctype html") || preview.lowercased().hasPrefix("<html") {
            return "返回内容是 HTML 页面而非 JSON，请检查 Base URL 是否指向 API 端点（如 https://api.multica.ai）而非前端页面。"
        }
        if let decodingError = error as? DecodingError {
            switch decodingError {
            case .keyNotFound(let key, let ctx):
                let path = ctx.codingPath.map(\.stringValue).joined(separator: ".")
                return "缺少预期字段 `\(key.stringValue)`" + (path.isEmpty ? "" : "（路径: \(path)）")
            case .typeMismatch(let type, let ctx):
                let path = ctx.codingPath.map(\.stringValue).joined(separator: ".")
                return "字段类型不匹配（期望 \(type)）" + (path.isEmpty ? "" : "（路径: \(path)）")
            case .valueNotFound(let type, let ctx):
                let path = ctx.codingPath.map(\.stringValue).joined(separator: ".")
                return "必填字段为空（期望 \(type)）" + (path.isEmpty ? "" : "（路径: \(path)）")
            case .dataCorrupted(let ctx):
                return "非合法 JSON 或数据格式错误：\(ctx.debugDescription)"
            @unknown default:
                return decodingError.localizedDescription
            }
        }
        return error.localizedDescription
    }

    // MARK: - Projects & Session Project Context

    /// Fetches workspace projects (`GET /api/projects`) for the composer's Project Context picker.
    public func fetchProjects() async throws -> [MulticaProject] {
        let request = try await buildRequest(method: "GET", relativePath: "projects")
        let data = try await execute(request)
        guard !data.isEmpty else { return [] }
        let dtos: [WireProjectDTO] = try decodeCollection(from: data)
        return dtos.map { $0.toDomain() }
    }

    /// Updates or clears `project_id` on a Direct Chat session (`PATCH /api/chat/sessions/{id}`).
    public func updateChatSessionProject(sessionId: String, projectId: String?) async throws {
        let resourceId = ChatThread.extractResourceId(from: sessionId)
        let encodedId = encodePathSegment(resourceId)
        let payloadObject: [String: Any] = ["project_id": projectId as Any? ?? NSNull()]
        let bodyData = try JSONSerialization.data(withJSONObject: payloadObject, options: [])
        let profile = try await resolveActiveProfile()
        let request = try makeJSONRequest(
            profile: profile,
            method: "PATCH",
            relativePath: "chat/sessions/\(encodedId)",
            extraQueryItems: [],
            bodyData: bodyData,
            includeWorkspaceHeaders: true
        )
        _ = try await execute(request)
    }

    /// Renames a Direct Chat session (`PATCH /api/chat/sessions/{id}`).
    ///
    /// Official Multica handler `UpdateChatSession` accepts exactly one of `title` or
    /// `project_id`. Title is trimmed; empty titles and titles longer than 200 runes
    /// are rejected by the server.
    public func updateChatSessionTitle(sessionId: String, title: String) async throws {
        let resourceId = ChatThread.extractResourceId(from: sessionId)
        let encodedId = encodePathSegment(resourceId)
        guard let normalized = ChatSessionRenamePolicy.normalizedTitle(title) else {
            throw MulticaAPIError.httpError(
                statusCode: 400,
                code: "invalid_title",
                message: "标题不能为空"
            )
        }
        let payloadObject: [String: Any] = ["title": normalized]
        let bodyData = try JSONSerialization.data(withJSONObject: payloadObject, options: [])
        let profile = try await resolveActiveProfile()
        let request = try makeJSONRequest(
            profile: profile,
            method: "PATCH",
            relativePath: "chat/sessions/\(encodedId)",
            extraQueryItems: [],
            bodyData: bodyData,
            includeWorkspaceHeaders: true
        )
        _ = try await execute(request)
    }

    // MARK: - Authenticated Image Requests & Attachment Upload

    /// Builds an authenticated `URLRequest` for loading inline Markdown images from the active
    /// Multica server (resolving relative paths and attaching Bearer + workspace headers ONLY
    /// for same-origin requests so credentials never leak to third-party hosts).
    public func authenticatedImageRequest(for urlString: String) async -> URLRequest? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let profile = try? await resolveActiveProfile()
        let resolvedURL: URL?
        if let direct = URL(string: trimmed), direct.scheme != nil {
            resolvedURL = direct
        } else if let base = profile?.baseURL {
            resolvedURL = URL(string: trimmed, relativeTo: base)?.absoluteURL
        } else {
            resolvedURL = nil
        }

        guard let finalURL = resolvedURL else { return nil }
        var request = URLRequest(url: finalURL)
        request.cachePolicy = .returnCacheDataElseLoad
        request.timeoutInterval = 20

        if let profile,
           let baseHost = profile.baseURL.host?.lowercased(),
           let targetHost = finalURL.host?.lowercased(),
           baseHost == targetHost {
            if !profile.apiToken.isEmpty {
                request.setValue("Bearer \(profile.apiToken)", forHTTPHeaderField: "Authorization")
            }
            if !profile.workspaceId.isEmpty {
                request.setValue(profile.workspaceId, forHTTPHeaderField: "X-Workspace-Id")
            }
            if let slug = profile.workspaceSlug, !slug.isEmpty {
                request.setValue(slug, forHTTPHeaderField: "X-Workspace-Slug")
            }
        }
        return request
    }

    /// Uploads a local file attachment via `POST /api/upload` (multipart/form-data) and returns
    /// the resolved remote URL when supported by the backend.
    public func uploadAttachment(_ fileURL: URL) async throws -> String? {
        guard fileURL.isFileURL else { return fileURL.absoluteString }
        let fileData = try Data(contentsOf: fileURL)
        let profile = try await resolveActiveProfile()
        let boundary = "Boundary-\(UUID().uuidString)"
        let filename = fileURL.lastPathComponent.isEmpty ? "image.png" : fileURL.lastPathComponent
        let mimeType = Self.mimeType(for: fileURL)

        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(fileData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let trimmedPrefix = configuration.apiPathPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let combinedPath = trimmedPrefix.isEmpty ? "/upload" : "/\(trimmedPrefix)/upload"
        let url = try buildURL(baseURL: profile.baseURL, fullPath: combinedPath, queryItems: [])
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !profile.apiToken.isEmpty {
            request.setValue("Bearer \(profile.apiToken)", forHTTPHeaderField: "Authorization")
        }
        if !profile.workspaceId.isEmpty {
            request.setValue(profile.workspaceId, forHTTPHeaderField: "X-Workspace-Id")
        }
        if let slug = profile.workspaceSlug, !slug.isEmpty {
            request.setValue(slug, forHTTPHeaderField: "X-Workspace-Slug")
        }

        let responseData = try await execute(request)
        guard let json = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            return nil
        }
        let nested = (json["data"] as? [String: Any]) ?? (json["file"] as? [String: Any]) ?? json
        let rawURL = (nested["url"] as? String)
            ?? (nested["file_url"] as? String)
            ?? (nested["path"] as? String)
            ?? (json["url"] as? String)
        guard let rawURL = nonEmpty(rawURL) else { return nil }
        if let parsed = URL(string: rawURL), parsed.scheme != nil {
            return parsed.absoluteString
        }
        return URL(string: rawURL, relativeTo: profile.baseURL)?.absoluteURL.absoluteString ?? rawURL
    }

    private func resolveOutgoingAttachments(_ attachments: [URL]) async -> [URL] {
        guard !attachments.isEmpty else { return [] }
        var resolved: [URL] = []
        resolved.reserveCapacity(attachments.count)
        for url in attachments {
            if url.isFileURL, let uploaded = try? await uploadAttachment(url), let remote = URL(string: uploaded) {
                resolved.append(remote)
            } else {
                resolved.append(url)
            }
        }
        return resolved
    }

    private static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic", "heif": return "image/heic"
        case "tiff", "tif": return "image/tiff"
        case "pdf": return "application/pdf"
        default: return "application/octet-stream"
        }
    }

    private func formattedContentWithAttachments(text: String, attachments: [URL]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !attachments.isEmpty else { return trimmed }

        var imageMarkdownLines: [String] = []
        var otherLines: [String] = []
        for url in attachments {
            let name = url.lastPathComponent.isEmpty ? "image.png" : url.lastPathComponent
            if ComposerPasteboardImageHelper.isImageFileURL(url) {
                imageMarkdownLines.append("![\(name)](\(url.absoluteString))")
            } else {
                otherLines.append("- \(name) (\(url.absoluteString))")
            }
        }

        var sections: [String] = []
        if !trimmed.isEmpty {
            sections.append(trimmed)
        }
        if !imageMarkdownLines.isEmpty {
            sections.append(imageMarkdownLines.joined(separator: "\n"))
        }
        if !otherLines.isEmpty {
            sections.append("Attachments:\n" + otherLines.joined(separator: "\n"))
        }
        return sections.joined(separator: "\n\n")
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
