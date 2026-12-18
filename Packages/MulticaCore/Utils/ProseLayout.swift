import Foundation

/// Column math for chat prose and Markdown tables.
///
/// A proposed width that is nil, non-finite, or non-positive is not a column.
/// TextKit treats a container width of 0 as "no limit", which draws one long
/// line and lets the view clip the tail. Callers must measure at a real width
/// and keep the live text container on that same width.
public enum ProseColumnMetrics {
    public static let markerSpacing: CGFloat = 6
    public static let indentStride: CGFloat = 14
    public static let unorderedMarkerWidth: CGFloat = 16
    public static let orderedMarkerWidth: CGFloat = 28
    /// Width used only when SwiftUI asks for an ideal size. The result hugs
    /// the longest line; it is not a fallback column that text should clip to.
    public static let unboundedMeasureWidth: CGFloat = 8_000

    public static func quantizedProposal(_ proposed: CGFloat?) -> CGFloat? {
        guard let proposed, proposed.isFinite, proposed > 1 else { return nil }
        return floor(proposed)
    }

    /// Text width inside a list row after the marker column and indent.
    public static func listTextWidth(columnWidth: CGFloat, indentLevel: Int, markerWidth: CGFloat) -> CGFloat {
        let indent = CGFloat(max(0, indentLevel)) * indentStride
        let available = columnWidth - indent - markerWidth - markerSpacing
        return max(1, floor(available))
    }

    /// Width the text view should report.
    ///
    /// When the column is what introduced extra line breaks, the view must keep
    /// that column width. Hugging a slightly shorter measured line reflows the
    /// last word and the height no longer matches. Hard newlines that already
    /// fit hug the longest line.
    public static func viewWidth(
        proposed: CGFloat?,
        measured: ProseTextMeasurement,
        naturalLineCount: Int
    ) -> CGFloat {
        let hug = max(ceil(measured.maxLineWidth), 1)
        guard let proposed = quantizedProposal(proposed) else { return hug }
        if naturalLineCount == measured.lineCount {
            return min(proposed, hug)
        }
        return proposed
    }
}

public struct ProseTextMeasurement: Equatable, Sendable {
    public var height: CGFloat
    public var maxLineWidth: CGFloat
    public var lineCount: Int

    public init(height: CGFloat, maxLineWidth: CGFloat, lineCount: Int) {
        self.height = height
        self.maxLineWidth = maxLineWidth
        self.lineCount = lineCount
    }
}

/// How a Markdown table fits a column without dropping the rightmost cells.
public struct MarkdownTableLayout: Equatable, Sendable {
    public var columnWidth: CGFloat
    public var contentWidth: CGFloat
    public var scrollsHorizontally: Bool

    public static let minimumColumnWidth: CGFloat = 120
    public static let maximumColumnWidth: CGFloat = 220

    public init(columnCount: Int, containerWidth: CGFloat) {
        let count = max(columnCount, 1)
        let container = containerWidth.isFinite && containerWidth > 1 ? floor(containerWidth) : 0
        if container == 0 {
            self.columnWidth = Self.maximumColumnWidth
            self.contentWidth = Self.maximumColumnWidth * CGFloat(count)
            self.scrollsHorizontally = count > 1
            return
        }
        let share = floor(container / CGFloat(count))
        if share >= Self.minimumColumnWidth {
            let width = min(Self.maximumColumnWidth, share)
            self.columnWidth = width
            self.contentWidth = width * CGFloat(count)
            self.scrollsHorizontally = self.contentWidth > container + 0.5
        } else {
            self.columnWidth = Self.minimumColumnWidth
            self.contentWidth = Self.minimumColumnWidth * CGFloat(count)
            self.scrollsHorizontally = true
        }
    }
}

/// Invisible break opportunities so a long URL or token can wrap.
///
/// CJK already breaks between characters. Word wrapping does not break a long
/// ASCII run, so those runs gain U+200B after punctuation and every 12
/// characters. The marker is stripped on copy.
public enum ProseSoftBreak {
    public static let marker = "\u{200B}"
    private static let opportunityPunctuation: Set<Character> = ["/", "-", "_", ".", "?", "&", "=", "#", ":", "~"]

    public static func stripping(_ text: String) -> String {
        text.replacingOccurrences(of: marker, with: "")
    }

    public static func insertingOpportunities(in text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count + 8)
        var run: [Character] = []

        func flush() {
            defer { run.removeAll(keepingCapacity: true) }
            guard run.count >= 12 else {
                result.append(contentsOf: run)
                return
            }
            var sinceBreak = 0
            for (index, character) in run.enumerated() {
                result.append(character)
                sinceBreak += 1
                let isLast = index == run.count - 1
                if isLast { continue }
                if opportunityPunctuation.contains(character) || sinceBreak >= 12 {
                    result.append(marker)
                    sinceBreak = 0
                }
            }
        }

        for character in text {
            if isBreakable(character) {
                run.append(character)
            } else {
                flush()
                result.append(character)
            }
        }
        flush()
        return result
    }

    public static func applying(to text: NSAttributedString) -> NSAttributedString {
        let original = text.string
        let broken = insertingOpportunities(in: original)
        guard broken != original, text.length > 0 else { return text }
        let result = NSMutableAttributedString()
        var utf16 = 0
        for character in broken {
            if String(character) == marker {
                let index = min(max(utf16 - 1, 0), text.length - 1)
                let attributes = text.attributes(at: index, effectiveRange: nil)
                result.append(NSAttributedString(string: marker, attributes: attributes))
            } else {
                let piece = String(character)
                let length = (piece as NSString).length
                let range = NSRange(location: utf16, length: length)
                guard NSMaxRange(range) <= text.length else { return text }
                result.append(text.attributedSubstring(from: range))
                utf16 += length
            }
        }
        return result
    }

    private static func isBreakable(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 else {
            return false
        }
        if opportunityPunctuation.contains(character) { return true }
        return scalar.value < 128 && CharacterSet.alphanumerics.contains(scalar)
    }
}

#if os(macOS)
import AppKit

/// Detached TextKit 1 measurement. Never touches a view in the SwiftUI hierarchy.
@MainActor
public enum SelectableProseMeasuring {
    private static let storage: NSTextStorage = {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        layout.usesFontLeading = true
        layout.allowsNonContiguousLayout = false
        let container = NSTextContainer(size: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.lineBreakMode = .byWordWrapping
        container.maximumNumberOfLines = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        return storage
    }()

    private static var cache: [String: ProseTextMeasurement] = [:]
    private static var measuring = false

    public static func styled(
        _ source: NSAttributedString,
        pointSize: CGFloat,
        emphasized: Bool,
        monospaced: Bool,
        isLightText: Bool,
        softBreaks: Bool
    ) -> NSAttributedString {
        let seeded = softBreaks ? ProseSoftBreak.applying(to: source) : source
        let base = NSMutableAttributedString(attributedString: seeded)
        let range = NSRange(location: 0, length: base.length)
        guard range.length > 0 else { return base }
        let weight: NSFont.Weight = emphasized ? .semibold : .regular
        let font = monospaced
            ? NSFont.monospacedSystemFont(ofSize: pointSize, weight: weight)
            : NSFont.systemFont(ofSize: pointSize, weight: weight)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = monospaced ? .byCharWrapping : .byWordWrapping
        paragraph.lineSpacing = monospaced ? 0 : 2
        let lineBox = ceil(font.ascender - font.descender + max(font.leading, 0))
        paragraph.minimumLineHeight = lineBox
        paragraph.maximumLineHeight = 0
        base.addAttribute(.paragraphStyle, value: paragraph, range: range)
        base.enumerateAttribute(.font, in: range) { value, subrange, _ in
            if value == nil {
                base.addAttribute(.font, value: font, range: subrange)
            }
        }
        applyDynamicForegroundColors(to: base, range: range, isLightText: isLightText)
        return base
    }

    /// TextKit 1 `NSTextView(frame:textContainer:)` leaves `textColor` nil, and SwiftUI
    /// `AttributedString` conversion does not bake a foreground. Missing colors then draw
    /// as black, which disappears on Dark Mode message cards. Catalog colors stay dynamic.
    public static func applyDynamicForegroundColors(
        to base: NSMutableAttributedString,
        range: NSRange,
        isLightText: Bool
    ) {
        let bodyColor: NSColor = isLightText ? .white : .labelColor
        let linkColor: NSColor = isLightText ? .white : .linkColor
        let codeColor: NSColor = isLightText ? .white : .labelColor
        base.enumerateAttributes(in: range) { attributes, subrange, _ in
            if attributes[.link] != nil {
                base.addAttribute(.foregroundColor, value: linkColor, range: subrange)
                if !isLightText {
                    base.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: subrange)
                }
                return
            }
            if Self.isInlineCode(attributes[.inlinePresentationIntent]) {
                if attributes[.foregroundColor] == nil {
                    base.addAttribute(.foregroundColor, value: codeColor, range: subrange)
                }
                if attributes[.backgroundColor] == nil {
                    let codeBackground: NSColor = isLightText
                        ? NSColor.white.withAlphaComponent(0.18)
                        : NSColor.quaternaryLabelColor
                    base.addAttribute(.backgroundColor, value: codeBackground, range: subrange)
                }
                return
            }
            if attributes[.foregroundColor] == nil {
                base.addAttribute(.foregroundColor, value: bodyColor, range: subrange)
            }
        }
    }

    private static func isInlineCode(_ value: Any?) -> Bool {
        let raw: UInt
        if let intent = value as? UInt {
            raw = intent
        } else if let number = value as? NSNumber {
            raw = number.uintValue
        } else if let intent = value as? InlinePresentationIntent {
            raw = intent.rawValue
        } else {
            return false
        }
        return raw & InlinePresentationIntent.code.rawValue != 0
    }

    public static func measure(
        _ text: NSAttributedString,
        width: CGFloat,
        minimumHeight: CGFloat,
        cacheKey: String,
        characterWrap: Bool = false
    ) -> ProseTextMeasurement {
        // Width <= 0 means "unlimited" in TextKit and reproduces the clipped-line bug.
        let safeWidth = width.isFinite && width > 1 ? floor(width) : 1
        let key = "\(Int(safeWidth))\u{1f}\(characterWrap)\u{1f}\(cacheKey)"
        if let cached = cache[key] {
            return cached
        }
        if measuring {
            return ProseTextMeasurement(height: minimumHeight, maxLineWidth: safeWidth, lineCount: 1)
        }
        measuring = true
        defer { measuring = false }
        guard let layout = storage.layoutManagers.first,
              let container = layout.textContainers.first else {
            return ProseTextMeasurement(height: minimumHeight, maxLineWidth: safeWidth, lineCount: 1)
        }
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.maximumNumberOfLines = 0
        container.lineBreakMode = characterWrap ? .byCharWrapping : .byWordWrapping
        container.size = NSSize(width: safeWidth, height: CGFloat.greatestFiniteMagnitude)
        layout.usesFontLeading = true
        storage.setAttributedString(text)
        layout.ensureLayout(for: container)

        let glyphRange = layout.glyphRange(for: container)
        var maxLineWidth: CGFloat = 0
        var lineCount = 0
        if glyphRange.length > 0 {
            layout.enumerateLineFragments(forGlyphRange: glyphRange) { _, usedRect, _, _, _ in
                lineCount += 1
                maxLineWidth = max(maxLineWidth, usedRect.width)
            }
        }
        let used = layout.usedRect(for: container)
        let measuredHeight = ceil(used.height + abs(min(used.origin.y, 0))) + 1
        let result = ProseTextMeasurement(
            height: max(measuredHeight, minimumHeight),
            maxLineWidth: maxLineWidth,
            lineCount: lineCount
        )
        if cache.count > 600 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = result
        return result
    }
}
#endif
