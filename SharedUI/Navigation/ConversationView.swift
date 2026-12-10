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
/// Wakeup status strips, derived task progress cards, and inline option prompt cards
/// (including Follow-up `quick_actions` fallback). Workspace-wide pending decisions live in
/// the workspace-level 「待决策」 panel.
struct ConversationView: View {
    let thread: ChatThread
    let chatStore: ChatStore
    let agentStore: AgentStore
    let router: MainShellRouter

    @Environment(WebhookStore.self) private var webhookStore: WebhookStore?
    @State private var isShowingWebhookSheet = false

    private var isRunning: Bool {
        chatStore.isThreadRunning(thread.id)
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
        // 100% unfiltered raw messages.
        let rawMessages = chatStore.messages(for: thread.id)
        let visibleMessages = chatStore.displayedMessages(for: thread.id)
        let derivedCards = chatStore.derivedProgressCards(for: thread.id)
        let linkedDerivedIssues = isDirectChatSession ? chatStore.linkedDerivedIssues(for: thread.id) : []
        let isLoadingMessages = chatStore.isLoadingMessages(for: thread.id)
        let pendingChangeRequest = chatStore.pendingChangeRequest(for: thread.id)

        VStack(spacing: 0) {
            ConversationStatusHeader(
                thread: thread,
                agentStore: agentStore,
                webhookStore: webhookStore,
                isRunning: isRunning,
                hasPendingReview: chatStore.hasPendingReview(in: thread.id),
                isSyncingMessages: isLoadingMessages && !rawMessages.isEmpty,
                isShowingWebhookSheet: $isShowingWebhookSheet
            )

            Divider()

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

            ZStack {
                if isLoadingMessages && rawMessages.isEmpty {
                    ConversationLoadingView()
                } else {
                    MessageListView(
                        thread: thread,
                        messages: visibleMessages,
                        derivedCards: derivedCards,
                        chatStore: chatStore,
                        agentStore: agentStore,
                        router: router,
                        onExecuteDerivedAction: executeDerivedAction
                    )
                }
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
        #endif
        .task(id: thread.id) {
            // Marks the visible thread read and refreshes messages without flashing cached content.
            chatStore.selectThread(thread.id)
            await chatStore.loadMessages(for: thread.id)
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
                        await chatStore.sendPrompt(draft, attachments: attachments, in: thread.id)
                    }
                }
            }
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

    @Environment(\.multicaOpenAction) private var openInMultica

    private var primaryAgent: AgentContact? {
        guard let participant = thread.primaryAgent else { return nil }
        return agentStore.agent(withId: participant.id) ?? participant
    }

    private var status: AgentStatus {
        if isRunning { return .running }
        if hasPendingReview { return .waitingReview }
        if thread.isGroup { return .idle }
        return primaryAgent?.status ?? .offline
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

private struct MessageListView: View {
    let thread: ChatThread
    let messages: [ChatMessageItem]
    let derivedCards: [DerivedIssueProgressCard]
    let chatStore: ChatStore
    let agentStore: AgentStore
    let router: MainShellRouter
    let onExecuteDerivedAction: (LeadDispatchAction) -> Void

    private static let bottomAnchor = "conversation-bottom"

    /// Whether the reader is at the end of the thread, and the viewport's last height.
    /// Only read from the callbacks below, so writing it never invalidates the body.
    @State private var follow = BottomFollowState()
    #if os(iOS)
    @State private var window = MessageWindow(minimumCount: 60)
    #else
    @State private var window = MessageWindow()
    @State private var hoveredOptionMessageId: UUID?
    #endif

    private var visibleMessages: ArraySlice<ChatMessageItem> {
        messages[window.visibleRange(of: messages.count)]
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

    private var thinkingState: PendingThinkingState? {
        chatStore.pendingThinkingState(for: thread.id)
    }

    /// Changes when a message, derived progress card, or thinking indicator is appended/mutated.
    private var scrollToken: Int {
        var hasher = Hasher()
        hasher.combine(messages.count)
        hasher.combine(messages.last)
        hasher.combine(derivedCards.count)
        hasher.combine(derivedCards.last)
        hasher.combine(thinkingState)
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

                    ForEach(timelineEntries) { entry in
                        switch entry {
                        case .message(let item):
                            #if os(macOS)
                            ChatMessageRow(
                                item: item,
                                thread: thread,
                                chatStore: chatStore,
                                agentStore: agentStore,
                                router: router,
                                onOptionPreviewVisibilityChanged: { isVisible in
                                    if isVisible {
                                        hoveredOptionMessageId = item.id
                                    } else if hoveredOptionMessageId == item.id {
                                        hoveredOptionMessageId = nil
                                    }
                                }
                            )
                            .id(entry.id)
                            .zIndex(hoveredOptionMessageId == item.id ? 100 : 0)
                            #else
                            ChatMessageRow(
                                item: item,
                                thread: thread,
                                chatStore: chatStore,
                                agentStore: agentStore,
                                router: router
                            )
                            .id(entry.id)
                            #endif

                        case .derivedProgress(let card):
                            DerivedIssueProgressCardView(
                                card: card,
                                onExecuteAction: onExecuteDerivedAction
                            )
                            .id(entry.id)
                        }
                    }

                    if let thinkingState {
                        AgentThinkingIndicatorRow(
                            thread: thread,
                            agentStore: agentStore,
                            thinking: thinkingState
                        )
                        .id("conversation-thinking-indicator")
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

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
                        }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, ChatLayoutMetrics.horizontalPadding)
                .padding(.top, 12)
                .padding(.bottom, 16)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            #if os(iOS)
            .scrollBounceBehavior(.always)
            #endif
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
        let firstVisibleId = visibleMessages.first.map { "msg:\($0.id.uuidString)" }
        window.showEarlier()
        guard let firstVisibleId else { return }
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

            TimelineView(.periodic(from: thinking.startedAt, by: 1.0)) { context in
                let elapsed = max(0, Int(context.date.timeIntervalSince(thinking.startedAt)))
                HStack(spacing: 6) {
                    ThinkingPulseDots(isAnimating: shouldAnimate)

                    Text(thinking.label)
                        .font(.callout)
                        .fontWeight(.medium)
                        .foregroundStyle(.secondary)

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
            TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: false)) { context in
                let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.2) / 1.2
                HStack(spacing: 3) {
                    ForEach(0..<3, id: \.self) { idx in
                        let offset = (phase - Double(idx) * 0.22 + 1.0).truncatingRemainder(dividingBy: 1.0)
                        let opacity = offset < 0.5 ? (0.35 + 0.65 * (1.0 - offset * 2.0)) : 0.35
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 4.5, height: 4.5)
                            .opacity(opacity)
                    }
                }
            }
        } else {
            Image(systemName: "ellipsis")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Maps one polymorphic `ChatMessageItem` to its component and wires store actions.
struct ChatMessageRow: View {
    let item: ChatMessageItem
    let thread: ChatThread
    let chatStore: ChatStore
    let agentStore: AgentStore
    let router: MainShellRouter
    var onOptionPreviewVisibilityChanged: (Bool) -> Void = { _ in }

    private var resolvedAgent: AgentContact? {
        AgentContact.resolveAgent(
            senderAgentId: item.senderAgentId,
            in: thread,
            lookup: { agentStore.agent(withId: $0) }
        )
    }

    private var resolvedSenderName: String? {
        AgentContact.resolveDisplayName(
            senderAgentId: item.senderAgentId,
            explicitSenderName: item.senderName,
            in: thread,
            lookup: { agentStore.agent(withId: $0) }
        )
    }

    private var avatarSymbol: String {
        resolvedAgent?.avatarSymbol ?? "sparkles"
    }

    private var classification: MessageSignalClassification {
        chatStore.classifyMessage(item, in: thread.id)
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
            } else {
                ChatBubbleView(
                    role: .user(text: text, attachmentCount: attachments.count),
                    createdAt: item.createdAt
                )
                .equatable()
            }

        case .agentText(let markdown, let isStreaming):
            VStack(alignment: .leading, spacing: 6) {
                ChatBubbleView(
                    role: .agent(senderName: resolvedSenderName, markdown: markdown, isStreaming: isStreaming),
                    createdAt: item.createdAt,
                    avatarSymbol: avatarSymbol,
                    avatarUrl: resolvedAgent?.avatarUrl,
                    avatarEmoji: resolvedAgent?.avatarEmoji,
                    agent: resolvedAgent,
                    signalTags: classification.tags,
                    requiresDecision: classification.requiresDecision
                )
                .equatable()

                if !isStreaming,
                   let optionPrompt = chatStore.agentOptionPrompt(for: item, in: thread.id) {
                    AgentOptionPromptCard(
                        prompt: optionPrompt,
                        selectedChoice: chatStore.selectedOptionChoice(for: item.id),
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
                    .zIndex(10)
                }

                if !isStreaming, thread.kind != .issue {
                    let anchoredWakeups = chatStore.wakeups(anchoredTo: item, in: thread.id)
                    if !anchoredWakeups.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(anchoredWakeups) { wakeup in
                                ChatWakeupStatusStrip(
                                    wakeup: wakeup,
                                    isMutating: chatStore.isMutatingWakeup(wakeup.id),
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
            }

        case .liveRunStatus(let runId, let currentStep, let elapsedSeconds, let logs, let isCompleted):
            VStack(alignment: .leading, spacing: 4) {
                if classification.primaryCategory == .failure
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

        case .wakeupDivider(let wakeupId, let fallbackTitle):
            let resolvedTitle = wakeupId.flatMap { chatStore.wakeup(withId: $0, in: thread.id)?.title }
                ?? fallbackTitle
            WakeupDividerRow(
                title: resolvedTitle,
                createdAt: item.createdAt
            )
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

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "link")
                        .font(.caption2)
                    Text("已追踪 \(linkedIssues.count) 个关联 Issue")
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                }
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)

                ForEach(linkedIssues) { link in
                    Button {
                        onJumpToIssue(link.issueThreadId)
                    } label: {
                        HStack(spacing: 3) {
                            Text(link.issueIdentifier ?? link.issueTitle)
                                .font(.caption2.monospaced().weight(.semibold))
                                .lineLimit(1)
                            Image(systemName: "arrow.up.forward")
                                .font(.system(size: 8, weight: .semibold))
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.1), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(link.issueTitle)
                }
            }
            .padding(.horizontal, ChatLayoutMetrics.horizontalPadding)
            .padding(.vertical, 6)
        }
        .background(Color.primary.opacity(0.025))
    }
}

/// Minimal inline option prompt card rendered beneath any completed Agent reply that offers
/// explicit choices or server-provided follow-up `quick_actions`.
///
/// - Single-select semantics: clicking a chip sends its full prompt immediately.
/// - macOS: hovering a chip reveals a floating preview card above it with full prompt text + `Edit` / `Send ↑`.
/// - iOS: long-pressing a chip opens a `.contextMenu` preview with `Edit` and `Send` actions.
/// - Historical & already-answered messages retain their chips so alternate branches stay accessible.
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
                if prompt.source == .serverQuickActions {
                    Image(systemName: "sparkles")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text(prompt.question)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(prompt.source == .serverQuickActions ? .secondary : .primary)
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

    var body: some View {
        HStack(spacing: 10) {
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 1)

            HStack(spacing: 6) {
                Image(systemName: "bell.badge")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(labelText)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(createdAt, style: .time)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.04), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            )

            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 1)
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
