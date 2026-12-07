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

/// Lightweight confirmation/choice prompt extracted from a completed Agent message.
///
/// Clicking any option sends the selected choice directly as a user reply to the Agent,
/// allowing the Agent (e.g. Mika) to execute Issue creation, assignment, or kickoff itself.
public struct AgentOptionPrompt: Identifiable, Codable, Sendable, Equatable, Hashable {
    public enum Source: String, Codable, Sendable, Equatable, Hashable {
        case extractedOptions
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
        source: Source = .extractedOptions
    ) {
        self.id = "prompt:\(sourceMessageId.uuidString)"
        self.sourceMessageId = sourceMessageId
        self.question = question
        self.choices = choices
        self.source = source
    }
}

/// Pure local, deterministic extractor for lightweight Agent confirmation/choice prompts.
public enum AgentOptionPromptExtractor: Sendable {
    private static let decisionQuestionCues: [String] = [
        "如何", "怎么", "怎么走", "走哪", "哪种", "哪个", "哪一个", "哪条", "哪项", "哪步",
        "选一个", "请选一个", "选哪", "选择", "请选择", "请确认", "确认",
        "拍板", "决定", "倾向", "偏好", "开工", "建单", "方案", "路线", "方向",
        "回复字母", "回复编号", "回复数字", "回个字母", "回个数字",
        "选 1", "选 2", "选1", "选2", "选 a", "选 b", "选a", "选b",
        "选哪个", "要哪", "是否", "要不要",
        "which option", "choose", "prefer", "proceed", "confirm", "how would you like", "pick", "select",
    ]

    private static let binaryConfirmationCues: [String] = [
        "是否确认", "确认开工吗", "要现在开工吗", "确认后我就", "确认后我直接",
        "需要我现在建单吗", "是否按此方案", "按这个方案执行吗", "要现在创建", "确认吗",
        "是否直接启动", "是否直接建单", "需要我直接开始", "要不要直接开工", "要不要直接建单",
        "可以开始了吗", "可以开工了吗", "请确认是否",
        "confirm to proceed", "shall i proceed", "ready to start", "want me to create",
    ]

    private static let maxDetailLinesBetweenOptions = 4

    /// Extracts a lightweight option prompt from a completed `.agentText` message, or `nil`
    /// when the message is still streaming or does not present explicit choices/confirmation.
    public static func extract(from message: ChatMessageItem) -> AgentOptionPrompt? {
        guard case .agentText(let markdown, let isStreaming) = message.content, !isStreaming else {
            return nil
        }

        let normalized = normalizeInputText(markdown)
        let stripped = stripFencedCodeBlocks(from: normalized)
        let lines = stripped
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }

        // 1. Prefer explicit lettered options (`A. ...`, `B. ...`, `方案 A：...`, `- **A** ...`).
        if let prompt = extractLetteredPrompt(from: lines, messageId: message.id) {
            return prompt
        }

        // 2. Numbered options (`1. ...`, `2. ...`) ONLY when paired with an explicit decision question.
        if let prompt = extractNumberedDecisionPrompt(from: lines, messageId: message.id) {
            return prompt
        }

        // 3. Explicit binary confirmation question at the end of the reply.
        if let prompt = extractBinaryConfirmationPrompt(from: lines, messageId: message.id) {
            return prompt
        }

        return nil
    }

    private static func normalizeInputText(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{200C}", with: "")
            .replacingOccurrences(of: "\u{200D}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
    }

    // MARK: - Pattern 1: Lettered Options (A / B / C ...)

    private struct RawOptionLine {
        let lineIndex: Int
        let key: String
        let body: String
    }

    private static func extractLetteredPrompt(from lines: [String], messageId: UUID) -> AgentOptionPrompt? {
        let punctuatedPattern = #"^(?:(?:#{1,6}|[-*•>])\s+)*(?:\*\*|__)?(?:(?:选项|方案|Option)\s*)?([A-E])(?:\*\*|__)?\s*[\.\)）、:：\-—](?:\*\*|__)?\s*(.+)$"#
        let wrappedPattern = #"^(?:(?:#{1,6}|[-*•>])\s+)*(?:\*\*|__)?[\(\（\[【]\s*(?:(?:选项|方案|Option)\s*)?([A-E])\s*[\)\）\]】](?:\*\*|__)?\s*[:：\-—]?\s*(.+)$"#
        let explicitSpacedPattern = #"^(?:(?:#{1,6}|[-*•>])\s+)*(?:\*\*|__)?(?:选项|方案|Option)\s*([A-E])(?:\*\*|__)?\s+(.+)$"#
        let regexes = [punctuatedPattern, wrappedPattern, explicitSpacedPattern].compactMap {
            try? NSRegularExpression(pattern: $0, options: [.caseInsensitive])
        }
        guard !regexes.isEmpty else { return nil }

        var matchedGroups: [[RawOptionLine]] = []
        var currentGroup: [RawOptionLine] = []

        for (index, line) in lines.enumerated() {
            if let option = parseOption(line: line, index: index, regexes: regexes) {
                let upperKey = option.key.uppercased()
                if currentGroup.isEmpty {
                    if upperKey == "A" {
                        currentGroup = [RawOptionLine(lineIndex: index, key: upperKey, body: option.body)]
                    }
                } else {
                    let expectedChar = UnicodeScalar(Int(("A" as UnicodeScalar).value) + currentGroup.count)
                    let expectedKey = expectedChar.map(String.init)
                    if upperKey == expectedKey && currentGroup.count < 5 {
                        currentGroup.append(RawOptionLine(lineIndex: index, key: upperKey, body: option.body))
                    } else {
                        if currentGroup.count >= 2 {
                            matchedGroups.append(currentGroup)
                        }
                        currentGroup = (upperKey == "A")
                            ? [RawOptionLine(lineIndex: index, key: upperKey, body: option.body)]
                            : []
                    }
                }
            } else if !currentGroup.isEmpty {
                let gap = index - (currentGroup.last?.lineIndex ?? index)
                if gap > maxDetailLinesBetweenOptions {
                    if currentGroup.count >= 2 {
                        matchedGroups.append(currentGroup)
                    }
                    currentGroup = []
                }
            }
        }
        if currentGroup.count >= 2 {
            matchedGroups.append(currentGroup)
        }

        // Use the last lettered option group (typically at the end of the Agent's reply).
        guard let group = matchedGroups.last, group.count >= 2 else { return nil }

        let firstOptionIndex = group[0].lineIndex
        let question = findQuestionLine(in: lines, before: firstOptionIndex, after: group.last?.lineIndex ?? firstOptionIndex)
        let hasAnyQuestionOrDecisionContext = (question != nil)
            || lines.contains { containsDecisionCue($0) || $0.contains("？") || $0.contains("?") }
        guard hasAnyQuestionOrDecisionContext else { return nil }

        let choices = group.map { raw -> AgentOptionChoice in
            buildChoice(messageId: messageId, key: raw.key, rawBody: raw.body)
        }
        return AgentOptionPrompt(
            sourceMessageId: messageId,
            question: question ?? "请选择下一步方案",
            choices: choices
        )
    }

    // MARK: - Pattern 2: Numbered Decision Options (1 / 2 / 3 ...)

    private static let circledNumberMap: [Character: String] = [
        "①": "1", "②": "2", "③": "3", "④": "4", "⑤": "5",
    ]

    private static func extractNumberedDecisionPrompt(from lines: [String], messageId: UUID) -> AgentOptionPrompt? {
        let punctuatedPattern = #"^(?:(?:#{1,6}|[-*•>])\s+)*(?:\*\*|__)?(?:(?:选项|方案|Option)\s*)?([1-5])(?:\*\*|__)?\s*[\.\)）、:：](?:\*\*|__)?\s*(.+)$"#
        let wrappedPattern = #"^(?:(?:#{1,6}|[-*•>])\s+)*(?:\*\*|__)?[\(\（\[【]\s*(?:(?:选项|方案|Option)\s*)?([1-5])\s*[\)\）\]】](?:\*\*|__)?\s*[:：\-—]?\s*(.+)$"#
        let explicitSpacedPattern = #"^(?:(?:#{1,6}|[-*•>])\s+)*(?:\*\*|__)?(?:选项|方案|Option)\s*([1-5])(?:\*\*|__)?\s+(.+)$"#
        let circledPattern = #"^(?:(?:#{1,6}|[-*•>])\s+)*(?:\*\*|__)?([①②③④⑤])(?:\*\*|__)?\s*[\.\)）、:：\-—]?\s*(.+)$"#
        let regexes = [punctuatedPattern, wrappedPattern, explicitSpacedPattern, circledPattern].compactMap {
            try? NSRegularExpression(pattern: $0, options: [.caseInsensitive])
        }
        guard !regexes.isEmpty else { return nil }

        var matchedGroups: [[RawOptionLine]] = []
        var currentGroup: [RawOptionLine] = []

        for (index, line) in lines.enumerated() {
            if let rawOption = parseOption(line: line, index: index, regexes: regexes) {
                let normalizedKey: String = {
                    if let first = rawOption.key.first, rawOption.key.count == 1, let mapped = circledNumberMap[first] {
                        return mapped
                    }
                    return rawOption.key
                }()
                let expectedKey = "\(currentGroup.count + 1)"
                if normalizedKey == expectedKey && currentGroup.count < 5 {
                    currentGroup.append(RawOptionLine(lineIndex: index, key: normalizedKey, body: rawOption.body))
                } else {
                    if currentGroup.count >= 2 {
                        matchedGroups.append(currentGroup)
                    }
                    currentGroup = (normalizedKey == "1")
                        ? [RawOptionLine(lineIndex: index, key: "1", body: rawOption.body)]
                        : []
                }
            } else if !currentGroup.isEmpty {
                let gap = index - (currentGroup.last?.lineIndex ?? index)
                if gap > maxDetailLinesBetweenOptions {
                    if currentGroup.count >= 2 {
                        matchedGroups.append(currentGroup)
                    }
                    currentGroup = []
                }
            }
        }
        if currentGroup.count >= 2 {
            matchedGroups.append(currentGroup)
        }

        guard let group = matchedGroups.last, group.count >= 2 else { return nil }

        // Strict guard for numbered lists: MUST have an explicit decision question adjacent to the list
        // or explicit "方案 1 / 选项 1" labeling so ordinary explanatory lists never misfire.
        let firstIdx = group[0].lineIndex
        let lastIdx = group[group.count - 1].lineIndex
        let hasExplicitOptionPrefix = lines[firstIdx].contains("方案")
            || lines[firstIdx].contains("选项")
            || lines[firstIdx].lowercased().contains("option")
        let question = findQuestionLine(in: lines, before: firstIdx, after: lastIdx)

        guard hasExplicitOptionPrefix || (question != nil && containsDecisionCue(question ?? "")) else {
            return nil
        }

        let choices = group.map { raw in
            buildChoice(messageId: messageId, key: raw.key, rawBody: raw.body)
        }
        return AgentOptionPrompt(
            sourceMessageId: messageId,
            question: question ?? "请选择执行方案",
            choices: choices
        )
    }

    // MARK: - Pattern 3: Explicit Binary Confirmation Question

    private static func extractBinaryConfirmationPrompt(from lines: [String], messageId: UUID) -> AgentOptionPrompt? {
        let tailLines = Array(lines.suffix(3))
        guard let confirmLine = tailLines.reversed().first(where: { line in
            let lower = line.lowercased()
            let isQuestion = line.contains("？") || line.contains("?") || lower.contains("请确认")
            return isQuestion && binaryConfirmationCues.contains(where: { lower.contains($0) })
        }) else {
            return nil
        }

        let cleanQuestion = cleanDisplayText(confirmLine, maxLength: 72)
        let lower = confirmLine.lowercased()
        let isCreateOrKickoff = lower.contains("建单") || lower.contains("开工") || lower.contains("创建") || lower.contains("启动")
        let confirmLabel = isCreateOrKickoff ? "确认建单并开工" : "确认按此方案执行"
        let confirmReply = isCreateOrKickoff ? "确认，按这个方案建单并开工。" : "确认，按这个方案执行。"

        return AgentOptionPrompt(
            sourceMessageId: messageId,
            question: cleanQuestion,
            choices: [
                AgentOptionChoice(
                    id: "\(messageId.uuidString):confirm",
                    key: nil,
                    label: confirmLabel,
                    detail: nil,
                    replyText: confirmReply,
                    isRecommended: true
                ),
                AgentOptionChoice(
                    id: "\(messageId.uuidString):hold",
                    key: nil,
                    label: "先暂缓，稍后再定",
                    detail: nil,
                    replyText: "先暂缓，等我补充调整后再开工。",
                    isRecommended: false
                ),
            ]
        )
    }

    // MARK: - Parsing Helpers

    private static func parseOption(
        line: String,
        index: Int,
        regexes: [NSRegularExpression]
    ) -> RawOptionLine? {
        let nsLine = line as NSString
        let range = NSRange(location: 0, length: nsLine.length)
        for regex in regexes {
            guard let match = regex.firstMatch(in: line, range: range),
                  match.numberOfRanges >= 3 else {
                continue
            }
            let key = nsLine.substring(with: match.range(at: 1))
            let body = nsLine.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            return RawOptionLine(lineIndex: index, key: key, body: body)
        }
        return nil
    }

    private static func buildChoice(messageId: UUID, key: String, rawBody: String) -> AgentOptionChoice {
        let lower = rawBody.lowercased()
        let isRecommended = lower.contains("推荐") || lower.contains("建议") || lower.contains("recommended")

        let plain = stripLeadingDuplicateKey(key, from: cleanMarkdownInline(rawBody))
        let (shortLabel, detail) = splitLabelAndDetail(from: plain)
        let conciseLabel = clampText(shortLabel, maxLength: 22)
        let replyText = "选择 \(key)：\(shortLabel)"

        return AgentOptionChoice(
            id: "\(messageId.uuidString):\(key)",
            key: key,
            label: conciseLabel,
            detail: detail ?? (plain == conciseLabel ? nil : plain),
            replyText: replyText,
            isRecommended: isRecommended
        )
    }

    private static func stripLeadingDuplicateKey(_ key: String, from text: String) -> String {
        var current = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let escapedKey = NSRegularExpression.escapedPattern(for: key)
        let pattern = #"^(?:(?:选项|方案|Option)\s*)?"# + escapedKey + #"(?:\s*[\.\)）、:：\-—]|\s+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return current
        }
        while true {
            let ns = current as NSString
            guard let match = regex.firstMatch(in: current, range: NSRange(location: 0, length: ns.length)),
                  match.range.location == 0 else {
                break
            }
            let remainder = ns.substring(from: match.range.length).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !remainder.isEmpty else { break }
            current = remainder
        }
        return current
    }

    private static func splitLabelAndDetail(from text: String) -> (String, String?) {
        // Strip trailing recommendation markers in parentheses from the compact label.
        var working = text
            .replacingOccurrences(of: "（推荐）", with: "")
            .replacingOccurrences(of: "(推荐)", with: "")
            .replacingOccurrences(of: "（建议）", with: "")
            .replacingOccurrences(of: "(建议)", with: "")
            .replacingOccurrences(of: "(Recommended)", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let primarySeparators = [" — ", " —— ", " - ", "：", ": "]
        for sep in primarySeparators {
            if let range = working.range(of: sep) {
                let head = String(working[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let tail = String(working[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if head.count >= 2 && head.count <= 26 {
                    return (head, tail.isEmpty ? nil : tail)
                }
            }
        }
        // Strip parenthetical sub-explanations for concise pill text.
        if let parenStart = working.range(of: "（"),
           let minIndex = working.index(working.startIndex, offsetBy: 2, limitedBy: working.endIndex),
           parenStart.lowerBound >= minIndex {
            let head = String(working[..<parenStart.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = String(working[parenStart.lowerBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "（）() "))
            if head.count >= 2 && head.count <= 26 {
                return (head, tail.isEmpty ? nil : tail)
            }
        }
        // Split long comma/semicolon-separated option descriptions after the first concise clause.
        let clauseSeparators = ["，", "；", "; "]
        for sep in clauseSeparators {
            if let range = working.range(of: sep) {
                let head = String(working[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let tail = String(working[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if head.count >= 4 && head.count <= 22 {
                    return (head, tail.isEmpty ? nil : tail)
                }
            }
        }
        working = working.trimmingCharacters(in: CharacterSet(charactersIn: "。.!！"))
        return (working, nil)
    }

    private static func findQuestionLine(in lines: [String], before firstOptionIndex: Int, after lastOptionIndex: Int) -> String? {
        let lowerBound = max(0, firstOptionIndex - 6)
        let upperBound = min(lines.count - 1, lastOptionIndex + 4)

        var fallbackQuestion: String?

        // 1. Prefer an explicit decision-cue line immediately before the option list.
        if lowerBound < firstOptionIndex {
            for idx in stride(from: firstOptionIndex - 1, through: lowerBound, by: -1) {
                let line = lines[idx]
                if containsDecisionCue(line) {
                    return cleanDisplayText(line, maxLength: 72)
                }
                if fallbackQuestion == nil, (line.contains("？") || line.contains("?")) {
                    fallbackQuestion = cleanDisplayText(line, maxLength: 72)
                }
            }
        }
        // 2. Check lines immediately after the option list (e.g. "回个数字就行" / "你选哪一个？").
        if lastOptionIndex + 1 <= upperBound {
            for idx in (lastOptionIndex + 1)...upperBound {
                let line = lines[idx]
                if containsDecisionCue(line) {
                    return cleanDisplayText(line, maxLength: 72)
                }
                if fallbackQuestion == nil, (line.contains("？") || line.contains("?")) {
                    fallbackQuestion = cleanDisplayText(line, maxLength: 72)
                }
            }
        }
        return fallbackQuestion
    }

    private static func containsDecisionCue(_ line: String) -> Bool {
        let lower = line.lowercased()
        return decisionQuestionCues.contains { lower.contains($0) }
    }

    private static func stripFencedCodeBlocks(from text: String) -> String {
        var result: [String] = []
        var inFence = false
        for line in text.components(separatedBy: .newlines) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                inFence.toggle()
                continue
            }
            if !inFence {
                result.append(line)
            }
        }
        return result.joined(separator: "\n")
    }

    private static func cleanMarkdownInline(_ raw: String) -> String {
        var text = raw
        while text.hasPrefix("#") || text.hasPrefix(">") || text.hasPrefix("-") || text.hasPrefix("*") {
            text.removeFirst()
            text = text.trimmingCharacters(in: .whitespaces)
        }
        text = text
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanDisplayText(_ raw: String, maxLength: Int) -> String {
        let cleaned = cleanMarkdownInline(raw).trimmingCharacters(in: CharacterSet(charactersIn: ":："))
        return clampText(cleaned, maxLength: maxLength)
    }

    private static func clampText(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength else { return text }
        return String(text.prefix(maxLength - 1)) + "…"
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

    /// Extracts deduplicated Issue identifier tokens from text.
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
