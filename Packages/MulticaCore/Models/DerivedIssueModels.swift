import Foundation

// MARK: - Lightweight Agent Option Prompt Card

/// A single clickable choice rendered inside an inline `AgentOptionPromptCard`.
public struct AgentOptionChoice: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: String
    /// Short key prefix such as `"A"`, `"B"`, `"1"`, or `nil` for plain confirm actions.
    public let key: String?
    /// Concise button label shown on the option pill.
    public let label: String
    /// Optional concise explanation shown when space permits or as tooltip/accessibility hint.
    public let detail: String?
    /// Exact user message sent back to the Agent when clicked.
    public let replyText: String
    /// Highlights the Agent's recommended option.
    public let isRecommended: Bool

    public init(
        id: String,
        key: String? = nil,
        label: String,
        detail: String? = nil,
        replyText: String,
        isRecommended: Bool = false
    ) {
        self.id = id
        self.key = key
        self.label = label
        self.detail = detail
        self.replyText = replyText
        self.isRecommended = isRecommended
    }

    public var pillDisplayTitle: String {
        if let key, !key.isEmpty {
            return "\(key)  \(label)"
        }
        return label
    }

    /// Complete prompt text shown in the hover preview and inserted into the composer on `Edit`.
    public var editablePromptText: String {
        let trimmedReply = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedReply.isEmpty {
            return trimmedReply
        }
        if let detail {
            let trimmedDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedDetail.isEmpty {
                return trimmedDetail
            }
        }
        return label
    }

    /// Additional context shown below `editablePromptText` in previews only when it adds new detail.
    public var supplementaryDetail: String? {
        guard let detail else { return nil }
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let mainText = editablePromptText
        if trimmed == mainText || mainText.contains(trimmed) {
            return nil
        }
        return trimmed
    }
}

/// Follow-up choices delivered by the server on a completed Agent message (`quick_actions`).
///
/// Clicking any option sends the selected choice directly as a user reply to the Agent.
/// Numbered lists, lettered plans, and confirmation questions in the message body never
/// synthesize a prompt; only non-empty server `quick_actions` do.
public struct AgentOptionPrompt: Identifiable, Codable, Sendable, Equatable, Hashable {
    public enum Source: String, Codable, Sendable, Equatable, Hashable {
        case serverQuickActions
    }

    public let id: String
    public let sourceMessageId: UUID
    public let question: String
    public let choices: [AgentOptionChoice]
    public let source: Source

    public init(
        sourceMessageId: UUID,
        question: String,
        choices: [AgentOptionChoice],
        source: Source = .serverQuickActions
    ) {
        self.id = "prompt:\(sourceMessageId.uuidString)"
        self.sourceMessageId = sourceMessageId
        self.question = question
        self.choices = choices
        self.source = source
    }
}


// MARK: - Thread <-> Derived Issue Association & Persistence

/// Persistent link between a conversation thread (typically the 「主调度」 hub) and a workspace Issue.
public struct DerivedIssueLink: Identifiable, Codable, Sendable, Equatable, Hashable {
    public enum BindingOrigin: String, Codable, Sendable, Hashable {
        case createdFromChat
        case referencedInChat
    }

    public let id: String
    public let sourceThreadId: String
    public let issueId: String
    public let issueThreadId: String
    public var issueIdentifier: String?
    public var issueTitle: String
    public var assigneeAgentId: String?
    public let origin: BindingOrigin
    public let createdAt: Date

    public init(
        sourceThreadId: String,
        issueId: String,
        issueIdentifier: String? = nil,
        issueTitle: String,
        assigneeAgentId: String? = nil,
        origin: BindingOrigin = .referencedInChat,
        createdAt: Date = Date()
    ) {
        let cleanId = ChatThread.extractResourceId(from: issueId)
        self.id = "\(sourceThreadId)::\(cleanId)"
        self.sourceThreadId = sourceThreadId
        self.issueId = cleanId
        self.issueThreadId = ChatThread.issueThreadId(issueId: cleanId)
        self.issueIdentifier = issueIdentifier
        self.issueTitle = issueTitle
        self.assigneeAgentId = assigneeAgentId
        self.origin = origin
        self.createdAt = createdAt
    }
}

/// Persistence abstraction for `Thread <-> Derived Issue` associations across app restarts.
public protocol DerivedIssueLinkStoring: Sendable {
    func loadLinks() -> [String: [DerivedIssueLink]]
    func saveLinks(_ linksByThread: [String: [DerivedIssueLink]])
}

/// `UserDefaults`-backed store for derived Issue associations (non-secret metadata only).
public final class UserDefaultsDerivedIssueLinkStore: DerivedIssueLinkStoring, Sendable {
    public static let defaultStorageKey = "multica.derived_issue_links.v1"

    private let suiteName: String?
    private let storageKey: String

    public init(
        suiteName: String? = nil,
        storageKey: String = UserDefaultsDerivedIssueLinkStore.defaultStorageKey
    ) {
        self.suiteName = suiteName
        self.storageKey = storageKey
    }

    public func loadLinks() -> [String: [DerivedIssueLink]] {
        let defaults = resolvedDefaults()
        guard let data = defaults.data(forKey: storageKey) else { return [:] }
        return (try? JSONDecoder().decode([String: [DerivedIssueLink]].self, from: data)) ?? [:]
    }

    public func saveLinks(_ linksByThread: [String: [DerivedIssueLink]]) {
        let defaults = resolvedDefaults()
        if linksByThread.isEmpty {
            defaults.removeObject(forKey: storageKey)
            return
        }
        if let data = try? JSONEncoder().encode(linksByThread) {
            defaults.set(data, forKey: storageKey)
        }
    }

    private func resolvedDefaults() -> UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }
}

/// Ephemeral in-memory store for isolated unit tests and SwiftUI previews.
public final class InMemoryDerivedIssueLinkStore: DerivedIssueLinkStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: [DerivedIssueLink]]

    public init(initial: [String: [DerivedIssueLink]] = [:]) {
        self.storage = initial
    }

    public func loadLinks() -> [String: [DerivedIssueLink]] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    public func saveLinks(_ linksByThread: [String: [DerivedIssueLink]]) {
        lock.lock()
        defer { lock.unlock() }
        storage = linksByThread
    }
}

// MARK: - Key-Milestone Feed-Back Cards

/// Key lifecycle milestones surfaced back into the 「主调度」 thread for tracked Issues.
/// Routine `todo` / `in_progress` ticks are intentionally omitted to prevent feed spam.
public enum DerivedIssueMilestone: String, Codable, Sendable, Hashable, CaseIterable {
    case inReview
    case blocked
    case failed
    case completed

    public var displayLabel: String {
        switch self {
        case .inReview: return "待审查"
        case .blocked: return "阻塞"
        case .failed: return "运行失败"
        case .completed: return "已交付"
        }
    }

    public var signalCategory: MessageSignalCategory {
        switch self {
        case .inReview: return .reviewApproval
        case .blocked: return .blocked
        case .failed: return .failure
        case .completed: return .verification
        }
    }

    public var requiresDecision: Bool {
        switch self {
        case .inReview, .blocked, .failed:
            return true
        case .completed:
            return false
        }
    }
}

/// Compact milestone card rendered inside the 「主调度」 stream when a tracked Issue reaches
/// a key milestone (`in_review`, `blocked`, `failed`, or delivery/acceptance `completed`).
public struct DerivedIssueProgressCard: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let sourceThreadId: String
    public let issueId: String
    public let issueThreadId: String
    public var issueIdentifier: String?
    public var issueTitle: String
    public var milestone: DerivedIssueMilestone
    public var summary: String
    public var recommendedNextStep: String
    public var sourceMessageId: UUID?
    public var actions: [LeadDispatchAction]
    public var createdAt: Date
    public var isResolved: Bool
    public var resolutionNote: String?

    public init(
        id: String,
        sourceThreadId: String,
        issueId: String,
        issueIdentifier: String? = nil,
        issueTitle: String,
        milestone: DerivedIssueMilestone,
        summary: String,
        recommendedNextStep: String = "",
        sourceMessageId: UUID? = nil,
        actions: [LeadDispatchAction] = [],
        createdAt: Date = Date(),
        isResolved: Bool = false,
        resolutionNote: String? = nil
    ) {
        let cleanId = ChatThread.extractResourceId(from: issueId)
        self.id = id
        self.sourceThreadId = sourceThreadId
        self.issueId = cleanId
        self.issueThreadId = ChatThread.issueThreadId(issueId: cleanId)
        self.issueIdentifier = issueIdentifier
        self.issueTitle = issueTitle
        self.milestone = milestone
        self.summary = summary
        self.recommendedNextStep = recommendedNextStep
        self.sourceMessageId = sourceMessageId
        self.actions = actions
        self.createdAt = createdAt
        self.isResolved = isResolved
        self.resolutionNote = resolutionNote
    }

    public var displayHeaderTitle: String {
        if let issueIdentifier, !issueIdentifier.isEmpty {
            return "\(issueIdentifier) · \(issueTitle)"
        }
        return issueTitle
    }

    public static func dedupeId(
        sourceThreadId: String,
        issueId: String,
        milestone: DerivedIssueMilestone,
        token: String
    ) -> String {
        let cleanId = ChatThread.extractResourceId(from: issueId)
        return "derived:\(sourceThreadId)::\(cleanId)::\(milestone.rawValue)::\(token)"
    }
}

// MARK: - Workspace Issue Identifier Reference Extractor

/// Extracts real Issue identifier tokens (e.g. `AA-33`, `AA-38`, `MUL-42`) mentioned in Lead replies.
public enum DerivedIssueReferenceExtractor: Sendable {
    private static let ignoredIdentifierPrefixes: [String] = [
        "UTF-", "ISO-", "SHA-", "HTTP-", "TLS-", "SSL-", "GPT-", "ES-", "IOS-", "MACOS-", "X86-", "ARM-",
    ]

    /// Strictly extracts Issue identifiers ONLY from completed Agent replies — never from user prompts.
    public static func extractReferencedIssueIdentifiers(from message: ChatMessageItem) -> [String] {
        guard case .agentText(let markdown, false) = message.content else {
            return []
        }
        return extractReferencedIssueIdentifiers(from: markdown)
    }

    private static let issueReferenceRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_/-])([A-Za-z][A-Za-z0-9]{1,7}-\d{1,6})(?![A-Za-z0-9_-])"#
    )

    /// Extracts deduplicated Issue identifier tokens from text.
    /// Callers MUST verify extracted identifiers against real workspace Issue threads before binding.
    public static func extractReferencedIssueIdentifiers(from text: String) -> [String] {
        guard !text.isEmpty, let regex = issueReferenceRegex else { return [] }

        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var seen = Set<String>()
        var results: [String] = []
        for match in matches where match.numberOfRanges >= 2 {
            let raw = nsText.substring(with: match.range(at: 1)).uppercased()
            if ignoredIdentifierPrefixes.contains(where: { raw.hasPrefix($0) }) {
                continue
            }
            if seen.insert(raw).inserted {
                results.append(raw)
            }
        }
        return results
    }
}
