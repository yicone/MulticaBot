import Foundation

/// Cache identity for a coalesced prose render or detached TextKit measurement.
///
/// Unchanged historical messages reuse the same key while scrolling or while a
/// later streaming tail grows, so Markdown is not re-parsed and attributed
/// strings are not rebuilt.
public struct MessageProseCacheKey: Hashable, Sendable, Equatable {
    public var messageId: String
    public var contentHash: Int
    public var colorScheme: ProseAppearanceToken
    public var containerWidthBucket: Int
    public var segmentIndex: Int

    public init(
        messageId: String,
        contentHash: Int,
        colorScheme: ProseAppearanceToken,
        containerWidthBucket: Int,
        segmentIndex: Int = 0
    ) {
        self.messageId = messageId
        self.contentHash = contentHash
        self.colorScheme = colorScheme
        self.containerWidthBucket = containerWidthBucket
        self.segmentIndex = segmentIndex
    }

    public var storageKey: String {
        "\(messageId)\u{1e}\(contentHash)\u{1e}\(colorScheme.rawValue)\u{1e}\(containerWidthBucket)\u{1e}\(segmentIndex)"
    }

    public static func make(
        messageId: String,
        markdown: String,
        colorScheme: ProseAppearanceToken,
        containerWidth: CGFloat,
        segmentIndex: Int = 0
    ) -> MessageProseCacheKey {
        MessageProseCacheKey(
            messageId: messageId,
            contentHash: contentHash(for: markdown),
            colorScheme: colorScheme,
            containerWidthBucket: widthBucket(containerWidth),
            segmentIndex: segmentIndex
        )
    }

    /// Stable 64-bit mix of UTF-8 bytes. Not a cryptographic hash.
    public static func contentHash(for markdown: String) -> Int {
        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in markdown.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return Int(truncatingIfNeeded: hash)
    }

    /// Quantize column width so sub-point layout noise does not bust the cache.
    public static func widthBucket(_ width: CGFloat) -> Int {
        guard width.isFinite, width > 1 else { return 0 }
        return Int((width / 8.0).rounded(.down) * 8.0)
    }
}

/// Hit / miss counters for prose parse and attributed-string rebuilds.
public struct MessageProseCacheStats: Equatable, Sendable {
    public var parseHits: Int
    public var parseMisses: Int
    public var attributedHits: Int
    public var attributedMisses: Int

    public init(
        parseHits: Int = 0,
        parseMisses: Int = 0,
        attributedHits: Int = 0,
        attributedMisses: Int = 0
    ) {
        self.parseHits = parseHits
        self.parseMisses = parseMisses
        self.attributedHits = attributedHits
        self.attributedMisses = attributedMisses
    }
}
