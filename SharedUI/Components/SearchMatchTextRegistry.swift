import Foundation
import MulticaCore
#if os(macOS)
import AppKit

/// A read-only text view that paints search highlights.
@MainActor
protocol SearchHighlightTextView: NSTextView {
    var searchHighlightSpans: [ConversationSearchHighlightSpan] { get }
    func updateSearchFocus(_ activeOccurrenceIndex: Int?)
}

/// Tracks read-only message text views so search navigation can scroll to a match inside a long bubble
/// and move the focus highlight between views in one step.
@MainActor
final class SearchMatchTextRegistry {
    static let shared = SearchMatchTextRegistry()

    private struct Entry {
        weak var textView: (any SearchHighlightTextView)?
        let query: String
    }

    private var entries: [String: [Entry]] = [:]

    func register(textView: any SearchHighlightTextView, messageId: String, query: String) {
        guard !messageId.isEmpty else { return }
        var list = entries[messageId, default: []].filter { $0.textView != nil && $0.textView !== textView }
        if !query.isEmpty {
            list.append(Entry(textView: textView, query: query))
        }
        entries[messageId] = list.isEmpty ? nil : list
    }

    /// Repaints only the previously and newly focused messages.
    func moveFocus(from previous: ConversationSearchFocus?, to next: ConversationSearchFocus?, query: String) {
        for messageId in ConversationSearchFocus.affectedMessageIds(from: previous, to: next) {
            let active = next?.activeOccurrenceIndex(for: messageId)
            for entry in entries[messageId.uuidString, default: []] where entry.query == query {
                entry.textView?.updateSearchFocus(active)
            }
        }
    }

    /// Scrolls the timeline so the active occurrence inside `messageId` is visible.
    @discardableResult
    func reveal(messageId: String, occurrenceIndex: Int, query: String) -> Bool {
        guard let list = entries[messageId] else { return false }
        for entry in list {
            guard let textView = entry.textView, entry.query == query else { continue }
            guard let span = textView.searchHighlightSpans.first(where: { $0.occurrenceIndex == occurrenceIndex }),
                  let layoutManager = textView.layoutManager,
                  let container = textView.textContainer else { continue }
            layoutManager.ensureLayout(for: container)
            let glyphRange = layoutManager.glyphRange(forCharacterRange: span.range, actualCharacterRange: nil)
            var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: container)
            rect.origin.x += textView.textContainerOrigin.x
            rect.origin.y += textView.textContainerOrigin.y
            rect = rect.insetBy(dx: 0, dy: -28)
            textView.scrollToVisible(rect)
            var ancestor: NSView? = textView.superview
            while let view = ancestor {
                if let scrollView = view as? NSScrollView {
                    let converted = textView.convert(rect, to: scrollView.contentView)
                    scrollView.contentView.scrollToVisible(converted)
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                    return true
                }
                ancestor = view.superview
            }
            return true
        }
        return false
    }
}
#endif
