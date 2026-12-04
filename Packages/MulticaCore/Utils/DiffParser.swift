import Foundation

public enum DiffLineKind: String, Codable, Sendable, Hashable {
    case context
    case addition
    case deletion
    /// `\ No newline at end of file`, attached to the line before it.
    case noNewlineMarker
}

public struct DiffLine: Identifiable, Codable, Sendable, Hashable {
    public let id: UUID
    public let kind: DiffLineKind
    public let oldLineNumber: Int?
    public let newLineNumber: Int?
    /// Line content without the leading `+` / `-` / space marker.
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
    /// The full `@@ -a,b +c,d @@ heading` line.
    public let header: String
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    public let lines: [DiffLine]

    public init(
        id: UUID = UUID(),
        header: String,
        oldStart: Int = 0,
        oldCount: Int = 0,
        newStart: Int = 0,
        newCount: Int = 0,
        lines: [DiffLine]
    ) {
        self.id = id
        self.header = header
        self.oldStart = oldStart
        self.oldCount = oldCount
        self.newStart = newStart
        self.newCount = newCount
        self.lines = lines
    }
}

public enum DiffFileChange: String, Codable, Sendable, Hashable {
    case added
    case deleted
    case modified
    case renamed
}

public struct DiffFile: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    /// Path after the change (the old path for a deleted file).
    public let path: String
    /// Set when the file was renamed.
    public let oldPath: String?
    public let change: DiffFileChange
    public let isBinary: Bool
    public let additions: Int
    public let deletions: Int
    public let hunks: [DiffHunk]

    public init(
        id: String? = nil,
        path: String,
        oldPath: String? = nil,
        change: DiffFileChange = .modified,
        isBinary: Bool = false,
        additions: Int,
        deletions: Int,
        hunks: [DiffHunk] = []
    ) {
        self.id = id ?? path
        self.path = path
        self.oldPath = oldPath
        self.change = change
        self.isBinary = isBinary
        self.additions = additions
        self.deletions = deletions
        self.hunks = hunks
    }

    public var lineCount: Int {
        hunks.reduce(0) { $0 + $1.lines.count }
    }
}

public extension Array where Element == DiffFile {
    var totalAdditions: Int { reduce(0) { $0 + $1.additions } }
    var totalDeletions: Int { reduce(0) { $0 + $1.deletions } }
}

/// Parses unified diffs: `git diff` output with any number of files, and plain `diff -u`.
///
/// Hunk bodies are read by the line counts in their `@@` header, so content lines that look
/// like headers (a deleted line starting with `-- `, for example) stay in the hunk.
public struct DiffParser: Sendable {
    public init() {}

    public func parse(_ unifiedDiff: String) -> [DiffFile] {
        var state = ParseState()
        // `\r\n` is a single Character in Swift, so split on any newline rather than "\n".
        for line in unifiedDiff.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            state.consume(String(line))
        }
        return state.finish()
    }
}

// MARK: - Parsing state

private struct ParseState {
    private var files: [DiffFile] = []
    private var file: FileBuilder?
    private var hunk: HunkBuilder?

    mutating func consume(_ line: String) {
        if hunk != nil, consumeHunkLine(line) {
            return
        }

        if line.hasPrefix("diff --git ") {
            startFile(FileBuilder(gitHeader: line))
        } else if line.hasPrefix("@@") {
            startHunk(header: line)
        } else if line.hasPrefix("--- ") {
            // A plain `diff -u` has no `diff --git` line: `---` opens the next file.
            if file == nil || file?.hasHunks == true || file?.sawOldMarker == true {
                startFile(FileBuilder())
            }
            file?.applyOldMarker(Self.path(fromMarker: line.dropFirst(4)))
        } else if line.hasPrefix("+++ ") {
            if file == nil {
                startFile(FileBuilder())
            }
            file?.applyNewMarker(Self.path(fromMarker: line.dropFirst(4)))
        } else if file != nil {
            file?.applyExtendedHeader(line)
        }
    }

    mutating func finish() -> [DiffFile] {
        closeFile()
        return files
    }

    /// Returns false when the line does not belong to the open hunk.
    private mutating func consumeHunkLine(_ line: String) -> Bool {
        guard var current = hunk else { return false }

        if line.hasPrefix("\\") {
            current.lines.append(DiffLine(kind: .noNewlineMarker, text: String(line.dropFirst(2))))
            hunk = current
            return true
        }

        guard !current.isComplete else {
            closeHunk()
            return false
        }

        let marker = line.first
        let content = String(line.dropFirst())
        switch marker {
        case "+":
            current.appendAddition(content)
        case "-":
            current.appendDeletion(content)
        case " ", nil:
            // Some tools strip the trailing space of an empty context line.
            current.appendContext(content)
        default:
            closeHunk()
            return false
        }
        hunk = current
        return true
    }

    private mutating func startFile(_ builder: FileBuilder) {
        closeFile()
        file = builder
    }

    private mutating func startHunk(header: String) {
        closeHunk()
        if file == nil {
            file = FileBuilder()
        }
        hunk = HunkBuilder(header: header)
    }

    private mutating func closeHunk() {
        guard let finished = hunk else { return }
        file?.append(finished)
        hunk = nil
    }

    private mutating func closeFile() {
        closeHunk()
        if let finished = file?.build(index: files.count) {
            files.append(finished)
        }
        file = nil
    }

    /// `a/Sources/File.swift`, `b/…`, `/dev/null`, optionally followed by a tab and timestamp.
    private static func path(fromMarker raw: Substring) -> String? {
        var value = String(raw)
        if let tab = value.firstIndex(of: "\t") {
            value = String(value[..<tab])
        }
        value = FileBuilder.unquote(value.trimmingCharacters(in: .whitespaces))
        if value == "/dev/null" {
            return nil
        }
        return FileBuilder.strippingSidePrefix(value)
    }
}

private struct HunkBuilder {
    let header: String
    let oldStart: Int
    let oldCount: Int
    let newStart: Int
    let newCount: Int
    var lines: [DiffLine] = []

    private var oldLine: Int
    private var newLine: Int
    private var remainingOld: Int
    private var remainingNew: Int

    init(header: String) {
        self.header = header
        let ranges = Self.parseRanges(header)
        oldStart = ranges.oldStart
        oldCount = ranges.oldCount
        newStart = ranges.newStart
        newCount = ranges.newCount
        oldLine = ranges.oldStart
        newLine = ranges.newStart
        remainingOld = ranges.oldCount
        remainingNew = ranges.newCount
    }

    var isComplete: Bool {
        remainingOld <= 0 && remainingNew <= 0
    }

    mutating func appendAddition(_ text: String) {
        lines.append(DiffLine(kind: .addition, newLineNumber: newLine, text: text))
        newLine += 1
        remainingNew -= 1
    }

    mutating func appendDeletion(_ text: String) {
        lines.append(DiffLine(kind: .deletion, oldLineNumber: oldLine, text: text))
        oldLine += 1
        remainingOld -= 1
    }

    mutating func appendContext(_ text: String) {
        lines.append(DiffLine(kind: .context, oldLineNumber: oldLine, newLineNumber: newLine, text: text))
        oldLine += 1
        newLine += 1
        remainingOld -= 1
        remainingNew -= 1
    }

    func build() -> DiffHunk {
        DiffHunk(
            header: header,
            oldStart: oldStart,
            oldCount: oldCount,
            newStart: newStart,
            newCount: newCount,
            lines: lines
        )
    }

    /// `@@ -12,7 +12,9 @@`; a missing count means 1.
    private static func parseRanges(_ header: String) -> (oldStart: Int, oldCount: Int, newStart: Int, newCount: Int) {
        var old = (start: 0, count: 0)
        var new = (start: 0, count: 0)
        for token in header.split(separator: " ") {
            guard let sign = token.first, sign == "-" || sign == "+" else {
                if token.hasPrefix("@@") && (old.start != 0 || new.start != 0 || old.count != 0 || new.count != 0) {
                    break
                }
                continue
            }
            let parts = token.dropFirst().split(separator: ",", maxSplits: 1)
            guard let start = parts.first.flatMap({ Int($0) }) else { continue }
            let count = parts.count > 1 ? (Int(parts[1]) ?? 1) : 1
            if sign == "-" {
                old = (start, count)
            } else {
                new = (start, count)
            }
        }
        return (old.start, old.count, new.start, new.count)
    }
}

private struct FileBuilder {
    private var oldPath: String?
    private var newPath: String?
    private var renameFrom: String?
    private var renameTo: String?
    private var isNewFile = false
    private var isDeletedFile = false
    private var isBinary = false
    private var hunks: [DiffHunk] = []
    private var additions = 0
    private var deletions = 0
    private(set) var sawOldMarker = false

    var hasHunks: Bool { !hunks.isEmpty }

    init() {}

    /// `diff --git a/old/path b/new/path`
    init(gitHeader: String) {
        let body = gitHeader.dropFirst("diff --git ".count)
        if let split = body.range(of: " b/", options: .backwards) {
            oldPath = Self.strippingSidePrefix(Self.unquote(String(body[..<split.lowerBound])))
            newPath = Self.unquote(String(body[split.upperBound...]))
        } else if let split = body.range(of: " \"b/", options: .backwards) {
            oldPath = Self.strippingSidePrefix(Self.unquote(String(body[..<split.lowerBound])))
            newPath = Self.strippingSidePrefix(Self.unquote(String(body[split.lowerBound...].dropFirst())))
        }
    }

    mutating func applyOldMarker(_ path: String?) {
        sawOldMarker = true
        if let path {
            oldPath = path
        } else {
            isNewFile = true
        }
    }

    mutating func applyNewMarker(_ path: String?) {
        if let path {
            newPath = path
        } else {
            isDeletedFile = true
        }
    }

    mutating func applyExtendedHeader(_ line: String) {
        if line.hasPrefix("new file mode") {
            isNewFile = true
        } else if line.hasPrefix("deleted file mode") {
            isDeletedFile = true
        } else if line.hasPrefix("rename from ") {
            renameFrom = Self.unquote(String(line.dropFirst("rename from ".count)))
        } else if line.hasPrefix("rename to ") {
            renameTo = Self.unquote(String(line.dropFirst("rename to ".count)))
        } else if line.hasPrefix("Binary files ") || line.hasPrefix("GIT binary patch") {
            isBinary = true
        }
    }

    mutating func append(_ hunk: HunkBuilder) {
        for line in hunk.lines {
            switch line.kind {
            case .addition: additions += 1
            case .deletion: deletions += 1
            case .context, .noNewlineMarker: break
            }
        }
        hunks.append(hunk.build())
    }

    func build(index: Int) -> DiffFile? {
        let resolvedOld = renameFrom ?? oldPath
        let resolvedNew = renameTo ?? newPath
        guard let path = (isDeletedFile ? resolvedOld : resolvedNew) ?? resolvedOld ?? resolvedNew
            ?? (hunks.isEmpty ? nil : "untitled") else {
            return nil
        }

        let change: DiffFileChange
        if isNewFile {
            change = .added
        } else if isDeletedFile {
            change = .deleted
        } else if renameFrom != nil || (resolvedOld != nil && resolvedNew != nil && resolvedOld != resolvedNew) {
            change = .renamed
        } else {
            change = .modified
        }

        return DiffFile(
            id: "\(index):\(path)",
            path: path,
            oldPath: change == .renamed ? resolvedOld : nil,
            change: change,
            isBinary: isBinary,
            additions: additions,
            deletions: deletions,
            hunks: hunks
        )
    }

    static func strippingSidePrefix(_ path: String) -> String {
        if path.hasPrefix("a/") || path.hasPrefix("b/") {
            return String(path.dropFirst(2))
        }
        return path
    }

    /// Git quotes paths with unusual characters: `"a/path with \"quote\""`.
    static func unquote(_ path: String) -> String {
        guard path.count >= 2, path.hasPrefix("\""), path.hasSuffix("\"") else { return path }
        return String(path.dropFirst().dropLast())
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }
}
