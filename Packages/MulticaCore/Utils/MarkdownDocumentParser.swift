import Foundation

/// Column alignment in a GitHub-Flavored Markdown pipe table.
public enum MarkdownTableAlignment: String, Sendable, Equatable, Hashable {
    case leading
    case center
    case trailing
}

/// One item in an ordered or unordered Markdown list.
public struct MarkdownListItem: Sendable, Equatable, Hashable {
    public let marker: String
    public let indentLevel: Int
    public let text: String
    public let images: [MarkdownImageNode]

    public init(marker: String, indentLevel: Int = 0, text: String, images: [MarkdownImageNode] = []) {
        self.marker = marker
        self.indentLevel = indentLevel
        self.text = text
        self.images = images
    }
}

/// An extracted image reference from Markdown (`![alt](url)`) or HTML (`<img src="...">`).
public struct MarkdownImageNode: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { "\(urlString)|\(alt)" }
    public let alt: String
    public let urlString: String

    public init(alt: String, urlString: String) {
        self.alt = alt
        self.urlString = urlString
    }
}

/// Structured block-level AST node produced by `MarkdownDocumentParser`.
public enum MarkdownBlock: Sendable, Equatable, Hashable {
    case heading(level: Int, text: String)
    case paragraph(text: String)
    case unorderedList(items: [MarkdownListItem])
    case orderedList(items: [MarkdownListItem])
    case blockquote(blocks: [MarkdownBlock])
    case codeBlock(language: String?, code: String)
    case table(headers: [String], alignments: [MarkdownTableAlignment], rows: [[String]])
    case image(MarkdownImageNode)
    case thematicBreak
}

/// Pure-Swift, cross-platform GitHub-Flavored Markdown block & image parser.
///
/// Supports headings (`#`–`######`), ordered/unordered nested lists, pipe tables, blockquotes,
/// fenced code blocks, thematic breaks, Markdown images (`![alt](url)`), and HTML `<img>` tags.
public enum MarkdownDocumentParser {
    private static let markdownImageRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"!\[([^\]]*)\]\(([^)\s]+)(?:\s+"[^"]*")?\)"#,
        options: []
    )

    private static let htmlImageRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<img\b[^>]*\bsrc\s*=\s*["']([^"']+)["'][^>]*>"#,
        options: [.caseInsensitive]
    )

    private static let htmlAltRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\balt\s*=\s*["']([^"']*)["']"#,
        options: [.caseInsensitive]
    )

    private static let orderedListRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^(\s*)(\d+[.)])\s+(.+)$"#,
        options: []
    )

    private static let unorderedListRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^(\s*)([-*+])\s+(.+)$"#,
        options: []
    )

    private static let headingRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^(#{1,6})\s+(.+?)\s*#*$"#,
        options: []
    )

    /// Extracts all image nodes (`![alt](url)` and `<img src="...">`) from `source`, returning
    /// both the extracted images and the remaining text with image syntax removed.
    public static func extractImages(from source: String) -> (remainingText: String, images: [MarkdownImageNode]) {
        guard source.contains("![") || source.localizedCaseInsensitiveContains("<img") else {
            return (source, [])
        }

        struct MatchRecord {
            let range: NSRange
            let node: MarkdownImageNode
        }

        let ns = source as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        var records: [MatchRecord] = []

        if let regex = markdownImageRegex {
            for match in regex.matches(in: source, range: fullRange) {
                let alt = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                let url = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !url.isEmpty else { continue }
                records.append(MatchRecord(range: match.range, node: MarkdownImageNode(alt: alt, urlString: url)))
            }
        }

        if let regex = htmlImageRegex {
            for match in regex.matches(in: source, range: fullRange) {
                let tagText = ns.substring(with: match.range)
                let url = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !url.isEmpty else { continue }
                var alt = ""
                if let altRegex = htmlAltRegex {
                    let tagNS = tagText as NSString
                    if let altMatch = altRegex.firstMatch(in: tagText, range: NSRange(location: 0, length: tagNS.length)) {
                        alt = tagNS.substring(with: altMatch.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                records.append(MatchRecord(range: match.range, node: MarkdownImageNode(alt: alt, urlString: url)))
            }
        }

        guard !records.isEmpty else { return (source, []) }

        records.sort { $0.range.location < $1.range.location }
        var remaining = ""
        var cursor = 0
        var images: [MarkdownImageNode] = []
        for record in records {
            guard record.range.location >= cursor else { continue }
            if record.range.location > cursor {
                remaining.append(ns.substring(with: NSRange(location: cursor, length: record.range.location - cursor)))
            }
            images.append(record.node)
            cursor = record.range.location + record.range.length
        }
        if cursor < ns.length {
            remaining.append(ns.substring(from: cursor))
        }

        return (remaining.trimmingCharacters(in: .whitespacesAndNewlines), images)
    }

    /// Parses `markdown` into an ordered array of block-level `MarkdownBlock` nodes.
    public static func parse(_ markdown: String) -> [MarkdownBlock] {
        let normalized = MarkdownInlineRepair.isolateFences(markdown)
        let lines = normalized.components(separatedBy: "\n")
        return parseLines(lines)
    }

    private static func parseLines(_ lines: [String]) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                index += 1
                continue
            }

            // 1. Fenced code block (``` or ~~~)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let fenceChar = trimmed.first!
                let fence = String(trimmed.prefix { $0 == fenceChar })
                let languageRaw = String(trimmed.dropFirst(fence.count)).trimmingCharacters(in: .whitespaces)
                let language = languageRaw.isEmpty ? nil : languageRaw
                index += 1
                var codeLines: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if candidate.hasPrefix(fence) && candidate.dropFirst(fence.count).trimmingCharacters(in: .whitespaces).isEmpty {
                        index += 1
                        break
                    }
                    codeLines.append(lines[index])
                    index += 1
                }
                blocks.append(.codeBlock(language: language, code: codeLines.joined(separator: "\n")))
                continue
            }

            // 2. Thematic break (---, ***, ___)
            if isThematicBreak(trimmed) {
                blocks.append(.thematicBreak)
                index += 1
                continue
            }

            // 3. Heading (# ... ######)
            if let heading = parseHeading(trimmed) {
                blocks.append(heading)
                index += 1
                continue
            }

            // 4. Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    guard candidate.hasPrefix(">") else { break }
                    var stripped = String(candidate.dropFirst())
                    if stripped.hasPrefix(" ") {
                        stripped.removeFirst()
                    }
                    quoteLines.append(stripped)
                    index += 1
                }
                let innerBlocks = parseLines(quoteLines)
                if !innerBlocks.isEmpty {
                    blocks.append(.blockquote(blocks: innerBlocks))
                }
                continue
            }

            // 5. GFM Pipe Table (header line + separator line)
            if index + 1 < lines.count,
               let alignments = parseTableSeparator(lines[index + 1]),
               let headers = parseTableRow(line),
               !headers.isEmpty {
                index += 2
                var rows: [[String]] = []
                while index < lines.count {
                    let rowLine = lines[index].trimmingCharacters(in: .whitespaces)
                    guard !rowLine.isEmpty, rowLine.contains("|"), let cells = parseTableRow(lines[index]) else {
                        break
                    }
                    var padded = cells
                    if padded.count < headers.count {
                        padded.append(contentsOf: Array(repeating: "", count: headers.count - padded.count))
                    } else if padded.count > headers.count {
                        padded = Array(padded.prefix(headers.count))
                    }
                    rows.append(padded)
                    index += 1
                }
                let normalizedAlignments: [MarkdownTableAlignment]
                if alignments.count < headers.count {
                    normalizedAlignments = alignments + Array(repeating: .leading, count: headers.count - alignments.count)
                } else {
                    normalizedAlignments = Array(alignments.prefix(headers.count))
                }
                blocks.append(.table(headers: headers, alignments: normalizedAlignments, rows: rows))
                continue
            }

            // 6. Unordered list (-, *, +)
            if parseUnorderedListLine(line) != nil {
                var items: [MarkdownListItem] = []
                while index < lines.count {
                    if let item = parseUnorderedListLine(lines[index]) {
                        items.append(item)
                        index += 1
                    } else {
                        break
                    }
                }
                blocks.append(.unorderedList(items: items))
                continue
            }

            // 7. Ordered list (1. / 1))
            if parseOrderedListLine(line) != nil {
                var items: [MarkdownListItem] = []
                while index < lines.count {
                    if let item = parseOrderedListLine(lines[index]) {
                        items.append(item)
                        index += 1
                    } else {
                        break
                    }
                }
                blocks.append(.orderedList(items: items))
                continue
            }

            // 8. Standalone image line(s)
            let extractedLine = extractImages(from: trimmed)
            if !extractedLine.images.isEmpty && extractedLine.remainingText.isEmpty {
                for image in extractedLine.images {
                    blocks.append(.image(image))
                }
                index += 1
                continue
            }

            // 9. Paragraph (collect contiguous lines until blank or next block starter)
            var paragraphLines: [String] = []
            while index < lines.count {
                let candidate = lines[index]
                let candidateTrimmed = candidate.trimmingCharacters(in: .whitespaces)
                if candidateTrimmed.isEmpty { break }
                if !paragraphLines.isEmpty {
                    if candidateTrimmed.hasPrefix("```") || candidateTrimmed.hasPrefix("~~~")
                        || candidateTrimmed.hasPrefix(">")
                        || isThematicBreak(candidateTrimmed)
                        || parseHeading(candidateTrimmed) != nil
                        || parseUnorderedListLine(candidate) != nil
                        || parseOrderedListLine(candidate) != nil {
                        break
                    }
                    if index + 1 < lines.count,
                       parseTableSeparator(lines[index + 1]) != nil,
                       parseTableRow(candidate) != nil {
                        break
                    }
                }
                let candidateImages = extractImages(from: candidateTrimmed)
                if !candidateImages.images.isEmpty {
                    if !paragraphLines.isEmpty {
                        blocks.append(.paragraph(text: paragraphLines.joined(separator: "\n")))
                        paragraphLines.removeAll()
                    }
                    if !candidateImages.remainingText.isEmpty {
                        blocks.append(.paragraph(text: candidateImages.remainingText))
                    }
                    for img in candidateImages.images {
                        blocks.append(.image(img))
                    }
                    index += 1
                    continue
                }
                paragraphLines.append(candidate)
                index += 1
            }
            if !paragraphLines.isEmpty {
                blocks.append(.paragraph(text: paragraphLines.joined(separator: "\n")))
            }
        }

        return blocks.isEmpty ? [.paragraph(text: "")] : blocks
    }

    // MARK: - Line Matchers

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        let stripped = trimmed.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3 else { return false }
        let chars = Set(stripped)
        return chars.count == 1 && (chars.contains("-") || chars.contains("*") || chars.contains("_"))
    }

    private static func parseHeading(_ trimmed: String) -> MarkdownBlock? {
        guard trimmed.hasPrefix("#"), let regex = headingRegex else { return nil }
        let ns = trimmed as NSString
        guard let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let level = match.range(at: 1).length
        let text = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
        return .heading(level: level, text: text)
    }

    private static func parseUnorderedListLine(_ line: String) -> MarkdownListItem? {
        guard let regex = unorderedListRegex else { return nil }
        let ns = line as NSString
        guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let indent = ns.substring(with: match.range(at: 1)).count / 2
        let marker = ns.substring(with: match.range(at: 2))
        let rawText = ns.substring(with: match.range(at: 3))
        return peeledListItem(marker: marker, indent: indent, rawText: rawText)
    }

    private static func parseOrderedListLine(_ line: String) -> MarkdownListItem? {
        guard let regex = orderedListRegex else { return nil }
        let ns = line as NSString
        guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let indent = ns.substring(with: match.range(at: 1)).count / 2
        let marker = ns.substring(with: match.range(at: 2))
        let rawText = ns.substring(with: match.range(at: 3))
        return peeledListItem(marker: marker, indent: indent, rawText: rawText)
    }

    /// A line like `- - **child**` captures the inner marker as text. Peel those so nested
    /// markers are structure, and bold / inline code stay in the item text for inline rendering.
    private static func peeledListItem(marker: String, indent: Int, rawText: String) -> MarkdownListItem {
        var level = indent
        var text = rawText
        var images: [MarkdownImageNode] = []
        while level < 6 {
            let candidate = text
            if let inner = matchListMarker(in: candidate) {
                level += 1
                text = inner
                continue
            }
            break
        }
        let extracted = extractImages(from: text)
        images.append(contentsOf: extracted.images)
        return MarkdownListItem(
            marker: marker,
            indentLevel: min(level, 6),
            text: extracted.remainingText,
            images: images
        )
    }

    private static func matchListMarker(in text: String) -> String? {
        let trimmed = text
        guard let unordered = unorderedListRegex,
              let ordered = orderedListRegex else { return nil }
        let ns = trimmed as NSString
        let range = NSRange(location: 0, length: ns.length)
        if let match = unordered.firstMatch(in: trimmed, range: range) {
            return ns.substring(with: match.range(at: 3))
        }
        if let match = ordered.firstMatch(in: trimmed, range: range) {
            return ns.substring(with: match.range(at: 3))
        }
        return nil
    }

    private static func parseTableRow(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        var inner = trimmed
        if inner.hasPrefix("|") { inner.removeFirst() }
        if inner.hasSuffix("|") { inner.removeLast() }
        let cells = inner.components(separatedBy: "|").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        return cells.isEmpty ? nil : cells
    }

    private static func parseTableSeparator(_ line: String) -> [MarkdownTableAlignment]? {
        guard let cells = parseTableRow(line), !cells.isEmpty else { return nil }
        var alignments: [MarkdownTableAlignment] = []
        for cell in cells {
            let clean = cell.replacingOccurrences(of: " ", with: "")
            guard clean.count >= 3 else { return nil }
            let startsColon = clean.hasPrefix(":")
            let endsColon = clean.hasSuffix(":")
            let core = clean.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            guard core.count >= 1, core.allSatisfy({ $0 == "-" }) else { return nil }
            if startsColon && endsColon {
                alignments.append(.center)
            } else if endsColon {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments
    }

    /// Splits a streaming Markdown buffer into a finalized `stablePrefix` (whose blocks can be
    /// fetched from `MessageRenderCache` without re-parsing) and a growing `activeTail` that
    /// should be parsed freshly.
    ///
    /// Splitting only occurs on blank-line boundaries (`\n\n`) that lie outside open fenced
    /// code blocks (` ``` ` or `~~~`), so unclosed code fences are never torn in half.
    public static func splitStreamingPrefixAndTail(_ markdown: String) -> (stablePrefix: String, activeTail: String) {
        guard markdown.contains("\n\n") else {
            return ("", markdown)
        }

        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var inCodeFence = false
        var fenceChar: Character = "`"
        var fenceLength = 0
        var lastSafeBlankLineIndex: Int? = nil

        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !inCodeFence {
                if let (char, length) = openingFence(in: trimmed) {
                    inCodeFence = true
                    fenceChar = char
                    fenceLength = length
                } else if trimmed.isEmpty && index > 0 && index < lines.count - 1 {
                    lastSafeBlankLineIndex = index
                }
            } else if isClosingFence(trimmed, char: fenceChar, minLength: fenceLength) {
                inCodeFence = false
            }
        }

        guard let splitIndex = lastSafeBlankLineIndex else {
            return ("", normalized)
        }

        let prefix = lines[..<splitIndex].joined(separator: "\n")
        let tail = lines[(splitIndex + 1)...].joined(separator: "\n")
        if prefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ("", normalized)
        }
        return (prefix, tail)
    }

    private static func openingFence(in trimmedLine: String) -> (Character, Int)? {
        guard let first = trimmedLine.first, first == "`" || first == "~" else { return nil }
        var count = 0
        for ch in trimmedLine {
            if ch == first { count += 1 } else { break }
        }
        guard count >= 3 else { return nil }
        return (first, count)
    }

    private static func isClosingFence(_ trimmedLine: String, char: Character, minLength: Int) -> Bool {
        guard trimmedLine.count >= minLength else { return false }
        return trimmedLine.allSatisfy { $0 == char }
    }
}
