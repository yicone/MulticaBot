import Foundation

public extension ChatStore {
    // MARK: - Chat-to-Issue Draft Triggers (Explicit User Confirmation Only)

    /// Returns an auto-extracted editable Issue draft beneath a completed 「主调度」 agent message,
    /// or `nil` when the message contains no issue-creation proposal, was dismissed, or already created.
    func suggestedIssueDraft(
        for message: ChatMessageItem,
        in threadId: String,
        availableAgents: [AgentContact] = []
    ) -> ChatIssueDraft? {
        guard isLeadThread(threadId) else { return nil }
        let draftId = ChatIssueDraft.suggestionDraftId(for: message.id)
        guard !dismissedIssueDraftIds.contains(draftId) else { return nil }
        guard createdIssueByDraftId[draftId] == nil else { return nil }
        guard let thread = threads.first(where: { $0.id == threadId }) else { return nil }

        let agents = resolvedCandidateAgents(explicit: availableAgents, in: thread)
        return ChatIssueDraftExtractor.extractSuggestion(
            from: message,
            in: thread,
            availableAgents: agents
        )
    }

    /// Returns the created Issue result if `message` already produced an Issue via its draft card.
    func createdIssueResult(forSuggestionMessageId messageId: UUID) -> CreatedIssueResult? {
        createdIssueByDraftId[ChatIssueDraft.suggestionDraftId(for: messageId)]
    }

    /// Opens an editable Issue draft from the 「主调度」 composer's "从当前讨论建单" button.
    /// Does NOT call the backend; creation happens only after explicit `confirmCreateIssue(...)`.
    @discardableResult
    func openManualIssueDraft(
        in threadId: String,
        availableAgents: [AgentContact] = []
    ) -> ChatIssueDraft? {
        guard isLeadThread(threadId),
              let thread = threads.first(where: { $0.id == threadId }) else {
            return nil
        }
        let agents = resolvedCandidateAgents(explicit: availableAgents, in: thread)
        let draft = ChatIssueDraftExtractor.draftFromConversationContext(
            thread: thread,
            messages: messages(for: threadId),
            availableAgents: agents,
            currentComposerText: composerDraft(for: threadId)
        )
        activeManualIssueDraftByThread[threadId] = draft
        return draft
    }

    func activeManualIssueDraft(for threadId: String) -> ChatIssueDraft? {
        activeManualIssueDraftByThread[threadId]
    }

    func dismissIssueDraft(_ draft: ChatIssueDraft) {
        if draft.source == .manualComposer {
            if activeManualIssueDraftByThread[draft.sourceThreadId]?.id == draft.id {
                activeManualIssueDraftByThread.removeValue(forKey: draft.sourceThreadId)
            }
        } else {
            dismissedIssueDraftIds.insert(draft.id)
        }
    }

    func isCreatingIssue(forDraftId draftId: String) -> Bool {
        creatingIssueDraftIds.contains(draftId)
    }

    /// Explicitly creates an Issue after user confirmation ("确认创建"), binds it persistently to
    /// `threadId`, upserts the new Issue thread into the sidebar, and records a creation card in-stream.
    @discardableResult
    func confirmCreateIssue(
        from draft: ChatIssueDraft,
        title: String,
        description: String,
        assigneeAgentId: String?
    ) async -> CreatedIssueResult? {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else {
            lastErrorMessage = "Issue 标题不能为空。"
            return nil
        }
        guard !creatingIssueDraftIds.contains(draft.id) else { return nil }

        creatingIssueDraftIds.insert(draft.id)
        defer { creatingIssueDraftIds.remove(draft.id) }

        let input = CreateIssueInput(
            title: trimmedTitle,
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            assigneeAgentId: AgentContact.normalizedAgentId(assigneeAgentId),
            status: "todo"
        )

        do {
            let created = try await performCreateIssue(input)
            createdIssueByDraftId[draft.id] = created
            if draft.source == .manualComposer {
                activeManualIssueDraftByThread.removeValue(forKey: draft.sourceThreadId)
                // Clear composer draft only if it matches the seed text used to build this manual draft.
                if !composerDraft(for: draft.sourceThreadId).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   composerDraft(for: draft.sourceThreadId).trimmingCharacters(in: .whitespacesAndNewlines) == draft.description.trimmingCharacters(in: .whitespacesAndNewlines) {
                    setComposerDraft("", for: draft.sourceThreadId)
                }
            }

            upsertCreatedIssueThread(created)
            bindDerivedIssue(
                DerivedIssueLink(
                    sourceThreadId: draft.sourceThreadId,
                    issueId: created.issueId,
                    issueIdentifier: created.identifier,
                    issueTitle: created.title,
                    assigneeAgentId: created.assigneeAgentId,
                    origin: .createdFromChat,
                    createdAt: created.createdAt
                )
            )

            let assigneeLabel: String
            if let assigneeId = created.assigneeAgentId,
               let resolvedAgent = lookupAgent(byId: assigneeId) {
                assigneeLabel = "，已指派给 \(resolvedAgent.name)"
            } else {
                assigneeLabel = ""
            }
            let summary = created.description.isEmpty
                ? "已从当前主调度讨论创建 Issue\(assigneeLabel)。"
                : MessageSignalClassifier.compactSnippet(created.description, fallback: "已创建 Issue\(assigneeLabel)。")

            let card = DerivedIssueProgressCard(
                id: DerivedIssueProgressCard.dedupeId(
                    sourceThreadId: draft.sourceThreadId,
                    issueId: created.issueId,
                    milestone: .created,
                    token: "created"
                ),
                sourceThreadId: draft.sourceThreadId,
                issueId: created.issueId,
                issueIdentifier: created.identifier,
                issueTitle: created.title,
                milestone: .created,
                summary: summary,
                recommendedNextStep: "后续进入待审查、阻塞、失败或关键交付完成时，将自动回流到本会话。",
                sourceMessageId: nil,
                actions: [
                    LeadDispatchAction(
                        id: "jump:\(created.threadId)",
                        label: "查看源 Issue",
                        systemImage: "arrow.up.forward.square",
                        style: .secondary,
                        kind: .jumpToSourceThread(threadId: created.threadId)
                    )
                ],
                createdAt: created.createdAt,
                isResolved: false
            )
            upsertDerivedProgressCard(card)
            return created
        } catch {
            recordErrorIfNeeded(error)
            return nil
        }
    }

    // MARK: - Thread <-> Derived Issue Binding & Persistence

    /// Linked derived Issues associated with `threadId` (created from chat or referenced by ID).
    func linkedDerivedIssues(for threadId: String) -> [DerivedIssueLink] {
        derivedIssueLinksByThread[threadId] ?? []
    }

    /// Progress feed-back cards displayed inside the 「主调度」 stream (always empty for Issue threads).
    func derivedProgressCards(for threadId: String) -> [DerivedIssueProgressCard] {
        guard isLeadThread(threadId) else { return [] }
        let cards = derivedProgressCardsByThread[threadId] ?? []
        if isLeadSessionDecisionsOnly || selectedLeadSignalCategory != nil {
            return cards.filter { card in
                if isLeadSessionDecisionsOnly {
                    guard card.milestone.requiresDecision && !card.isResolved else { return false }
                }
                if let category = selectedLeadSignalCategory {
                    guard card.milestone.signalCategory == category else { return false }
                }
                return true
            }
        }
        return cards
    }

    func bindDerivedIssue(_ link: DerivedIssueLink) {
        var list = derivedIssueLinksByThread[link.sourceThreadId] ?? []
        if let idx = list.firstIndex(where: { $0.issueId == link.issueId }) {
            // Preserve `.createdFromChat` origin if previously created directly from this chat.
            var merged = list[idx]
            if let idf = link.issueIdentifier, !idf.isEmpty {
                merged.issueIdentifier = idf
            }
            if !link.issueTitle.isEmpty {
                merged.issueTitle = link.issueTitle
            }
            if let assignee = link.assigneeAgentId {
                merged.assigneeAgentId = assignee
            }
            list[idx] = merged
        } else {
            list.append(link)
        }
        derivedIssueLinksByThread[link.sourceThreadId] = list
        persistDerivedIssueLinks()
    }

    /// Scans completed 「主调度」 replies for real workspace Issue identifiers (e.g. `AA-36`) and
    /// binds matching existing Issue threads into the persistent association list.
    func scanAndBindReferencedIssues(in threadId: String) {
        guard isLeadThread(threadId) else { return }
        let issueThreads = threads.filter { $0.kind == .issue }
        guard !issueThreads.isEmpty else { return }

        var issueByIdentifier: [String: ChatThread] = [:]
        for issueThread in issueThreads {
            if let identifier = issueThread.issueIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
               !identifier.isEmpty {
                issueByIdentifier[identifier.uppercased()] = issueThread
            }
        }
        guard !issueByIdentifier.isEmpty else { return }

        var newlyBoundIssueThreadIds: [String] = []
        let messages = messages(for: threadId)
        for item in messages {
            guard case .agentText(let markdown, false) = item.content else { continue }
            let refs = ChatIssueDraftExtractor.extractReferencedIssueIdentifiers(from: markdown)
            for ref in refs {
                guard let matchedThread = issueByIdentifier[ref.uppercased()] else { continue }
                let issueId = matchedThread.activeIssueId ?? ChatThread.extractResourceId(from: matchedThread.id)
                let alreadyBound = (derivedIssueLinksByThread[threadId] ?? []).contains { $0.issueId == issueId }
                bindDerivedIssue(
                    DerivedIssueLink(
                        sourceThreadId: threadId,
                        issueId: issueId,
                        issueIdentifier: matchedThread.issueIdentifier,
                        issueTitle: matchedThread.title,
                        assigneeAgentId: matchedThread.primaryAgent?.id,
                        origin: .referencedInChat,
                        createdAt: item.createdAt
                    )
                )
                if !alreadyBound {
                    newlyBoundIssueThreadIds.append(matchedThread.id)
                }
            }
        }

        for issueThreadId in newlyBoundIssueThreadIds {
            syncDerivedProgressCards(forIssueThreadId: issueThreadId)
        }
    }

    // MARK: - Key-Milestone Feed-Back Synchronization & Deduplication

    /// Re-scans the primary Lead hub for referenced Issues and reconciles key milestones for all linked Issues.
    func syncAllDerivedIssues() {
        if let hubId = primaryLeadThreadId {
            scanAndBindReferencedIssues(in: hubId)
        }
        let allLinkedIssueThreadIds = Set(
            derivedIssueLinksByThread.values.flatMap { $0.map(\.issueThreadId) }
        )
        for issueThreadId in allLinkedIssueThreadIds {
            syncDerivedProgressCards(forIssueThreadId: issueThreadId)
        }
    }

    /// Reconciles key milestones (`in_review`, `blocked`, `failed`, `completed`) for `issueThreadId`
    /// across all Lead threads linked to it, deduplicating in-place to avoid feed spam.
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
            for link in matchingLinks {
                if link.issueTitle != issueThread.title || link.issueIdentifier != issueThread.issueIdentifier {
                    bindDerivedIssue(
                        DerivedIssueLink(
                            sourceThreadId: link.sourceThreadId,
                            issueId: cleanIssueId,
                            issueIdentifier: issueThread.issueIdentifier ?? link.issueIdentifier,
                            issueTitle: issueThread.title,
                            assigneeAgentId: issueThread.primaryAgent?.id ?? link.assigneeAgentId,
                            origin: link.origin,
                            createdAt: link.createdAt
                        )
                    )
                }
            }
        }

        // 1. Pending / resolved Review Gate (`in_review` / `approved`)
        var hasPendingReviewGate = false
        for msg in issueMessages {
            guard case .reviewGate(let gateIssueId, let title, let files, let adds, let dels, let summary, let status) = msg.content else {
                continue
            }
            let effectiveIssueId = ChatThread.extractResourceId(from: gateIssueId)
            guard effectiveIssueId == cleanIssueId || issueThread?.id == issueThreadId else { continue }

            switch status {
            case .pending:
                hasPendingReviewGate = true
                let statsText = (files > 0 || adds > 0 || dels > 0)
                    ? "（\(files) 个文件，+\(adds)/-\(dels)）"
                    : ""
                let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedSummary = cleanSummary.isEmpty
                    ? "派生 Issue 已进入 In Review\(statsText)，等待审查确认。"
                    : "\(MessageSignalClassifier.compactSnippet(cleanSummary, fallback: "已进入待审查"))\(statsText)"

                for link in matchingLinks {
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
                            recommendedNextStep: "可直接确认通过、标记 Done 或退回修改，无需离开主调度。",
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
                // Only emit a separate `.completed` delivery card when truly completed (not confirm-keep-in-review).
                if !summary.contains("保留 In Review") {
                    recordDerivedCompletedMilestone(
                        issueId: cleanIssueId,
                        issueThreadId: issueThreadId,
                        summary: "派生 Issue 已通过审查并完成交付。",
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
        _ = hasPendingReviewGate

        // 2. Open / resolved Blockers (`blocked` & `app-request:*`)
        for msg in issueMessages {
            guard case .blockerQuestion(let blockerIssueId, let prompt, let options, let selectedOption) = msg.content else {
                continue
            }
            let isAppRequest = blockerIssueId.hasPrefix("app-request:")
            if selectedOption == nil {
                let resumeOption = options.first(where: { opt in
                    let lower = opt.lowercased()
                    return !lower.contains("cancel") && !lower.contains("reject") && !lower.contains("deny")
                        && !opt.contains("取消") && !opt.contains("拒绝")
                }) ?? (isAppRequest ? "Approve" : "直接继续执行 (In Progress)")

                for link in matchingLinks {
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
                            summary: MessageSignalClassifier.compactSnippet(prompt, fallback: "派生 Issue 当前处于阻塞状态，等待你的指示。"),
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
                for link in matchingLinks {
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
                summary: "派生 Issue 已完成交付（Done）。",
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

    private func resolvedCandidateAgents(explicit: [AgentContact], in thread: ChatThread) -> [AgentContact] {
        var seen = Set<String>()
        var merged: [AgentContact] = []
        for agent in explicit + thread.participants + threads.flatMap(\.participants) {
            if seen.insert(agent.id).inserted {
                merged.append(agent)
            }
        }
        return merged
    }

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
        createdAt: Date
    ) {
        let matchingLinks = linkedSourceThreads(forIssueId: cleanIssueId)
        guard !matchingLinks.isEmpty else { return }
        let issueThread = threads.first(where: {
            $0.id == issueThreadId || $0.activeIssueId == cleanIssueId
        })

        for link in matchingLinks {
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
                    resolutionNote: "关键交付已完成"
                )
            )
        }
    }

    private func upsertDerivedProgressCard(_ card: DerivedIssueProgressCard) {
        var list = derivedProgressCardsByThread[card.sourceThreadId] ?? []
        if let index = list.firstIndex(where: { $0.id == card.id }) {
            // Preserve original timestamp to prevent timeline jump on repeated REST/WS refreshes.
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
