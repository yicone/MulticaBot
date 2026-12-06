import Foundation

public extension ChatStore {
    // MARK: - Lead & Issue Thread Identification

    /// Returns `true` when `thread` is the single unique 「主调度」 (Lead Dispatch) hub thread.
    ///
    /// Other direct chats belonging to the same Lead agent remain ordinary agent sessions and
    /// do NOT mount the global Lead Dispatch watchtower or inherit workspace-wide badges.
    func isLeadThread(_ thread: ChatThread) -> Bool {
        guard let hubId = primaryLeadThreadId else { return false }
        return thread.id == hubId
    }

    func isLeadThread(_ threadId: String) -> Bool {
        guard let hubId = primaryLeadThreadId else { return false }
        return threadId == hubId
    }

    /// Returns `true` for any Issue thread. Issue threads are strictly protected from message filtering.
    func isIssueThread(_ threadId: String) -> Bool {
        if threadId.hasPrefix(ChatThread.issueIDPrefix) {
            return true
        }
        return threads.first(where: { $0.id == threadId })?.kind == .issue
    }

    /// Only the single unique 「主调度」 (Lead Dispatch) hub session supports non-destructive
    /// message-level filtering. Issue threads ALWAYS return `false` so context is never truncated.
    func canFilterMessages(in threadId: String) -> Bool {
        guard !isIssueThread(threadId) else { return false }
        return isLeadThread(threadId)
    }

    /// The single unique 「主调度」 hub thread, preferring `designatedLeadHubThreadId` if explicitly
    /// configured, then pinned Lead Agent direct chats, then the most recently active Lead chat.
    /// Returns `nil` when the workspace has no explicit Lead Agent.
    var primaryLeadThread: ChatThread? {
        let explicitLeads = threads.leadThreads(resolvingAgent: { self.lookupAgent(byId: $0) })
        if let designatedId = designatedLeadHubThreadId,
           let designated = explicitLeads.first(where: { $0.id == designatedId }) {
            return designated
        }
        return explicitLeads.first
    }

    var primaryLeadThreadId: String? {
        primaryLeadThread?.id
    }

    // MARK: - Local Deterministic Message Classification & Non-Destructive Filtering

    func classifyMessage(_ item: ChatMessageItem, in threadId: String) -> MessageSignalClassification {
        let thread = threads.first(where: { $0.id == threadId })
        return MessageSignalClassifier.classify(item, in: thread)
    }

    /// Non-destructive view over `messages(for: threadId)`.
    ///
    /// **Hard invariant**: For any Issue thread (`isIssueThread(threadId) == true`), this ALWAYS
    /// returns 100% of raw messages with zero filtering, regardless of any toggle state.
    func displayedMessages(for threadId: String) -> [ChatMessageItem] {
        let raw = messages(for: threadId)
        guard canFilterMessages(in: threadId) else {
            return raw
        }

        let decisionsOnly = isLeadSessionDecisionsOnly
        let categoryFilter = selectedLeadSignalCategory
        guard decisionsOnly || categoryFilter != nil else {
            return raw
        }

        return raw.filter { item in
            let classification = classifyMessage(item, in: threadId)
            if decisionsOnly && !classification.requiresDecision {
                return false
            }
            if let categoryFilter, !classification.matches(categoryFilter) {
                return false
            }
            return true
        }
    }

    /// Number of raw messages currently hidden by active Lead Dispatch filters (always `0` for Issue threads).
    func hiddenMessageCount(in threadId: String) -> Int {
        max(0, messages(for: threadId).count - displayedMessages(for: threadId).count)
    }

    func resetLeadSessionFilters() {
        isLeadSessionDecisionsOnly = false
        selectedLeadSignalCategory = nil
    }

    // MARK: - Lead Dispatch Watchtower Synthesis (Revision-Cached)

    internal func leadDispatchSnapshot() -> LeadDispatchSnapshot {
        // Touch observed inputs so SwiftUI's `@Observable` tracking registers dependencies
        // even when the cached snapshot is returned in O(1).
        let _ = (
            threads.count,
            messagesByThread.count,
            acknowledgedLeadItemIds.count,
            designatedLeadHubThreadId
        )

        if let cached = cachedLeadDispatchSnapshot, cached.revision == leadDispatchDataRevision {
            return cached
        }

        let resolvedPrimaryLeadId = primaryLeadThreadId
        let items = LeadDispatchSynthesizer.synthesize(
            threads: threads,
            messagesByThread: messagesByThread,
            acknowledgedItemIds: acknowledgedLeadItemIds,
            primaryLeadThreadId: resolvedPrimaryLeadId,
            resolvingAgent: { self.lookupAgent(byId: $0) }
        )

        var pendingItems: [LeadDispatchItem] = []
        var pendingSourceThreadIds = Set<String>()
        var primarySignalByThreadId: [String: MessageSignalCategory] = [:]
        var leadPrimarySignal: MessageSignalCategory?
        var watchtowerMilestoneKeys = Set<String>()
        var leadOnlyPendingCount = 0

        for item in items {
            if item.requiresDecision {
                pendingItems.append(item)
                pendingSourceThreadIds.insert(item.sourceThreadId)
                if item.sourceThreadId == resolvedPrimaryLeadId {
                    leadOnlyPendingCount += 1
                }
            }
            if primarySignalByThreadId[item.sourceThreadId] == nil {
                primarySignalByThreadId[item.sourceThreadId] = item.category
            }
            if item.sourceThreadId == resolvedPrimaryLeadId,
               leadPrimarySignal == nil,
               item.category != .reviewApproval {
                leadPrimarySignal = item.category
            }

            let cleanIssueId = ChatThread.extractResourceId(from: item.issueId ?? item.sourceThreadId)
            switch item.category {
            case .reviewApproval:
                watchtowerMilestoneKeys.insert("\(cleanIssueId)::\(DerivedIssueMilestone.inReview.rawValue)")
            case .blocked, .approvalRequest:
                watchtowerMilestoneKeys.insert("\(cleanIssueId)::\(DerivedIssueMilestone.blocked.rawValue)")
            case .failure:
                watchtowerMilestoneKeys.insert("\(cleanIssueId)::\(DerivedIssueMilestone.failed.rawValue)")
            case .verification, .milestone, .general:
                break
            }
        }

        let snapshot = LeadDispatchSnapshot(
            revision: leadDispatchDataRevision,
            primaryLeadThreadId: resolvedPrimaryLeadId,
            items: items,
            pendingItems: pendingItems,
            pendingSourceThreadIds: pendingSourceThreadIds,
            primarySignalByThreadId: primarySignalByThreadId,
            leadPrimarySignal: leadPrimarySignal,
            watchtowerMilestoneKeys: watchtowerMilestoneKeys,
            leadOnlyPendingDecisionCount: leadOnlyPendingCount
        )
        cachedLeadDispatchSnapshot = snapshot
        leadDispatchSynthesisCount += 1
        return snapshot
    }

    /// Synthesized cross-Issue & Lead advisory items ordered by urgency and recency.
    var leadDispatchItems: [LeadDispatchItem] {
        leadDispatchSnapshot().items
    }

    /// Active watchtower items that currently require a human decision or intervention.
    var pendingLeadDecisionItems: [LeadDispatchItem] {
        leadDispatchSnapshot().pendingItems
    }

    /// Non-destructively filtered watchtower items respecting the Lead Dispatch toggles.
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

    /// Total count of actionable pending decisions across all active threads/issues.
    var pendingDecisionCount: Int {
        leadDispatchSnapshot().pendingItems.count
    }

    /// Count of actionable pending decisions originating directly inside the 「主调度」 hub thread
    /// (excluding cross-Issue items already summarized under the "Issue 任务" section).
    var leadOnlyPendingDecisionCount: Int {
        leadDispatchSnapshot().leadOnlyPendingDecisionCount
    }

    /// Categories currently present in the Lead Dispatch watchtower (or explicitly selected),
    /// counted by each item's primary category so pill counts partition the watchtower cleanly.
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

    /// Only show the category filter pill bar in the watchtower when at least 2 distinct categories
    /// exist (or when a category filter is already active), avoiding duplicate single-category counts.
    var shouldShowLeadCategoryFilterBar: Bool {
        populatedLeadCategories.count > 1 || selectedLeadSignalCategory != nil
    }

    /// Whether `threadId` currently requires a decision (used by the sidebar "待决策" filter).
    ///
    /// Lead threads stay surfaced whenever there is any pending cross-Issue decision in the workspace
    /// so the global watchtower remains reachable under decisions-only filtering.
    func threadRequiresDecision(_ threadId: String) -> Bool {
        if hasPendingReview(in: threadId) || hasOpenBlocker(in: threadId) {
            return true
        }
        let snapshot = leadDispatchSnapshot()
        if snapshot.pendingSourceThreadIds.contains(threadId) {
            return true
        }
        if snapshot.primaryLeadThreadId == threadId && !snapshot.pendingItems.isEmpty {
            return true
        }
        return false
    }

    /// Highest-priority active signal category for a thread row badge in the sidebar.
    ///
    /// The 「主调度」 hub row represents the dispatch chat itself rather than an Issue under review,
    /// so it never mirrors workspace-wide Issue signals (and never displays a `待审查` badge).
    func primarySignalCategory(for threadId: String) -> MessageSignalCategory? {
        let snapshot = leadDispatchSnapshot()
        if snapshot.primaryLeadThreadId == threadId {
            return snapshot.leadPrimarySignal
        }
        return snapshot.primarySignalByThreadId[threadId]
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

    // MARK: - Lead Dispatch Closed-Loop Actions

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

    /// Executes a structured `LeadDispatchAction` from the 「主调度」 watchtower and syncs state immediately.
    @discardableResult
    func executeLeadDispatchAction(
        _ action: LeadDispatchAction,
        inLeadThreadId leadThreadId: String? = nil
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
            guard let targetLeadId = leadThreadId ?? primaryLeadThread?.id ?? selectedThreadId else {
                return LeadDispatchActionOutcome(executed: false)
            }
            if prefillOnly {
                setComposerDraft(prompt, for: targetLeadId)
                return LeadDispatchActionOutcome(
                    executed: true,
                    navigateToThreadId: targetLeadId,
                    focusComposer: true,
                    statusNotice: "已填入主调度草稿，可编辑后发送"
                )
            } else {
                await sendPrompt(prompt, in: targetLeadId)
                return LeadDispatchActionOutcome(
                    executed: lastErrorMessage == nil,
                    navigateToThreadId: targetLeadId,
                    focusComposer: false,
                    statusNotice: lastErrorMessage == nil ? "已发送给主调度跟进" : nil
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
