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

        if FileBuilder.hasUTF8Prefix(line, "diff --git ") {
            startFile(FileBuilder(gitHeader: line))
        } else if FileBuilder.hasUTF8Prefix(line, "@@") {
            startHunk(header: line)
        } else if let oldMarker = FileBuilder.droppingUTF8Prefix("--- ", from: line) {
            // A plain `diff -u` has no `diff --git` line: `---` opens the next file.
            if file == nil || file?.hasHunks == true || file?.sawOldMarker == true {
                startFile(FileBuilder())
            }
            file?.applyOldMarker(Self.path(fromMarker: oldMarker))
        } else if let newMarker = FileBuilder.droppingUTF8Prefix("+++ ", from: line) {
            if file == nil {
                startFile(FileBuilder())
            }
            file?.applyNewMarker(Self.path(fromMarker: newMarker))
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

        if line.utf8.first == UInt8(ascii: "\\") {
            let text: String
            if let rest = FileBuilder.droppingUTF8Prefix("\\ ", from: line) {
                text = String(decoding: rest, as: UTF8.self)
            } else {
                text = String(line.unicodeScalars.dropFirst(2))
            }
            current.lines.append(DiffLine(kind: .noNewlineMarker, text: text))
            hunk = current
            return true
        }

        guard !current.isComplete else {
            closeHunk()
            return false
        }

        switch line.utf8.first {
        case UInt8(ascii: "+"):
            current.appendAddition(String(decoding: line.utf8.dropFirst(), as: UTF8.self))
        case UInt8(ascii: "-"):
            current.appendDeletion(String(decoding: line.utf8.dropFirst(), as: UTF8.self))
        case UInt8(ascii: " "):
            current.appendContext(String(decoding: line.utf8.dropFirst(), as: UTF8.self))
        case nil:
            // Some tools strip the trailing space of an empty context line.
            current.appendContext("")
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
    private static func path(fromMarker rawBytes: Substring.UTF8View) -> String? {
        let bytes = Array(rawBytes.drop(while: { $0 == UInt8(ascii: " ") }))

        let value: String
        if let quoteEnd = FileBuilder.endOfQuotedToken(in: bytes, startingAt: 0) {
            let trailing = bytes[quoteEnd...].drop(while: { $0 == UInt8(ascii: " ") })
            if trailing.isEmpty || trailing.first == UInt8(ascii: "\t") {
                value = FileBuilder.unquote(String(decoding: bytes[0..<quoteEnd], as: UTF8.self))
            } else {
                value = Self.unquotedMarkerPath(from: bytes)
            }
        } else {
            value = Self.unquotedMarkerPath(from: bytes)
        }

        if value.utf8.elementsEqual("/dev/null".utf8) {
            return nil
        }
        return FileBuilder.strippingSidePrefix(value)
    }

    private static func unquotedMarkerPath(from bytes: [UInt8]) -> String {
        let slice: ArraySlice<UInt8>
        if let tabIndex = bytes.firstIndex(of: UInt8(ascii: "\t")) {
            // A tab explicitly terminates the path (Git emits a trailing tab for paths ending in spaces).
            slice = bytes[..<tabIndex]
        } else {
            slice = FileBuilder.trimmingASCIISpaces(bytes[...])
        }
        return FileBuilder.unquote(String(decoding: slice, as: UTF8.self))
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
        for token in header.utf8.split(separator: UInt8(ascii: " ")) {
            guard let sign = token.first, sign == UInt8(ascii: "-") || sign == UInt8(ascii: "+") else {
                if token.starts(with: "@@".utf8) && (old.start != 0 || new.start != 0 || old.count != 0 || new.count != 0) {
                    break
                }
                continue
            }
            let parts = token.dropFirst().split(separator: UInt8(ascii: ","), maxSplits: 1)
            guard let firstPart = parts.first,
                  let start = Int(String(decoding: firstPart, as: UTF8.self))
            else {
                continue
            }
            let count = parts.count > 1 ? (Int(String(decoding: parts[1], as: UTF8.self)) ?? 1) : 1
            if sign == UInt8(ascii: "-") {
                old = (start, count)
            } else {
                new = (start, count)
            }
        }
        return (old.start, old.count, new.start, new.count)
    }
}

struct FileBuilder {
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
        guard let bodyUTF8 = Self.droppingUTF8Prefix("diff --git ", from: gitHeader) else {
            return
        }
        let bytes = Array(bodyUTF8)

        // Case 1: Old path is C-quoted (`"a/..." <new>`), where `<new>` may be quoted or unquoted.
        if let firstEnd = Self.endOfQuotedToken(in: bytes, startingAt: 0),
           firstEnd + 1 < bytes.count,
           bytes[firstEnd] == UInt8(ascii: " ")
        {
            let rawOld = String(decoding: bytes[0..<firstEnd], as: UTF8.self)
            let rawNew = String(decoding: bytes[(firstEnd + 1)...], as: UTF8.self)
            oldPath = Self.strippingSidePrefix(Self.unquote(rawOld))
            newPath = Self.strippingSidePrefix(Self.unquote(rawNew))
            return
        }

        // Case 2: Old path is unquoted and new path is C-quoted (`a/... "b/..."`).
        if bytes.last == UInt8(ascii: "\"") {
            var i = 2
            while i < bytes.count {
                if bytes[i] == UInt8(ascii: "\""),
                   bytes[i - 1] == UInt8(ascii: " "),
                   Self.endOfQuotedToken(in: bytes, startingAt: i) == bytes.count
                {
                    let rawOld = String(decoding: bytes[0 ..< (i - 1)], as: UTF8.self)
                    let rawNew = String(decoding: bytes[i...], as: UTF8.self)
                    oldPath = Self.strippingSidePrefix(rawOld)
                    newPath = Self.strippingSidePrefix(Self.unquote(rawNew))
                    return
                }
                i += 1
            }
        }

        // Case 3: Both paths unquoted and identical (`a/<path> b/<path>`), including paths containing `" b/"`.
        if bytes.count >= 7,
           (bytes.count - 5).isMultiple(of: 2),
           bytes[0] == UInt8(ascii: "a"),
           bytes[1] == UInt8(ascii: "/")
        {
            let pathLen = (bytes.count - 5) / 2
            let sepIndex = 2 + pathLen
            if bytes[sepIndex] == UInt8(ascii: " "),
               bytes[sepIndex + 1] == UInt8(ascii: "b"),
               bytes[sepIndex + 2] == UInt8(ascii: "/"),
               bytes[2..<sepIndex] == bytes[(sepIndex + 3)..<bytes.count]
            {
                let path = String(decoding: bytes[2..<sepIndex], as: UTF8.self)
                oldPath = path
                newPath = path
                return
            }
        }

        // Case 4: Both paths unquoted and different (e.g., rename), or fallback for malformed headers.
        if let split = Self.lastRange(of: Array(" b/".utf8), in: bytes) {
            let rawOld = String(decoding: bytes[..<split.lowerBound], as: UTF8.self)
            let rawNew = String(decoding: bytes[split.upperBound...], as: UTF8.self)
            oldPath = Self.strippingSidePrefix(Self.unquote(rawOld))
            newPath = Self.unquote(rawNew)
        } else if let split = Self.lastRange(of: Array(" \"b/".utf8), in: bytes) {
            let rawOld = String(decoding: bytes[..<split.lowerBound], as: UTF8.self)
            let rawNew = String(decoding: bytes[(split.lowerBound + 1)...], as: UTF8.self)
            oldPath = Self.strippingSidePrefix(Self.unquote(rawOld))
            newPath = Self.strippingSidePrefix(Self.unquote(rawNew))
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
        if Self.hasUTF8Prefix(line, "new file mode") {
            isNewFile = true
        } else if Self.hasUTF8Prefix(line, "deleted file mode") {
            isDeletedFile = true
        } else if let fromBytes = Self.droppingUTF8Prefix("rename from ", from: line) {
            renameFrom = Self.unquote(String(decoding: fromBytes, as: UTF8.self))
        } else if let toBytes = Self.droppingUTF8Prefix("rename to ", from: line) {
            renameTo = Self.unquote(String(decoding: toBytes, as: UTF8.self))
        } else if Self.hasUTF8Prefix(line, "Binary files ") || Self.hasUTF8Prefix(line, "GIT binary patch") {
            isBinary = true
        }
    }

    fileprivate mutating func append(_ hunk: HunkBuilder) {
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

        let pathsDiffer: Bool
        if let resolvedOld, let resolvedNew {
            pathsDiffer = !resolvedOld.utf8.elementsEqual(resolvedNew.utf8)
        } else {
            pathsDiffer = false
        }

        let change: DiffFileChange
        if isNewFile {
            change = .added
        } else if isDeletedFile {
            change = .deleted
        } else if renameFrom != nil || pathsDiffer {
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
        if let stripped = Self.droppingUTF8Prefix("a/", from: path) ?? Self.droppingUTF8Prefix("b/", from: path) {
            return String(decoding: stripped, as: UTF8.self)
        }
        return path
    }

    static func hasUTF8Prefix(_ string: String, _ prefix: String) -> Bool {
        string.utf8.starts(with: prefix.utf8)
    }

    static func droppingUTF8Prefix(_ prefix: String, from string: String) -> Substring.UTF8View? {
        let prefixUTF8 = prefix.utf8
        guard string.utf8.starts(with: prefixUTF8) else { return nil }
        return string.utf8.dropFirst(prefixUTF8.count)
    }

    static func trimmingASCIISpaces(_ bytes: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        var start = bytes.startIndex
        var end = bytes.endIndex
        while start < end, bytes[start] == UInt8(ascii: " ") {
            start += 1
        }
        while end > start, bytes[end - 1] == UInt8(ascii: " ") {
            end -= 1
        }
        return bytes[start..<end]
    }

    private static func lastRange(of needle: [UInt8], in haystack: [UInt8]) -> Range<Int>? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        for start in stride(from: haystack.count - needle.count, through: 0, by: -1) {
            if haystack[start ..< (start + needle.count)].elementsEqual(needle) {
                return start ..< (start + needle.count)
            }
        }
        return nil
    }

    /// Finds the byte index immediately after a Git C-quoted token starting at `start`.
    static func endOfQuotedToken(in bytes: [UInt8], startingAt start: Int) -> Int? {
        guard start < bytes.count, bytes[start] == UInt8(ascii: "\"") else { return nil }
        var i = start + 1
        while i < bytes.count {
            let byte = bytes[i]
            if byte == UInt8(ascii: "\\") {
                guard i + 1 < bytes.count else { return nil }
                i += 2
                continue
            }
            if byte == UInt8(ascii: "\"") {
                return i + 1
            }
            i += 1
        }
        return nil
    }

    /// Decodes a Git C-quoted path (`"..."`) in a single pass at the UTF-8 byte level,
    /// matching Git's `unquote_c_style` semantics. Unquoted paths are returned unchanged.
    static func unquote(_ path: String) -> String {
        let utf8 = path.utf8
        guard utf8.count >= 2,
              utf8.first == UInt8(ascii: "\""),
              utf8.last == UInt8(ascii: "\"")
        else {
            return path
        }

        let bytes = Array(utf8)
        let end = bytes.count - 1
        var output: [UInt8] = []
        output.reserveCapacity(end - 1)

        var i = 1
        while i < end {
            let byte = bytes[i]
            guard byte == UInt8(ascii: "\\") else {
                output.append(byte)
                i += 1
                continue
            }

            guard i + 1 < end else {
                // Truncated trailing backslash: preserve literally without crashing.
                output.append(byte)
                break
            }

            let next = bytes[i + 1]
            switch next {
            case UInt8(ascii: "a"):
                output.append(0x07)
                i += 2
            case UInt8(ascii: "b"):
                output.append(0x08)
                i += 2
            case UInt8(ascii: "t"):
                output.append(0x09)
                i += 2
            case UInt8(ascii: "n"):
                output.append(0x0A)
                i += 2
            case UInt8(ascii: "v"):
                output.append(0x0B)
                i += 2
            case UInt8(ascii: "f"):
                output.append(0x0C)
                i += 2
            case UInt8(ascii: "r"):
                output.append(0x0D)
                i += 2
            case UInt8(ascii: "\""):
                output.append(UInt8(ascii: "\""))
                i += 2
            case UInt8(ascii: "\\"):
                output.append(UInt8(ascii: "\\"))
                i += 2
            case UInt8(ascii: "0")...UInt8(ascii: "3"):
                if i + 3 < end,
                   let d1 = Self.octalDigit(bytes[i + 2]),
                   let d2 = Self.octalDigit(bytes[i + 3])
                {
                    let d0 = next - UInt8(ascii: "0")
                    output.append((d0 << 6) | (d1 << 3) | d2)
                    i += 4
                } else {
                    // Truncated or malformed octal escape: preserve literally.
                    output.append(byte)
                    output.append(next)
                    i += 2
                }
            default:
                // Invalid or out-of-range (e.g. \400..\777) escape: preserve literally.
                output.append(byte)
                output.append(next)
                i += 2
            }
        }

        return String(decoding: output, as: UTF8.self)
    }

    private static func octalDigit(_ byte: UInt8) -> UInt8? {
        guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "7") else { return nil }
        return byte - UInt8(ascii: "0")
    }
}
