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

    @State private var inspectorTab: InspectorTab = .diff

    var body: some View {
        NavigationSplitView {
            SidebarView(
                chatStore: chatStore,
                runtimeStore: runtimeStore,
                workspace: workspace,
                localRuntimeId: localRuntimeId
            )
            .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 320)
        } detail: {
            chatColumn
                .frame(minWidth: 400, minHeight: 480)
                .inspector(isPresented: $router.isInspectorPresented) {
                    inspectorColumn
                        .inspectorColumnWidth(min: 380, ideal: 420, max: 640)
                }
                .toolbar {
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
        if let thread = chatStore.selectedThread {
            ConversationView(thread: thread, chatStore: chatStore, agentStore: agentStore, router: router)
                .id(thread.id)
        } else if chatStore.isLoading {
            ProgressView()
        } else {
            ContentUnavailableView("选择一个会话", systemImage: "bubble.left.and.bubble.right")
        }
    }

    private var inspectorColumn: some View {
        let content = InspectorContent(target: router.inspectorTarget, chatStore: chatStore)
        return DetailInspectorView(
            title: content.title,
            subtitle: content.subtitle,
            diffFiles: content.diffFiles,
            terminalLogs: content.terminalLogs,
            isRunLive: content.isRunLive,
            selectedTab: $inspectorTab
        ) {
            router.isInspectorPresented = false
        }
    }
}

/// Resolves an `InspectorTarget` against live store data: the tapped run or review gate,
/// plus its sibling in the same thread so both Inspector tabs have content.
private struct InspectorContent {
    var title = "检视器"
    var subtitle: String?
    var diffFiles: [DiffFile] = []
    var terminalLogs: [String] = []
    var isRunLive = false

    @MainActor
    init(target: InspectorTarget?, chatStore: ChatStore) {
        guard let target else { return }
        let messages = chatStore.messages(for: target.threadId)

        var runItem: ChatMessageItem?
        var reviewItem: ChatMessageItem?

        switch target {
        case .run(_, let messageId):
            guard let index = messages.firstIndex(where: { $0.id == messageId }) else { return }
            runItem = messages[index]
            reviewItem = messages[index...].first(where: \.isReviewGate)
        case .review(_, let messageId):
            guard let index = messages.firstIndex(where: { $0.id == messageId }) else { return }
            reviewItem = messages[index]
            runItem = messages[...index].last(where: \.isLiveRun)
        }

        if let runItem, case .liveRunStatus(let runId, let currentStep, _, let logs, let isCompleted) = runItem.content {
            terminalLogs = logs
            isRunLive = !isCompleted
            if case .run = target {
                title = "Run \(runId)"
                subtitle = currentStep
            }
        }

        if let reviewItem, let context = ReviewDiffContext(item: reviewItem, threadId: target.threadId) {
            diffFiles = ReviewDiffPlaceholder.files(for: context)
            if case .review = target {
                title = context.issueId
                subtitle = context.title
            }
        }
    }
}

private extension ChatMessageItem {
    var isReviewGate: Bool {
        if case .reviewGate = content { return true }
        return false
    }

    var isLiveRun: Bool {
        if case .liveRunStatus = content { return true }
        return false
    }
}
#endif
