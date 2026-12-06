import SwiftUI
import MulticaCore

/// Quick filter tabs at the top of the sidebar so pending decisions and active Issues are
/// always one click away without duplicating the Lead Dispatch session filter.
enum SidebarThreadFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case decisions
    case issues
    case chats

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "全部"
        case .decisions: return "待决策"
        case .issues: return "Issue"
        case .chats: return "对话"
        }
    }
}

/// Splits threads into the single unique 「主调度」 hub thread, Active/In-Review/Blocked Issues,
/// 1:1 Direct Chats ("Agent 会话"), and Squad group chats, with optional search & decision filtering.
///
/// Grouping rule:
/// - Only the single unique Lead Dispatch hub (`primaryLeadThreadId`, preferring a pinned Lead
///   session, otherwise the most recently active Lead direct chat) appears under "主调度".
/// - Secondary direct chats of the same Lead Agent (e.g. extra Mika sessions) belong cleanly
///   under "Agent 会话" so they never duplicate the global watchtower or inherit global badges.
struct ThreadGroups {
    let leads: [ChatThread]
    let issues: [ChatThread]
    let agents: [ChatThread]
    let squads: [ChatThread]

    var totalCount: Int {
        leads.count + issues.count + agents.count + squads.count
    }

    var chatCount: Int {
        leads.count + agents.count + squads.count
    }

    init(
        threads: [ChatThread],
        searchText: String = "",
        decisionsOnly: Bool = false,
        primaryLeadThreadId: String? = nil,
        agentLookup: ((String) -> AgentContact?)? = nil,
        isAttentionIssue: (ChatThread) -> Bool = { $0.unreadCount > 0 },
        requiresDecision: (ChatThread) -> Bool = { _ in false }
    ) {
        let resolvedPrimaryLeadId = primaryLeadThreadId
            ?? threads.primaryLeadThread(resolvingAgent: agentLookup)?.id

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let decisionScoped: [ChatThread] = decisionsOnly
            ? threads.filter(requiresDecision)
            : threads
        let filtered: [ChatThread]
        if query.isEmpty {
            filtered = decisionScoped
        } else {
            filtered = decisionScoped.filter { thread in
                thread.title.localizedCaseInsensitiveContains(query)
                    || (thread.issueIdentifier?.localizedCaseInsensitiveContains(query) ?? false)
                    || (thread.activeIssueId?.localizedCaseInsensitiveContains(query) ?? false)
                    || thread.participants.contains { agent in
                        let resolved = agentLookup?(agent.id) ?? agent
                        return resolved.name.localizedCaseInsensitiveContains(query)
                            || resolved.role.localizedCaseInsensitiveContains(query)
                    }
            }
        }

        self.leads = filtered.filter { $0.id == resolvedPrimaryLeadId }
        let rawIssues = filtered.filter { $0.kind == .issue }
        let attentionIssueIds = Set(rawIssues.compactMap { isAttentionIssue($0) ? $0.id : nil })
        self.issues = rawIssues.sorted { lhs, rhs in
            let lhsAttention = attentionIssueIds.contains(lhs.id)
            let rhsAttention = attentionIssueIds.contains(rhs.id)
            if lhsAttention != rhsAttention {
                return lhsAttention
            }
            return lhs.lastActivityAt > rhs.lastActivityAt
        }
        self.agents = filtered
            .filter { !$0.isGroup && $0.kind != .issue && $0.id != resolvedPrimaryLeadId }
            .sorted { $0.lastActivityAt > $1.lastActivityAt }
        self.squads = filtered
            .filter(\.isGroup)
            .sorted { $0.lastActivityAt > $1.lastActivityAt }
    }
}

/// Workspace switcher inputs. `MainRootView` only owns the stores, so the app passes the
/// `ServerProfile` list and performs the switch through `MulticaSyncCoordinator`.
public struct WorkspaceSwitcherModel {
    public var profiles: [ServerProfile]
    public var activeProfileId: UUID?
    public var onSelect: (ServerProfile) -> Void

    public init(
        profiles: [ServerProfile] = [],
        activeProfileId: UUID? = nil,
        onSelect: @escaping (ServerProfile) -> Void = { _ in }
    ) {
        self.profiles = profiles
        self.activeProfileId = activeProfileId
        self.onSelect = onSelect
    }

    var activeProfile: ServerProfile? {
        profiles.first { $0.id == activeProfileId } ?? profiles.first
    }
}

/// Sidebar for the macOS split shell and regular-width iOS (SPEC.md §4.1):
/// fixed top Workspace switcher + quick filter + search, cleanly clipped scrolling thread list
/// with Issues prioritized above Direct Chats, and fixed bottom local daemon/runtime footer.
struct SidebarView: View {
    let chatStore: ChatStore
    let agentStore: AgentStore
    let runtimeStore: RuntimeStore
    let workspace: WorkspaceSwitcherModel
    let localRuntimeId: String?

    init(
        chatStore: ChatStore,
        agentStore: AgentStore = AgentStore(),
        runtimeStore: RuntimeStore,
        workspace: WorkspaceSwitcherModel,
        localRuntimeId: String?
    ) {
        self.chatStore = chatStore
        self.agentStore = agentStore
        self.runtimeStore = runtimeStore
        self.workspace = workspace
        self.localRuntimeId = localRuntimeId
    }

    @State private var filter: SidebarThreadFilter = .all
    @State private var searchText: String = ""
    @State private var isLeadsExpanded: Bool = true
    @State private var isIssuesExpanded: Bool = true
    @State private var isAgentsExpanded: Bool = true
    @State private var isSquadsExpanded: Bool = true

    private var selection: Binding<String?> {
        Binding(
            get: { chatStore.selectedThreadId },
            set: { threadId in
                if let threadId {
                    chatStore.selectThread(threadId)
                }
            }
        )
    }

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
        let hasActiveSidebarQuery = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || chatStore.isThreadListDecisionsOnly
        let visibleGroups = hasActiveSidebarQuery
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
            || (chatStore.isLoadingThreads && chatStore.threads.isEmpty)

        VStack(spacing: 0) {
            VStack(spacing: 8) {
                WorkspaceSwitcherView(
                    workspace: workspace,
                    mode: chatStore.mode,
                    isSyncing: chatStore.isSwitchingWorkspace || chatStore.isLoadingThreads
                )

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
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 8)
            .background(.bar)

            Divider()

            ZStack {
                if showFullLoading {
                    SidebarLoadingStateView(
                        message: chatStore.isSwitchingWorkspace ? "正在切换 Workspace…" : "正在加载会话列表…"
                    )
                } else {
                    sidebarList(
                        groups: visibleGroups,
                        activeFilter: activeFilter,
                        attentionIssueCount: attentionIssueCount
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            #if os(macOS)
            LocalDaemonSidebarFooter(runtimeStore: runtimeStore)
            #else
            LocalRuntimeStatusView(runtimeStore: runtimeStore, localRuntimeId: localRuntimeId)
            #endif
        }
    }

    @ViewBuilder
    private func sidebarList(
        groups: ThreadGroups,
        activeFilter: SidebarThreadFilter,
        attentionIssueCount: Int
    ) -> some View {
        let isEmptyFiltered: Bool = {
            switch activeFilter {
            case .all, .decisions:
                return groups.totalCount == 0
            case .issues:
                return groups.issues.isEmpty
            case .chats:
                return groups.chatCount == 0
            }
        }()

        List(selection: selection) {
            if activeFilter != .issues, !groups.leads.isEmpty {
                Section {
                    if activeFilter == .chats || activeFilter == .decisions || isLeadsExpanded {
                        ForEach(groups.leads) { lead in
                            row(for: lead, isPinned: true)
                                .tag(lead.id)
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
                            row(for: thread)
                                .tag(thread.id)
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
                            row(for: thread)
                                .tag(thread.id)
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
                            row(for: thread)
                                .tag(thread.id)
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
        .listStyle(.sidebar)
        .overlay {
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

    private func row(for thread: ChatThread, isPinned: Bool = false) -> ThreadRowView {
        ThreadRowView(thread: thread, chatStore: chatStore, agentStore: agentStore, isPinned: isPinned)
    }
}

// MARK: - Filter bar, Search & Section headers

struct SidebarFilterBar: View {
    @Binding var selection: SidebarThreadFilter
    let totalCount: Int
    let pendingDecisionCount: Int
    let issueCount: Int
    let attentionIssueCount: Int
    let chatCount: Int

    var body: some View {
        HStack(spacing: 3) {
            pill(.all, count: totalCount, showCount: false, highlightBadge: false)
            pill(.decisions, count: pendingDecisionCount, showCount: pendingDecisionCount > 0, highlightBadge: true)
            pill(.issues, count: issueCount, showCount: issueCount > 0, highlightBadge: false)
            pill(.chats, count: chatCount, showCount: false, highlightBadge: false)
        }
        .padding(3)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private func pill(
        _ tab: SidebarThreadFilter,
        count: Int,
        showCount: Bool,
        highlightBadge: Bool
    ) -> some View {
        let isSelected = selection == tab
        let selectedFill: Color = (tab == .decisions) ? .orange : .accentColor

        return Button {
            withAnimation(.snappy(duration: 0.18)) {
                selection = tab
            }
        } label: {
            HStack(spacing: 3) {
                Text(tab.title)
                    .font(.caption2)
                    .fontWeight(isSelected ? .semibold : .medium)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if showCount && count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 0.5)
                        .foregroundStyle(
                            isSelected
                                ? Color.white
                                : (highlightBadge ? Color.orange : Color.secondary)
                        )
                        .background(
                            isSelected
                                ? Color.white.opacity(0.24)
                                : (highlightBadge ? Color.orange.opacity(0.16) : Color.primary.opacity(0.08)),
                            in: Capsule()
                        )
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .padding(.horizontal, 4)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .background(
                isSelected ? selectedFill : Color.clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(tab.title)，\(count) 项")
    }
}

struct SidebarSearchField: View {
    @Binding var text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("搜索会话、Issue 或 Agent…", text: $text)
                .textFieldStyle(.plain)
                .font(.caption)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
    }
}

struct CollapsibleSidebarSectionHeader: View {
    let title: String
    let count: Int
    let attentionCount: Int
    var attentionLabel: String = "待决策"
    let isCollapsible: Bool
    @Binding var isExpanded: Bool

    var body: some View {
        HStack(spacing: 5) {
            if isCollapsible {
                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        isExpanded.toggle()
                    }
                } label: {
                    headerContent
                }
                .buttonStyle(.plain)
            } else {
                headerContent
            }
        }
    }

    private var headerContent: some View {
        HStack(spacing: 5) {
            if isCollapsible {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 10)
            }

            Text(title)

            if count > 1 || isCollapsible {
                Text("\(count)")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            if attentionCount > 0 {
                Text("\(attentionCount) \(attentionLabel)")
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            }

            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}

struct SidebarLoadingStateView: View {
    let message: String

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 16)

            VStack(spacing: 10) {
                ForEach(0..<5, id: \.self) { index in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Color.primary.opacity(0.08))
                            .frame(width: 28, height: 28)
                        VStack(alignment: .leading, spacing: 5) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.primary.opacity(0.09))
                                .frame(width: index.isMultiple(of: 2) ? 120 : 96, height: 10)
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.primary.opacity(0.05))
                                .frame(width: 150, height: 8)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                }
            }
            .redacted(reason: .placeholder)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SidebarEmptyFilterState: View {
    let filter: SidebarThreadFilter
    var decisionsOnly: Bool = false
    let hasSearchText: Bool
    let onReset: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: hasSearchText
                ? "magnifyingglass"
                : (decisionsOnly ? "checkmark.seal" : (filter == .issues ? "doc.text.magnifyingglass" : "bubble.left.and.bubble.right"))
            )
                .font(.title3)
                .foregroundStyle(.secondary)

            Text(
                hasSearchText
                    ? "未找到匹配的会话"
                    : (decisionsOnly ? "当前暂无待决策会话" : (filter == .issues ? "暂无活跃的 Issue 任务" : "暂无会话"))
            )
            .font(.callout)
            .foregroundStyle(.secondary)

            if hasSearchText || filter != .all || decisionsOnly {
                Button(decisionsOnly ? "关闭筛选，查看全部" : "显示全部", action: onReset)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(20)
    }
}

// MARK: - Thread row

struct ThreadRowView: View {
    let thread: ChatThread
    let resolvedPrimaryAgent: AgentContact?
    let preview: String
    let hasPendingReview: Bool
    let hasOpenBlocker: Bool
    let signalCategory: MessageSignalCategory?
    let isSelected: Bool
    var isPinned: Bool = false

    @Environment(\.multicaOpenAction) private var openInMultica

    init(
        thread: ChatThread,
        chatStore: ChatStore,
        agentStore: AgentStore? = nil,
        isPinned: Bool = false
    ) {
        self.thread = thread
        if let primary = thread.primaryAgent {
            self.resolvedPrimaryAgent = agentStore?.agent(withId: primary.id) ?? primary
        } else {
            self.resolvedPrimaryAgent = nil
        }
        let rawPreview = chatStore.messages(for: thread.id).last?.previewText ?? thread.activeIssueId ?? ""
        let normalizedPreview = MessageTextSanitizer.normalizeRedundantMailtoLinks(rawPreview)
        let resolvedSignal = chatStore.primarySignalCategory(for: thread.id)
        let showsRightSignalPill = resolvedSignal.map { $0 != .general && $0 != .milestone } ?? false
        self.preview = showsRightSignalPill
            ? MessageTextSanitizer.stripLeadingStatusBracket(normalizedPreview)
            : normalizedPreview
        self.hasPendingReview = chatStore.hasPendingReview(in: thread.id)
        self.hasOpenBlocker = chatStore.hasOpenBlocker(in: thread.id)
        self.signalCategory = resolvedSignal
        self.isSelected = (chatStore.selectedThreadId == thread.id)
        self.isPinned = isPinned
    }

    private var rowAvatar: some View {
        let fallbackSymbol: String = thread.isGroup
            ? "person.3.fill"
            : (thread.kind == .issue ? "doc.text.magnifyingglass" : (resolvedPrimaryAgent?.avatarSymbol ?? "sparkles"))
        let tint: Color = thread.isGroup ? .purple : (thread.kind == .issue ? .orange : .accentColor)

        return AgentAvatarView(
            symbol: thread.kind == .issue
                ? ((resolvedPrimaryAgent?.avatarUrl != nil || resolvedPrimaryAgent?.avatarEmoji != nil)
                    ? (resolvedPrimaryAgent?.avatarSymbol ?? fallbackSymbol)
                    : fallbackSymbol)
                : fallbackSymbol,
            status: thread.isGroup ? nil : resolvedPrimaryAgent?.status,
            size: 30,
            tint: tint,
            avatarUrl: thread.isGroup ? nil : resolvedPrimaryAgent?.avatarUrl,
            avatarEmoji: thread.isGroup ? nil : resolvedPrimaryAgent?.avatarEmoji,
            agent: thread.isGroup ? nil : resolvedPrimaryAgent,
            enableHoverCard: !thread.isGroup && resolvedPrimaryAgent != nil
        )
    }

    var body: some View {
        HStack(spacing: 8) {
            rowAvatar

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if let identifier = thread.issueIdentifier, !identifier.isEmpty {
                        Text(identifier)
                            .font(.caption2.monospaced())
                            .fontWeight(.semibold)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    Text(thread.title)
                        .font(.callout)
                        .fontWeight(.medium)
                        .lineLimit(1)

                    if isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .accessibilityLabel("置顶")
                    }
                }

                Text(preview)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            ThreadRowBadges(
                thread: thread,
                hasPendingReview: hasPendingReview,
                hasOpenBlocker: hasOpenBlocker,
                signalCategory: signalCategory,
                isSelected: isSelected
            )
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
        }
        .padding(.vertical, 2)
        .contextMenu {
            let target = MulticaAppLinkBuilder.target(for: thread)
            Button {
                openInMultica(target)
            } label: {
                Label("在 Multica 应用中打开", systemImage: "arrow.up.forward.app")
            }
            Button {
                openInMultica(target, preferWeb: true)
            } label: {
                Label("在浏览器中打开网页版", systemImage: "safari")
            }
        }
    }
}

private struct ThreadRowBadges: View {
    let thread: ChatThread
    let hasPendingReview: Bool
    let hasOpenBlocker: Bool
    let signalCategory: MessageSignalCategory?
    let isSelected: Bool

    @Environment(\.isOnEmphasizedSelection) private var isOnEmphasizedSelection

    var body: some View {
        HStack(spacing: 4) {
            if let signalCategory, signalCategory != .general, signalCategory != .milestone {
                MessageSignalTagPill(
                    category: signalCategory,
                    compact: true,
                    emphasizedOnSelection: isOnEmphasizedSelection
                )
            } else {
                if hasPendingReview {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.caption)
                        .foregroundStyle(isOnEmphasizedSelection ? Color.white : Color.orange)
                        .accessibilityLabel("待审批")
                }

                if hasOpenBlocker {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(isOnEmphasizedSelection ? Color.white : Color.orange)
                        .accessibilityLabel("需要决定")
                }
            }

            if SidebarRowBadgePolicy.shouldShowUnreadBadge(
                for: thread,
                isSelected: isSelected || isOnEmphasizedSelection,
                signalCategory: signalCategory
            ) {
                Text("\(thread.unreadCount)")
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(
                        isOnEmphasizedSelection ? Color.white.opacity(0.25) : Color.accentColor,
                        in: Capsule()
                    )
                    .accessibilityLabel("\(thread.unreadCount) 条未读")
            }
        }
    }
}

extension ChatMessageItem {
    /// One-line summary for thread rows.
    var previewText: String {
        switch content {
        case .userPrompt(let text, let attachments):
            return text.isEmpty ? "\(attachments.count) 个附件" : "你: \(text)"
        case .agentText(let markdown, _):
            let plain = String(InlineMarkdown.attributed(markdown).characters)
            return plain.replacingOccurrences(of: "\n", with: " ")
        case .liveRunStatus(_, let currentStep, _, _, let isCompleted):
            return (isCompleted ? "已完成: " : "正在执行: ") + currentStep
        case .reviewGate(_, let title, _, _, _, _, let status):
            return "[\(status.localizedLabel)] \(title)"
        case .blockerQuestion(_, let prompt, _, let selectedOption):
            let plain = String(InlineMarkdown.attributed(prompt).characters)
            return (selectedOption == nil ? "[需要决定] " : "[已回复] ") + plain
        case .wakeupDivider(_, let title):
            let clean = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let clean, !clean.isEmpty {
                return "回调唤醒 · \(clean)"
            }
            return "回调唤醒"
        }
    }
}

// MARK: - Workspace switcher

private struct WorkspaceSwitcherView: View {
    let workspace: WorkspaceSwitcherModel
    let mode: MulticaDataSourceMode
    let isSyncing: Bool

    var body: some View {
        Menu {
            Section("Workspace") {
                ForEach(workspace.profiles) { profile in
                    Button {
                        workspace.onSelect(profile)
                    } label: {
                        if profile.id == workspace.activeProfile?.id {
                            Label(profile.name, systemImage: "checkmark")
                        } else {
                            Text(profile.name)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up.fill")
                    .foregroundStyle(Color.accentColor)

                VStack(alignment: .leading, spacing: 0) {
                    Text(workspace.activeProfile?.name ?? "Multica")
                        .font(.callout)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if isSyncing {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .disabled(workspace.profiles.isEmpty)
        .accessibilityLabel("切换 Workspace")
    }

    private var subtitle: String {
        if isSyncing {
            return "正在同步工作区…"
        }
        let workspaceLabel = workspace.activeProfile?.workspaceDisplayLabel ?? "未配置"
        return "\(workspaceLabel) · \(mode.displayLabel)"
    }
}

// MARK: - Local runtime footer

#if os(iOS)
/// Bottom-of-sidebar indicator on iPad for the runtime hosted on this device. macOS shows
/// the local daemon instead (`LocalDaemonSidebarFooter`).
private struct LocalRuntimeStatusView: View {
    let runtimeStore: RuntimeStore
    let localRuntimeId: String?

    private var localRuntime: RuntimeNode? {
        if let localRuntimeId, let match = runtimeStore.runtimes.first(where: { $0.id == localRuntimeId }) {
            return match
        }
        let hostName = ProcessInfo.processInfo.hostName.lowercased()
        return runtimeStore.runtimes.first { runtime in
            let candidate = runtime.hostname.lowercased()
            return !candidate.isEmpty && (hostName == candidate || hostName.hasPrefix(candidate + "."))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()

            HStack(spacing: 8) {
                Circle()
                    .fill(localRuntime?.status.tint ?? .gray)
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 0) {
                    Text(localRuntime.map { "本机 Runtime · \($0.status.localizedLabel)" } ?? "本机 Runtime · 未检测到")
                        .font(.caption)
                        .fontWeight(.medium)
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Text("\(runtimeStore.onlineRuntimeCount)/\(runtimeStore.runtimes.count) 在线")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(.bar)
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        guard let localRuntime else { return "此设备未作为 Runtime 节点" }
        return "\(localRuntime.hostname) · 负载 \(localRuntime.loadSummary)"
    }
}
#endif

#Preview("SidebarView") {
    let stores = PreviewStores()
    SidebarView(
        chatStore: stores.chatStore,
        runtimeStore: stores.runtimeStore,
        workspace: WorkspaceSwitcherModel(
            profiles: [MockMulticaService.sampleServerProfile],
            activeProfileId: MockMulticaService.sampleServerProfile.id
        ),
        localRuntimeId: MockMulticaService.sampleRuntimes.first?.id
    )
    .frame(width: 260, height: 520)
}
