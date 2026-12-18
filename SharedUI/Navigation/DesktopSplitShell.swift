#if os(macOS)
import SwiftUI
import MulticaCore

/// macOS shell (SPEC.md §4.1): sidebar, chat, and a collapsible trailing Inspector.
///
/// The Inspector uses `.inspector` on the chat column rather than a third
/// `NavigationSplitView` column, because a split view's trailing column cannot collapse
/// on macOS. Opening it resizes the chat column instead of covering it.
struct DesktopSplitShell: View {
    let chatStore: ChatStore
    let agentStore: AgentStore
    let runtimeStore: RuntimeStore
    @Bindable var router: MainShellRouter
    let workspace: WorkspaceSwitcherModel
    let localRuntimeId: String?
    var pinnedSessions: PinnedSessionSidebarModel? = nil

    @State private var inspectorTab: InspectorTab = .diff

    var body: some View {
        NavigationSplitView {
            SidebarView(
                chatStore: chatStore,
                agentStore: agentStore,
                runtimeStore: runtimeStore,
                workspace: workspace,
                localRuntimeId: localRuntimeId,
                isPendingDecisionsSelected: router.isShowingPendingDecisions,
                onSelectPendingDecisions: {
                    router.showPendingDecisions()
                },
                onSelectThread: { _ in
                    router.isShowingPendingDecisions = false
                },
                onNewAgentSession: {
                    router.presentNewSessionSheet()
                },
                pinnedSessions: pinnedSessions
            )
            .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 320)
        } detail: {
            chatColumn
                .frame(minWidth: 400, minHeight: 480)
                .inspector(isPresented: $router.isInspectorPresented) {
                    inspectorColumn
                        // The ideal width clears `CodeDiffView`'s side-by-side threshold.
                        .inspectorColumnWidth(min: 380, ideal: 640, max: 1000)
                }
                .toolbar {
                    ToolbarItem {
                        Button {
                            router.presentNewSessionSheet()
                        } label: {
                            Label("新建 Agent 会话", systemImage: "square.and.pencil")
                        }
                        .help("新建 Agent 会话 (⌘N)")
                    }
                    ToolbarItem {
                        Button {
                            router.isInspectorPresented.toggle()
                        } label: {
                            Label("检视器", systemImage: "sidebar.trailing")
                        }
                        .help(router.isInspectorPresented ? "收起检视器" : "展开检视器")
                    }
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: router.inspectRequestCount) {
            switch router.inspectorTarget {
            case .run:
                inspectorTab = .terminal
            case .review:
                inspectorTab = .diff
            case nil:
                break
            }
        }
    }

    @ViewBuilder
    private var chatColumn: some View {
        if WorkspaceSwitchPresentation.blocksDetail(
            isSwitchingWorkspace: chatStore.isSwitchingWorkspace,
            hasThreads: !chatStore.threads.isEmpty,
            hasSelectedThread: chatStore.selectedThread != nil
        ) {
            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(.regular)
                Text("正在切换 Workspace…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if router.isShowingPendingDecisions {
            ReviewInboxView(chatStore: chatStore, agentStore: agentStore, router: router)
        } else if let thread = chatStore.selectedThread {
            ConversationView(thread: thread, chatStore: chatStore, agentStore: agentStore, router: router)
                .id(thread.id)
        } else if chatStore.isLoading || chatStore.isLoadingThreads {
            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(.regular)
                Text("正在加载会话…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let pinnedSessions, let stale = pinnedSessions.navigator.stalePin {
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

    private var inspectorColumn: some View {
        DetailInspectorView(
            target: router.inspectorTarget,
            chatStore: chatStore,
            selectedTab: $inspectorTab
        ) {
            router.isInspectorPresented = false
        }
    }
}
#endif
