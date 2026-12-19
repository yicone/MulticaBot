import Foundation

/// One renderable slice of a Markdown message.
///
/// Consecutive non-interactive blocks (paragraphs, headings, lists, blockquotes,
/// thematic breaks) collapse into a single `.prose` segment so the timeline can
/// host one text view per slice. Fenced code, tables, and images stay standalone.
public enum MarkdownRenderSegment: Equatable, Hashable, Sendable {
    case prose(blocks: [MarkdownBlock])
    case codeBlock(language: String?, code: String)
    case table(headers: [String], alignments: [MarkdownTableAlignment], rows: [[String]])
    case image(MarkdownImageNode)

    public var isProse: Bool {
        if case .prose = self { return true }
        return false
    }
}

/// Splits parsed Markdown into the minimum number of render segments.
public enum MarkdownProseCoalescer: Sendable {
    /// Groups `blocks` so only code, tables, and images break a prose run.
    public static func segments(from blocks: [MarkdownBlock]) -> [MarkdownRenderSegment] {
        var result: [MarkdownRenderSegment] = []
        var prose: [MarkdownBlock] = []

        for block in blocks {
            append(block, prose: &prose, result: &result)
        }
        flushProse(&prose, into: &result)
        if result.isEmpty {
            return [.prose(blocks: [.paragraph(text: "")])]
        }
        return result
    }

    public static func proseSegmentCount(in segments: [MarkdownRenderSegment]) -> Int {
        segments.reduce(0) { $0 + ($1.isProse ? 1 : 0) }
    }

    private static func flushProse(_ prose: inout [MarkdownBlock], into result: inout [MarkdownRenderSegment]) {
        guard !prose.isEmpty else { return }
        result.append(.prose(blocks: prose))
        prose.removeAll(keepingCapacity: true)
    }

    private static func append(
        _ block: MarkdownBlock,
        prose: inout [MarkdownBlock],
        result: inout [MarkdownRenderSegment]
    ) {
        switch block {
        case .codeBlock(let language, let code):
            flushProse(&prose, into: &result)
            result.append(.codeBlock(language: language, code: code))

        case .table(let headers, let alignments, let rows):
            flushProse(&prose, into: &result)
            result.append(.table(headers: headers, alignments: alignments, rows: rows))

        case .image(let node):
            flushProse(&prose, into: &result)
            result.append(.image(node))

        case .unorderedList(let items):
            appendList(items, ordered: false, prose: &prose, result: &result)

        case .orderedList(let items):
            appendList(items, ordered: true, prose: &prose, result: &result)

        case .blockquote(let inner):
            let innerSegments = segments(from: inner)
            if innerSegments.count == 1, case .prose(let innerProse) = innerSegments[0] {
                prose.append(.blockquote(blocks: innerProse))
                return
            }
            for segment in innerSegments {
                switch segment {
                case .prose(let innerProse):
                    prose.append(.blockquote(blocks: innerProse))
                case .codeBlock, .table, .image:
                    flushProse(&prose, into: &result)
                    result.append(segment)
                }
            }

        case .heading, .paragraph, .thematicBreak:
            prose.append(block)
        }
    }

    /// List-item images are standalone views, so they split the surrounding prose.
    private static func appendList(
        _ items: [MarkdownListItem],
        ordered: Bool,
        prose: inout [MarkdownBlock],
        result: inout [MarkdownRenderSegment]
    ) {
        var pending: [MarkdownListItem] = []

        func flushPendingList() {
            guard !pending.isEmpty else { return }
            if ordered {
                prose.append(.orderedList(items: pending))
            } else {
                prose.append(.unorderedList(items: pending))
            }
            pending.removeAll(keepingCapacity: true)
        }

        for item in items {
            if item.images.isEmpty {
                pending.append(item)
                continue
            }
            pending.append(
                MarkdownListItem(
                    marker: item.marker,
                    indentLevel: item.indentLevel,
                    text: item.text,
                    images: []
                )
            )
            flushPendingList()
            flushProse(&prose, into: &result)
            for image in item.images {
                result.append(.image(image))
            }
        }
        flushPendingList()
    }
}
