import SwiftUI
import MulticaCore

/// 审批收件箱 tab: every pending review gate and unanswered blocker across threads.
struct ReviewInboxView: View {
    let chatStore: ChatStore
    let agentStore: AgentStore
    let router: MainShellRouter

    private struct Entry: Identifiable {
        let thread: ChatThread
        let item: ChatMessageItem
        var id: UUID { item.id }
    }

    private var pendingReviews: [Entry] {
        entries { content in
            if case .reviewGate(_, _, _, _, _, _, let status) = content {
                return status == .pending
            }
            return false
        }
    }

    private var openBlockers: [Entry] {
        entries { content in
            if case .blockerQuestion(_, _, _, let selectedOption) = content {
                return selectedOption == nil
            }
            return false
        }
    }

    private func entries(where isIncluded: (ChatMessageItem.Content) -> Bool) -> [Entry] {
        chatStore.threads
            .flatMap { thread in
                chatStore.messages(for: thread.id)
                    .filter { isIncluded($0.content) }
                    .map { Entry(thread: thread, item: $0) }
            }
            .sorted { $0.item.createdAt > $1.item.createdAt }
    }

    var body: some View {
        let reviews = pendingReviews
        let blockers = openBlockers

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if !reviews.isEmpty {
                    InboxSectionHeader(title: "待审批", count: reviews.count)
                    ForEach(reviews) { entry in
                        inboxEntry(entry)
                    }
                }

                if !blockers.isEmpty {
                    InboxSectionHeader(title: "等待你的决定", count: blockers.count)
                    ForEach(blockers) { entry in
                        inboxEntry(entry)
                    }
                }
            }
            .padding(16)
            .animation(.snappy(duration: 0.25), value: reviews.map(\.id) + blockers.map(\.id))
        }
        .overlay {
            if reviews.isEmpty && blockers.isEmpty {
                ContentUnavailableView(
                    "没有待处理事项",
                    systemImage: "checkmark.shield",
                    description: Text("新的 Review 门禁和阻塞问题会出现在这里。")
                )
            }
        }
    }

    private func inboxEntry(_ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                router.openThread(entry.thread.id, in: chatStore)
            } label: {
                HStack(spacing: 4) {
                    Text(entry.thread.title)
                        .fontWeight(.semibold)
                    Text("· \(MessageTimestampFormatter.string(for: entry.item.createdAt))")
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("打开会话")

            ChatMessageRow(
                item: entry.item,
                thread: entry.thread,
                chatStore: chatStore,
                agentStore: agentStore,
                router: router
            )
        }
    }
}

private struct InboxSectionHeader: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.subheadline)
                .fontWeight(.semibold)
            Text("\(count)")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }
}

#Preview("ReviewInboxView") {
    let stores = PreviewStores()
    ReviewInboxView(
        chatStore: stores.chatStore,
        agentStore: stores.agentStore,
        router: MainShellRouter()
    )
    .frame(minWidth: 360, minHeight: 520)
}
