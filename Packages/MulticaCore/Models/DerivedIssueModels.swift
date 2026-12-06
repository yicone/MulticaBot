import Foundation

// MARK: - Issue Creation Contract

/// Explicit user-confirmed payload sent to `POST /api/issues`.
public struct CreateIssueInput: Codable, Sendable, Equatable, Hashable {
    public var title: String
    public var description: String
    public var assigneeAgentId: String?
    public var status: String

    public init(
        title: String,
        description: String = "",
        assigneeAgentId: String? = nil,
        status: String = "todo"
    ) {
        self.title = title
        self.description = description
        self.assigneeAgentId = assigneeAgentId
        self.status = status
    }
}

/// Created Issue metadata returned by `MulticaServiceProtocol.createIssue(_:)`.
public struct CreatedIssueResult: Codable, Sendable, Equatable, Hashable {
    public let issueId: String
    public let identifier: String?
    public let title: String
    public let description: String
    public let status: String
    public let assigneeAgentId: String?
    public let createdAt: Date

    public var threadId: String {
        ChatThread.issueThreadId(issueId: issueId)
    }

    public var displayLabel: String {
        if let identifier, !identifier.isEmpty {
            return "\(identifier) · \(title)"
        }
        return title
    }

    public init(
        issueId: String,
        identifier: String? = nil,
        title: String,
        description: String = "",
        status: String = "todo",
        assigneeAgentId: String? = nil,
        createdAt: Date = Date()
    ) {
        self.issueId = issueId
        self.identifier = identifier
        self.title = title
        self.description = description
        self.status = status
        self.assigneeAgentId = assigneeAgentId
        self.createdAt = createdAt
    }
}

// MARK: - Chat-to-Issue Draft Card

/// Editable structured Issue draft shown inside the 「主调度」 conversation before any API call.
///
/// Creation is strictly opt-in: nothing is sent to the backend until the user clicks "确认创建".
public struct ChatIssueDraft: Identifiable, Codable, Sendable, Equatable, Hashable {
    public enum Source: String, Codable, Sendable, Hashable {
        case agentSuggestion
        case manualComposer
    }

    public let id: String
    public let sourceThreadId: String
    public let sourceMessageId: UUID?
    public let source: Source
    public var title: String
    public var description: String
    public var recommendedAgentId: String?
    public let createdAt: Date

    public init(
        id: String,
        sourceThreadId: String,
        sourceMessageId: UUID? = nil,
        source: Source,
        title: String,
        description: String = "",
        recommendedAgentId: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.sourceThreadId = sourceThreadId
        self.sourceMessageId = sourceMessageId
        self.source = source
        self.title = title
        self.description = description
        self.recommendedAgentId = recommendedAgentId
        self.createdAt = createdAt
    }

    public static func suggestionDraftId(for messageId: UUID) -> String {
        "draft:\(messageId.uuidString)"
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
        origin: BindingOrigin,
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

/// Key lifecycle milestones surfaced back into the 「主调度」 thread for associated Issues.
/// Routine `todo` / `in_progress` ticks are intentionally omitted to prevent feed spam.
public enum DerivedIssueMilestone: String, Codable, Sendable, Hashable, CaseIterable {
    case created
    case inReview
    case blocked
    case failed
    case completed

    public var displayLabel: String {
        switch self {
        case .created: return "已建单"
        case .inReview: return "待审查"
        case .blocked: return "阻塞"
        case .failed: return "运行失败"
        case .completed: return "已交付"
        }
    }

    public var signalCategory: MessageSignalCategory {
        switch self {
        case .created: return .milestone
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
        case .created, .completed:
            return false
        }
    }
}

/// Compact milestone card rendered inside the 「主调度」 stream when a linked Issue is created
/// or reaches a key milestone (`in_review`, `blocked`, `failed`, or `completed`).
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

// MARK: - Deterministic Draft & Reference Extractor

/// Local, deterministic extractor for Chat-to-Issue draft suggestions, manual composer drafts,
/// and workspace Issue identifier references (such as `AA-36` or `MUL-42`).
public enum ChatIssueDraftExtractor: Sendable {
    private static let explicitCreationKeywords: [String] = [
        "建议建单", "建单建议", "创建 issue", "新建 issue", "建个 issue", "建一个 issue",
        "可以建单", "是否建单", "是否创建 issue", "拆成 issue", "拆分 issue", "转成 issue",
        "派单给", "派发任务", "任务草案", "issue 草案", "issue 建议",
        "create an issue", "create issue", "open an issue", "file an issue", "issue draft",
    ]

    private static let titleFieldPrefixes: [String] = [
        "标题:", "标题：", "任务标题:", "任务标题：", "issue 标题:", "issue 标题：",
        "title:", "issue:", "task:",
    ]

    private static let descriptionFieldPrefixes: [String] = [
        "描述:", "描述：", "说明:", "说明：", "内容:", "内容：", "背景:", "背景：",
        "验收标准:", "验收标准：", "目标:", "目标：", "description:", "details:", "summary:",
    ]

    private static let assigneeFieldPrefixes: [String] = [
        "指派:", "指派：", "指派给:", "指派给：", "负责人:", "负责人：", "执行人:", "执行人：",
        "建议指派:", "建议指派：", "推荐指派:", "推荐指派：", "assignee:", "assign to:", "owner:",
    ]

    /// Extracts an editable Issue draft suggestion from a completed Lead agent message when it
    /// contains an explicit issue-creation / dispatch proposal or structured task draft.
    public static func extractSuggestion(
        from message: ChatMessageItem,
        in thread: ChatThread?,
        availableAgents: [AgentContact]
    ) -> ChatIssueDraft? {
        guard let thread else { return nil }
        guard case .agentText(let markdown, let isStreaming) = message.content, !isStreaming else {
            return nil
        }

        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let fields = parseStructuredFields(from: trimmed)
        let lower = trimmed.lowercased()
        let hasCreationSignal = explicitCreationKeywords.contains { lower.contains($0) }
        let hasStructuredDraft = fields.title != nil && (fields.description != nil || fields.assigneeRaw != nil)

        guard hasCreationSignal || hasStructuredDraft else {
            return nil
        }

        let resolvedTitle = fields.title
            ?? extractCandidateTitle(from: trimmed)
            ?? "来自主调度讨论的新任务"
        let resolvedDescription = fields.description
            ?? extractCandidateDescription(from: trimmed, excludingTitle: resolvedTitle)
        let resolvedAgentId = matchAgentId(
            explicitHint: fields.assigneeRaw,
            fullText: trimmed,
            availableAgents: availableAgents
        )

        return ChatIssueDraft(
            id: ChatIssueDraft.suggestionDraftId(for: message.id),
            sourceThreadId: thread.id,
            sourceMessageId: message.id,
            source: .agentSuggestion,
            title: resolvedTitle,
            description: resolvedDescription,
            recommendedAgentId: resolvedAgentId,
            createdAt: message.createdAt
        )
    }

    /// Builds an editable draft on demand when the user clicks "从当前讨论建单" in the composer bar.
    public static func draftFromConversationContext(
        thread: ChatThread,
        messages: [ChatMessageItem],
        availableAgents: [AgentContact],
        currentComposerText: String
    ) -> ChatIssueDraft {
        let trimmedComposer = currentComposerText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedComposer.isEmpty {
            let title = extractCandidateTitle(from: trimmedComposer) ?? String(trimmedComposer.prefix(80))
            let agentId = matchAgentId(explicitHint: nil, fullText: trimmedComposer, availableAgents: availableAgents)
            return ChatIssueDraft(
                id: "manual:\(UUID().uuidString)",
                sourceThreadId: thread.id,
                sourceMessageId: nil,
                source: .manualComposer,
                title: title,
                description: trimmedComposer,
                recommendedAgentId: agentId,
                createdAt: Date()
            )
        }

        // Reuse the latest Lead agent structured suggestion if one is already present.
        if let latestSuggestion = messages.reversed().compactMap({
            extractSuggestion(from: $0, in: thread, availableAgents: availableAgents)
        }).first {
            return ChatIssueDraft(
                id: "manual:\(UUID().uuidString)",
                sourceThreadId: thread.id,
                sourceMessageId: latestSuggestion.sourceMessageId,
                source: .manualComposer,
                title: latestSuggestion.title,
                description: latestSuggestion.description,
                recommendedAgentId: latestSuggestion.recommendedAgentId,
                createdAt: Date()
            )
        }

        // Otherwise synthesize from the most recent user prompt and agent reply.
        let recentTexts: [String] = messages.suffix(4).compactMap { item in
            switch item.content {
            case .userPrompt(let text, _):
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return clean.isEmpty ? nil : clean
            case .agentText(let markdown, false):
                let clean = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
                return clean.isEmpty ? nil : clean
            default:
                return nil
            }
        }

        let latestUserText = messages.reversed().compactMap { item -> String? in
            if case .userPrompt(let text, _) = item.content {
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return clean.isEmpty ? nil : clean
            }
            return nil
        }.first

        let seedForTitle = latestUserText ?? recentTexts.last ?? ""
        let title = extractCandidateTitle(from: seedForTitle) ?? "来自「\(thread.title)」的新任务"
        let combinedContext = recentTexts.joined(separator: "\n\n")
        let description = combinedContext.count > 600
            ? String(combinedContext.prefix(599)) + "…"
            : combinedContext
        let agentId = matchAgentId(explicitHint: nil, fullText: combinedContext, availableAgents: availableAgents)

        return ChatIssueDraft(
            id: "manual:\(UUID().uuidString)",
            sourceThreadId: thread.id,
            sourceMessageId: nil,
            source: .manualComposer,
            title: title,
            description: description,
            recommendedAgentId: agentId,
            createdAt: Date()
        )
    }

    /// Extracts deduplicated Issue identifier tokens (e.g. `AA-36`, `MUL-42`) from text.
    /// Callers MUST verify extracted identifiers against real workspace Issue threads before binding.
    public static func extractReferencedIssueIdentifiers(from text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let pattern = #"(?<![A-Za-z0-9_/-])([A-Za-z][A-Za-z0-9]{1,7}-\d{1,6})(?![A-Za-z0-9_-])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var seen = Set<String>()
        var results: [String] = []
        for match in matches where match.numberOfRanges >= 2 {
            let raw = nsText.substring(with: match.range(at: 1)).uppercased()
            // Ignore common non-issue technical tokens like UTF-8, HTTP-2, SHA-256, GPT-5.
            if ignoredIdentifierPrefixes.contains(where: { raw.hasPrefix($0) }) {
                continue
            }
            if seen.insert(raw).inserted {
                results.append(raw)
            }
        }
        return results
    }

    private static let ignoredIdentifierPrefixes: [String] = [
        "UTF-", "ISO-", "SHA-", "HTTP-", "TLS-", "SSL-", "GPT-", "ES-", "IOS-", "MACOS-", "X86-", "ARM-",
    ]

    // MARK: - Private Parsing Helpers

    private struct ParsedFields {
        var title: String?
        var description: String?
        var assigneeRaw: String?
    }

    private static func parseStructuredFields(from text: String) -> ParsedFields {
        var result = ParsedFields()
        var descriptionLines: [String] = []
        var collectingDescription = false

        for rawLine in text.components(separatedBy: .newlines) {
            let cleaned = stripLineDecorations(rawLine)
            if cleaned.isEmpty {
                if collectingDescription && !descriptionLines.isEmpty {
                    collectingDescription = false
                }
                continue
            }

            if let value = matchPrefixValue(in: cleaned, prefixes: titleFieldPrefixes) {
                result.title = sanitizeTitle(value)
                collectingDescription = false
                continue
            }
            if let value = matchPrefixValue(in: cleaned, prefixes: assigneeFieldPrefixes) {
                result.assigneeRaw = value
                collectingDescription = false
                continue
            }
            if let value = matchPrefixValue(in: cleaned, prefixes: descriptionFieldPrefixes) {
                if !value.isEmpty {
                    descriptionLines.append(value)
                }
                collectingDescription = true
                continue
            }

            if collectingDescription {
                descriptionLines.append(cleaned)
            }
        }

        if !descriptionLines.isEmpty {
            result.description = descriptionLines.joined(separator: "\n")
        }
        return result
    }

    private static func matchPrefixValue(in line: String, prefixes: [String]) -> String? {
        let lower = line.lowercased()
        for prefix in prefixes {
            if lower.hasPrefix(prefix) {
                let start = line.index(line.startIndex, offsetBy: prefix.count)
                return String(line[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private static func stripLineDecorations(_ raw: String) -> String {
        var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while line.hasPrefix("#") || line.hasPrefix("-") || line.hasPrefix("*") || line.hasPrefix(">") || line.hasPrefix("•") {
            line.removeFirst()
            line = line.trimmingCharacters(in: .whitespaces)
        }
        // Strip leading markdown bold markers around key names like `**标题**：...`
        line = line.replacingOccurrences(of: "**", with: "")
        line = line.replacingOccurrences(of: "__", with: "")
        return line.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractCandidateTitle(from text: String) -> String? {
        for rawLine in text.components(separatedBy: .newlines) {
            let cleaned = stripLineDecorations(rawLine)
            guard cleaned.count >= 4 else { continue }
            let lower = cleaned.lowercased()
            // Skip meta lead-in sentences when a more concrete line follows.
            if lower == "建议建单" || lower == "建单建议" || lower == "任务草案" || lower == "issue 草案" {
                continue
            }
            if let afterColon = extractInlineTitleAfterCreationPhrase(cleaned) {
                return sanitizeTitle(afterColon)
            }
            return sanitizeTitle(cleaned)
        }
        return nil
    }

    private static func extractInlineTitleAfterCreationPhrase(_ line: String) -> String? {
        let separators = ["：", ":"]
        for sep in separators {
            guard let range = line.range(of: sep) else { continue }
            let head = String(line[..<range.lowerBound]).lowercased()
            let tail = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty && explicitCreationKeywords.contains(where: { head.contains($0) }) {
                return tail
            }
        }
        return nil
    }

    private static func extractCandidateDescription(from text: String, excludingTitle title: String) -> String {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let filtered = lines.filter { line in
            let plain = stripLineDecorations(line)
            return plain != title
        }
        let body = (filtered.isEmpty ? lines : filtered).joined(separator: "\n")
        if body.count > 500 {
            return String(body.prefix(499)) + "…"
        }
        return body
    }

    private static func sanitizeTitle(_ raw: String) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if collapsed.count > 80 {
            return String(collapsed.prefix(79)) + "…"
        }
        return collapsed
    }

    private static func matchAgentId(
        explicitHint: String?,
        fullText: String,
        availableAgents: [AgentContact]
    ) -> String? {
        guard !availableAgents.isEmpty else { return nil }

        // Prefer non-Lead worker agents when scanning general text, unless explicitly named.
        let orderedAgents = availableAgents.sorted { lhs, rhs in
            if lhs.isLeadAgent != rhs.isLeadAgent {
                return !lhs.isLeadAgent && rhs.isLeadAgent
            }
            return lhs.name.count > rhs.name.count
        }

        if let hint = explicitHint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty {
            let lowerHint = hint.lowercased()
            if let matched = orderedAgents.first(where: { agent in
                lowerHint.contains(agent.name.lowercased())
                    || lowerHint.contains(agent.id.lowercased())
                    || (!agent.role.isEmpty && lowerHint.contains(agent.role.lowercased()))
            }) {
                return matched.id
            }
        }

        let lowerText = fullText.lowercased()
        // 1. Explicit `@AgentName` mention wins.
        if let mentioned = orderedAgents.first(where: { lowerText.contains("@\($0.name.lowercased())") }) {
            return mentioned.id
        }
        // 2. Named worker agent mention inside the proposal.
        if let worker = orderedAgents.first(where: { !$0.isLeadAgent && lowerText.contains($0.name.lowercased()) }) {
            return worker.id
        }
        // 3. Explicit role keyword (`codex`, `cursor`, `claude`) for worker agents.
        if let byRole = orderedAgents.first(where: {
            !$0.isLeadAgent && $0.role.count >= 3 && lowerText.contains($0.role.lowercased())
        }) {
            return byRole.id
        }
        return nil
    }
}
