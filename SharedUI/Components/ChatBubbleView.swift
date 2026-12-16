import SwiftUI
import ImageIO
import MulticaCore
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// User prompt and agent reply bubbles (SPEC.md §2.2).
public struct ChatBubbleView: View, Equatable {
    public enum Role: Sendable, Equatable {
        case user(text: String, attachmentCount: Int)
        case agent(senderName: String?, markdown: String, isStreaming: Bool)
    }

    public let role: Role
    public let createdAt: Date
    public let avatarSymbol: String
    public let avatarUrl: String?
    public let avatarEmoji: String?
    public let agent: AgentContact?
    public let signalTags: [MessageSignalCategory]
    public let requiresDecision: Bool
    public let searchQuery: String
    public let activeSearchOccurrenceIndex: Int?
    public let attachments: [URL]

    public init(
        role: Role,
        createdAt: Date = Date(),
        avatarSymbol: String = "sparkles",
        avatarUrl: String? = nil,
        avatarEmoji: String? = nil,
        agent: AgentContact? = nil,
        signalTags: [MessageSignalCategory] = [],
        requiresDecision: Bool = false,
        searchQuery: String = "",
        activeSearchOccurrenceIndex: Int? = nil,
        attachments: [URL] = []
    ) {
        self.role = role
        self.createdAt = createdAt
        self.avatarSymbol = avatarSymbol
        self.avatarUrl = avatarUrl ?? agent?.avatarUrl
        self.avatarEmoji = avatarEmoji ?? agent?.avatarEmoji
        self.agent = agent
        self.signalTags = signalTags
        self.requiresDecision = requiresDecision
        self.searchQuery = searchQuery
        self.activeSearchOccurrenceIndex = activeSearchOccurrenceIndex
        self.attachments = attachments
    }

    public nonisolated static func == (lhs: ChatBubbleView, rhs: ChatBubbleView) -> Bool {
        lhs.role == rhs.role
            && lhs.createdAt == rhs.createdAt
            && lhs.avatarSymbol == rhs.avatarSymbol
            && lhs.avatarUrl == rhs.avatarUrl
            && lhs.avatarEmoji == rhs.avatarEmoji
            && lhs.agent?.id == rhs.agent?.id
            && lhs.agent?.name == rhs.agent?.name
            && lhs.signalTags == rhs.signalTags
            && lhs.requiresDecision == rhs.requiresDecision
            && lhs.searchQuery == rhs.searchQuery
            && lhs.activeSearchOccurrenceIndex == rhs.activeSearchOccurrenceIndex
            && lhs.attachments == rhs.attachments
    }

    public var body: some View {
        switch role {
        case .user(let text, let attachmentCount):
            UserPromptBubble(
                text: text,
                attachmentCount: attachmentCount,
                attachments: attachments,
                createdAt: createdAt,
                searchQuery: searchQuery,
                activeSearchOccurrenceIndex: activeSearchOccurrenceIndex
            )
        case .agent(let senderName, let markdown, let isStreaming):
            let displayName: String = {
                guard let trimmed = senderName?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !trimmed.isEmpty else {
                    return "Agent"
                }
                return trimmed
            }()
            AgentReplyBubble(
                senderName: displayName,
                markdown: markdown,
                isStreaming: isStreaming,
                createdAt: createdAt,
                avatarSymbol: avatarSymbol,
                avatarUrl: avatarUrl,
                avatarEmoji: avatarEmoji,
                agent: agent,
                signalTags: signalTags,
                requiresDecision: requiresDecision,
                searchQuery: searchQuery,
                activeSearchOccurrenceIndex: activeSearchOccurrenceIndex
            )
        }
    }
}

// MARK: - User

private struct UserPromptBubble: View, Equatable {
    let text: String
    let attachmentCount: Int
    let attachments: [URL]
    let createdAt: Date
    let searchQuery: String
    let activeSearchOccurrenceIndex: Int?

    private var imageAttachments: [URL] {
        attachments.filter { ComposerPasteboardImageHelper.isImageFileURL($0) }
    }

    private var nonImageAttachmentCount: Int {
        if !attachments.isEmpty {
            return max(0, attachments.count - imageAttachments.count)
        }
        return attachmentCount
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            Spacer(minLength: 48)

            VStack(alignment: .trailing, spacing: 3) {
                VStack(alignment: .leading, spacing: 6) {
                    if !text.isEmpty {
                        MarkdownMessageBody(
                            markdown: text,
                            isStreaming: false,
                            isAnimatingCaret: false,
                            searchQuery: searchQuery,
                            activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                            isUserBubble: true
                        )
                        .equatable()
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .tint(.white)
                    }

                    if !imageAttachments.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(imageAttachments, id: \.self) { url in
                                AuthenticatedMarkdownImageView(
                                    node: MarkdownImageNode(
                                        alt: url.lastPathComponent,
                                        urlString: url.absoluteString
                                    ),
                                    isUserBubble: true
                                )
                            }
                        }
                    }

                    if nonImageAttachmentCount > 0 {
                        Label("\(nonImageAttachmentCount) 个附件", systemImage: "paperclip")
                            .font(.caption)
                            .opacity(0.85)
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 14))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(
                            activeSearchOccurrenceIndex != nil ? Color.yellow : Color.clear,
                            lineWidth: activeSearchOccurrenceIndex != nil ? 2 : 0
                        )
                )

                Text(MessageTimestampFormatter.string(for: createdAt))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Agent

private struct AgentReplyBubble: View {
    let senderName: String
    let markdown: String
    let isStreaming: Bool
    let createdAt: Date
    let avatarSymbol: String
    let avatarUrl: String?
    let avatarEmoji: String?
    let agent: AgentContact?
    let signalTags: [MessageSignalCategory]
    let requiresDecision: Bool
    let searchQuery: String
    let activeSearchOccurrenceIndex: Int?

    @State private var isVisibleInViewport = true
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shouldAnimate: Bool {
        ViewportVisibility.shouldAnimate(
            isActive: isStreaming,
            isVisibleInViewport: isVisibleInViewport,
            isSceneActive: scenePhase == .active,
            reduceMotion: reduceMotion
        )
    }

    private var visibleSignalTags: [MessageSignalCategory] {
        Array(signalTags.filter { $0 != .general && $0 != .milestone }.prefix(2))
    }

    private var bubbleFill: Color {
        #if os(iOS)
        Color(.secondarySystemBackground)
        #else
        Color.secondary.opacity(0.12)
        #endif
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            AgentAvatarView(
                symbol: avatarSymbol,
                size: 26,
                avatarUrl: avatarUrl,
                avatarEmoji: avatarEmoji,
                agent: agent,
                enableHoverCard: agent != nil
            )

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(senderName)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)

                    if isStreaming {
                        StreamingBadge(isAnimating: shouldAnimate)
                    }

                    ForEach(visibleSignalTags) { tag in
                        MessageSignalTagPill(category: tag, compact: true)
                    }

                    if requiresDecision && !isStreaming && !visibleSignalTags.contains(where: \.impliesHumanIntervention) {
                        Text("待决策")
                            .font(.caption2.weight(.semibold))
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                    }

                    Text(MessageTimestampFormatter.string(for: createdAt))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                MarkdownMessageBody(
                    markdown: markdown,
                    isStreaming: isStreaming,
                    isAnimatingCaret: shouldAnimate,
                    searchQuery: searchQuery,
                    activeSearchOccurrenceIndex: activeSearchOccurrenceIndex
                )
                .equatable()
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(bubbleFill, in: RoundedRectangle(cornerRadius: 14))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(
                            activeSearchOccurrenceIndex != nil
                                ? Color.orange.opacity(0.85)
                                : (isStreaming
                                    ? Color.accentColor.opacity(0.45)
                                    : (requiresDecision ? (visibleSignalTags.first?.tint ?? .orange).opacity(0.35) : Color.clear)),
                            lineWidth: activeSearchOccurrenceIndex != nil ? 1.75 : 1
                        )
                )
            }

            Spacer(minLength: 32)
        }
        .trackScrollViewportVisibility(when: isStreaming, isVisible: $isVisibleInViewport)
    }
}

private struct StreamingBadge: View {
    let isAnimating: Bool

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "ellipsis")
                .symbolEffect(.variableColor.iterative, options: .repeating, isActive: isAnimating)
            Text("正在输入")
        }
        .font(.caption2)
        .fontWeight(.medium)
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.accentColor.opacity(0.12), in: Capsule())
        .accessibilityLabel("Agent 正在输入")
    }
}

/// Renders full GitHub-Flavored Markdown blocks (headings, lists, tables, blockquotes,
/// fenced code blocks, images, links, and inline styles).
private struct MarkdownMessageBody: View, Equatable {
    let markdown: String
    let isStreaming: Bool
    let isAnimatingCaret: Bool
    let searchQuery: String
    let activeSearchOccurrenceIndex: Int?
    var isUserBubble: Bool = false

    var body: some View {
        let blocks: [MarkdownBlock] = {
            guard isStreaming else {
                return MessageRenderCache.shared.markdownBlocks(for: markdown)
            }
            let (stablePrefix, activeTail) = MarkdownDocumentParser.splitStreamingPrefixAndTail(markdown)
            if stablePrefix.isEmpty {
                return MarkdownDocumentParser.parse(activeTail)
            }
            let prefixBlocks = MessageRenderCache.shared.markdownBlocks(for: stablePrefix)
            let tailBlocks = MarkdownDocumentParser.parse(activeTail)
            return prefixBlocks + tailBlocks
        }()
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                let isLast = index == blocks.count - 1
                MarkdownBlockView(
                    block: block,
                    showsCaret: isStreaming && isLast,
                    isAnimatingCaret: isAnimatingCaret,
                    searchQuery: searchQuery,
                    activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                    isUserBubble: isUserBubble
                )
            }

            if isStreaming, let last = blocks.last {
                switch last {
                case .codeBlock, .image, .table, .thematicBreak:
                    ProseText(
                        source: "",
                        showsCaret: true,
                        isAnimatingCaret: isAnimatingCaret,
                        searchQuery: "",
                        activeSearchOccurrenceIndex: nil,
                        occurrenceOffset: 0,
                        isUserBubble: isUserBubble
                    )
                default:
                    EmptyView()
                }
            }
        }
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let showsCaret: Bool
    let isAnimatingCaret: Bool
    let searchQuery: String
    let activeSearchOccurrenceIndex: Int?
    let isUserBubble: Bool

    var body: some View {
        switch block {
        case .heading(let level, let text):
            ProseText(
                source: text,
                showsCaret: showsCaret,
                isAnimatingCaret: isAnimatingCaret,
                searchQuery: searchQuery,
                activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                occurrenceOffset: 0,
                isUserBubble: isUserBubble,
                font: headingFont(for: level),
                fontWeight: .semibold,
                pointSize: headingPointSize(for: level),
                emphasized: true
            )
            .padding(.top, level <= 2 ? 4 : 2)

        case .paragraph(let text):
            ProseText(
                source: text,
                showsCaret: showsCaret,
                isAnimatingCaret: isAnimatingCaret,
                searchQuery: searchQuery,
                activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                occurrenceOffset: 0,
                isUserBubble: isUserBubble
            )

        case .unorderedList(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                    let isLastItem = showsCaret && idx == items.count - 1
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(item.indentLevel > 0 ? "◦" : "•")
                                .font(.body)
                                .foregroundStyle(isUserBubble ? Color.white.opacity(0.85) : Color.secondary)
                            if !item.text.isEmpty || isLastItem {
                                ProseText(
                                    source: item.text,
                                    showsCaret: isLastItem,
                                    isAnimatingCaret: isAnimatingCaret,
                                    searchQuery: searchQuery,
                                    activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                                    occurrenceOffset: 0,
                                    isUserBubble: isUserBubble
                                )
                            }
                        }
                        ForEach(item.images) { img in
                            AuthenticatedMarkdownImageView(node: img, isUserBubble: isUserBubble)
                                .padding(.leading, 14)
                        }
                    }
                    .padding(.leading, CGFloat(item.indentLevel) * 14)
                }
            }

        case .orderedList(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                    let isLastItem = showsCaret && idx == items.count - 1
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(item.marker)
                                .font(.body.monospacedDigit())
                                .foregroundStyle(isUserBubble ? Color.white.opacity(0.85) : Color.secondary)
                            if !item.text.isEmpty || isLastItem {
                                ProseText(
                                    source: item.text,
                                    showsCaret: isLastItem,
                                    isAnimatingCaret: isAnimatingCaret,
                                    searchQuery: searchQuery,
                                    activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                                    occurrenceOffset: 0,
                                    isUserBubble: isUserBubble
                                )
                            }
                        }
                        ForEach(item.images) { img in
                            AuthenticatedMarkdownImageView(node: img, isUserBubble: isUserBubble)
                                .padding(.leading, 18)
                        }
                    }
                    .padding(.leading, CGFloat(item.indentLevel) * 14)
                }
            }

        case .blockquote(let innerBlocks):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(isUserBubble ? Color.white.opacity(0.55) : Color.accentColor.opacity(0.55))
                    .frame(width: 3)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(innerBlocks.enumerated()), id: \.offset) { idx, inner in
                        MarkdownBlockView(
                            block: inner,
                            showsCaret: showsCaret && idx == innerBlocks.count - 1,
                            isAnimatingCaret: isAnimatingCaret,
                            searchQuery: searchQuery,
                            activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                            isUserBubble: isUserBubble
                        )
                    }
                }
                .opacity(0.92)
            }
            .padding(.vertical, 2)

        case .codeBlock(let language, let code):
            CodeBlockText(
                language: language,
                code: code,
                searchQuery: searchQuery,
                activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                occurrenceOffset: 0,
                isUserBubble: isUserBubble
            )

        case .table(let headers, let alignments, let rows):
            MarkdownTableView(
                headers: headers,
                alignments: alignments,
                rows: rows,
                isUserBubble: isUserBubble
            )

        case .image(let node):
            AuthenticatedMarkdownImageView(node: node, isUserBubble: isUserBubble)

        case .thematicBreak:
            Divider()
                .overlay(isUserBubble ? Color.white.opacity(0.35) : Color.secondary.opacity(0.25))
                .padding(.vertical, 2)
        }
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: return .title3
        case 2: return .headline
        case 3: return .subheadline
        default: return .callout
        }
    }

    private func headingPointSize(for level: Int) -> CGFloat {
        switch level {
        case 1: return 20
        case 2: return 17
        case 3: return 15
        default: return 14
        }
    }
}

private struct MarkdownTableView: View {
    let headers: [String]
    let alignments: [MarkdownTableAlignment]
    let rows: [[String]]
    let isUserBubble: Bool

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { col, header in
                        Text(isUserBubble ? InlineMarkdown.attributedForUserBubble(header) : InlineMarkdown.attributed(header))
                            .font(.caption.weight(.semibold))
                            .multilineTextAlignment(textAlignment(for: col))
                            .frame(maxWidth: .infinity, alignment: frameAlignment(for: col))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(isUserBubble ? Color.white.opacity(0.14) : Color.primary.opacity(0.06))
                    }
                }

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                    Divider()
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { col, cell in
                            Text(isUserBubble ? InlineMarkdown.attributedForUserBubble(cell) : InlineMarkdown.attributed(cell))
                                .font(.caption)
                                .multilineTextAlignment(textAlignment(for: col))
                                .frame(maxWidth: .infinity, alignment: frameAlignment(for: col))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    rowIdx.isMultiple(of: 2)
                                        ? Color.clear
                                        : (isUserBubble ? Color.white.opacity(0.05) : Color.primary.opacity(0.025))
                                )
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(
                        isUserBubble ? Color.white.opacity(0.25) : Color.primary.opacity(0.12),
                        lineWidth: 1
                    )
            )
        }
    }

    private func textAlignment(for col: Int) -> TextAlignment {
        guard col < alignments.count else { return .leading }
        switch alignments[col] {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    private func frameAlignment(for col: Int) -> Alignment {
        guard col < alignments.count else { return .leading }
        switch alignments[col] {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

// MARK: - Authenticated Inline Markdown Image & Lightbox

@MainActor
final class MarkdownImageCache {
    static let shared = MarkdownImageCache()

    private let cache: NSCache<NSString, PlatformAvatarImage> = {
        let store = NSCache<NSString, PlatformAvatarImage>()
        #if os(iOS)
        store.countLimit = 40
        store.totalCostLimit = 20 * 1024 * 1024
        #else
        store.countLimit = 80
        store.totalCostLimit = 48 * 1024 * 1024
        #endif
        return store
    }()

    private var inFlight: [String: Task<PlatformAvatarImage?, Never>] = [:]

    /// Inline chat images display at most 320x240pt; capping decoded pixels at 960px (3x)
    /// shrinks a 4K screenshot from ~48 MB RGBA down to ~2.5 MB while staying Retina-sharp.
    nonisolated static let maxDecodedPixelDimension: Int = 960

    func clearAll() {
        cache.removeAllObjects()
    }

    func image(for key: String) -> PlatformAvatarImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: PlatformAvatarImage, for key: String) {
        #if os(iOS)
        let cost = max(1, Int(image.size.width * image.scale) * Int(image.size.height * image.scale) * 4)
        #else
        let cost = max(1, Int(image.size.width) * Int(image.size.height) * 4)
        #endif
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    func loadImage(
        for key: String,
        requestBuilder: (@Sendable (String) async -> URLRequest?)?
    ) async -> PlatformAvatarImage? {
        if let cached = image(for: key) {
            return cached
        }
        if let existing = inFlight[key] {
            return await existing.value
        }

        let task = Task.detached(priority: .utility) { () -> PlatformAvatarImage? in
            // 1. Local file:// attachment (off-main file read + downsampled decode)
            if let url = URL(string: key), url.isFileURL {
                guard let data = try? Data(contentsOf: url) else { return nil }
                return Self.decodeDownsampledImageOffMain(from: data, maxPixelSize: Self.maxDecodedPixelDimension)
            }

            // 2. Inline data:image/... URI (off-main Base64 + downsampled decode)
            if key.lowercased().hasPrefix("data:image/"),
               let range = key.range(of: ";base64,", options: [.caseInsensitive]),
               let data = Data(base64Encoded: String(key[range.upperBound...]), options: .ignoreUnknownCharacters) {
                return Self.decodeDownsampledImageOffMain(from: data, maxPixelSize: Self.maxDecodedPixelDimension)
            }

            // 3. Remote / relative URL (with Multica auth headers when same-origin)
            let request: URLRequest?
            if let requestBuilder {
                request = await requestBuilder(key)
            } else if let direct = URL(string: key),
                      let scheme = direct.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" {
                request = URLRequest(url: direct)
            } else {
                request = nil
            }

            guard let request else { return nil }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    return nil
                }
                return Self.decodeDownsampledImageOffMain(from: data, maxPixelSize: Self.maxDecodedPixelDimension)
            } catch {
                return nil
            }
        }

        inFlight[key] = task
        let decoded = await task.value
        inFlight.removeValue(forKey: key)
        if let decoded {
            store(decoded, for: key)
        }
        return decoded
    }

    nonisolated static func decodeDownsampledImageOffMain(
        from data: Data,
        maxPixelSize: Int
    ) -> PlatformAvatarImage? {
        #if os(iOS)
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        if let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) {
            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize)
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) {
                return UIImage(cgImage: cgImage)
            }
        }
        guard let image = UIImage(data: data) else { return nil }
        return image.preparingForDisplay() ?? image
        #else
        return NSImage(data: data)
        #endif
    }
}

private struct AuthenticatedMarkdownImageView: View {
    let node: MarkdownImageNode
    let isUserBubble: Bool

    @Environment(\.multicaImageRequestBuilder) private var imageRequestBuilder
    @State private var loadedImage: PlatformAvatarImage?
    @State private var isLoading = false
    @State private var didFail = false
    @State private var isShowingPreview = false

    var body: some View {
        Group {
            if let image = loadedImage {
                Button {
                    isShowingPreview = true
                } label: {
                    platformSwiftUIImage(image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: 320, maxHeight: 240)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(
                                    isUserBubble ? Color.white.opacity(0.25) : Color.primary.opacity(0.10),
                                    lineWidth: 1
                                )
                        )
                }
                .buttonStyle(.plain)
                .help(node.alt.isEmpty ? "点击查看大图" : "\(node.alt)（点击查看大图）")
                .sheet(isPresented: $isShowingPreview) {
                    MarkdownImageLightboxSheet(image: image, title: node.alt.isEmpty ? "图片预览" : node.alt)
                }
            } else if isLoading {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(node.alt.isEmpty ? "正在加载图片…" : node.alt)
                        .font(.caption)
                        .foregroundStyle(isUserBubble ? Color.white.opacity(0.85) : Color.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    isUserBubble ? Color.white.opacity(0.14) : Color.primary.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 8)
                )
            } else if didFail {
                HStack(spacing: 6) {
                    Image(systemName: "photo")
                        .font(.caption)
                    Text(node.alt.isEmpty ? "图片加载失败" : node.alt)
                        .font(.caption)
                        .lineLimit(1)
                }
                .foregroundStyle(isUserBubble ? Color.white.opacity(0.85) : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    isUserBubble ? Color.white.opacity(0.14) : Color.primary.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 8)
                )
            } else {
                Color.clear
                    .frame(width: 120, height: 80)
            }
        }
        .task(id: node.urlString) {
            await loadImage()
        }
    }

    private func platformSwiftUIImage(_ image: PlatformAvatarImage) -> Image {
        #if os(macOS)
        Image(nsImage: image)
        #else
        Image(uiImage: image)
        #endif
    }

    private func loadImage() async {
        let key = node.urlString
        if let cached = MarkdownImageCache.shared.image(for: key) {
            loadedImage = cached
            didFail = false
            return
        }

        isLoading = true
        didFail = false
        defer { isLoading = false }

        if let img = await MarkdownImageCache.shared.loadImage(
            for: key,
            requestBuilder: imageRequestBuilder
        ) {
            loadedImage = img
            didFail = false
        } else {
            didFail = true
        }
    }
}

private struct MarkdownImageLightboxSheet: View {
    let image: PlatformAvatarImage
    let title: String

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView([.horizontal, .vertical]) {
                Group {
                    #if os(macOS)
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                    #else
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                    #endif
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 540, minHeight: 420)
        #endif
    }
}

#if os(macOS)
/// Read-only AppKit text. Selection stays inside this view.
///
/// Heights come from a detached TextKit 1 measurer. `sizeThatFits` must not
/// call `ensureLayout` on the live text view: that resizes the view
/// (`widthTracksTextView` + `isVerticallyResizable`) and re-enters SwiftUI
/// layout on the main thread.
private struct SelectableProseBlock: NSViewRepresentable {
    let attributed: AttributedString
    let cacheKey: String
    var pointSize: CGFloat
    var emphasized: Bool
    var isLightText: Bool
    var monospaced: Bool = false

    func makeNSView(context: Context) -> SelectableProseNSTextView {
        let textView = SelectableProseNSTextView()
        // Touching `layoutManager` opts into TextKit 1, matching the measurer.
        _ = textView.layoutManager
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.heightTracksTextView = false
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = []
        textView.isAutomaticTextCompletionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.focusRingType = .none
        textView.clipsToBounds = true
        return textView
    }

    func updateNSView(_ textView: SelectableProseNSTextView, context: Context) {
        let width = textView.measuredSize.width > 1
            ? textView.measuredSize.width
            : SelectableProseMeasurer.quantizedWidth(nil)
        let needsText = textView.renderedKey != cacheKey
        let needsWidth = abs(textView.appliedWidth - width) > 0.5
        guard needsText || needsWidth else { return }
        if needsText {
            textView.renderedKey = cacheKey
            textView.textStorage?.setAttributedString(styledText)
        }
        guard needsWidth, let container = textView.textContainer else { return }
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        textView.appliedWidth = width
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SelectableProseNSTextView, context: Context) -> CGSize? {
        let width = SelectableProseMeasurer.quantizedWidth(proposal.width)
        let text = styledText
        let height = SelectableProseMeasurer.height(
            cacheKey: measureCacheKey,
            width: width,
            text: text,
            minimumHeight: ceil(pointSize + 4)
        )
        nsView.measuredSize = NSSize(width: width, height: height)
        return CGSize(width: width, height: height)
    }

    private var measureCacheKey: String {
        "\(cacheKey)\u{1e}\(pointSize)\u{1e}\(emphasized)\u{1e}\(monospaced)\u{1e}\(isLightText)"
    }

    private var styledText: NSAttributedString {
        let base = NSMutableAttributedString(attributedString: NSAttributedString(attributed))
        let range = NSRange(location: 0, length: base.length)
        guard range.length > 0 else { return base }
        let weight: NSFont.Weight = emphasized ? .semibold : .regular
        let font = monospaced
            ? NSFont.monospacedSystemFont(ofSize: pointSize, weight: weight)
            : NSFont.systemFont(ofSize: pointSize, weight: weight)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = monospaced ? .byCharWrapping : .byWordWrapping
        paragraph.lineSpacing = 2
        let lineBox = ceil(font.ascender - font.descender + max(font.leading, 0))
        paragraph.minimumLineHeight = lineBox
        paragraph.maximumLineHeight = 0
        base.addAttribute(.paragraphStyle, value: paragraph, range: range)
        base.enumerateAttribute(.font, in: range) { value, subrange, _ in
            if value == nil {
                base.addAttribute(.font, value: font, range: subrange)
            }
        }
        if isLightText {
            base.enumerateAttribute(.foregroundColor, in: range) { value, subrange, _ in
                if value == nil {
                    base.addAttribute(.foregroundColor, value: NSColor.white, range: subrange)
                }
            }
        }
        return base
    }
}

/// TextKit 1 measurement that never touches a view in the SwiftUI hierarchy.
/// Layout runs on the main thread only; SwiftUI calls `sizeThatFits` there.
@MainActor
private enum SelectableProseMeasurer {
    private static let storage: NSTextStorage = {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        return storage
    }()

    private static var heights: [String: CGFloat] = [:]
    private static var measuring = false

    static func quantizedWidth(_ proposed: CGFloat?) -> CGFloat {
        let raw = proposed ?? 360
        guard raw.isFinite, raw > 0 else { return 360 }
        return max(floor(raw), 40)
    }

    static func height(cacheKey: String, width: CGFloat, text: NSAttributedString, minimumHeight: CGFloat) -> CGFloat {
        let bucket = Int(quantizedWidth(width))
        let key = "\(bucket)\u{1f}\(cacheKey)"
        if let cached = heights[key] {
            return cached
        }
        if measuring {
            return minimumHeight
        }
        measuring = true
        defer { measuring = false }
        guard let layout = storage.layoutManagers.first,
              let container = layout.textContainers.first else {
            return minimumHeight
        }
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.containerSize = NSSize(width: CGFloat(bucket), height: CGFloat.greatestFiniteMagnitude)
        storage.setAttributedString(text)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        let measured = ceil(used.height + abs(min(used.origin.y, 0))) + 1
        let height = max(measured, minimumHeight)
        if heights.count > 600 {
            heights.removeAll(keepingCapacity: true)
        }
        heights[key] = height
        return height
    }
}

private final class SelectableProseNSTextView: NSTextView {
    var renderedKey: String?
    var appliedWidth: CGFloat = -1
    var measuredSize: NSSize = .zero

    override var intrinsicContentSize: NSSize {
        guard measuredSize.height > 0 else {
            return NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }
        return measuredSize
    }

    /// SwiftUI owns the frame. Invalidating intrinsic size here re-enters
    /// `sizeThatFits` and pegs the main thread.
    override func invalidateIntrinsicContentSize() {}
}
#endif

private struct ProseText: View, Equatable {
    let source: String
    let showsCaret: Bool
    let isAnimatingCaret: Bool
    let searchQuery: String
    let activeSearchOccurrenceIndex: Int?
    let occurrenceOffset: Int
    var isUserBubble: Bool = false
    var font: Font = .body
    var fontWeight: Font.Weight? = nil
    var pointSize: CGFloat = 13
    var emphasized: Bool = false

    var body: some View {
        if showsCaret {
            // Streaming caret stays a single SwiftUI Text and is not selectable, so a blink
            // or a mouse drag does not walk the timeline's text accessibility tree.
            let base = renderedStreamingAttributed
            TimelineView(.animation(minimumInterval: 0.5, paused: !isAnimatingCaret)) { context in
                let isVisible = !isAnimatingCaret || Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
                (Text(base) + Text(" ▍").foregroundStyle(Color.accentColor.opacity(isVisible ? 1 : 0)))
                    .font(font)
                    .fontWeight(fontWeight)
            }
        } else {
            #if os(macOS)
            SelectableProseBlock(
                attributed: renderedAttributed,
                cacheKey: "\(source)\u{1e}\(searchQuery)\u{1e}\(activeSearchOccurrenceIndex ?? -1)\u{1e}\(isUserBubble)",
                pointSize: pointSize,
                emphasized: emphasized || fontWeight == .semibold || fontWeight == .bold,
                isLightText: isUserBubble
            )
            .fixedSize(horizontal: false, vertical: true)
            #else
            Text(renderedAttributed)
                .font(font)
                .fontWeight(fontWeight)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: isUserBubble ? .infinity : nil, alignment: .leading)
            #endif
        }
    }

    private var renderedAttributed: AttributedString {
        let base = isUserBubble
            ? InlineMarkdown.attributedForUserBubble(source)
            : InlineMarkdown.attributed(source)
        guard !searchQuery.isEmpty else { return base }
        return InlineMarkdown.applySearchHighlight(
            to: base,
            query: searchQuery,
            activeOccurrenceIndex: activeSearchOccurrenceIndex,
            occurrenceOffset: occurrenceOffset,
            isUserBubble: isUserBubble
        ).attributed
    }

    private var renderedStreamingAttributed: AttributedString {
        var result = InlineMarkdown.attributedUncached(source)
        if !searchQuery.isEmpty {
            result = InlineMarkdown.applySearchHighlight(
                to: result,
                query: searchQuery,
                activeOccurrenceIndex: activeSearchOccurrenceIndex,
                occurrenceOffset: occurrenceOffset,
                isUserBubble: isUserBubble
            ).attributed
        }
        return result
    }
}

private struct CodeBlockText: View, Equatable {
    var language: String? = nil
    let code: String
    let searchQuery: String
    let activeSearchOccurrenceIndex: Int?
    let occurrenceOffset: Int
    var isUserBubble: Bool = false

    private var renderedCode: AttributedString {
        let base = AttributedString(code)
        guard !searchQuery.isEmpty else { return base }
        return InlineMarkdown.applySearchHighlight(
            to: base,
            query: searchQuery,
            activeOccurrenceIndex: activeSearchOccurrenceIndex,
            occurrenceOffset: occurrenceOffset,
            isUserBubble: isUserBubble
        ).attributed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let language, !language.isEmpty {
                Text(language)
                    .font(.caption2.monospaced())
                    .foregroundStyle(isUserBubble ? Color.white.opacity(0.75) : Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.top, 5)
            }
            #if os(macOS)
            SelectableProseBlock(
                attributed: renderedCode,
                cacheKey: "code:\(code)\u{1e}\(searchQuery)\u{1e}\(activeSearchOccurrenceIndex ?? -1)",
                pointSize: 12,
                emphasized: false,
                isLightText: isUserBubble,
                monospaced: true
            )
            .fixedSize(horizontal: false, vertical: true)
            .padding(8)
            #else
            if isUserBubble {
                Text(renderedCode)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(renderedCode)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                }
            }
            #endif
        }
        .background(
            isUserBubble ? Color.black.opacity(0.18) : Color.primary.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 8)
        )
    }
}

#Preview("ChatBubbleView") {
    ScrollView {
        VStack(alignment: .leading, spacing: 12) {
            ChatBubbleView(
                role: .user(
                    text: "Refactor the auth middleware timeout and add retry backoff tests.",
                    attachmentCount: 1
                ),
                createdAt: Date().addingTimeInterval(-240)
            )
            ChatBubbleView(
                role: .agent(
                    senderName: "Lead Bot",
                    markdown: "I analyzed `AuthMiddleware.swift` and added **bounded exponential backoff**.\n\n```swift\nlet delay = min(base * pow(2, attempt), cap)\n```\nRunning verification now.",
                    isStreaming: false
                ),
                createdAt: Date().addingTimeInterval(-200)
            )
            ChatBubbleView(
                role: .agent(
                    senderName: "Codex Worker",
                    markdown: "On it — analyzing your request",
                    isStreaming: true
                ),
                createdAt: Date(),
                avatarSymbol: "terminal"
            )
        }
        .padding()
    }
    .frame(minWidth: 360, minHeight: 360)
}
