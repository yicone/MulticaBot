import SwiftUI
import MulticaCore

/// Quick filter tabs at the top of the sidebar (cleanly separated from the workspace-level
/// 「待决策」 entry so counts are never duplicated).
enum SidebarThreadFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case issues
    case chats

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "全部"
        case .issues: return "Issue"
        case .chats: return "会话"
        }
    }
}

/// Splits threads uniformly into:
/// - **Agent 会话** (ALL 1:1 Direct Chat threads, with pinned sessions `isPinned == true` sorted first),
/// - **Issue 任务** (attention-needing Issues prioritized first),
/// - **Squad 群聊** (group chats, pinned first then recent).
struct ThreadGroups {
    let agents: [ChatThread]
    let issues: [ChatThread]
    let squads: [ChatThread]

    var totalCount: Int {
        agents.count + issues.count + squads.count
    }

    var chatCount: Int {
        agents.count + squads.count
    }

    init(
        threads: [ChatThread],
        searchText: String = "",
        agentLookup: ((String) -> AgentContact?)? = nil,
        isAttentionIssue: (ChatThread) -> Bool = { $0.unreadCount > 0 }
    ) {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [ChatThread]
        if query.isEmpty {
            filtered = threads
        } else {
            filtered = threads.filter { thread in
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

        self.agents = filtered.directChatThreads()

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

        self.squads = filtered
            .filter(\.isGroup)
            .sorted { lhs, rhs in
                if lhs.isPinned != rhs.isPinned {
                    return lhs.isPinned
                }
                if lhs.lastActivityAt != rhs.lastActivityAt {
                    return lhs.lastActivityAt > rhs.lastActivityAt
                }
                return lhs.id < rhs.id
            }
    }
}

/// Workspace switcher inputs. `MainRootView` only owns the stores, so the app passes the
/// `ServerProfile` list and performs the switch through `MulticaSyncCoordinator`.
public struct WorkspaceSwitcherModel {
    public var profiles: [ServerProfile]
    public var activeProfileId: UUID?
    public var isDiscovering: Bool
    public var errorMessage: String?
    public var onRefresh: (() -> Void)?
    public var onOpenSettings: (() -> Void)?
    public var onSelect: (ServerProfile) -> Void

    public init(
        profiles: [ServerProfile] = [],
        activeProfileId: UUID? = nil,
        isDiscovering: Bool = false,
        errorMessage: String? = nil,
        onRefresh: (() -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onSelect: @escaping (ServerProfile) -> Void = { _ in }
    ) {
        self.profiles = profiles
        self.activeProfileId = activeProfileId
        self.isDiscovering = isDiscovering
        self.errorMessage = errorMessage
        self.onRefresh = onRefresh
        self.onOpenSettings = onOpenSettings
        self.onSelect = onSelect
    }

    var activeProfile: ServerProfile? {
        profiles.first { $0.id == activeProfileId } ?? profiles.first
    }

    func withSettingsHandler(_ handler: @escaping () -> Void) -> WorkspaceSwitcherModel {
        var copy = self
        copy.onOpenSettings = handler
        return copy
    }
}

/// Inputs for the cross-workspace 「已 Pin」 section. The section hides itself when `store.sessions` is empty.
@MainActor
struct PinnedSessionSidebarModel {
    var store: PinnedSessionStore
    var navigator: PinnedSessionNavigator
    var activeWorkspaceId: String?
    var selectedThreadId: String?
    var onOpen: (PinnedSession) -> Void
    var onToggleThread: (ChatThread) -> Void
    var onUnpin: (PinnedSession) -> Void
    var onUnpinStale: () -> Void
    var onDismissStale: () -> Void

    func isLocallyPinned(_ thread: ChatThread) -> Bool {
        guard let activeWorkspaceId, !activeWorkspaceId.isEmpty else { return false }
        return store.isPinned(sessionId: thread.id, workspaceId: activeWorkspaceId)
    }

    func localPinControl(for thread: ChatThread) -> ThreadLocalPinControl {
        ThreadLocalPinControl(isPinned: isLocallyPinned(thread)) {
            onToggleThread(thread)
        }
    }
}

/// Inline pin control shared by conversation rows on macOS (hover) and iOS (button + swipe).
struct ThreadLocalPinControl {
    var isPinned: Bool
    var onToggle: () -> Void
}

/// Sidebar for the macOS split shell and regular-width iOS:
/// fixed top Workspace switcher + unified workspace 「待决策」 entry + filter + search,
/// uniformly grouped 「Agent 会话」(pinned first), 「Issue 任务」, 「Squad 群聊」,
/// and fixed bottom local daemon/webhook/runtime footer.
struct SidebarView: View {
    let chatStore: ChatStore
    let agentStore: AgentStore
    let runtimeStore: RuntimeStore
    let workspace: WorkspaceSwitcherModel
    let localRuntimeId: String?
    var isPendingDecisionsSelected: Bool = false
    var onSelectPendingDecisions: (() -> Void)? = nil
    var onSelectThread: ((String) -> Void)? = nil
    var onNewAgentSession: (() -> Void)? = nil
    var pinnedSessions: PinnedSessionSidebarModel? = nil

    init(
        chatStore: ChatStore,
        agentStore: AgentStore = AgentStore(),
        runtimeStore: RuntimeStore,
        workspace: WorkspaceSwitcherModel,
        localRuntimeId: String?,
        isPendingDecisionsSelected: Bool = false,
        onSelectPendingDecisions: (() -> Void)? = nil,
        onSelectThread: ((String) -> Void)? = nil,
        onNewAgentSession: (() -> Void)? = nil,
        pinnedSessions: PinnedSessionSidebarModel? = nil
    ) {
        self.chatStore = chatStore
        self.agentStore = agentStore
        self.runtimeStore = runtimeStore
        self.workspace = workspace
        self.localRuntimeId = localRuntimeId
        self.isPendingDecisionsSelected = isPendingDecisionsSelected
        self.onSelectPendingDecisions = onSelectPendingDecisions
        self.onSelectThread = onSelectThread
        self.onNewAgentSession = onNewAgentSession
        self.pinnedSessions = pinnedSessions
    }

    @State private var filter: SidebarThreadFilter = .all
    @State private var searchText: String = ""
    @State private var isAgentsExpanded: Bool = true
    @State private var isIssuesExpanded: Bool = true
    @State private var isSquadsExpanded: Bool = true
    @State private var isManualRefreshing = false
    @Environment(\.manualThreadListRefresh) private var manualThreadListRefresh

    private var selection: Binding<String?> {
        Binding(
            get: { isPendingDecisionsSelected ? nil : chatStore.selectedThreadId },
            set: { threadId in
                if let threadId {
                    onSelectThread?(threadId)
                    chatStore.selectThread(threadId)
                }
            }
        )
    }

    private func needsAttention(_ thread: ChatThread) -> Bool {
        chatStore.threadRequiresDecision(thread.id)
    }

    var body: some View {
        let lookup: (String) -> AgentContact? = { agentStore.agent(withId: $0) }
        let listedThreads = chatStore.threads.filter { !chatStore.searchOnlyIssueThreadIds.contains($0.id) }
        let allGroups = ThreadGroups(
            threads: listedThreads,
            agentLookup: lookup,
            isAttentionIssue: needsAttention
        )
        let hasActiveSearch = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let visibleGroups = hasActiveSearch
            ? ThreadGroups(
                threads: chatStore.threads,
                searchText: searchText,
                agentLookup: lookup,
                isAttentionIssue: needsAttention
            )
            : allGroups
        let attentionIssueCount = allGroups.issues.filter(needsAttention).count
        let attentionAgentCount = allGroups.agents.filter(needsAttention).count
        let pendingDecisionCount = chatStore.pendingDecisionCount
        let showFullLoading = WorkspaceSwitchPresentation.blocksSidebar(
            isSwitchingWorkspace: chatStore.isSwitchingWorkspace,
            isLoadingThreads: chatStore.isLoadingThreads,
            hasThreads: !chatStore.threads.isEmpty
        )

        VStack(spacing: 0) {
            VStack(spacing: 8) {
                WorkspaceSwitcherView(
                    workspace: workspace,
                    mode: chatStore.mode,
                    isSyncing: chatStore.isSwitchingWorkspace || chatStore.isLoadingThreads
                )

                if let onSelectPendingDecisions {
                    WorkspacePendingDecisionsEntryButton(
                        pendingCount: pendingDecisionCount,
                        isSelected: isPendingDecisionsSelected,
                        action: onSelectPendingDecisions
                    )
                }

                if let pinnedSessions, showsPinnedSection(pinnedSessions) {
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

                SidebarSearchField(
                    text: $searchText,
                    isRefreshing: isManualRefreshing,
                    onRefresh: {
                        Task { await runManualRefresh() }
                    }
                )
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 8)
            #if os(iOS)
            .background(Color(.systemGroupedBackground))
            #else
            .background(.bar)
            #endif

            Divider()

            ZStack {
                if showFullLoading {
                    SidebarLoadingStateView(
                        message: chatStore.isSwitchingWorkspace ? "正在切换 Workspace…" : "正在加载会话列表…"
                    )
                } else {
                    sidebarList(
                        groups: visibleGroups,
                        attentionAgentCount: attentionAgentCount,
                        attentionIssueCount: attentionIssueCount
                    )
                    #if os(iOS)
                    .refreshable {
                        await runManualRefresh()
                    }
                    #endif
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .task(id: searchText) {
                await chatStore.resolveIssueIdentifierSearch(searchText)
            }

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
        attentionAgentCount: Int,
        attentionIssueCount: Int
    ) -> some View {
        let isEmptyFiltered: Bool = {
            switch filter {
            case .all:
                return groups.totalCount == 0
            case .issues:
                return groups.issues.isEmpty
            case .chats:
                return groups.chatCount == 0
            }
        }()

        List(selection: selection) {
            let hasActiveQuery = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if filter != .issues, (!groups.agents.isEmpty || (!hasActiveQuery && onNewAgentSession != nil)) {
                Section {
                    if filter == .chats || isAgentsExpanded {
                        ForEach(groups.agents) { thread in
                            row(for: thread, isPinned: thread.isPinned)
                                .tag(thread.id)
                                .modifier(ThreadPinSwipeModifier(control: localPinControl(for: thread)))
                        }
                    }
                } header: {
                    CollapsibleSidebarSectionHeader(
                        title: "Agent 会话",
                        count: groups.agents.count,
                        attentionCount: attentionAgentCount,
                        isCollapsible: filter == .all,
                        isExpanded: $isAgentsExpanded,
                        trailingActionSymbol: onNewAgentSession != nil ? "plus.circle" : nil,
                        trailingActionLabel: "新建 Agent 会话",
                        trailingActionHelp: "新建 Agent 会话 (⌘N)",
                        onTrailingAction: onNewAgentSession
                    )
                }
            }

            if filter != .chats, !groups.issues.isEmpty {
                Section {
                    if filter == .issues || isIssuesExpanded {
                        ForEach(groups.issues) { thread in
                            row(for: thread)
                                .tag(thread.id)
                                .modifier(ThreadPinSwipeModifier(control: localPinControl(for: thread)))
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
                            row(for: thread, isPinned: thread.isPinned)
                                .tag(thread.id)
                                .modifier(ThreadPinSwipeModifier(control: localPinControl(for: thread)))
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
        .listStyle(.sidebar)
        .id(filter)
        .contentMargins(.top, 8, for: .scrollContent)
        .overlay {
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

    private func row(for thread: ChatThread, isPinned: Bool = false) -> ThreadRowView {
        ThreadRowView(
            thread: thread,
            chatStore: chatStore,
            agentStore: agentStore,
            isPinned: isPinned,
            isSelectedOverride: isPendingDecisionsSelected ? false : nil,
            localPin: localPinControl(for: thread)
        )
    }

    private func localPinControl(for thread: ChatThread) -> ThreadLocalPinControl? {
        pinnedSessions?.localPinControl(for: thread)
    }

    private func showsPinnedSection(_ model: PinnedSessionSidebarModel) -> Bool {
        !model.store.sessions.isEmpty || model.navigator.stalePin != nil
    }

    private func runManualRefresh() async {
        guard let manualThreadListRefresh else { return }
        isManualRefreshing = true
        defer { isManualRefreshing = false }
        await manualThreadListRefresh()
    }
}

// MARK: - Workspace-Level Pending Decisions Entry

struct WorkspacePendingDecisionsEntryButton: View {
    let pendingCount: Int
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "scope")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(isSelected ? Color.white : (pendingCount > 0 ? Color.orange : Color.secondary))

                Text("待决策")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(isSelected ? Color.white : Color.primary)

                Spacer(minLength: 4)

                if pendingCount > 0 {
                    Text("\(pendingCount)")
                        .font(.caption2.weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? Color.orange : Color.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            isSelected ? Color.white : Color.orange,
                            in: Capsule()
                        )
                } else {
                    Text("已清空")
                        .font(.caption2)
                        .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                isSelected
                    ? Color.orange
                    : (pendingCount > 0 ? Color.orange.opacity(0.11) : Color.primary.opacity(0.05)),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(
                        isSelected
                            ? Color.clear
                            : (pendingCount > 0 ? Color.orange.opacity(0.28) : Color.clear),
                        lineWidth: 0.75
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(pendingCount > 0 ? "待决策，\(pendingCount) 项" : "待决策，暂无事项")
    }
}

// MARK: - Filter bar, Search & Section headers

struct SidebarFilterBar: View {
    @Binding var selection: SidebarThreadFilter
    let totalCount: Int
    let issueCount: Int
    let chatCount: Int

    var body: some View {
        HStack(spacing: 3) {
            pill(.all, count: totalCount, showCount: false)
            pill(.chats, count: chatCount, showCount: chatCount > 0)
            pill(.issues, count: issueCount, showCount: issueCount > 0)
        }
        .padding(3)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private func pill(
        _ tab: SidebarThreadFilter,
        count: Int,
        showCount: Bool
    ) -> some View {
        let isSelected = selection == tab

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
                        .foregroundStyle(isSelected ? Color.white : Color.secondary)
                        .background(
                            isSelected ? Color.white.opacity(0.24) : Color.primary.opacity(0.08),
                            in: Capsule()
                        )
                }
            }
            .frame(maxWidth: .infinity)
            #if os(iOS)
            .padding(.vertical, 7)
            .frame(minHeight: 34)
            #else
            .padding(.vertical, 4)
            #endif
            .padding(.horizontal, 4)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .background(
                isSelected ? Color.accentColor : Color.clear,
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
    var isRefreshing: Bool = false
    var onRefresh: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("搜索会话、Issue 或 Agent…", text: $text)
                .textFieldStyle(.plain)
                #if os(iOS)
                .font(.callout)
                #else
                .font(.caption)
                #endif

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        #if os(iOS)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                        #endif
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }

            #if os(macOS)
            if let onRefresh {
                Button(action: onRefresh) {
                    if isRefreshing {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .disabled(isRefreshing)
                .help("刷新会话列表 (⌘R)")
                .accessibilityLabel("刷新会话列表")
            }
            #endif
        }
        .padding(.horizontal, 10)
        #if os(iOS)
        .frame(minHeight: 38)
        #else
        .padding(.vertical, 5)
        #endif
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct CollapsibleSidebarSectionHeader: View {
    let title: String
    let count: Int
    let attentionCount: Int
    var attentionLabel: String = "待决策"
    let isCollapsible: Bool
    @Binding var isExpanded: Bool
    var trailingActionSymbol: String? = nil
    var trailingActionLabel: String? = nil
    var trailingActionHelp: String? = nil
    var onTrailingAction: (() -> Void)? = nil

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

            if let symbol = trailingActionSymbol, let onTrailingAction {
                Button(action: onTrailingAction) {
                    Image(systemName: symbol)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        #if os(iOS)
                        .frame(minWidth: 32, minHeight: 28)
                        .contentShape(Rectangle())
                        #else
                        .padding(.horizontal, 2)
                        .contentShape(Rectangle())
                        #endif
                }
                .buttonStyle(.plain)
                .accessibilityLabel(trailingActionLabel ?? "新建")
                #if os(macOS)
                .help(trailingActionHelp ?? trailingActionLabel ?? "新建")
                #endif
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
    let hasSearchText: Bool
    let onReset: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: hasSearchText
                ? "magnifyingglass"
                : (filter == .issues ? "doc.text.magnifyingglass" : "bubble.left.and.bubble.right")
            )
                .font(.title3)
                .foregroundStyle(.secondary)

            Text(
                hasSearchText
                    ? "未找到匹配的会话"
                    : (filter == .issues ? "暂无活跃的 Issue 任务" : "暂无会话")
            )
            .font(.callout)
            .foregroundStyle(.secondary)

            if hasSearchText || filter != .all {
                Button("显示全部", action: onReset)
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
    var localPin: ThreadLocalPinControl? = nil

    @Environment(\.multicaOpenAction) private var openInMultica
    @Environment(\.multicaActiveProfile) private var activeProfile
    @Environment(\.presentCopiedLinkToast) private var presentCopiedLinkToast
    @Environment(\.renameChatSessionAction) private var renameChatSessionAction
    @State private var isRenaming = false
    @State private var renameDraft = ""
    @State private var renameErrorMessage: String?
    private let sessionIsRunning: Bool
    #if os(macOS)
    @State private var isHoveringRow = false
    #endif

    init(
        thread: ChatThread,
        chatStore: ChatStore,
        agentStore: AgentStore? = nil,
        isPinned: Bool = false,
        isSelectedOverride: Bool? = nil,
        localPin: ThreadLocalPinControl? = nil
    ) {
        self.thread = thread
        if let primary = thread.primaryAgent {
            self.resolvedPrimaryAgent = agentStore?.agent(withId: primary.id) ?? primary
        } else {
            self.resolvedPrimaryAgent = nil
        }
        let messagePreview = chatStore.messages(for: thread.id).last?.previewText ?? ""
        let rawPreview: String = thread.kind == .issue
            ? IssueRowSubtitlePolicy.displayText(
                preview: messagePreview,
                activeIssueId: thread.activeIssueId,
                isHydrating: chatStore.isLoadingMessages(for: thread.id)
                    || chatStore.isHydratingBackgroundThreads
                    || chatStore.isLoadingThreads
            )
            : messagePreview
        let normalizedPreview = MessageTextSanitizer.normalizeRedundantMailtoLinks(rawPreview)
        let resolvedSignal = chatStore.primarySignalCategory(for: thread.id)
        let showsRightSignalPill = resolvedSignal.map { $0 != .general && $0 != .milestone } ?? false
        self.preview = showsRightSignalPill
            ? MessageTextSanitizer.stripLeadingStatusBracket(normalizedPreview)
            : normalizedPreview
        self.hasPendingReview = chatStore.hasPendingReview(in: thread.id)
        self.hasOpenBlocker = chatStore.hasOpenBlocker(in: thread.id)
        self.signalCategory = resolvedSignal
        self.isSelected = isSelectedOverride ?? (chatStore.selectedThreadId == thread.id)
        self.isPinned = isPinned
        self.localPin = localPin
        self.sessionIsRunning = chatStore.isThreadRunning(thread.id)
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
            status: thread.isGroup
                ? nil
                : SessionRunningScope.rowStatus(
                    sessionIsRunning: sessionIsRunning,
                    agentStatus: resolvedPrimaryAgent?.status
                ),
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
                if let identifier = thread.issueIdentifier, !identifier.isEmpty {
                    Text(identifier)
                        .font(.caption2.monospaced())
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)
                }

                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(thread.title)
                        .font(.callout)
                        .fontWeight(.medium)
                        .lineLimit(thread.kind == .issue ? 2 : 1)
                        .help(thread.title)

                    if isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .accessibilityLabel("置顶")
                    }

                    if sessionIsRunning {
                        ProgressView()
                            .controlSize(.mini)
                            .accessibilityLabel("运行中")
                    }
                }

                Text(preview)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            localPinButton

            ThreadRowBadges(
                unreadCount: thread.unreadCount,
                kind: thread.kind,
                hasPendingReview: hasPendingReview,
                hasOpenBlocker: hasOpenBlocker,
                signalCategory: signalCategory,
                isSelected: isSelected
            )
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
        }
        .padding(.vertical, 2)
        #if os(macOS)
        .onHover { hovering in
            isHoveringRow = hovering
        }
        #endif
        .contextMenu {
            if let localPin {
                Button {
                    localPin.onToggle()
                } label: {
                    Label(
                        localPin.isPinned ? "取消 Pin" : "Pin 会话",
                        systemImage: localPin.isPinned ? "pin.slash" : "pin"
                    )
                }
                Divider()
            }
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
            Button {
                copyThreadLink()
            } label: {
                Label("复制链接", systemImage: "link")
            }
            if thread.kind == .directChat {
                Button {
                    renameDraft = thread.title
                    isRenaming = true
                } label: {
                    Label("重命名", systemImage: "pencil")
                }
            }
        }
        .alert("重命名会话", isPresented: $isRenaming) {
            TextField("会话标题", text: $renameDraft)
            Button("取消", role: .cancel) {}
            Button("确认") { submitRename() }
        }
        .alert("重命名失败", isPresented: Binding(
            get: { renameErrorMessage != nil },
            set: { if !$0 { renameErrorMessage = nil } }
        )) {
            Button("好", role: .cancel) { renameErrorMessage = nil }
        } message: {
            Text(renameErrorMessage ?? "")
        }
    }

    private func copyThreadLink() {
        guard let url = MulticaWebLinkCopy.webURLString(for: thread, profile: activeProfile) else { return }
        SystemPasteboardCopy.copy(url)
        presentCopiedLinkToast?()
    }

    private func submitRename() {
        guard ChatSessionRenamePolicy.normalizedTitle(renameDraft) != nil else {
            renameErrorMessage = "标题不能为空"
            return
        }
        let draft = renameDraft
        Task {
            let ok: Bool
            if let renameChatSessionAction {
                ok = await renameChatSessionAction(thread.id, draft)
            } else {
                ok = false
            }
            if !ok {
                renameErrorMessage = "重命名失败"
            }
        }
    }

    @ViewBuilder
    private var localPinButton: some View {
        #if os(macOS)
        if let localPin, isHoveringRow || localPin.isPinned {
            ThreadLocalPinButton(control: localPin)
        }
        #elseif os(iOS)
        if let localPin {
            ThreadLocalPinButton(control: localPin)
        }
        #endif
    }
}

struct ThreadLocalPinButton: View {
    let control: ThreadLocalPinControl

    var body: some View {
        Button(action: control.onToggle) {
            Image(systemName: control.isPinned ? "pin.slash" : "pin")
                .font(.caption)
                .foregroundStyle(control.isPinned ? Color.accentColor : Color.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(control.isPinned ? "取消 Pin" : "Pin 会话")
        #if os(macOS)
        .help(control.isPinned ? "取消 Pin" : "Pin 会话")
        #endif
    }
}

/// Collapsible 「已 Pin」 block. Renders nothing when there are no pins and no stale prompt,
/// so the sidebar header keeps its original spacing.
struct PinnedSessionsHeaderSection: View {
    let model: PinnedSessionSidebarModel
    var liveThreadForPin: (PinnedSession) -> ChatThread? = { _ in nil }
    var badgeForPin: (PinnedSession) -> PinnedSessionBadgeSnapshot = { $0.badge ?? .empty }

    @State private var isExpanded = true

    var body: some View {
        let sessions = model.store.sessions
        VStack(alignment: .leading, spacing: 4) {
            if let stale = model.navigator.stalePin {
                PinnedSessionStaleBanner(
                    pin: stale,
                    reason: model.navigator.staleReason ?? .sessionMissing,
                    onUnpin: model.onUnpinStale,
                    onDismiss: model.onDismissStale
                )
            }

            if !sessions.isEmpty {
                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .frame(width: 10)
                        Text("已 Pin")
                        Text("\(sessions.count)")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "收起已 Pin" : "展开已 Pin")

                if isExpanded {
                    ScrollView {
                    VStack(spacing: 2) {
                        ForEach(Array(sessions.enumerated()), id: \.element.id) { index, pin in
                            PinnedSessionRow(
                                pin: pin,
                                liveThread: liveThreadForPin(pin),
                                badge: badgeForPin(pin),
                                isActiveWorkspace: pin.workspaceId == model.activeWorkspaceId,
                                isSelected: pin.workspaceId == model.activeWorkspaceId
                                    && pin.sessionId == model.selectedThreadId,
                                canMoveUp: index > 0,
                                canMoveDown: index < sessions.count - 1,
                                onOpen: { model.onOpen(pin) },
                                onUnpin: { model.onUnpin(pin) },
                                onMoveUp: {
                                    model.store.moveUp(sessionId: pin.sessionId, workspaceId: pin.workspaceId)
                                },
                                onMoveDown: {
                                    model.store.moveDown(sessionId: pin.sessionId, workspaceId: pin.workspaceId)
                                },
                                onDrop: { draggedID in
                                    guard let from = model.store.sessions.firstIndex(where: { $0.id == draggedID }),
                                          let to = model.store.sessions.firstIndex(where: { $0.id == pin.id }),
                                          from != to else { return false }
                                    model.store.move(
                                        fromOffsets: IndexSet(integer: from),
                                        toOffset: to > from ? to + 1 : to
                                    )
                                    return true
                                }
                            )
                        }
                    }
                    }
                    .frame(maxHeight: min(CGFloat(sessions.count) * 44, 220))
                }
            }
        }
    }
}

struct PinnedSessionRow: View {
    let pin: PinnedSession
    var liveThread: ChatThread? = nil
    var badge: PinnedSessionBadgeSnapshot = .empty
    let isActiveWorkspace: Bool
    var isSelected: Bool = false
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onOpen: () -> Void
    let onUnpin: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onDrop: (String) -> Bool

    @Environment(\.multicaActiveProfile) private var activeProfile
    @Environment(\.presentCopiedLinkToast) private var presentCopiedLinkToast
    @Environment(\.renameChatSessionAction) private var renameChatSessionAction
    @State private var isRenaming = false
    @State private var renameDraft = ""
    @State private var renameErrorMessage: String?

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpen) {
                HStack(spacing: 8) {
                    AgentAvatarView(
                        symbol: pin.agent?.avatarSymbol ?? "sparkles",
                        status: SessionRunningScope.rowStatus(
                            sessionIsRunning: badge.isRunning,
                            agentStatus: pin.agent?.status
                        ),
                        size: 22,
                        tint: .accentColor,
                        avatarUrl: pin.agent?.avatarUrl,
                        avatarEmoji: pin.agent?.avatarEmoji,
                        agent: pin.agent?.asContact(),
                        enableHoverCard: false
                    )

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(pin.title)
                                .font(.caption)
                                .fontWeight(.medium)
                                .lineLimit(2)
                                .foregroundStyle(.primary)
                                .help(pin.title)
                            if badge.isRunning {
                                ProgressView()
                                    .controlSize(.mini)
                                    .accessibilityLabel("运行中")
                            }
                        }
                        if !isActiveWorkspace {
                            Text(pin.workspaceLabel)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .foregroundStyle(Color.accentColor)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                                .accessibilityLabel("Workspace \(pin.workspaceLabel)")
                        } else if let name = pin.agent?.name, !name.isEmpty {
                            Text(name)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            ThreadRowBadges(
                unreadCount: badge.unreadCount,
                kind: .directChat,
                hasPendingReview: badge.hasPendingReview,
                hasOpenBlocker: badge.hasOpenBlocker,
                signalCategory: badge.signalCategory,
                isSelected: isSelected
            )
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)

            inlineUnpin
                .fixedSize()
                .layoutPriority(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            isSelected ? Color.accentColor.opacity(0.16) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8)
        )
        .draggable(pin.id)
        .dropDestination(for: String.self) { items, _ in
            guard let draggedID = items.first else { return false }
            return onDrop(draggedID)
        }
        .contextMenu {
            Button(action: onUnpin) {
                Label("取消 Pin", systemImage: "pin.slash")
            }
            Divider()
            Button {
                copyPinnedLink()
            } label: {
                Label("复制链接", systemImage: "link")
            }
            if pin.sessionId.hasPrefix(ChatThread.directChatIDPrefix) {
                Button {
                    renameDraft = pin.title
                    isRenaming = true
                } label: {
                    Label("重命名", systemImage: "pencil")
                }
            }
            Divider()
            Button(action: onMoveUp) {
                Label("上移", systemImage: "arrow.up")
            }
            .disabled(!canMoveUp)
            Button(action: onMoveDown) {
                Label("下移", systemImage: "arrow.down")
            }
            .disabled(!canMoveDown)
        }
        .alert("重命名会话", isPresented: $isRenaming) {
            TextField("会话标题", text: $renameDraft)
            Button("取消", role: .cancel) {}
            Button("确认") { submitPinnedRename() }
        }
        .alert("重命名失败", isPresented: Binding(
            get: { renameErrorMessage != nil },
            set: { if !$0 { renameErrorMessage = nil } }
        )) {
            Button("好", role: .cancel) { renameErrorMessage = nil }
        } message: {
            Text(renameErrorMessage ?? "")
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(.isButton)
    }

    private func copyPinnedLink() {
        let thread: ChatThread
        if let liveThread {
            thread = liveThread
        } else {
            let kind: ChatThreadKind = pin.sessionId.hasPrefix(ChatThread.issueIDPrefix) ? .issue : .directChat
            thread = ChatThread(
                id: pin.sessionId,
                title: pin.title,
                isGroup: false,
                kind: kind,
                participants: []
            )
        }
        guard let url = MulticaWebLinkCopy.webURLString(for: thread, profile: activeProfile) else { return }
        SystemPasteboardCopy.copy(url)
        presentCopiedLinkToast?()
    }

    private func submitPinnedRename() {
        guard ChatSessionRenamePolicy.normalizedTitle(renameDraft) != nil else {
            renameErrorMessage = "标题不能为空"
            return
        }
        let draft = renameDraft
        Task {
            let ok: Bool
            if let renameChatSessionAction {
                ok = await renameChatSessionAction(pin.sessionId, draft)
            } else {
                ok = false
            }
            if !ok {
                renameErrorMessage = "重命名失败"
            }
        }
    }

    private var accessibilityText: String {
        var parts = ["已 Pin \(pin.title)"]
        if !isActiveWorkspace {
            parts.append("Workspace \(pin.workspaceLabel)")
        }
        if let signal = badge.signalCategory, signal != .general, signal != .milestone {
            parts.append(signal.shortLabel)
        } else if badge.hasPendingReview {
            parts.append("待审查")
        } else if badge.hasOpenBlocker {
            parts.append("阻塞")
        }
        if badge.unreadCount > 0 && !isSelected {
            parts.append("\(badge.unreadCount) 条未读")
        }
        if badge.isRunning {
            parts.append("运行中")
        }
        return parts.joined(separator: "，")
    }

    private var inlineUnpin: some View {
        Button(action: onUnpin) {
            Image(systemName: "pin.slash")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("取消 Pin")
        #if os(macOS)
        .help("取消 Pin")
        #endif
    }
}

struct PinnedSessionStaleBanner: View {
    let pin: PinnedSession
    let reason: PinnedSessionStaleReason
    let onUnpin: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("取消 Pin", action: onUnpin)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button("关闭", action: onDismiss)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

    private var message: String {
        PinnedSessionStaleCopy.message(for: reason, pin: pin)
    }
}

enum PinnedSessionStaleCopy {
    static func message(for reason: PinnedSessionStaleReason, pin: PinnedSession) -> String {
        switch reason {
        case .sessionMissing:
            return "已 Pin 的会话「\(pin.title)」不存在或已失效。"
        case .workspaceUnavailable:
            return "已 Pin 的会话「\(pin.title)」所属 Workspace「\(pin.workspaceLabel)」当前不可用。"
        case .switchFailed:
            return "切换到 Workspace「\(pin.workspaceLabel)」失败，无法打开已 Pin 的会话「\(pin.title)」。"
        case .navigationExpired:
            return "打开已 Pin 的会话「\(pin.title)」超时，未完成跳转。"
        }
    }
}

/// Detail-column fallback used when a pin open finishes with no selected thread.
struct PinnedSessionUnavailablePrompt: View {
    let pin: PinnedSession
    let reason: PinnedSessionStaleReason
    let onUnpin: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "pin.slash")
                .font(.title2)
                .foregroundStyle(.orange)
            Text("无法打开已 Pin 的会话")
                .font(.headline)
            Text(PinnedSessionStaleCopy.message(for: reason, pin: pin))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("取消 Pin", action: onUnpin)
                .buttonStyle(.borderedProminent)
            Button("关闭", action: onDismiss)
                .buttonStyle(.bordered)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// iOS swipe pin action. Kept off macOS so the sidebar row stays a plain selection row.
struct ThreadPinSwipeModifier: ViewModifier {
    var control: ThreadLocalPinControl?

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if let control {
            content.swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(action: control.onToggle) {
                    Label(control.isPinned ? "取消 Pin" : "Pin 会话", systemImage: control.isPinned ? "pin.slash" : "pin")
                }
                .tint(control.isPinned ? .gray : .accentColor)
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private struct ThreadRowBadges: View {
    let unreadCount: Int
    let kind: ChatThreadKind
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
                unreadCount: unreadCount,
                kind: kind,
                isSelected: isSelected || isOnEmphasizedSelection,
                signalCategory: signalCategory
            ) {
                Text("\(unreadCount)")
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
                    .accessibilityLabel("\(unreadCount) 条未读")
            }
        }
    }
}

extension ChatMessageItem {
    /// One-line summary for thread rows. Uses `MessageRenderCache` so thread list scrolling
    /// never runs `AttributedString(markdown:)` (`cmark-gfm`) or JSON decoding on every tick.
    var previewText: String {
        switch content {
        case .userPrompt(let text, let attachments):
            if let webhook = MessageRenderCache.shared.webhookEnvelope(for: text) {
                return "Webhook · \(webhook.source): \(webhook.summary)"
            }
            return text.isEmpty ? "\(attachments.count) 个附件" : "你: \(text)"
        case .agentText(let markdown, _):
            return MessageRenderCache.shared.plainPreviewText(for: markdown)
        case .liveRunStatus(_, let currentStep, _, _, let isCompleted):
            return (isCompleted ? "已完成: " : "正在执行: ") + currentStep
        case .reviewGate(_, let title, _, _, _, _, let status):
            return "[\(status.localizedLabel)] \(title)"
        case .blockerQuestion(_, let prompt, _, let selectedOption):
            let plain = MessageRenderCache.shared.plainPreviewText(for: prompt)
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

struct WorkspaceSwitcherView: View {
    let workspace: WorkspaceSwitcherModel
    let mode: MulticaDataSourceMode
    let isSyncing: Bool

    #if os(iOS)
    @State private var isShowingPickerSheet = false
    #endif

    var body: some View {
        #if os(iOS)
        Button {
            isShowingPickerSheet = true
        } label: {
            switcherLabel
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("切换 Workspace，当前：\(workspace.activeProfile?.name ?? "Multica")")
        .accessibilityHint("轻点以查看并切换工作区")
        .accessibilityIdentifier("workspaceSwitcherButton")
        .sheet(isPresented: $isShowingPickerSheet) {
            WorkspacePickerSheet(
                workspace: workspace,
                mode: mode,
                isSyncing: isSyncing
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        #else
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
            if let onRefresh = workspace.onRefresh {
                Divider()
                Button {
                    onRefresh()
                } label: {
                    Label("刷新工作区列表", systemImage: "arrow.clockwise")
                }
                .disabled(workspace.isDiscovering)
            }
        } label: {
            switcherLabel
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .disabled(workspace.profiles.isEmpty)
        .accessibilityLabel("切换 Workspace")
        #endif
    }

    private var switcherLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.stack.3d.up.fill")
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 1) {
                Text(workspace.activeProfile?.name ?? "Multica")
                    .font(.callout)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if isSyncing || workspace.isDiscovering {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        #if os(iOS)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))
        #else
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        #endif
    }

    private var subtitle: String {
        if isSyncing {
            return "同步中"
        }
        let workspaceLabel = workspace.activeProfile?.workspaceDisplayLabel ?? "未配置"
        return "\(workspaceLabel) · \(mode.displayLabel)"
    }
}

#if os(iOS)
private struct WorkspacePickerSheet: View {
    let workspace: WorkspaceSwitcherModel
    let mode: MulticaDataSourceMode
    let isSyncing: Bool

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let error = workspace.errorMessage, !error.isEmpty {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    if workspace.profiles.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("暂未配置 Workspace")
                                .font(.callout)
                                .fontWeight(.medium)
                            Text("请前往“服务器与连接设置”登录或添加工作区。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    } else {
                        ForEach(workspace.profiles) { profile in
                            let isActive = profile.id == workspace.activeProfile?.id
                            Button {
                                dismiss()
                                if !isActive {
                                    workspace.onSelect(profile)
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    let isCloud = profile.baseURL.host?.lowercased() == ServerProfile.defaultCloudBaseURL.host?.lowercased()
                                    Image(systemName: isCloud ? "cloud.fill" : "server.rack")
                                        .font(.callout)
                                        .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                                        .frame(width: 24)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(profile.name)
                                            .font(.body)
                                            .fontWeight(isActive ? .semibold : .regular)
                                            .foregroundStyle(.primary)

                                        HStack(spacing: 6) {
                                            if !profile.workspaceDisplayLabel.isEmpty {
                                                Text(profile.workspaceDisplayLabel)
                                                    .font(.caption.monospaced())
                                            }
                                            Text(profile.baseURL.host ?? profile.baseURL.absoluteString)
                                                .font(.caption)
                                        }
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    }

                                    Spacer(minLength: 8)

                                    if isActive {
                                        Image(systemName: "checkmark")
                                            .font(.callout.weight(.semibold))
                                            .foregroundStyle(Color.accentColor)
                                            .accessibilityLabel("当前已选中")
                                    }
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("workspaceOption_\(profile.workspaceId)")
                        }
                    }
                } header: {
                    Text(mode == .mock ? "演示工作区 (\(workspace.profiles.count))" : "可用工作区 (\(workspace.profiles.count))")
                } footer: {
                    if workspace.profiles.count == 1 {
                        Text(
                            mode == .live
                                ? "当前仅检测到 1 个工作区。点按下方“刷新工作区列表”以从服务器拉取全部工作区，或在设置中添加其他服务器。"
                                : "在设置中可切换至 Live 模式连接真实 Multica 服务器。"
                        )
                    }
                }

                Section {
                    if let onRefresh = workspace.onRefresh {
                        Button {
                            onRefresh()
                        } label: {
                            HStack {
                                Label("刷新远程工作区列表", systemImage: "arrow.clockwise")
                                Spacer()
                                if workspace.isDiscovering {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .disabled(workspace.isDiscovering || isSyncing)
                    }

                    if let onOpenSettings = workspace.onOpenSettings {
                        Button {
                            dismiss()
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(250))
                                onOpenSettings()
                            }
                        } label: {
                            Label("管理服务器与连接设置…", systemImage: "gearshape")
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("切换 Workspace")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        dismiss()
                    }
                }
            }
        }
    }
}
#endif

// MARK: - Local runtime footer

#if os(iOS)
/// Bottom-of-sidebar indicator on iPad for the runtime hosted on this device. macOS shows
/// the local daemon + webhook status instead (`LocalDaemonSidebarFooter`).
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
        .background(Color(.secondarySystemGroupedBackground))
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
        localRuntimeId: MockMulticaService.sampleRuntimes.first?.id,
        onSelectPendingDecisions: {}
    )
    .frame(width: 260, height: 520)
}

// MARK: - New Agent Session Sheet (macOS & iOS)

/// Sheet for creating a new 1:1 Direct Chat session with an Agent.
/// Uses an uncommitted `NewAgentSessionDraft` so cancelling or dismissing leaves zero
/// ghost threads, drafts, or errors in `ChatStore`.
struct NewAgentSessionSheet: View {
    let chatStore: ChatStore
    let agentStore: AgentStore
    let router: MainShellRouter

    @Environment(\.dismiss) private var dismiss
    @State private var selectedAgentId: String?
    @State private var sessionTitle: String = ""
    @State private var initialMessage: String = ""
    @FocusState private var isMessageFocused: Bool

    private var availableAgents: [AgentContact] {
        agentStore.agents
    }

    private var selectedAgent: AgentContact? {
        if let selectedAgentId,
           let match = availableAgents.first(where: { $0.id == selectedAgentId }) {
            return match
        }
        return chatStore.defaultAgentForNewSession(agents: availableAgents)
    }

    private var trimmedInitialMessage: String {
        initialMessage.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var primaryActionTitle: String {
        trimmedInitialMessage.isEmpty ? "进入空会话" : "创建并发送"
    }

    var body: some View {
        #if os(macOS)
        macOSBody
            .task { await prepareDraft() }
            .onDisappear { chatStore.cancelNewSessionDraft() }
        #else
        iOSBody
            .task { await prepareDraft() }
            .onDisappear { chatStore.cancelNewSessionDraft() }
        #endif
    }

    private func prepareDraft() async {
        if agentStore.agents.isEmpty {
            await agentStore.loadAgents()
        }
        let draft = chatStore.startNewSessionDraft(agents: agentStore.agents)
        if selectedAgentId == nil {
            selectedAgentId = draft?.selectedAgentId ?? agentStore.agents.first?.id
        }
    }

    private func cancel() {
        chatStore.cancelNewSessionDraft()
        dismiss()
    }

    private func createSession() {
        guard let agent = selectedAgent, !chatStore.isCreatingSession else { return }
        let titleCopy = sessionTitle
        let messageCopy = initialMessage
        Task {
            if let created = await chatStore.createAgentSession(
                agent: agent,
                title: titleCopy,
                initialMessage: messageCopy
            ) {
                router.openThread(created.id, in: chatStore, focusComposer: false)
                dismiss()
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(220))
                    router.requestComposerFocus(for: created.id)
                }
            }
        }
    }

    #if os(macOS)
    private var macOSBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "square.and.pencil")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text("新建 Agent 会话")
                        .font(.headline)
                    Text("选择目标 Agent，可直接输入首条消息或先进入空会话。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("目标 Agent")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                if agentStore.isLoading && availableAgents.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在加载 Agent 列表…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 80)
                } else if availableAgents.isEmpty {
                    Text("当前工作区暂无可用 Agent")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 60)
                } else {
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(availableAgents) { agent in
                                agentChoiceRow(agent)
                            }
                        }
                        .padding(4)
                    }
                    .frame(maxHeight: 196)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                    )
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("会话标题（可选）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("留空将自动使用 Agent 名称或服务端默认标题", text: $sessionTitle)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("首条消息（可选）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("输入指令立即发送；留空则创建空会话并聚焦输入框…", text: $initialMessage, axis: .vertical)
                    .lineLimit(3...5)
                    .textFieldStyle(.roundedBorder)
                    .focused($isMessageFocused)
            }

            if let error = chatStore.sessionCreationError, !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }

            Divider()

            HStack(spacing: 8) {
                Button("取消", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)

                Spacer(minLength: 0)

                if chatStore.isCreatingSession {
                    ProgressView()
                        .controlSize(.small)
                }

                Button(primaryActionTitle, action: createSession)
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedAgent == nil || chatStore.isCreatingSession)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(18)
        .frame(width: 440)
    }
    #endif

    #if os(iOS)
    private var iOSBody: some View {
        NavigationStack {
            Form {
                if let error = chatStore.sessionCreationError, !error.isEmpty {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }

                Section("选择目标 Agent") {
                    if agentStore.isLoading && availableAgents.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在加载 Agent 列表…")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    } else if availableAgents.isEmpty {
                        Text("当前工作区暂无可用 Agent")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(availableAgents) { agent in
                            agentChoiceRow(agent)
                        }
                    }
                }

                Section("会话标题（可选）") {
                    TextField("留空自动命名", text: $sessionTitle)
                }

                Section {
                    TextField(
                        "输入首条消息（可选；留空则直接进入空会话）",
                        text: $initialMessage,
                        axis: .vertical
                    )
                    .lineLimit(3...6)
                    .focused($isMessageFocused)
                } header: {
                    Text("首条消息（可选）")
                } footer: {
                    Text("创建成功后会自动切换至新会话并聚焦底部输入框。")
                }
            }
            .navigationTitle("新建 Agent 会话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: cancel)
                        .disabled(chatStore.isCreatingSession)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if chatStore.isCreatingSession {
                        ProgressView()
                    } else {
                        Button(primaryActionTitle, action: createSession)
                            .fontWeight(.semibold)
                            .disabled(selectedAgent == nil)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
    #endif

    private func agentChoiceRow(_ agent: AgentContact) -> some View {
        let isSelected = selectedAgent?.id == agent.id
        return Button {
            selectedAgentId = agent.id
        } label: {
            HStack(spacing: 10) {
                AgentAvatarView(
                    agent: agent,
                    showStatus: true,
                    size: 28,
                    enableHoverCard: false
                )

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(agent.name)
                            .font(.callout)
                            .fontWeight(isSelected ? .semibold : .medium)
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(agent.status.localizedLabel)
                            .font(.caption2)
                            .foregroundStyle(agent.status.tint)
                    }

                    let detail = !agent.model.isEmpty && agent.model != "Multica Agent"
                        ? agent.model
                        : agent.role
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityLabel("已选中")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            #if os(macOS)
            .background(
                isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
