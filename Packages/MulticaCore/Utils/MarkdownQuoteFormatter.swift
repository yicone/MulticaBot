import Foundation

/// Formats Markdown blockquotes for composer insertion.
///
/// Every line is prefixed with `> ` and the block always ends with a trailing blank line
/// (`\n\n`). Soft-break markers (`U+200B`) are stripped before quoting.
public enum MarkdownQuoteFormatter: Sendable {
    public static func strippingSoftBreaks(_ text: String) -> String {
        ProseSoftBreak.stripping(text)
    }

    /// Standard Markdown blockquote for `text`, including a trailing blank line.
    public static func blockquote(from text: String) -> String {
        let stripped = strippingSoftBreaks(text)
        let normalized = stripped.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        let quoted = lines.map { "> \($0)" }.joined(separator: "\n")
        return quoted + "\n\n"
    }

    /// Appends a quote after `draft`. Empty drafts receive only the quote.
    /// Existing drafts keep their text and gain a blank-line separator when needed.
    public static func appendingQuote(_ source: String, toDraft draft: String) -> String {
        let quote = blockquote(from: source)
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return quote
        }
        if draft.hasSuffix("\n\n") {
            return draft + quote
        }
        if draft.hasSuffix("\n") {
            return draft + "\n" + quote
        }
        return draft + "\n\n" + quote
    }
}

/// Readable plain text extracted from a conversation message for quoting, copying, and the
/// iOS 「选择文本」 sheet.
public enum MessageReadableText: Sendable {
    public static func plainText(from item: ChatMessageItem) -> String {
        let raw: String
        switch item.content {
        case .userPrompt(let text, _):
            raw = text
        case .agentText(let markdown, _):
            raw = markdown
        case .liveRunStatus(_, let currentStep, _, let logs, _):
            raw = ([currentStep] + logs).joined(separator: "\n")
        case .reviewGate(_, let title, _, _, _, let summary, _):
            raw = summary.isEmpty ? title : "\(title)\n\n\(summary)"
        case .blockerQuestion(_, let prompt, let options, _):
            raw = ([prompt] + options).joined(separator: "\n")
        case .wakeupDivider(_, let title):
            raw = title ?? ""
        }
        return MarkdownQuoteFormatter.strippingSoftBreaks(raw)
    }
}
