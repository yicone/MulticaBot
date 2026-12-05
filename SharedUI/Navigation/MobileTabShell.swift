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
                CompactChatListView(chatStore: chatStore)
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
        if let thread = chatStore.threads.first(where: { $0.id == threadId }) {
            ConversationView(thread: thread, chatStore: chatStore, agentStore: agentStore, router: router)
                .id(thread.id)
                .toolbar { statusPillItem }
                // Chat-first on compact width: a pushed conversation gives the tab bar's
                // room to the message flow and composer, as messaging apps do.
                .toolbar(isCompact ? .hidden : .automatic, for: .tabBar)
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

/// Compact Chats list: pinned Lead Agent, direct chats, active/in-review Issues, and Squad chats.
private struct CompactChatListView: View {
    let chatStore: ChatStore

    var body: some View {
        let groups = ThreadGroups(threads: chatStore.threads)

        List {
            if let lead = groups.lead {
                Section("总调度") {
                    link(to: lead, isPinned: true)
                }
            }

            if !groups.agents.isEmpty {
                Section("Agent 会话") {
                    ForEach(groups.agents) { thread in
                        link(to: thread)
                    }
                }
            }

            if !groups.issues.isEmpty {
                Section("Issue 任务") {
                    ForEach(groups.issues) { thread in
                        link(to: thread)
                    }
                }
            }

            if !groups.squads.isEmpty {
                Section("Squad 群聊") {
                    ForEach(groups.squads) { thread in
                        link(to: thread)
                    }
                }
            }
        }
        .overlay {
            if chatStore.threads.isEmpty {
                if chatStore.isLoading {
                    ProgressView()
                } else {
                    ContentUnavailableView("暂无会话", systemImage: "bubble.left.and.bubble.right")
                }
            }
        }
    }

    private func link(to thread: ChatThread, isPinned: Bool = false) -> some View {
        NavigationLink(value: thread.id) {
            ThreadRowView(thread: thread, chatStore: chatStore, isPinned: isPinned)
        }
    }
}
#endif
