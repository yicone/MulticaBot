import SwiftUI
import MulticaCore

extension AgentStatus {
    var tint: Color {
        switch self {
        case .idle: return .green
        case .running: return .blue
        case .waitingReview: return .orange
        case .offline: return .gray
        }
    }

    var localizedLabel: String {
        switch self {
        case .idle: return "空闲"
        case .running: return "运行中"
        case .waitingReview: return "待审批"
        case .offline: return "离线"
        }
    }
}

extension RuntimeStatus {
    var tint: Color {
        switch self {
        case .online: return .green
        case .unstable: return .yellow
        case .offline: return .gray
        }
    }

    var localizedLabel: String {
        switch self {
        case .online: return "在线"
        case .unstable: return "不稳定"
        case .offline: return "离线"
        }
    }
}

extension ReviewDecision {
    var tint: Color {
        switch self {
        case .pending: return .orange
        case .approved: return .green
        case .changesRequested: return .blue
        case .rejected: return .red
        }
    }

    var localizedLabel: String {
        switch self {
        case .pending: return "待审查"
        case .approved: return "已通过"
        case .changesRequested: return "已请求修改"
        case .rejected: return "已拒绝"
        }
    }
}

extension MessageSignalCategory {
    var tint: Color {
        switch self {
        case .reviewApproval: return .orange
        case .blocked: return .red
        case .approvalRequest: return .purple
        case .failure: return .red
        case .verification: return .green
        case .milestone: return .blue
        case .general: return .secondary
        }
    }
}

/// Compact deterministic category pill shared across macOS & iOS rows, bubbles, and Lead cards.
struct MessageSignalTagPill: View {
    let category: MessageSignalCategory
    var compact: Bool = false
    var emphasizedOnSelection: Bool = false

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: category.systemImage)
                .font(.system(size: compact ? 9 : 10, weight: .semibold))
            Text(compact ? category.shortLabel : category.displayLabel)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(emphasizedOnSelection ? Color.white : category.tint)
        .padding(.horizontal, compact ? 5 : 7)
        .padding(.vertical, compact ? 1.5 : 2.5)
        .background(
            emphasizedOnSelection ? Color.white.opacity(0.24) : category.tint.opacity(0.14),
            in: Capsule()
        )
        .accessibilityLabel(category.displayLabel)
    }
}

enum MessageTimestampFormatter {
    /// Relative within a day, absolute beyond it, so old history does not read as "366d ago".
    static func string(for date: Date, relativeTo now: Date = Date()) -> String {
        let delta = now.timeIntervalSince(date)
        if delta < 86_400 {
            return RelativeTimeFormatter.string(from: date, relativeTo: now)
        }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}

@MainActor
enum InlineMarkdown {
    private final class AttributedBox: @unchecked Sendable {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private static let inlineCache: NSCache<NSString, AttributedBox> = {
        let cache = NSCache<NSString, AttributedBox>()
        cache.countLimit = 400
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private static let userBubbleCache: NSCache<NSString, AttributedBox> = {
        let cache = NSCache<NSString, AttributedBox>()
        cache.countLimit = 250
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    static func clearAll() {
        inlineCache.removeAllObjects()
        userBubbleCache.removeAllObjects()
    }

    /// Parses inline Markdown without inserting into `inlineCache`. Used for actively streaming
    /// bubbles so intermediate growing prefixes do not bloat memory.
    static func attributedUncached(_ source: String) -> AttributedString {
        guard !source.isEmpty else { return AttributedString() }
        let prepared = MarkdownInlineRepair.isolateFences(source)
            .replacingOccurrences(of: "```", with: "")
            .replacingOccurrences(of: "~~~", with: "")
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        var resolved: AttributedString
        if let parsed = try? AttributedString(markdown: prepared, options: options),
           !MarkdownInlineRepair.containsRawTokens(String(parsed.characters)) {
            resolved = parsed
        } else {
            resolved = MarkdownInlineRepair.attributedString(from: prepared)
        }
        styleCustomLinks(in: &resolved, onAccentBackground: false)
        return resolved
    }

    private static func styleCustomLinks(in attributed: inout AttributedString, onAccentBackground: Bool) {
        for run in attributed.runs {
            guard let link = run.link else { continue }
            if link.scheme?.lowercased() == "mention" {
                attributed[run.range].foregroundColor = onAccentBackground ? .white : .accentColor
                attributed[run.range].inlinePresentationIntent = .stronglyEmphasized
            } else if onAccentBackground {
                attributed[run.range].foregroundColor = .white
                attributed[run.range].underlineStyle = .single
            }
        }
    }

    /// Inline-only Markdown (bold, code, links) that keeps the author's line breaks.
    /// Cached in a bounded `NSCache` so completed bubbles never re-run `cmark-gfm` during scroll.
    static func attributed(_ source: String) -> AttributedString {
        guard !source.isEmpty else { return AttributedString() }
        let key = source as NSString
        if let cached = inlineCache.object(forKey: key) {
            return cached.value
        }
        let resolved = attributedUncached(source)
        inlineCache.setObject(AttributedBox(resolved), forKey: key, cost: max(1, source.utf8.count * 4))
        return resolved
    }

    /// Inline Markdown for the accent-colored user bubble, ensuring clickable links
    /// (including `mailto:` and `mention://` addresses) render in high-contrast white.
    static func attributedForUserBubble(_ source: String) -> AttributedString {
        guard !source.isEmpty else { return AttributedString() }
        let key = source as NSString
        if let cached = userBubbleCache.object(forKey: key) {
            return cached.value
        }
        var result = attributed(source)
        styleCustomLinks(in: &result, onAccentBackground: true)
        userBubbleCache.setObject(AttributedBox(result), forKey: key, cost: max(1, source.utf8.count * 4))
        return result
    }

    /// Overlays case-insensitive search highlights onto a copy of `base` without modifying or
    /// polluting `inlineCache` / `userBubbleCache` and without breaking Markdown attributes.
    static func applySearchHighlight(
        to base: AttributedString,
        query: String,
        activeOccurrenceIndex: Int?,
        occurrenceOffset: Int = 0,
        isUserBubble: Bool = false
    ) -> (attributed: AttributedString, matchCount: Int) {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return (base, 0) }

        var result = base
        var searchStart = result.startIndex
        var matchCount = 0

        while searchStart < result.endIndex,
              let matchRange = result[searchStart..<result.endIndex].range(
                  of: needle,
                  options: [.caseInsensitive]
              ) {
            let globalOccurrence = occurrenceOffset + matchCount
            let isActive = activeOccurrenceIndex == globalOccurrence

            if isUserBubble {
                result[matchRange].backgroundColor = isActive
                    ? Color.yellow
                    : Color.yellow.opacity(0.45)
                result[matchRange].foregroundColor = .black
            } else {
                result[matchRange].backgroundColor = isActive
                    ? Color.orange.opacity(0.55)
                    : Color.yellow.opacity(0.32)
            }

            matchCount += 1
            searchStart = matchRange.upperBound
        }

        return (result, matchCount)
    }
}

// MARK: - Authenticated Image Request Environment

struct MulticaImageRequestBuilderKey: EnvironmentKey {
    static let defaultValue: (@Sendable (String) async -> URLRequest?)? = nil
}

extension EnvironmentValues {
    var multicaImageRequestBuilder: (@Sendable (String) async -> URLRequest?)? {
        get { self[MulticaImageRequestBuilderKey.self] }
        set { self[MulticaImageRequestBuilderKey.self] = newValue }
    }
}
