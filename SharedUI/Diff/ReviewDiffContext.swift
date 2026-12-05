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
/// PR summary + fallback card (`pr_plus_github_diff`), or `CodeDiffView`.
/// Shared by the iOS diff sheet and the macOS Inspector.
struct ReviewDiffPane: View {
    let issueId: String
    let threadId: String
    let chatStore: ChatStore

    var body: some View {
        let linkedPRs = chatStore.pullRequests(forIssueId: issueId)

        Group {
            switch chatStore.diffState(forIssueId: issueId) {
            case .idle, .loading:
                ProgressView("正在加载 PR 与 Diff…")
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

            case .loadedPRFallback(let pullRequests, let notice):
                PRFallbackDiffView(
                    pullRequests: pullRequests,
                    notice: notice,
                    onRetry: {
                        Task {
                            await chatStore.loadDiff(forIssueId: issueId, in: threadId, force: true)
                        }
                    }
                )

            case .loaded(let files):
                VStack(spacing: 0) {
                    if !linkedPRs.isEmpty {
                        LinkedPullRequestBanner(pullRequests: linkedPRs)
                        Divider()
                    }
                    CodeDiffView(files: files)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: issueId) {
            await chatStore.loadDiff(forIssueId: issueId, in: threadId)
        }
    }
}

private struct LinkedPullRequestBanner: View {
    let pullRequests: [MulticaPullRequest]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(pullRequests) { pr in
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.pull")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(pr.displayReference)
                                .font(.caption.monospaced())
                                .fontWeight(.semibold)
                            Text(pr.state.uppercased())
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.15), in: Capsule())
                            if let ci = pr.checksSummaryText {
                                Text(ci)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Text(pr.title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    if let url = pr.htmlUrl {
                        Link(destination: url) {
                            Label("在 GitHub 打开", systemImage: "arrow.up.right.square")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.06))
    }
}

private struct PRFallbackDiffView: View {
    let pullRequests: [MulticaPullRequest]
    let notice: String
    let onRetry: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.orange)
                    Text(notice)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))

                if pullRequests.isEmpty {
                    ContentUnavailableView(
                        "暂无关联 PR",
                        systemImage: "arrow.triangle.pull",
                        description: Text("当 Agent 或成员创建关联 Pull Request 后，这里将展示 PR 摘要、CI 检查状态与内联 Diff。")
                    )
                } else {
                    ForEach(pullRequests) { pr in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Label(pr.displayReference, systemImage: "arrow.triangle.pull")
                                    .font(.subheadline.monospaced().weight(.semibold))
                                Spacer()
                                Text(pr.state.uppercased())
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                                    .foregroundStyle(Color.accentColor)
                            }

                            Text(pr.title)
                                .font(.headline)

                            HStack(spacing: 10) {
                                if let files = pr.changedFiles {
                                    Label("\(files) 个文件", systemImage: "doc.text")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                if let add = pr.additions {
                                    LineCountBadge(text: "+\(add)", tint: .green)
                                }
                                if let del = pr.deletions {
                                    LineCountBadge(text: "-\(del)", tint: .red)
                                }
                                if let ci = pr.checksSummaryText {
                                    Text(ci)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            if let branch = pr.branch, !branch.isEmpty {
                                Label(branch, systemImage: "arrow.branch")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }

                            HStack(spacing: 10) {
                                if let url = pr.htmlUrl {
                                    Link(destination: url) {
                                        Label("在 GitHub 查看完整 Diff", systemImage: "arrow.up.right.square")
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }

                                Button("重新拉取 Diff", action: onRetry)
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
            .padding(16)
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
