import SwiftUI
import MulticaCore

/// Step 1 cross-platform adaptive navigation shell (SPEC.md §4.1).
///
/// TODO: Step 3 - Build full iOS 3-tab experience and macOS 3-column
/// NavigationSplitView with collapsible Detail Inspector and workspace switcher.
public struct MainRootView: View {
    public let chatStore: ChatStore
    public let agentStore: AgentStore
    public let runtimeStore: RuntimeStore

    @State private var inspectedDiffFiles: [DiffFile] = []

    public init(
        chatStore: ChatStore,
        agentStore: AgentStore,
        runtimeStore: RuntimeStore
    ) {
        self.chatStore = chatStore
        self.agentStore = agentStore
        self.runtimeStore = runtimeStore
    }

    public var body: some View {
        Group {
            #if os(iOS)
            compactTabLayout
            #else
            desktopSplitLayout
            #endif
        }
        .task {
            if chatStore.threads.isEmpty {
                await chatStore.loadInitialData()
            }
            if agentStore.agents.isEmpty {
                await agentStore.loadAgents()
            }
            if runtimeStore.runtimes.isEmpty {
                await runtimeStore.loadRuntimes()
            }
        }
    }

    #if os(iOS)
    private var compactTabLayout: some View {
        TabView {
            NavigationStack {
                threadListView(useNavigationLinks: true)
                    .navigationTitle("Chats")
                    .navigationDestination(for: String.self) { threadId in
                        if let thread = chatStore.threads.first(where: { $0.id == threadId }) {
                            threadConversationView(for: thread)
                                .onAppear {
                                    chatStore.selectThread(thread.id)
                                }
                        }
                    }
            }
            .tabItem {
                Label("Chats", systemImage: "bubble.left.and.bubble.right")
            }

            NavigationStack {
                agentsAndRuntimesView
                    .navigationTitle("Agents & Runtimes")
            }
            .tabItem {
                Label("Agents", systemImage: "cpu")
            }

            NavigationStack {
                reviewInboxPlaceholder
                    .navigationTitle("Inbox")
            }
            .tabItem {
                Label("Inbox", systemImage: "tray.full")
            }
            .badge(chatStore.pendingReviewCount)
        }
    }
    #endif

    private var desktopSplitLayout: some View {
        NavigationSplitView {
            threadListView(useNavigationLinks: false)
                .navigationTitle("Multica")
        } content: {
            if let thread = chatStore.selectedThread {
                threadConversationView(for: thread)
            } else {
                ContentUnavailableView(
                    "Select a Conversation",
                    systemImage: "bubble.left.and.bubble.right"
                )
            }
        } detail: {
            CodeDiffView(files: inspectedDiffFiles)
        }
    }

    private func threadListView(useNavigationLinks: Bool) -> some View {
        List {
            Section("Status") {
                HStack {
                    Label("\(runtimeStore.onlineRuntimeCount) Runtimes Online", systemImage: "server.rack")
                    Spacer()
                    Text("\(chatStore.pendingReviewCount) Reviews")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                .font(.caption)
            }

            Section("Conversations") {
                ForEach(chatStore.threads) { thread in
                    if useNavigationLinks {
                        NavigationLink(value: thread.id) {
                            threadRowContent(for: thread)
                        }
                    } else {
                        Button {
                            chatStore.selectThread(thread.id)
                        } label: {
                            threadRowContent(for: thread)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func threadRowContent(for thread: ChatThread) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(thread.title)
                    .font(.headline)
                if let issueId = thread.activeIssueId {
                    Text(issueId)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if thread.unreadCount > 0 {
                Text("\(thread.unreadCount)")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor, in: Capsule())
                    .foregroundStyle(.white)
            }
        }
    }

    private func threadConversationView(for thread: ChatThread) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(chatStore.messages(for: thread.id)) { item in
                        messageView(item, in: thread)
                    }
                }
                .padding()
            }

            Divider()

            OmniComposerView(
                text: Binding(
                    get: { chatStore.composerDraft(for: thread.id) },
                    set: { chatStore.setComposerDraft($0, for: thread.id) }
                ),
                isAgentRunning: chatStore.isThreadRunning(thread.id)
            ) {
                let draft = chatStore.composerDraft(for: thread.id)
                Task {
                    await chatStore.sendPrompt(draft, in: thread.id)
                }
            }
        }
        .navigationTitle(thread.title)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Simulate Run") {
                    Task {
                        await chatStore.runDemoSimulation(in: thread.id)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func messageView(_ item: ChatMessageItem, in thread: ChatThread) -> some View {
        switch item.content {
        case .userPrompt(let text, let attachments):
            ChatBubbleView(
                role: .user(text: text, attachmentCount: attachments.count),
                createdAt: item.createdAt
            )

        case .agentText(let markdown, let isStreaming):
            ChatBubbleView(
                role: .agent(
                    senderName: item.senderName,
                    markdown: markdown,
                    isStreaming: isStreaming
                ),
                createdAt: item.createdAt
            )

        case .liveRunStatus(let runId, let currentStep, let elapsedSeconds, let logs, let isCompleted):
            LiveRunPillView(
                runId: runId,
                currentStep: currentStep,
                elapsedSeconds: elapsedSeconds,
                logs: logs,
                isCompleted: isCompleted
            )

        case .reviewGate(let issueId, let title, let filesChanged, let additions, let deletions, let summary, let status):
            ReviewGateCard(
                issueId: issueId,
                title: title,
                filesChanged: filesChanged,
                additions: additions,
                deletions: deletions,
                summary: summary,
                status: status,
                onApprove: {
                    Task {
                        await chatStore.approveReview(messageId: item.id, in: thread.id)
                    }
                },
                onViewDiff: {
                    inspectedDiffFiles = [
                        DiffFile(path: "\(issueId)/Changes.swift", additions: additions, deletions: deletions)
                    ]
                },
                onRequestChanges: {
                    Task {
                        await chatStore.requestChanges(messageId: item.id, in: thread.id)
                    }
                }
            )

        case .blockerQuestion(let issueId, let prompt, let options, let selectedOption):
            BlockerAlertCard(
                issueId: issueId,
                prompt: prompt,
                options: options,
                selectedOption: selectedOption
            ) { option in
                Task {
                    await chatStore.selectBlockerOption(option, messageId: item.id, in: thread.id)
                }
            }
        }
    }

    private var agentsAndRuntimesView: some View {
        List {
            Section("Agents") {
                ForEach(agentStore.agents) { agent in
                    HStack {
                        Label(agent.name, systemImage: agent.avatarSymbol)
                        Spacer()
                        Text(agent.status.displayLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Runtimes") {
                ForEach(runtimeStore.runtimes) { runtime in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(runtime.hostname)
                                .font(.headline)
                            Text(runtime.os)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("\(runtime.status.displayLabel) · \(runtime.loadSummary)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var reviewInboxPlaceholder: some View {
        ContentUnavailableView(
            "Pending Reviews: \(chatStore.pendingReviewCount)",
            systemImage: "checkmark.shield",
            description: Text("Step 3 will aggregate all pending Review Gates across threads here.")
        )
    }
}
