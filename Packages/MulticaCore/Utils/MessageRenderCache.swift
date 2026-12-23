import Foundation

/// Parsed block segment of a message's Markdown body (prose vs fenced code block).
public enum CachedMarkdownSegment: Equatable, Hashable, Sendable {
    case prose(String)
    case code(String)
}

/// Pure, bounded, thread-safe in-memory cache for expensive message rendering and text processing
/// work (fenced code splitting, plain-text sidebar previews, inline Markdown stripping, and
/// per-message classification / webhook-envelope lookups).
///
/// Backed by `NSCache` so memory automatically stays bounded under iOS memory pressure without
/// ever doing synchronous work on unchanged rows during scrolling or streaming deltas.
public final class MessageRenderCache: @unchecked Sendable {
    public static let shared = MessageRenderCache()

    private final class SegmentBox {
        let segments: [CachedMarkdownSegment]
        init(_ segments: [CachedMarkdownSegment]) { self.segments = segments }
    }

    private final class BlockBox {
        let blocks: [MarkdownBlock]
        init(_ blocks: [MarkdownBlock]) { self.blocks = blocks }
    }

    private final class PreviewBox {
        let text: String
        init(_ text: String) { self.text = text }
    }

    private final class WebhookBox {
        let envelope: WebhookEnvelope?
        init(_ envelope: WebhookEnvelope?) { self.envelope = envelope }
    }

    private final class ClassificationBox {
        let classification: MessageSignalClassification
        init(_ classification: MessageSignalClassification) { self.classification = classification }
    }

    private final class OutlineBox {
        let outline: ConversationOutline
        init(_ outline: ConversationOutline) { self.outline = outline }
    }

    private final class SegmentListBox {
        let segments: [MarkdownRenderSegment]
        init(_ segments: [MarkdownRenderSegment]) { self.segments = segments }
    }

    private final class AttributedBox {
        let value: NSAttributedString
        init(_ value: NSAttributedString) { self.value = value }
    }

    private let segmentCache: NSCache<NSString, SegmentBox> = {
        let cache = NSCache<NSString, SegmentBox>()
        cache.countLimit = 300
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private let blockCache: NSCache<NSString, BlockBox> = {
        let cache = NSCache<NSString, BlockBox>()
        cache.countLimit = 300
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private let previewCache: NSCache<NSString, PreviewBox> = {
        let cache = NSCache<NSString, PreviewBox>()
        cache.countLimit = 400
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    private let webhookCache: NSCache<NSString, WebhookBox> = {
        let cache = NSCache<NSString, WebhookBox>()
        cache.countLimit = 300
        cache.totalCostLimit = 1 * 1024 * 1024
        return cache
    }()

    private let classificationCache: NSCache<NSString, ClassificationBox> = {
        let cache = NSCache<NSString, ClassificationBox>()
        cache.countLimit = 600
        cache.totalCostLimit = 1 * 1024 * 1024
        return cache
    }()

    private let plainInlineMarkdownCache: NSCache<NSString, PreviewBox> = {
        let cache = NSCache<NSString, PreviewBox>()
        cache.countLimit = 400
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    private let outlineCache: NSCache<NSString, OutlineBox> = {
        let cache = NSCache<NSString, OutlineBox>()
        cache.countLimit = 40
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    private let coalescedSegmentCache: NSCache<NSString, SegmentListBox> = {
        let cache = NSCache<NSString, SegmentListBox>()
        cache.countLimit = 300
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private let attributedProseCache: NSCache<NSString, AttributedBox> = {
        let cache = NSCache<NSString, AttributedBox>()
        cache.countLimit = 400
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    private let tocItemCache: NSCache<NSString, TOCItemBox> = {
        let cache = NSCache<NSString, TOCItemBox>()
        cache.countLimit = 40
        cache.totalCostLimit = 1 * 1024 * 1024
        return cache
    }()

    private final class TOCItemBox {
        let items: [TOCItem]
        init(_ items: [TOCItem]) { self.items = items }
    }

    public private(set) var proseCacheStats = MessageProseCacheStats()

    private static let markdownLinkRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\[([^\]]+)\]\(([^)]+)\)"#,
        options: []
    )

    public init() {}

    public func clearAll() {
        segmentCache.removeAllObjects()
        blockCache.removeAllObjects()
        previewCache.removeAllObjects()
        webhookCache.removeAllObjects()
        classificationCache.removeAllObjects()
        plainInlineMarkdownCache.removeAllObjects()
        outlineCache.removeAllObjects()
        coalescedSegmentCache.removeAllObjects()
        attributedProseCache.removeAllObjects()
        tocItemCache.removeAllObjects()
        proseCacheStats = MessageProseCacheStats()
    }

    public func resetProseCacheStats() {
        proseCacheStats = MessageProseCacheStats()
    }

    // MARK: - Search & Outline Caches

    /// Caches rendered plain inline Markdown text (preserving newlines) for in-conversation search.
    public func plainInlineMarkdown(for source: String) -> String {
        guard !source.isEmpty else { return "" }
        let key = source as NSString
        if let cached = plainInlineMarkdownCache.object(forKey: key) {
            return cached.text
        }
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        let rendered: String
        if let parsed = try? AttributedString(markdown: source, options: options) {
            rendered = String(parsed.characters)
        } else {
            rendered = MessageTextSanitizer.normalizeRedundantMailtoLinks(source)
        }
        plainInlineMarkdownCache.setObject(
            PreviewBox(rendered),
            forKey: key,
            cost: max(1, rendered.utf8.count)
        )
        return rendered
    }

    /// Caches extracted `ConversationOutline` snapshots keyed by thread + revision token.
    public func conversationOutline(
        forKey cacheKey: String,
        compute: () -> ConversationOutline
    ) -> ConversationOutline {
        let key = cacheKey as NSString
        if let cached = outlineCache.object(forKey: key) {
            return cached.outline
        }
        let built = compute()
        outlineCache.setObject(
            OutlineBox(built),
            forKey: key,
            cost: max(1, built.totalNodeCount * 128)
        )
        return built
    }

    // MARK: - Structured Markdown Blocks

    public func markdownBlocks(for markdown: String) -> [MarkdownBlock] {
        let key = markdown as NSString
        if let cached = blockCache.object(forKey: key) {
            return cached.blocks
        }
        let parsed = MarkdownDocumentParser.parse(markdown)
        blockCache.setObject(BlockBox(parsed), forKey: key, cost: max(1, markdown.utf8.count * 2))
        return parsed
    }

    /// Cached coalesced render segments. Unchanged Markdown never re-parses.
    public func coalescedSegments(for markdown: String) -> [MarkdownRenderSegment] {
        let key = markdown as NSString
        if let cached = coalescedSegmentCache.object(forKey: key) {
            proseCacheStats.parseHits += 1
            return cached.segments
        }
        proseCacheStats.parseMisses += 1
        let blocks = markdownBlocks(for: markdown)
        let segments = MarkdownProseCoalescer.segments(from: blocks)
        coalescedSegmentCache.setObject(
            SegmentListBox(segments),
            forKey: key,
            cost: max(1, markdown.utf8.count * 2)
        )
        return segments
    }

    public func cachedAttributedProse(for key: MessageProseCacheKey) -> NSAttributedString? {
        if let cached = attributedProseCache.object(forKey: key.storageKey as NSString) {
            proseCacheStats.attributedHits += 1
            return cached.value
        }
        return nil
    }

    public func storeAttributedProse(_ value: NSAttributedString, for key: MessageProseCacheKey) {
        proseCacheStats.attributedMisses += 1
        attributedProseCache.setObject(
            AttributedBox(value),
            forKey: key.storageKey as NSString,
            cost: max(1, value.length * 4)
        )
    }

    public func tocItems(forKey cacheKey: String, outline: ConversationOutline) -> [TOCItem] {
        let key = cacheKey as NSString
        if let cached = tocItemCache.object(forKey: key) {
            return cached.items
        }
        let items = TOCItemBuilder.items(from: outline)
        tocItemCache.setObject(
            TOCItemBox(items),
            forKey: key,
            cost: max(1, items.count * 96)
        )
        return items
    }

    // MARK: - Markdown Segments

    /// Splits `markdown` into alternating `.prose` and `.code` segments on ``` fences,
    /// returning a cached parse for completed or repeated strings.
    public func markdownSegments(for markdown: String) -> [CachedMarkdownSegment] {
        let key = markdown as NSString
        if let cached = segmentCache.object(forKey: key) {
            return cached.segments
        }
        let parsed = Self.parseMarkdownSegments(markdown)
        segmentCache.setObject(SegmentBox(parsed), forKey: key, cost: max(1, markdown.utf8.count * 2))
        return parsed
    }

    public static func parseMarkdownSegments(_ markdown: String) -> [CachedMarkdownSegment] {
        let parts = markdown.components(separatedBy: "```")
        var segments: [CachedMarkdownSegment] = []
        segments.reserveCapacity(parts.count)
        for (index, part) in parts.enumerated() {
            if index.isMultiple(of: 2) {
                let prose = part.trimmingCharacters(in: .newlines)
                if !prose.isEmpty {
                    segments.append(.prose(prose))
                }
            } else {
                segments.append(.code(strippingLanguageTag(from: part)))
            }
        }
        return segments.isEmpty ? [.prose("")] : segments
    }

    private static func strippingLanguageTag(from block: String) -> String {
        guard let newline = block.firstIndex(of: "\n") else {
            return block.trimmingCharacters(in: .newlines)
        }
        let firstLine = block[block.startIndex..<newline]
        let isLanguageTag = !firstLine.contains(" ") && firstLine.count <= 20
        let body = isLanguageTag ? block[block.index(after: newline)...] : block[...]
        return String(body).trimmingCharacters(in: .newlines)
    }

    // MARK: - Fast Plain-Text Preview (No cmark-gfm / AttributedString overhead)

    /// Fast plain-text one-line summary for thread list rows without invoking Foundation's
    /// `AttributedString(markdown:)` C parser on the main thread during scroll ticks.
    public func plainPreviewText(for markdown: String) -> String {
        let key = markdown as NSString
        if let cached = previewCache.object(forKey: key) {
            return cached.text
        }
        let plain = Self.stripInlineMarkdownToSingleLine(markdown)
        previewCache.setObject(PreviewBox(plain), forKey: key, cost: max(1, markdown.utf8.count + plain.utf8.count))
        return plain
    }

    public static func stripInlineMarkdownToSingleLine(_ source: String) -> String {
        guard !source.isEmpty else { return "" }
        // Bound work for very large messages: a single-line sidebar preview only ever needs
        // the leading slice of text.
        let prefixSlice = source.count > 400 ? String(source.prefix(400)) : source
        var text = MessageTextSanitizer.normalizeRedundantMailtoLinks(prefixSlice)
        let hadMermaid = text.range(of: "```mermaid", options: .caseInsensitive) != nil
        text = Self.replacingMermaidFences(in: text)
        if hadMermaid && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "图表"
        }

        if text.contains("]("), let regex = markdownLinkRegex {
            let ns = text as NSString
            text = regex.stringByReplacingMatches(
                in: text,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "$1"
            )
        }

        text = text
            .replacingOccurrences(of: "```", with: " ")
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "~~", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")

        var collapsed = ""
        collapsed.reserveCapacity(min(text.count, 220))
        var lastWasSpace = true
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                if !lastWasSpace {
                    collapsed.append(" ")
                    lastWasSpace = true
                }
            } else {
                collapsed.unicodeScalars.append(scalar)
                lastWasSpace = false
            }
            if collapsed.count >= 220 {
                break
            }
        }
        return collapsed.trimmingCharacters(in: .whitespaces)
    }

    /// Drops fenced Mermaid bodies so a sidebar preview keeps the surrounding prose.
    /// An unclosed fence, which the 400-character preview slice can produce, is dropped through the end of the slice.
    static func replacingMermaidFences(in source: String) -> String {
        guard source.range(of: "```mermaid", options: .caseInsensitive) != nil else { return source }
        var result = ""
        var remainder = source[...]
        while let fence = remainder.range(of: "```mermaid", options: .caseInsensitive) {
            result += remainder[..<fence.lowerBound]
            let afterFence = remainder[fence.upperBound...]
            if let close = afterFence.range(of: "```") {
                remainder = afterFence[close.upperBound...]
            } else {
                remainder = afterFence[afterFence.endIndex...]
            }
        }
        result += remainder
        return result
    }

    // MARK: - Webhook Envelope Cache

    public func webhookEnvelope(for rawText: String) -> WebhookEnvelope? {
        // Fast reject: ordinary prompts never carry the webhook marker.
        guard rawText.contains("Webhook") || rawText.contains("[Webhook") || rawText.hasPrefix("⚡") else {
            return nil
        }
        let key = rawText as NSString
        if let cached = webhookCache.object(forKey: key) {
            return cached.envelope
        }
        let parsed = WebhookEnvelope.parse(from: rawText)
        webhookCache.setObject(WebhookBox(parsed), forKey: key, cost: max(1, rawText.utf8.count))
        return parsed
    }

    // MARK: - Message Classification Cache

    public func classification(
        for item: ChatMessageItem,
        thread: ChatThread?
    ) -> MessageSignalClassification {
        // Never cache actively streaming text because content changes every token.
        if case .agentText(_, true) = item.content {
            return MessageSignalClassifier.classify(item, in: thread)
        }
        let key = Self.cacheKey(for: item, salt: thread?.id ?? "") as NSString
        if let cached = classificationCache.object(forKey: key) {
            return cached.classification
        }
        let computed = MessageSignalClassifier.classify(item, in: thread)
        classificationCache.setObject(ClassificationBox(computed), forKey: key, cost: 128)
        return computed
    }

    private static func cacheKey(for item: ChatMessageItem, salt: String) -> String {
        var hasher = Hasher()
        hasher.combine(item.id)
        hasher.combine(item.content)
        hasher.combine(item.messageKind)
        hasher.combine(salt)
        return "\(item.id.uuidString):\(hasher.finalize())"
    }
}
