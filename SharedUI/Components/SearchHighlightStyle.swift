import SwiftUI
import MulticaCore
#if os(macOS)
import AppKit
#endif

enum SearchHighlightStyle {
    static func background(isActive: Bool, isUserBubble: Bool, isDark: Bool) -> Color {
        if isUserBubble {
            return isActive ? Color.orange.opacity(0.95) : Color.yellow.opacity(0.72)
        }
        if isDark {
            return isActive ? Color.orange.opacity(0.78) : Color.yellow.opacity(0.38)
        }
        return isActive ? Color.orange.opacity(0.55) : Color.yellow.opacity(0.42)
    }

    static func foreground(isUserBubble: Bool) -> Color {
        isUserBubble ? Color.black : Color.primary
    }

    #if os(macOS)
    static func nsBackground(isActive: Bool, isUserBubble: Bool, isDark: Bool) -> NSColor {
        if isUserBubble {
            return isActive
                ? NSColor.systemOrange.withAlphaComponent(0.95)
                : NSColor.systemYellow.withAlphaComponent(0.78)
        }
        if isDark {
            return isActive
                ? NSColor.systemOrange.withAlphaComponent(0.72)
                : NSColor.systemYellow.withAlphaComponent(0.36)
        }
        return isActive
            ? NSColor.systemOrange.withAlphaComponent(0.48)
            : NSColor.systemYellow.withAlphaComponent(0.40)
    }

    static func nsForeground(isUserBubble: Bool) -> NSColor {
        isUserBubble ? .black : .labelColor
    }
    #endif
}

extension AttributedString {
    /// Overlays search colors onto a copy. The Markdown parse cache stays untouched.
    func applyingSearchHighlight(
        query: String,
        occurrenceOffset: Int,
        activeOccurrenceIndex: Int?,
        isUserBubble: Bool,
        isDark: Bool = false
    ) -> AttributedString {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return self }
        var result = self
        let plain = String(result.characters)
        let spans = ConversationSearchHighlight.spans(
            in: plain,
            query: query,
            occurrenceOffset: occurrenceOffset,
            activeOccurrenceIndex: activeOccurrenceIndex
        )
        for span in spans {
            guard let range = Range(span.range, in: plain),
                  let lower = AttributedString.Index(range.lowerBound, within: result),
                  let upper = AttributedString.Index(range.upperBound, within: result) else {
                continue
            }
            result[lower..<upper].backgroundColor = SearchHighlightStyle.background(
                isActive: span.isActive,
                isUserBubble: isUserBubble,
                isDark: isDark
            )
            if isUserBubble || span.isActive {
                result[lower..<upper].foregroundColor = SearchHighlightStyle.foreground(isUserBubble: isUserBubble)
            }
        }
        return result
    }
}
