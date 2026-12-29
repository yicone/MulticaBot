import Foundation

/// A single matched occurrence inside a conversation thread.
public struct ConversationSearchMatch: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let messageId: UUID
    public let messageIndex: Int
    /// 0-based occurrence index among rendered matches within this message.
    public let occurrenceIndexInMessage: Int
    public let previewSnippet: String

    public init(
        messageId: UUID,
        messageIndex: Int,
        occurrenceIndexInMessage: Int,
        previewSnippet: String = ""
    ) {
        self.id = "\(messageId.uuidString)#\(occurrenceIndexInMessage)"
        self.messageId = messageId
        self.messageIndex = messageIndex
        self.occurrenceIndexInMessage = occurrenceIndexInMessage
        self.previewSnippet = previewSnippet
    }
}

/// Pure text segment output for highlighting search matches in plain strings and unit tests.
public struct TextHighlightSegment: Equatable, Hashable, Sendable {
    public let text: String
    public let isMatch: Bool
    public let isActiveMatch: Bool
    public let occurrenceIndex: Int?

    public init(
        text: String,
        isMatch: Bool,
        isActiveMatch: Bool = false,
        occurrenceIndex: Int? = nil
    ) {
        self.text = text
        self.isMatch = isMatch
        self.isActiveMatch = isActiveMatch
        self.occurrenceIndex = occurrenceIndex
    }
}

/// Stateful controller for in-conversation search queries, hit indexing, and wrap-around navigation.
public struct ConversationSearchState: Equatable, Sendable {
    public private(set) var query: String = ""
    public private(set) var matches: [ConversationSearchMatch] = []
    public private(set) var activeIndex: Int = 0

    public init() {}

    public var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var hasActiveQuery: Bool {
        !trimmedQuery.isEmpty
    }

    public var activeMatch: ConversationSearchMatch? {
        guard !matches.isEmpty, activeIndex >= 0, activeIndex < matches.count else {
            return nil
        }
        return matches[activeIndex]
    }

    /// 1-based counter label (e.g. `1 / 4`, or `0 / 0` when there are no matches).
    public var counterText: String {
        guard !matches.isEmpty else { return "0 / 0" }
        return "\(activeIndex + 1) / \(matches.count)"
    }

    /// The one focused hit of this conversation.
    public var focus: ConversationSearchFocus? {
        guard hasActiveQuery, let activeMatch else { return nil }
        return ConversationSearchFocus(activeMatch)
    }

    /// Returns the active occurrence index within `messageId` if it holds the currently active hit.
    public func activeOccurrenceIndex(for messageId: UUID) -> Int? {
        focus?.activeOccurrenceIndex(for: messageId)
    }

    /// Highlight inputs for one message row. Unmatched rows always resolve to `.none`.
    public func rowHighlight(for messageId: UUID) -> ConversationSearchRowHighlight {
        ConversationSearchRowHighlight.resolve(
            messageId: messageId,
            query: trimmedQuery,
            isMatched: hasMatch(in: messageId),
            focus: focus
        )
    }

    /// Adopts a background scan. A rescan of the same query keeps the focused hit.
    public mutating func adopt(_ scanned: ConversationSearchState) {
        let previous = self
        self = scanned
        guard previous.query == scanned.query,
              let previousId = previous.activeMatch?.id,
              let preserved = matches.firstIndex(where: { $0.id == previousId }) else { return }
        activeIndex = preserved
    }

    public func hasMatch(in messageId: UUID) -> Bool {
        matches.contains { $0.messageId == messageId }
    }

    /// Recomputes matches against `messages`. Preserves the currently focused match ID when
    /// `messages` refreshes for the same query; resets to the first match when `query` changes.
    @discardableResult
    public mutating func update(query newQuery: String, in messages: [ChatMessageItem]) -> ConversationSearchMatch? {
        let queryChanged = newQuery != query
        let previousMatchId = activeMatch?.id
        query = newQuery
        matches = ConversationSearchEngine.findMatches(query: newQuery, in: messages)

        guard !matches.isEmpty else {
            activeIndex = 0
            return nil
        }

        if !queryChanged,
           let previousMatchId,
           let preservedIndex = matches.firstIndex(where: { $0.id == previousMatchId }) {
            activeIndex = preservedIndex
        } else {
            activeIndex = 0
        }
        return activeMatch
    }

    /// Moves to the next match with wrap-around.
    @discardableResult
    public mutating func nextMatch() -> ConversationSearchMatch? {
        guard !matches.isEmpty else {
            activeIndex = 0
            return nil
        }
        activeIndex = (activeIndex + 1) % matches.count
        return matches[activeIndex]
    }

    /// Moves to the previous match with wrap-around.
    @discardableResult
    public mutating func previousMatch() -> ConversationSearchMatch? {
        guard !matches.isEmpty else {
            activeIndex = 0
            return nil
        }
        activeIndex = (activeIndex - 1 + matches.count) % matches.count
        return matches[activeIndex]
    }

    /// Clears query, matches, and active index.
    public mutating func clear() {
        query = ""
        matches = []
        activeIndex = 0
    }
}

/// Pure, case-insensitive in-conversation search & highlight-range engine.
public enum ConversationSearchEngine: Sendable {
    /// Extracts raw searchable text for fast pre-filtering of a `ChatMessageItem`.
    public static func searchableText(for item: ChatMessageItem) -> String {
        switch item.content {
        case .userPrompt(let text, _):
            if let webhook = MessageRenderCache.shared.webhookEnvelope(for: text) {
                return "\(webhook.source) \(webhook.summary) \(text)"
            }
            return text
        case .agentText(let markdown, _):
            return markdown
        case .liveRunStatus(_, let currentStep, _, _, _):
            return currentStep
        case .reviewGate(_, let title, _, _, _, let summary, _):
            return summary.isEmpty ? title : "\(title)\n\(summary)"
        case .blockerQuestion(_, let prompt, let options, _):
            if options.isEmpty { return prompt }
            return ([prompt] + options).joined(separator: "\n")
        case .wakeupDivider(_, let title):
            return title ?? ""
        }
    }

    /// Extracts rendered plain text for occurrence counting so counts align with
    /// Markdown-rendered `AttributedString` bubbles without running `cmark-gfm` on non-matching rows.
    public static func renderedSearchableText(for item: ChatMessageItem) -> String {
        switch item.content {
        case .userPrompt(let text, _):
            if let webhook = MessageRenderCache.shared.webhookEnvelope(for: text) {
                return "\(webhook.source) · \(webhook.summary)"
            }
            return renderedMarkdownText(text)
        case .agentText(let markdown, _):
            return renderedMarkdownText(markdown)
        case .liveRunStatus(_, let currentStep, _, _, _):
            return currentStep
        case .reviewGate(_, let title, _, _, _, let summary, _):
            return summary.isEmpty ? title : "\(title)\n\(summary)"
        case .blockerQuestion(_, let prompt, let options, _):
            let plainPrompt = plainInlineMarkdownText(prompt)
            if options.isEmpty { return plainPrompt }
            return ([plainPrompt] + options).joined(separator: "\n")
        case .wakeupDivider(_, let title):
            return title ?? ""
        }
    }

    /// UTF-16 ranges of every rendered match, keyed by message id.
    public static func matchRangesByMessage(
        query: String,
        in messages: [ChatMessageItem]
    ) -> [UUID: [NSRange]] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [:] }
        var result: [UUID: [NSRange]] = [:]
        for item in messages {
            let rendered = renderedSearchableText(for: item)
            let spans = ConversationSearchHighlight.spans(
                in: rendered,
                query: needle,
                occurrenceOffset: 0,
                activeOccurrenceIndex: nil
            )
            if !spans.isEmpty {
                result[item.id] = spans.map(\.range)
            }
        }
        return result
    }

    /// Finds all non-overlapping, case-insensitive ranges of `query` in `text`.
    public static func matchRanges(of query: String, in text: String) -> [Range<String.Index>] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, !text.isEmpty else { return [] }

        var ranges: [Range<String.Index>] = []
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let found = text.range(
                of: needle,
                options: [.caseInsensitive],
                range: searchStart..<text.endIndex
              ) {
            ranges.append(found)
            searchStart = found.upperBound
        }
        return ranges
    }

    /// Splits `text` into contiguous plain and highlighted segments, marking the active occurrence
    /// (offset by `occurrenceOffset` for multi-block messages) when present.
    public static func highlightSegments(
        in text: String,
        query: String,
        activeOccurrenceIndex: Int? = nil,
        occurrenceOffset: Int = 0
    ) -> [TextHighlightSegment] {
        guard !text.isEmpty else { return [] }
        let ranges = matchRanges(of: query, in: text)
        guard !ranges.isEmpty else {
            return [TextHighlightSegment(text: text, isMatch: false)]
        }

        var segments: [TextHighlightSegment] = []
        segments.reserveCapacity(ranges.count * 2 + 1)
        var cursor = text.startIndex

        for (localIndex, range) in ranges.enumerated() {
            if cursor < range.lowerBound {
                segments.append(
                    TextHighlightSegment(
                        text: String(text[cursor..<range.lowerBound]),
                        isMatch: false
                    )
                )
            }
            let globalOccurrence = occurrenceOffset + localIndex
            let isActive = activeOccurrenceIndex == globalOccurrence
            segments.append(
                TextHighlightSegment(
                    text: String(text[range]),
                    isMatch: true,
                    isActiveMatch: isActive,
                    occurrenceIndex: globalOccurrence
                )
            )
            cursor = range.upperBound
        }

        if cursor < text.endIndex {
            segments.append(
                TextHighlightSegment(
                    text: String(text[cursor..<text.endIndex]),
                    isMatch: false
                )
            )
        }
        return segments
    }

    /// Scans all messages in chronological order and returns every case-insensitive match.
    public static func findMatches(
        query: String,
        in messages: [ChatMessageItem]
    ) -> [ConversationSearchMatch] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, !messages.isEmpty else { return [] }

        var results: [ConversationSearchMatch] = []
        for (messageIndex, item) in messages.enumerated() {
            let rawText = searchableText(for: item)
            guard !rawText.isEmpty,
                  rawText.range(of: needle, options: [.caseInsensitive]) != nil else {
                continue
            }

            let rendered = renderedSearchableText(for: item)
            let renderedRanges = ConversationSearchHighlight.spans(in: rendered, query: needle).map { span in
                Range(span.range, in: rendered) ?? rendered.startIndex..<rendered.startIndex
            }
            if !renderedRanges.isEmpty {
                for (occurrenceIndex, range) in renderedRanges.enumerated() {
                    results.append(
                        ConversationSearchMatch(
                            messageId: item.id,
                            messageIndex: messageIndex,
                            occurrenceIndexInMessage: occurrenceIndex,
                            previewSnippet: makeSnippet(in: rendered, around: range)
                        )
                    )
                }
            } else {
                // Matched hidden raw syntax (e.g. a link URL): keep one message-level match so
                // navigation still surfaces the message.
                let rawRanges = matchRanges(of: needle, in: rawText)
                let snippet = rawRanges.first.map { makeSnippet(in: rawText, around: $0) } ?? ""
                results.append(
                    ConversationSearchMatch(
                        messageId: item.id,
                        messageIndex: messageIndex,
                        occurrenceIndexInMessage: 0,
                        previewSnippet: snippet
                    )
                )
            }
        }
        return results
    }

    private static func plainInlineMarkdownText(_ source: String) -> String {
        MessageRenderCache.shared.plainInlineMarkdown(for: source)
    }

    /// Plain text in the same order the bubble renders: prose, code, then table cells.
    static func renderedMarkdownText(_ markdown: String) -> String {
        let segments = MessageRenderCache.shared.coalescedSegments(for: markdown)
        return segments.map(renderedSegmentText).joined(separator: "\n")
    }

    /// Plain text of one rendered segment, excluding decorative list markers.
    public static func renderedSegmentText(_ segment: MarkdownRenderSegment) -> String {
        switch segment {
        case .prose(let blocks):
            return plainText(from: blocks)
        case .codeBlock(_, let code):
            return code
        case .table(let headers, _, let rows):
            let cells = headers + rows.flatMap { $0 }
            return cells.map(plainInlineMarkdownText).joined(separator: "\n")
        case .image(let node):
            return node.alt
        }
    }

    private static func plainText(from blocks: [MarkdownBlock]) -> String {
        blocks.map { block in
            switch block {
            case .heading(_, let text), .paragraph(let text):
                return plainInlineMarkdownText(text)
            case .unorderedList(let items), .orderedList(let items):
                return items.map { plainInlineMarkdownText($0.text) }.joined(separator: "\n")
            case .blockquote(let inner):
                return plainText(from: inner)
            case .thematicBreak:
                return ""
            case .codeBlock(_, let code):
                return code
            case .table(let headers, _, let rows):
                return (headers + rows.flatMap { $0 }).map(plainInlineMarkdownText).joined(separator: "\n")
            case .image(let node):
                return node.alt
            }
        }.joined(separator: "\n")
    }

    private static func makeSnippet(in text: String, around range: Range<String.Index>) -> String {
        let start = text.index(range.lowerBound, offsetBy: -24, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 40, limitedBy: text.endIndex) ?? text.endIndex
        let raw = String(text[start..<end])
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = start > text.startIndex ? "…" : ""
        let suffix = end < text.endIndex ? "…" : ""
        return "\(prefix)\(raw)\(suffix)"
    }
}
