import SwiftUI
import MulticaCore

/// Splits threads into the pinned Lead Agent thread, 1:1 Direct Chats, Active/In-Review Issues,
/// and Squad group chats.
struct ThreadGroups {
    let lead: ChatThread?
    let agents: [ChatThread]
    let issues: [ChatThread]
    let squads: [ChatThread]

    init(threads: [ChatThread]) {
        let lead = threads.leadThread

        self.lead = lead
        self.agents = threads.filter { !$0.isGroup && $0.kind != .issue && $0.id != lead?.id }
        self.issues = threads.filter { $0.kind == .issue }
        self.squads = threads.filter(\.isGroup)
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
/// workspace switcher, pinned Lead Agent, agent threads, Squad chats, local runtime footer.
struct SidebarView: View {
    let chatStore: ChatStore
    let runtimeStore: RuntimeStore
    let workspace: WorkspaceSwitcherModel
    let localRuntimeId: String?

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

    var body: some View {
        let groups = ThreadGroups(threads: chatStore.threads)

        List(selection: selection) {
            if let lead = groups.lead {
                Section("总调度") {
                    row(for: lead, isPinned: true)
                        .tag(lead.id)
                }
            }

            if !groups.agents.isEmpty {
                Section("Agent 会话") {
                    ForEach(groups.agents) { thread in
                        row(for: thread)
                            .tag(thread.id)
                    }
                }
            }

            if !groups.issues.isEmpty {
                Section("Issue 任务") {
                    ForEach(groups.issues) { thread in
                        row(for: thread)
                            .tag(thread.id)
                    }
                }
            }

            if !groups.squads.isEmpty {
                Section("Squad 群聊") {
                    ForEach(groups.squads) { thread in
                        row(for: thread)
                            .tag(thread.id)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top, spacing: 0) {
            WorkspaceSwitcherView(workspace: workspace, mode: chatStore.mode)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            #if os(macOS)
            LocalDaemonSidebarFooter(runtimeStore: runtimeStore)
            #else
            LocalRuntimeStatusView(runtimeStore: runtimeStore, localRuntimeId: localRuntimeId)
            #endif
        }
    }

    private func row(for thread: ChatThread, isPinned: Bool = false) -> ThreadRowView {
        ThreadRowView(thread: thread, chatStore: chatStore, isPinned: isPinned)
    }
}

// MARK: - Thread row

struct ThreadRowView: View {
    let thread: ChatThread
    let preview: String
    let hasPendingReview: Bool
    var isPinned: Bool = false

    init(thread: ChatThread, chatStore: ChatStore, isPinned: Bool = false) {
        self.thread = thread
        self.preview = chatStore.messages(for: thread.id).last?.previewText ?? thread.activeIssueId ?? ""
        self.hasPendingReview = chatStore.hasPendingReview(in: thread.id)
        self.isPinned = isPinned
    }

    var body: some View {
        HStack(spacing: 8) {
            AgentAvatarView(
                symbol: thread.isGroup
                    ? "person.3.fill"
                    : (thread.kind == .issue ? "doc.text.magnifyingglass" : (thread.primaryAgent?.avatarSymbol ?? "sparkles")),
                status: thread.isGroup ? nil : thread.primaryAgent?.status,
                size: 30,
                tint: thread.isGroup ? .purple : (thread.kind == .issue ? .orange : .accentColor)
            )

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if let identifier = thread.issueIdentifier, !identifier.isEmpty {
                        Text(identifier)
                            .font(.caption2.monospaced())
                            .fontWeight(.semibold)
                            .foregroundStyle(.secondary)
                    }

                    Text(thread.title)
                        .font(.callout)
                        .fontWeight(.medium)
                        .lineLimit(1)

                    if isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("置顶")
                    }
                }

                Text(preview)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            ThreadRowBadges(thread: thread, hasPendingReview: hasPendingReview)
        }
        .padding(.vertical, 2)
    }
}

private struct ThreadRowBadges: View {
    let thread: ChatThread
    let hasPendingReview: Bool

    @Environment(\.isOnEmphasizedSelection) private var isOnEmphasizedSelection

    var body: some View {
        HStack(spacing: 4) {
            if hasPendingReview {
                Image(systemName: "checkmark.shield.fill")
                    .font(.caption)
                    .foregroundStyle(isOnEmphasizedSelection ? Color.white : Color.orange)
                    .accessibilityLabel("待审批")
            }

            if thread.unreadCount > 0 {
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

extension ChatStore {
    /// Whether the thread itself holds an unresolved review gate.
    ///
    /// `ChatThread.hasWaitingReview` looks at participant status, so a Squad would light up
    /// for a gate that lives in one member's own thread.
    func hasPendingReview(in threadId: String) -> Bool {
        messages(for: threadId).contains { item in
            if case .reviewGate(_, _, _, _, _, _, let status) = item.content {
                return status == .pending
            }
            return false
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
        }
    }
}

// MARK: - Workspace switcher

private struct WorkspaceSwitcherView: View {
    let workspace: WorkspaceSwitcherModel
    let mode: MulticaDataSourceMode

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

                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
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
