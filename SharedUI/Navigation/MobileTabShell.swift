#if os(iOS)
import SwiftUI
import MulticaCore

/// iOS shell (SPEC.md §4.1): three bottom tabs plus the compact status pill and Settings sheet.
///
/// Compact width pushes conversations on a stack. Regular width (iPad) keeps the tabs and
/// turns the Chats tab into a sidebar + conversation split; diffs stay full-screen sheets.
struct MobileTabShell: View {
    let chatStore: ChatStore
    let agentStore: AgentStore
    let runtimeStore: RuntimeStore
    let coordinator: MulticaSyncCoordinator?
    @Bindable var router: MainShellRouter
    let workspace: WorkspaceSwitcherModel
    let localRuntimeId: String?
    let isCompact: Bool
    var onProfilesChanged: (() -> Void)?
    var pinnedSessions: PinnedSessionSidebarModel? = nil

    var body: some View {
        TabView(selection: $router.selectedTab) {
            chatsTab
                .tabItem {
                    Label("消息", systemImage: "bubble.left.and.bubble.right")
                }
                .tag(MainTab.chats)

            NavigationStack {
                AgentsRuntimesView(agentStore: agentStore, runtimeStore: runtimeStore)
                    .navigationTitle("团队与算力")
                    .toolbar {
                        settingsButtonItem
                        statusPillItem
                    }
            }
            .tabItem {
                Label("团队与算力", systemImage: "cpu")
            }
            .tag(MainTab.agents)

            NavigationStack {
                ReviewInboxView(chatStore: chatStore, agentStore: agentStore, router: router)
                    .navigationTitle("待决策")
                    .toolbar {
                        settingsButtonItem
                        statusPillItem
                    }
            }
            .tabItem {
                Label("待决策", systemImage: "scope")
            }
            .tag(MainTab.inbox)
            .badge(chatStore.pendingDecisionCount)
        }
        .fullScreenCover(item: $router.diffSheetContext) { context in
            DiffSheetView(context: context, chatStore: chatStore)
        }
        .sheet(isPresented: $router.isShowingSettings) {
            if let coordinator {
                NavigationStack {
                    ConnectionSettingsView(
                        coordinator: coordinator,
                        onProfilesChanged: onProfilesChanged
                    )
                    .navigationTitle("服务器与连接")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") {
                                router.isShowingSettings = false
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: router.chatPath) { _, newPath in
            // When the user pops back to the compact chat list, clear `selectedThreadId` so
            // unread counters and foreground notification suppression reflect that no thread
            // is actively open.
            if isCompact && newPath.isEmpty && chatStore.selectedThreadId != nil {
                chatStore.selectedThreadId = nil
            }
        }
    }

    private var workspaceWithSettings: WorkspaceSwitcherModel {
        if coordinator != nil {
            return workspace.withSettingsHandler {
                router.isShowingSettings = true
            }
        }
        return workspace
    }

    // MARK: - Chats tab

    @ViewBuilder
    private var chatsTab: some View {
        if isCompact {
            NavigationStack(path: $router.chatPath) {
                CompactChatListView(
                    chatStore: chatStore,
                    agentStore: agentStore,
                    workspace: workspaceWithSettings,
                    pinnedSessions: pinnedSessions,
                    onDismissWorkspaceError: { coordinator?.clearWorkspaceSwitchError() },
                    onNewAgentSession: { router.presentNewSessionSheet() }
                )
                    .navigationTitle("消息")
                    .toolbar {
                        settingsButtonItem
                        newSessionButtonItem
                        statusPillItem
                    }
                    .navigationDestination(for: String.self) { threadId in
                        conversation(for: threadId)
                    }
            }
        } else {
            NavigationSplitView {
                SidebarView(
                    chatStore: chatStore,
                    agentStore: agentStore,
                    runtimeStore: runtimeStore,
                    workspace: workspaceWithSettings,
                    localRuntimeId: localRuntimeId,
                    isPendingDecisionsSelected: router.isShowingPendingDecisions,
                    onSelectPendingDecisions: {
                        router.isShowingPendingDecisions = true
                    },
                    onSelectThread: { _ in
                        router.isShowingPendingDecisions = false
                    },
                    onNewAgentSession: {
                        router.presentNewSessionSheet()
                    },
                    pinnedSessions: pinnedSessions
                )
                .navigationTitle("消息")
                .toolbar {
                    settingsButtonItem
                    newSessionButtonItem
                }
            } detail: {
                NavigationStack {
                    if router.isShowingPendingDecisions {
                        ReviewInboxView(chatStore: chatStore, agentStore: agentStore, router: router)
                    } else {
                        conversation(for: chatStore.selectedThreadId)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func conversation(for threadId: String?) -> some View {
        if WorkspaceSwitchPresentation.blocksDetail(
            isSwitchingWorkspace: chatStore.isSwitchingWorkspace,
            hasThreads: !chatStore.threads.isEmpty,
            hasSelectedThread: chatStore.threads.contains(where: { $0.id == threadId })
        ) {
            VStack(spacing: 10) {
                ProgressView()
                Text("正在切换 Workspace…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let thread = chatStore.threads.first(where: { $0.id == threadId }) {
            ConversationView(thread: thread, chatStore: chatStore, agentStore: agentStore, router: router)
                .id(thread.id)
                .toolbar { statusPillItem }
                // Chat-first on compact width: a pushed conversation gives the tab bar's
                // room to the message flow and composer, as messaging apps do.
                .toolbar(isCompact ? .hidden : .automatic, for: .tabBar)
        } else if chatStore.isLoading || chatStore.isLoadingThreads {
            VStack(spacing: 10) {
                ProgressView()
                Text("正在加载会话…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if threadId == nil, let pinnedSessions, let stale = pinnedSessions.navigator.stalePin {
            PinnedSessionUnavailablePrompt(
                pin: stale,
                reason: pinnedSessions.navigator.staleReason ?? .sessionMissing,
                onUnpin: pinnedSessions.onUnpinStale,
                onDismiss: pinnedSessions.onDismissStale
            )
        } else {
            ContentUnavailableView("选择一个会话", systemImage: "bubble.left.and.bubble.right")
        }
    }

    @ToolbarContentBuilder
    private var settingsButtonItem: some ToolbarContent {
        if coordinator != nil {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    router.isShowingSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("服务器与连接设置")
            }
        }
    }

    private var newSessionButtonItem: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                router.presentNewSessionSheet()
            } label: {
                Image(systemName: "square.and.pencil")
            }
            .accessibilityLabel("新建 Agent 会话")
        }
    }

    private var statusPillItem: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            StatusPillView(
                onlineRuntimeCount: runtimeStore.onlineRuntimeCount,
                totalRuntimeCount: runtimeStore.runtimes.count,
                pendingReviewCount: chatStore.pendingDecisionCount
            ) {
                router.selectedTab = .inbox
            }
        }
    }
}

/// Compact Chats list: top Workspace switcher + filter bar + search, unified 「Agent 会话」
/// (pinned first), prioritized Issue tasks, and Squad chats.
private struct CompactChatListView: View {
    let chatStore: ChatStore
    let agentStore: AgentStore
    let workspace: WorkspaceSwitcherModel
    var pinnedSessions: PinnedSessionSidebarModel? = nil
    let onDismissWorkspaceError: () -> Void
    let onNewAgentSession: () -> Void

    @State private var filter: SidebarThreadFilter = .all
    @State private var searchText: String = ""
    @State private var isAgentsExpanded: Bool = true
    @State private var isIssuesExpanded: Bool = true
    @State private var isSquadsExpanded: Bool = true
    @Environment(\.manualThreadListRefresh) private var manualThreadListRefresh

    private func needsAttention(_ thread: ChatThread) -> Bool {
        chatStore.threadRequiresDecision(thread.id)
    }

    var body: some View {
        let lookup: (String) -> AgentContact? = { agentStore.agent(withId: $0) }
        let allGroups = ThreadGroups(
            threads: chatStore.threads,
            agentLookup: lookup,
            isAttentionIssue: needsAttention
        )
        let hasActiveQuery = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let groups = hasActiveQuery
            ? ThreadGroups(
                threads: chatStore.threads,
                searchText: searchText,
                agentLookup: lookup,
                isAttentionIssue: needsAttention
            )
            : allGroups
        let attentionIssueCount = allGroups.issues.filter(needsAttention).count
        let attentionAgentCount = allGroups.agents.filter(needsAttention).count
        let showFullLoading = WorkspaceSwitchPresentation.blocksSidebar(
            isSwitchingWorkspace: chatStore.isSwitchingWorkspace,
            isLoadingThreads: chatStore.isLoading || chatStore.isLoadingThreads,
            hasThreads: !chatStore.threads.isEmpty
        )

        VStack(spacing: 0) {
            VStack(spacing: 8) {
                WorkspaceSwitcherView(
                    workspace: workspace,
                    mode: chatStore.mode,
                    isSyncing: chatStore.isSwitchingWorkspace || chatStore.isLoadingThreads
                )

                if let error = workspace.errorMessage, !error.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Button {
                            onDismissWorkspaceError()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("关闭错误提示")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                }

                if let pinnedSessions,
                   !pinnedSessions.store.sessions.isEmpty || pinnedSessions.navigator.stalePin != nil {
                    PinnedSessionsHeaderSection(
                        model: pinnedSessions,
                        liveThreadForPin: { pin in
                            chatStore.threads.first { $0.id == pin.sessionId }
                        }
                    ) { pin in
                        let liveThread = chatStore.threads.first { $0.id == pin.sessionId }
                        return PinnedSessionBadgeResolver.resolve(
                            pin: pin,
                            activeWorkspaceId: pinnedSessions.activeWorkspaceId,
                            liveThread: liveThread,
                            liveBadge: liveThread.map { chatStore.pinnedBadgeSnapshot(for: $0) }
                        )
                    }
                }

                SidebarFilterBar(
                    selection: $filter,
                    totalCount: allGroups.totalCount,
                    issueCount: allGroups.issues.count,
                    chatCount: allGroups.chatCount
                )
                SidebarSearchField(text: $searchText)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.systemGroupedBackground))

            Divider()

            if showFullLoading {
                SidebarLoadingStateView(
                    message: chatStore.isSwitchingWorkspace ? "正在切换 Workspace…" : "正在加载会话列表…"
                )
            } else {
                List {
                    if filter != .issues, (!groups.agents.isEmpty || !hasActiveQuery) {
                        Section {
                            if filter == .chats || isAgentsExpanded {
                                ForEach(groups.agents) { thread in
                                    link(to: thread, isPinned: thread.isPinned)
                                        .modifier(ThreadPinSwipeModifier(control: pinnedSessions?.localPinControl(for: thread)))
                                }
                            }
                        } header: {
                            CollapsibleSidebarSectionHeader(
                                title: "Agent 会话",
                                count: groups.agents.count,
                                attentionCount: attentionAgentCount,
                                isCollapsible: filter == .all,
                                isExpanded: $isAgentsExpanded,
                                trailingActionSymbol: "plus.circle",
                                trailingActionLabel: "新建 Agent 会话",
                                onTrailingAction: onNewAgentSession
                            )
                        }
                    }

                    if filter != .chats, !groups.issues.isEmpty {
                        Section {
                            if filter == .issues || isIssuesExpanded {
                                ForEach(groups.issues) { thread in
                                    link(to: thread)
                                        .modifier(ThreadPinSwipeModifier(control: pinnedSessions?.localPinControl(for: thread)))
                                }
                            }
                        } header: {
                            CollapsibleSidebarSectionHeader(
                                title: "Issue 任务",
                                count: groups.issues.count,
                                attentionCount: attentionIssueCount,
                                isCollapsible: filter == .all,
                                isExpanded: $isIssuesExpanded
                            )
                        }
                    }

                    if filter != .issues, !groups.squads.isEmpty {
                        Section {
                            if filter == .chats || isSquadsExpanded {
                                ForEach(groups.squads) { thread in
                                    link(to: thread, isPinned: thread.isPinned)
                                        .modifier(ThreadPinSwipeModifier(control: pinnedSessions?.localPinControl(for: thread)))
                                }
                            }
                        } header: {
                            CollapsibleSidebarSectionHeader(
                                title: "Squad 群聊",
                                count: groups.squads.count,
                                attentionCount: 0,
                                isCollapsible: filter == .all,
                                isExpanded: $isSquadsExpanded
                            )
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    if let refresh = manualThreadListRefresh {
                        await refresh()
                    }
                }
                .id(filter)
                .contentMargins(.top, 8, for: .scrollContent)
                .clipped()
                .overlay {
                    let isEmptyFiltered: Bool = {
                        switch filter {
                        case .all: return groups.totalCount == 0
                        case .issues: return groups.issues.isEmpty
                        case .chats: return groups.chatCount == 0
                        }
                    }()
                    if isEmptyFiltered {
                        SidebarEmptyFilterState(
                            filter: filter,
                            hasSearchText: !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ) {
                            searchText = ""
                            filter = .all
                        }
                    }
                }
            }
        }
    }

    private func link(to thread: ChatThread, isPinned: Bool = false) -> some View {
        NavigationLink(value: thread.id) {
            ThreadRowView(
                thread: thread,
                chatStore: chatStore,
                agentStore: agentStore,
                isPinned: isPinned,
                localPin: pinnedSessions?.localPinControl(for: thread)
            )
        }
    }
}
#endif
