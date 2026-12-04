import Foundation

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
    func answerBlocker(
        option: String,
        for issueId: String,
        in threadId: String
    ) async throws
    /// Unified diff text for the changes under review on `issueId`.
    func fetchDiff(forIssueId issueId: String, in threadId: String) async throws -> String
}

public extension MulticaServiceProtocol {
    func fetchDiff(forIssueId issueId: String, in threadId: String) async throws -> String {
        _ = (issueId, threadId)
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
    public var eventsPath: String
    public var requestTimeout: TimeInterval
    public var sendWorkspaceHeader: Bool
    public var includeWorkspaceQueryParam: Bool
    public var allowEmptyToken: Bool

    public init(
        apiPathPrefix: String = "/api/v1",
        eventsPath: String = "/api/v1/events/stream",
        requestTimeout: TimeInterval = 30,
        sendWorkspaceHeader: Bool = true,
        includeWorkspaceQueryParam: Bool = true,
        allowEmptyToken: Bool = false
    ) {
        self.apiPathPrefix = apiPathPrefix
        self.eventsPath = eventsPath
        self.requestTimeout = requestTimeout
        self.sendWorkspaceHeader = sendWorkspaceHeader
        self.includeWorkspaceQueryParam = includeWorkspaceQueryParam
        self.allowEmptyToken = allowEmptyToken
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
    /// a stable deterministic UUID so REST fetches and SSE updates match cleanly.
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
        // Mark as version 5 / RFC 4122 variant bits for valid UUID representation.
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
        case "running", "in_progress", "busy", "executing":
            return .running
        case "waiting_review", "waitingreview", "in_review", "review":
            return .waitingReview
        case "offline", "disconnected", "stopped":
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
        case "approved", "merged":
            return .approved
        case "changes_requested", "changesrequested", "needs_changes":
            return .changesRequested
        case "rejected", "closed", "declined":
            return .rejected
        default:
            return ReviewDecision(rawValue: raw) ?? .pending
        }
    }
}

// MARK: - Wire DTOs

struct WireAgentDTO: Decodable, Sendable {
    let id: String
    let name: String
    let role: String
    let model: String
    let runtimeId: String
    let status: String
    let avatarSymbol: String?

    func toDomain() -> AgentContact {
        AgentContact(
            id: id,
            name: name,
            role: role,
            model: model,
            runtimeId: runtimeId,
            status: WireStatusParser.agentStatus(from: status),
            avatarSymbol: avatarSymbol ?? Self.defaultSymbol(for: role)
        )
    }

    private static func defaultSymbol(for role: String) -> String {
        switch role.lowercased() {
        case "claude": return "sparkles"
        case "codex": return "terminal"
        case "cursor": return "chevron.left.forwardslash.chevron.right"
        default: return "cpu"
        }
    }
}

struct WireRuntimeDTO: Decodable, Sendable {
    let id: String
    let hostname: String
    let os: String
    let status: String
    let activeRunCount: Int
    let maxConcurrency: Int

    func toDomain() -> RuntimeNode {
        RuntimeNode(
            id: id,
            hostname: hostname,
            os: os,
            status: WireStatusParser.runtimeStatus(from: status),
            activeRunCount: activeRunCount,
            maxConcurrency: maxConcurrency
        )
    }
}

struct WireThreadDTO: Decodable, Sendable {
    let id: String
    let title: String
    let isGroup: Bool?
    let participants: [WireAgentDTO]?
    let activeIssueId: String?
    let unreadCount: Int?
    let lastActivityAt: Date?

    func toDomain() -> ChatThread {
        ChatThread(
            id: id,
            title: title,
            isGroup: isGroup ?? ((participants?.count ?? 0) > 1),
            participants: (participants ?? []).map { $0.toDomain() },
            activeIssueId: activeIssueId,
            unreadCount: unreadCount ?? 0,
            lastActivityAt: lastActivityAt ?? Date()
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

    // userPrompt
    let text: String?
    let attachments: [URL]?

    // agentText
    let markdown: String?
    let isStreaming: Bool?

    // liveRunStatus
    let runId: String?
    let currentStep: String?
    let elapsedSeconds: Int?
    let logs: [String]?
    let isCompleted: Bool?

    // reviewGate & blockerQuestion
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
                content: .agentText(markdown: markdown ?? text ?? "", isStreaming: isStreaming ?? false)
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

// MARK: - Request / Response Wire Payloads

private struct SendMessageRequestBody: Encodable, Sendable {
    let text: String
    let attachments: [String]
    let workspaceId: String?
}

private struct SteerRequestBody: Encodable, Sendable {
    let message: String
    let attachments: [String]
    let runId: String?
    let workspaceId: String?
}

private struct ReviewActionRequestBody: Encodable, Sendable {
    let decision: String
    let threadId: String
    let comment: String?
    let workspaceId: String?
}

private struct BlockerAnswerRequestBody: Encodable, Sendable {
    let option: String
    let threadId: String
    let workspaceId: String?
}

private struct WireSendMessageResponse: Decodable, Sendable {
    let threadId: String?
    let runId: String?
    let issueId: String?
    let agentId: String?
    let message: WireMessageDTO?
}

private struct WireSteerResponse: Decodable, Sendable {
    let threadId: String?
    let runId: String?
    let accepted: Bool?
    let message: WireMessageDTO?
}

private struct WireReviewActionResponse: Decodable, Sendable {
    let issueId: String?
    let status: String?
    let decision: String?
    let updatedAt: Date?
}

private struct WireBlockerAnswerResponse: Decodable, Sendable {
    let issueId: String?
    let selectedOption: String?
    let accepted: Bool?
}

private struct WireDiffPayload: Decodable, Sendable {
    struct Body: Decodable, Sendable {
        let diff: String?
        let patch: String?
        let unifiedDiff: String?

        var text: String? { diff ?? patch ?? unifiedDiff }
    }

    let diff: String?
    let patch: String?
    let unifiedDiff: String?
    let data: Body?

    var resolvedText: String? {
        diff ?? patch ?? unifiedDiff ?? data?.text
    }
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
        case error
        case code
        case message
        case detail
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

    var resolvedCode: String? {
        error?.code ?? code
    }

    var resolvedMessage: String? {
        error?.message ?? message ?? detail ?? errorString
    }
}

private struct GenericEnvelope<T: Decodable>: Decodable {
    let data: T?
    let items: T?
    let agents: T?
    let runtimes: T?
    let threads: T?
    let issues: T?
    let messages: T?

    var value: T? {
        data ?? items ?? agents ?? runtimes ?? threads ?? issues ?? messages
    }
}

// MARK: - MulticaAPIClient

/// Live HTTP client for connecting to a Multica Cloud or self-hosted backend.
///
/// Supports dynamic Cloud / Self-hosted `ServerProfile` switching via `AuthManaging`,
/// automatic Bearer token injection, structured error mapping, and deterministic
/// transport injection (`HTTPTransporting`) for unit tests.
public final class MulticaAPIClient: MulticaServiceProtocol, Sendable {
    public let configuration: MulticaAPIConfiguration
    private let authManager: any AuthManaging
    private let transport: any HTTPTransporting

    /// Preferred initializer wired to `AuthManaging` so switching active Cloud/Self-hosted
    /// profiles automatically updates subsequent requests and Bearer tokens.
    public init(
        authManager: any AuthManaging,
        transport: any HTTPTransporting = URLSessionHTTPTransport(),
        configuration: MulticaAPIConfiguration = MulticaAPIConfiguration()
    ) {
        self.authManager = authManager
        self.transport = transport
        self.configuration = configuration
    }

    /// Backwards-compatible initializer bound to a single `ServerProfile` + `AuthTokenStoring`.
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

    // MARK: - Core Fetch Endpoints

    public func fetchAgents() async throws -> [AgentContact] {
        let request = try await buildRequest(method: "GET", relativePath: "agents")
        let data = try await execute(request)
        let dtos: [WireAgentDTO] = try decodeCollection(from: data)
        return dtos.map { $0.toDomain() }
    }

    public func fetchRuntimes() async throws -> [RuntimeNode] {
        let request = try await buildRequest(method: "GET", relativePath: "runtimes")
        let data = try await execute(request)
        let dtos: [WireRuntimeDTO] = try decodeCollection(from: data)
        return dtos.map { $0.toDomain() }
    }

    public func fetchThreads() async throws -> [ChatThread] {
        let request = try await buildRequest(method: "GET", relativePath: "threads")
        let data = try await execute(request)
        let dtos: [WireThreadDTO] = try decodeCollection(from: data)
        return dtos.map { $0.toDomain() }
    }

    public func fetchMessages(for threadId: String) async throws -> [ChatMessageItem] {
        let encodedThreadId = encodePathSegment(threadId)
        let request = try await buildRequest(method: "GET", relativePath: "threads/\(encodedThreadId)/messages")
        let data = try await execute(request)

        // Prefer wire DTO format; fall back to native `ChatMessageItem` encoding if server mirrors domain schema.
        if let wireItems: [WireMessageDTO] = try? decodeCollection(from: data) {
            let mapped = wireItems.compactMap { $0.toDomain() }
            if !mapped.isEmpty || wireItems.isEmpty {
                return mapped
            }
        }
        return try decodeCollection(from: data)
    }

    // MARK: - Send Message & Steer Running Agent

    public func postMessage(
        text: String,
        attachments: [URL] = [],
        in threadId: String
    ) async throws -> SendMessageResponse {
        let profile = try await resolveActiveProfile()
        let encodedThreadId = encodePathSegment(threadId)
        let body = SendMessageRequestBody(
            text: text,
            attachments: attachments.map(\.absoluteString),
            workspaceId: profile.workspaceId.isEmpty ? nil : profile.workspaceId
        )
        let request = try await buildRequest(
            method: "POST",
            relativePath: "threads/\(encodedThreadId)/messages",
            body: body
        )
        let data = try await execute(request)
        guard !data.isEmpty else {
            return SendMessageResponse(threadId: threadId)
        }
        let wire: WireSendMessageResponse = try decodeObject(from: data)
        return SendMessageResponse(
            threadId: wire.threadId ?? threadId,
            message: wire.message?.toDomain(),
            runId: wire.runId,
            issueId: wire.issueId,
            agentId: wire.agentId
        )
    }

    public func sendMessage(
        text: String,
        attachments: [URL],
        in threadId: String
    ) async throws -> AsyncStream<ChatStreamUpdate> {
        let response = try await postMessage(text: text, attachments: attachments, in: threadId)
        return AsyncStream { continuation in
            if let agentId = response.agentId {
                continuation.yield(.agentStatusChanged(agentId: agentId, status: .running))
            }
            if let message = response.message {
                continuation.yield(.upsertMessage(message))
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
        let profile = try await resolveActiveProfile()
        let encodedThreadId = encodePathSegment(threadId)
        let body = SteerRequestBody(
            message: message,
            attachments: attachments.map(\.absoluteString),
            runId: runId,
            workspaceId: profile.workspaceId.isEmpty ? nil : profile.workspaceId
        )
        let request = try await buildRequest(
            method: "POST",
            relativePath: "threads/\(encodedThreadId)/steer",
            body: body
        )
        let data = try await execute(request)
        guard !data.isEmpty else {
            return SteerResponse(threadId: threadId, runId: runId, accepted: true)
        }
        let wire: WireSteerResponse = try decodeObject(from: data)
        return SteerResponse(
            threadId: wire.threadId ?? threadId,
            runId: wire.runId ?? runId,
            accepted: wire.accepted ?? true,
            message: wire.message?.toDomain()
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
            if let message = response.message {
                continuation.yield(.upsertMessage(message))
            }
            continuation.finish()
        }
    }

    // MARK: - Review Gate Actions (Approve / Reject / Request Changes)

    @discardableResult
    public func approveReviewGate(
        issueId: String,
        in threadId: String,
        comment: String? = nil
    ) async throws -> ReviewActionResponse {
        try await postReviewAction(
            endpointSuffix: "approve",
            decision: .approved,
            issueId: issueId,
            in: threadId,
            comment: comment
        )
    }

    @discardableResult
    public func rejectReviewGate(
        issueId: String,
        in threadId: String,
        reason: String? = nil
    ) async throws -> ReviewActionResponse {
        try await postReviewAction(
            endpointSuffix: "reject",
            decision: .rejected,
            issueId: issueId,
            in: threadId,
            comment: reason
        )
    }

    @discardableResult
    public func requestChangesOnReviewGate(
        issueId: String,
        in threadId: String,
        comment: String? = nil
    ) async throws -> ReviewActionResponse {
        try await postReviewAction(
            endpointSuffix: "request-changes",
            decision: .changesRequested,
            issueId: issueId,
            in: threadId,
            comment: comment
        )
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

    // MARK: - Blocker Question Answer

    @discardableResult
    public func answerBlockerQuestion(
        option: String,
        for issueId: String,
        in threadId: String
    ) async throws -> BlockerAnswerResponse {
        let profile = try await resolveActiveProfile()
        let encodedIssueId = encodePathSegment(issueId)
        let body = BlockerAnswerRequestBody(
            option: option,
            threadId: threadId,
            workspaceId: profile.workspaceId.isEmpty ? nil : profile.workspaceId
        )
        let request = try await buildRequest(
            method: "POST",
            relativePath: "issues/\(encodedIssueId)/blocker/answer",
            body: body
        )
        let data = try await execute(request)
        guard !data.isEmpty else {
            return BlockerAnswerResponse(issueId: issueId, selectedOption: option, accepted: true)
        }
        let wire: WireBlockerAnswerResponse = try decodeObject(from: data)
        return BlockerAnswerResponse(
            issueId: wire.issueId ?? issueId,
            selectedOption: wire.selectedOption ?? option,
            accepted: wire.accepted ?? true
        )
    }

    public func answerBlocker(
        option: String,
        for issueId: String,
        in threadId: String
    ) async throws {
        _ = try await answerBlockerQuestion(option: option, for: issueId, in: threadId)
    }

    // MARK: - SSE Request Builder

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
        if configuration.includeWorkspaceQueryParam, !profile.workspaceId.isEmpty {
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
        if configuration.sendWorkspaceHeader, !profile.workspaceId.isEmpty {
            request.setValue(profile.workspaceId, forHTTPHeaderField: "X-Workspace-Id")
        }
        if let lastEventId, !lastEventId.isEmpty {
            request.setValue(lastEventId, forHTTPHeaderField: "Last-Event-ID")
        }
        return request
    }

    // MARK: - Review Diff

    /// `GET issues/{id}/diff`. Accepts a raw unified diff body, or JSON carrying the text
    /// under `diff`, `patch` or `unified_diff` (optionally inside a `data` envelope).
    public func fetchDiff(forIssueId issueId: String, in threadId: String) async throws -> String {
        let encodedIssueId = encodePathSegment(issueId)
        var request = try await buildRequest(
            method: "GET",
            relativePath: "issues/\(encodedIssueId)/diff",
            extraQueryItems: threadId.isEmpty ? [] : [URLQueryItem(name: "thread_id", value: threadId)]
        )
        request.setValue("application/json, text/x-diff, text/plain", forHTTPHeaderField: "Accept")
        let data = try await execute(request)

        if let payload = try? MulticaJSONCoding.makeDecoder().decode(WireDiffPayload.self, from: data),
           let text = payload.resolvedText {
            return text
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw MulticaAPIError.decodingFailure("Diff response is not valid UTF-8 text.")
        }
        return text
    }

    // MARK: - Internal Helpers

    private func postReviewAction(
        endpointSuffix: String,
        decision: ReviewDecision,
        issueId: String,
        in threadId: String,
        comment: String?
    ) async throws -> ReviewActionResponse {
        let profile = try await resolveActiveProfile()
        let encodedIssueId = encodePathSegment(issueId)
        let body = ReviewActionRequestBody(
            decision: wireDecisionValue(for: decision),
            threadId: threadId,
            comment: comment,
            workspaceId: profile.workspaceId.isEmpty ? nil : profile.workspaceId
        )
        let request = try await buildRequest(
            method: "POST",
            relativePath: "issues/\(encodedIssueId)/review/\(endpointSuffix)",
            body: body
        )
        let data = try await execute(request)
        guard !data.isEmpty else {
            return ReviewActionResponse(issueId: issueId, decision: decision, updatedAt: nil)
        }
        let wire: WireReviewActionResponse = try decodeObject(from: data)
        let parsedDecision = (wire.decision ?? wire.status)
            .map(WireStatusParser.reviewDecision(from:)) ?? decision
        return ReviewActionResponse(
            issueId: wire.issueId ?? issueId,
            decision: parsedDecision,
            updatedAt: wire.updatedAt
        )
    }

    private func wireDecisionValue(for decision: ReviewDecision) -> String {
        switch decision {
        case .pending: return "pending"
        case .approved: return "approved"
        case .changesRequested: return "changes_requested"
        case .rejected: return "rejected"
        }
    }

    private func resolveActiveProfile() async throws -> ServerProfile {
        guard let profile = try await authManager.activeProfileWithToken() else {
            throw MulticaAPIError.noActiveProfile
        }
        return profile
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
            bodyData: nil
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
            bodyData: encodedBody
        )
    }

    private func makeJSONRequest(
        profile: ServerProfile,
        method: String,
        relativePath: String,
        extraQueryItems: [URLQueryItem],
        bodyData: Data?
    ) throws -> URLRequest {
        if profile.apiToken.isEmpty && !configuration.allowEmptyToken {
            throw MulticaAPIError.missingToken
        }

        var queryItems = extraQueryItems
        if configuration.includeWorkspaceQueryParam, !profile.workspaceId.isEmpty {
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
        if !profile.apiToken.isEmpty {
            request.setValue("Bearer \(profile.apiToken)", forHTTPHeaderField: "Authorization")
        }
        if configuration.sendWorkspaceHeader, !profile.workspaceId.isEmpty {
            request.setValue(profile.workspaceId, forHTTPHeaderField: "X-Workspace-Id")
        }
        if let bodyData {
            request.httpBody = bodyData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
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
        } catch is CancellationError {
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
            return text.isEmpty ? nil : text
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
            throw MulticaAPIError.decodingFailure(error.localizedDescription)
        }
    }

    private func decodeObject<T: Decodable>(from data: Data) throws -> T {
        let decoder = MulticaJSONCoding.makeDecoder()
        if let wrapped = try? decoder.decode(GenericEnvelope<T>.self, from: data),
           let value = wrapped.value {
            return value
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw MulticaAPIError.decodingFailure(error.localizedDescription)
        }
    }
}
