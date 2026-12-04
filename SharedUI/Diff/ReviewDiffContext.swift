import SwiftUI
import MulticaCore

/// Identifies the review gate whose diff is being presented (iOS sheet or macOS Inspector).
struct ReviewDiffContext: Identifiable, Hashable {
    let threadId: String
    let messageId: UUID
    let issueId: String
    let title: String
    let summary: String
    let filesChanged: Int
    let additions: Int
    let deletions: Int
    let status: ReviewDecision

    var id: UUID { messageId }

    init?(item: ChatMessageItem, threadId: String) {
        guard case .reviewGate(
            let issueId,
            let title,
            let filesChanged,
            let additions,
            let deletions,
            let summary,
            let status
        ) = item.content else {
            return nil
        }
        self.threadId = threadId
        self.messageId = item.id
        self.issueId = issueId
        self.title = title
        self.summary = summary
        self.filesChanged = filesChanged
        self.additions = additions
        self.deletions = deletions
        self.status = status
    }
}

/// Loads and renders one issue's review diff from `ChatStore`: spinner, error with retry,
/// or `CodeDiffView`. Shared by the iOS diff sheet and the macOS Inspector.
struct ReviewDiffPane: View {
    let issueId: String
    let threadId: String
    let chatStore: ChatStore

    var body: some View {
        Group {
            switch chatStore.diffState(forIssueId: issueId) {
            case .idle, .loading:
                ProgressView("正在加载 Diff…")
                    .controlSize(.small)
            case .failed(let message):
                ContentUnavailableView {
                    Label("Diff 加载失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("重试") {
                        Task {
                            await chatStore.loadDiff(forIssueId: issueId, in: threadId, force: true)
                        }
                    }
                }
            case .loaded(let files):
                CodeDiffView(files: files)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: issueId) {
            await chatStore.loadDiff(forIssueId: issueId, in: threadId)
        }
    }
}

/// Full-screen diff host for iOS (SPEC.md §4.2.2): summary header over a single-column
/// `CodeDiffView` (side by side when the device is wide enough).
struct DiffSheetView: View {
    let context: ReviewDiffContext
    let chatStore: ChatStore

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                DiffSummaryHeader(context: context)
                Divider()
                ReviewDiffPane(issueId: context.issueId, threadId: context.threadId, chatStore: chatStore)
            }
            .navigationTitle(context.issueId)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
        }
    }
}

struct DiffSummaryHeader: View {
    let context: ReviewDiffContext

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(context.title)
                .font(.headline)

            HStack(spacing: 8) {
                Label("\(context.filesChanged) 个文件", systemImage: "doc.text")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LineCountBadge(text: "+\(context.additions)", tint: .green)
                LineCountBadge(text: "-\(context.deletions)", tint: .red)
                Spacer()
                Text(context.status.localizedLabel)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(context.status.tint)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#Preview("DiffSheetView") {
    let item = MockMulticaService.sampleMessages(for: "thread-lead").last
    if let item, let context = ReviewDiffContext(item: item, threadId: "thread-lead") {
        DiffSheetView(context: context, chatStore: PreviewStores().chatStore)
            .frame(minWidth: 420, minHeight: 480)
    }
}
