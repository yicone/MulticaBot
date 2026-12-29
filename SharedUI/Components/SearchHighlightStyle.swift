import SwiftUI
import MulticaCore
#if os(macOS)
import AppKit
#endif

enum SearchHighlightStyle {
    static func background(isActive: Bool, isUserBubble: Bool, isDark: Bool) -> Color {
        color(SearchHighlightColor.background(isActive: isActive, isUserBubble: isUserBubble, isDark: isDark))
    }

    static func foreground(isActive: Bool, isUserBubble: Bool) -> Color? {
        SearchHighlightColor.foreground(isActive: isActive, isUserBubble: isUserBubble).map(color)
    }

    static func overlay(
        _ spans: [ConversationSearchHighlightSpan],
        on base: AttributedString,
        isUserBubble: Bool,
        isDark: Bool
    ) -> AttributedString {
        ConversationSearchHighlight.overlay(spans, on: base) { result, range, span in
            result[range].backgroundColor = background(isActive: span.isActive, isUserBubble: isUserBubble, isDark: isDark)
            if let foreground = foreground(isActive: span.isActive, isUserBubble: isUserBubble) {
                result[range].foregroundColor = foreground
            }
        }
    }

    private static func color(_ value: SearchHighlightColor) -> Color {
        Color(.sRGB, red: value.red, green: value.green, blue: value.blue, opacity: value.alpha)
    }

    #if os(macOS)
    static func nsAttributes(
        for span: ConversationSearchHighlightSpan,
        isUserBubble: Bool,
        isDark: Bool
    ) -> [NSAttributedString.Key: Any] {
        var attributes: [NSAttributedString.Key: Any] = [
            .backgroundColor: nsColor(
                SearchHighlightColor.background(isActive: span.isActive, isUserBubble: isUserBubble, isDark: isDark)
            )
        ]
        if let foreground = SearchHighlightColor.foreground(isActive: span.isActive, isUserBubble: isUserBubble) {
            attributes[.foregroundColor] = nsColor(foreground)
        }
        return attributes
    }

    private static func nsColor(_ value: SearchHighlightColor) -> NSColor {
        NSColor(srgbRed: value.red, green: value.green, blue: value.blue, alpha: value.alpha)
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
        let spans = ConversationSearchHighlight.spans(
            in: self,
            query: query,
            occurrenceOffset: occurrenceOffset,
            activeOccurrenceIndex: activeOccurrenceIndex
        )
        return SearchHighlightStyle.overlay(spans, on: self, isUserBubble: isUserBubble, isDark: isDark)
    }
}

extension View {
    /// Swaps highlight colors in one frame, even while the timeline is animating a scroll.
    func searchHighlightTransition(enabled: Bool) -> some View {
        transaction { transaction in
            guard enabled else { return }
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }
}
