import SwiftUI
import MulticaCore

/// Inline review gate approval card (SPEC.md §4.2.2).
///
/// The card is presentation-only: the host wires `onApprove` to `ChatStore.approveReview`
/// (optimistic), `onViewDiff` to the iOS diff sheet or the macOS Inspector, and
/// `onRequestChanges` to the composer prefill. `onInspect` is the card-body tap.
public struct ReviewGateCard: View {
    public let issueId: String
    public let title: String
    public let filesChanged: Int
    public let additions: Int
    public let deletions: Int
    public let summary: String
    public let status: ReviewDecision
    public var onApprove: () -> Void
    public var onViewDiff: () -> Void
    public var onRequestChanges: () -> Void
    public var onInspect: (() -> Void)?

    public init(
        issueId: String,
        title: String,
        filesChanged: Int,
        additions: Int,
        deletions: Int,
        summary: String,
        status: ReviewDecision,
        onApprove: @escaping () -> Void = {},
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
        self.onViewDiff = onViewDiff
        self.onRequestChanges = onRequestChanges
        self.onInspect = onInspect
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ReviewGateHeader(issueId: issueId, status: status)

            Text(title)
                .font(.headline)

            Text(summary)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            ReviewChangeStats(filesChanged: filesChanged, additions: additions, deletions: deletions)

            ReviewGateActions(
                status: status,
                onApprove: onApprove,
                onViewDiff: onViewDiff,
                onRequestChanges: onRequestChanges
            )

            Text("注：Approve 仅将 Multica Issue 状态标记为 Done，不会自动合并 GitHub PR。")
                .font(.caption2)
                .foregroundStyle(.secondary)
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
    let status: ReviewDecision
    let onApprove: () -> Void
    let onViewDiff: () -> Void
    let onRequestChanges: () -> Void

    /// Approved and rejected gates are final; a changes-requested gate can still be approved.
    private var isFinal: Bool {
        status == .approved || status == .rejected
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                approveButton
                viewDiffButton
                requestChangesButton
            }
            VStack(alignment: .leading, spacing: 8) {
                approveButton
                HStack(spacing: 8) {
                    viewDiffButton
                    requestChangesButton
                }
            }
        }
        .controlSize(.small)
    }

    private var approveButton: some View {
        Button(action: onApprove) {
            if status == .approved {
                Label("Approved (Issue Done)", systemImage: "checkmark.circle.fill")
            } else {
                Text("Approve (Mark Done)")
            }
        }
        .buttonStyle(.borderedProminent)
        .tint(status == .approved ? .green : .accentColor)
        .disabled(isFinal)
    }

    private var viewDiffButton: some View {
        Button("View Diff", action: onViewDiff)
            .buttonStyle(.bordered)
    }

    private var requestChangesButton: some View {
        Button("Request Changes", action: onRequestChanges)
            .buttonStyle(.bordered)
            .disabled(isFinal)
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
                    status: status
                )
            }
        }
        .padding()
    }
    .frame(minWidth: 360, minHeight: 520)
}
