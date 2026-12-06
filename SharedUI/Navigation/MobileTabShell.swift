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

    @State private var isShowingSettings = false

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
                    .navigationTitle("审批收件箱")
                    .toolbar {
                        settingsButtonItem
                        statusPillItem
                    }
            }
            .tabItem {
                Label("审批收件箱", systemImage: "tray.full")
            }
            .tag(MainTab.inbox)
            .badge(chatStore.pendingReviewCount)
        }
        .fullScreenCover(item: $router.diffSheetContext) { context in
            DiffSheetView(context: context, chatStore: chatStore)
        }
        .sheet(isPresented: $isShowingSettings) {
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
                                isShowingSettings = false
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Chats tab

    @ViewBuilder
    private var chatsTab: some View {
        if isCompact {
            NavigationStack(path: $router.chatPath) {
                CompactChatListView(chatStore: chatStore, agentStore: agentStore)
                    .navigationTitle("消息")
                    .toolbar {
                        settingsButtonItem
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
                    workspace: workspace,
                    localRuntimeId: localRuntimeId
                )
                .navigationTitle("消息")
                .toolbar {
                    settingsButtonItem
                }
            } detail: {
                NavigationStack {
                    conversation(for: chatStore.selectedThreadId)
                }
            }
        }
    }

    @ViewBuilder
    private func conversation(for threadId: String?) -> some View {
        if chatStore.isSwitchingWorkspace {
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
        } else {
            ContentUnavailableView("选择一个会话", systemImage: "bubble.left.and.bubble.right")
        }
    }

    @ToolbarContentBuilder
    private var settingsButtonItem: some ToolbarContent {
        if coordinator != nil {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    isShowingSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("服务器与连接设置")
            }
        }
    }

    private var statusPillItem: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            StatusPillView(
                onlineRuntimeCount: runtimeStore.onlineRuntimeCount,
                totalRuntimeCount: runtimeStore.runtimes.count,
                pendingReviewCount: chatStore.pendingReviewCount
            ) {
                router.selectedTab = .inbox
            }
        }
    }
}

/// Compact Chats list: filter bar + search, pinned Lead Agent, prioritized Issue tasks,
/// direct chats, and Squad chats.
private struct CompactChatListView: View {
    let chatStore: ChatStore
    let agentStore: AgentStore

    @State private var filter: SidebarThreadFilter = .all
    @State private var searchText: String = ""
    @State private var isLeadsExpanded: Bool = true
    @State private var isIssuesExpanded: Bool = true
    @State private var isAgentsExpanded: Bool = true
    @State private var isSquadsExpanded: Bool = true

    private func needsAttention(_ thread: ChatThread) -> Bool {
        chatStore.threadRequiresDecision(thread.id)
    }

    private var activeFilterBinding: Binding<SidebarThreadFilter> {
        Binding(
            get: { chatStore.isThreadListDecisionsOnly ? .decisions : filter },
            set: { newValue in
                if newValue == .decisions {
                    chatStore.isThreadListDecisionsOnly = true
                    filter = .decisions
                } else {
                    chatStore.isThreadListDecisionsOnly = false
                    filter = newValue
                }
            }
        )
    }

    var body: some View {
        let lookup: (String) -> AgentContact? = { agentStore.agent(withId: $0) }
        let primaryLeadId = chatStore.primaryLeadThreadId
        let activeFilter = chatStore.isThreadListDecisionsOnly ? SidebarThreadFilter.decisions : filter
        let allGroups = ThreadGroups(
            threads: chatStore.threads,
            primaryLeadThreadId: primaryLeadId,
            agentLookup: lookup,
            isAttentionIssue: needsAttention,
            requiresDecision: needsAttention
        )
        let hasActiveQuery = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || chatStore.isThreadListDecisionsOnly
        let groups = hasActiveQuery
            ? ThreadGroups(
                threads: chatStore.threads,
                searchText: searchText,
                decisionsOnly: chatStore.isThreadListDecisionsOnly,
                primaryLeadThreadId: primaryLeadId,
                agentLookup: lookup,
                isAttentionIssue: needsAttention,
                requiresDecision: needsAttention
            )
            : allGroups
        let attentionIssueCount = allGroups.issues.filter(needsAttention).count
        let pendingDecisionCount = chatStore.pendingDecisionCount
        let showFullLoading = chatStore.isSwitchingWorkspace
            || ((chatStore.isLoading || chatStore.isLoadingThreads) && chatStore.threads.isEmpty)

        VStack(spacing: 0) {
            VStack(spacing: 8) {
                SidebarFilterBar(
                    selection: activeFilterBinding,
                    totalCount: allGroups.totalCount,
                    pendingDecisionCount: pendingDecisionCount,
                    issueCount: allGroups.issues.count,
                    attentionIssueCount: attentionIssueCount,
                    chatCount: allGroups.chatCount
                )
                SidebarSearchField(text: $searchText)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)

            Divider()

            if showFullLoading {
                SidebarLoadingStateView(
                    message: chatStore.isSwitchingWorkspace ? "正在切换 Workspace…" : "正在加载会话列表…"
                )
            } else {
                List {
                    if activeFilter != .issues, !groups.leads.isEmpty {
                        Section {
                            if activeFilter == .chats || activeFilter == .decisions || isLeadsExpanded {
                                ForEach(groups.leads) { lead in
                                    link(to: lead, isPinned: true)
                                }
                            }
                        } header: {
                            CollapsibleSidebarSectionHeader(
                                title: "主调度",
                                count: groups.leads.count,
                                attentionCount: chatStore.leadOnlyPendingDecisionCount,
                                attentionLabel: "待决策",
                                isCollapsible: activeFilter == .all && groups.leads.count > 1,
                                isExpanded: $isLeadsExpanded
                            )
                        }
                    }

                    if activeFilter != .chats, !groups.issues.isEmpty {
                        Section {
                            if activeFilter == .issues || activeFilter == .decisions || isIssuesExpanded {
                                ForEach(groups.issues) { thread in
                                    link(to: thread)
                                }
                            }
                        } header: {
                            CollapsibleSidebarSectionHeader(
                                title: "Issue 任务",
                                count: groups.issues.count,
                                attentionCount: attentionIssueCount,
                                isCollapsible: activeFilter == .all,
                                isExpanded: $isIssuesExpanded
                            )
                        }
                    }

                    if activeFilter != .issues, !groups.agents.isEmpty {
                        Section {
                            if activeFilter == .chats || activeFilter == .decisions || isAgentsExpanded {
                                ForEach(groups.agents) { thread in
                                    link(to: thread)
                                }
                            }
                        } header: {
                            CollapsibleSidebarSectionHeader(
                                title: "Agent 会话",
                                count: groups.agents.count,
                                attentionCount: 0,
                                isCollapsible: activeFilter == .all,
                                isExpanded: $isAgentsExpanded
                            )
                        }
                    }

                    if activeFilter != .issues, !groups.squads.isEmpty {
                        Section {
                            if activeFilter == .chats || activeFilter == .decisions || isSquadsExpanded {
                                ForEach(groups.squads) { thread in
                                    link(to: thread)
                                }
                            }
                        } header: {
                            CollapsibleSidebarSectionHeader(
                                title: "Squad 群聊",
                                count: groups.squads.count,
                                attentionCount: 0,
                                isCollapsible: activeFilter == .all,
                                isExpanded: $isSquadsExpanded
                            )
                        }
                    }
                }
                .clipped()
                .overlay {
                    let isEmptyFiltered: Bool = {
                        switch activeFilter {
                        case .all, .decisions: return groups.totalCount == 0
                        case .issues: return groups.issues.isEmpty
                        case .chats: return groups.chatCount == 0
                        }
                    }()
                    if isEmptyFiltered {
                        SidebarEmptyFilterState(
                            filter: activeFilter,
                            decisionsOnly: chatStore.isThreadListDecisionsOnly,
                            hasSearchText: !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ) {
                            searchText = ""
                            filter = .all
                            chatStore.isThreadListDecisionsOnly = false
                        }
                    }
                }
            }
        }
    }

    private func link(to thread: ChatThread, isPinned: Bool = false) -> some View {
        NavigationLink(value: thread.id) {
            ThreadRowView(thread: thread, chatStore: chatStore, agentStore: agentStore, isPinned: isPinned)
        }
    }
}
#endif
