import SwiftUI
import MulticaCore

/// Step 1 cross-platform placeholder for the inline code review approval card.
///
/// TODO: Step 3 - Add optimistic progress indicators, diff sheet presentation on iOS,
/// and Inspector side-by-side diff binding on macOS.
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
        onRequestChanges: @escaping () -> Void = {}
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
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(issueId, systemImage: "checkmark.shield")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)

                Spacer()

                Text(status.displayLabel)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(statusTint.opacity(0.15), in: Capsule())
                    .foregroundStyle(statusTint)
            }

            Text(title)
                .font(.headline)

            Text(summary)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Label("\(filesChanged) files", systemImage: "doc.text")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("+\(additions)")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.green)

                Text("-\(deletions)")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.red)
            }

            HStack(spacing: 8) {
                Button("Approve & Merge", action: onApprove)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(status == .approved)

                Button("View Diff", action: onViewDiff)
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                Button("Request Changes", action: onRequestChanges)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(status == .approved)
            }
        }
        .padding(14)
        .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(statusTint.opacity(0.35), lineWidth: 1)
        )
    }

    private var statusTint: Color {
        switch status {
        case .pending:
            return .orange
        case .approved:
            return .green
        case .changesRequested:
            return .blue
        case .rejected:
            return .red
        }
    }
}
