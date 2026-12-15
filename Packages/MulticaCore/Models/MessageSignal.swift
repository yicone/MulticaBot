import Foundation

/// High-signal classification tag for messages, cards, runs, and Lead Dispatch advisories.
///
/// All classification is strictly local, deterministic, and non-destructive.
public enum MessageSignalCategory: String, Codable, Sendable, Hashable, CaseIterable, Identifiable {
    /// `in_review` review gate or explicit review request awaiting reviewer decision.
    case reviewApproval
    /// `blocked` issue, open blocker prompt, waiting local directory, or stuck execution.
    case blocked
    /// `app-request` tool approval or explicit semantic approval/decision request (请批/方案拍板).
    case approvalRequest
    /// `task:failed`, runtime `[error]`, or build/test/verification failure alert.
    case failure
    /// Verification / acceptance conclusion (验收结论 / 测试通过 / 审查通过).
    case verification
    /// Completed run, resolved gate/blocker, or routine progress milestone.
    case milestone
    /// Regular user prompt or routine non-actionable chatter.
    case general

    public var id: String { rawValue }

    /// Full Chinese pill label.
    public var displayLabel: String {
        switch self {
        case .reviewApproval: return "待审查"
        case .blocked: return "阻塞"
        case .approvalRequest: return "待审批"
        case .failure: return "失败告警"
        case .verification: return "验收结论"
        case .milestone: return "进度里程碑"
        case .general: return "常规消息"
        }
    }

    /// Compact label for sidebar rows and dense badges.
    public var shortLabel: String {
        switch self {
        case .reviewApproval: return "待审查"
        case .blocked: return "阻塞"
        case .approvalRequest: return "待审批"
        case .failure: return "失败"
        case .verification: return "验收"
        case .milestone: return "进度"
        case .general: return "常规"
        }
    }

    /// Whether this stage tag already communicates that human intervention/decision is required,
    /// so UI surfaces should not stack a redundant "待决策" badge alongside it.
    public var impliesHumanIntervention: Bool {
        switch self {
        case .reviewApproval, .blocked, .approvalRequest:
            return true
        case .failure, .verification, .milestone, .general:
            return false
        }
    }

    public var systemImage: String {
        switch self {
        case .reviewApproval: return "checkmark.shield.fill"
        case .blocked: return "exclamationmark.triangle.fill"
        case .approvalRequest: return "hand.raised.fill"
        case .failure: return "xmark.octagon.fill"
        case .verification: return "checkmark.seal.fill"
        case .milestone: return "flag.fill"
        case .general: return "bubble.left"
        }
    }

    /// Higher priority surfaces earlier in Lead Dispatch watchtower and wins primary category selection.
    public var priority: Int {
        switch self {
        case .reviewApproval: return 100
        case .blocked: return 95
        case .approvalRequest: return 90
        case .failure: return 85
        case .verification: return 60
        case .milestone: return 30
        case .general: return 0
        }
    }

    public var isHighSignal: Bool {
        self != .general
    }

    public var isActionableByDefault: Bool {
        switch self {
        case .reviewApproval, .blocked, .approvalRequest, .failure:
            return true
        case .verification, .milestone, .general:
            return false
        }
    }

    /// High-signal categories exposed as filter pills in the Lead Dispatch view.
    public static var filterableCategories: [MessageSignalCategory] {
        [.reviewApproval, .blocked, .approvalRequest, .failure, .verification]
    }
}

/// Deterministic local classification metadata for a single `ChatMessageItem`.
public struct MessageSignalClassification: Sendable, Hashable, Codable {
    public let primaryCategory: MessageSignalCategory
    /// Deduplicated high-signal tags ordered by priority (empty for `.general`).
    public let tags: [MessageSignalCategory]
    /// Whether this item currently requires a human decision or intervention.
    public let requiresDecision: Bool
    /// Concise single-line summary for Lead Dispatch digests and accessibility.
    public let summary: String
    /// Stable rule identifier for traceability and deterministic testing.
    public let matchedRule: String

    public init(
        primaryCategory: MessageSignalCategory,
        tags: [MessageSignalCategory],
        requiresDecision: Bool,
        summary: String,
        matchedRule: String
    ) {
        self.primaryCategory = primaryCategory
        self.tags = tags
        self.requiresDecision = requiresDecision
        self.summary = summary
        self.matchedRule = matchedRule
    }

    public func matches(_ category: MessageSignalCategory) -> Bool {
        primaryCategory == category || tags.contains(category)
    }
}

/// Pure deterministic client-side classifier for `ChatMessageItem`.
///
/// Never mutates underlying messages and has zero network or LLM dependencies.
public enum MessageSignalClassifier: Sendable {
    public static func classify(
        _ item: ChatMessageItem,
        in thread: ChatThread? = nil
    ) -> MessageSignalClassification {
        switch item.content {
        case .userPrompt(let text, _):
            if let webhook = WebhookEnvelope.parse(from: text) {
                return MessageSignalClassification(
                    primaryCategory: .general,
                    tags: [],
                    requiresDecision: false,
                    summary: "Webhook (\(webhook.source)) · \(webhook.summary)",
                    matchedRule: "webhook.trigger"
                )
            }
            return MessageSignalClassification(
                primaryCategory: .general,
                tags: [],
                requiresDecision: false,
                summary: compactSnippet(text, fallback: "用户消息"),
                matchedRule: "user.prompt"
            )

        case .reviewGate(let issueId, let title, _, _, _, let summary, let status):
            let displayTitle = title.isEmpty ? issueId : title
            switch status {
            case .pending:
                let detail = summary.isEmpty ? "\(displayTitle) 等待本轮审查确认" : summary
                return MessageSignalClassification(
                    primaryCategory: .reviewApproval,
                    tags: [.reviewApproval],
                    requiresDecision: true,
                    summary: compactSnippet(detail, fallback: "\(displayTitle) 待审查"),
                    matchedRule: "structured.review_gate.pending"
                )
            case .approved:
                return MessageSignalClassification(
                    primaryCategory: .verification,
                    tags: [.verification],
                    requiresDecision: false,
                    summary: compactSnippet("\(displayTitle) 已确认审查通过", fallback: "已通过审查"),
                    matchedRule: "structured.review_gate.approved"
                )
            case .changesRequested:
                return MessageSignalClassification(
                    primaryCategory: .milestone,
                    tags: [.milestone],
                    requiresDecision: false,
                    summary: compactSnippet("\(displayTitle) 已退回修改", fallback: "已请求修改"),
                    matchedRule: "structured.review_gate.changes_requested"
                )
            case .rejected:
                return MessageSignalClassification(
                    primaryCategory: .milestone,
                    tags: [.milestone],
                    requiresDecision: false,
                    summary: compactSnippet("\(displayTitle) 已拒绝", fallback: "已拒绝"),
                    matchedRule: "structured.review_gate.rejected"
                )
            }

        case .blockerQuestion(let issueId, let prompt, _, let selectedOption):
            if selectedOption != nil {
                return MessageSignalClassification(
                    primaryCategory: .milestone,
                    tags: [.milestone],
                    requiresDecision: false,
                    summary: compactSnippet("已处理阻塞：\(prompt)", fallback: "已处理阻塞"),
                    matchedRule: "structured.blocker.resolved"
                )
            }

            if issueId.hasPrefix("app-request:") {
                return MessageSignalClassification(
                    primaryCategory: .approvalRequest,
                    tags: [.approvalRequest, .blocked],
                    requiresDecision: true,
                    summary: compactSnippet(prompt, fallback: "工具权限等待审批"),
                    matchedRule: "structured.app_request.pending"
                )
            }

            return MessageSignalClassification(
                primaryCategory: .blocked,
                tags: [.blocked],
                requiresDecision: true,
                summary: compactSnippet(prompt, fallback: "任务阻塞，等待决策"),
                matchedRule: "structured.blocker.open"
            )

        case .liveRunStatus(_, let currentStep, _, let logs, let isCompleted):
            return classifyRunStatus(currentStep: currentStep, logs: logs, isCompleted: isCompleted)

        case .agentText(let markdown, _):
            return classifyAgentText(markdown, thread: thread)

        case .wakeupDivider(_, let title):
            let clean = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = (clean?.isEmpty == false) ? "回调唤醒：\(clean!)" : "回调唤醒已触发"
            return MessageSignalClassification(
                primaryCategory: .milestone,
                tags: [.milestone],
                requiresDecision: false,
                summary: summary,
                matchedRule: "structured.wakeup_divider"
            )
        }
    }

    // MARK: - Structured Run Classification

    private static func classifyRunStatus(
        currentStep: String,
        logs: [String],
        isCompleted: Bool
    ) -> MessageSignalClassification {
        let lowerStep = currentStep.lowercased()
        let lastLog = logs.last(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? ""
        let lowerLastLog = lastLog.lowercased()

        if !isCompleted && (
            lowerStep.contains("等待本机")
                || lowerStep.contains("waiting_local_directory")
                || lowerLastLog.contains("[wait]")
        ) {
            return MessageSignalClassification(
                primaryCategory: .blocked,
                tags: [.blocked],
                requiresDecision: true,
                summary: compactSnippet(currentStep, fallback: "等待本机工作目录就绪"),
                matchedRule: "structured.run.waiting_local_directory"
            )
        }

        if isFailedRun(currentStep: currentStep, logs: logs) {
            let failureSummary = currentStep.isEmpty ? lastLog : currentStep
            return MessageSignalClassification(
                primaryCategory: .failure,
                tags: [.failure],
                requiresDecision: true,
                summary: compactSnippet(failureSummary, fallback: "任务执行失败"),
                matchedRule: "structured.run.failed"
            )
        }

        if isCompleted && (
            matchesAny(lowerStep, in: runVerificationKeywords)
                || matchesAny(lowerLastLog, in: runVerificationKeywords)
        ) {
            return MessageSignalClassification(
                primaryCategory: .verification,
                tags: [.verification],
                requiresDecision: false,
                summary: compactSnippet(currentStep, fallback: "验证通过"),
                matchedRule: "structured.run.verified"
            )
        }

        if isCompleted {
            return MessageSignalClassification(
                primaryCategory: .milestone,
                tags: [.milestone],
                requiresDecision: false,
                summary: compactSnippet(currentStep, fallback: "执行完成"),
                matchedRule: "structured.run.completed"
            )
        }

        return MessageSignalClassification(
            primaryCategory: .milestone,
            tags: [],
            requiresDecision: false,
            summary: compactSnippet(currentStep, fallback: "执行中"),
            matchedRule: "structured.run.running"
        )
    }

    private static func isFailedRun(currentStep: String, logs: [String]) -> Bool {
        let cleanedStep = stripNegatedFailurePhrases(currentStep.lowercased())
        if matchesAny(cleanedStep, in: runFailureStepKeywords) {
            return true
        }
        guard let lastNonEmpty = logs.last(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return false
        }
        let lowerLast = stripNegatedFailurePhrases(lastNonEmpty.lowercased())
        if lowerLast.hasPrefix("[ok]") || lowerLast.contains("passed") || lowerLast.contains("succeeded") {
            return false
        }
        return lowerLast.hasPrefix("[error]") || matchesAny(lowerLast, in: runFailureStepKeywords)
    }

    // MARK: - Deterministic Semantic Text Classification

    private static func classifyAgentText(
        _ markdown: String,
        thread: ChatThread?
    ) -> MessageSignalClassification {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return MessageSignalClassification(
                primaryCategory: .general,
                tags: [],
                requiresDecision: false,
                summary: thread?.title ?? "空消息",
                matchedRule: "semantic.empty"
            )
        }

        let lower = trimmed.lowercased()
        let cleanedForFailure = stripNegatedFailurePhrases(lower)

        let isFailure = matchesAny(cleanedForFailure, in: semanticFailureKeywords)
        let isBlocked = !matchesAny(lower, in: negatedBlockedKeywords) && matchesAny(lower, in: semanticBlockedKeywords)
        let isReviewRequest = !matchesAny(lower, in: negatedReviewRequestKeywords) && matchesAny(lower, in: semanticReviewKeywords)
        let isApprovalRequest = matchesAny(lower, in: semanticApprovalKeywords)
        let isVerification = matchesAny(lower, in: semanticVerificationKeywords)

        var matchedTags: [MessageSignalCategory] = []
        if isReviewRequest { matchedTags.append(.reviewApproval) }
        if isBlocked { matchedTags.append(.blocked) }
        if isApprovalRequest { matchedTags.append(.approvalRequest) }
        if isFailure { matchedTags.append(.failure) }
        if isVerification { matchedTags.append(.verification) }

        matchedTags.sort { $0.priority > $1.priority }

        if let primary = matchedTags.first {
            let requiresDecision = matchedTags.contains(where: \.isActionableByDefault)
            let ruleSuffix = matchedTags.map(\.rawValue).joined(separator: "+")
            return MessageSignalClassification(
                primaryCategory: primary,
                tags: matchedTags,
                requiresDecision: requiresDecision,
                summary: compactSnippet(trimmed, fallback: primary.displayLabel),
                matchedRule: "semantic.\(ruleSuffix)"
            )
        }

        if matchesAny(lower, in: semanticMilestoneKeywords) {
            return MessageSignalClassification(
                primaryCategory: .milestone,
                tags: [.milestone],
                requiresDecision: false,
                summary: compactSnippet(trimmed, fallback: "进度更新"),
                matchedRule: "semantic.milestone"
            )
        }

        return MessageSignalClassification(
            primaryCategory: .general,
            tags: [],
            requiresDecision: false,
            summary: compactSnippet(trimmed, fallback: "常规回复"),
            matchedRule: "semantic.general"
        )
    }

    // MARK: - Deterministic Keyword Tables

    private static let runFailureStepKeywords: [String] = [
        "执行失败", "执行出错", "构建失败", "编译失败", "测试失败", "运行失败", "任务失败",
        "failed", "fatal error", "crashed", "exit code", "compilation error", "build error",
    ]

    private static let runVerificationKeywords: [String] = [
        "tests passed", "0 failures", "build succeeded", "all passed",
        "测试通过", "全部通过", "验收通过", "验证通过", "构建成功",
    ]

    private static let negatedFailurePhrases: [String] = [
        "0 failures", "0 failure", "0 errors", "0 error", "0 failed",
        "no failures", "no errors", "without errors", "without failure",
        "无失败", "无错误", "无报错", "没有失败", "没有报错", "零失败", "零报错",
        "已修复构建失败", "已修复测试失败", "已修复失败", "修复了构建失败", "修复了测试失败", "已解决报错",
    ]

    private static let semanticFailureKeywords: [String] = [
        "执行失败", "构建失败", "编译失败", "测试失败", "部署失败", "运行失败", "任务失败",
        "验收失败", "验收未通过", "未通过验收", "检查未通过", "异常退出", "运行报错", "严重报错",
        "build failed", "test failed", "tests failed", "task failed", "compilation failed",
        "fatal error", "panic:", "exit code ", "[error]", "deployment failed",
    ]

    private static let negatedBlockedKeywords: [String] = [
        "解除阻塞", "已解除阻塞", "不再阻塞", "unblocked", "no longer blocked",
    ]

    private static let semanticBlockedKeywords: [String] = [
        "处于 blocked", "status: blocked", "已阻塞", "被阻塞", "阻塞中", "遇到阻塞", "阻塞等待",
        "卡住了", "无法继续", "无法推进", "等待你的反馈", "等待你的指示", "等待人工介入",
        "缺少权限", "等待本机工作目录", "waiting_local_directory",
        "blocked by", "is blocked", "waiting for your input", "need your input", "cannot proceed",
    ]

    private static let negatedReviewRequestKeywords: [String] = [
        "已确认本轮审查通过", "已通过审查", "审查已通过", "review approved",
    ]

    private static let semanticReviewKeywords: [String] = [
        "进入 in review", "处于 in review", "in_review", "待审查", "请审查", "请 review",
        "请审阅", "提请审查", "等待本轮审查", "进入审查", "ready for review", "awaiting review",
    ]

    private static let semanticApprovalKeywords: [String] = [
        "请批", "请审批", "请求审批", "需要审批", "待审批", "审批确认",
        "请确认是否", "请确认方案", "请选择方案", "请拍板", "等待你的决定", "需要你的决定",
        "待你确认", "请决策", "需要决策", "是否允许", "是否继续", "请授权", "请批准",
        "approval required", "needs approval", "please approve", "awaiting approval",
        "decision needed", "please confirm", "sign-off", "which option", "should i ",
    ]

    private static let semanticVerificationKeywords: [String] = [
        "验收结论", "验收通过", "验证通过", "审查结论", "评审结论",
        "测试全部通过", "全部测试通过", "回归通过", "校验通过", "双端构建均通过",
        "build succeeded", "all tests passed", "verification passed", "acceptance passed",
        "0 failures", "tests passed", "lgtm",
    ]

    private static let semanticMilestoneKeywords: [String] = [
        "已完成", "已提交", "已创建 pr", "已合并", "已部署", "已推送",
        "completed", "merged", "deployed", "pull request created",
    ]

    private static func stripNegatedFailurePhrases(_ text: String) -> String {
        var result = text
        for phrase in negatedFailurePhrases {
            if result.range(of: phrase, options: .literal) != nil {
                result = result.replacingOccurrences(of: phrase, with: "", options: .literal)
            }
        }
        return result
    }

    private static func matchesAny(_ text: String, in keywords: [String]) -> Bool {
        keywords.contains { text.range(of: $0, options: .literal) != nil }
    }

    public static func compactSnippet(_ raw: String, maxLength: Int = 110, fallback: String) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !singleLine.isEmpty else { return fallback }
        if singleLine.count <= maxLength {
            return singleLine
        }
        return String(singleLine.prefix(maxLength)) + "…"
    }
}

/// Pure deterministic text helpers for user message link normalization and sidebar preview cleanup.
public enum MessageTextSanitizer: Sendable {
    private static let mailtoLinkRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\[([^\[\]\n]+)\]\(mailto:([^)\s]+)\)"#,
        options: [.caseInsensitive]
    )

    /// Replaces redundant Markdown mailto links `[user@example.com](mailto:user@example.com)`
    /// (case-insensitive) with clean `user@example.com` text when raw Markdown would otherwise leak.
    public static func normalizeRedundantMailtoLinks(_ text: String) -> String {
        guard text.localizedCaseInsensitiveContains("](mailto:") else { return text }
        guard let regex = mailtoLinkRegex else {
            return text
        }

        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }

        var mutable = text
        for match in matches.reversed() {
            guard match.numberOfRanges == 3,
                  let fullRange = Range(match.range(at: 0), in: mutable),
                  let labelRange = Range(match.range(at: 1), in: mutable),
                  let addressRange = Range(match.range(at: 2), in: mutable) else {
                continue
            }
            let label = String(mutable[labelRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            let address = String(mutable[addressRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if label.caseInsensitiveCompare(address) == .orderedSame {
                mutable.replaceSubrange(fullRange, with: label)
            }
        }
        return mutable
    }

    /// Removes redundant leading status bracket tags (e.g. `[待审查] `, `[待审批] `, `[需要决定] `)
    /// from sidebar subtitle previews when a dedicated right-side signal badge is already visible.
    public static func stripLeadingStatusBracket(_ text: String) -> String {
        let prefixes = [
            "[待审查] ", "[待审批] ", "[需要决定] ", "[已通过] ", "[已请求修改] ", "[已拒绝] ", "[已回复] ",
            "[待审查]", "[待审批]", "[需要决定]",
        ]
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in prefixes {
            if result.hasPrefix(prefix) {
                result = String(result.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        return result
    }
}

/// Deterministic display policy for sidebar thread row right-hand badges.
public enum SidebarRowBadgePolicy: Sendable {
    /// Returns `true` when the row should render a numeric unread capsule.
    ///
    /// - Currently selected threads never show an unread badge.
    /// - Issue rows that already display an actionable status pill (`待审查` / `阻塞` / `失败` / `待审批`)
    ///   suppress the redundant numeric unread circle so Issue badges stay uniform and uncluttered.
    public static func shouldShowUnreadBadge(
        for thread: ChatThread,
        isSelected: Bool,
        signalCategory: MessageSignalCategory?
    ) -> Bool {
        shouldShowUnreadBadge(
            unreadCount: thread.unreadCount,
            kind: thread.kind,
            isSelected: isSelected,
            signalCategory: signalCategory
        )
    }

    public static func shouldShowUnreadBadge(
        unreadCount: Int,
        kind: ChatThreadKind,
        isSelected: Bool,
        signalCategory: MessageSignalCategory?
    ) -> Bool {
        guard unreadCount > 0, !isSelected else { return false }
        if kind == .issue,
           let signalCategory,
           signalCategory != .general,
           signalCategory != .milestone {
            return false
        }
        return true
    }
}
