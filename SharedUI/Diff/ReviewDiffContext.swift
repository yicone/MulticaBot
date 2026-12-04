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

/// Step 3 stand-in for real diff data.
///
/// TODO: Step 4 - Replace with a diff fetch on `MulticaServiceProtocol` (per issue) parsed by
/// `DiffParser`, and feed the result to the same two hosts (`DiffSheetView`, Inspector).
enum ReviewDiffPlaceholder {
    static func files(for context: ReviewDiffContext) -> [DiffFile] {
        let count = max(1, context.filesChanged)
        return (0..<count).map { index in
            DiffFile(
                id: "\(context.issueId)-placeholder-\(index)",
                path: "\(context.issueId) · 文件 \(index + 1)/\(count)（占位）",
                additions: share(of: context.additions, index: index, count: count),
                deletions: share(of: context.deletions, index: index, count: count),
                hunks: index == 0 ? [placeholderHunk(for: context)] : []
            )
        }
    }

    private static func share(of total: Int, index: Int, count: Int) -> Int {
        total / count + (index < total % count ? 1 : 0)
    }

    private static func placeholderHunk(for context: ReviewDiffContext) -> DiffHunk {
        DiffHunk(
            header: "@@ placeholder @@",
            lines: [
                DiffLine(kind: .header, text: "@@ Step 3 占位预览 · 真实 Diff 将在 Step 4 接入 @@"),
                DiffLine(kind: .context, text: "  // \(context.title)"),
                DiffLine(kind: .deletion, text: "- // previous implementation (placeholder)"),
                DiffLine(kind: .addition, text: "+ // proposed implementation (placeholder)"),
            ]
        )
    }
}

/// Full-screen diff host for iOS (SPEC.md §4.2.2). Hosts the placeholder `CodeDiffView`.
struct DiffSheetView: View {
    let context: ReviewDiffContext

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                DiffSummaryHeader(context: context)
                Divider()
                CodeDiffView(files: ReviewDiffPlaceholder.files(for: context))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        DiffSheetView(context: context)
            .frame(minWidth: 420, minHeight: 480)
    }
}
