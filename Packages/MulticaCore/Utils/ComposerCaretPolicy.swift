import Foundation

/// Pure-Swift caret positioning helpers for `OmniComposerView`.
///
/// Ensures programmatic caret moves (for explicit `Edit` prefill and `Append` actions)
/// only fire once per explicit request token, never interfere with normal typing or
/// active CJK IME composition (`hasMarkedText`), and compute exact UTF-16 end offsets.
public enum ComposerCaretPolicy {
    /// Returns the UTF-16 code unit offset at the end of `text` (suitable for `NSRange(location:length:)`).
    public static func endCaretUTF16Location(for text: String) -> Int {
        text.utf16.count
    }

    /// Returns `true` only when a brand-new programmatic caret-to-end request has arrived
    /// and the text view is not currently composing IME marked text.
    public static func shouldApplyProgrammaticCaretMove(
        requestedToken: Int,
        lastAppliedToken: Int,
        hasMarkedText: Bool
    ) -> Bool {
        requestedToken > 0 && requestedToken != lastAppliedToken && !hasMarkedText
    }
}
