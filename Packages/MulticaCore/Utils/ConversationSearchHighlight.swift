import Foundation
#if os(macOS)
import AppKit
#endif

/// One rendered search hit inside a plain-text string.
public struct ConversationSearchHighlightSpan: Equatable, Sendable {
    public let range: NSRange
    public let occurrenceIndex: Int
    public let isActive: Bool

    public init(range: NSRange, occurrenceIndex: Int, isActive: Bool) {
        self.range = range
        self.occurrenceIndex = occurrenceIndex
        self.isActive = isActive
    }
}

/// The single focused search hit of a conversation.
public struct ConversationSearchFocus: Equatable, Sendable {
    public let messageId: UUID
    public let occurrenceIndex: Int

    public init(messageId: UUID, occurrenceIndex: Int) {
        self.messageId = messageId
        self.occurrenceIndex = occurrenceIndex
    }

    public init(_ match: ConversationSearchMatch) {
        self.init(messageId: match.messageId, occurrenceIndex: match.occurrenceIndexInMessage)
    }

    /// The focused occurrence inside `messageId`, or `nil` when focus lives elsewhere.
    public func activeOccurrenceIndex(for messageId: UUID) -> Int? {
        self.messageId == messageId ? occurrenceIndex : nil
    }

    /// Messages whose highlight must be repainted when focus moves: the old and the new owner.
    public static func affectedMessageIds(
        from previous: ConversationSearchFocus?,
        to next: ConversationSearchFocus?
    ) -> Set<UUID> {
        guard previous != next else { return [] }
        var ids = Set<UUID>()
        if let previous { ids.insert(previous.messageId) }
        if let next { ids.insert(next.messageId) }
        return ids
    }
}

/// Search highlight inputs handed to one message row.
public struct ConversationSearchRowHighlight: Equatable, Sendable {
    public let query: String
    public let activeOccurrenceIndex: Int?

    public static let none = ConversationSearchRowHighlight(query: "", activeOccurrenceIndex: nil)

    public init(query: String, activeOccurrenceIndex: Int?) {
        self.query = query
        self.activeOccurrenceIndex = query.isEmpty ? nil : activeOccurrenceIndex
    }

    public static func resolve(
        messageId: UUID,
        query: String,
        isMatched: Bool,
        focus: ConversationSearchFocus?
    ) -> ConversationSearchRowHighlight {
        guard isMatched, !query.isEmpty else { return .none }
        return ConversationSearchRowHighlight(
            query: query,
            activeOccurrenceIndex: focus?.activeOccurrenceIndex(for: messageId)
        )
    }
}

/// The occurrence indices owned by one rendered segment or table cell.
public struct ConversationSearchOccurrenceRange: Equatable, Sendable {
    public let offset: Int
    public let count: Int

    public init(offset: Int, count: Int) {
        self.offset = offset
        self.count = count
    }

    /// `active` only when this range owns it, so two segments can never share the focus.
    public func activeOccurrenceIndex(_ active: Int?) -> Int? {
        guard let active, active >= offset, active < offset + count else { return nil }
        return active
    }
}

/// Marks decorative characters (list markers, rules) that search does not count.
public enum SearchDecorationAttribute: AttributedStringKey {
    public typealias Value = Bool
    public static let name = "MulticaSearchDecoration"
}

public extension NSAttributedString.Key {
    static let searchDecoration = NSAttributedString.Key(SearchDecorationAttribute.name)
}

/// Shared search highlight colors, as sRGB components, for both platforms.
public struct SearchHighlightColor: Equatable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public static func background(isActive: Bool, isUserBubble: Bool, isDark: Bool) -> SearchHighlightColor {
        if isActive {
            return SearchHighlightColor(red: 1.0, green: 0.55, blue: 0.0, alpha: isUserBubble || isDark ? 1.0 : 0.85)
        }
        if isUserBubble {
            return SearchHighlightColor(red: 1.0, green: 0.95, blue: 0.55, alpha: 1.0)
        }
        if isDark {
            return SearchHighlightColor(red: 1.0, green: 0.93, blue: 0.35, alpha: 0.30)
        }
        return SearchHighlightColor(red: 1.0, green: 0.92, blue: 0.30, alpha: 0.50)
    }

    /// Foreground for a hit, or `nil` to keep the text's own color.
    public static func foreground(isActive: Bool, isUserBubble: Bool) -> SearchHighlightColor? {
        guard isActive || isUserBubble else { return nil }
        return SearchHighlightColor(red: 0, green: 0, blue: 0, alpha: 1)
    }
}

/// Finds case-insensitive keyword ranges for a render-layer highlight overlay.
public enum ConversationSearchHighlight {
    public static func spans(
        in text: String,
        query: String,
        occurrenceOffset: Int = 0,
        activeOccurrenceIndex: Int? = nil,
        excludedRanges: [NSRange] = []
    ) -> [ConversationSearchHighlightSpan] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, !text.isEmpty else { return [] }

        let source = text as NSString
        let haystack: NSString
        let offsets: [Int]?
        if !excludedRanges.isEmpty || source.range(of: ProseSoftBreak.marker).location != NSNotFound {
            (haystack, offsets) = searchableUnits(source, excluding: excludedRanges)
        } else {
            haystack = source
            offsets = nil
        }

        var result: [ConversationSearchHighlightSpan] = []
        var searchRange = NSRange(location: 0, length: haystack.length)
        var occurrence = occurrenceOffset
        while searchRange.length > 0 {
            let found = haystack.range(of: needle, options: [.caseInsensitive], range: searchRange)
            guard found.location != NSNotFound, found.length > 0 else { break }
            let range: NSRange
            if let offsets {
                let start = offsets[found.location]
                let end = offsets[found.location + found.length - 1] + 1
                range = NSRange(location: start, length: end - start)
            } else {
                range = found
            }
            result.append(
                ConversationSearchHighlightSpan(
                    range: range,
                    occurrenceIndex: occurrence,
                    isActive: activeOccurrenceIndex == occurrence
                )
            )
            occurrence += 1
            let next = found.location + found.length
            searchRange = NSRange(location: next, length: haystack.length - next)
        }
        return result
    }

    public static func spans(
        in text: AttributedString,
        query: String,
        occurrenceOffset: Int = 0,
        activeOccurrenceIndex: Int? = nil
    ) -> [ConversationSearchHighlightSpan] {
        guard !query.isEmpty else { return [] }
        let plain = String(text.characters)
        var excluded: [NSRange] = []
        for (decoration, range) in text.runs[SearchDecorationAttribute.self] where decoration == true {
            excluded.append(NSRange(range, in: text))
        }
        return spans(
            in: plain,
            query: query,
            occurrenceOffset: occurrenceOffset,
            activeOccurrenceIndex: activeOccurrenceIndex,
            excludedRanges: excluded
        )
    }

    public static func spans(
        in text: NSAttributedString,
        query: String,
        occurrenceOffset: Int = 0,
        activeOccurrenceIndex: Int? = nil
    ) -> [ConversationSearchHighlightSpan] {
        guard !query.isEmpty, text.length > 0 else { return [] }
        var excluded: [NSRange] = []
        text.enumerateAttribute(.searchDecoration, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if value != nil { excluded.append(range) }
        }
        return spans(
            in: text.string,
            query: query,
            occurrenceOffset: occurrenceOffset,
            activeOccurrenceIndex: activeOccurrenceIndex,
            excludedRanges: excluded
        )
    }

    public static func occurrenceCount(in text: String, query: String) -> Int {
        spans(in: text, query: query).count
    }

    /// Returns a copy of `base` with `style` applied to each span. `base` stays untouched.
    public static func overlay(
        _ spans: [ConversationSearchHighlightSpan],
        on base: AttributedString,
        style: (inout AttributedString, Range<AttributedString.Index>, ConversationSearchHighlightSpan) -> Void
    ) -> AttributedString {
        guard !spans.isEmpty else { return base }
        var result = base
        let plain = String(base.characters)
        for span in spans {
            guard let range = Range(span.range, in: plain),
                  let lower = AttributedString.Index(range.lowerBound, within: result),
                  let upper = AttributedString.Index(range.upperBound, within: result) else {
                continue
            }
            style(&result, lower..<upper, span)
        }
        return result
    }

    /// Occurrence ranges of each rendered segment, counted on the same text
    /// `ConversationSearchEngine` uses to number matches.
    public static func segmentRanges(
        for segments: [MarkdownRenderSegment],
        query: String
    ) -> [ConversationSearchOccurrenceRange] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            return Array(repeating: ConversationSearchOccurrenceRange(offset: 0, count: 0), count: segments.count)
        }
        var running = 0
        return segments.map { segment in
            let count = occurrenceCount(in: ConversationSearchEngine.renderedSegmentText(segment), query: needle)
            defer { running += count }
            return ConversationSearchOccurrenceRange(offset: running, count: count)
        }
    }

    /// Occurrence ranges of each table cell, in row-major order with the header first.
    public static func tableCellRanges(
        headers: [String],
        rows: [[String]],
        query: String,
        occurrenceOffset: Int = 0
    ) -> [[ConversationSearchOccurrenceRange]] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var running = occurrenceOffset
        return ([headers] + rows).map { row in
            row.map { cell in
                let count = needle.isEmpty
                    ? 0
                    : occurrenceCount(in: MessageRenderCache.shared.plainInlineMarkdown(for: cell), query: needle)
                defer { running += count }
                return ConversationSearchOccurrenceRange(offset: running, count: count)
            }
        }
    }

    /// Drops layout-only soft-break markers, blanks decorative ranges, and records each
    /// kept UTF-16 unit's source offset.
    private static func searchableUnits(_ source: NSString, excluding excluded: [NSRange]) -> (NSString, [Int]?) {
        let marker = (ProseSoftBreak.marker as NSString).character(at: 0)
        let length = source.length
        var buffer = [unichar](repeating: 0, count: length)
        source.getCharacters(&buffer, range: NSRange(location: 0, length: length))
        var blocked = IndexSet()
        for range in excluded {
            let start = max(0, range.location)
            let end = min(length, NSMaxRange(range))
            if start < end { blocked.insert(integersIn: start..<end) }
        }
        var units: [unichar] = []
        var offsets: [Int] = []
        units.reserveCapacity(length)
        offsets.reserveCapacity(length)
        for index in 0..<length {
            let unit = buffer[index]
            if blocked.contains(index) {
                // A line break keeps neighboring text from joining across a marker.
                if units.last != 0x0A {
                    units.append(0x0A)
                    offsets.append(index)
                }
                continue
            }
            guard unit != marker else { continue }
            units.append(unit)
            offsets.append(index)
        }
        return (NSString(characters: units, length: units.count), offsets)
    }

    #if os(macOS)
    /// Replaces every search highlight temporary attribute and invalidates only the display.
    @MainActor
    public static func replaceTemporaryHighlights(
        in layoutManager: NSLayoutManager,
        spans: [ConversationSearchHighlightSpan],
        attributes: (ConversationSearchHighlightSpan) -> [NSAttributedString.Key: Any]
    ) {
        guard let length = layoutManager.textStorage?.length, length > 0 else { return }
        let full = NSRange(location: 0, length: length)
        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: full)
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
        for span in spans where span.range.location >= 0 && NSMaxRange(span.range) <= length {
            layoutManager.setTemporaryAttributes(attributes(span), forCharacterRange: span.range)
        }
        layoutManager.invalidateDisplay(forCharacterRange: full)
    }
    #endif
}
