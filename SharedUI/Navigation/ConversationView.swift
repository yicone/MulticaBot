import SwiftUI
import MulticaCore

enum ChatLayoutMetrics {
    #if os(macOS)
    static let rowSpacing: CGFloat = 8
    #else
    static let rowSpacing: CGFloat = 12
    #endif
    static let horizontalPadding: CGFloat = 16
}

/// One thread: status header, dense message flow, and the composer.
struct ConversationView: View {
    let thread: ChatThread
    let chatStore: ChatStore
    let agentStore: AgentStore
    let router: MainShellRouter

    private var isRunning: Bool {
        chatStore.isThreadRunning(thread.id)
    }

    private var mentionCandidates: [MentionSuggestion] {
        var seen = Set<String>()
        let agents = (thread.participants + agentStore.agents).filter { seen.insert($0.id).inserted }
        return agents.map(MentionSuggestion.agent) + MentionSuggestion.placeholderSkills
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
        VStack(spacing: 0) {
            ConversationStatusHeader(
                thread: thread,
                isRunning: isRunning,
                hasPendingReview: chatStore.hasPendingReview(in: thread.id)
            )

            Divider()

            MessageListView(
                thread: thread,
                messages: chatStore.messages(for: thread.id),
                chatStore: chatStore,
                agentStore: agentStore,
                router: router
            )

            if let errorMessage = chatStore.lastErrorMessage {
                ConversationErrorBanner(message: errorMessage)
            }

            let quickActions = chatStore.quickActions(for: thread.id)
            if !quickActions.isEmpty {
                QuickActionsBar(actions: quickActions) { action in
                    Task {
                        await chatStore.sendPrompt(action.prompt, in: thread.id)
                    }
                }
            }

            Divider()

            OmniComposerView(
                text: Binding(
                    get: { chatStore.composerDraft(for: thread.id) },
                    set: { chatStore.setComposerDraft($0, for: thread.id) }
                ),
                isAgentRunning: isRunning,
                agentName: thread.title,
                mentionCandidates: mentionCandidates,
                focusRequested: router.composerFocusBinding(for: thread.id),
                attachmentPicker: attachmentPicker
            ) { attachments in
                let draft = chatStore.composerDraft(for: thread.id)
                Task {
                    // `sendPrompt` steers the active run when the thread is running.
                    await chatStore.sendPrompt(draft, attachments: attachments, in: thread.id)
                }
            }
        }
        .navigationTitle(thread.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            // Marks the visible thread read, including the one auto-selected at load.
            chatStore.selectThread(thread.id)
        }
        .toolbar {
            if chatStore.mode == .mock {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task {
                            await chatStore.runDemoSimulation(in: thread.id)
                        }
                    } label: {
                        Label("模拟运行", systemImage: "play.circle")
                    }
                    .help("Mock：模拟一次完整的 Agent 运行")
                }
            }
        }
    }
}

// MARK: - Header

private struct ConversationStatusHeader: View {
    let thread: ChatThread
    let isRunning: Bool
    let hasPendingReview: Bool

    private var status: AgentStatus {
        if isRunning { return .running }
        if hasPendingReview { return .waitingReview }
        // A Squad has no single agent status; without a run or gate of its own it is idle.
        if thread.isGroup { return .idle }
        return thread.primaryAgent?.status ?? .offline
    }

    private var detail: String {
        if thread.isGroup {
            return thread.participants.map(\.name).joined(separator: "、")
        }
        return thread.primaryAgent.map { "\($0.role) · \($0.model)" } ?? ""
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(status.tint)
                .frame(width: 7, height: 7)

            Text(status.localizedLabel)
                .fontWeight(.medium)
                .foregroundStyle(status.tint)

            Text(detail)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            if let issueId = thread.activeIssueId {
                Label(issueId, systemImage: "number")
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .font(.caption)
        .padding(.horizontal, ChatLayoutMetrics.horizontalPadding)
        .padding(.vertical, 6)
    }
}

private struct ConversationErrorBanner: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.red)
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, ChatLayoutMetrics.horizontalPadding)
            .padding(.vertical, 6)
            .background(Color.red.opacity(0.08))
    }
}

private struct QuickActionsBar: View {
    let actions: [ChatQuickAction]
    let onSelect: (ChatQuickAction) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(actions) { action in
                    if action.primary {
                        Button(action.label) {
                            onSelect(action)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else {
                        Button(action.label) {
                            onSelect(action)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(.horizontal, ChatLayoutMetrics.horizontalPadding)
            .padding(.vertical, 6)
        }
        .background(Color.secondary.opacity(0.05))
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
private struct MessageListView: View {
    let thread: ChatThread
    let messages: [ChatMessageItem]
    let chatStore: ChatStore
    let agentStore: AgentStore
    let router: MainShellRouter

    private static let bottomAnchor = "conversation-bottom"

    /// Whether the reader is at the end of the thread, and the viewport's last height.
    /// Only read from the callbacks below, so writing it never invalidates the body.
    @State private var follow = BottomFollowState()
    @State private var window = MessageWindow()

    private var visibleMessages: ArraySlice<ChatMessageItem> {
        messages[window.visibleRange(of: messages.count)]
    }

    /// Changes when a message is appended or the last one mutates (streaming, log lines).
    private var scrollToken: Int {
        var hasher = Hasher()
        hasher.combine(messages.count)
        hasher.combine(messages.last)
        return hasher.finalize()
    }

    private var lastMessageIsOwnPrompt: Bool {
        if case .userPrompt = messages.last?.content { return true }
        return false
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: ChatLayoutMetrics.rowSpacing) {
                    let earlierCount = window.nextPageCount(of: messages.count)
                    if earlierCount > 0 {
                        EarlierMessagesButton(count: earlierCount) {
                            showEarlier(with: proxy)
                        }
                    }

                    ForEach(visibleMessages) { item in
                        ChatMessageRow(
                            item: item,
                            thread: thread,
                            chatStore: chatStore,
                            agentStore: agentStore,
                            router: router
                        )
                        .id(item.id)
                    }

                    Color.clear
                        .frame(height: 1)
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
                        }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, ChatLayoutMetrics.horizontalPadding)
                .padding(.vertical, 12)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: scrollToken) {
                if follow.shouldFollowContentChange(lastMessageIsOwnPrompt: lastMessageIsOwnPrompt) {
                    scrollToBottom(with: proxy)
                }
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
        }
    }

    /// One scroll, without animation: every row is measured, so the end is where the
    /// scroll view says it is and there is nothing to correct afterwards.
    private func scrollToBottom(with proxy: ScrollViewProxy) {
        proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
    }

    /// Reveals a page of earlier messages and keeps the reader on the message they were at.
    private func showEarlier(with proxy: ScrollViewProxy) {
        let firstVisibleId = visibleMessages.first?.id
        window.showEarlier()
        guard let firstVisibleId else { return }
        // The revealed rows are laid out after this action returns. Scrolling before that
        // would aim at where the message used to be, which is the top.
        Task { @MainActor in
            proxy.scrollTo(firstVisibleId, anchor: .top)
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

/// Maps one polymorphic `ChatMessageItem` to its component and wires store actions.
struct ChatMessageRow: View {
    let item: ChatMessageItem
    let thread: ChatThread
    let chatStore: ChatStore
    let agentStore: AgentStore
    let router: MainShellRouter

    private var avatarSymbol: String {
        if let senderId = item.senderAgentId,
           let agent = thread.participants.first(where: { $0.id == senderId }) ?? agentStore.agent(withId: senderId) {
            return agent.avatarSymbol
        }
        return thread.primaryAgent?.avatarSymbol ?? "sparkles"
    }

    var body: some View {
        switch item.content {
        case .userPrompt(let text, let attachments):
            ChatBubbleView(
                role: .user(text: text, attachmentCount: attachments.count),
                createdAt: item.createdAt
            )

        case .agentText(let markdown, let isStreaming):
            ChatBubbleView(
                role: .agent(senderName: item.senderName, markdown: markdown, isStreaming: isStreaming),
                createdAt: item.createdAt,
                avatarSymbol: avatarSymbol
            )

        case .liveRunStatus(let runId, let currentStep, let elapsedSeconds, let logs, let isCompleted):
            LiveRunPillView(
                runId: runId,
                currentStep: currentStep,
                elapsedSeconds: elapsedSeconds,
                logs: logs,
                isCompleted: isCompleted,
                onInspect: inspectRunAction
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
                onApprove: approve,
                onViewDiff: viewDiff,
                onRequestChanges: requestChanges,
                onInspect: inspectReviewAction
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

    private func viewDiff() {
        guard let context = ReviewDiffContext(item: item, threadId: thread.id) else { return }
        router.presentDiff(context)
    }

    /// `ChatStore.requestChanges` prefills `@Agent 修改意见: ` and marks the gate; the shell
    /// then opens the thread and focuses its composer.
    private func requestChanges() {
        Task {
            await chatStore.requestChanges(messageId: item.id, in: thread.id)
        }
        router.openThread(thread.id, in: chatStore, focusComposer: true)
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
        }
    }
    .frame(minWidth: 420, minHeight: 600)
}
