import Foundation

/// Authenticated user returned by `GET /api/me`.
public struct MulticaUser: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public let name: String
    public let email: String
    public let avatarUrl: String?

    public init(
        id: String,
        name: String,
        email: String,
        avatarUrl: String? = nil
    ) {
        self.id = id
        self.name = name
        self.email = email
        self.avatarUrl = avatarUrl
    }
}

/// Workspace metadata returned by `GET /api/workspaces`.
public struct MulticaWorkspace: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public let name: String
    public let slug: String
    public let description: String?
    public let issuePrefix: String?

    public init(
        id: String,
        name: String,
        slug: String,
        description: String? = nil,
        issuePrefix: String? = nil
    ) {
        self.id = id
        self.name = name
        self.slug = slug
        self.description = description
        self.issuePrefix = issuePrefix
    }
}

/// Workspace issue status entry returned by `GET /api/issue-statuses`.
public struct MulticaIssueStatus: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public let slug: String
    public let name: String
    public let category: String?

    public init(
        id: String,
        slug: String,
        name: String,
        category: String? = nil
    ) {
        self.id = id
        self.slug = slug
        self.name = name
        self.category = category
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case slug
        case key
        case name
        case category
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        if let explicitSlug = try container.decodeIfPresent(String.self, forKey: .slug),
           !explicitSlug.isEmpty {
            self.slug = explicitSlug
        } else if let key = try container.decodeIfPresent(String.self, forKey: .key),
                  !key.isEmpty {
            self.slug = key
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.key,
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "Expected either `key` or `slug` on issue status."
                )
            )
        }
        self.name = try container.decode(String.self, forKey: .name)
        self.category = try container.decodeIfPresent(String.self, forKey: .category)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(slug, forKey: .slug)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(category, forKey: .category)
    }
}

/// Pull Request metadata returned by `GET /api/issues/{id}/pull-requests`.
public struct MulticaPullRequest: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public let provider: String
    public let repoOwner: String
    public let repoName: String
    public let number: Int
    public let title: String
    public let state: String
    public let htmlUrl: URL?
    public let branch: String?
    public let mergeable: Bool?
    public let mergeStateStatus: String?
    public let checksRollup: String?
    public let checksTotal: Int?
    public let checksPassed: Int?
    public let checksFailed: Int?
    public let checksRunning: Int?
    public let additions: Int?
    public let deletions: Int?
    public let changedFiles: Int?

    public init(
        id: String,
        provider: String = "github",
        repoOwner: String,
        repoName: String,
        number: Int,
        title: String,
        state: String,
        htmlUrl: URL? = nil,
        branch: String? = nil,
        mergeable: Bool? = nil,
        mergeStateStatus: String? = nil,
        checksRollup: String? = nil,
        checksTotal: Int? = nil,
        checksPassed: Int? = nil,
        checksFailed: Int? = nil,
        checksRunning: Int? = nil,
        additions: Int? = nil,
        deletions: Int? = nil,
        changedFiles: Int? = nil
    ) {
        self.id = id
        self.provider = provider
        self.repoOwner = repoOwner
        self.repoName = repoName
        self.number = number
        self.title = title
        self.state = state
        self.htmlUrl = htmlUrl
        self.branch = branch
        self.mergeable = mergeable
        self.mergeStateStatus = mergeStateStatus
        self.checksRollup = checksRollup
        self.checksTotal = checksTotal
        self.checksPassed = checksPassed
        self.checksFailed = checksFailed
        self.checksRunning = checksRunning
        self.additions = additions
        self.deletions = deletions
        self.changedFiles = changedFiles
    }

    public var displayReference: String {
        "\(repoOwner)/\(repoName)#\(number)"
    }

    public var isGitHub: Bool {
        provider.lowercased() == "github" && !repoOwner.isEmpty && !repoName.isEmpty && number > 0
    }

    public var githubDiffAPIURL: URL? {
        guard isGitHub else { return nil }
        return URL(string: "https://api.github.com/repos/\(repoOwner)/\(repoName)/pulls/\(number)")
    }

    public var checksSummaryText: String? {
        if let total = checksTotal, total > 0 {
            let passed = checksPassed ?? 0
            let failed = checksFailed ?? 0
            let running = checksRunning ?? 0
            if failed > 0 {
                return "CI \(passed)/\(total) 通过 · \(failed) 失败"
            }
            if running > 0 {
                return "CI \(passed)/\(total) 通过 · \(running) 运行中"
            }
            return "CI \(passed)/\(total) 全部通过"
        }
        guard let rollup = checksRollup, !rollup.isEmpty else { return nil }
        switch rollup.lowercased() {
        case "success": return "CI 通过"
        case "failure", "error": return "CI 失败"
        case "pending", "in_progress": return "CI 运行中"
        default: return "CI: \(rollup)"
        }
    }
}

/// Combined result of fetching an issue's PR metadata and (when available) unified diff.
public struct IssueDiffResult: Sendable, Equatable {
    public let files: [DiffFile]
    public let pullRequests: [MulticaPullRequest]
    public let fallbackNotice: String?

    public init(
        files: [DiffFile],
        pullRequests: [MulticaPullRequest] = [],
        fallbackNotice: String? = nil
    ) {
        self.files = files
        self.pullRequests = pullRequests
        self.fallbackNotice = fallbackNotice
    }
}

/// Assistant-suggested quick reply action pushed via `chat:quick_actions` or persisted on `ChatMessage`.
public struct ChatQuickAction: Identifiable, Codable, Sendable, Hashable {
    public var id: String { "\(label)|\(prompt)" }
    public let label: String
    public let prompt: String
    public let primary: Bool

    public init(label: String, prompt: String, primary: Bool = false) {
        self.label = label
        self.prompt = prompt
        self.primary = primary
    }
}

/// Kind of a Direct Chat message returned by Multica's chat message APIs.
public enum ChatMessageKind: String, Codable, Sendable, Hashable {
    case message
    case noResponse = "no_response"
    case onboardingKickoff = "onboarding_kickoff"
    case onboardingOpening = "onboarding_opening"
    case wakeup

    public static func parse(_ raw: String?) -> ChatMessageKind {
        guard let raw else { return .message }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ChatMessageKind(rawValue: normalized) ?? .message
    }
}

/// Trigger mechanism for a Direct Chat wakeup promise.
public enum ChatWakeupKind: String, Codable, Sendable, Hashable {
    case condition
    case at
    case check

    public static func parse(_ raw: String?) -> ChatWakeupKind {
        guard let raw else { return .check }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ChatWakeupKind(rawValue: normalized) ?? .check
    }

    public var localizedLabel: String {
        switch self {
        case .condition: return "条件等待"
        case .at: return "定时回调"
        case .check: return "周期检查"
        }
    }
}

/// Lifecycle state of a Direct Chat wakeup promise.
public enum ChatWakeupStatus: String, Codable, Sendable, Hashable {
    case active
    case fired
    case expired
    case cancelled
    case failed

    public static func parse(_ raw: String?) -> ChatWakeupStatus? {
        guard let raw else { return nil }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "active": return .active
        case "fired": return .fired
        case "expired": return .expired
        case "cancelled", "canceled": return .cancelled
        case "failed": return .failed
        default: return nil
        }
    }

    public var isTerminal: Bool {
        self != .active
    }

    public var localizedLabel: String {
        switch self {
        case .active: return "等待回调"
        case .fired: return "已回调"
        case .expired: return "已过期"
        case .cancelled: return "已取消"
        case .failed: return "回调失败"
        }
    }
}

/// A promise an Agent made in a Direct Chat to come back and report back later.
public struct ChatWakeupItem: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public let chatSessionId: String
    public let agentId: String?
    public let title: String
    public let instruction: String
    public let kind: ChatWakeupKind
    public let intervalSeconds: Int?
    public let fireAt: Date?
    public let nextEvalAt: Date?
    public let expiresAt: Date?
    public var status: ChatWakeupStatus
    public let endReason: String?
    public let endedAt: Date?
    public let checkCount: Int
    public let lastCheckNote: String?
    public let lastCheckedAt: Date?
    public let lastTaskId: String?
    public let lastTaskStatus: String?
    public let lastFiredAt: Date?
    public let lastError: String?
    public let sourceMessageId: String?
    public let sourceTaskId: String?
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: String,
        chatSessionId: String,
        agentId: String? = nil,
        title: String,
        instruction: String = "",
        kind: ChatWakeupKind,
        intervalSeconds: Int? = nil,
        fireAt: Date? = nil,
        nextEvalAt: Date? = nil,
        expiresAt: Date? = nil,
        status: ChatWakeupStatus,
        endReason: String? = nil,
        endedAt: Date? = nil,
        checkCount: Int = 0,
        lastCheckNote: String? = nil,
        lastCheckedAt: Date? = nil,
        lastTaskId: String? = nil,
        lastTaskStatus: String? = nil,
        lastFiredAt: Date? = nil,
        lastError: String? = nil,
        sourceMessageId: String? = nil,
        sourceTaskId: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.chatSessionId = chatSessionId
        self.agentId = agentId
        self.title = title
        self.instruction = instruction
        self.kind = kind
        self.intervalSeconds = intervalSeconds
        self.fireAt = fireAt
        self.nextEvalAt = nextEvalAt
        self.expiresAt = expiresAt
        self.status = status
        self.endReason = endReason
        self.endedAt = endedAt
        self.checkCount = checkCount
        self.lastCheckNote = lastCheckNote
        self.lastCheckedAt = lastCheckedAt
        self.lastTaskId = lastTaskId
        self.lastTaskStatus = lastTaskStatus
        self.lastFiredAt = lastFiredAt
        self.lastError = lastError
        self.sourceMessageId = sourceMessageId
        self.sourceTaskId = sourceTaskId
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var sourceMessageUUID: UUID? {
        guard let sourceMessageId, !sourceMessageId.isEmpty else { return nil }
        return MulticaIdentifierNormalizer.uuid(from: sourceMessageId)
    }

    /// Concise human-readable summary of cadence, trigger time, or deadline.
    public func scheduleSummary(referenceDate: Date = Date()) -> String {
        var parts: [String] = []
        switch kind {
        case .check:
            if let seconds = intervalSeconds, seconds > 0 {
                parts.append("每 \(Self.formatInterval(seconds))检查")
            } else {
                parts.append("周期检查")
            }
            if checkCount > 0 {
                parts.append("已查 \(checkCount) 次")
            }
            if status == .active, let expiresAt {
                parts.append("截止 \(Self.formatShortTimestamp(expiresAt, relativeTo: referenceDate))")
            }

        case .at:
            if let fireAt {
                parts.append("定时 \(Self.formatShortTimestamp(fireAt, relativeTo: referenceDate))")
            } else {
                parts.append("定时回调")
            }

        case .condition:
            parts.append("等待条件")
            if let expiresAt {
                parts.append("截止 \(Self.formatShortTimestamp(expiresAt, relativeTo: referenceDate))")
            }
        }
        return parts.joined(separator: " · ")
    }

    private static func formatInterval(_ seconds: Int) -> String {
        if seconds < 60 {
            return "\(seconds) 秒"
        }
        if seconds % 3600 == 0 {
            return "\(seconds / 3600) 小时"
        }
        if seconds % 60 == 0 {
            return "\(seconds / 60) 分钟"
        }
        let minutes = max(1, Int(round(Double(seconds) / 60.0)))
        return "\(minutes) 分钟"
    }

    private static func formatShortTimestamp(_ date: Date, relativeTo now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        if Calendar.current.isDate(date, inSameDayAs: now) {
            formatter.dateFormat = "HH:mm"
        } else {
            formatter.dateFormat = "MM-dd HH:mm"
        }
        return formatter.string(from: date)
    }
}

/// Structured result for Settings "测试连接", distinguishing network, auth, and schema errors.
public enum MulticaConnectionTestResult: Sendable, Equatable {
    case success(user: MulticaUser, workspaces: [MulticaWorkspace])
    case networkUnreachable(message: String, detail: String?)
    case authenticationFailed(statusCode: Int?, message: String)
    case decodingMismatch(message: String, detail: String?)
    case serverError(statusCode: Int, message: String)

    public var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }

    public var categoryTitle: String {
        switch self {
        case .success:
            return "连接成功"
        case .networkUnreachable:
            return "网络不可达"
        case .authenticationFailed:
            return "鉴权失败"
        case .decodingMismatch:
            return "JSON 解析不匹配"
        case .serverError(let code, _):
            return "服务端异常 (HTTP \(code))"
        }
    }

    public var summaryMessage: String {
        switch self {
        case .success(let user, let workspaces):
            return "已验证账号 \(user.name)（\(user.email)），发现 \(workspaces.count) 个 Workspace。"
        case .networkUnreachable(let message, _):
            return message
        case .authenticationFailed(_, let message):
            return message
        case .decodingMismatch(let message, _):
            return message
        case .serverError(_, let message):
            return message
        }
    }

    public var detailMessage: String? {
        switch self {
        case .networkUnreachable(_, let detail), .decodingMismatch(_, let detail):
            return detail
        case .authenticationFailed(let code, _):
            return code.map { "HTTP \($0)" }
        case .serverError(let code, _):
            return "HTTP \(code)"
        case .success:
            return nil
        }
    }
}
