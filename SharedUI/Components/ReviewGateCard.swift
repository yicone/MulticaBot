import SwiftUI
import MulticaCore

/// Inline review gate approval card (SPEC.md §4.2.2).
///
/// The card is presentation-only: the host wires `onApprove` (marks Issue Done),
/// `onConfirmPassed` (records review-passed comment while keeping `In Review`),
/// `onViewDiff` to the iOS diff sheet or macOS Inspector, and `onRequestChanges`
/// to the composer prefill. `onInspect` is the card-body tap.
public struct ReviewGateCard: View {
    public let issueId: String
    public let title: String
    public let filesChanged: Int
    public let additions: Int
    public let deletions: Int
    public let summary: String
    public let status: ReviewDecision
    public var onApprove: () -> Void
    public var onConfirmPassed: (() -> Void)?
    public var onViewDiff: () -> Void
    public var onRequestChanges: () -> Void
    public var onInspect: (() -> Void)?

    @Environment(\.multicaOpenAction) private var openInMultica

    public init(
        issueId: String,
        title: String,
        filesChanged: Int,
        additions: Int,
        deletions: Int,
        summary: String,
        status: ReviewDecision,
        onApprove: @escaping () -> Void = {},
        onConfirmPassed: (() -> Void)? = nil,
        onViewDiff: @escaping () -> Void = {},
        onRequestChanges: @escaping () -> Void = {},
        onInspect: (() -> Void)? = nil
    ) {
        self.issueId = issueId
        self.title = title
        self.filesChanged = filesChanged
        self.additions = additions
        self.deletions = deletions
        self.summary = summary
        self.status = status
        self.onApprove = onApprove
        self.onConfirmPassed = onConfirmPassed
        self.onViewDiff = onViewDiff
        self.onRequestChanges = onRequestChanges
        self.onInspect = onInspect
    }

    private var cleanedSummary: String {
        Self.sanitizedSummary(summary)
    }

    private var hasChangeStats: Bool {
        filesChanged > 0 || additions > 0 || deletions > 0
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ReviewGateHeader(issueId: issueId, status: status)

            Text(title)
                .font(.headline)

            if !cleanedSummary.isEmpty {
                Text(cleanedSummary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if hasChangeStats {
                ReviewChangeStats(filesChanged: filesChanged, additions: additions, deletions: deletions)
            }

            ReviewGateActions(
                issueId: issueId,
                status: status,
                onApprove: onApprove,
                onConfirmPassed: onConfirmPassed,
                onViewDiff: onViewDiff,
                onRequestChanges: onRequestChanges,
                onOpenInMultica: { openInMultica(.issue(identifierOrId: issueId)) }
            )

            HStack(spacing: 4) {
                Image(systemName: "info.circle")
                Text("不会自动合并 GitHub PR")
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(status.tint.opacity(0.35), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .onTapGesture {
            onInspect?()
        }
    }

    /// Removes legacy duplicated footer boilerplate if present in a cached or older summary.
    static func sanitizedSummary(_ raw: String) -> String {
        var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let redundantPhrases = [
            "点击 Approve 仅将 Issue 标记为 Done，不会自动合并 GitHub PR。",
            "注：Approve 仅将 Multica Issue 状态标记为 Done，不会自动合并 GitHub PR。"
        ]
        for phrase in redundantPhrases {
            result = result.replacingOccurrences(of: phrase, with: "")
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct ReviewGateHeader: View {
    let issueId: String
    let status: ReviewDecision

    @Environment(\.multicaOpenAction) private var openInMultica

    var body: some View {
        HStack {
            Button {
                openInMultica(.issue(identifierOrId: issueId))
            } label: {
                HStack(spacing: 4) {
                    Label(issueId, systemImage: "checkmark.shield")
                    Image(systemName: "arrow.up.forward.app")
                        .font(.caption2)
                }
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("在 Multica 中打开 \(issueId)")

            Spacer()

            Text(status.localizedLabel)
                .font(.caption)
                .fontWeight(.semibold)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(status.tint.opacity(0.15), in: Capsule())
                .foregroundStyle(status.tint)
        }
    }
}

private struct ReviewChangeStats: View {
    let filesChanged: Int
    let additions: Int
    let deletions: Int

    var body: some View {
        HStack(spacing: 8) {
            Label("\(filesChanged) 个文件", systemImage: "doc.text")
                .font(.caption)
                .foregroundStyle(.secondary)

            LineCountBadge(text: "+\(additions)", tint: .green)
            LineCountBadge(text: "-\(deletions)", tint: .red)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("修改 \(filesChanged) 个文件，新增 \(additions) 行，删除 \(deletions) 行")
    }
}

struct LineCountBadge: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.caption)
            .fontWeight(.semibold)
            .monospacedDigit()
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.15), in: Capsule())
    }
}

private struct ReviewGateActions: View {
    let issueId: String
    let status: ReviewDecision
    let onApprove: () -> Void
    let onConfirmPassed: (() -> Void)?
    let onViewDiff: () -> Void
    let onRequestChanges: () -> Void
    let onOpenInMultica: () -> Void

    /// Approved and rejected gates are final; a changes-requested gate can still be passed.
    private var isFinal: Bool {
        status == .approved || status == .rejected
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                primaryReviewAction
                viewDiffButton
                secondaryAction
            }
            VStack(alignment: .leading, spacing: 8) {
                primaryReviewAction
                HStack(spacing: 8) {
                    viewDiffButton
                    secondaryAction
                }
            }
        }
        .controlSize(.small)
    }

    @ViewBuilder
    private var primaryReviewAction: some View {
        if status == .approved {
            Label("已通过审查", systemImage: "checkmark.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.green)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.green.opacity(0.14), in: Capsule())
        } else if let onConfirmPassed {
            Menu {
                Button {
                    onConfirmPassed()
                } label: {
                    Label("确认通过（保留 In Review）", systemImage: "checkmark.bubble")
                }

                Button {
                    onApprove()
                } label: {
                    Label("通过并标记完成 (Done)", systemImage: "checkmark.circle.fill")
                }
            } label: {
                Label("通过审查", systemImage: "checkmark.circle")
            }
            .buttonStyle(.borderedProminent)
            .disabled(isFinal)
            .help("选择仅记录本轮审查通过（保留 In Review）或直接标记 Issue 完成")
        } else {
            Button(action: onApprove) {
                Label("通过审查", systemImage: "checkmark.circle")
            }
            .buttonStyle(.borderedProminent)
            .disabled(isFinal)
        }
    }

    private var viewDiffButton: some View {
        Button("查看 Diff", action: onViewDiff)
            .buttonStyle(.bordered)
    }

    @ViewBuilder
    private var secondaryAction: some View {
        if status == .approved {
            Button(action: onOpenInMultica) {
                Label("在 Multica 中流转", systemImage: "arrow.up.forward.app")
            }
            .buttonStyle(.bordered)
            .help("前往 Multica 桌面端处理后续流转或 PR 合并")
        } else {
            Button("请求修改", action: onRequestChanges)
                .buttonStyle(.bordered)
                .disabled(isFinal)
        }
    }
}

#Preview("ReviewGateCard") {
    ScrollView {
        VStack(spacing: 12) {
            ForEach(ReviewDecision.allCases, id: \.self) { status in
                ReviewGateCard(
                    issueId: "ISS-1042",
                    title: "Fix auth middleware timeout & retry backoff",
                    filesChanged: 3,
                    additions: 124,
                    deletions: 38,
                    summary: "Adds configurable timeout guard, exponential retry backoff, and 6 new concurrency test cases.",
                    status: status,
                    onConfirmPassed: {}
                )
            }
        }
        .padding()
    }
    .frame(minWidth: 360, minHeight: 520)
}
