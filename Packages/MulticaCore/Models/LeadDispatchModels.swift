import Foundation

/// Visual priority for an executable Lead Dispatch advisory action button.
public enum LeadDispatchActionStyle: String, Codable, Sendable, Hashable {
    case primary
    case secondary
    case destructive
    case subtle
}

/// Structured executable action attached to a `LeadDispatchItem`.
public enum LeadDispatchActionKind: Codable, Sendable, Hashable {
    case confirmReviewPassed(threadId: String, messageId: UUID, issueId: String)
    case approveReview(threadId: String, messageId: UUID, issueId: String)
    case beginRequestChanges(threadId: String, messageId: UUID, issueId: String)
    case resumeBlockedIssue(threadId: String, messageId: UUID, issueId: String, option: String)
    case cancelBlockedIssue(threadId: String, messageId: UUID, issueId: String, option: String)
    case retryOrSteer(threadId: String, prompt: String)
    case jumpToSourceThread(threadId: String)
    case sendLeadFollowUp(prompt: String, prefillOnly: Bool)
    case acknowledge(itemId: String)
}

/// One structured executable action in the Lead Dispatch decision advisor.
public struct LeadDispatchAction: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public let label: String
    public let systemImage: String
    public let style: LeadDispatchActionStyle
    public let kind: LeadDispatchActionKind

    public init(
        id: String,
        label: String,
        systemImage: String,
        style: LeadDispatchActionStyle,
        kind: LeadDispatchActionKind
    ) {
        self.id = id
        self.label = label
        self.systemImage = systemImage
        self.style = style
        self.kind = kind
    }
}

/// Underlying source that generated a `LeadDispatchItem`.
public enum LeadDispatchSourceKind: String, Codable, Sendable, Hashable {
    case reviewGate
    case blocker
    case appRequest
    case runFailure
    case runWaiting
    case semanticSignal
}

/// A synthesized watchtower & decision-advisor card surfaced in the 「主调度」 (Lead Dispatch) view.
public struct LeadDispatchItem: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public let sourceKind: LeadDispatchSourceKind
    public let sourceThreadId: String
    public let sourceThreadTitle: String
    public let issueId: String?
    public let issueIdentifier: String?
    public let sourceMessageId: UUID?
    public let category: MessageSignalCategory
    public let tags: [MessageSignalCategory]
    public let requiresDecision: Bool
    public let title: String
    public let summary: String
    public let recommendedNextStep: String
    public let actions: [LeadDispatchAction]
    public let createdAt: Date
    public let isFromLeadThread: Bool

    public init(
        id: String,
        sourceKind: LeadDispatchSourceKind,
        sourceThreadId: String,
        sourceThreadTitle: String,
        issueId: String? = nil,
        issueIdentifier: String? = nil,
        sourceMessageId: UUID? = nil,
        category: MessageSignalCategory,
        tags: [MessageSignalCategory],
        requiresDecision: Bool,
        title: String,
        summary: String,
        recommendedNextStep: String,
        actions: [LeadDispatchAction],
        createdAt: Date,
        isFromLeadThread: Bool
    ) {
        self.id = id
        self.sourceKind = sourceKind
        self.sourceThreadId = sourceThreadId
        self.sourceThreadTitle = sourceThreadTitle
        self.issueId = issueId
        self.issueIdentifier = issueIdentifier
        self.sourceMessageId = sourceMessageId
        self.category = category
        self.tags = tags
        self.requiresDecision = requiresDecision
        self.title = title
        self.summary = summary
        self.recommendedNextStep = recommendedNextStep
        self.actions = actions
        self.createdAt = createdAt
        self.isFromLeadThread = isFromLeadThread
    }

    public func matches(_ filterCategory: MessageSignalCategory) -> Bool {
        category == filterCategory || tags.contains(filterCategory)
    }

    /// Concise header tags for advisory cards, collapsing redundant stage tags when the primary
    /// category already expresses the actionable task stage (e.g. `待审查`, `阻塞`, `待审批`).
    public var primaryDisplayTags: [MessageSignalCategory] {
        if category.impliesHumanIntervention {
            return [category]
        }
        let unique = tags.reduce(into: [MessageSignalCategory]()) { result, tag in
            if !result.contains(tag) {
                result.append(tag)
            }
        }
        return Array(unique.prefix(2))
    }

    /// Whether the card should show a separate "待决策" indicator alongside `primaryDisplayTags`.
    /// Stage tags that already imply human intervention (`待审查` / `阻塞` / `待审批`) omit the
    /// extra pill to avoid repeating the same meaning.
    public var showsSeparateDecisionHint: Bool {
        requiresDecision && !primaryDisplayTags.contains(where: \.impliesHumanIntervention)
    }

    /// Compact source badge such as `MUL-42 · 优化加载` or the thread title.
    public var sourceLabel: String {
        if let identifier = issueIdentifier, !identifier.isEmpty {
            return "\(identifier) · \(sourceThreadTitle)"
        }
        if let issueId, !issueId.isEmpty, !issueId.hasPrefix("app-request:"), !sourceThreadTitle.contains(issueId) {
            return "\(issueId) · \(sourceThreadTitle)"
        }
        return sourceThreadTitle
    }
}

/// UI routing hint returned after executing a `LeadDispatchAction`.
public struct LeadDispatchActionOutcome: Sendable, Equatable {
    public let executed: Bool
    public let navigateToThreadId: String?
    public let focusComposer: Bool
    public let statusNotice: String?

    public init(
        executed: Bool,
        navigateToThreadId: String? = nil,
        focusComposer: Bool = false,
        statusNotice: String? = nil
    ) {
        self.executed = executed
        self.navigateToThreadId = navigateToThreadId
        self.focusComposer = focusComposer
        self.statusNotice = statusNotice
    }
}

/// Pure deterministic synthesizer that aggregates cross-Issue and Lead events into
/// structured 「主调度」 watchtower advisory cards.
public enum LeadDispatchSynthesizer: Sendable {
    public static func synthesize(
        threads: [ChatThread],
        messagesByThread: [String: [ChatMessageItem]],
        acknowledgedItemIds: Set<String> = [],
        primaryLeadThreadId: String? = nil,
        resolvingAgent: ((String) -> AgentContact?)? = nil
    ) -> [LeadDispatchItem] {
        let resolvedPrimaryLeadId = primaryLeadThreadId
            ?? threads.primaryLeadThread(resolvingAgent: resolvingAgent)?.id
        var items: [LeadDispatchItem] = []

        for thread in threads {
            let messages = messagesByThread[thread.id] ?? []
            guard !messages.isEmpty else { continue }

            let isLead = (thread.id == resolvedPrimaryLeadId)
            var coveredStructuredCategories: Set<MessageSignalCategory> = []

            // 1. Pending review gates (`in_review`)
            for message in messages {
                guard case .reviewGate(
                    let issueId,
                    let title,
                    let filesChanged,
                    let additions,
                    let deletions,
                    let summary,
                    let status
                ) = message.content, status == .pending else {
                    continue
                }

                coveredStructuredCategories.insert(.reviewApproval)
                let statsText: String = (filesChanged > 0 || additions > 0 || deletions > 0)
                    ? "（\(filesChanged) 个文件，+\(additions)/-\(deletions)）"
                    : ""
                let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedSummary = cleanSummary.isEmpty
                    ? "当前 Issue 已进入 In Review\(statsText)，等待审查确认。"
                    : "\(MessageSignalClassifier.compactSnippet(cleanSummary, fallback: "等待审查"))\(statsText)"

                var actions: [LeadDispatchAction] = [
                    LeadDispatchAction(
                        id: "confirm:\(message.id.uuidString)",
                        label: "确认通过",
                        systemImage: "checkmark.bubble",
                        style: .primary,
                        kind: .confirmReviewPassed(threadId: thread.id, messageId: message.id, issueId: issueId)
                    ),
                    LeadDispatchAction(
                        id: "approve:\(message.id.uuidString)",
                        label: "通过并 Done",
                        systemImage: "checkmark.circle.fill",
                        style: .secondary,
                        kind: .approveReview(threadId: thread.id, messageId: message.id, issueId: issueId)
                    ),
                    LeadDispatchAction(
                        id: "changes:\(message.id.uuidString)",
                        label: "请求修改",
                        systemImage: "arrow.uturn.backward.circle",
                        style: .secondary,
                        kind: .beginRequestChanges(threadId: thread.id, messageId: message.id, issueId: issueId)
                    ),
                ]
                if !isLead {
                    actions.append(jumpAction(for: thread))
                }

                items.append(
                    LeadDispatchItem(
                        id: "review:\(thread.id):\(issueId)",
                        sourceKind: .reviewGate,
                        sourceThreadId: thread.id,
                        sourceThreadTitle: thread.title,
                        issueId: issueId,
                        issueIdentifier: thread.issueIdentifier,
                        sourceMessageId: message.id,
                        category: .reviewApproval,
                        tags: [.reviewApproval],
                        requiresDecision: true,
                        title: title.isEmpty ? thread.title : title,
                        summary: resolvedSummary,
                        recommendedNextStep: "建议确认 Diff 后点击「确认通过（保留 In Review）」或退回修改。",
                        actions: actions,
                        createdAt: message.createdAt,
                        isFromLeadThread: isLead
                    )
                )
            }

            // 2. Open blockers (`blocked` issues & `app-request:*` approvals)
            for message in messages {
                guard case .blockerQuestion(
                    let issueId,
                    let prompt,
                    let options,
                    let selectedOption
                ) = message.content, selectedOption == nil else {
                    continue
                }

                let isAppRequest = issueId.hasPrefix("app-request:")
                let category: MessageSignalCategory = isAppRequest ? .approvalRequest : .blocked
                let tags: [MessageSignalCategory] = isAppRequest ? [.approvalRequest, .blocked] : [.blocked]
                coveredStructuredCategories.insert(.blocked)
                if isAppRequest {
                    coveredStructuredCategories.insert(.approvalRequest)
                }

                let resumeOption = defaultResumeOption(from: options, isAppRequest: isAppRequest)
                let cancelOption = defaultCancelOption(from: options, isAppRequest: isAppRequest)
                let displayRef = thread.issueIdentifier ?? issueId

                var actions: [LeadDispatchAction] = [
                    LeadDispatchAction(
                        id: "resume:\(message.id.uuidString)",
                        label: isAppRequest ? "批准" : "继续执行",
                        systemImage: isAppRequest ? "checkmark.shield" : "play.fill",
                        style: .primary,
                        kind: .resumeBlockedIssue(
                            threadId: thread.id,
                            messageId: message.id,
                            issueId: issueId,
                            option: resumeOption
                        )
                    ),
                    LeadDispatchAction(
                        id: "cancel:\(message.id.uuidString)",
                        label: isAppRequest ? "拒绝" : "取消任务",
                        systemImage: "xmark.circle",
                        style: .destructive,
                        kind: .cancelBlockedIssue(
                            threadId: thread.id,
                            messageId: message.id,
                            issueId: issueId,
                            option: cancelOption
                        )
                    ),
                ]
                if !isAppRequest {
                    actions.append(
                        LeadDispatchAction(
                            id: "lead-coord:\(message.id.uuidString)",
                            label: "主调度协调",
                            systemImage: "sparkles",
                            style: .secondary,
                            kind: .sendLeadFollowUp(
                                prompt: "请协助评估阻塞任务 \(displayRef)（\(thread.title)）：\(MessageSignalClassifier.compactSnippet(prompt, maxLength: 80, fallback: "任务已阻塞"))，给出建议方案。",
                                prefillOnly: true
                            )
                        )
                    )
                }
                if !isLead {
                    actions.append(jumpAction(for: thread))
                }

                items.append(
                    LeadDispatchItem(
                        id: "blocker:\(thread.id):\(issueId)",
                        sourceKind: isAppRequest ? .appRequest : .blocker,
                        sourceThreadId: thread.id,
                        sourceThreadTitle: thread.title,
                        issueId: issueId,
                        issueIdentifier: thread.issueIdentifier,
                        sourceMessageId: message.id,
                        category: category,
                        tags: tags,
                        requiresDecision: true,
                        title: isAppRequest ? "权限审批 · \(thread.title)" : "阻塞待决 · \(thread.title)",
                        summary: MessageSignalClassifier.compactSnippet(prompt, fallback: "等待你的反馈或指示"),
                        recommendedNextStep: isAppRequest
                            ? "核对工具操作权限后决定批准或拒绝。"
                            : "可直接恢复执行、取消任务，或跳转源 Issue 补充具体意见。",
                        actions: actions,
                        createdAt: message.createdAt,
                        isFromLeadThread: isLead
                    )
                )
            }

            // 3. Latest run failure / waiting local directory (superseded automatically by newer runs)
            if let latestRun = messages.last(where: {
                if case .liveRunStatus = $0.content { return true }
                return false
            }), case .liveRunStatus(let runId, let currentStep, _, _, _) = latestRun.content {
                let runClassification = MessageSignalClassifier.classify(latestRun, in: thread)
                let runItemId = "run:\(thread.id):\(runId):\(runClassification.primaryCategory.rawValue)"

                if runClassification.primaryCategory == .failure, !acknowledgedItemIds.contains(runItemId) {
                    coveredStructuredCategories.insert(.failure)
                    let displayRef = thread.issueIdentifier ?? thread.activeIssueId ?? thread.title
                    var actions: [LeadDispatchAction] = [
                        LeadDispatchAction(
                            id: "retry:\(runId)",
                            label: "重试 / 排查",
                            systemImage: "arrow.clockwise",
                            style: .primary,
                            kind: .retryOrSteer(
                                threadId: thread.id,
                                prompt: "最近一次执行失败（\(MessageSignalClassifier.compactSnippet(currentStep, maxLength: 60, fallback: "执行失败"))），请定位失败根因、修复并重新验证。"
                            )
                        ),
                        LeadDispatchAction(
                            id: "diagnose:\(runId)",
                            label: "交主调度诊断",
                            systemImage: "stethoscope",
                            style: .secondary,
                            kind: .sendLeadFollowUp(
                                prompt: "任务 \(displayRef)（\(thread.title)）执行失败：\(MessageSignalClassifier.compactSnippet(currentStep, maxLength: 80, fallback: "执行失败"))。请排查原因并提出下一步处理建议。",
                                prefillOnly: false
                            )
                        ),
                    ]
                    if !isLead {
                        actions.append(jumpAction(for: thread))
                    }
                    actions.append(acknowledgeAction(itemId: runItemId, label: "已知晓"))

                    items.append(
                        LeadDispatchItem(
                            id: runItemId,
                            sourceKind: .runFailure,
                            sourceThreadId: thread.id,
                            sourceThreadTitle: thread.title,
                            issueId: thread.activeIssueId,
                            issueIdentifier: thread.issueIdentifier,
                            sourceMessageId: latestRun.id,
                            category: .failure,
                            tags: [.failure],
                            requiresDecision: true,
                            title: "运行失败 · \(thread.title)",
                            summary: runClassification.summary,
                            recommendedNextStep: "建议先查看失败日志，决定原地重试排查或交由主调度诊断。",
                            actions: actions,
                            createdAt: latestRun.createdAt,
                            isFromLeadThread: isLead
                        )
                    )
                } else if runClassification.primaryCategory == .blocked,
                          !coveredStructuredCategories.contains(.blocked),
                          !acknowledgedItemIds.contains(runItemId) {
                    coveredStructuredCategories.insert(.blocked)
                    var actions: [LeadDispatchAction] = []
                    if !isLead {
                        actions.append(jumpAction(for: thread))
                    }
                    actions.append(acknowledgeAction(itemId: runItemId, label: "已知晓"))

                    items.append(
                        LeadDispatchItem(
                            id: runItemId,
                            sourceKind: .runWaiting,
                            sourceThreadId: thread.id,
                            sourceThreadTitle: thread.title,
                            issueId: thread.activeIssueId,
                            issueIdentifier: thread.issueIdentifier,
                            sourceMessageId: latestRun.id,
                            category: .blocked,
                            tags: [.blocked],
                            requiresDecision: true,
                            title: "等待本机目录 · \(thread.title)",
                            summary: runClassification.summary,
                            recommendedNextStep: "请确认本机 Daemon 与工作目录已就绪，完成后将自动继续。",
                            actions: actions,
                            createdAt: latestRun.createdAt,
                            isFromLeadThread: isLead
                        )
                    )
                }
            }

            // 4. Latest unresolved semantic high-signal `.agentText` after the last user prompt
            let lastUserPromptIndex = messages.lastIndex {
                if case .userPrompt = $0.content { return true }
                return false
            }
            let trailingMessages: ArraySlice<ChatMessageItem> = {
                if let lastUserPromptIndex, lastUserPromptIndex + 1 < messages.count {
                    return messages[(lastUserPromptIndex + 1)...]
                } else if lastUserPromptIndex != nil {
                    return messages[messages.endIndex...]
                }
                return messages[...]
            }()

            var latestSemanticMatch: (ChatMessageItem, MessageSignalClassification)?
            for item in trailingMessages.reversed() {
                guard case .agentText(_, false) = item.content else { continue }
                let classification = MessageSignalClassifier.classify(item, in: thread)
                if classification.primaryCategory != .general && classification.primaryCategory != .milestone {
                    latestSemanticMatch = (item, classification)
                    break
                }
            }

            if let (latestSemantic, classification) = latestSemanticMatch {
                let signalId = "signal:\(thread.id):\(latestSemantic.id.uuidString)"
                let alreadyCovered = coveredStructuredCategories.contains(classification.primaryCategory)

                if !alreadyCovered && !acknowledgedItemIds.contains(signalId) {
                    let displayRef = thread.issueIdentifier ?? thread.activeIssueId ?? thread.title
                    var actions: [LeadDispatchAction] = []

                    switch classification.primaryCategory {
                    case .failure:
                        actions.append(
                            LeadDispatchAction(
                                id: "retry-sem:\(latestSemantic.id.uuidString)",
                                label: "重试 / 排查",
                                systemImage: "arrow.clockwise",
                                style: .primary,
                                kind: .retryOrSteer(
                                    threadId: thread.id,
                                    prompt: "请针对刚才的失败报错继续排查根因并重新验证。"
                                )
                            )
                        )
                        actions.append(
                            LeadDispatchAction(
                                id: "followup-sem:\(latestSemantic.id.uuidString)",
                                label: "交主调度诊断",
                                systemImage: "sparkles",
                                style: .secondary,
                                kind: .sendLeadFollowUp(
                                    prompt: "请协助诊断 \(displayRef) 的异常：\(classification.summary)",
                                    prefillOnly: true
                                )
                            )
                        )
                    case .approvalRequest, .reviewApproval, .blocked:
                        actions.append(
                            LeadDispatchAction(
                                id: "followup-sem:\(latestSemantic.id.uuidString)",
                                label: "主调度拟定回复",
                                systemImage: "sparkles",
                                style: .primary,
                                kind: .sendLeadFollowUp(
                                    prompt: "关于 \(displayRef)（\(thread.title)）的决策事项「\(classification.summary)」，请帮我评估利弊并起草回复。",
                                    prefillOnly: true
                                )
                            )
                        )
                    case .verification:
                        actions.append(
                            LeadDispatchAction(
                                id: "followup-ver:\(latestSemantic.id.uuidString)",
                                label: "发给主调度汇总",
                                systemImage: "text.badge.checkmark",
                                style: .secondary,
                                kind: .sendLeadFollowUp(
                                    prompt: "请将 \(displayRef)（\(thread.title)）的验收结论纳入当前总进度汇总：\(classification.summary)",
                                    prefillOnly: true
                                )
                            )
                        )
                    case .milestone, .general:
                        break
                    }

                    if !isLead {
                        actions.append(jumpAction(for: thread))
                    }
                    actions.append(
                        acknowledgeAction(
                            itemId: signalId,
                            label: classification.requiresDecision ? "标记已处理" : "已阅"
                        )
                    )

                    let advice: String = {
                        switch classification.primaryCategory {
                        case .approvalRequest: return "检测到请批/方案决策请求，建议核对上下文后拍板或让主调度拟定回复。"
                        case .reviewApproval: return "检测到审查请求，建议跳转源 Issue 查看变更并确认审查结论。"
                        case .blocked: return "检测到阻塞信号，建议跳转源线程补充指示或由主调度协助破局。"
                        case .failure: return "检测到失败告警，建议原地重试排查或交由主调度分析根因。"
                        case .verification: return "已完成阶段验收，可核对结论并决定是否进入下一步流转。"
                        case .milestone, .general: return ""
                        }
                    }()

                    items.append(
                        LeadDispatchItem(
                            id: signalId,
                            sourceKind: .semanticSignal,
                            sourceThreadId: thread.id,
                            sourceThreadTitle: thread.title,
                            issueId: thread.activeIssueId,
                            issueIdentifier: thread.issueIdentifier,
                            sourceMessageId: latestSemantic.id,
                            category: classification.primaryCategory,
                            tags: classification.tags,
                            requiresDecision: classification.requiresDecision,
                            title: "\(classification.primaryCategory.displayLabel) · \(thread.title)",
                            summary: classification.summary,
                            recommendedNextStep: advice,
                            actions: actions,
                            createdAt: latestSemantic.createdAt,
                            isFromLeadThread: isLead
                        )
                    )
                }
            }
        }

        return items.sorted { lhs, rhs in
            if lhs.requiresDecision != rhs.requiresDecision {
                return lhs.requiresDecision
            }
            if lhs.category.priority != rhs.category.priority {
                return lhs.category.priority > rhs.category.priority
            }
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id < rhs.id
        }
    }

    private static func jumpAction(for thread: ChatThread) -> LeadDispatchAction {
        LeadDispatchAction(
            id: "jump:\(thread.id)",
            label: thread.kind == .issue ? "查看源 Issue" : "查看源会话",
            systemImage: "arrow.right.circle",
            style: .subtle,
            kind: .jumpToSourceThread(threadId: thread.id)
        )
    }

    private static func acknowledgeAction(itemId: String, label: String) -> LeadDispatchAction {
        LeadDispatchAction(
            id: "ack:\(itemId)",
            label: label,
            systemImage: "checkmark",
            style: .subtle,
            kind: .acknowledge(itemId: itemId)
        )
    }

    private static func defaultResumeOption(from options: [String], isAppRequest: Bool) -> String {
        if isAppRequest {
            return options.first(where: { !isDestructiveOption($0) }) ?? "Approve"
        }
        return options.first(where: { !isDestructiveOption($0) }) ?? "直接继续执行 (In Progress)"
    }

    private static func defaultCancelOption(from options: [String], isAppRequest: Bool) -> String {
        if isAppRequest {
            return options.first(where: { isDestructiveOption($0) }) ?? "Reject"
        }
        return options.first(where: { isDestructiveOption($0) }) ?? "取消任务"
    }

    private static func isDestructiveOption(_ option: String) -> Bool {
        let lower = option.lowercased()
        return lower.contains("reject") || lower.contains("deny") || lower.contains("cancel")
            || option.contains("拒绝") || option.contains("取消")
    }
}
