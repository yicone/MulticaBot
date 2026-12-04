import Foundation

public enum DiffLineKind: String, Codable, Sendable, Hashable {
    case context
    case addition
    case deletion
    case header
}

public struct DiffLine: Identifiable, Codable, Sendable, Hashable {
    public let id: UUID
    public let kind: DiffLineKind
    public let oldLineNumber: Int?
    public let newLineNumber: Int?
    public let text: String

    public init(
        id: UUID = UUID(),
        kind: DiffLineKind,
        oldLineNumber: Int? = nil,
        newLineNumber: Int? = nil,
        text: String
    ) {
        self.id = id
        self.kind = kind
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
        self.text = text
    }
}

public struct DiffHunk: Identifiable, Codable, Sendable, Hashable {
    public let id: UUID
    public let header: String
    public let lines: [DiffLine]

    public init(
        id: UUID = UUID(),
        header: String,
        lines: [DiffLine]
    ) {
        self.id = id
        self.header = header
        self.lines = lines
    }
}

public struct DiffFile: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public let path: String
    public let additions: Int
    public let deletions: Int
    public let hunks: [DiffHunk]

    public init(
        id: String? = nil,
        path: String,
        additions: Int,
        deletions: Int,
        hunks: [DiffHunk] = []
    ) {
        self.id = id ?? path
        self.path = path
        self.additions = additions
        self.deletions = deletions
        self.hunks = hunks
    }
}

/// Placeholder unified-diff parser for Step 1.
///
/// TODO: Step 4 - Parse multi-file unified git diffs with accurate line numbers
/// and syntax-token metadata for adaptive iOS/macOS `CodeDiffView`.
public struct DiffParser: Sendable {
    public init() {}

    public func parse(_ unifiedDiff: String) -> [DiffFile] {
        let trimmed = unifiedDiff.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var additions = 0
        var deletions = 0
        var lines: [DiffLine] = []

        for rawLine in trimmed.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.hasPrefix("+") && !line.hasPrefix("+++") {
                additions += 1
                lines.append(DiffLine(kind: .addition, text: line))
            } else if line.hasPrefix("-") && !line.hasPrefix("---") {
                deletions += 1
                lines.append(DiffLine(kind: .deletion, text: line))
            } else if line.hasPrefix("@@") {
                lines.append(DiffLine(kind: .header, text: line))
            } else {
                lines.append(DiffLine(kind: .context, text: line))
            }
        }

        return [
            DiffFile(
                path: "Changes.diff",
                additions: additions,
                deletions: deletions,
                hunks: [DiffHunk(header: "@@ preview @@", lines: lines)]
            )
        ]
    }
}
