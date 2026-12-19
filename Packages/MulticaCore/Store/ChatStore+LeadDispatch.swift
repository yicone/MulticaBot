import Foundation

public extension ChatStore {
    // MARK: - Direct Chat & Issue Thread Identification

    /// Returns `true` for any 1:1 Direct Chat thread (`kind == .directChat`).
    /// Every Direct Chat thread has equal Wakeup, option prompt card, derived-issue tracking,
    /// and Webhook capabilities.
    func isDirectChatThread(_ thread: ChatThread) -> Bool {
        !thread.isGroup && thread.kind != .issue
    }

    func isDirectChatThread(_ threadId: String) -> Bool {
        guard !isIssueThread(threadId) else { return false }
        if let thread = threads.first(where: { $0.id == threadId }) {
            return isDirectChatThread(thread)
        }
        return threadId.hasPrefix(ChatThread.directChatIDPrefix)
    }

    /// Returns `true` for any Issue thread. Issue threads are strictly protected from message filtering.
    func isIssueThread(_ threadId: String) -> Bool {
        if threadId.hasPrefix(ChatThread.issueIDPrefix) {
            return true
        }
        return threads.first(where: { $0.id == threadId })?.kind == .issue
    }

    /// Message-level filtering inside conversations is retired; the global 「待决策」 panel
    /// operates at the workspace level. Issue threads ALWAYS remain 100% unfiltered.
    func canFilterMessages(in threadId: String) -> Bool {
        _ = threadId
        return false
    }

    // MARK: - Local Deterministic Message Classification

    func classifyMessage(_ item: ChatMessageItem, in threadId: String) -> MessageSignalClassification {
        let thread = threads.first(where: { $0.id == threadId })
        return MessageRenderCache.shared.classification(for: item, thread: thread)
    }

    /// Returns the full unfiltered message stream for `threadId`.
    ///
    /// **Hard invariant**: Both Issue threads and individual Agent Direct Chat sessions
    /// ALWAYS preserve 100% of raw messages with zero truncation or filtering.
    func displayedMessages(for threadId: String) -> [ChatMessageItem] {
        messages(for: threadId)
    }

    /// Timeline rows that stay stable while a later message is streaming.
    func historicalTimelineMessages(for threadId: String) -> [ChatMessageItem] {
        historicalDisplayedMessages(for: threadId)
    }

    /// Number of raw messages hidden in `threadId` (always `0`).
    func hiddenMessageCount(in threadId: String) -> Int {
        0
    }

    func resetLeadSessionFilters() {
        isLeadSessionDecisionsOnly = false
        selectedLeadSignalCategory = nil
    }

    // MARK: - Workspace Pending Decisions Watchtower Synthesis (Revision-Cached)

    internal func leadDispatchSnapshot() -> LeadDispatchSnapshot {
        // Touch observed inputs so SwiftUI's `@Observable` tracking registers dependencies
        // even when the cached snapshot is returned in O(1).
        let _ = (
            threads.count,
            messagesByThread.count,
            acknowledgedLeadItemIds.count
        )

        if isPendingDecisionPublicationHeld, let frozen = frozenLeadDispatchSnapshot {
            return frozen
        }

        if let cached = cachedLeadDispatchSnapshot, cached.revision == leadDispatchDataRevision {
            return cached
        }

        let items = LeadDispatchSynthesizer.synthesize(
            threads: threads,
            messagesByThread: messagesByThread,
            acknowledgedItemIds: acknowledgedLeadItemIds,
            resolvingAgent: { self.lookupAgent(byId: $0) }
        )

        var pendingItems: [LeadDispatchItem] = []
        var pendingSourceThreadIds = Set<String>()
        var pendingReviewThreadIds = Set<String>()
        var openBlockerThreadIds = Set<String>()
        var primarySignalByThreadId: [String: MessageSignalCategory] = [:]

        for (threadId, threadMessages) in messagesByThread {
            for item in threadMessages {
                switch item.content {
                case .reviewGate(_, _, _, _, _, _, let status) where status == .pending:
                    pendingReviewThreadIds.insert(threadId)
                case .blockerQuestion(_, _, _, let selectedOption) where selectedOption == nil:
                    openBlockerThreadIds.insert(threadId)
                default:
                    break
                }
            }
        }

        for item in items {
            if item.requiresDecision {
                pendingItems.append(item)
                pendingSourceThreadIds.insert(item.sourceThreadId)
            }
            if primarySignalByThreadId[item.sourceThreadId] == nil {
                primarySignalByThreadId[item.sourceThreadId] = item.category
            }
        }

        let snapshot = LeadDispatchSnapshot(
            revision: leadDispatchDataRevision,
            items: items,
            pendingItems: pendingItems,
            pendingSourceThreadIds: pendingSourceThreadIds,
            pendingReviewThreadIds: pendingReviewThreadIds,
            openBlockerThreadIds: openBlockerThreadIds,
            primarySignalByThreadId: primarySignalByThreadId
        )
        cachedLeadDispatchSnapshot = snapshot
        leadDispatchSynthesisCount += 1
        return snapshot
    }

    /// Synthesized workspace-wide advisory items ordered by urgency and recency.
    var leadDispatchItems: [LeadDispatchItem] {
        leadDispatchSnapshot().items
    }

    /// Active workspace items that currently require a human decision or intervention.
    var pendingLeadDecisionItems: [LeadDispatchItem] {
        leadDispatchSnapshot().pendingItems
    }

    /// Non-destructively filtered workspace decision items respecting the 「待决策」 panel filters.
    var filteredLeadDispatchItems: [LeadDispatchItem] {
        leadDispatchSnapshot().items.filter { item in
            if isLeadSessionDecisionsOnly && !item.requiresDecision {
                return false
            }
            if let category = selectedLeadSignalCategory, !item.matches(category) {
                return false
            }
            return true
        }
    }

    /// Total count of actionable pending decisions across all active threads/issues in the workspace.
    var pendingDecisionCount: Int {
        if isPendingDecisionPublicationHeld {
            return settledPendingDecisionCount
        }
        return leadDispatchSnapshot().pendingItems.count
    }

    /// Categories currently present in the workspace 「待决策」 panel (or explicitly selected),
    /// counted by each item's primary category so pill counts partition cleanly.
    var populatedLeadCategories: [(category: MessageSignalCategory, count: Int)] {
        let allItems = leadDispatchSnapshot().items
        return MessageSignalCategory.filterableCategories.compactMap { category in
            let count = allItems.filter { $0.category == category }.count
            if count > 0 || selectedLeadSignalCategory == category {
                return (category, count)
            }
            return nil
        }
    }

    /// Only show the category filter pill bar in the 「待决策」 panel when at least 2 distinct
    /// categories exist (or when a category filter is already active), avoiding duplicate counts.
    var shouldShowLeadCategoryFilterBar: Bool {
        populatedLeadCategories.count > 1 || selectedLeadSignalCategory != nil
    }

    /// Whether `threadId` itself currently requires a decision (strictly per-thread, never
    /// inheriting workspace-wide counts from other Issues).
    func threadRequiresDecision(_ threadId: String) -> Bool {
        if hasPendingReview(in: threadId) || hasOpenBlocker(in: threadId) {
            return true
        }
        return leadDispatchSnapshot().pendingSourceThreadIds.contains(threadId)
    }

    /// Highest-priority active signal category for a thread row badge in the sidebar.
    func primarySignalCategory(for threadId: String) -> MessageSignalCategory? {
        leadDispatchSnapshot().primarySignalByThreadId[threadId]
    }

    /// Non-destructive thread list filter combining optional text search and "仅看需决策".
    func visibleThreads(
        searchText: String = "",
        decisionsOnly: Bool? = nil
    ) -> [ChatThread] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldFilterDecisions = decisionsOnly ?? isThreadListDecisionsOnly

        return threads.filter { thread in
            if shouldFilterDecisions && !threadRequiresDecision(thread.id) {
                return false
            }
            guard !query.isEmpty else { return true }
            return thread.title.localizedCaseInsensitiveContains(query)
                || (thread.issueIdentifier?.localizedCaseInsensitiveContains(query) ?? false)
                || (thread.activeIssueId?.localizedCaseInsensitiveContains(query) ?? false)
                || thread.participants.contains { agent in
                    let resolved = lookupAgent(byId: agent.id) ?? agent
                    return resolved.name.localizedCaseInsensitiveContains(query)
                        || resolved.role.localizedCaseInsensitiveContains(query)
                }
        }
    }

    // MARK: - Workspace Pending Decision Closed-Loop Actions

    /// Resolves the thread ID associated with `issueId` (matching `issue:<id>`, `activeIssueId`, or `issueIdentifier`).
    func threadId(forIssueId issueId: String) -> String? {
        let clean = ChatThread.extractResourceId(from: issueId)
        let prefixed = ChatThread.issueThreadId(issueId: clean)
        if let exact = threads.first(where: {
            $0.id == prefixed || $0.id == issueId || $0.activeIssueId == clean || $0.activeIssueId == issueId || $0.issueIdentifier?.caseInsensitiveCompare(clean) == .orderedSame
        }) {
            return exact.id
        }
        return nil
    }

    /// Selects the source Issue thread matching `issueId` and returns its thread ID if found.
    @discardableResult
    func jumpToIssue(_ issueId: String) -> String? {
        guard let targetThreadId = threadId(forIssueId: issueId) else { return nil }
        selectThread(targetThreadId)
        return targetThreadId
    }

    /// Unblocks a blocked issue (or approves an `app-request`) and syncs `ChatStore` immediately.
    func resumeBlockedIssue(
        messageId: UUID,
        in threadId: String,
        option: String? = nil
    ) async {
        let resolvedOption: String = {
            if let option, !option.isEmpty { return option }
            if let item = messages(for: threadId).first(where: { $0.id == messageId }),
               case .blockerQuestion(let issueId, _, let options, _) = item.content {
                let isAppReq = issueId.hasPrefix("app-request:")
                return options.first(where: { opt in
                    let lower = opt.lowercased()
                    return !lower.contains("cancel") && !lower.contains("reject") && !lower.contains("deny")
                        && !opt.contains("取消") && !opt.contains("拒绝")
                }) ?? (isAppReq ? "Approve" : "直接继续执行 (In Progress)")
            }
            return "直接继续执行 (In Progress)"
        }()
        await selectBlockerOption(resolvedOption, messageId: messageId, in: threadId)
    }

    /// Cancels a blocked issue (or rejects an `app-request`) and syncs `ChatStore` immediately.
    func cancelBlockedIssue(
        messageId: UUID,
        in threadId: String,
        option: String? = nil
    ) async {
        let resolvedOption: String = {
            if let option, !option.isEmpty { return option }
            if let item = messages(for: threadId).first(where: { $0.id == messageId }),
               case .blockerQuestion(let issueId, _, let options, _) = item.content {
                let isAppReq = issueId.hasPrefix("app-request:")
                return options.first(where: { opt in
                    let lower = opt.lowercased()
                    return lower.contains("cancel") || lower.contains("reject") || lower.contains("deny")
                        || opt.contains("取消") || opt.contains("拒绝")
                }) ?? (isAppReq ? "Reject" : "取消任务")
            }
            return "取消任务"
        }()
        await selectBlockerOption(resolvedOption, messageId: messageId, in: threadId)
    }

    /// Executes a structured `LeadDispatchAction` from the workspace 「待决策」 panel or a derived
    /// progress card and syncs state immediately.
    @discardableResult
    func executeLeadDispatchAction(
        _ action: LeadDispatchAction,
        inLeadThreadId targetDirectChatId: String? = nil
    ) async -> LeadDispatchActionOutcome {
        switch action.kind {
        case .confirmReviewPassed(let threadId, let messageId, _):
            await confirmReviewPassed(messageId: messageId, in: threadId)
            return LeadDispatchActionOutcome(
                executed: lastErrorMessage == nil,
                statusNotice: lastErrorMessage == nil ? "已确认本轮审查通过（保留 In Review）" : nil
            )

        case .approveReview(let threadId, let messageId, _):
            await approveReview(messageId: messageId, in: threadId)
            return LeadDispatchActionOutcome(
                executed: lastErrorMessage == nil,
                statusNotice: lastErrorMessage == nil ? "已通过审查并标记完成" : nil
            )

        case .beginRequestChanges(let threadId, let messageId, _):
            beginRequestChanges(messageId: messageId, in: threadId)
            selectThread(threadId)
            return LeadDispatchActionOutcome(
                executed: true,
                navigateToThreadId: threadId,
                focusComposer: true,
                statusNotice: "已切换至源 Issue，请输入修改意见"
            )

        case .resumeBlockedIssue(let threadId, let messageId, _, let option):
            await resumeBlockedIssue(messageId: messageId, in: threadId, option: option)
            return LeadDispatchActionOutcome(
                executed: lastErrorMessage == nil,
                statusNotice: lastErrorMessage == nil ? "已恢复执行" : nil
            )

        case .cancelBlockedIssue(let threadId, let messageId, _, let option):
            await cancelBlockedIssue(messageId: messageId, in: threadId, option: option)
            return LeadDispatchActionOutcome(
                executed: lastErrorMessage == nil,
                statusNotice: lastErrorMessage == nil ? "已取消任务" : nil
            )

        case .retryOrSteer(let threadId, let prompt):
            await sendPrompt(prompt, in: threadId)
            if lastErrorMessage == nil {
                acknowledgeDerivedFailures(forIssueThreadId: threadId)
            }
            return LeadDispatchActionOutcome(
                executed: lastErrorMessage == nil,
                statusNotice: lastErrorMessage == nil ? "已发送重试/排查指令" : nil
            )

        case .jumpToSourceThread(let threadId):
            selectThread(threadId)
            return LeadDispatchActionOutcome(
                executed: true,
                navigateToThreadId: threadId,
                focusComposer: false
            )

        case .sendLeadFollowUp(let prompt, let prefillOnly):
            guard let targetThreadId = targetDirectChatId
                ?? threads.leadThread?.id
                ?? threads.directChatThreads().first?.id
                ?? selectedThreadId else {
                return LeadDispatchActionOutcome(executed: false)
            }
            if prefillOnly {
                setComposerDraft(prompt, for: targetThreadId)
                return LeadDispatchActionOutcome(
                    executed: true,
                    navigateToThreadId: targetThreadId,
                    focusComposer: true,
                    statusNotice: "已填入草稿，可编辑后发送"
                )
            } else {
                await sendPrompt(prompt, in: targetThreadId)
                return LeadDispatchActionOutcome(
                    executed: lastErrorMessage == nil,
                    navigateToThreadId: targetThreadId,
                    focusComposer: false,
                    statusNotice: lastErrorMessage == nil ? "已发送给 Agent 跟进" : nil
                )
            }

        case .acknowledge(let itemId):
            acknowledgeLeadDispatchItem(itemId)
            return LeadDispatchActionOutcome(
                executed: true,
                statusNotice: "已标记处理"
            )
        }
    }
}
