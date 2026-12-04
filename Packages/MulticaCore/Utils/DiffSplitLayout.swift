import Foundation

/// One row of a side-by-side diff: the old line on the left, the new line on the right.
public struct DiffSplitRow: Identifiable, Sendable, Hashable {
    /// Unique across hunks and files, so rows from several hunks can share one lazy stack.
    public let id: UUID
    /// Context or deletion; nil when the row only adds a line.
    public let left: DiffLine?
    /// Context or addition; nil when the row only removes a line.
    public let right: DiffLine?

    public init(left: DiffLine?, right: DiffLine?) {
        // Every line belongs to exactly one row, so a line's id identifies its row.
        self.id = left?.id ?? right?.id ?? UUID()
        self.left = left
        self.right = right
    }
}

/// Pairs a hunk's lines for side-by-side display: each run of deletions is aligned with the
/// run of additions that follows it, and context lines appear on both sides.
public enum DiffSplitLayout {
    public static func rows(for hunk: DiffHunk) -> [DiffSplitRow] {
        var rows: [DiffSplitRow] = []
        var deletions: [DiffLine] = []
        var additions: [DiffLine] = []

        func flush() {
            for index in 0..<max(deletions.count, additions.count) {
                rows.append(
                    DiffSplitRow(
                        left: index < deletions.count ? deletions[index] : nil,
                        right: index < additions.count ? additions[index] : nil
                    )
                )
            }
            deletions.removeAll(keepingCapacity: true)
            additions.removeAll(keepingCapacity: true)
        }

        var lastKind: DiffLineKind = .context
        for line in hunk.lines {
            switch line.kind {
            case .deletion:
                // A deletion after additions starts a new change block.
                if !additions.isEmpty {
                    flush()
                }
                deletions.append(line)
                lastKind = .deletion
            case .addition:
                additions.append(line)
                lastKind = .addition
            case .context:
                flush()
                rows.append(DiffSplitRow(left: line, right: line))
                lastKind = .context
            case .noNewlineMarker:
                switch lastKind {
                case .deletion:
                    deletions.append(line)
                case .addition:
                    additions.append(line)
                case .context, .noNewlineMarker:
                    flush()
                    rows.append(DiffSplitRow(left: line, right: line))
                }
            }
        }
        flush()
        return rows
    }
}
