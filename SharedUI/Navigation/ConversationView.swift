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

    @State private var isWatchtowerExpanded: Bool = true
    @State private var leadActionNotice: String?

    private var isRunning: Bool {
        chatStore.isThreadRunning(thread.id)
    }

    private var isLeadSession: Bool {
        chatStore.canFilterMessages(in: thread.id)
    }

    private var mentionCandidates: [MentionSuggestion] {
        var seen = Set<String>()
        let agents = (thread.participants + agentStore.agents).filter { seen.insert($0.id).inserted }
        return agents.map(MentionSuggestion.agent) + MentionSuggestion.placeholderSkills
    }

    private func executeLeadAction(_ action: LeadDispatchAction) {
        Task {
            let outcome = await chatStore.executeLeadDispatchAction(action, inLeadThreadId: thread.id)
            if let notice = outcome.statusNotice {
                leadActionNotice = notice
            }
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
        let rawMessages = chatStore.messages(for: thread.id)
        // Hard invariant: Issue threads always receive 100% unfiltered raw messages.
        let visibleMessages = chatStore.displayedMessages(for: thread.id)
        let derivedCards = chatStore.derivedProgressCards(for: thread.id)
        let linkedDerivedIssues = isLeadSession ? chatStore.linkedDerivedIssues(for: thread.id) : []
        let hiddenCount = chatStore.hiddenMessageCount(in: thread.id)
        let isLoadingMessages = chatStore.isLoadingMessages(for: thread.id)
        let pendingChangeRequest = chatStore.pendingChangeRequest(for: thread.id)

        VStack(spacing: 0) {
            ConversationStatusHeader(
                thread: thread,
                agentStore: agentStore,
                isRunning: isRunning,
                hasPendingReview: chatStore.hasPendingReview(in: thread.id),
                isSyncingMessages: isLoadingMessages && !rawMessages.isEmpty
            )

            Divider()

            if isLeadSession {
                LeadDispatchWatchtowerSection(
                    chatStore: chatStore,
                    isExpanded: $isWatchtowerExpanded,
                    actionNotice: leadActionNotice,
                    onExecuteAction: executeLeadAction,
                    onDismissNotice: {
                        leadActionNotice = nil
                    }
                )
                Divider()
            }

            if isLeadSession && hiddenCount > 0 {
                LeadFilterActiveBanner(
                    hiddenCount: hiddenCount,
                    totalCount: rawMessages.count
                ) {
                    chatStore.resetLeadSessionFilters()
                }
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

            ZStack {
                if isLoadingMessages && rawMessages.isEmpty {
                    ConversationLoadingView()
                } else if isLeadSession && visibleMessages.isEmpty && derivedCards.isEmpty && !rawMessages.isEmpty {
                    LeadFilteredEmptyStateView(totalCount: rawMessages.count) {
                        chatStore.resetLeadSessionFilters()
                    }
                } else {
                    MessageListView(
                        thread: thread,
                        messages: visibleMessages,
                        derivedCards: derivedCards,
                        chatStore: chatStore,
                        agentStore: agentStore,
                        router: router,
                        onExecuteLeadAction: executeLeadAction
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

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

            if isLeadSession && !linkedDerivedIssues.isEmpty && pendingChangeRequest == nil {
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
        .navigationTitle(thread.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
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
}

// MARK: - Header

private struct ConversationStatusHeader: View {
    let thread: ChatThread
    let agentStore: AgentStore
    let isRunning: Bool
    let hasPendingReview: Bool
    let isSyncingMessages: Bool

    @Environment(\.multicaOpenAction) private var openInMultica

    private var primaryAgent: AgentContact? {
        guard let participant = thread.primaryAgent else { return nil }
        return agentStore.agent(withId: participant.id) ?? participant
    }

    private var status: AgentStatus {
        if isRunning { return .running }
        if hasPendingReview { return .waitingReview }
        // A Squad has no single agent status; without a run or gate of its own it is idle.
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
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.06), in: Capsule())
                .transition(.opacity)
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
                        .padding(4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭错误提示")
            }
            .padding(.horizontal, ChatLayoutMetrics.horizontalPadding)
            .padding(.vertical, 8)
            .background(Color.red.opacity(0.08))
            .background(.bar)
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
    let onExecuteLeadAction: (LeadDispatchAction) -> Void

    private static let bottomAnchor = "conversation-bottom"

    /// Whether the reader is at the end of the thread, and the viewport's last height.
    /// Only read from the callbacks below, so writing it never invalidates the body.
    @State private var follow = BottomFollowState()
    @State private var window = MessageWindow()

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

    /// Changes when a message or derived progress card is appended/mutated (streaming, log lines, milestones).
    private var scrollToken: Int {
        var hasher = Hasher()
        hasher.combine(messages.count)
        hasher.combine(messages.last)
        hasher.combine(derivedCards.count)
        hasher.combine(derivedCards.last)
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
                            ChatMessageRow(
                                item: item,
                                thread: thread,
                                chatStore: chatStore,
                                agentStore: agentStore,
                                router: router
                            )
                            .id(entry.id)

                        case .derivedProgress(let card):
                            DerivedIssueProgressCardView(
                                card: card,
                                onExecuteAction: onExecuteLeadAction
                            )
                            .id(entry.id)
                        }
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
            ChatBubbleView(
                role: .user(text: text, attachmentCount: attachments.count),
                createdAt: item.createdAt
            )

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
                        }
                    )
                    .padding(.leading, 34)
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

// MARK: - Lead Dispatch Watchtower & Non-Destructive Filter

private struct LeadDispatchWatchtowerSection: View {
    let chatStore: ChatStore
    @Binding var isExpanded: Bool
    let actionNotice: String?
    let onExecuteAction: (LeadDispatchAction) -> Void
    let onDismissNotice: () -> Void

    private var allItems: [LeadDispatchItem] {
        chatStore.leadDispatchItems
    }

    private var visibleItems: [LeadDispatchItem] {
        chatStore.filteredLeadDispatchItems
    }

    private var pendingCount: Int {
        chatStore.pendingDecisionCount
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Label("主调度决策台", systemImage: "scope")
                            .font(.caption.weight(.semibold))
                        if pendingCount > 0 {
                            Text("\(pendingCount) 待决策")
                                .font(.caption2.weight(.semibold))
                                .monospacedDigit()
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.orange.opacity(0.15), in: Capsule())
                        } else {
                            Text("暂无待决策")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 6)

                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        chatStore.isLeadSessionDecisionsOnly.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(
                            systemName: chatStore.isLeadSessionDecisionsOnly
                                ? "line.3.horizontal.decrease.circle.fill"
                                : "line.3.horizontal.decrease.circle"
                        )
                        Text(chatStore.isLeadSessionDecisionsOnly ? "已仅看决策消息" : "只看决策消息")
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(chatStore.isLeadSessionDecisionsOnly ? Color.white : Color.primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        chatStore.isLeadSessionDecisionsOnly ? Color.orange : Color.primary.opacity(0.07),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .help("非破坏性筛选当前主调度会话消息，隐藏常规闲聊，不影响任何 Issue 会话")
                .accessibilityLabel(chatStore.isLeadSessionDecisionsOnly ? "已开启主调度只看决策消息" : "开启主调度只看决策消息")
            }

            if chatStore.shouldShowLeadCategoryFilterBar {
                categoryFilterBar
            }

            if let actionNotice, !actionNotice.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(actionNotice)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button {
                        onDismissNotice()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            }

            if isExpanded {
                if visibleItems.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                            .font(.caption)
                        Text(
                            allItems.isEmpty
                                ? "当前所有 Issue 与运行均无阻塞或待审批事项。"
                                : "当前筛选条件下暂无匹配的高价值事件。"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        if !allItems.isEmpty && (chatStore.isLeadSessionDecisionsOnly || chatStore.selectedLeadSignalCategory != nil) {
                            Button("显示全部") {
                                chatStore.resetLeadSessionFilters()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                    .padding(.vertical, 4)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 10) {
                            ForEach(visibleItems) { item in
                                LeadDispatchAdvisoryCard(
                                    item: item,
                                    onExecuteAction: onExecuteAction
                                )
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .padding(.horizontal, ChatLayoutMetrics.horizontalPadding)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.03))
    }

    private var categoryFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                categoryPill(
                    title: "全部",
                    count: allItems.count,
                    tint: .accentColor,
                    isSelected: chatStore.selectedLeadSignalCategory == nil
                ) {
                    chatStore.selectedLeadSignalCategory = nil
                }

                ForEach(chatStore.populatedLeadCategories, id: \.category) { entry in
                    categoryPill(
                        title: entry.category.displayLabel,
                        count: entry.count,
                        tint: entry.category.tint,
                        isSelected: chatStore.selectedLeadSignalCategory == entry.category
                    ) {
                        if chatStore.selectedLeadSignalCategory == entry.category {
                            chatStore.selectedLeadSignalCategory = nil
                        } else {
                            chatStore.selectedLeadSignalCategory = entry.category
                        }
                    }
                }
            }
        }
    }

    private func categoryPill(
        title: String,
        count: Int,
        tint: Color,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.16)) {
                action()
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                Text("\(count)")
                    .monospacedDigit()
                    .opacity(isSelected ? 0.9 : 0.75)
            }
            .font(.caption2.weight(isSelected ? .semibold : .medium))
            .foregroundStyle(isSelected ? Color.white : tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                isSelected ? tint : tint.opacity(0.12),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
    }
}

private struct LeadDispatchAdvisoryCard: View {
    let item: LeadDispatchItem
    let onExecuteAction: (LeadDispatchAction) -> Void

    private var cardWidth: CGFloat {
        #if os(macOS)
        return 340
        #else
        return 304
        #endif
    }

    private var jumpAction: LeadDispatchAction? {
        item.actions.first {
            if case .jumpToSourceThread = $0.kind { return true }
            return false
        }
    }

    private var primaryFlowActions: [LeadDispatchAction] {
        item.actions.filter {
            if case .jumpToSourceThread = $0.kind { return false }
            return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ForEach(item.primaryDisplayTags) { tag in
                    MessageSignalTagPill(category: tag, compact: true)
                }

                if item.showsSeparateDecisionHint {
                    Text("待决策")
                        .font(.caption2.weight(.semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.orange.opacity(0.14), in: Capsule())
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
                    .help("跳转到源会话查看完整上下文")
                } else {
                    Text(MessageTimestampFormatter.string(for: item.createdAt))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.sourceLabel)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    if jumpAction != nil {
                        Spacer(minLength: 4)
                        Text(MessageTimestampFormatter.string(for: item.createdAt))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }

                Text(item.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !item.recommendedNextStep.isEmpty {
                HStack(alignment: .top, spacing: 4) {
                    Image(systemName: "lightbulb.min.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                        .padding(.top, 1)
                    Text(item.recommendedNextStep)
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
        .frame(width: cardWidth, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(item.category.tint.opacity(0.32), lineWidth: 1)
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
            .tint(item.category.tint)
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

/// Zero-dependency native SwiftUI flow layout so advisory action buttons wrap onto additional
/// lines cleanly instead of clipping button labels mid-character.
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

private struct LeadFilterActiveBanner: View {
    let hiddenCount: Int
    let totalCount: Int
    let onReset: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle.fill")
                .foregroundStyle(.orange)
                .font(.caption)

            Text("非破坏性筛选已隐藏 \(hiddenCount) / \(totalCount) 条消息（原始记录完整保留）")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 6)

            Button("恢复全部", action: onReset)
                .buttonStyle(.bordered)
                .controlSize(.mini)
        }
        .padding(.horizontal, ChatLayoutMetrics.horizontalPadding)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.08))
    }
}

private struct LeadFilteredEmptyStateView: View {
    let totalCount: Int
    let onReset: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("当前筛选条件下暂无匹配消息")
                .font(.callout.weight(.medium))
            Text("本会话原有 \(totalCount) 条完整消息未被修改，关闭筛选即可立即恢复。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("恢复全部 \(totalCount) 条消息", action: onReset)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

/// Minimal inline option prompt card rendered beneath an Agent reply that asks the user to pick
/// a direction or confirm kickoff. Clicking a choice sends that reply directly to the Agent.
private struct AgentOptionPromptCard: View {
    let prompt: AgentOptionPrompt
    let selectedChoice: AgentOptionChoice?
    let onSelect: (AgentOptionChoice) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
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
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.green)
                    Text("已选择：\(selectedChoice.pillDisplayTitle)")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.green.opacity(0.1), in: Capsule())
            } else {
                WrappingActionFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                    ForEach(prompt.choices) { choice in
                        optionButton(choice)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 520, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func optionButton(_ choice: AgentOptionChoice) -> some View {
        Button {
            onSelect(choice)
        } label: {
            HStack(spacing: 5) {
                if let key = choice.key, !key.isEmpty {
                    Text(key)
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            choice.isRecommended
                                ? Color.white.opacity(0.24)
                                : Color.primary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                }
                Text(choice.label)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .foregroundStyle(choice.isRecommended ? Color.white : Color.primary)
            .background(
                choice.isRecommended ? Color.accentColor : Color.primary.opacity(0.06),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        choice.isRecommended ? Color.clear : Color.primary.opacity(0.12),
                        lineWidth: 0.75
                    )
            )
        }
        .buttonStyle(.plain)
        .help(choice.detail ?? choice.replyText)
    }
}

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
        }
    }
    .frame(minWidth: 420, minHeight: 600)
}
