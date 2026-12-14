import Foundation

public extension ChatStore {
    // MARK: - Lightweight Agent Option Prompt Cards

    /// Returns a lightweight confirmation/choice prompt for `message` when:
    /// - `threadId` is a conversational chat (Lead hub or Agent chat, not an Issue thread),
    /// - `message` is a completed non-empty `.agentText` (excluding `no_response` / `onboarding_opening`), AND
    /// - either the message has server-provided `quick_actions` persisted/pushed for `message.id` (priority 1),
    ///   or local `AgentOptionPromptExtractor` parses explicit options/confirmation (priority 2 fallback).
    ///
    /// Historical messages retain their option chips even after newer messages arrive so users can
    /// hover-preview, edit, or revisit alternate branches at any time.
    func agentOptionPrompt(
        for message: ChatMessageItem,
        in threadId: String
    ) -> AgentOptionPrompt? {
        guard !isIssueThread(threadId) else { return nil }
        guard case .agentText(let markdown, false) = message.content,
              !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if message.messageKind == .noResponse || message.messageKind == .onboardingOpening {
            return nil
        }

        let serverActions = quickActionsByMessageId[message.id] ?? message.quickActions ?? []
        if !serverActions.isEmpty {
            let choices = serverActions.enumerated().map { idx, action in
                AgentOptionChoice(
                    id: "\(message.id.uuidString):qa:\(idx)",
                    key: nil,
                    label: action.label,
                    detail: action.prompt == action.label ? nil : action.prompt,
                    replyText: action.prompt,
                    isRecommended: action.primary
                )
            }
            return AgentOptionPrompt(
                sourceMessageId: message.id,
                question: "建议下一步",
                choices: choices,
                source: .serverQuickActions
            )
        }

        return MessageRenderCache.shared.extractedOptionPrompt(for: message)
    }

    func selectedOptionChoice(for messageId: UUID) -> AgentOptionChoice? {
        selectedOptionChoiceByMessageId[messageId]
    }

    /// Returns `true` ONLY when the latest conversational message in `threadId` is an unanswered
    /// completed Agent reply with an option prompt. Historical option cards never trigger this flag.
    func hasActiveAgentOptionPrompt(in threadId: String) -> Bool {
        guard !isIssueThread(threadId) else { return false }
        let threadMessages = messages(for: threadId)
        for item in threadMessages.reversed() {
            switch item.content {
            case .userPrompt, .wakeupDivider:
                return false
            case .agentText(let markdown, false):
                guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                guard selectedOptionChoiceByMessageId[item.id] == nil else { return false }
                return agentOptionPrompt(for: item, in: threadId) != nil
            case .agentText(_, true):
                return false
            case .liveRunStatus, .reviewGate, .blockerQuestion:
                continue
            }
        }
        return false
    }

    /// Sends the user's selected option directly as a reply to the Agent (single-select semantics)
    /// so the Agent itself executes Issue creation, assignment, or parallel kickoff.
    ///
    /// - Parameter allowResendSameChoice: Pass `true` from explicit `Send` actions (e.g. hover card
    ///   or context menu) to permit intentionally re-sending the previously selected option, while
    ///   guarding direct pill clicks against accidental duplicate taps on the exact same chip.
    func selectAgentOptionChoice(
        _ choice: AgentOptionChoice,
        for prompt: AgentOptionPrompt,
        in threadId: String,
        allowResendSameChoice: Bool = false
    ) async {
        if !allowResendSameChoice,
           selectedOptionChoiceByMessageId[prompt.sourceMessageId]?.id == choice.id {
            return
        }
        selectedOptionChoiceByMessageId[prompt.sourceMessageId] = choice
        await sendPrompt(choice.editablePromptText, in: threadId)
        if isDirectChatThread(threadId) {
            scanAndBindReferencedIssues(in: threadId)
        }
    }

    /// Prefills the thread's composer draft with the choice's complete prompt so the user can edit
    /// or add context before sending, without altering any prior selection receipt.
    func prefillComposerWithOptionChoice(
        _ choice: AgentOptionChoice,
        in threadId: String
    ) {
        setComposerDraft(choice.editablePromptText, for: threadId)
    }

    /// Appends the choice's complete prompt to the thread's composer draft so users can combine
    /// multiple follow-up suggestions into a multi-line instruction:
    /// - When the composer is empty (or whitespace-only), writes the prompt directly without a leading blank line.
    /// - When non-empty, ensures a single newline separator (adds `\n` if missing, does not duplicate an existing trailing newline).
    func appendComposerWithOptionChoice(
        _ choice: AgentOptionChoice,
        in threadId: String
    ) {
        let incoming = choice.editablePromptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !incoming.isEmpty else { return }

        let existing = composerDraft(for: threadId)
        if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            setComposerDraft(incoming, for: threadId)
        } else if existing.hasSuffix("\n") || existing.hasSuffix("\r") {
            setComposerDraft(existing + incoming, for: threadId)
        } else {
            setComposerDraft(existing + "\n" + incoming, for: threadId)
        }
    }

    // MARK: - Thread <-> Derived Issue Binding & Persistence

    /// Linked derived Issues associated with `threadId` (auto-detected from Agent replies).
    func linkedDerivedIssues(for threadId: String) -> [DerivedIssueLink] {
        derivedIssueLinksByThread[threadId] ?? []
    }

    /// Progress feed-back cards displayed inside a Direct Chat stream (always empty for Issue threads).
    func derivedProgressCards(for threadId: String) -> [DerivedIssueProgressCard] {
        guard isDirectChatThread(threadId) else { return [] }
        return derivedProgressCardsByThread[threadId] ?? []
    }

    /// Raw derived milestone cards stored for `threadId` (always empty for Issue threads).
    func storedDerivedProgressCards(for threadId: String) -> [DerivedIssueProgressCard] {
        guard isDirectChatThread(threadId) else { return [] }
        return derivedProgressCardsByThread[threadId] ?? []
    }

    @discardableResult
    func bindDerivedIssue(_ link: DerivedIssueLink, persist: Bool = true) -> Bool {
        var list = derivedIssueLinksByThread[link.sourceThreadId] ?? []
        if let idx = list.firstIndex(where: { $0.issueId == link.issueId }) {
            let existing = list[idx]
            var merged = existing
            if let idf = link.issueIdentifier, !idf.isEmpty {
                merged.issueIdentifier = idf
            }
            if !link.issueTitle.isEmpty {
                merged.issueTitle = link.issueTitle
            }
            if let assignee = link.assigneeAgentId {
                merged.assigneeAgentId = assignee
            }
            if merged.issueIdentifier == existing.issueIdentifier
                && merged.issueTitle == existing.issueTitle
                && merged.assigneeAgentId == existing.assigneeAgentId {
                return false
            }
            list[idx] = merged
        } else {
            list.append(link)
        }
        derivedIssueLinksByThread[link.sourceThreadId] = list
        if persist {
            persistDerivedIssueLinks()
        }
        return true
    }

    /// Scans completed Direct Chat replies for real workspace Issue identifiers (e.g. `AA-33`, `AA-38`)
    /// and persistently binds matching existing Issue threads for key-milestone feed-back.
    @discardableResult
    func scanAndBindReferencedIssues(in threadId: String, persist: Bool = true) -> Bool {
        guard isDirectChatThread(threadId) else { return false }
        let issueThreads = threads.filter { $0.kind == .issue }
        guard !issueThreads.isEmpty else { return false }

        var issueByIdentifier: [String: ChatThread] = [:]
        for issueThread in issueThreads {
            if let identifier = issueThread.issueIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
               !identifier.isEmpty {
                issueByIdentifier[identifier.uppercased()] = issueThread
            }
        }
        guard !issueByIdentifier.isEmpty else { return false }

        var newlyBoundIssueThreadIds: [String] = []
        var didMutateLinks = false
        let threadMessages = messages(for: threadId)
        for item in threadMessages {
            // Strictly extract only from completed Agent replies, never from user prompts.
            let refs = DerivedIssueReferenceExtractor.extractReferencedIssueIdentifiers(from: item)
            guard !refs.isEmpty else { continue }
            for ref in refs {
                guard let matchedThread = issueByIdentifier[ref.uppercased()] else { continue }
                let issueId = matchedThread.activeIssueId ?? ChatThread.extractResourceId(from: matchedThread.id)
                let alreadyBound = (derivedIssueLinksByThread[threadId] ?? []).contains { $0.issueId == issueId }
                let mutated = bindDerivedIssue(
                    DerivedIssueLink(
                        sourceThreadId: threadId,
                        issueId: issueId,
                        issueIdentifier: matchedThread.issueIdentifier,
                        issueTitle: matchedThread.title,
                        assigneeAgentId: matchedThread.primaryAgent?.id,
                        origin: .referencedInChat,
                        createdAt: item.createdAt
                    ),
                    persist: false
                )
                if mutated {
                    didMutateLinks = true
                }
                if !alreadyBound {
                    newlyBoundIssueThreadIds.append(matchedThread.id)
                }
            }
        }

        if persist && didMutateLinks {
            persistDerivedIssueLinks()
        }

        for issueThreadId in newlyBoundIssueThreadIds {
            syncDerivedProgressCards(forIssueThreadId: issueThreadId)
        }
        return didMutateLinks
    }

    // MARK: - Key-Milestone Feed-Back Synchronization & Deduplication

    /// Re-scans all Direct Chat sessions for referenced/newly created Issues and reconciles key milestones.
    func syncAllDerivedIssues() {
        var didMutateLinks = false
        for thread in threads.directChatThreads() {
            if scanAndBindReferencedIssues(in: thread.id, persist: false) {
                didMutateLinks = true
            }
        }
        if didMutateLinks {
            persistDerivedIssueLinks()
        }
        let allLinkedIssueThreadIds = Set(
            derivedIssueLinksByThread.values.flatMap { $0.map(\.issueThreadId) }
        )
        for issueThreadId in allLinkedIssueThreadIds {
            syncDerivedProgressCards(forIssueThreadId: issueThreadId)
        }
    }

    /// Reconciles key milestones (`in_review`, `blocked`, `failed`, delivery/acceptance `completed`)
    /// for `issueThreadId` across all Lead threads linked to it, deduplicating in-place.
    func syncDerivedProgressCards(forIssueThreadId issueThreadId: String) {
        let cleanIssueId = ChatThread.extractResourceId(from: issueThreadId)
        let matchingLinks = linkedSourceThreads(forIssueId: cleanIssueId)
        guard !matchingLinks.isEmpty else { return }

        let issueThread = threads.first(where: {
            $0.id == issueThreadId || $0.activeIssueId == cleanIssueId
        })
        let issueMessages = messages(for: issueThreadId)

        // Refresh cached link metadata (identifier / title) if the workspace thread has newer info.
        if let issueThread {
            var didMutateMetadata = false
            for link in matchingLinks {
                if link.issueTitle != issueThread.title || link.issueIdentifier != issueThread.issueIdentifier {
                    if bindDerivedIssue(
                        DerivedIssueLink(
                            sourceThreadId: link.sourceThreadId,
                            issueId: cleanIssueId,
                            issueIdentifier: issueThread.issueIdentifier ?? link.issueIdentifier,
                            issueTitle: issueThread.title,
                            assigneeAgentId: issueThread.primaryAgent?.id ?? link.assigneeAgentId,
                            origin: link.origin,
                            createdAt: link.createdAt
                        ),
                        persist: false
                    ) {
                        didMutateMetadata = true
                    }
                }
            }
            if didMutateMetadata {
                persistDerivedIssueLinks()
            }
        }

        var hasActiveDecisionCard = false
        var hasExplicitCompletedCard = false

        // 1. Pending / resolved Review Gate (`in_review` / `approved`)
        for msg in issueMessages {
            guard case .reviewGate(let gateIssueId, let title, let files, let adds, let dels, let summary, let status) = msg.content else {
                continue
            }
            let effectiveIssueId = ChatThread.extractResourceId(from: gateIssueId)
            guard effectiveIssueId == cleanIssueId || issueThread?.id == issueThreadId else { continue }

            switch status {
            case .pending:
                hasActiveDecisionCard = true
                let statsText = (files > 0 || adds > 0 || dels > 0)
                    ? "（\(files) 个文件，+\(adds)/-\(dels)）"
                    : ""
                let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedSummary = cleanSummary.isEmpty
                    ? "关联 Issue 已进入 In Review\(statsText)，等待审查确认。"
                    : "\(MessageSignalClassifier.compactSnippet(cleanSummary, fallback: "已进入待审查"))\(statsText)"

                for link in matchingLinks {
                    // Only record incremental transitions occurring at/after this thread linked the Issue
                    // (never retroactively back-fill pre-existing review gates above the user's message).
                    guard msg.createdAt >= link.createdAt else { continue }
                    let actions: [LeadDispatchAction] = [
                        LeadDispatchAction(
                            id: "confirm:\(msg.id.uuidString)",
                            label: "确认通过",
                            systemImage: "checkmark.bubble",
                            style: .primary,
                            kind: .confirmReviewPassed(threadId: issueThreadId, messageId: msg.id, issueId: gateIssueId)
                        ),
                        LeadDispatchAction(
                            id: "approve:\(msg.id.uuidString)",
                            label: "通过并 Done",
                            systemImage: "checkmark.circle.fill",
                            style: .secondary,
                            kind: .approveReview(threadId: issueThreadId, messageId: msg.id, issueId: gateIssueId)
                        ),
                        LeadDispatchAction(
                            id: "changes:\(msg.id.uuidString)",
                            label: "请求修改",
                            systemImage: "arrow.uturn.backward.circle",
                            style: .secondary,
                            kind: .beginRequestChanges(threadId: issueThreadId, messageId: msg.id, issueId: gateIssueId)
                        ),
                        jumpAction(forIssueThreadId: issueThreadId),
                    ]
                    upsertDerivedProgressCard(
                        DerivedIssueProgressCard(
                            id: DerivedIssueProgressCard.dedupeId(
                                sourceThreadId: link.sourceThreadId,
                                issueId: cleanIssueId,
                                milestone: .inReview,
                                token: msg.id.uuidString
                            ),
                            sourceThreadId: link.sourceThreadId,
                            issueId: cleanIssueId,
                            issueIdentifier: issueThread?.issueIdentifier ?? link.issueIdentifier,
                            issueTitle: issueThread?.title ?? (title.isEmpty ? link.issueTitle : title),
                            milestone: .inReview,
                            summary: resolvedSummary,
                            recommendedNextStep: "可直接确认通过、标记 Done 或退回修改。",
                            sourceMessageId: msg.id,
                            actions: actions,
                            createdAt: msg.createdAt,
                            isResolved: false
                        )
                    )
                }

            case .approved:
                resolveDerivedCards(
                    forIssueId: cleanIssueId,
                    milestone: .inReview,
                    resolutionNote: summary.contains("保留 In Review")
                        ? "已确认本轮审查通过（保留 In Review）"
                        : "审查已通过"
                )
                if !summary.contains("保留 In Review") {
                    hasExplicitCompletedCard = true
                    recordDerivedCompletedMilestone(
                        issueId: cleanIssueId,
                        issueThreadId: issueThreadId,
                        summary: "关联 Issue 已通过审查并完成交付。",
                        token: "approved-\(msg.id.uuidString)",
                        createdAt: msg.createdAt
                    )
                }

            case .changesRequested:
                resolveDerivedCards(
                    forIssueId: cleanIssueId,
                    milestone: .inReview,
                    resolutionNote: "已提交修改意见并退回执行"
                )

            case .rejected:
                resolveDerivedCards(
                    forIssueId: cleanIssueId,
                    milestone: .inReview,
                    resolutionNote: "已退回/取消"
                )
            }
        }

        // 2. Open / resolved Blockers (`blocked` & `app-request:*`)
        for msg in issueMessages {
            guard case .blockerQuestion(let blockerIssueId, let prompt, let options, let selectedOption) = msg.content else {
                continue
            }
            let isAppRequest = blockerIssueId.hasPrefix("app-request:")
            if selectedOption == nil {
                hasActiveDecisionCard = true
                let resumeOption = options.first(where: { opt in
                    let lower = opt.lowercased()
                    return !lower.contains("cancel") && !lower.contains("reject") && !lower.contains("deny")
                        && !opt.contains("取消") && !opt.contains("拒绝")
                }) ?? (isAppRequest ? "Approve" : "直接继续执行 (In Progress)")

                for link in matchingLinks {
                    guard msg.createdAt >= link.createdAt else { continue }
                    let actions: [LeadDispatchAction] = [
                        LeadDispatchAction(
                            id: "resume:\(msg.id.uuidString)",
                            label: isAppRequest ? "批准" : "继续执行",
                            systemImage: isAppRequest ? "checkmark.shield" : "play.fill",
                            style: .primary,
                            kind: .resumeBlockedIssue(
                                threadId: issueThreadId,
                                messageId: msg.id,
                                issueId: blockerIssueId,
                                option: resumeOption
                            )
                        ),
                        jumpAction(forIssueThreadId: issueThreadId),
                    ]
                    upsertDerivedProgressCard(
                        DerivedIssueProgressCard(
                            id: DerivedIssueProgressCard.dedupeId(
                                sourceThreadId: link.sourceThreadId,
                                issueId: cleanIssueId,
                                milestone: .blocked,
                                token: msg.id.uuidString
                            ),
                            sourceThreadId: link.sourceThreadId,
                            issueId: cleanIssueId,
                            issueIdentifier: issueThread?.issueIdentifier ?? link.issueIdentifier,
                            issueTitle: issueThread?.title ?? link.issueTitle,
                            milestone: .blocked,
                            summary: MessageSignalClassifier.compactSnippet(prompt, fallback: "关联 Issue 当前处于阻塞状态，等待你的指示。"),
                            recommendedNextStep: isAppRequest ? "请审批该权限请求以继续执行。" : "可一键继续执行，或跳转源 Issue 补充具体意见。",
                            sourceMessageId: msg.id,
                            actions: actions,
                            createdAt: msg.createdAt,
                            isResolved: false
                        )
                    )
                }
            } else {
                resolveDerivedCards(
                    forIssueId: cleanIssueId,
                    milestone: .blocked,
                    resolutionNote: "已处理：\(selectedOption ?? "已恢复")"
                )
            }
        }

        // 3. Failed runs (`task:failed` / runtime `[error]`)
        if let latestRun = issueMessages.last(where: {
            if case .liveRunStatus = $0.content { return true }
            return false
        }) {
            let classification = MessageSignalClassifier.classify(latestRun, in: issueThread)
            if classification.primaryCategory == .failure,
               case .liveRunStatus(let runId, _, _, _, _) = latestRun.content {
                let watchtowerFailureId = "failure:\(issueThreadId):\(runId)"
                let alreadyAcked = acknowledgedLeadItemIds.contains(watchtowerFailureId)
                if !alreadyAcked {
                    hasActiveDecisionCard = true
                }
                for link in matchingLinks {
                    guard latestRun.createdAt >= link.createdAt else { continue }
                    let retryPrompt = "请基于最近一次失败日志分析根因并重试修复，完成后汇报验证结果。"
                    let actions: [LeadDispatchAction] = alreadyAcked
                        ? [jumpAction(forIssueThreadId: issueThreadId)]
                        : [
                            LeadDispatchAction(
                                id: "retry:\(runId)",
                                label: "重试并汇报",
                                systemImage: "arrow.clockwise",
                                style: .primary,
                                kind: .retryOrSteer(threadId: issueThreadId, prompt: retryPrompt)
                            ),
                            jumpAction(forIssueThreadId: issueThreadId),
                        ]
                    upsertDerivedProgressCard(
                        DerivedIssueProgressCard(
                            id: DerivedIssueProgressCard.dedupeId(
                                sourceThreadId: link.sourceThreadId,
                                issueId: cleanIssueId,
                                milestone: .failed,
                                token: runId
                            ),
                            sourceThreadId: link.sourceThreadId,
                            issueId: cleanIssueId,
                            issueIdentifier: issueThread?.issueIdentifier ?? link.issueIdentifier,
                            issueTitle: issueThread?.title ?? link.issueTitle,
                            milestone: .failed,
                            summary: classification.summary,
                            recommendedNextStep: "建议让执行 Agent 排查失败日志并重试，或查看源 Issue 完整输出。",
                            sourceMessageId: latestRun.id,
                            actions: actions,
                            createdAt: latestRun.createdAt,
                            isResolved: alreadyAcked,
                            resolutionNote: alreadyAcked ? "已发起重试/排查" : nil
                        )
                    )
                }
            }
        }

        // 4. Acceptance / verification conclusion emitted by the Issue's Agent (when no pending decision or done card covers it)
        if !hasActiveDecisionCard && !hasExplicitCompletedCard,
           let latestAgentText = issueMessages.last(where: {
               if case .agentText(_, false) = $0.content { return true }
               return false
           }) {
            let classification = MessageSignalClassifier.classify(latestAgentText, in: issueThread)
            if classification.primaryCategory == .verification {
                recordDerivedCompletedMilestone(
                    issueId: cleanIssueId,
                    issueThreadId: issueThreadId,
                    summary: classification.summary,
                    token: "verify-\(latestAgentText.id.uuidString)",
                    createdAt: latestAgentText.createdAt,
                    resolutionNote: "已产出验收结论"
                )
            }
        }
    }

    /// Handles explicit status transitions from WS `issue:updated` even when the Issue's message list
    /// has not been loaded yet (for example `status == "done"`).
    func handleDerivedIssueStatusTransition(
        issueId: String,
        issueThreadId: String,
        reviewDecision: ReviewDecision
    ) {
        let cleanIssueId = ChatThread.extractResourceId(from: issueId)
        switch reviewDecision {
        case .approved:
            resolveDerivedCards(
                forIssueId: cleanIssueId,
                milestone: .inReview,
                resolutionNote: "已完成交付"
            )
            resolveDerivedCards(
                forIssueId: cleanIssueId,
                milestone: .blocked,
                resolutionNote: "已完成交付"
            )
            recordDerivedCompletedMilestone(
                issueId: cleanIssueId,
                issueThreadId: issueThreadId,
                summary: "关联 Issue 已完成交付（Done）。",
                token: "done",
                createdAt: Date()
            )
        case .changesRequested:
            resolveDerivedCards(
                forIssueId: cleanIssueId,
                milestone: .inReview,
                resolutionNote: "已退回修改并继续执行"
            )
        case .rejected:
            resolveDerivedCards(
                forIssueId: cleanIssueId,
                milestone: .inReview,
                resolutionNote: "任务已取消"
            )
        case .pending:
            syncDerivedProgressCards(forIssueThreadId: issueThreadId)
        }
    }

    func handleDerivedBlockerResolved(
        issueId: String,
        selectedOption: String
    ) {
        let cleanIssueId = ChatThread.extractResourceId(from: issueId)
        resolveDerivedCards(
            forIssueId: cleanIssueId,
            milestone: .blocked,
            resolutionNote: "已处理：\(selectedOption)"
        )
    }

    func acknowledgeDerivedFailures(forIssueThreadId issueThreadId: String) {
        let cleanIssueId = ChatThread.extractResourceId(from: issueThreadId)
        for item in leadDispatchItems where item.sourceThreadId == issueThreadId && item.category == .failure {
            acknowledgeLeadDispatchItem(item.id)
        }
        resolveDerivedCards(
            forIssueId: cleanIssueId,
            milestone: .failed,
            resolutionNote: "已发送重试/排查指令"
        )
    }

    // MARK: - Private Helpers

    private func linkedSourceThreads(forIssueId cleanIssueId: String) -> [DerivedIssueLink] {
        derivedIssueLinksByThread.values.flatMap { links in
            links.filter { $0.issueId == cleanIssueId }
        }
    }

    private func recordDerivedCompletedMilestone(
        issueId cleanIssueId: String,
        issueThreadId: String,
        summary: String,
        token: String,
        createdAt: Date,
        resolutionNote: String = "关键交付已完成"
    ) {
        let matchingLinks = linkedSourceThreads(forIssueId: cleanIssueId)
        guard !matchingLinks.isEmpty else { return }
        let issueThread = threads.first(where: {
            $0.id == issueThreadId || $0.activeIssueId == cleanIssueId
        })

        for link in matchingLinks {
            guard createdAt >= link.createdAt else { continue }
            upsertDerivedProgressCard(
                DerivedIssueProgressCard(
                    id: DerivedIssueProgressCard.dedupeId(
                        sourceThreadId: link.sourceThreadId,
                        issueId: cleanIssueId,
                        milestone: .completed,
                        token: token
                    ),
                    sourceThreadId: link.sourceThreadId,
                    issueId: cleanIssueId,
                    issueIdentifier: issueThread?.issueIdentifier ?? link.issueIdentifier,
                    issueTitle: issueThread?.title ?? link.issueTitle,
                    milestone: .completed,
                    summary: summary,
                    recommendedNextStep: "可打开源 Issue 复核最终交付结果。",
                    sourceMessageId: nil,
                    actions: [jumpAction(forIssueThreadId: issueThreadId)],
                    createdAt: createdAt,
                    isResolved: true,
                    resolutionNote: resolutionNote
                )
            )
        }
    }

    private func upsertDerivedProgressCard(_ card: DerivedIssueProgressCard) {
        var list = derivedProgressCardsByThread[card.sourceThreadId] ?? []
        if let index = list.firstIndex(where: { $0.id == card.id }) {
            var updated = card
            updated.createdAt = list[index].createdAt
            list[index] = updated
        } else {
            list.append(card)
            list.sort { $0.createdAt < $1.createdAt }
        }
        derivedProgressCardsByThread[card.sourceThreadId] = list
    }

    private func resolveDerivedCards(
        forIssueId cleanIssueId: String,
        milestone: DerivedIssueMilestone,
        resolutionNote: String
    ) {
        for threadId in Array(derivedProgressCardsByThread.keys) {
            guard var list = derivedProgressCardsByThread[threadId] else { continue }
            var changed = false
            for idx in list.indices where list[idx].issueId == cleanIssueId && list[idx].milestone == milestone {
                if !list[idx].isResolved || list[idx].resolutionNote != resolutionNote {
                    list[idx].isResolved = true
                    list[idx].resolutionNote = resolutionNote
                    list[idx].actions = [jumpAction(forIssueThreadId: list[idx].issueThreadId)]
                    changed = true
                }
            }
            if changed {
                derivedProgressCardsByThread[threadId] = list
            }
        }
    }

    private func jumpAction(forIssueThreadId issueThreadId: String) -> LeadDispatchAction {
        LeadDispatchAction(
            id: "jump:\(issueThreadId)",
            label: "查看源 Issue",
            systemImage: "arrow.up.forward.square",
            style: .secondary,
            kind: .jumpToSourceThread(threadId: issueThreadId)
        )
    }

    private func persistDerivedIssueLinks() {
        derivedIssueLinkStore.saveLinks(derivedIssueLinksByThread)
    }
}
