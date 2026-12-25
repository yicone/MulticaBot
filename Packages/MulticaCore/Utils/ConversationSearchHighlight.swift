import Foundation

/// One highlighted span inside a rendered message surface.
public struct ConversationSearchHighlightSpan: Equatable, Sendable, Hashable {
    public let range: NSRange
    public let occurrenceIndex: Int
    public let isActive: Bool

    public init(range: NSRange, occurrenceIndex: Int, isActive: Bool) {
        self.range = range
        self.occurrenceIndex = occurrenceIndex
        self.isActive = isActive
    }
}

/// Finds query spans in already-rendered plain text. Does not parse Markdown.
public enum ConversationSearchHighlight: Sendable {
    public static func spans(
        in text: String,
        query: String,
        occurrenceOffset: Int,
        activeOccurrenceIndex: Int?
    ) -> [ConversationSearchHighlightSpan] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, !text.isEmpty else { return [] }
        let haystack = text as NSString
        let needleNS = needle as NSString
        var spans: [ConversationSearchHighlightSpan] = []
        var searchLocation = 0
        var localIndex = 0
        while searchLocation < haystack.length {
            let found = haystack.range(
                of: needleNS as String,
                options: [.caseInsensitive],
                range: NSRange(location: searchLocation, length: haystack.length - searchLocation)
            )
            guard found.location != NSNotFound, found.length > 0 else { break }
            let occurrence = occurrenceOffset + localIndex
            spans.append(
                ConversationSearchHighlightSpan(
                    range: found,
                    occurrenceIndex: occurrence,
                    isActive: activeOccurrenceIndex == occurrence
                )
            )
            localIndex += 1
            searchLocation = found.location + max(found.length, 1)
        }
        return spans
    }

    public static func occurrenceCount(in text: String, query: String) -> Int {
        spans(in: text, query: query, occurrenceOffset: 0, activeOccurrenceIndex: nil).count
    }
}
