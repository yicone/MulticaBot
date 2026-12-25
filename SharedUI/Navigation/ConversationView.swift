import SwiftUI
import MulticaCore
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

enum ChatLayoutMetrics {
    #if os(macOS)
    static let rowSpacing: CGFloat = 8
    #else
    static let rowSpacing: CGFloat = 12
    #endif
    static let horizontalPadding: CGFloat = 16
}

/// One thread: status header, dense message flow, and the composer.
///
/// Focuses strictly on this session's own conversation: messages, Webhook trigger dividers,
/// Wakeup status strips, derived task progress cards, and server Follow-up questions
/// (`quick_actions` / 「建议下一步」). Workspace-wide pending decisions live in
/// the workspace-level 「待决策」 panel.
struct ConversationView: View {
    let thread: ChatThread
    let chatStore: ChatStore
    let agentStore: AgentStore
    let router: MainShellRouter

    @Environment(WebhookStore.self) private var webhookStore: WebhookStore?
    @Environment(\.multicaActiveProfile) private var activeProfile
    @Environment(\.renameChatSessionAction) private var renameChatSessionAction
    @Environment(\.presentCopiedLinkToast) private var presentCopiedLinkToast
    @State private var isShowingWebhookSheet = false
    @State private var isRenamingSession = false
    @State private var renameDraft = ""
    @State private var renameErrorMessage: String?
    @State private var isSearchBarPresented = false
    @State private var searchState = ConversationSearchState()
    @State private var searchFocusRequestToken = 0
    @State private var searchScanTask: Task<Void, Never>?
    @State private var searchScanGeneration = 0
    @State private var issueReplyTarget: IssueReplyTarget = .newThread
    @State private var issueReplyTargetPinnedByUser = false
    @State private var scrollRequest: ConversationScrollRequest?
    @State private var scrollRequestCounter = 0
    @State private var outline: ConversationOutline = .empty()
    /// Isolated from this view's body. Reading `activeNodeId` here would rebuild the timeline on every scroll frame.
    @State private var outlineActivity = OutlineScrollActivity()
    @State private var tocItems: [TOCItem] = []
    @State private var tocThreadId: String?
    @State private var tocTurnCount = 0
    #if os(macOS)
    @State private var isOutlineOverlayExpanded = false
    @State private var isOutlinePinnedOpen = false
    @State private var isHoveringOutlineMinimap = false
    @State private var isHoveringOutlineCard = false
    @State private var outlineHoverTask: Task<Void, Never>?
    #else
    @State private var isOutlineSheetPresented = false
    #endif

    private var isRunning: Bool {
        let sessionIsRunning = chatStore.isThreadRunning(thread.id)
        return SessionRunningScope.composerUsesInterjectMode(sessionIsRunning: sessionIsRunning)
    }

    private var isDirectChatSession: Bool {
        chatStore.isDirectChatThread(thread)
    }

    private var mentionCandidates: [MentionSuggestion] {
        var seen = Set<String>()
        let agents = (thread.participants + agentStore.agents).filter { seen.insert($0.id).inserted }
        return agents.map(MentionSuggestion.agent) + MentionSuggestion.placeholderSkills
    }

    private func executeDerivedAction(_ action: LeadDispatchAction) {
        Task {
            let outcome = await chatStore.executeLeadDispatchAction(action, inLeadThreadId: thread.id)
            if let targetThreadId = outcome.navigateToThreadId {
                router.openThread(targetThreadId, in: chatStore, focusComposer: outcome.focusComposer)
            }
        }
    }

    /// Mock mode attaches a labelled stand-in file so the attachment path can be exercised.
    /// Live mode passes nil, which keeps the composer's placeholder notice.
    private var attachmentPicker: (@MainActor (ComposerAttachmentSource) async -> [URL])? {
        guard chatStore.mode == .mock else { return nil }
        return { source in
            [URL(fileURLWithPath: "/mock-attachments/mock-\(source.rawValue).png")]
        }
    }

    var body: some View {
        // Hard invariant: Issue threads and individual Direct Chat sessions always receive
        // 100% unfiltered raw messages. Historical rows are observed separately from the
        // streaming tail so token updates do not rebuild this conversation body.
        let historicalMessages = chatStore.historicalDisplayedMessages(for: thread.id)
        let hasStreamingTail = chatStore.activeStreamingThreadIds.contains(thread.id)
        let timelineCount = historicalMessages.count + (hasStreamingTail ? 1 : 0)
        let derivedCards = chatStore.derivedProgressCards(for: thread.id)
        let linkedDerivedIssues = isDirectChatSession ? chatStore.linkedDerivedIssues(for: thread.id) : []
        let isLoadingMessages = chatStore.isLoadingMessages(for: thread.id)
        let pendingChangeRequest = chatStore.pendingChangeRequest(for: thread.id)
        let matchedMessageIds = Set(searchState.matches.map(\.messageId))
        let outlineSyncToken = computeOutlineSyncToken(messageCount: timelineCount)

        VStack(spacing: 0) {
            conversationStatusHeader(
                isSyncingMessages: isLoadingMessages && timelineCount > 0
            )

            Divider()

            if isSearchBarPresented {
                ConversationSearchBar(
                    counterText: searchState.counterText,
                    hasMatches: !searchState.matches.isEmpty,
                    focusRequestToken: searchFocusRequestToken,
                    resetToken: searchFocusRequestToken,
                    onCommittedQuery: { query in
                        scheduleSearch(query: query)
                    },
                    onPrevious: { navigateSearch(delta: -1) },
                    onNext: { navigateSearch(delta: 1) },
                    onDismiss: dismissSearch
                )
                .transition(.move(edge: .top).combined(with: .opacity))
                Divider()
            }

            if thread.kind != .issue {
                let unanchoredWakeups = chatStore.unanchoredActiveWakeups(in: thread.id)
                if !unanchoredWakeups.isEmpty {
                    UnanchoredWakeupsStrip(
                        wakeups: unanchoredWakeups,
                        isMutating: { chatStore.isMutatingWakeup($0) },
                        onCancel: { wakeupId in
                            Task {
                                await chatStore.cancelChatWakeup(wakeupId, in: thread.id)
                            }
                        }
                    )
                    Divider()
                }
            }

            ZStack(alignment: .topTrailing) {
                if isLoadingMessages && timelineCount == 0 {
                    ConversationLoadingView()
                } else {
                    MessageListView(
                        thread: thread,
                        historicalMessages: historicalMessages,
                        derivedCards: derivedCards,
                        chatStore: chatStore,
                        agentStore: agentStore,
                        router: router,
                        searchQuery: searchState.trimmedQuery,
                        activeSearchMatch: searchState.activeMatch,
                        matchedMessageIds: matchedMessageIds,
                        onReplyToIssueThread: { rootCommentId in
                            issueReplyTarget = .thread(rootCommentId: rootCommentId)
                            issueReplyTargetPinnedByUser = true
                            router.requestComposerFocus(for: thread.id)
                        },
                        scrollRequest: scrollRequest,
                        outline: outline,
                        outlineActivity: outlineActivity,
                        onExecuteDerivedAction: executeDerivedAction
                    )
                }

                #if os(macOS)
                if !outline.isEmpty {
                    // The gutter over the native scroller does not hit-test, so dragging the
                    // scrollbar is never stolen by the minimap's trailing whitespace.
                    ZStack(alignment: .trailing) {
                        Color.clear
                            .allowsHitTesting(false)
                        HStack(spacing: 0) {
                            ConversationOutlineMinimapBar(
                                outline: outline,
                                activity: outlineActivity,
                                isOverlayExpanded: isOutlineOverlayExpanded,
                        onToggleOverlay: {
                            outlineHoverTask?.cancel()
                            withAnimation(.snappy(duration: 0.2)) {
                                if isOutlineOverlayExpanded && isOutlinePinnedOpen {
                                    isOutlinePinnedOpen = false
                                    isOutlineOverlayExpanded = false
                                } else {
                                    isOutlinePinnedOpen = true
                                    isOutlineOverlayExpanded = true
                                }
                            }
                        },
                        onHoverChanged: { hovering in
                            isHoveringOutlineMinimap = hovering
                            updateOutlineHoverState()
                        },
                                onSelectNode: { messageId in
                                    jumpToOutlineNode(messageId)
                                }
                            )
                            .padding(.vertical, 12)
                            Color.clear
                                .frame(width: ConversationOutlineHoverPolicy.minimapTrailingPadding)
                                .frame(maxHeight: .infinity)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    .zIndex(20)

                    if isOutlineOverlayExpanded {
                        ConversationOutlineFloatingCard(
                            outline: outline,
                            items: tocItems,
                            outlineActivity: outlineActivity,
                            onSelectNode: { messageId in
                                jumpToOutlineNode(messageId)
                                outlineHoverTask?.cancel()
                                withAnimation(.snappy(duration: 0.18)) {
                                    isOutlinePinnedOpen = false
                                    isOutlineOverlayExpanded = false
                                }
                            },
                            onCollapse: {
                                outlineHoverTask?.cancel()
                                withAnimation(.snappy(duration: 0.2)) {
                                    isOutlinePinnedOpen = false
                                    isOutlineOverlayExpanded = false
                                }
                            }
                        )
                        .onHover { hovering in
                            isHoveringOutlineCard = hovering
                            updateOutlineHoverState()
                        }
                        .padding(.top, 10)
                        .padding(.trailing, ConversationOutlineHoverPolicy.floatingCardTrailingPadding)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                        .zIndex(30)
                    }

                    OutlineOutsideClickCatcher(
                        isActive: isOutlineOverlayExpanded,
                        isHoveringMinimap: isHoveringOutlineMinimap,
                        isHoveringCard: isHoveringOutlineCard,
                        onDismiss: {
                            outlineHoverTask?.cancel()
                            withAnimation(.snappy(duration: 0.18)) {
                                isOutlinePinnedOpen = false
                                isOutlineOverlayExpanded = false
                            }
                        }
                    )
                }
                #endif
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            #if os(macOS)
            bottomComposerDock(
                pendingChangeRequest: pendingChangeRequest,
                linkedDerivedIssues: linkedDerivedIssues
            )
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(iOS)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomComposerDock(
                pendingChangeRequest: pendingChangeRequest,
                linkedDerivedIssues: linkedDerivedIssues
            )
            .background(Color(.systemBackground))
        }
        #endif
        .navigationTitle(thread.title)
        .modifier(ConversationSessionUXModifier(
            threadId: thread.id,
            chatStore: chatStore,
            router: router,
            isRenamingSession: $isRenamingSession,
            renameDraft: $renameDraft,
            renameErrorMessage: $renameErrorMessage,
            onSubmitRename: { self.submitRename() }
        ))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $isShowingWebhookSheet) {
            if let webhookStore {
                NavigationStack {
                    SessionWebhookConfigView(thread: thread, webhookStore: webhookStore)
                        .navigationTitle("Webhook 触发器")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") {
                                    isShowingWebhookSheet = false
                                }
                            }
                        }
                }
            }
        }
        .sheet(isPresented: $isOutlineSheetPresented) {
            NavigationStack {
                ConversationOutlineTreeView(
                    outline: outline,
                    items: tocItems,
                    showsHeaderTitle: false,
                    onSelectNode: { messageId in
                        isOutlineSheetPresented = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(180))
                            jumpToOutlineNode(messageId)
                        }
                    }
                )
                .navigationTitle(outline.sessionTitle.isEmpty ? "会话目录" : outline.sessionTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") {
                            isOutlineSheetPresented = false
                        }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        #endif
        .task(id: thread.id) {
            // Selection paints before history hydration so a pin click does not wait on disk or JSON.
            let started = DesktopPerfLog.begin("session-switch")
            chatStore.selectThread(thread.id)
            issueReplyTargetPinnedByUser = false
            issueReplyTarget = .newThread
            DesktopPerfLog.end("session-switch", started)
            await Task.yield()
            await chatStore.loadMessages(for: thread.id)
            refreshIssueReplyTarget(from: chatStore.displayedMessages(for: thread.id))
        }
        .onAppear {
            rebuildOutline(from: chatStore.displayedMessages(for: thread.id))
        }
        .onChange(of: outlineSyncToken) { _, _ in
            let latestMessages = chatStore.displayedMessages(for: thread.id)
            rebuildOutline(from: latestMessages)
            if isSearchBarPresented && searchState.hasActiveQuery {
                scheduleSearch(query: searchState.query, immediate: true)
            }
            refreshIssueReplyTarget(from: latestMessages)
        }
        .onChange(of: router.modalDismissalRequestCount) { _, _ in
            isShowingWebhookSheet = false
            #if os(iOS)
            isOutlineSheetPresented = false
            #endif
        }
        .onChange(of: router.conversationSearchRequestCount) { _, _ in
            openSearch()
        }
        #if os(macOS)
        .onExitCommand {
            if isSearchBarPresented {
                dismissSearch()
            }
        }
        #endif
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    if isSearchBarPresented {
                        searchFocusRequestToken += 1
                    } else {
                        openSearch()
                    }
                } label: {
                    Label("搜索消息", systemImage: "magnifyingglass")
                }
                #if os(macOS)
                .help("在当前会话中搜索 (⌘F)")
                #endif

                Button {
                    #if os(macOS)
                    withAnimation(.snappy(duration: 0.2)) {
                        isOutlineOverlayExpanded.toggle()
                    }
                    #else
                    isOutlineSheetPresented = true
                    #endif
                } label: {
                    Label("会话目录", systemImage: "list.bullet.indent")
                }
                .disabled(outline.isEmpty)
                #if os(macOS)
                .help(isOutlineOverlayExpanded ? "收起会话目录" : "展开会话目录")
                #endif

                if chatStore.mode == .mock {
                    Button {
                        Task {
                            await chatStore.runDemoSimulation(in: thread.id)
                        }
                    } label: {
                        Label("模拟运行", systemImage: "play.circle")
                    }
                    #if os(macOS)
                    .help("Mock：模拟一次完整的 Agent 运行")
                    #endif
                }

                #if os(iOS)
                Menu {
                    Button {
                        copyThreadLink()
                    } label: {
                        Label("复制链接", systemImage: "link")
                    }
                    if thread.kind == .directChat {
                        Button {
                            beginRename()
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                    }
                } label: {
                    Label("更多", systemImage: "ellipsis.circle")
                }
                #endif
            }
        }
    }

    private func conversationStatusHeader(isSyncingMessages: Bool) -> some View {
        let renameHandler: (() -> Void)? = thread.kind == .directChat ? { self.beginRename() } : nil
        return ConversationStatusHeader(
            thread: thread,
            agentStore: agentStore,
            webhookStore: webhookStore,
            isRunning: isRunning,
            hasPendingReview: chatStore.hasPendingReview(in: thread.id)
                || (thread.kind == .issue && chatStore.hasOpenBlocker(in: thread.id)),
            isSyncingMessages: isSyncingMessages,
            isShowingWebhookSheet: $isShowingWebhookSheet,
            onCopyLink: { self.copyThreadLink() },
            onRename: renameHandler
        )
    }

    private func copyThreadLink() {
        guard let url = MulticaWebLinkCopy.webURLString(for: thread, profile: activeProfile) else { return }
        SystemPasteboardCopy.copy(url)
        presentCopiedLinkToast?()
    }

    private func beginRename() {
        renameDraft = thread.title
        isRenamingSession = true
    }

    private func submitRename() {
        guard ChatSessionRenamePolicy.normalizedTitle(renameDraft) != nil else {
            renameErrorMessage = "标题不能为空"
            return
        }
        let draft = renameDraft
        Task {
            let ok: Bool
            if let renameChatSessionAction {
                ok = await renameChatSessionAction(thread.id, draft)
            } else {
                ok = await chatStore.renameChatSession(title: draft, for: thread.id)
            }
            if !ok {
                renameErrorMessage = chatStore.lastErrorMessage ?? "重命名失败"
            }
        }
    }

    #if os(macOS)
    private func updateOutlineHoverState() {
        outlineHoverTask?.cancel()
        let shouldStayOpen = ConversationOutlineHoverPolicy.shouldRemainExpanded(
            isHoveringMinimap: isHoveringOutlineMinimap,
            isHoveringCard: isHoveringOutlineCard,
            isPinnedOpen: isOutlinePinnedOpen
        )
        if shouldStayOpen {
            guard !isOutlineOverlayExpanded else { return }
            outlineHoverTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(ConversationOutlineHoverPolicy.openDelayMilliseconds))
                guard !Task.isCancelled else { return }
                if ConversationOutlineHoverPolicy.shouldRemainExpanded(
                    isHoveringMinimap: isHoveringOutlineMinimap,
                    isHoveringCard: isHoveringOutlineCard,
                    isPinnedOpen: isOutlinePinnedOpen
                ) {
                    withAnimation(.snappy(duration: 0.2)) {
                        isOutlineOverlayExpanded = true
                    }
                }
            }
        } else {
            guard isOutlineOverlayExpanded else { return }
            outlineHoverTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(ConversationOutlineHoverPolicy.closeGraceMilliseconds))
                guard !Task.isCancelled else { return }
                if !ConversationOutlineHoverPolicy.shouldRemainExpanded(
                    isHoveringMinimap: isHoveringOutlineMinimap,
                    isHoveringCard: isHoveringOutlineCard,
                    isPinnedOpen: isOutlinePinnedOpen
                ) {
                    withAnimation(.snappy(duration: 0.18)) {
                        isOutlineOverlayExpanded = false
                    }
                }
            }
        }
    }
    #endif

    private func computeOutlineSyncToken(messageCount: Int) -> Int {
        var hasher = Hasher()
        hasher.combine(thread.id)
        hasher.combine(thread.title)
        hasher.combine(messageCount)
        hasher.combine(chatStore.threadRevision(for: thread.id))
        return hasher.finalize()
    }

    private func rebuildOutline(from messages: [ChatMessageItem]) {
        let token = computeOutlineSyncToken(messageCount: messages.count)
        let cacheKey = "\(thread.id):\(token)"
        let extracted = MessageRenderCache.shared.conversationOutline(forKey: cacheKey) {
            ConversationOutlineExtractor.extract(
                sessionTitle: thread.title,
                messages: messages,
                thread: thread,
                resolveAgent: { agentStore.agent(withId: $0) }
            )
        }
        outline = extracted
        if TOCPopoverIsolation.shouldRefresh(
            previousThreadId: tocThreadId,
            threadId: thread.id,
            previousTurnCount: tocTurnCount,
            turnCount: extracted.totalNodeCount
        ) {
            tocItems = MessageRenderCache.shared.tocItems(forKey: cacheKey, outline: extracted)
            tocThreadId = thread.id
            tocTurnCount = extracted.totalNodeCount
        }
        if let current = outlineActivity.activeNodeId, extracted.contains(nodeId: current) {
            return
        }
        outlineActivity.commit(extracted.ticks.last?.messageId)
    }

    private func openSearch() {
        withAnimation(.snappy(duration: 0.18)) {
            isSearchBarPresented = true
        }
        searchFocusRequestToken += 1
    }

    private func dismissSearch() {
        withAnimation(.snappy(duration: 0.18)) {
            isSearchBarPresented = false
        }
        searchScanTask?.cancel()
        searchState.clear()
    }

    private func scheduleSearch(query: String, immediate: Bool = false) {
        searchScanTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            searchState.clear()
            return
        }
        let threadId = thread.id
        searchScanGeneration += 1
        let generation = searchScanGeneration
        searchScanTask = Task { @MainActor in
            // The search field already debounces committed text by 200ms.
            _ = immediate
            guard !Task.isCancelled, generation == searchScanGeneration else { return }
            let latestMessages = chatStore.displayedMessages(for: threadId)
            let scanned = await Task.detached(priority: .userInitiated) {
                var state = ConversationSearchState()
                _ = state.update(query: query, in: latestMessages)
                return state
            }.value
            guard !Task.isCancelled, generation == searchScanGeneration else { return }
            searchState = scanned
            if let active = searchState.activeMatch {
                requestScroll(to: active.messageId, anchor: .center)
                revealActiveSearchMatch(active)
            }
        }
    }

    private func revealActiveSearchMatch(_ match: ConversationSearchMatch) {
        #if os(macOS)
        let query = searchState.trimmedQuery
        Task { @MainActor in
            for _ in 0..<6 {
                await Task.yield()
                if SearchMatchTextRegistry.shared.reveal(
                    messageId: match.messageId.uuidString,
                    occurrenceIndex: match.occurrenceIndexInMessage,
                    query: query
                ) {
                    return
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
        #endif
    }

    private func refreshIssueReplyTarget(from messages: [ChatMessageItem]) {
        guard thread.kind == .issue else { return }
        let threads = IssueCommentThreads.threads(in: messages)
        if case .thread(let root) = issueReplyTarget,
           !threads.contains(where: { $0.rootCommentId == root }) {
            issueReplyTargetPinnedByUser = false
        }
        guard !issueReplyTargetPinnedByUser else { return }
        issueReplyTarget = IssueCommentThreads.defaultReplyTarget(in: messages)
    }

    private func navigateSearch(delta: Int) {
        let target: ConversationSearchMatch? = delta >= 0
            ? searchState.nextMatch()
            : searchState.previousMatch()
        if let target {
            requestScroll(to: target.messageId, anchor: .center)
            revealActiveSearchMatch(target)
        }
    }

    private func jumpToOutlineNode(_ messageId: UUID) {
        outlineActivity.suppressUntil = Date().addingTimeInterval(0.45)
        outlineActivity.commit(messageId)
        requestScroll(to: messageId, anchor: .top)
    }

    private func requestScroll(to messageId: UUID, anchor: UnitPoint) {
        scrollRequestCounter &+= 1
        scrollRequest = ConversationScrollRequest(
            messageId: messageId,
            anchor: anchor,
            token: scrollRequestCounter
        )
    }

    @ViewBuilder
    private func bottomComposerDock(
        pendingChangeRequest: PendingChangeRequest?,
        linkedDerivedIssues: [DerivedIssueLink]
    ) -> some View {
        VStack(spacing: 0) {
            if let errorMessage = chatStore.lastErrorMessage {
                ConversationErrorBanner(message: errorMessage) {
                    chatStore.clearError()
                }
            }

            if let pendingChangeRequest {
                RequestChangesDraftBanner(request: pendingChangeRequest) {
                    chatStore.cancelRequestChanges(in: thread.id, clearDraft: true)
                }
            }

            if isDirectChatSession && !linkedDerivedIssues.isEmpty && pendingChangeRequest == nil {
                LinkedDerivedIssuesBar(
                    linkedIssues: linkedDerivedIssues,
                    onJumpToIssue: { issueThreadId in
                        router.openThread(issueThreadId, in: chatStore)
                    }
                )
            }

            if thread.kind == .issue, pendingChangeRequest == nil {
                IssueReplyTargetBanner(
                    target: issueReplyTarget,
                    threads: IssueCommentThreads.threads(in: chatStore.displayedMessages(for: thread.id)),
                    onSelect: { target in
                        issueReplyTarget = target
                        issueReplyTargetPinnedByUser = true
                    }
                )
            }

            Divider()

            OmniComposerView(
                text: Binding(
                    get: { chatStore.composerDraft(for: thread.id) },
                    set: { chatStore.setComposerDraft($0, for: thread.id) }
                ),
                isAgentRunning: isRunning,
                isChangeRequestMode: pendingChangeRequest != nil,
                customPlaceholder: pendingChangeRequest != nil
                    ? "输入具体修改意见，发送后将提交 Request Changes 并将 Issue 退回 In Progress..."
                    : nil,
                agentName: thread.title,
                mentionCandidates: mentionCandidates,
                focusRequested: router.composerFocusBinding(for: thread.id),
                showProjectContext: thread.kind != .issue,
                selectedProject: chatStore.project(for: thread),
                availableProjects: chatStore.projects,
                isUpdatingProject: chatStore.updatingProjectThreadIds.contains(thread.id),
                onSelectProject: { projectId in
                    Task {
                        await chatStore.updateThreadProject(projectId, for: thread.id)
                    }
                },
                attachmentPicker: attachmentPicker
            ) { attachments in
                let draft = chatStore.composerDraft(for: thread.id)
                Task {
                    if chatStore.pendingChangeRequest(for: thread.id) != nil {
                        _ = await chatStore.submitPendingChangeRequest(
                            feedback: draft,
                            attachments: attachments,
                            in: thread.id
                        )
                    } else {
                        // `sendPrompt` steers the active run when the thread is running.
                        let parentId = thread.kind == .issue
                            ? IssueCommentThreads.parentCommentId(for: issueReplyTarget)
                            : nil
                        await chatStore.sendPrompt(
                            draft,
                            attachments: attachments,
                            in: thread.id,
                            parentCommentId: parentId
                        )
                    }
                }
            }
        }
    }
}

private struct ConversationSessionUXModifier: ViewModifier {
    let threadId: String
    let chatStore: ChatStore
    let router: MainShellRouter
    @Binding var isRenamingSession: Bool
    @Binding var renameDraft: String
    @Binding var renameErrorMessage: String?
    let onSubmitRename: () -> Void

    func body(content: Content) -> some View {
        content
            .environment(\.quoteComposerText) { source in
                chatStore.insertMarkdownQuote(source, for: threadId)
                router.requestComposerFocus(for: threadId)
            }
            .alert("重命名会话", isPresented: $isRenamingSession) {
                TextField("会话标题", text: $renameDraft)
                Button("取消", role: .cancel) {}
                Button("确认") {
                    onSubmitRename()
                }
            } message: {
                Text("输入新的会话标题")
            }
            .alert(
                "重命名失败",
                isPresented: Binding(
                    get: { renameErrorMessage != nil },
                    set: { if !$0 { renameErrorMessage = nil } }
                )
            ) {
                Button("好", role: .cancel) { renameErrorMessage = nil }
            } message: {
                Text(renameErrorMessage ?? "")
            }
    }
}

// MARK: - Header

private struct ConversationStatusHeader: View {
    let thread: ChatThread
    let agentStore: AgentStore
    let webhookStore: WebhookStore?
    let isRunning: Bool
    let hasPendingReview: Bool
    let isSyncingMessages: Bool
    @Binding var isShowingWebhookSheet: Bool
    var onCopyLink: (() -> Void)? = nil
    var onRename: (() -> Void)? = nil

    @Environment(\.multicaOpenAction) private var openInMultica

    private var primaryAgent: AgentContact? {
        guard let participant = thread.primaryAgent else { return nil }
        return agentStore.agent(withId: participant.id) ?? participant
    }

    private var status: AgentStatus {
        SessionRunningScope.headerStatus(
            sessionIsRunning: isRunning,
            hasPendingReview: hasPendingReview,
            isGroup: thread.isGroup,
            agentStatus: primaryAgent?.status,
            agentIsUnresolved: primaryAgent?.isUnresolvedPlaceholder ?? false,
            isLoadingAgent: agentStore.isLoading,
            missingAgentIsIdle: thread.kind == .issue
        )
    }

    private var detail: String {
        if thread.isGroup {
            return thread.participants.map(\.name).joined(separator: "、")
        }
        guard let agent = primaryAgent else { return "" }
        let model = agent.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !model.isEmpty && model != "Multica Agent" {
            return "\(agent.name) · \(model)"
        }
        return "\(agent.name) · \(agent.role)"
    }

    private var multicaTarget: MulticaLinkTarget {
        MulticaAppLinkBuilder.target(for: thread)
    }

    private var isDirectChat: Bool {
        !thread.isGroup && thread.kind != .issue
    }

    private var isWebhookEnabled: Bool {
        webhookStore?.isSessionEnabled(thread) == true
    }

    var body: some View {
        HStack(spacing: 8) {
            if thread.isGroup {
                AgentAvatarView(
                    symbol: "person.3.fill",
                    size: 22,
                    tint: .purple
                )
            } else if let agent = primaryAgent {
                AgentAvatarView(
                    agent: agent,
                    fallbackSymbol: thread.kind == .issue ? "doc.text.magnifyingglass" : "sparkles",
                    showStatus: false,
                    size: 22,
                    tint: thread.kind == .issue ? .orange : .accentColor,
                    enableHoverCard: true
                )
            }

            Circle()
                .fill(status.tint)
                .frame(width: 7, height: 7)

            Text(status.localizedLabel)
                .fontWeight(.medium)
                .foregroundStyle(status.tint)
                .fixedSize(horizontal: true, vertical: false)

            Text(detail)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .contextMenu {
                    if let onRename {
                        Button("重命名", action: onRename)
                    }
                    Button("复制链接") { onCopyLink?() }
                }

            Spacer(minLength: 8)

            if isSyncingMessages {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("同步中")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.06), in: Capsule())
                .transition(.opacity)
            }

            if isDirectChat, let webhookStore {
                webhookTriggerButton(webhookStore: webhookStore)
            }

            if let issueId = thread.issueIdentifier ?? thread.activeIssueId {
                Button {
                    openInMultica(.issue(identifierOrId: issueId))
                } label: {
                    Label(issueId, systemImage: "number")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("在 Multica 中打开 \(issueId)")
            }

            #if os(macOS)
            Menu {
                Button {
                    openInMultica(multicaTarget)
                } label: {
                    Label("在 Multica 应用中打开", systemImage: "app.badge")
                }

                Button {
                    openInMultica(multicaTarget, preferWeb: true)
                } label: {
                    Label("在浏览器中打开网页版", systemImage: "safari")
                }

                Divider()

                Button {
                    onCopyLink?()
                } label: {
                    Label("复制链接", systemImage: "link")
                }

                if let onRename {
                    Button {
                        onRename()
                    } label: {
                        Label("重命名", systemImage: "pencil")
                    }
                }
            } label: {
                Label("Multica", systemImage: "arrow.up.forward.app")
                    .font(.caption)
            } primaryAction: {
                openInMultica(multicaTarget)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(openInMultica.isDesktopAppInstalled ? "在 Multica 桌面端中打开" : "打开 Multica（未安装桌面端将提示网页版）")
            #else
            Button {
                openInMultica(multicaTarget)
            } label: {
                Label("Multica", systemImage: "arrow.up.forward.app")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .fixedSize()
            #endif
        }
        .font(.caption)
        .padding(.horizontal, ChatLayoutMetrics.horizontalPadding)
        .padding(.vertical, 6)
        .contextMenu {
            if let onRename {
                Button("重命名", action: onRename)
            }
            Button("复制链接") { onCopyLink?() }
        }
        #if os(iOS)
        .contentShape(Rectangle())
        .onTapGesture {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        #endif
    }

    @ViewBuilder
    private func webhookTriggerButton(webhookStore: WebhookStore) -> some View {
        let isListenerReady = !webhookStore.isLocalServerSupported || webhookStore.serverStatus.isRunning
        let activeTint: Color = isListenerReady ? .green : .orange
        let helpText: String = {
            if !isWebhookEnabled {
                return "配置此会话的专属 HTTP Webhook 触发器（当前未启用）"
            }
            if webhookStore.isLocalServerSupported {
                return "此会话 Webhook 已启用 · 本机接收器\(webhookStore.serverStatus.localizedLabel)"
            }
            return "此会话 Webhook 已启用"
        }()

        let button = Button {
            _ = webhookStore.ensureConfig(for: thread)
            isShowingWebhookSheet.toggle()
        } label: {
            HStack(spacing: 5) {
                if isWebhookEnabled {
                    Circle()
                        .fill(activeTint)
                        .frame(width: 7, height: 7)
                }
                Image(systemName: isWebhookEnabled ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle")
                    .foregroundStyle(isWebhookEnabled ? activeTint : Color.primary.opacity(0.75))
                #if os(iOS)
                Text("Webhook")
                    .fontWeight(isWebhookEnabled ? .semibold : .regular)
                    .foregroundStyle(isWebhookEnabled ? Color.primary : Color.primary.opacity(0.78))
                #else
                Text("Webhook 触发器")
                    .fontWeight(isWebhookEnabled ? .semibold : .regular)
                    .foregroundStyle(isWebhookEnabled ? Color.primary : Color.primary.opacity(0.78))
                #endif
            }
            .font(.caption)
            .padding(.horizontal, 8)
            #if os(iOS)
            .padding(.vertical, 6)
            .frame(minHeight: 32)
            #else
            .padding(.vertical, 3.5)
            #endif
            .background(
                isWebhookEnabled ? activeTint.opacity(0.13) : Color.primary.opacity(0.06),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isWebhookEnabled ? activeTint.opacity(0.42) : Color.primary.opacity(0.14),
                        lineWidth: 0.75
                    )
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(helpText)

        #if os(macOS)
        button
            .popover(isPresented: $isShowingWebhookSheet, arrowEdge: .bottom) {
                SessionWebhookConfigView(thread: thread, webhookStore: webhookStore)
                    .frame(width: 440, height: 530)
            }
        #else
        button
        #endif
    }
}

private struct ConversationLoadingView: View {
    var body: some View {
        VStack(spacing: 16) {
            Spacer()

            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(.regular)
                Text("正在加载对话记录…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Spacer(minLength: 80)
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.accentColor.opacity(0.14))
                        .frame(width: 190, height: 34)
                }
                HStack(alignment: .top, spacing: 8) {
                    Circle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: 24, height: 24)
                    VStack(alignment: .leading, spacing: 6) {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.primary.opacity(0.08))
                            .frame(width: 240, height: 12)
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.primary.opacity(0.06))
                            .frame(width: 180, height: 12)
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, 36)
            .redacted(reason: .placeholder)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct RequestChangesDraftBanner: View {
    let request: PendingChangeRequest
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 1) {
                Text("正在提交 Request Changes 意见")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(request.title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button("取消", action: onCancel)
                .buttonStyle(.bordered)
                .controlSize(.mini)
        }
        .padding(.horizontal, ChatLayoutMetrics.horizontalPadding)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.09))
    }
}

private struct ConversationErrorBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        #if os(iOS)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                        #else
                        .padding(4)
                        #endif
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭错误提示")
            }
            .padding(.horizontal, ChatLayoutMetrics.horizontalPadding)
            .padding(.vertical, 8)
            .background(Color.red.opacity(0.08))
            #if os(iOS)
            .background(Color(.secondarySystemGroupedBackground))
            #else
            .background(.bar)
            #endif
        }
    }
}

// MARK: - Message flow

/// The scrolling message flow, pinned to its end while the reader is there.
///
/// The rows sit in a plain `VStack`, not a `LazyVStack`. With a lazy stack the app could
/// hang for good when the keyboard came up over a thread that was still streaming: inside
/// one frame update SwiftUI kept placing the stack's rows again and re-running their
/// appearance phases, and never returned to the run loop. That loop is in the lazy
/// stack's own machinery, which places rows from size estimates around a bottom-anchored
/// offset. A stack whose rows are all built and measured has none of it.
/// `MessageWindow` bounds how many rows there are.
private enum ConversationTimelineEntry: Identifiable {
    case message(ChatMessageItem)
    case derivedProgress(DerivedIssueProgressCard)

    var id: String {
        switch self {
        case .message(let item): return "msg:\(item.id.uuidString)"
        case .derivedProgress(let card): return "derived:\(card.id)"
        }
    }

    var createdAt: Date {
        switch self {
        case .message(let item): return item.createdAt
        case .derivedProgress(let card): return card.createdAt
        }
    }
}

private struct ConversationScrollRequest: Equatable {
    let messageId: UUID
    let anchor: UnitPoint
    let token: Int
}

private struct MessageListView: View {
    let thread: ChatThread
    let historicalMessages: [ChatMessageItem]
    let derivedCards: [DerivedIssueProgressCard]
    let chatStore: ChatStore
    let agentStore: AgentStore
    let router: MainShellRouter
    let searchQuery: String
    let activeSearchMatch: ConversationSearchMatch?
    let matchedMessageIds: Set<UUID>
    var onReplyToIssueThread: @MainActor @Sendable (String) -> Void = { _ in }
    let scrollRequest: ConversationScrollRequest?
    let outline: ConversationOutline
    let outlineActivity: OutlineScrollActivity
    let onExecuteDerivedAction: (LeadDispatchAction) -> Void

    private static let bottomAnchor = "conversation-bottom"

    /// Whether the reader is at the end of the thread, and the viewport's last height.
    /// Only read from the callbacks below, so writing it never invalidates the body.
    @State private var follow = BottomFollowState()
    @State private var scrollThrottle = StreamScrollThrottleState()
    /// Isolated from this view's body so threshold flips never rebuild the timeline.
    @State private var jumpButton = ScrollToBottomButtonState()
    @State private var scrollUpdateThrottle = TimelineScrollThrottleState()
    #if os(iOS)
    @State private var window = MessageWindow(minimumCount: 30, stepSize: 40)
    #else
    @State private var window = ConversationRenderBudget.makeDesktopWindow()
    @State private var hoveredOptionMessageId: UUID?
    #endif

    private var visibleMessages: ArraySlice<ChatMessageItem> {
        historicalMessages[window.visibleRange(of: historicalMessages.count)]
    }

    private var issueThreadsByMessageId: [UUID: IssueCommentThread] {
        guard thread.kind == .issue else { return [:] }
        var map: [UUID: IssueCommentThread] = [:]
        for commentThread in IssueCommentThreads.threads(in: historicalMessages) {
            for id in commentThread.messageIds {
                map[id] = commentThread
            }
        }
        return map
    }

    private var timelineEntries: [ConversationTimelineEntry] {
        guard !derivedCards.isEmpty else {
            return visibleMessages.map { .message($0) }
        }
        var combined: [(order: Int, entry: ConversationTimelineEntry)] = []
        var order = 0
        for item in visibleMessages {
            combined.append((order, .message(item)))
            order += 1
        }
        for card in derivedCards {
            combined.append((order, .derivedProgress(card)))
            order += 1
        }
        return combined
            .sorted { lhs, rhs in
                if lhs.entry.createdAt != rhs.entry.createdAt {
                    return lhs.entry.createdAt < rhs.entry.createdAt
                }
                return lhs.order < rhs.order
            }
            .map(\.entry)
    }

    // Thinking state is read by `ThinkingIndicatorHost` so this list body does not
    // subscribe to per-token `messagesByThread` updates.

    /// Changes when a message, derived progress card, or thinking indicator is appended/mutated.
    /// Uses lightweight metadata instead of hashing the full Markdown/log payload of `messages.last`.
    private var scrollToken: Int {
        var hasher = Hasher()
        hasher.combine(historicalMessages.count)
        if let last = historicalMessages.last {
            hasher.combine(last.id)
            switch last.content {
            case .userPrompt(let text, let attachments):
                hasher.combine(0)
                hasher.combine(text.utf8.count)
                hasher.combine(attachments.count)
            case .agentText(let markdown, let isStreaming):
                hasher.combine(1)
                hasher.combine(markdown.utf8.count)
                hasher.combine(isStreaming)
            case .liveRunStatus(let runId, let step, let elapsed, let logs, let completed):
                hasher.combine(2)
                hasher.combine(runId)
                hasher.combine(step)
                hasher.combine(elapsed)
                hasher.combine(logs.count)
                hasher.combine(completed)
            case .reviewGate(let issueId, _, _, _, _, _, let status):
                hasher.combine(3)
                hasher.combine(issueId)
                hasher.combine(status)
            case .blockerQuestion(let issueId, _, _, let selected):
                hasher.combine(4)
                hasher.combine(issueId)
                hasher.combine(selected)
            case .wakeupDivider(let wakeupId, let title):
                hasher.combine(5)
                hasher.combine(wakeupId)
                hasher.combine(title)
            }
        }
        hasher.combine(derivedCards.count)
        hasher.combine(derivedCards.last?.id)
        hasher.combine(chatStore.pendingReplyStartedAtByThread[thread.id])
        return hasher.finalize()
    }

    private var lastMessageIsOwnPrompt: Bool {
        if case .userPrompt = historicalMessages.last?.content { return true }
        return false
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                let currentVisibleRange = window.visibleRange(of: historicalMessages.count)
                VStack(alignment: .leading, spacing: ChatLayoutMetrics.rowSpacing) {
                    let earlierCount = window.nextPageCount(of: historicalMessages.count)
                    if earlierCount > 0 {
                        EarlierMessagesButton(count: earlierCount) {
                            showEarlier(with: proxy)
                        }
                    }

                    ForEach(timelineEntries) { entry in
                        switch entry {
                        case .message(let item):
                            let rowSearchQuery = matchedMessageIds.contains(item.id) ? searchQuery : ""
                            let rowActiveOccurrence = activeSearchMatch?.messageId == item.id
                                ? activeSearchMatch?.occurrenceIndexInMessage
                                : nil
                            issueThreadChrome(for: item, threadsByMessageId: issueThreadsByMessageId) {
                            #if os(macOS)
                            ChatMessageRow(
                                item: item,
                                thread: thread,
                                chatStore: chatStore,
                                agentStore: agentStore,
                                router: router,
                                searchQuery: rowSearchQuery,
                                activeSearchOccurrenceIndex: rowActiveOccurrence,
                                onOptionPreviewVisibilityChanged: { isVisible in
                                    if isVisible {
                                        hoveredOptionMessageId = item.id
                                    } else if hoveredOptionMessageId == item.id {
                                        hoveredOptionMessageId = nil
                                    }
                                }
                            )
                            .equatable()
                            #else
                            ChatMessageRow(
                                item: item,
                                thread: thread,
                                chatStore: chatStore,
                                agentStore: agentStore,
                                router: router,
                                searchQuery: rowSearchQuery,
                                activeSearchOccurrenceIndex: rowActiveOccurrence
                            )
                            .equatable()
                            #endif
                            }
                            .id(entry.id)
                            #if os(macOS)
                            .zIndex(hoveredOptionMessageId == item.id ? 100 : 0)
                            #endif

                        case .derivedProgress(let card):
                            DerivedIssueProgressCardView(
                                card: card,
                                onExecuteAction: onExecuteDerivedAction
                            )
                            .id(entry.id)
                        }
                    }

                    StreamingTailMessageRow(
                        thread: thread,
                        historicalMessages: historicalMessages,
                        chatStore: chatStore,
                        agentStore: agentStore,
                        router: router,
                        searchQuery: searchQuery,
                        activeSearchMatch: activeSearchMatch,
                        matchedMessageIds: matchedMessageIds,
                        onReplyToIssueThread: onReplyToIssueThread
                    )

                    StreamingTailScrollObserver(
                        thread: thread,
                        chatStore: chatStore,
                        follow: follow,
                        jumpButton: jumpButton,
                        scrollToBottom: { immediate in
                            scrollToBottom(with: proxy, immediate: immediate)
                        }
                    )

                    ThinkingIndicatorHost(
                        thread: thread,
                        chatStore: chatStore,
                        agentStore: agentStore
                    )

                    Color.clear
                        .frame(height: 6)
                        .id(Self.bottomAnchor)
                        .onGeometryChange(for: Bool.self) { sentinel in
                            let space = NamedCoordinateSpace.scrollView(axis: .vertical)
                            guard let viewport = sentinel.bounds(of: space) else { return true }
                            return BottomFollowState.isAtBottom(
                                contentEndOffset: sentinel.frame(in: space).minY,
                                viewportHeight: viewport.height
                            )
                        } action: { isAtBottom in
                            follow.bottomVisibilityChanged(isAtBottom)
                            if isAtBottom {
                                jumpButton.noteReturnedToBottom()
                            }
                        }
                        .onGeometryChange(for: Double.self) { sentinel in
                            let space = NamedCoordinateSpace.scrollView(axis: .vertical)
                            guard let viewport = sentinel.bounds(of: space) else { return 0 }
                            return ScrollToBottomButtonPolicy.distanceFromBottom(
                                contentEndOffset: sentinel.frame(in: space).minY,
                                viewportHeight: viewport.height
                            )
                        } action: { distance in
                            scrollUpdateThrottle.note {
                                jumpButton.noteDistanceFromBottom(distance)
                            }
                        }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                #if os(macOS)
                .padding(.leading, ChatLayoutMetrics.horizontalPadding)
                .padding(.trailing, outline.isEmpty ? ChatLayoutMetrics.horizontalPadding + 14 : 54)
                .padding(.top, 12)
                .padding(.bottom, 16)
                .onGeometryChange(for: UUID?.self) { content in
                    guard !outline.isEmpty else { return nil }
                    let space = NamedCoordinateSpace.scrollView(axis: .vertical)
                    guard let viewport = content.bounds(of: space) else { return nil }
                    let frame = content.frame(in: space)
                    let scrollableHeight = max(0, frame.height - viewport.height)
                    let progress: Double
                    if scrollableHeight <= 1 {
                        progress = 1.0
                    } else {
                        progress = min(1.0, max(0.0, Double((-frame.minY) / scrollableHeight)))
                    }
                    return outline.activeNodeId(
                        scrollProgress: progress,
                        visibleWindowRange: currentVisibleRange
                    )
                } action: { newNodeId in
                    scrollUpdateThrottle.note {
                        outlineActivity.noteScrollCandidate(newNodeId)
                    }
                }
                #else
                .padding(.horizontal, ChatLayoutMetrics.horizontalPadding)
                .padding(.top, 12)
                .padding(.bottom, 16)
                #endif
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            #if os(iOS)
            .scrollBounceBehavior(.always)
            #endif
            .onChange(of: scrollToken) {
                if follow.shouldFollowContentChange(lastMessageIsOwnPrompt: lastMessageIsOwnPrompt) {
                    scrollToBottom(with: proxy, immediate: lastMessageIsOwnPrompt)
                    jumpButton.noteReturnedToBottom()
                } else {
                    jumpButton.noteIncomingContent(isAwayFromBottom: true)
                }
            }
            .onChange(of: scrollRequest) { _, request in
                guard let request else { return }
                jumpToMessage(id: request.messageId, anchor: request.anchor, with: proxy)
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { newHeight in
                // The keyboard or a taller composer shrank the viewport: keep the latest
                // message in view instead of letting it slide under the composer.
                if follow.viewportHeightChanged(to: newHeight) {
                    scrollToBottom(with: proxy)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                ScrollToBottomFloatingButton(state: jumpButton) {
                    withAnimation(.easeInOut(duration: 0.24)) {
                        proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
                    }
                    follow.bottomVisibilityChanged(true)
                    jumpButton.noteReturnedToBottom()
                }
                #if os(macOS)
                .padding(.trailing, outline.isEmpty ? 20 : 54)
                .padding(.bottom, 12)
                #else
                .padding(.trailing, 16)
                .padding(.bottom, 12)
                #endif
            }
        }
    }

    /// One scroll, without animation: every row is measured, so the end is where the
    /// scroll view says it is and there is nothing to correct afterwards.
    /// During high-frequency streaming, throttled to ~80ms with a trailing flush so layout
    /// is not thrashing on every token batch.
    private func scrollToBottom(with proxy: ScrollViewProxy, immediate: Bool = true) {
        if immediate {
            scrollThrottle.cancelPending()
            scrollThrottle.lastScrollAt = .now
            proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
            return
        }
        let interval: Duration = .milliseconds(80)
        if let last = scrollThrottle.lastScrollAt, last.duration(to: .now) < interval {
            scrollThrottle.scheduleTrailing(after: interval) {
                proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
            }
            return
        }
        scrollThrottle.cancelPending()
        scrollThrottle.lastScrollAt = .now
        proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
    }

    /// Expands `MessageWindow` if the target message is clipped, then smoothly scrolls it into view.
    private func jumpToMessage(id: UUID, anchor: UnitPoint, with proxy: ScrollViewProxy) {
        let timeline = historicalMessages + [chatStore.streamingTail(for: thread.id)].compactMap { $0 }
        guard let targetIndex = timeline.firstIndex(where: { $0.id == id }) else { return }
        follow.bottomVisibilityChanged(false)
        let expanded = window.revealIndex(min(targetIndex, max(historicalMessages.count - 1, 0)), total: historicalMessages.count)
        let targetEntryId = "msg:\(id.uuidString)"
        if expanded {
            Task { @MainActor in
                await Task.yield()
                withAnimation(.easeInOut(duration: 0.24)) {
                    proxy.scrollTo(targetEntryId, anchor: anchor)
                }
            }
        } else {
            withAnimation(.easeInOut(duration: 0.24)) {
                proxy.scrollTo(targetEntryId, anchor: anchor)
            }
        }
    }

    @ViewBuilder
    private func issueThreadChrome<Content: View>(
        for item: ChatMessageItem,
        threadsByMessageId: [UUID: IssueCommentThread],
        @ViewBuilder content: () -> Content
    ) -> some View {
        if thread.kind == .issue, let commentThread = threadsByMessageId[item.id] {
            let isRoot = commentThread.rootMessageId == item.id
            let isLast = commentThread.messageIds.last == item.id
            VStack(alignment: .leading, spacing: 6) {
                if isRoot {
                    IssueCommentThreadHeader(
                        thread: commentThread,
                        agent: commentThread.initiatorAgentId.flatMap { agentStore.agent(withId: $0) },
                        onReply: { onReplyToIssueThread(commentThread.rootCommentId) }
                    )
                }
                content()
                    .padding(.leading, commentThread.messageIds.first == item.id ? 0 : 14)
                    .environment(\.issueThreadRootCommentId, commentThread.rootCommentId)
                    .environment(\.replyToIssueThread, onReplyToIssueThread)
                if isLast {
                    IssueThreadReplyFooter(
                        rootCommentId: commentThread.rootCommentId,
                        threadId: thread.id,
                        chatStore: chatStore,
                        historicalMessages: historicalMessages,
                        onReply: { onReplyToIssueThread(commentThread.rootCommentId) }
                    )
                }
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
        } else {
            content()
        }
    }

    /// Reveals a page of earlier messages and keeps the reader on the message they were at.
    private func showEarlier(with proxy: ScrollViewProxy) {
        let firstVisibleId = visibleMessages.first.map { "msg:\($0.id.uuidString)" }
        window.showEarlier()
        guard let firstVisibleId else { return }
        Task { @MainActor in
            proxy.scrollTo(firstVisibleId, anchor: .top)
        }
    }
}

/// Keeps the reply footer off a thread while that thread's agent reply is still streaming.
private struct IssueThreadReplyFooter: View {
    let rootCommentId: String
    let threadId: String
    let chatStore: ChatStore
    let historicalMessages: [ChatMessageItem]
    let onReply: () -> Void

    var body: some View {
        if !streamingTailContinuesThread {
            Button(action: onReply) {
                Label("回复此 Thread", systemImage: "arrowshape.turn.up.left")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.leading, 8)
        }
    }

    private var streamingTailContinuesThread: Bool {
        guard let tail = chatStore.streamingTail(for: threadId) else { return false }
        return IssueCommentThreads.thread(
            containing: tail.id,
            in: historicalMessages + [tail]
        )?.rootCommentId == rootCommentId
    }
}

/// Observes only the streaming tail so historical rows stay frozen while tokens arrive.
private struct StreamingTailMessageRow: View {
    let thread: ChatThread
    let historicalMessages: [ChatMessageItem]
    let chatStore: ChatStore
    let agentStore: AgentStore
    let router: MainShellRouter
    let searchQuery: String
    let activeSearchMatch: ConversationSearchMatch?
    let matchedMessageIds: Set<UUID>
    var onReplyToIssueThread: @MainActor @Sendable (String) -> Void = { _ in }

    var body: some View {
        if let item = chatStore.streamingTail(for: thread.id) {
            let rowSearchQuery = matchedMessageIds.contains(item.id) ? searchQuery : ""
            let rowActiveOccurrence = activeSearchMatch?.messageId == item.id
                ? activeSearchMatch?.occurrenceIndexInMessage
                : nil
            let row = ChatMessageRow(
                item: item,
                thread: thread,
                chatStore: chatStore,
                agentStore: agentStore,
                router: router,
                searchQuery: rowSearchQuery,
                activeSearchOccurrenceIndex: rowActiveOccurrence
            )
            .equatable()
            .id("msg:\(item.id.uuidString)")

            if thread.kind == .issue,
               let commentThread = IssueCommentThreads.thread(
                containing: item.id,
                in: historicalMessages + [item]
               ) {
                VStack(alignment: .leading, spacing: 6) {
                    row
                        .padding(.leading, commentThread.messageIds.first == item.id ? 0 : 14)
                        .environment(\.issueThreadRootCommentId, commentThread.rootCommentId)
                        .environment(\.replyToIssueThread, onReplyToIssueThread)
                    Button {
                        onReplyToIssueThread(commentThread.rootCommentId)
                    } label: {
                        Label("回复此 Thread", systemImage: "arrowshape.turn.up.left")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 8)
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
            } else {
                row
            }
        }
    }
}

/// Follows streaming growth without forcing `MessageListView.body` to read the tail markdown.
private struct StreamingTailScrollObserver: View {
    let thread: ChatThread
    let chatStore: ChatStore
    let follow: BottomFollowState
    let jumpButton: ScrollToBottomButtonState
    let scrollToBottom: (Bool) -> Void

    var body: some View {
        let token = tailToken
        Color.clear
            .frame(height: 0)
            .onChange(of: token) {
                if follow.shouldFollowContentChange(lastMessageIsOwnPrompt: false) {
                    scrollToBottom(false)
                    jumpButton.noteReturnedToBottom()
                } else {
                    jumpButton.noteIncomingContent(isAwayFromBottom: true)
                }
            }
            .accessibilityHidden(true)
    }

    private var tailToken: Int {
        guard let tail = chatStore.streamingTail(for: thread.id) else { return 0 }
        var hasher = Hasher()
        hasher.combine(tail.id)
        if case .agentText(let markdown, let isStreaming) = tail.content {
            hasher.combine(markdown.utf8.count)
            hasher.combine(isStreaming)
        }
        return hasher.finalize()
    }
}

private struct ThinkingIndicatorHost: View {
    let thread: ChatThread
    let chatStore: ChatStore
    let agentStore: AgentStore

    var body: some View {
        if let thinking = chatStore.pendingThinkingState(for: thread.id) {
            AgentThinkingIndicatorRow(
                thread: thread,
                agentStore: agentStore,
                thinking: thinking
            )
            .id("conversation-thinking-indicator")
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}

private struct ScrollToBottomFloatingButton: View {
    @Bindable var state: ScrollToBottomButtonState
    let action: () -> Void

    var body: some View {
        if state.isVisible {
            Button(action: action) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "arrow.down")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .background(.regularMaterial, in: Circle())
                        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                    if state.hasNewMessages {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 8, height: 8)
                            .offset(x: 1, y: -1)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("回到底部")
            .transition(.opacity.combined(with: .scale(scale: 0.92)))
        }
    }
}

private struct EarlierMessagesButton: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("显示更早的 \(count) 条消息", systemImage: "arrow.up.circle")
                .font(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .frame(maxWidth: .infinity)
    }
}

/// Lightweight immediate post-send thinking indicator shown while waiting for the first
/// streaming token or `liveRunStatus` execution pill to arrive.
private struct AgentThinkingIndicatorRow: View {
    let thread: ChatThread
    let agentStore: AgentStore
    let thinking: PendingThinkingState

    @State private var isVisibleInViewport = true
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var primaryAgent: AgentContact? {
        guard let candidate = thread.primaryAgent else { return nil }
        return agentStore.agent(withId: candidate.id) ?? candidate
    }

    private var shouldAnimate: Bool {
        ViewportVisibility.shouldAnimate(
            isActive: true,
            isVisibleInViewport: isVisibleInViewport,
            isSceneActive: scenePhase == .active,
            reduceMotion: reduceMotion
        )
    }

    var body: some View {
        HStack(spacing: 8) {
            AgentAvatarView(
                agent: primaryAgent,
                fallbackSymbol: thread.kind == .issue ? "doc.text.magnifyingglass" : "sparkles",
                showStatus: false,
                size: 22,
                tint: thread.kind == .issue ? .orange : .accentColor,
                enableHoverCard: false
            )

            HStack(spacing: 6) {
                ThinkingPulseDots(isAnimating: shouldAnimate)

                Text(thinking.label)
                    .font(.callout)
                    .fontWeight(.medium)
                    .foregroundStyle(.secondary)

                TimelineView(.periodic(from: thinking.startedAt, by: 1.0)) { context in
                    let elapsed = max(0, Int(context.date.timeIntervalSince(thinking.startedAt)))
                    Text("· \(RelativeTimeFormatter.elapsedString(seconds: elapsed))")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 8)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("agent-thinking-indicator")
        .trackScrollViewportVisibility(when: true, isVisible: $isVisibleInViewport)
    }
}

private struct ThinkingPulseDots: View {
    let isAnimating: Bool

    var body: some View {
        if isAnimating {
            PhaseAnimator([0, 1, 2]) { activeIndex in
                HStack(spacing: 3) {
                    ForEach(0..<3, id: \.self) { idx in
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 4.5, height: 4.5)
                            .opacity(idx == activeIndex ? 1.0 : 0.35)
                    }
                }
            } animation: { _ in
                .easeInOut(duration: 0.38)
            }
        } else {
            Image(systemName: "ellipsis")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Non-observable throttle state for streaming bottom-follow scrolls so writing timestamps
/// never invalidates `MessageListView.body`.
@MainActor
private final class StreamScrollThrottleState {
    var lastScrollAt: ContinuousClock.Instant?
    private var trailingTask: Task<Void, Never>?

    func cancelPending() {
        trailingTask?.cancel()
        trailingTask = nil
    }

    func scheduleTrailing(after interval: Duration, action: @escaping @MainActor () -> Void) {
        guard trailingTask == nil else { return }
        trailingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: interval)
            guard let self, !Task.isCancelled else { return }
            self.trailingTask = nil
            self.lastScrollAt = .now
            action()
        }
    }
}

/// Pure value snapshot used by `ChatMessageRow`'s `Equatable` conformance so unchanged rows
/// skip SwiftUI body diffing when sibling messages or unrelated store fields update.
private struct ChatMessageRowSnapshot: Equatable {
    let item: ChatMessageItem
    let threadId: String
    let threadKind: ChatThreadKind
    let resolvedAgentId: String?
    let resolvedAgentName: String?
    let resolvedSenderName: String?
    let avatarSymbol: String
    let avatarUrl: String?
    let avatarEmoji: String?
    let classification: MessageSignalClassification?
    let optionPrompt: AgentOptionPrompt?
    let selectedOptionChoice: AgentOptionChoice?
    let anchoredWakeups: [ChatWakeupItem]
    let mutatingWakeupIds: Set<String>
    let resolvedWakeupTitle: String?
    let searchQuery: String
    let activeSearchOccurrenceIndex: Int?
}

/// Maps one polymorphic `ChatMessageItem` to its component and wires store actions.
struct ChatMessageRow: View, Equatable {
    let item: ChatMessageItem
    let thread: ChatThread
    let chatStore: ChatStore
    let agentStore: AgentStore
    let router: MainShellRouter
    let searchQuery: String
    let activeSearchOccurrenceIndex: Int?
    let onOptionPreviewVisibilityChanged: (Bool) -> Void

    private let resolvedAgent: AgentContact?
    private let snapshot: ChatMessageRowSnapshot

    init(
        item: ChatMessageItem,
        thread: ChatThread,
        chatStore: ChatStore,
        agentStore: AgentStore,
        router: MainShellRouter,
        searchQuery: String = "",
        activeSearchOccurrenceIndex: Int? = nil,
        onOptionPreviewVisibilityChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self.item = item
        self.thread = thread
        self.chatStore = chatStore
        self.agentStore = agentStore
        self.router = router
        self.searchQuery = searchQuery
        self.activeSearchOccurrenceIndex = activeSearchOccurrenceIndex
        self.onOptionPreviewVisibilityChanged = onOptionPreviewVisibilityChanged

        let agent: AgentContact?
        let senderName: String?
        let classification: MessageSignalClassification?
        let optionPrompt: AgentOptionPrompt?
        let selectedChoice: AgentOptionChoice?
        let wakeups: [ChatWakeupItem]
        let mutatingIds: Set<String>
        let wakeupTitle: String?

        switch item.content {
        case .userPrompt:
            agent = nil
            senderName = nil
            classification = nil
            optionPrompt = nil
            selectedChoice = nil
            wakeups = []
            mutatingIds = []
            wakeupTitle = nil

        case .agentText(_, let isStreaming):
            agent = AgentContact.resolveAgent(
                senderAgentId: item.senderAgentId,
                in: thread,
                lookup: { agentStore.agent(withId: $0) }
            )
            senderName = AgentContact.resolveDisplayName(
                senderAgentId: item.senderAgentId,
                explicitSenderName: item.senderName,
                in: thread,
                lookup: { agentStore.agent(withId: $0) }
            )
            classification = chatStore.classifyMessage(item, in: thread.id)
            if !isStreaming {
                optionPrompt = chatStore.agentOptionPrompt(for: item, in: thread.id)
                selectedChoice = optionPrompt != nil ? chatStore.selectedOptionChoice(for: item.id) : nil
                if thread.kind != .issue {
                    wakeups = chatStore.wakeups(anchoredTo: item, in: thread.id)
                    mutatingIds = Set(wakeups.map(\.id).filter { chatStore.isMutatingWakeup($0) })
                } else {
                    wakeups = []
                    mutatingIds = []
                }
            } else {
                optionPrompt = nil
                selectedChoice = nil
                wakeups = []
                mutatingIds = []
            }
            wakeupTitle = nil

        case .liveRunStatus:
            agent = nil
            senderName = nil
            classification = chatStore.classifyMessage(item, in: thread.id)
            optionPrompt = nil
            selectedChoice = nil
            wakeups = []
            mutatingIds = []
            wakeupTitle = nil

        case .reviewGate, .blockerQuestion:
            agent = nil
            senderName = nil
            classification = nil
            optionPrompt = nil
            selectedChoice = nil
            wakeups = []
            mutatingIds = []
            wakeupTitle = nil

        case .wakeupDivider(let wakeupId, let fallbackTitle):
            agent = nil
            senderName = nil
            classification = nil
            optionPrompt = nil
            selectedChoice = nil
            wakeups = []
            mutatingIds = []
            wakeupTitle = wakeupId.flatMap { chatStore.wakeup(withId: $0, in: thread.id)?.title } ?? fallbackTitle
        }

        self.resolvedAgent = agent
        self.snapshot = ChatMessageRowSnapshot(
            item: item,
            threadId: thread.id,
            threadKind: thread.kind,
            resolvedAgentId: agent?.id,
            resolvedAgentName: agent?.name,
            resolvedSenderName: senderName,
            avatarSymbol: agent?.avatarSymbol ?? "sparkles",
            avatarUrl: agent?.avatarUrl,
            avatarEmoji: agent?.avatarEmoji,
            classification: classification,
            optionPrompt: optionPrompt,
            selectedOptionChoice: selectedChoice,
            anchoredWakeups: wakeups,
            mutatingWakeupIds: mutatingIds,
            resolvedWakeupTitle: wakeupTitle,
            searchQuery: searchQuery,
            activeSearchOccurrenceIndex: activeSearchOccurrenceIndex
        )
    }

    nonisolated static func == (lhs: ChatMessageRow, rhs: ChatMessageRow) -> Bool {
        lhs.snapshot == rhs.snapshot
    }

    var body: some View {
        switch item.content {
        case .userPrompt(let text, let attachments):
            if attachments.isEmpty, let webhook = MessageRenderCache.shared.webhookEnvelope(for: text) {
                WebhookTriggerDividerRow(
                    messageId: item.id,
                    envelope: webhook,
                    createdAt: item.createdAt
                )
                .overlay(searchCardHighlightOverlay(cornerRadius: 10))
            } else {
                ChatBubbleView(
                    role: .user(text: text, attachmentCount: attachments.count),
                    createdAt: item.createdAt,
                    searchQuery: searchQuery,
                    activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                    attachments: attachments,
                    messageId: item.id.uuidString
                )
                .equatable()
            }

        case .agentText(let markdown, let isStreaming):
            VStack(alignment: .leading, spacing: 6) {
                ChatBubbleView(
                    role: .agent(senderName: snapshot.resolvedSenderName, markdown: markdown, isStreaming: isStreaming),
                    createdAt: item.createdAt,
                    avatarSymbol: snapshot.avatarSymbol,
                    avatarUrl: snapshot.avatarUrl,
                    avatarEmoji: snapshot.avatarEmoji,
                    agent: resolvedAgent,
                    signalTags: snapshot.classification?.tags ?? [],
                    requiresDecision: snapshot.classification?.requiresDecision ?? false,
                    searchQuery: searchQuery,
                    activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                    messageId: item.id.uuidString
                )
                .equatable()

                if let optionPrompt = snapshot.optionPrompt {
                    AgentOptionPromptCard(
                        prompt: optionPrompt,
                        selectedChoice: snapshot.selectedOptionChoice,
                        onSelect: { choice in
                            Task {
                                await chatStore.selectAgentOptionChoice(
                                    choice,
                                    for: optionPrompt,
                                    in: thread.id
                                )
                            }
                        },
                        onSend: { choice in
                            Task {
                                await chatStore.selectAgentOptionChoice(
                                    choice,
                                    for: optionPrompt,
                                    in: thread.id,
                                    allowResendSameChoice: true
                                )
                            }
                        },
                        onEdit: { choice in
                            chatStore.prefillComposerWithOptionChoice(choice, in: thread.id)
                            router.requestComposerFocus(for: thread.id)
                        },
                        onAppend: { choice in
                            chatStore.appendComposerWithOptionChoice(choice, in: thread.id)
                            router.requestComposerFocus(for: thread.id)
                        },
                        onPreviewVisibilityChanged: onOptionPreviewVisibilityChanged
                    )
                    .padding(.leading, 34)
                    .padding(.top, 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .zIndex(10)
                }

                if !snapshot.anchoredWakeups.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(snapshot.anchoredWakeups) { wakeup in
                            ChatWakeupStatusStrip(
                                wakeup: wakeup,
                                isMutating: snapshot.mutatingWakeupIds.contains(wakeup.id),
                                onCancel: {
                                    Task {
                                        await chatStore.cancelChatWakeup(wakeup.id, in: thread.id)
                                    }
                                },
                                onRetry: {
                                    Task {
                                        await chatStore.retryChatWakeup(wakeup.id, in: thread.id)
                                    }
                                }
                            )
                        }
                    }
                    .padding(.leading, 34)
                }
            }

        case .liveRunStatus(let runId, let currentStep, let elapsedSeconds, let logs, let isCompleted):
            let classification = snapshot.classification
            VStack(alignment: .leading, spacing: 4) {
                if let classification,
                   classification.primaryCategory == .failure
                    || classification.primaryCategory == .blocked
                    || classification.primaryCategory == .verification {
                    HStack(spacing: 6) {
                        MessageSignalTagPill(category: classification.primaryCategory, compact: true)
                        if classification.requiresDecision {
                            Text("需关注")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                    }
                }
                LiveRunPillView(
                    runId: runId,
                    currentStep: currentStep,
                    elapsedSeconds: elapsedSeconds,
                    logs: logs,
                    isCompleted: isCompleted,
                    onInspect: inspectRunAction
                )
                .overlay(searchCardHighlightOverlay(cornerRadius: 12))
            }

        case .reviewGate(let issueId, let title, let filesChanged, let additions, let deletions, let summary, let status):
            ReviewGateCard(
                issueId: issueId,
                title: title,
                filesChanged: filesChanged,
                additions: additions,
                deletions: deletions,
                summary: summary,
                status: status,
                onApprove: approve,
                onConfirmPassed: confirmPassed,
                onViewDiff: viewDiff,
                onRequestChanges: requestChanges,
                onInspect: inspectReviewAction
            )
            .overlay(searchCardHighlightOverlay(cornerRadius: 12))

        case .blockerQuestion(let issueId, let prompt, let options, let selectedOption):
            BlockerAlertCard(
                issueId: issueId,
                prompt: prompt,
                options: options,
                selectedOption: selectedOption,
                onSelectOption: { option in
                    Task {
                        await chatStore.selectBlockerOption(option, messageId: item.id, in: thread.id)
                    }
                },
                onReplyAndResume: { reply in
                    Task {
                        _ = await chatStore.replyAndResumeBlocker(reply, messageId: item.id, in: thread.id)
                    }
                }
            )
            .overlay(searchCardHighlightOverlay(cornerRadius: 12))

        case .wakeupDivider:
            WakeupDividerRow(
                title: snapshot.resolvedWakeupTitle ?? "",
                createdAt: item.createdAt
            )
            .overlay(searchCardHighlightOverlay(cornerRadius: 10))
        }
    }

    @ViewBuilder
    private func searchCardHighlightOverlay(cornerRadius: CGFloat) -> some View {
        if !searchQuery.isEmpty {
            RoundedRectangle(cornerRadius: cornerRadius)
                .strokeBorder(
                    activeSearchOccurrenceIndex != nil ? Color.orange.opacity(0.85) : Color.yellow.opacity(0.65),
                    lineWidth: activeSearchOccurrenceIndex != nil ? 2 : 1.25
                )
                .allowsHitTesting(false)
        }
    }

    /// Only macOS has an Inspector column; elsewhere the pill just expands in place.
    private var inspectRunAction: (() -> Void)? {
        #if os(macOS)
        return { router.inspect(.run(threadId: thread.id, messageId: item.id)) }
        #else
        return nil
        #endif
    }

    private var inspectReviewAction: (() -> Void)? {
        #if os(macOS)
        return { router.inspect(.review(threadId: thread.id, messageId: item.id)) }
        #else
        return nil
        #endif
    }

    private func approve() {
        Task {
            await chatStore.approveReview(messageId: item.id, in: thread.id)
        }
    }

    private func confirmPassed() {
        Task {
            await chatStore.confirmReviewPassed(messageId: item.id, in: thread.id)
        }
    }

    private func viewDiff() {
        guard let context = ReviewDiffContext(item: item, threadId: thread.id) else { return }
        router.presentDiff(context)
    }

    /// Enters explicit `Request Changes` composer draft mode without auto-sending a default
    /// message, then opens the thread and focuses its composer.
    private func requestChanges() {
        chatStore.beginRequestChanges(messageId: item.id, in: thread.id)
        router.openThread(thread.id, in: chatStore, focusComposer: true)
    }
}

// MARK: - Webhook Trigger Timeline Divider Row

/// Compact timeline divider rendered for webhook-injected `.userPrompt` messages so raw JSON
/// payloads never blow up normal blue user bubbles. Always defaults to collapsed.
private struct WebhookTriggerDividerRow: View {
    let messageId: UUID
    let envelope: WebhookEnvelope
    let createdAt: Date

    @Environment(\.colorScheme) private var colorScheme
    @State private var isExpanded = false
    @State private var didCopyJSON = false

    private var sourceTint: Color {
        switch envelope.source.lowercased() {
        case "github": return .purple
        case "sentry": return .red
        case "vercel": return .primary
        default: return .accentColor
        }
    }

    var body: some View {
        VStack(alignment: .center, spacing: 6) {
            HStack(spacing: 8) {
                Rectangle()
                    .fill(Color.primary.opacity(0.1))
                    .frame(minWidth: 16, maxWidth: .infinity)
                    .frame(height: 1)

                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.horizontal.fill")
                            .font(.caption2)
                            .foregroundStyle(sourceTint)
                            .fixedSize()

                        Text(envelope.headerBadgeText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(sourceTint)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)

                        Capsule()
                            .fill(Color.primary.opacity(0.18))
                            .frame(width: 1, height: 10)

                        Text(envelope.summary)
                            .font(.caption2)
                            .foregroundStyle(Color.primary.opacity(0.82))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(0.5)

                        Text(createdAt, style: .time)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false)

                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .frame(maxWidth: 640)
                    .background(
                        colorScheme == .dark ? Color.white.opacity(0.06) : Color.primary.opacity(0.045),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(sourceTint.opacity(colorScheme == .dark ? 0.34 : 0.28), lineWidth: 0.75)
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .layoutPriority(1)
                .help(isExpanded ? "收起 Webhook 原始 JSON" : "展开查看 Webhook 原始 JSON")

                Rectangle()
                    .fill(Color.primary.opacity(0.1))
                    .frame(minWidth: 16, maxWidth: .infinity)
                    .frame(height: 1)
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Label("Webhook Payload · \(envelope.headerBadgeText)", systemImage: "curlybraces")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.primary.opacity(0.82))

                        Spacer(minLength: 8)

                        Button {
                            WebhookClipboard.copy(envelope.rawPayloadJSON)
                            didCopyJSON = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.5))
                                didCopyJSON = false
                            }
                        } label: {
                            Label(didCopyJSON ? "已复制" : "复制 JSON", systemImage: didCopyJSON ? "checkmark" : "doc.on.doc")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(Color.primary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(
                                    colorScheme == .dark ? Color.white.opacity(0.12) : Color.white,
                                    in: RoundedRectangle(cornerRadius: 6)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .strokeBorder(
                                            colorScheme == .dark ? Color.white.opacity(0.2) : Color.black.opacity(0.18),
                                            lineWidth: 0.75
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                    }

                    ScrollView([.vertical, .horizontal], showsIndicators: true) {
                        Text(envelope.rawPayloadJSON)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(Color.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(maxHeight: 220)
                    .background(
                        colorScheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.035),
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                }
                .padding(10)
                .frame(maxWidth: 620, alignment: .leading)
                .background(.background, in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                )
            }
        }
        .padding(.vertical, 4)
        .onChange(of: messageId) { _, _ in
            isExpanded = false
        }
    }
}

// MARK: - Per-Session Webhook Configuration Popover / Sheet

private struct SessionWebhookConfigView: View {
    let thread: ChatThread
    let webhookStore: WebhookStore

    @Environment(\.colorScheme) private var colorScheme
    @State private var isTokenRevealed = false
    @State private var useQueryTokenInCurl = false
    @State private var copiedTag: String?
    @State private var isSendingTest = false
    @State private var testResult: WebhookTestTriggerResult?
    @State private var showResetConfirmation = false

    private var config: SessionWebhookConfig {
        webhookStore.config(for: thread) ?? SessionWebhookConfig(
            sessionId: thread.backendResourceId,
            threadId: thread.id,
            title: thread.title
        )
    }

    private var port: UInt16 {
        webhookStore.activePort
    }

    private var fieldSurfaceFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.04)
    }

    private var fieldSurfaceBorder: Color {
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.12)
    }

    private var secondaryButtonFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.12) : Color.white
    }

    private var secondaryButtonBorder: Color {
        colorScheme == .dark ? Color.white.opacity(0.22) : Color.black.opacity(0.2)
    }

    private var sectionTitleColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.75) : Color.black.opacity(0.68)
    }

    var body: some View {
        let cfg = config
        let endpointURL = cfg.endpointURL(port: port)

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerSection(cfg: cfg)

                receiverStatusBanner

                endpointSection(cfg: cfg, endpointURL: endpointURL)

                tokenSection(cfg: cfg)

                testSection(cfg: cfg)

                historySection(cfg: cfg)
            }
            .padding(16)
        }
        .onAppear {
            _ = webhookStore.ensureConfig(for: thread)
        }
        .confirmationDialog(
            "重置此会话的 Webhook Token？",
            isPresented: $showResetConfirmation
        ) {
            Button("重置 Token", role: .destructive) {
                _ = webhookStore.resetToken(for: thread)
                testResult = nil
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("旧 Token 将立即失效，外部 Webhook 调用方需要更新为新 Token。")
        }
    }

    private func headerSection(cfg: SessionWebhookConfig) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Label("Webhook 触发器", systemImage: "bolt.horizontal.circle.fill")
                    .font(.headline)
                    .foregroundStyle(Color.primary)
                Text("会话：\(thread.title)（\(cfg.sessionId)）")
                    .font(.caption)
                    .foregroundStyle(sectionTitleColor)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Toggle(
                "启用",
                isOn: Binding(
                    get: { cfg.enabled },
                    set: { newValue in
                        webhookStore.setSessionEnabled(newValue, for: thread)
                        testResult = nil
                    }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .accessibilityLabel("启用此会话 Webhook")
        }
    }

    @ViewBuilder
    private var receiverStatusBanner: some View {
        if webhookStore.isLocalServerSupported {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 1) {
                    Text("本机接收器 · \(webhookStore.serverStatus.localizedLabel)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.primary)
                    if let error = webhookStore.lastServerError {
                        Text(error)
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    } else {
                        Text("仅监听 127.0.0.1 回环地址，收到请求后自动唤醒本会话 Agent。")
                            .font(.caption2)
                            .foregroundStyle(sectionTitleColor)
                    }
                }

                Spacer(minLength: 6)

                if !webhookStore.serverStatus.isRunning {
                    secondaryActionButton(title: "启动接收器", systemImage: "play.fill") {
                        webhookStore.setReceiverEnabled(true)
                    }
                }
            }
            .padding(10)
            .background(statusColor.opacity(colorScheme == .dark ? 0.14 : 0.1), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(statusColor.opacity(colorScheme == .dark ? 0.3 : 0.25), lineWidth: 0.75)
            )
        } else {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "laptopcomputer")
                    .foregroundStyle(sectionTitleColor)
                    .font(.callout)
                VStack(alignment: .leading, spacing: 2) {
                    Text("本地 HTTP 监听在 macOS 桌面端运行")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.primary)
                    Text("此处可查看、复制该会话的 Webhook Endpoint 与 Token 配置，或开启开关后模拟一次本地测试触发。")
                        .font(.caption2)
                        .foregroundStyle(sectionTitleColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .background(fieldSurfaceFill, in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(fieldSurfaceBorder, lineWidth: 0.75)
            )
        }
    }

    private func endpointSection(cfg: SessionWebhookConfig, endpointURL: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Endpoint URL (POST)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(sectionTitleColor)

            HStack(spacing: 6) {
                Text(endpointURL)
                    .font(.caption.monospaced())
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                secondaryActionButton(
                    title: copiedTag == "url" ? "已复制" : "复制 URL",
                    systemImage: copiedTag == "url" ? "checkmark" : "doc.on.doc"
                ) {
                    copy(endpointURL, tag: "url")
                }
            }
            .padding(8)
            .background(fieldSurfaceFill, in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(fieldSurfaceBorder, lineWidth: 0.75)
            )
        }
    }

    private func tokenSection(cfg: SessionWebhookConfig) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("鉴权 Token（Bearer Header 或 ?token=）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(sectionTitleColor)
                Spacer()
                Button(isTokenRevealed ? "隐藏" : "显示") {
                    isTokenRevealed.toggle()
                }
                .buttonStyle(.plain)
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.accentColor)
            }

            HStack(spacing: 6) {
                Text(isTokenRevealed ? cfg.token : cfg.maskedToken)
                    .font(.caption.monospaced())
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                secondaryActionButton(
                    title: copiedTag == "token" ? "已复制" : "复制",
                    systemImage: copiedTag == "token" ? "checkmark" : "doc.on.doc"
                ) {
                    copy(cfg.token, tag: "token")
                }

                destructiveActionButton(title: "重置") {
                    showResetConfirmation = true
                }
            }
            .padding(8)
            .background(fieldSurfaceFill, in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(fieldSurfaceBorder, lineWidth: 0.75)
            )

            HStack(spacing: 8) {
                curlAuthSegmentedControl

                secondaryActionButton(
                    title: copiedTag == "curl" ? "已复制 curl" : "复制 curl",
                    systemImage: copiedTag == "curl" ? "checkmark" : "terminal"
                ) {
                    copy(cfg.curlSnippet(port: port, useQueryToken: useQueryTokenInCurl), tag: "curl")
                }
                .fixedSize()
            }
        }
    }

    private var curlAuthSegmentedControl: some View {
        HStack(spacing: 2) {
            segmentButton(title: "Bearer Header", isSelected: !useQueryTokenInCurl) {
                useQueryTokenInCurl = false
            }
            segmentButton(title: "?token= 参数", isSelected: useQueryTokenInCurl) {
                useQueryTokenInCurl = true
            }
        }
        .padding(2)
        .background(
            colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.07),
            in: RoundedRectangle(cornerRadius: 7)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(fieldSurfaceBorder, lineWidth: 0.75)
        )
    }

    private func segmentButton(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        let isDark = colorScheme == .dark
        let fillColor: Color = isSelected ? (isDark ? Color.white.opacity(0.18) : Color.white) : Color.clear
        let borderColor: Color = isSelected ? (isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.14)) : Color.clear
        let labelColor: Color = isSelected ? Color.primary : Color.primary.opacity(0.84)
        let labelWeight: Font.Weight = isSelected ? .semibold : .medium

        return Button(action: action) {
            Text(title)
                .font(.caption2.weight(labelWeight))
                .foregroundStyle(labelColor)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4.5)
                .padding(.horizontal, 6)
                .background(fillColor, in: RoundedRectangle(cornerRadius: 5.5))
                .overlay(
                    RoundedRectangle(cornerRadius: 5.5)
                        .strokeBorder(borderColor, lineWidth: 0.5)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func secondaryActionButton(
        title: String,
        systemImage: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.caption2.weight(.medium))
                }
                Text(title)
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4.5)
            .background(secondaryButtonFill, in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(secondaryButtonBorder, lineWidth: 0.75)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private func destructiveActionButton(
        title: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.red)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 4.5)
                .background(
                    Color.red.opacity(colorScheme == .dark ? 0.16 : 0.08),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(
                            Color.red.opacity(colorScheme == .dark ? 0.36 : 0.28),
                            lineWidth: 0.75
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private func testSection(cfg: SessionWebhookConfig) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    isSendingTest = true
                    Task {
                        let result = await webhookStore.sendTestSamplePayload(for: thread)
                        testResult = result
                        isSendingTest = false
                    }
                } label: {
                    Label(
                        isSendingTest ? "正在发送…" : "发送测试 Payload",
                        systemImage: "paperplane.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!cfg.enabled || isSendingTest)

                if isSendingTest {
                    ProgressView()
                        .controlSize(.small)
                }

                if !cfg.enabled {
                    Text("请先开启 Webhook 触发器开关后再测试")
                        .font(.caption2)
                        .foregroundStyle(sectionTitleColor)
                        .lineLimit(2)
                }

                Spacer(minLength: 0)
            }

            if let testResult {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: testResult.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(testResult.succeeded ? .green : .red)
                        .font(.caption)
                    Text(testResult.message)
                        .font(.caption2)
                        .foregroundStyle(Color.primary.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((testResult.succeeded ? Color.green : Color.red).opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func historySection(cfg: SessionWebhookConfig) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("最近触发记录（\(cfg.recentTriggers.count)/\(SessionWebhookConfig.maxRecentTriggers)）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(sectionTitleColor)

                Spacer()

                if !cfg.recentTriggers.isEmpty {
                    Button("清空") {
                        webhookStore.clearTriggerHistory(for: thread)
                    }
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                }
            }

            if cfg.recentTriggers.isEmpty {
                Text("暂无触发记录。开启开关后，外部 POST 请求或测试负载会记录在这里。")
                    .font(.caption2)
                    .foregroundStyle(sectionTitleColor)
                    .padding(.vertical, 6)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(cfg.recentTriggers) { record in
                        let pillTint: Color = record.succeeded ? .green : (record.isRejected ? .orange : .red)
                        HStack(alignment: .top, spacing: 8) {
                            Text("\(record.statusCode) \(record.outcomeLabel)")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(pillTint)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    pillTint.opacity(colorScheme == .dark ? 0.2 : 0.14),
                                    in: Capsule()
                                )
                                .fixedSize()

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    Text(record.source)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Color.primary)
                                    if let eventType = record.eventType, !eventType.isEmpty {
                                        Text("· \(eventType)")
                                            .font(.caption2)
                                            .foregroundStyle(sectionTitleColor)
                                    }
                                    Spacer(minLength: 4)
                                    Text(MessageTimestampFormatter.string(for: record.timestamp))
                                        .font(.caption2)
                                        .foregroundStyle(sectionTitleColor)
                                }

                                Text(record.summary)
                                    .font(.caption2)
                                    .foregroundStyle(sectionTitleColor)
                                    .lineLimit(2)
                            }
                        }
                        .padding(8)
                        .background(fieldSurfaceFill, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(fieldSurfaceBorder, lineWidth: 0.5)
                        )
                    }
                }
            }
        }
    }

    private var statusColor: Color {
        switch webhookStore.serverStatus {
        case .running: return .green
        case .starting: return .orange
        case .failed: return .red
        case .stopped: return .gray
        }
    }

    private func copy(_ value: String, tag: String) {
        WebhookClipboard.copy(value)
        copiedTag = tag
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copiedTag == tag {
                copiedTag = nil
            }
        }
    }
}

private enum WebhookClipboard {
    static func copy(_ string: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = string
        #endif
    }
}

// MARK: - Flow Layout Helper

private struct WrappingActionFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += lineHeight + verticalSpacing
                lineHeight = 0
            }
            usedWidth = max(usedWidth, currentX + size.width)
            currentX += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }

        return CGSize(
            width: proposal.width ?? usedWidth,
            height: currentY + lineHeight
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += lineHeight + verticalSpacing
                lineHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            currentX += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

// MARK: - Linked Derived Issues Strip, Lightweight Option Prompt Card & Progress Feed-Back Cards

private struct LinkedDerivedIssuesBar: View {
    let linkedIssues: [DerivedIssueLink]
    let onJumpToIssue: (String) -> Void

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isExpanded {
                WrappingActionFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                    summaryLabel
                    ForEach(linkedIssues) { link in
                        issuePill(link)
                    }
                    collapseButton
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    collapsedRow(visibleLimit: linkedIssues.count)
                    collapsedRow(visibleLimit: 12)
                    collapsedRow(visibleLimit: 8)
                    collapsedRow(visibleLimit: 4)
                    collapsedRow(visibleLimit: 2)
                    collapsedRow(visibleLimit: 1)
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 14)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.025))
    }

    private var summaryLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: "link")
                .font(.caption2)
            Text("已追踪 \(linkedIssues.count) 个关联 Issue")
                .font(.caption2.weight(.medium))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func collapsedRow(visibleLimit: Int) -> some View {
        let visible = Array(linkedIssues.prefix(max(0, visibleLimit)))
        let overflow = LinkedIssuePillLayout.overflowCount(total: linkedIssues.count, visibleLimit: visible.count)
        return HStack(spacing: 6) {
            summaryLabel
            ForEach(visible) { link in
                issuePill(link)
            }
            if overflow > 0 {
                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        isExpanded = true
                    }
                } label: {
                    Text("+\(overflow)")
                        .font(.caption2.monospaced().weight(.semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.1), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("展开全部，还有 \(overflow) 个关联 Issue")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var collapseButton: some View {
        Button {
            withAnimation(.snappy(duration: 0.18)) {
                isExpanded = false
            }
        } label: {
            Text("收起")
                .font(.caption2.weight(.semibold))
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("收起关联 Issue")
    }

    private func issuePill(_ link: DerivedIssueLink) -> some View {
        Button {
            onJumpToIssue(link.issueThreadId)
        } label: {
            HStack(spacing: 3) {
                Text(pillTitle(for: link))
                    .font(.caption2.monospaced().weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "arrow.up.forward")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.accentColor.opacity(0.1), in: Capsule())
        }
        .buttonStyle(.plain)
        .help(link.issueTitle)
    }

    private func pillTitle(for link: DerivedIssueLink) -> String {
        let identifier = link.issueIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !identifier.isEmpty { return identifier }
        let title = link.issueTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        return "Issue"
    }
}

/// Server Follow-up questions (`quick_actions` / 「建议下一步」) rendered beneath the Agent bubble.
///
/// - Single-select semantics: clicking a chip sends its full prompt immediately.
/// - macOS: hovering a chip reveals a floating preview card with full prompt text + `Edit` / `Send ↑` / `Append`.
/// - iOS: long-pressing a chip opens a `.contextMenu` preview with `Edit`, `Send`, and `Append`.
/// - Historical and already-answered messages keep their server chips so alternate branches stay accessible.
private struct AgentOptionPromptCard: View {
    let prompt: AgentOptionPrompt
    let selectedChoice: AgentOptionChoice?
    let onSelect: (AgentOptionChoice) -> Void
    let onSend: (AgentOptionChoice) -> Void
    let onEdit: (AgentOptionChoice) -> Void
    let onAppend: (AgentOptionChoice) -> Void
    var onPreviewVisibilityChanged: (Bool) -> Void = { _ in }

    @Environment(\.colorScheme) private var colorScheme

    #if os(macOS)
    private nonisolated static let chipsCoordinateSpace = "agent-option-chips-space"

    @State private var hoveredChipId: String?
    @State private var previewedChoice: AgentOptionChoice?
    @State private var isHoveringPreviewCard = false
    @State private var chipFrames: [String: CGRect] = [:]
    @State private var chipsContainerWidth: CGFloat = 0
    @State private var preferPreviewBelow = false
    @State private var openTask: Task<Void, Never>?
    @State private var closeTask: Task<Void, Never>?
    #endif

    private var cardBackground: Color {
        colorScheme == .dark ? Color.white.opacity(0.04) : Color.black.opacity(0.025)
    }

    private var cardBorder: Color {
        colorScheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.10)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerRow
            chipsFlow
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 520, alignment: .leading)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(cardBorder, lineWidth: 1)
        )
        #if os(macOS)
        .onChange(of: previewedChoice != nil) { _, isVisible in
            onPreviewVisibilityChanged(isVisible)
        }
        .onChange(of: prompt.sourceMessageId) { _, _ in
            dismissPreviewImmediately()
        }
        .onDisappear {
            dismissPreviewImmediately()
        }
        #endif
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(prompt.question)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let selectedChoice {
                Spacer(minLength: 4)
                selectedReceiptBadge(selectedChoice)
            }
        }
    }

    private func selectedReceiptBadge(_ choice: AgentOptionChoice) -> some View {
        let isDark = colorScheme == .dark
        return HStack(spacing: 4) {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption2)
                .foregroundStyle(.green)
            Text("已选：\(choice.pillDisplayTitle)")
                .font(.caption2.weight(.medium))
                .foregroundStyle(isDark ? Color.white.opacity(0.78) : Color.black.opacity(0.72))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(Color.green.opacity(isDark ? 0.16 : 0.11), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.green.opacity(isDark ? 0.34 : 0.28), lineWidth: 0.6)
        )
        .frame(maxWidth: 220, alignment: .trailing)
    }

    private var chipsFlow: some View {
        let flow = WrappingActionFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
            ForEach(prompt.choices) { choice in
                optionChip(choice)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }

        #if os(macOS)
        return flow
            .frame(maxWidth: .infinity, alignment: .leading)
            .coordinateSpace(name: Self.chipsCoordinateSpace)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                if abs(chipsContainerWidth - newWidth) > 0.5 {
                    chipsContainerWidth = newWidth
                }
            }
            .onGeometryChange(for: Bool.self) { proxy in
                let space = NamedCoordinateSpace.scrollView(axis: .vertical)
                guard let viewport = proxy.bounds(of: space) else { return false }
                let frame = proxy.frame(in: space)
                return (frame.minY - viewport.minY) < 140
            } action: { nearTop in
                if preferPreviewBelow != nearTop {
                    preferPreviewBelow = nearTop
                }
            }
            .overlay(alignment: .topLeading) {
                if let choice = previewedChoice {
                    hoverPreviewOverlay(for: choice)
                }
            }
        #else
        return flow
        #endif
    }

    @ViewBuilder
    private func optionChip(_ choice: AgentOptionChoice) -> some View {
        let isSelected = selectedChoice?.id == choice.id
        #if os(macOS)
        let isHovered = hoveredChipId == choice.id || previewedChoice?.id == choice.id
        #else
        let isHovered = false
        #endif
        let style = chipStyle(for: choice, isSelected: isSelected, isHovered: isHovered)

        let chipButton = Button {
            #if os(macOS)
            dismissPreviewImmediately()
            #endif
            onSelect(choice)
        } label: {
            HStack(spacing: 5) {
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.green)
                }
                if let key = choice.key, !key.isEmpty {
                    Text(key)
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(style.keyBadgeFill, in: RoundedRectangle(cornerRadius: 4))
                }
                Text(choice.label)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            #if os(iOS)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(minHeight: 40)
            #else
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            #endif
            .foregroundStyle(style.foreground)
            .background(style.fill, in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(style.border, lineWidth: isHovered ? 1 : 0.85)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("optionChip_\(choice.key ?? choice.id)")

        #if os(macOS)
        chipButton
            .onHover { hovering in
                handleChipHover(choice, hovering: hovering)
            }
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named(Self.chipsCoordinateSpace))
            } action: { rect in
                chipFrames[choice.id] = rect
            }
            .contextMenu {
                Button {
                    dismissPreviewImmediately()
                    onEdit(choice)
                } label: {
                    Label("编辑 (Edit)", systemImage: "pencil")
                }
                Button {
                    dismissPreviewImmediately()
                    onSend(choice)
                } label: {
                    Label("直接发送 (Send)", systemImage: "arrow.up.circle.fill")
                }
                Button {
                    dismissPreviewImmediately()
                    onAppend(choice)
                } label: {
                    Label("追加到输入框 (Append)", systemImage: "text.append")
                }
            }
        #else
        chipButton
            .contextMenu {
                Button {
                    onEdit(choice)
                } label: {
                    Label("预览并编辑 (Edit)", systemImage: "pencil")
                }
                Button {
                    onSend(choice)
                } label: {
                    Label("直接发送 (Send)", systemImage: "arrow.up.circle.fill")
                }
                Button {
                    onAppend(choice)
                } label: {
                    Label("追加到输入框 (Append)", systemImage: "text.append")
                }
            } preview: {
                OptionChoiceContextPreviewView(choice: choice)
            }
        #endif
    }

    private struct ChipStyle {
        let foreground: Color
        let fill: Color
        let border: Color
        let keyBadgeFill: Color
    }

    private func chipStyle(
        for choice: AgentOptionChoice,
        isSelected: Bool,
        isHovered: Bool
    ) -> ChipStyle {
        let isDark = colorScheme == .dark
        if isSelected {
            return ChipStyle(
                foreground: Color.primary,
                fill: Color.green.opacity(isDark ? 0.18 : 0.11),
                border: Color.green.opacity(isHovered ? 0.8 : (isDark ? 0.55 : 0.45)),
                keyBadgeFill: Color.green.opacity(isDark ? 0.28 : 0.18)
            )
        }
        if isHovered {
            return ChipStyle(
                foreground: Color.primary,
                fill: Color.accentColor.opacity(isDark ? 0.22 : 0.12),
                border: Color.accentColor.opacity(isDark ? 0.85 : 0.72),
                keyBadgeFill: Color.accentColor.opacity(isDark ? 0.30 : 0.18)
            )
        }
        if choice.isRecommended {
            return ChipStyle(
                foreground: Color.primary,
                fill: Color.accentColor.opacity(isDark ? 0.16 : 0.09),
                border: Color.accentColor.opacity(isDark ? 0.55 : 0.42),
                keyBadgeFill: Color.accentColor.opacity(isDark ? 0.24 : 0.14)
            )
        }
        return ChipStyle(
            foreground: Color.primary,
            fill: isDark ? Color.white.opacity(0.08) : Color.white,
            border: isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.15),
            keyBadgeFill: isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.07)
        )
    }

    #if os(macOS)
    @ViewBuilder
    private func hoverPreviewOverlay(for choice: AgentOptionChoice) -> some View {
        let chipRect = chipFrames[choice.id] ?? .zero
        let containerWidth = max(chipsContainerWidth, 280)
        let previewWidth = min(360, max(270, containerWidth))
        let maxOffsetX = max(0, containerWidth - previewWidth)
        let offsetX = min(max(0, chipRect.minX), maxOffsetX)
        let anchorY = preferPreviewBelow ? chipRect.maxY : chipRect.minY

        Color.clear
            .frame(width: previewWidth, height: 0)
            .overlay(alignment: preferPreviewBelow ? .topLeading : .bottomLeading) {
                OptionChoiceHoverPreviewCard(
                    choice: choice,
                    width: previewWidth,
                    onEdit: {
                        dismissPreviewImmediately()
                        onEdit(choice)
                    },
                    onSend: {
                        dismissPreviewImmediately()
                        onSend(choice)
                    },
                    onAppend: {
                        dismissPreviewImmediately()
                        onAppend(choice)
                    }
                )
                .padding(.top, preferPreviewBelow ? 6 : 0)
                .padding(.bottom, preferPreviewBelow ? 0 : 6)
                .contentShape(Rectangle())
                .onHover { hovering in
                    handlePreviewCardHover(hovering)
                }
            }
            .offset(x: offsetX, y: anchorY)
            .transition(.opacity)
    }

    private func handleChipHover(_ choice: AgentOptionChoice, hovering: Bool) {
        if hovering {
            hoveredChipId = choice.id
            closeTask?.cancel()
            closeTask = nil

            if previewedChoice != nil {
                openTask?.cancel()
                openTask = nil
                previewedChoice = choice
                return
            }

            openTask?.cancel()
            openTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled, hoveredChipId == choice.id else { return }
                withAnimation(.easeOut(duration: 0.12)) {
                    previewedChoice = choice
                }
            }
        } else {
            if hoveredChipId == choice.id {
                hoveredChipId = nil
            }
            openTask?.cancel()
            openTask = nil
            schedulePreviewClose(delayMilliseconds: 220)
        }
    }

    private func handlePreviewCardHover(_ hovering: Bool) {
        isHoveringPreviewCard = hovering
        if hovering {
            closeTask?.cancel()
            closeTask = nil
        } else {
            schedulePreviewClose(delayMilliseconds: 180)
        }
    }

    private func schedulePreviewClose(delayMilliseconds: Int) {
        closeTask?.cancel()
        closeTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard !Task.isCancelled, hoveredChipId == nil, !isHoveringPreviewCard else { return }
            withAnimation(.easeOut(duration: 0.12)) {
                previewedChoice = nil
            }
        }
    }

    private func dismissPreviewImmediately() {
        openTask?.cancel()
        openTask = nil
        closeTask?.cancel()
        closeTask = nil
        hoveredChipId = nil
        isHoveringPreviewCard = false
        if previewedChoice != nil {
            previewedChoice = nil
        }
        onPreviewVisibilityChanged(false)
    }
    #endif
}

#if os(macOS)
private struct OptionChoiceHoverPreviewCard: View {
    let choice: AgentOptionChoice
    let width: CGFloat
    let onEdit: () -> Void
    let onSend: () -> Void
    let onAppend: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let cardFill = isDark ? Color(red: 0.145, green: 0.15, blue: 0.165) : Color.white
        let cardBorder = isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.14)
        let shadowColor = isDark ? Color.black.opacity(0.45) : Color.black.opacity(0.16)
        let secondaryFill = isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)
        let secondaryBorder = isDark ? Color.white.opacity(0.20) : Color.black.opacity(0.16)
        let sendFill = isDark ? Color.white.opacity(0.92) : Color.black.opacity(0.88)
        let sendForeground = isDark ? Color.black : Color.white

        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(choice.editablePromptText)
                    .font(.callout)
                    .foregroundStyle(Color.primary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let supplementaryDetail = choice.supplementaryDetail {
                    Text(supplementaryDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            HStack(spacing: 6) {
                Spacer(minLength: 0)

                Button(action: onEdit) {
                    HStack(spacing: 4) {
                        Image(systemName: "pencil")
                            .font(.caption.weight(.medium))
                        Text("Edit")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(secondaryFill, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(secondaryBorder, lineWidth: 0.85)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .fixedSize()

                Button(action: onSend) {
                    HStack(spacing: 4) {
                        Text("Send")
                            .font(.caption.weight(.semibold))
                        Image(systemName: "arrow.up")
                            .font(.caption2.weight(.bold))
                    }
                    .foregroundStyle(sendForeground)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(sendFill, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .fixedSize()

                Button(action: onAppend) {
                    HStack(spacing: 4) {
                        Image(systemName: "text.append")
                            .font(.caption.weight(.medium))
                        Text("Append")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(secondaryFill, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(secondaryBorder, lineWidth: 0.85)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .fixedSize()
            }
        }
        .padding(12)
        .frame(width: width, alignment: .leading)
        .background(cardFill, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(cardBorder, lineWidth: 1)
        )
        .shadow(color: shadowColor, radius: 14, x: 0, y: 6)
    }
}
#endif

#if os(iOS)
private struct OptionChoiceContextPreviewView: View {
    let choice: AgentOptionChoice

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(choice.pillDisplayTitle)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text(choice.editablePromptText)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)

            if let supplementaryDetail = choice.supplementaryDetail {
                Text(supplementaryDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        // Concrete width + vertical fixedSize guarantees UIKit's contextMenu preview
        // snapshot allocates the exact multi-line height without top/bottom clipping.
        .frame(width: 320, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(.secondarySystemGroupedBackground))
    }
}
#endif

private struct DerivedIssueProgressCardView: View {
    let card: DerivedIssueProgressCard
    let onExecuteAction: (LeadDispatchAction) -> Void

    private var jumpAction: LeadDispatchAction? {
        card.actions.first {
            if case .jumpToSourceThread = $0.kind { return true }
            return false
        }
    }

    private var primaryFlowActions: [LeadDispatchAction] {
        guard !card.isResolved else { return [] }
        return card.actions.filter {
            if case .jumpToSourceThread = $0.kind { return false }
            return true
        }
    }

    private var accentTint: Color {
        if card.isResolved {
            return .green
        }
        switch card.milestone {
        case .inReview: return .orange
        case .blocked: return .orange
        case .failed: return .red
        case .completed: return .green
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                MessageSignalTagPill(category: card.milestone.signalCategory, compact: true)

                if card.milestone == .failed && !card.isResolved {
                    Text("待决策")
                        .font(.caption2.weight(.semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                }

                if card.isResolved {
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption2)
                        Text(card.resolutionNote ?? "已处理")
                            .lineLimit(1)
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.green)
                }

                Spacer(minLength: 4)

                if let jumpAction {
                    Button {
                        onExecuteAction(jumpAction)
                    } label: {
                        HStack(spacing: 2) {
                            Text(jumpAction.label)
                            Image(systemName: "arrow.up.forward")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .font(.caption2.weight(.medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(card.displayHeaderTitle)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(MessageTimestampFormatter.string(for: card.createdAt))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: true, vertical: false)
                }

                Text(card.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !card.isResolved && !card.recommendedNextStep.isEmpty {
                HStack(alignment: .top, spacing: 4) {
                    Image(systemName: "lightbulb.min.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                        .padding(.top, 1)
                    Text(card.recommendedNextStep)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            if !primaryFlowActions.isEmpty {
                WrappingActionFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                    ForEach(primaryFlowActions) { action in
                        actionButton(action)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: 520, alignment: .leading)
        .background(accentTint.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(accentTint.opacity(0.28), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func actionButton(_ action: LeadDispatchAction) -> some View {
        switch action.style {
        case .primary:
            Button {
                onExecuteAction(action)
            } label: {
                Label(action.label, systemImage: action.systemImage)
                    .lineLimit(1)
            }
            .buttonStyle(.borderedProminent)
            .tint(accentTint)
            .controlSize(.mini)

        case .destructive:
            Button(role: .destructive) {
                onExecuteAction(action)
            } label: {
                Label(action.label, systemImage: action.systemImage)
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

        case .secondary:
            Button {
                onExecuteAction(action)
            } label: {
                Label(action.label, systemImage: action.systemImage)
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

        case .subtle:
            Button {
                onExecuteAction(action)
            } label: {
                Label(action.label, systemImage: action.systemImage)
                    .lineLimit(1)
            }
            .buttonStyle(.borderless)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .controlSize(.mini)
        }
    }
}

// MARK: - Direct Chat Wakeup Divider & Inline Status Strips

/// Compact timeline divider rendered for `message_kind == "wakeup"` turns instead of an empty user bubble.
private struct WakeupDividerRow: View {
    let title: String?
    let createdAt: Date

    private var labelText: String {
        let clean = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let clean, !clean.isEmpty {
            return "回调唤醒 · \(clean)"
        }
        return "回调唤醒已触发"
    }

    private var fullHelpText: String {
        "\(labelText)（\(MessageTimestampFormatter.string(for: createdAt))）"
    }

    var body: some View {
        HStack(spacing: 8) {
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(minWidth: 16, maxWidth: .infinity, maxHeight: 1)

            HStack(spacing: 6) {
                Image(systemName: "bell.badge")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Text(labelText)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(createdAt, style: .time)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.04), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            )
            .layoutPriority(1)
            .help(fullHelpText)

            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(minWidth: 16, maxWidth: .infinity, maxHeight: 1)
        }
        .padding(.vertical, 4)
    }
}

/// Lightweight callback status strip anchored directly below the Agent bubble that registered the wakeup.
private struct ChatWakeupStatusStrip: View {
    let wakeup: ChatWakeupItem
    let isMutating: Bool
    let onCancel: () -> Void
    let onRetry: () -> Void

    private var tint: Color {
        switch wakeup.status {
        case .active: return .accentColor
        case .fired: return .green
        case .failed: return .red
        case .expired, .cancelled: return .secondary
        }
    }

    private var iconName: String {
        switch wakeup.status {
        case .active: return "clock.badge.checkmark"
        case .fired: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .expired: return "clock.badge.exclamationmark"
        case .cancelled: return "slash.circle"
        }
    }

    private var detailText: String? {
        switch wakeup.status {
        case .active:
            var parts = [wakeup.scheduleSummary()]
            if let note = wakeup.lastCheckNote, !note.isEmpty {
                parts.append(note)
            }
            return parts.joined(separator: " · ")
        case .failed:
            if let err = wakeup.lastError, !err.isEmpty {
                return err
            }
            return wakeup.endReason
        case .fired, .expired, .cancelled:
            if let reason = wakeup.endReason, !reason.isEmpty {
                return reason
            }
            if let note = wakeup.lastCheckNote, !note.isEmpty {
                return note
            }
            return nil
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: iconName)
                .font(.caption)
                .foregroundStyle(tint)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(wakeup.status.localizedLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(tint.opacity(0.12), in: Capsule())

                    Text(wakeup.title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(wakeup.status == .active ? .primary : .secondary)
                        .lineLimit(1)
                }

                if let detailText, !detailText.isEmpty {
                    Text(detailText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)

            if wakeup.status == .active {
                if isMutating {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Button("取消") {
                        onCancel()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            } else if wakeup.status == .failed {
                if isMutating {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Button("重试") {
                        onRetry()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: 520, alignment: .leading)
        .background(
            wakeup.status == .active ? tint.opacity(0.06) : Color.primary.opacity(0.03),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    wakeup.status == .active ? tint.opacity(0.22) : Color.primary.opacity(0.08),
                    lineWidth: 0.75
                )
        )
    }
}

/// Compact summary strip shown at the top of a Direct Chat only when an active wakeup's
/// source message is outside the currently loaded message window.
private struct UnanchoredWakeupsStrip: View {
    let wakeups: [ChatWakeupItem]
    let isMutating: (String) -> Bool
    let onCancel: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(wakeups) { wakeup in
                HStack(spacing: 8) {
                    Image(systemName: "clock.badge.checkmark")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)

                    Text("等待回调 · \(wakeup.title)")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)

                    Text(wakeup.scheduleSummary())
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    if isMutating(wakeup.id) {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Button("取消") {
                            onCancel(wakeup.id)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.05))
    }
}

// MARK: - In-Conversation Search Bar

private struct ConversationSearchBar: View {
    let counterText: String
    let hasMatches: Bool
    let focusRequestToken: Int
    let resetToken: Int
    let onCommittedQuery: (String) -> Void
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onDismiss: () -> Void

    @State private var draftQuery = ""
    @State private var isComposing = false
    @State private var debounceTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ConversationSearchField(
                    text: $draftQuery,
                    focusRequestToken: focusRequestToken,
                    onSubmit: onNext,
                    onEscape: onDismiss,
                    onShiftSubmit: onPrevious,
                    onComposingChange: { composing in
                        isComposing = composing
                        if !composing {
                            scheduleCommit()
                        }
                    }
                )
                .frame(minHeight: 18)

                if !draftQuery.isEmpty {
                    Button {
                        draftQuery = ""
                        debounceTask?.cancel()
                        onCommittedQuery("")
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除关键词")
                }
            }
            .padding(.horizontal, 8)
            #if os(iOS)
            .padding(.vertical, 6)
            #else
            .padding(.vertical, 5)
            #endif
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

            Text(counterText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(hasMatches ? Color.primary : Color.secondary)
                .frame(minWidth: 42, alignment: .center)
                .accessibilityLabel("匹配结果 \(counterText)")

            HStack(spacing: 2) {
                Button(action: onPrevious) {
                    Image(systemName: "chevron.up")
                        .font(.caption.weight(.semibold))
                        #if os(iOS)
                        .frame(width: 32, height: 32)
                        #else
                        .frame(width: 24, height: 24)
                        #endif
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!hasMatches)
                .accessibilityLabel("上一条")
                #if os(macOS)
                .help("上一条 (⇧↩)")
                #endif

                Button(action: onNext) {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        #if os(iOS)
                        .frame(width: 32, height: 32)
                        #else
                        .frame(width: 24, height: 24)
                        #endif
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!hasMatches)
                .accessibilityLabel("下一条")
                #if os(macOS)
                .help("下一条 (↩)")
                #endif
            }
            .padding(.horizontal, 2)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    #if os(iOS)
                    .frame(width: 32, height: 32)
                    #else
                    .frame(width: 24, height: 24)
                    #endif
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭搜索")
            #if os(macOS)
            .help("关闭搜索 (Esc)")
            #endif
        }
        .padding(.horizontal, ChatLayoutMetrics.horizontalPadding)
        .padding(.vertical, 6)
        #if os(iOS)
        .background(Color(.secondarySystemBackground))
        #else
        .background(.bar)
        #endif
        .onChange(of: draftQuery) { _, _ in
            scheduleCommit()
        }
        .onChange(of: resetToken) { _, _ in
            draftQuery = ""
            debounceTask?.cancel()
        }
        .onDisappear {
            debounceTask?.cancel()
        }
    }

    private func scheduleCommit() {
        debounceTask?.cancel()
        guard !isComposing else { return }
        let snapshot = draftQuery
        debounceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, !isComposing else { return }
            onCommittedQuery(snapshot)
        }
    }
}

private struct IssueCommentThreadHeader: View {
    let thread: IssueCommentThread
    let agent: AgentContact?
    let onReply: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if thread.initiatorIsAgent {
                AgentAvatarView(
                    symbol: agent?.avatarSymbol ?? "sparkles",
                    size: 16,
                    avatarUrl: agent?.avatarUrl,
                    avatarEmoji: agent?.avatarEmoji,
                    agent: agent,
                    enableHoverCard: false
                )
                Text(thread.initiatorName ?? agent?.name ?? "Agent")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            } else {
                Text("讨论")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("回复此 Thread", action: onReply)
                .font(.caption)
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
        }
        .padding(.horizontal, 4)
    }
}

private struct IssueReplyTargetBanner: View {
    let target: IssueReplyTarget
    let threads: [IssueCommentThread]
    let onSelect: (IssueReplyTarget) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(bannerText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 8)
            Menu {
                ForEach(threads) { thread in
                    Button(threadMenuTitle(thread)) {
                        onSelect(.thread(rootCommentId: thread.rootCommentId))
                    }
                }
                Divider()
                Button("新建 Thread") {
                    onSelect(.newThread)
                }
            } label: {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption)
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel("切换回复目标")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.06))
    }

    private var bannerText: String {
        switch target {
        case .newThread:
            return "＋ 新建 Thread（不会自动触发 Agent，如需触发请 @ 提及 Agent）"
        case .thread(let root):
            guard let thread = threads.first(where: { $0.rootCommentId == root }) else {
                return "↩ 回复此 Thread"
            }
            if thread.initiatorIsAgent {
                let name = thread.initiatorName ?? "Agent"
                return "↩ 回复 \(name) 的 Thread（发送后将触发 \(name)）"
            }
            return "↩ 回复讨论 Thread（发送后不会自动触发 Agent）"
        }
    }

    private func threadMenuTitle(_ thread: IssueCommentThread) -> String {
        if thread.initiatorIsAgent {
            return "回复 \(thread.initiatorName ?? "Agent") 的 Thread"
        }
        return "回复讨论 Thread"
    }
}

// MARK: - Conversation Outline (macOS Minimap + Floating Overlay & Shared Tree)

#if os(macOS)
/// Slim right-edge vertical tick bar showing outline structure and current scroll position,
/// with a wider accent tick for the active node and one-click toggle for the floating card.
private struct ConversationOutlineMinimapBar: View {
    let outline: ConversationOutline
    let activity: OutlineScrollActivity
    let isOverlayExpanded: Bool
    let onToggleOverlay: () -> Void
    let onHoverChanged: (Bool) -> Void
    let onSelectNode: (UUID) -> Void

    @State private var isHovered = false
    @State private var hoveredTickId: UUID?

    private func displayedTicks(activeNodeId: UUID?) -> [ConversationOutlineTick] {
        // Keep the minimap crisp even in very long sessions by sampling evenly if > 44 ticks,
        // always retaining the active tick.
        let all = outline.ticks
        guard all.count > 44 else { return all }
        let stride = max(1, all.count / 40)
        var picked: [ConversationOutlineTick] = []
        picked.reserveCapacity(44)
        for (idx, tick) in all.enumerated() {
            if idx == 0 || idx == all.count - 1 || idx.isMultiple(of: stride) || tick.messageId == activeNodeId {
                picked.append(tick)
            }
        }
        return picked
    }

    var body: some View {
        let activeNodeId = activity.activeNodeId
        VStack(spacing: 6) {
            Button(action: onToggleOverlay) {
                Image(systemName: isOverlayExpanded ? "chevron.right" : "list.bullet.indent")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isOverlayExpanded ? Color.accentColor : Color.secondary)
                    .frame(width: 20, height: 20)
                    .background(
                        isOverlayExpanded ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06),
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .help(isOverlayExpanded ? "收起会话目录" : "展开会话目录")

            VStack(alignment: .trailing, spacing: 4) {
                ForEach(displayedTicks(activeNodeId: activeNodeId)) { tick in
                    let isActive = tick.messageId == activeNodeId
                    let isTickHovered = hoveredTickId == tick.messageId
                    let tickWidth: CGFloat = isActive
                        ? 16
                        : (tick.isParent ? (isHovered ? 13 : 11) : (isHovered ? 9 : 6))
                    let tickHeight: CGFloat = isActive ? 2.5 : (tick.isParent ? 2.0 : 1.5)

                    Button {
                        onSelectNode(tick.messageId)
                    } label: {
                        HStack(spacing: 0) {
                            Spacer(minLength: 0)
                            Capsule()
                                .fill(
                                    isActive
                                        ? Color.accentColor
                                        : (isTickHovered
                                            ? Color.accentColor.opacity(0.75)
                                            : (tick.isParent ? Color.primary.opacity(0.42) : Color.secondary.opacity(0.32)))
                                )
                                .frame(width: tickWidth, height: tickHeight)
                        }
                        .frame(width: 20, height: 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        if hovering {
                            hoveredTickId = tick.messageId
                        } else if hoveredTickId == tick.messageId {
                            hoveredTickId = nil
                        }
                    }
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 2)
            .background(
                (isHovered || isOverlayExpanded) ? Color.primary.opacity(0.05) : Color.clear,
                in: Capsule()
            )
            .onTapGesture {
                if !isOverlayExpanded {
                    onToggleOverlay()
                }
            }
        }
        .padding(.vertical, 4)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovered = hovering
            }
            onHoverChanged(hovering)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("会话目录刻度条")
    }
}

/// Right-side floating overlay card for 「会话目录」 on macOS that overlays cleanly without
/// squeezing the main message timeline width.
private struct ConversationOutlineFloatingCard: View {
    let outline: ConversationOutline
    let items: [TOCItem]
    let outlineActivity: OutlineScrollActivity
    let onSelectNode: (UUID) -> Void
    let onCollapse: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(outline.sessionTitle.isEmpty ? "会话目录" : outline.sessionTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Button(action: onCollapse) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .help("收起会话目录")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            ConversationOutlineTreeView(
                outline: outline,
                items: items,
                showsHeaderTitle: false,
                initialScrollNodeId: outlineActivity.activeNodeId,
                autoScrollOnAppear: true,
                onSelectNode: onSelectNode
            )
        }
        .frame(width: 296)
        .frame(maxHeight: 460)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        )
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }
}
#endif

/// Structured navigation tree shared by the macOS floating overlay card and the iOS sheet.
/// Rows are precomputed `TOCItem`s in a `VStack` so opening can scroll to a known row.
/// The popover does not observe main-timeline scroll progress or per-character streaming text.
private struct ConversationOutlineTreeView: View {
    let outline: ConversationOutline
    var items: [TOCItem] = []
    var showsHeaderTitle: Bool = true
    var initialScrollNodeId: UUID? = nil
    var autoScrollOnAppear: Bool = false
    let onSelectNode: (UUID) -> Void

    private var resolvedItems: [TOCItem] {
        items.isEmpty ? TOCItemBuilder.items(from: outline) : items
    }

    private var openScrollNodeId: UUID? {
        guard autoScrollOnAppear else { return nil }
        return TOCOpenScrollPolicy.initialNodeId(
            activeNodeId: initialScrollNodeId,
            itemIds: resolvedItems.map(\.messageId)
        )
    }

    private var opensAtLatest: Bool {
        guard autoScrollOnAppear else { return false }
        return TOCOpenScrollPolicy.opensAtLatest(
            activeNodeId: initialScrollNodeId,
            itemIds: resolvedItems.map(\.messageId)
        )
    }

    var body: some View {
        if outline.isEmpty && resolvedItems.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "list.bullet.indent")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text("当前会话暂无可索引的目录节点")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 140)
            .padding()
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    // A plain stack keeps every row identity alive so `scrollTo` can land
                    // on the latest turn. TOC rows are cheap text, unlike timeline Markdown.
                    VStack(alignment: .leading, spacing: 4) {
                        if showsHeaderTitle {
                            Text(outline.sessionTitle.isEmpty ? "会话目录" : outline.sessionTitle)
                                .font(.headline)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .padding(.horizontal, 12)
                                .padding(.top, 8)
                        }

                        ForEach(resolvedItems) { item in
                            ConversationOutlineTOCRow(
                                item: item,
                                onSelectNode: onSelectNode
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .defaultScrollAnchor(opensAtLatest ? .bottom : .top)
                #if os(macOS)
                .background(OutlinePopoverWheelSurface())
                #endif
                .onAppear {
                    scrollOutline(proxy: proxy)
                }
                .task(id: openScrollNodeId) {
                    guard autoScrollOnAppear else { return }
                    for delay in [16, 48, 120] {
                        try? await Task.sleep(for: .milliseconds(delay))
                        scrollOutline(proxy: proxy)
                    }
                }
            }
        }
    }

    private func scrollOutline(proxy: ScrollViewProxy) {
        guard let target = openScrollNodeId else { return }
        proxy.scrollTo(target, anchor: opensAtLatest ? .bottom : .center)
    }
}

#if os(macOS)
/// Dismisses the outline popover on a click that is not over the minimap or the card,
/// including clicks on the sidebar and the conversation canvas.
private struct OutlineOutsideClickCatcher: View {
    let isActive: Bool
    let isHoveringMinimap: Bool
    let isHoveringCard: Bool
    let onDismiss: () -> Void

    var body: some View {
        OutlineOutsideClickMonitor(
            isActive: isActive,
            isHoveringMinimap: isHoveringMinimap,
            isHoveringCard: isHoveringCard,
            onDismiss: onDismiss
        )
        .frame(width: 0, height: 0)
    }
}

private struct OutlineOutsideClickMonitor: NSViewRepresentable {
    var isActive: Bool
    var isHoveringMinimap: Bool
    var isHoveringCard: Bool
    var onDismiss: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.install()
        return NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.isActive = isActive
        context.coordinator.isHoveringMinimap = isHoveringMinimap
        context.coordinator.isHoveringCard = isHoveringCard
        context.coordinator.onDismiss = onDismiss
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator {
        var monitor: Any?
        var isActive = false
        var isHoveringMinimap = false
        var isHoveringCard = false
        var onDismiss: () -> Void = {}

        func install() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
                // Local monitors for AppKit mouse events are delivered on the main thread.
                guard let self, self.isActive else { return event }
                if ConversationOutlineHoverPolicy.shouldDismissForOutsideClick(
                    isHoveringMinimap: self.isHoveringMinimap,
                    isHoveringCard: self.isHoveringCard
                ) {
                    self.onDismiss()
                }
                return event
            }
        }

        func stop() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
            monitor = nil
        }

        deinit {
            stop()
        }
    }
}

/// Ensures wheel / trackpad events over the outline card scroll the card list,
/// even when the timeline `NSScrollView` would otherwise claim the gesture.
private struct OutlinePopoverWheelSurface: NSViewRepresentable {
    func makeNSView(context: Context) -> OutlinePopoverWheelView {
        OutlinePopoverWheelView()
    }

    func updateNSView(_ nsView: OutlinePopoverWheelView, context: Context) {}

    static func dismantleNSView(_ nsView: OutlinePopoverWheelView, coordinator: ()) {
        nsView.stop()
    }
}

private final class OutlinePopoverWheelView: NSView {
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            let local = self.convert(event.locationInWindow, from: nil)
            guard self.bounds.contains(local) else { return event }
            guard let scrollView = self.enclosingOutlineScrollView() else { return event }
            scrollView.scrollWheel(with: event)
            return nil
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
    }

    private func enclosingOutlineScrollView() -> NSScrollView? {
        var current: NSView? = superview
        while let view = current {
            if let scrollView = view as? NSScrollView {
                return scrollView
            }
            current = view.superview
        }
        return nil
    }

    deinit {
        stop()
    }
}
#endif

private struct ConversationOutlineTOCRow: View {
    let item: TOCItem
    let onSelectNode: (UUID) -> Void

    var body: some View {
        Button {
            onSelectNode(item.messageId)
        } label: {
            HStack(alignment: .center, spacing: 8) {
                if let avatar = item.avatar, !item.isParent {
                    ConversationOutlineMiniAvatar(avatar: avatar, size: 16)
                }

                Text(item.summary)
                    .font(item.isParent ? .callout : .caption)
                    .fontWeight(item.isParent ? .medium : .regular)
                    .foregroundStyle(item.isParent ? Color.primary : Color.secondary)
                    .lineLimit(item.isParent ? 2 : 1)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if item.isParent, !item.participantAvatars.isEmpty {
                    ConversationOutlineAvatarCluster(avatars: item.participantAvatars)
                } else if !item.relativeTimeText.isEmpty, !item.isParent {
                    Text(item.relativeTimeText)
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(Color.secondary.opacity(0.75))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, item.isParent ? 6 : 5)
            .padding(.leading, CGFloat(item.indentLevel) * 14)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .id(item.messageId)
    }
}

private struct ConversationOutlineAvatarCluster: View {
    let avatars: [ConversationOutlineAvatar]

    var body: some View {
        HStack(spacing: -5) {
            ForEach(avatars.prefix(4)) { avatar in
                ConversationOutlineMiniAvatar(avatar: avatar, size: 18)
                    .overlay(
                        Circle()
                            .stroke(.background, lineWidth: 1.2)
                    )
            }
        }
        .fixedSize()
    }
}

private struct ConversationOutlineMiniAvatar: View {
    let avatar: ConversationOutlineAvatar
    let size: CGFloat

    var body: some View {
        if avatar.isUser {
            Image(systemName: avatar.symbol)
                .font(.system(size: size * 0.5, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Color.accentColor.opacity(0.85), in: Circle())
        } else {
            AgentAvatarView(
                symbol: avatar.symbol,
                status: nil,
                size: size,
                tint: .accentColor,
                avatarUrl: avatar.avatarUrl,
                avatarEmoji: avatar.avatarEmoji,
                agent: nil,
                enableHoverCard: false
            )
        }
    }
}

#Preview("ConversationView") {
    let stores = PreviewStores()
    NavigationStack {
        if let thread = stores.chatStore.threads.first {
            ConversationView(
                thread: thread,
                chatStore: stores.chatStore,
                agentStore: stores.agentStore,
                router: MainShellRouter()
            )
            .environment(WebhookStore(persistence: InMemoryWebhookConfigStore(), allowsLocalServer: false))
        }
    }
    .frame(minWidth: 420, minHeight: 600)
}
