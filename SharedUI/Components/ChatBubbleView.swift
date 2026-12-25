import SwiftUI
import ImageIO
import MulticaCore
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct QuoteComposerTextKey: EnvironmentKey {
    static let defaultValue: (@MainActor (String) -> Void)? = nil
}

extension EnvironmentValues {
    var quoteComposerText: (@MainActor (String) -> Void)? {
        get { self[QuoteComposerTextKey.self] }
        set { self[QuoteComposerTextKey.self] = newValue }
    }
}

enum IssueThreadRootCommentIdKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

enum ReplyToIssueThreadKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (String) -> Void)? = nil
}

extension EnvironmentValues {
    var issueThreadRootCommentId: String? {
        get { self[IssueThreadRootCommentIdKey.self] }
        set { self[IssueThreadRootCommentIdKey.self] = newValue }
    }

    var replyToIssueThread: (@MainActor @Sendable (String) -> Void)? {
        get { self[ReplyToIssueThreadKey.self] }
        set { self[ReplyToIssueThreadKey.self] = newValue }
    }
}

enum SystemPasteboardCopy {
    static func copy(_ string: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = string
        #endif
    }
}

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
    public let messageId: String

    @Environment(\.quoteComposerText) private var quoteComposerText
    @Environment(\.issueThreadRootCommentId) private var issueThreadRootCommentId
    @Environment(\.replyToIssueThread) private var replyToIssueThread
    #if os(iOS)
    @State private var isSelectingText = false
    #endif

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
        attachments: [URL] = [],
        messageId: String = ""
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
        self.messageId = messageId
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
            && lhs.messageId == rhs.messageId
    }

    private var readableText: String {
        switch role {
        case .user(let text, _):
            return MarkdownQuoteFormatter.strippingSoftBreaks(text)
        case .agent(_, let markdown, _):
            return MarkdownQuoteFormatter.strippingSoftBreaks(markdown)
        }
    }

    public var body: some View {
        bubbleContent
            .contextMenu {
                if let rootCommentId = issueThreadRootCommentId {
                    Button {
                        replyToIssueThread?(rootCommentId)
                    } label: {
                        Label("回复此 Thread", systemImage: "arrowshape.turn.up.left")
                    }
                }
                Button {
                    quoteComposerText?(readableText)
                } label: {
                    Label("引用消息", systemImage: "text.quote")
                }
                Button {
                    SystemPasteboardCopy.copy(readableText)
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }
                #if os(iOS)
                Button {
                    isSelectingText = true
                } label: {
                    Label("选择文本", systemImage: "selection.pin.in.out")
                }
                #endif
            }
            #if os(iOS)
            .sheet(isPresented: $isSelectingText) {
                MessageTextSelectionSheet(
                    text: readableText,
                    onQuoteSelection: { selected in
                        quoteComposerText?(selected)
                    }
                )
            }
            #endif
    }

    @ViewBuilder
    private var bubbleContent: some View {
        switch role {
        case .user(let text, let attachmentCount):
            UserPromptBubble(
                text: text,
                attachmentCount: attachmentCount,
                attachments: attachments,
                createdAt: createdAt,
                searchQuery: searchQuery,
                activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                messageId: messageId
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
                activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                messageId: messageId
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
    let messageId: String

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
            Color.clear
                .frame(width: 48)
                .accessibilityHidden(true)

            VStack(alignment: .trailing, spacing: 3) {
                VStack(alignment: .leading, spacing: 6) {
                    if !text.isEmpty {
                        MarkdownMessageBody(
                            markdown: text,
                            isStreaming: false,
                            isAnimatingCaret: false,
                            searchQuery: searchQuery,
                            activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                            isUserBubble: true,
                            messageId: messageId
                        )
                        .equatable()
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
            .frame(maxWidth: .infinity, alignment: .trailing)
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
    let messageId: String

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
                    activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                    messageId: messageId
                )
                .equatable()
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
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 32)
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

/// Proposes one column width to every block and refuses to grow past it.
/// A wide table or an unwrapped paragraph cannot push later lines past the clip.
private struct MarkdownColumnLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let wrap = resolvedWrap(proposal, subviews: subviews)
        let stacked = stack(subviews: subviews, width: wrap)
        guard let proposed = ProseColumnMetrics.quantizedProposal(proposal.width) else {
            return CGSize(width: stacked.width, height: stacked.height)
        }
        return CGSize(width: min(proposed, max(stacked.width, 1)), height: stacked.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        let width = max(bounds.width, 1)
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            subview.place(
                at: CGPoint(x: bounds.minX, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: size.height)
            )
            y += size.height
            if index < subviews.count - 1 {
                y += spacing
            }
        }
    }

    private func resolvedWrap(_ proposal: ProposedViewSize, subviews: Subviews) -> CGFloat {
        if let width = ProseColumnMetrics.quantizedProposal(proposal.width) {
            return width
        }
        let ideal = subviews.map { subview in
            subview.sizeThatFits(
                ProposedViewSize(width: ProseColumnMetrics.unboundedMeasureWidth, height: nil)
            ).width
        }.max() ?? 40
        return max(ideal, 1)
    }

    private func stack(subviews: Subviews, width: CGFloat) -> CGSize {
        var contentWidth: CGFloat = 0
        var height: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            contentWidth = max(contentWidth, min(size.width, width))
            height += size.height
            if index > 0 {
                height += spacing
            }
        }
        return CGSize(width: max(contentWidth, 1), height: height)
    }
}

/// Marker column plus wrapping text. The text is proposed only the leftover width,
/// so a bullet cannot make the line lay out wider than the row and then clip.
private struct MarkerAndTextLayout: Layout {
    var markerWidth: CGFloat
    var spacing: CGFloat = ProseColumnMetrics.markerSpacing

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let marker = subviews.first else { return .zero }
        let column = ProseColumnMetrics.quantizedProposal(proposal.width)
        let textWidth = column.map {
            ProseColumnMetrics.listTextWidth(columnWidth: $0, indentLevel: 0, markerWidth: markerWidth)
        }
        let markerSize = marker.sizeThatFits(ProposedViewSize(width: markerWidth, height: nil))
        let textSize = subviews.dropFirst().first?.sizeThatFits(
            ProposedViewSize(width: textWidth, height: nil)
        ) ?? .zero
        let natural = markerWidth + spacing + textSize.width
        let width = column.map { min($0, max(natural, 1)) } ?? natural
        return CGSize(width: width, height: max(markerSize.height, textSize.height, 1))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let marker = subviews.first else { return }
        let textWidth = ProseColumnMetrics.listTextWidth(
            columnWidth: max(bounds.width, 1),
            indentLevel: 0,
            markerWidth: markerWidth
        )
        let markerSize = marker.sizeThatFits(ProposedViewSize(width: markerWidth, height: nil))
        marker.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: markerWidth, height: markerSize.height)
        )
        guard let text = subviews.dropFirst().first else { return }
        let textSize = text.sizeThatFits(ProposedViewSize(width: textWidth, height: nil))
        text.place(
            at: CGPoint(x: bounds.minX + markerWidth + spacing, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: textWidth, height: textSize.height)
        )
    }
}

/// Renders full GitHub-Flavored Markdown blocks (headings, lists, tables, blockquotes,
/// fenced code blocks, images, links, and inline styles).
///
/// Consecutive prose blocks share one text view. Code, tables, and images stay
/// standalone. Completed messages reuse cached segments; the streaming tail stays
/// on lightweight SwiftUI text so token updates do not spawn AppKit views.
private struct MarkdownMessageBody: View, Equatable {
    let markdown: String
    let isStreaming: Bool
    let isAnimatingCaret: Bool
    let searchQuery: String
    let activeSearchOccurrenceIndex: Int?
    var isUserBubble: Bool = false
    var messageId: String = ""

    var body: some View {
        let segments = renderSegments
        let offsets = SearchOccurrenceLayout.offsets(for: segments, query: searchQuery)
        MarkdownColumnLayout(spacing: 6) {
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                let isLast = index == segments.count - 1
                MarkdownSegmentView(
                    segment: segment,
                    showsCaret: isStreaming && isLast,
                    isAnimatingCaret: isAnimatingCaret,
                    searchQuery: searchQuery,
                    activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                    occurrenceOffset: offsets.indices.contains(index) ? offsets[index] : 0,
                    isUserBubble: isUserBubble,
                    messageId: messageId,
                    segmentIndex: index,
                    usesSelectableTextView: !isStreaming
                )
            }

            if isStreaming, let last = segments.last, !last.isProse {
                ProseText(
                    source: "",
                    showsCaret: true,
                    isAnimatingCaret: isAnimatingCaret,
                    searchQuery: "",
                    activeSearchOccurrenceIndex: nil,
                    occurrenceOffset: 0,
                    isUserBubble: isUserBubble
                )
            }
        }
    }

    private var renderSegments: [MarkdownRenderSegment] {
        guard isStreaming else {
            return MessageRenderCache.shared.coalescedSegments(for: markdown)
        }
        let (stablePrefix, activeTail) = MarkdownDocumentParser.splitStreamingPrefixAndTail(markdown)
        if stablePrefix.isEmpty {
            return MarkdownProseCoalescer.segments(from: MarkdownDocumentParser.parse(activeTail))
        }
        let prefix = MessageRenderCache.shared.coalescedSegments(for: stablePrefix)
        let tail = MarkdownProseCoalescer.segments(from: MarkdownDocumentParser.parse(activeTail))
        return prefix + tail
    }
}

/// Occurrence index of the first match inside each rendered segment.
@MainActor
private enum SearchOccurrenceLayout {
    static func offsets(for segments: [MarkdownRenderSegment], query: String) -> [Int] {
        var offsets: [Int] = []
        var running = 0
        for segment in segments {
            offsets.append(running)
            running += ConversationSearchHighlight.occurrenceCount(in: plainText(segment), query: query)
        }
        return offsets
    }

    static func plainText(_ segment: MarkdownRenderSegment) -> String {
        switch segment {
        case .prose(let blocks):
            return prosePlainText(blocks)
        case .codeBlock(_, let code):
            return code
        case .table(let headers, _, let rows):
            return (headers + rows.flatMap { $0 }).joined(separator: "\n")
        case .image:
            return ""
        }
    }

    private static func prosePlainText(_ blocks: [MarkdownBlock]) -> String {
        blocks.map { block in
            switch block {
            case .heading(_, let text), .paragraph(let text):
                return String(InlineMarkdown.attributed(text).characters)
            case .unorderedList(let items), .orderedList(let items):
                return items.map { String(InlineMarkdown.attributed($0.text).characters) }.joined(separator: "\n")
            case .blockquote(let inner):
                return prosePlainText(inner)
            default:
                return ""
            }
        }.joined(separator: "\n")
    }
}

private struct MarkdownSegmentView: View {
    let segment: MarkdownRenderSegment
    let showsCaret: Bool
    let isAnimatingCaret: Bool
    let searchQuery: String
    let activeSearchOccurrenceIndex: Int?
    let occurrenceOffset: Int
    let isUserBubble: Bool
    let messageId: String
    let segmentIndex: Int
    let usesSelectableTextView: Bool

    var body: some View {
        switch segment {
        case .prose(let blocks):
            CoalescedProseView(
                blocks: blocks,
                showsCaret: showsCaret,
                isAnimatingCaret: isAnimatingCaret,
                searchQuery: searchQuery,
                activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                occurrenceOffset: occurrenceOffset,
                isUserBubble: isUserBubble,
                messageId: messageId,
                segmentIndex: segmentIndex,
                usesSelectableTextView: usesSelectableTextView
            )

        case .codeBlock(let language, let code):
            CodeBlockText(
                language: language,
                code: code,
                searchQuery: searchQuery,
                activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                occurrenceOffset: occurrenceOffset,
                isUserBubble: isUserBubble,
                messageId: messageId
            )

        case .table(let headers, let alignments, let rows):
            MarkdownTableView(
                headers: headers,
                alignments: alignments,
                rows: rows,
                isUserBubble: isUserBubble,
                searchQuery: searchQuery,
                activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                occurrenceOffset: occurrenceOffset
            )

        case .image(let node):
            AuthenticatedMarkdownImageView(node: node, isUserBubble: isUserBubble)
        }
    }
}

private struct CoalescedProseView: View {
    let blocks: [MarkdownBlock]
    let showsCaret: Bool
    let isAnimatingCaret: Bool
    let searchQuery: String
    let activeSearchOccurrenceIndex: Int?
    let occurrenceOffset: Int
    let isUserBubble: Bool
    let messageId: String
    let segmentIndex: Int
    let usesSelectableTextView: Bool

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if showsCaret {
            let base = CoalescedProseBuilder.swiftAttributed(
                blocks: blocks,
                isUserBubble: isUserBubble,
                searchQuery: "",
                activeSearchOccurrenceIndex: nil
            ).applyingSearchHighlight(
                query: searchQuery,
                occurrenceOffset: occurrenceOffset,
                activeOccurrenceIndex: activeSearchOccurrenceIndex,
                isUserBubble: isUserBubble,
                isDark: colorScheme == .dark
            )
            TimelineView(.animation(minimumInterval: 0.5, paused: !isAnimatingCaret)) { context in
                let isVisible = !isAnimatingCaret || Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
                (Text(base) + Text(" ▍").foregroundStyle(Color.accentColor.opacity(isVisible ? 1 : 0)))
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            #if os(macOS)
            if usesSelectableTextView {
                let appearance = ProseAppearanceToken(isDark: colorScheme == .dark)
                let source = CoalescedProseBuilder.plainFingerprint(blocks)
                let key = MessageProseCacheKey.make(
                    messageId: messageId.isEmpty ? source : messageId,
                    markdown: source + "\u{1e}" + (isUserBubble ? "u" : "a"),
                    colorScheme: appearance,
                    containerWidth: 0,
                    segmentIndex: segmentIndex
                )
                SelectableProseBlock(
                    attributed: AttributedString(),
                    cacheKey: key.storageKey,
                    pointSize: 13,
                    emphasized: false,
                    isLightText: isUserBubble,
                    prebuiltStyled: CoalescedProseBuilder.cachedNSAttributed(
                        blocks: blocks,
                        key: key,
                        isUserBubble: isUserBubble,
                        searchQuery: "",
                        activeSearchOccurrenceIndex: nil
                    ),
                    alreadyStyled: true,
                    searchQuery: searchQuery,
                    activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                    occurrenceOffset: occurrenceOffset,
                    highlightMessageId: messageId
                )
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(
                    CoalescedProseBuilder.swiftAttributed(
                        blocks: blocks,
                        isUserBubble: isUserBubble,
                        searchQuery: "",
                        activeSearchOccurrenceIndex: nil
                    ).applyingSearchHighlight(
                        query: searchQuery,
                        occurrenceOffset: occurrenceOffset,
                        activeOccurrenceIndex: activeSearchOccurrenceIndex,
                        isUserBubble: isUserBubble,
                        isDark: colorScheme == .dark
                    )
                )
                .font(.body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            #else
            Text(
                CoalescedProseBuilder.swiftAttributed(
                    blocks: blocks,
                    isUserBubble: isUserBubble,
                    searchQuery: "",
                    activeSearchOccurrenceIndex: nil
                ).applyingSearchHighlight(
                    query: searchQuery,
                    occurrenceOffset: occurrenceOffset,
                    activeOccurrenceIndex: activeSearchOccurrenceIndex,
                    isUserBubble: isUserBubble,
                    isDark: colorScheme == .dark
                )
            )
            .font(.body)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: isUserBubble ? .infinity : nil, alignment: .leading)
            #endif
        }
    }
}

/// Builds one attributed string for a coalesced prose segment.
@MainActor
private enum CoalescedProseBuilder {
    static func plainFingerprint(_ blocks: [MarkdownBlock]) -> String {
        blocks.map { block in
            switch block {
            case .heading(let level, let text): return "h\(level):\(text)"
            case .paragraph(let text): return "p:\(text)"
            case .unorderedList(let items):
                return "ul:" + items.map { "\($0.indentLevel):\($0.text)" }.joined(separator: "|")
            case .orderedList(let items):
                return "ol:" + items.map { "\($0.marker):\($0.indentLevel):\($0.text)" }.joined(separator: "|")
            case .blockquote(let inner): return "q:" + plainFingerprint(inner)
            case .thematicBreak: return "hr"
            case .codeBlock(_, let code): return "c:\(code)"
            case .table(let headers, _, let rows): return "t:\(headers.joined())\(rows.count)"
            case .image(let node): return "i:\(node.urlString)"
            }
        }.joined(separator: "\n")
    }

    static func swiftAttributed(
        blocks: [MarkdownBlock],
        isUserBubble: Bool,
        searchQuery: String,
        activeSearchOccurrenceIndex: Int?
    ) -> AttributedString {
        var result = AttributedString()
        for (index, block) in blocks.enumerated() {
            if index > 0 {
                result.append(AttributedString("\n"))
            }
            result.append(
                swiftAttributed(
                    block: block,
                    isUserBubble: isUserBubble,
                    searchQuery: searchQuery,
                    activeSearchOccurrenceIndex: activeSearchOccurrenceIndex
                )
            )
        }
        return result
    }

    private static func swiftAttributed(
        block: MarkdownBlock,
        isUserBubble: Bool,
        searchQuery: String,
        activeSearchOccurrenceIndex: Int?
    ) -> AttributedString {
        switch block {
        case .heading(let level, let text):
            var attributed = inline(text, isUserBubble: isUserBubble, searchQuery: searchQuery, activeSearchOccurrenceIndex: activeSearchOccurrenceIndex)
            attributed.font = headingFont(for: level)
            return attributed
        case .paragraph(let text):
            return inline(text, isUserBubble: isUserBubble, searchQuery: searchQuery, activeSearchOccurrenceIndex: activeSearchOccurrenceIndex)
        case .unorderedList(let items):
            return listAttributed(items, ordered: false, isUserBubble: isUserBubble, searchQuery: searchQuery, activeSearchOccurrenceIndex: activeSearchOccurrenceIndex)
        case .orderedList(let items):
            return listAttributed(items, ordered: true, isUserBubble: isUserBubble, searchQuery: searchQuery, activeSearchOccurrenceIndex: activeSearchOccurrenceIndex)
        case .blockquote(let inner):
            var attributed = swiftAttributed(blocks: inner, isUserBubble: isUserBubble, searchQuery: searchQuery, activeSearchOccurrenceIndex: activeSearchOccurrenceIndex)
            attributed.foregroundColor = isUserBubble ? Color.white.opacity(0.88) : Color.secondary
            return attributed
        case .thematicBreak:
            var attributed = AttributedString("────────")
            attributed.foregroundColor = isUserBubble ? Color.white.opacity(0.45) : Color.secondary
            return attributed
        case .codeBlock, .table, .image:
            return AttributedString()
        }
    }

    private static func listAttributed(
        _ items: [MarkdownListItem],
        ordered: Bool,
        isUserBubble: Bool,
        searchQuery: String,
        activeSearchOccurrenceIndex: Int?
    ) -> AttributedString {
        var result = AttributedString()
        for (index, item) in items.enumerated() {
            if index > 0 { result.append(AttributedString("\n")) }
            let indent = String(repeating: "  ", count: item.indentLevel)
            let marker = ordered ? "\(item.marker) " : (item.indentLevel > 0 ? "◦ " : "• ")
            var line = AttributedString(indent + marker)
            line.foregroundColor = isUserBubble ? Color.white.opacity(0.85) : Color.secondary
            line.append(inline(item.text, isUserBubble: isUserBubble, searchQuery: searchQuery, activeSearchOccurrenceIndex: activeSearchOccurrenceIndex))
            result.append(line)
        }
        return result
    }

    private static func inline(
        _ source: String,
        isUserBubble: Bool,
        searchQuery: String,
        activeSearchOccurrenceIndex: Int?
    ) -> AttributedString {
        let base = isUserBubble
            ? InlineMarkdown.attributedForUserBubble(source)
            : InlineMarkdown.attributed(source)
        guard !searchQuery.isEmpty else { return base }
        return InlineMarkdown.applySearchHighlight(
            to: base,
            query: searchQuery,
            activeOccurrenceIndex: activeSearchOccurrenceIndex,
            occurrenceOffset: 0,
            isUserBubble: isUserBubble
        ).attributed
    }

    private static func headingFont(for level: Int) -> Font {
        switch level {
        case 1: return .title3.weight(.semibold)
        case 2: return .headline
        case 3: return .subheadline.weight(.semibold)
        default: return .callout.weight(.semibold)
        }
    }

    #if os(macOS)
    static func cachedNSAttributed(
        blocks: [MarkdownBlock],
        key: MessageProseCacheKey,
        isUserBubble: Bool,
        searchQuery: String,
        activeSearchOccurrenceIndex: Int?
    ) -> NSAttributedString {
        if let cached = MessageRenderCache.shared.cachedAttributedProse(for: key) {
            return cached
        }
        let built = nsAttributed(
            blocks: blocks,
            isUserBubble: isUserBubble,
            searchQuery: searchQuery,
            activeSearchOccurrenceIndex: activeSearchOccurrenceIndex
        )
        MessageRenderCache.shared.storeAttributedProse(built, for: key)
        return built
    }

    static func nsAttributed(
        blocks: [MarkdownBlock],
        isUserBubble: Bool,
        searchQuery: String,
        activeSearchOccurrenceIndex: Int?
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for (index, block) in blocks.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(string: "\n"))
            }
            result.append(
                nsAttributed(
                    block: block,
                    isUserBubble: isUserBubble,
                    searchQuery: searchQuery,
                    activeSearchOccurrenceIndex: activeSearchOccurrenceIndex
                )
            )
        }
        SelectableProseMeasuring.applyDynamicForegroundColors(
            to: result,
            range: NSRange(location: 0, length: result.length),
            isLightText: isUserBubble
        )
        return result
    }

    private static func nsAttributed(
        block: MarkdownBlock,
        isUserBubble: Bool,
        searchQuery: String,
        activeSearchOccurrenceIndex: Int?
    ) -> NSAttributedString {
        switch block {
        case .heading(let level, let text):
            return styledRun(
                inline(text, isUserBubble: isUserBubble, searchQuery: searchQuery, activeSearchOccurrenceIndex: activeSearchOccurrenceIndex),
                pointSize: headingPointSize(for: level),
                emphasized: true,
                isUserBubble: isUserBubble,
                spacingBefore: level <= 2 ? 6 : 3,
                spacingAfter: 4,
                indent: 0,
                quote: false
            )
        case .paragraph(let text):
            return styledRun(
                inline(text, isUserBubble: isUserBubble, searchQuery: searchQuery, activeSearchOccurrenceIndex: activeSearchOccurrenceIndex),
                pointSize: 13,
                emphasized: false,
                isUserBubble: isUserBubble,
                spacingBefore: 0,
                spacingAfter: 6,
                indent: 0,
                quote: false
            )
        case .unorderedList(let items):
            return nsList(items, ordered: false, isUserBubble: isUserBubble, searchQuery: searchQuery, activeSearchOccurrenceIndex: activeSearchOccurrenceIndex)
        case .orderedList(let items):
            return nsList(items, ordered: true, isUserBubble: isUserBubble, searchQuery: searchQuery, activeSearchOccurrenceIndex: activeSearchOccurrenceIndex)
        case .blockquote(let inner):
            let innerText = nsAttributed(
                blocks: inner,
                isUserBubble: isUserBubble,
                searchQuery: searchQuery,
                activeSearchOccurrenceIndex: activeSearchOccurrenceIndex
            )
            let mutable = NSMutableAttributedString(attributedString: innerText)
            let range = NSRange(location: 0, length: mutable.length)
            if range.length > 0 {
                mutable.enumerateAttribute(.paragraphStyle, in: range) { value, subrange, _ in
                    let style = ((value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                    style.headIndent = max(style.headIndent, 14)
                    style.firstLineHeadIndent = max(style.firstLineHeadIndent, 14)
                    mutable.addAttribute(.paragraphStyle, value: style, range: subrange)
                }
                let quoteColor: NSColor = isUserBubble ? NSColor.white.withAlphaComponent(0.88) : NSColor.secondaryLabelColor
                mutable.addAttribute(.foregroundColor, value: quoteColor, range: range)
                let bar = NSTextBlock()
                bar.setWidth(3, type: .absoluteValueType, for: .border, edge: .minX)
                bar.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minX)
                bar.setBorderColor(isUserBubble ? NSColor.white.withAlphaComponent(0.55) : NSColor.controlAccentColor.withAlphaComponent(0.55))
                mutable.enumerateAttribute(.paragraphStyle, in: range) { value, subrange, _ in
                    let style = ((value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                    style.textBlocks = [bar]
                    mutable.addAttribute(.paragraphStyle, value: style, range: subrange)
                }
            }
            return mutable
        case .thematicBreak:
            return styledRun(
                AttributedString("────────"),
                pointSize: 13,
                emphasized: false,
                isUserBubble: isUserBubble,
                spacingBefore: 4,
                spacingAfter: 4,
                indent: 0,
                quote: false
            )
        case .codeBlock, .table, .image:
            return NSAttributedString()
        }
    }

    private static func nsList(
        _ items: [MarkdownListItem],
        ordered: Bool,
        isUserBubble: Bool,
        searchQuery: String,
        activeSearchOccurrenceIndex: Int?
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for (index, item) in items.enumerated() {
            if index > 0 { result.append(NSAttributedString(string: "\n")) }
            let marker = ordered ? "\(item.marker)\t" : (item.indentLevel > 0 ? "◦\t" : "•\t")
            let markerWidth = ordered ? ProseColumnMetrics.orderedMarkerWidth : ProseColumnMetrics.unorderedMarkerWidth
            let indent = CGFloat(item.indentLevel) * ProseColumnMetrics.indentStride
            let markerAttr = NSMutableAttributedString(string: marker)
            let body = styledRun(
                inline(item.text, isUserBubble: isUserBubble, searchQuery: searchQuery, activeSearchOccurrenceIndex: activeSearchOccurrenceIndex),
                pointSize: 13,
                emphasized: false,
                isUserBubble: isUserBubble,
                spacingBefore: 0,
                spacingAfter: 3,
                indent: indent + markerWidth + ProseColumnMetrics.markerSpacing,
                quote: false,
                firstLineIndent: indent
            )
            let line = NSMutableAttributedString(attributedString: body)
            let markerColor: NSColor = isUserBubble ? NSColor.white.withAlphaComponent(0.85) : NSColor.secondaryLabelColor
            markerAttr.addAttributes(
                [
                    .font: NSFont.systemFont(ofSize: 13),
                    .foregroundColor: markerColor
                ],
                range: NSRange(location: 0, length: markerAttr.length)
            )
            line.insert(markerAttr, at: 0)
            if let style = (line.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
                style.firstLineHeadIndent = indent
                style.headIndent = indent + markerWidth + ProseColumnMetrics.markerSpacing
                style.tabStops = [NSTextTab(textAlignment: .left, location: indent + markerWidth)]
                line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
            }
            result.append(line)
        }
        return result
    }

    private static func styledRun(
        _ source: AttributedString,
        pointSize: CGFloat,
        emphasized: Bool,
        isUserBubble: Bool,
        spacingBefore: CGFloat,
        spacingAfter: CGFloat,
        indent: CGFloat,
        quote: Bool,
        firstLineIndent: CGFloat? = nil
    ) -> NSAttributedString {
        _ = quote
        let seeded = NSMutableAttributedString(attributedString: NSAttributedString(source))
        let broken = ProseSoftBreak.applying(to: seeded)
        let base = NSMutableAttributedString(attributedString: broken)
        let range = NSRange(location: 0, length: base.length)
        guard range.length > 0 else { return base }
        let weight: NSFont.Weight = emphasized ? .semibold : .regular
        let font = NSFont.systemFont(ofSize: pointSize, weight: weight)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 2
        paragraph.paragraphSpacing = spacingAfter
        paragraph.paragraphSpacingBefore = spacingBefore
        paragraph.headIndent = indent
        paragraph.firstLineHeadIndent = firstLineIndent ?? indent
        let lineBox = ceil(font.ascender - font.descender + max(font.leading, 0))
        paragraph.minimumLineHeight = lineBox
        base.addAttribute(.paragraphStyle, value: paragraph, range: range)
        base.enumerateAttribute(.font, in: range) { value, subrange, _ in
            if value == nil {
                base.addAttribute(.font, value: font, range: subrange)
            } else if emphasized, let existing = value as? NSFont {
                let sized = NSFont.systemFont(ofSize: pointSize, weight: existing.fontDescriptor.symbolicTraits.contains(.bold) ? .bold : .semibold)
                base.addAttribute(.font, value: sized, range: subrange)
            }
        }
        SelectableProseMeasuring.applyDynamicForegroundColors(
            to: base,
            range: range,
            isLightText: isUserBubble
        )
        return base
    }

    private static func headingPointSize(for level: Int) -> CGFloat {
        switch level {
        case 1: return 20
        case 2: return 17
        case 3: return 15
        default: return 14
        }
    }
    #endif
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
                        MarkerAndTextLayout(markerWidth: ProseColumnMetrics.unorderedMarkerWidth) {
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
                        MarkerAndTextLayout(markerWidth: ProseColumnMetrics.orderedMarkerWidth) {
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
                MarkdownColumnLayout(spacing: 4) {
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
                .frame(maxWidth: .infinity, alignment: .leading)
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
    var searchQuery: String = ""
    var activeSearchOccurrenceIndex: Int? = nil
    var occurrenceOffset: Int = 0
    @Environment(\.colorScheme) private var colorScheme

    private var columnCount: Int {
        max(headers.count, rows.map(\.count).max() ?? 0, 1)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            tableGrid(columnWidth: MarkdownTableLayout.maximumColumnWidth)
                .fixedSize(horizontal: true, vertical: true)
            #if os(macOS)
            HorizontalOnlyScrollView {
                tableGrid(columnWidth: MarkdownTableLayout.minimumColumnWidth)
                    .fixedSize(horizontal: true, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            #else
            ScrollView(.horizontal, showsIndicators: true) {
                tableGrid(columnWidth: MarkdownTableLayout.minimumColumnWidth)
                    .fixedSize(horizontal: true, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            #endif
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tableGrid(columnWidth: CGFloat) -> some View {
        let border = isUserBubble ? Color.white.opacity(0.25) : Color.primary.opacity(0.12)
        let headerFill = isUserBubble ? Color.white.opacity(0.14) : Color.primary.opacity(0.06)
        let zebra = isUserBubble ? Color.white.opacity(0.05) : Color.primary.opacity(0.025)
        return Grid(alignment: .top, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(0..<columnCount, id: \.self) { col in
                    cell(
                        col < headers.count ? headers[col] : "",
                        column: col,
                        row: nil,
                        columnWidth: columnWidth,
                        isHeader: true,
                        fill: headerFill
                    )
                }
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                GridRow {
                    Rectangle()
                        .fill(border)
                        .frame(height: 1)
                        .gridCellColumns(columnCount)
                }
                GridRow {
                    ForEach(0..<columnCount, id: \.self) { col in
                        cell(
                            col < row.count ? row[col] : "",
                            column: col,
                            row: rowIdx,
                            columnWidth: columnWidth,
                            isHeader: false,
                            fill: rowIdx.isMultiple(of: 2) ? Color.clear : zebra
                        )
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(border, lineWidth: 1)
        )
    }

    private func cell(
        _ text: String,
        column: Int,
        row: Int?,
        columnWidth: CGFloat,
        isHeader: Bool,
        fill: Color
    ) -> some View {
        let source = ProseSoftBreak.insertingOpportunities(in: text)
        let base = isUserBubble
            ? InlineMarkdown.attributedForUserBubble(source)
            : InlineMarkdown.attributed(source)
        let attributed = base.applyingSearchHighlight(
            query: searchQuery,
            occurrenceOffset: occurrenceOffset + precedingCellMatches(row: row, column: column),
            activeOccurrenceIndex: activeSearchOccurrenceIndex,
            isUserBubble: isUserBubble,
            isDark: colorScheme == .dark
        )
        return Text(attributed)
            .font(isHeader ? .caption.weight(.semibold) : .caption)
            .multilineTextAlignment(textAlignment(for: column))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8)
            .padding(.vertical, isHeader ? 6 : 5)
            .frame(width: columnWidth, alignment: frameAlignment(for: column))
            .background(fill)
    }

    private func precedingCellMatches(row: Int?, column: Int) -> Int {
        var count = 0
        if row == nil {
            for col in 0..<column where col < headers.count {
                count += ConversationSearchHighlight.occurrenceCount(in: headers[col], query: searchQuery)
            }
            return count
        }
        for header in headers {
            count += ConversationSearchHighlight.occurrenceCount(in: header, query: searchQuery)
        }
        guard let row else { return count }
        for rowIndex in 0..<row where rowIndex < rows.count {
            for cellText in rows[rowIndex] {
                count += ConversationSearchHighlight.occurrenceCount(in: cellText, query: searchQuery)
            }
        }
        if row < rows.count {
            for col in 0..<column where col < rows[row].count {
                count += ConversationSearchHighlight.occurrenceCount(in: rows[row][col], query: searchQuery)
            }
        }
        return count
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
/// Read-only TextKit 1 text. Selection stays inside this view.
///
/// `sizeThatFits` only reads a detached measurer. It must not call
/// `ensureLayout` on this view or write a size back into it: that resized the
/// view (`widthTracksTextView` + `isVerticallyResizable`) and re-entered
/// SwiftUI on the main thread. Tracking stays off, and `setFrameSize` copies
/// the real bounds onto the container. A container width of 0 is unlimited in
/// TextKit, so an unsynced container draws one long line and `clipsToBounds`
/// cuts it off mid-sentence.
private struct SelectableProseBlock: NSViewRepresentable {
    let attributed: AttributedString
    let cacheKey: String
    var pointSize: CGFloat
    var emphasized: Bool
    var isLightText: Bool
    var monospaced: Bool = false
    var prebuiltStyled: NSAttributedString? = nil
    var alreadyStyled: Bool = false
    var searchQuery: String = ""
    var activeSearchOccurrenceIndex: Int? = nil
    var occurrenceOffset: Int = 0
    var highlightMessageId: String = ""
    @Environment(\.quoteComposerText) private var quoteComposerText
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: Context) -> SelectableProseNSTextView {
        let container = NSTextContainer(size: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.lineBreakMode = monospaced ? .byCharWrapping : .byWordWrapping
        container.maximumNumberOfLines = 0
        let layoutManager = NSLayoutManager()
        layoutManager.usesFontLeading = true
        layoutManager.allowsNonContiguousLayout = false
        let storage = NSTextStorage()
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(container)
        let textView = SelectableProseNSTextView(frame: .zero, textContainer: container)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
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
        textView.prefersCharacterWrap = monospaced
        textView.quoteSelectionHandler = quoteComposerText
        textView.isLightText = isLightText
        textView.applyDynamicTextColors()
        return textView
    }

    func updateNSView(_ textView: SelectableProseNSTextView, context: Context) {
        textView.prefersCharacterWrap = monospaced
        textView.quoteSelectionHandler = quoteComposerText
        textView.isLightText = isLightText
        let appearance = ProseAppearanceToken(isDark: colorScheme == .dark)
        let renderKey = ProseRenderCacheKey.make(sourceKey: cacheKey, appearance: appearance)
        let appearanceChanged = textView.renderedAppearance != appearance
        textView.renderedAppearance = appearance
        if textView.renderedKey != renderKey {
            textView.renderedKey = renderKey
            textView.textStorage?.setAttributedString(styledText)
            textView.applyDynamicTextColors()
        } else if appearanceChanged {
            textView.applyDynamicTextColors()
        }
        textView.applySearchHighlights(
            query: searchQuery,
            occurrenceOffset: occurrenceOffset,
            activeOccurrenceIndex: activeSearchOccurrenceIndex,
            isUserBubble: isLightText,
            isDark: colorScheme == .dark,
            messageId: highlightMessageId
        )
        textView.applyContainerWidth(textView.bounds.width)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SelectableProseNSTextView, context: Context) -> CGSize? {
        // Side-effect free: do not read or write the live text view.
        _ = nsView
        let styled = styledText
        let minimum = ceil(pointSize + 4)
        let proposed = ProseColumnMetrics.quantizedProposal(proposal.width)
        let wrap = proposed ?? ProseColumnMetrics.unboundedMeasureWidth
        let constrained = SelectableProseMeasuring.measure(
            styled,
            width: wrap,
            minimumHeight: minimum,
            cacheKey: measureCacheKey,
            characterWrap: monospaced
        )
        let natural = SelectableProseMeasuring.measure(
            styled,
            width: ProseColumnMetrics.unboundedMeasureWidth,
            minimumHeight: minimum,
            cacheKey: measureCacheKey,
            characterWrap: monospaced
        )
        let width = ProseColumnMetrics.viewWidth(
            proposed: proposal.width,
            measured: constrained,
            naturalLineCount: natural.lineCount
        )
        return CGSize(width: max(width, 1), height: constrained.height)
    }

    private var measureCacheKey: String {
        let appearance = ProseAppearanceToken(isDark: colorScheme == .dark)
        return ProseRenderCacheKey.make(
            sourceKey: "\(cacheKey)\u{1e}\(pointSize)\u{1e}\(emphasized)\u{1e}\(monospaced)\u{1e}\(isLightText)",
            appearance: appearance
        )
    }

    private var styledText: NSAttributedString {
        if let prebuiltStyled {
            return prebuiltStyled
        }
        if alreadyStyled {
            return NSAttributedString(attributed)
        }
        return SelectableProseMeasuring.styled(
            NSAttributedString(attributed),
            pointSize: pointSize,
            emphasized: emphasized,
            monospaced: monospaced,
            isLightText: isLightText,
            softBreaks: !monospaced
        )
    }
}

private final class SelectableProseNSTextView: NSTextView {
    var renderedKey: String?
    var renderedAppearance: ProseAppearanceToken?
    var prefersCharacterWrap = false
    var isLightText = false
    var quoteSelectionHandler: (@MainActor (String) -> Void)?
    private var isApplyingContainerWidth = false

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    /// SwiftUI owns the frame. Invalidating intrinsic size re-enters `sizeThatFits`.
    override func invalidateIntrinsicContentSize() {}

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        applyContainerWidth(newSize.width)
    }

    override func layout() {
        super.layout()
        applyContainerWidth(bounds.width)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDynamicTextColors()
        needsDisplay = true
    }

    /// Read-only prose must not swallow wheel / trackpad events; the timeline ScrollView owns scrolling.
    /// Forward through the responder chain instead of calling an ancestor `NSScrollView`
    /// directly: a direct call can hit-test back into this text view and stall the main thread.
    override func scrollWheel(with event: NSEvent) {
        _ = ScrollWheelPassthroughPolicy.readOnlyTextShouldForwardWheel(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY
        )
        forwardWheelToTimeline(event)
    }

    private func forwardWheelToTimeline(_ event: NSEvent) {
        if let nextResponder {
            nextResponder.scrollWheel(with: event)
            return
        }
        superview?.scrollWheel(with: event)
    }

    func applySearchHighlights(
        query: String,
        occurrenceOffset: Int,
        activeOccurrenceIndex: Int?,
        isUserBubble: Bool,
        isDark: Bool,
        messageId: String
    ) {
        guard let layoutManager, let storage = textStorage else { return }
        let full = NSRange(location: 0, length: storage.length)
        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: full)
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
        let spans = ConversationSearchHighlight.spans(
            in: storage.string,
            query: query,
            occurrenceOffset: occurrenceOffset,
            activeOccurrenceIndex: activeOccurrenceIndex
        )
        for span in spans where NSMaxRange(span.range) <= storage.length {
            layoutManager.addTemporaryAttribute(
                .backgroundColor,
                value: SearchHighlightStyle.nsBackground(
                    isActive: span.isActive,
                    isUserBubble: isUserBubble,
                    isDark: isDark
                ),
                forCharacterRange: span.range
            )
            if isUserBubble || span.isActive {
                layoutManager.addTemporaryAttribute(
                    .foregroundColor,
                    value: SearchHighlightStyle.nsForeground(isUserBubble: isUserBubble),
                    forCharacterRange: span.range
                )
            }
        }
        needsDisplay = true
        SearchMatchTextRegistry.shared.register(
            textView: self,
            messageId: messageId,
            occurrenceOffset: occurrenceOffset,
            query: query
        )
    }

    func applyDynamicTextColors() {
        let body: NSColor = isLightText ? .white : .labelColor
        textColor = body
        insertionPointColor = body
        linkTextAttributes = [
            .foregroundColor: isLightText ? NSColor.white : NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        guard let storage = textStorage, storage.length > 0 else { return }
        let restyled = NSMutableAttributedString(attributedString: storage)
        SelectableProseMeasuring.applyDynamicForegroundColors(
            to: restyled,
            range: NSRange(location: 0, length: restyled.length),
            isLightText: isLightText
        )
        if !storage.isEqual(to: restyled) {
            let selected = selectedRange()
            storage.setAttributedString(restyled)
            let utf16Count = storage.length
            if selected.location != NSNotFound, NSMaxRange(selected) <= utf16Count {
                setSelectedRange(selected)
            }
        }
    }

    override func copy(_ sender: Any?) {
        let range = selectedRange()
        let utf16Count = (string as NSString).length
        guard range.location != NSNotFound, range.length > 0, NSMaxRange(range) <= utf16Count else {
            super.copy(sender)
            return
        }
        let raw = (string as NSString).substring(with: range)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ProseSoftBreak.stripping(raw), forType: .string)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        let range = selectedRange()
        guard range.length > 0, quoteSelectionHandler != nil else { return menu }
        let item = NSMenuItem(
            title: "引用选中",
            action: #selector(quoteCurrentSelection(_:)),
            keyEquivalent: ""
        )
        item.target = self
        menu.insertItem(item, at: 0)
        menu.insertItem(.separator(), at: 1)
        return menu
    }

    @objc private func quoteCurrentSelection(_ sender: Any?) {
        let range = selectedRange()
        let utf16Count = (string as NSString).length
        guard range.location != NSNotFound, range.length > 0, NSMaxRange(range) <= utf16Count else { return }
        let raw = (string as NSString).substring(with: range)
        let stripped = ProseSoftBreak.stripping(raw)
        guard !stripped.isEmpty else { return }
        quoteSelectionHandler?(stripped)
    }

    func applyContainerWidth(_ raw: CGFloat) {
        guard !isApplyingContainerWidth, let container = textContainer else { return }
        guard let width = ProseColumnMetrics.quantizedProposal(raw) else { return }
        let mode: NSLineBreakMode = prefersCharacterWrap ? .byCharWrapping : .byWordWrapping
        guard abs(container.size.width - width) > 0.5
                || container.lineFragmentPadding != 0
                || container.widthTracksTextView
                || container.lineBreakMode != mode else { return }
        isApplyingContainerWidth = true
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.maximumNumberOfLines = 0
        container.lineBreakMode = mode
        textContainerInset = .zero
        container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        isApplyingContainerWidth = false
    }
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
    @Environment(\.colorScheme) private var colorScheme

    nonisolated static func == (lhs: ProseText, rhs: ProseText) -> Bool {
        lhs.source == rhs.source
            && lhs.showsCaret == rhs.showsCaret
            && lhs.isAnimatingCaret == rhs.isAnimatingCaret
            && lhs.searchQuery == rhs.searchQuery
            && lhs.activeSearchOccurrenceIndex == rhs.activeSearchOccurrenceIndex
            && lhs.occurrenceOffset == rhs.occurrenceOffset
            && lhs.isUserBubble == rhs.isUserBubble
            && lhs.font == rhs.font
            && lhs.fontWeight == rhs.fontWeight
            && lhs.pointSize == rhs.pointSize
            && lhs.emphasized == rhs.emphasized
    }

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
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            #if os(macOS)
            SelectableProseBlock(
                attributed: unhighlightedAttributed,
                cacheKey: "\(source)\u{1e}\(isUserBubble)",
                pointSize: pointSize,
                emphasized: emphasized || fontWeight == .semibold || fontWeight == .bold,
                isLightText: isUserBubble,
                searchQuery: searchQuery,
                activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                occurrenceOffset: occurrenceOffset
            )
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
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

    private var unhighlightedAttributed: AttributedString {
        isUserBubble
            ? InlineMarkdown.attributedForUserBubble(source)
            : InlineMarkdown.attributed(source)
    }

    private var renderedAttributed: AttributedString {
        unhighlightedAttributed.applyingSearchHighlight(
            query: searchQuery,
            occurrenceOffset: occurrenceOffset,
            activeOccurrenceIndex: activeSearchOccurrenceIndex,
            isUserBubble: isUserBubble,
            isDark: colorScheme == .dark
        )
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
    var messageId: String = ""

    @State private var didCopy = false
    @Environment(\.colorScheme) private var colorScheme

    nonisolated static func == (lhs: CodeBlockText, rhs: CodeBlockText) -> Bool {
        lhs.language == rhs.language
            && lhs.code == rhs.code
            && lhs.searchQuery == rhs.searchQuery
            && lhs.activeSearchOccurrenceIndex == rhs.activeSearchOccurrenceIndex
            && lhs.occurrenceOffset == rhs.occurrenceOffset
            && lhs.isUserBubble == rhs.isUserBubble
            && lhs.messageId == rhs.messageId
    }

    private var languageLabel: String {
        let trimmed = language?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "code" : trimmed
    }

    private var renderedCode: AttributedString {
        AttributedString(code).applyingSearchHighlight(
            query: searchQuery,
            occurrenceOffset: occurrenceOffset,
            activeOccurrenceIndex: activeSearchOccurrenceIndex,
            isUserBubble: isUserBubble,
            isDark: colorScheme == .dark
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(languageLabel)
                    .font(.caption2.monospaced())
                    .foregroundStyle(isUserBubble ? Color.white.opacity(0.75) : Color.secondary)
                Spacer(minLength: 8)
                Button {
                    SystemPasteboardCopy.copy(code)
                    didCopy = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(1500))
                        didCopy = false
                    }
                } label: {
                    Label(didCopy ? "已复制 ✓" : "复制", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.plain)
                .foregroundStyle(isUserBubble ? Color.white.opacity(0.85) : Color.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.top, 5)
            .padding(.bottom, 2)
            #if os(macOS)
            SelectableProseBlock(
                attributed: AttributedString(code),
                cacheKey: "code:\(code)",
                pointSize: 12,
                emphasized: false,
                isLightText: isUserBubble,
                monospaced: true,
                searchQuery: searchQuery,
                activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                occurrenceOffset: occurrenceOffset,
                highlightMessageId: messageId
            )
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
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
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(renderedCode)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            #endif
        }
        .background(
            isUserBubble ? Color.black.opacity(0.18) : Color.primary.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    isUserBubble ? Color.white.opacity(0.22) : Color.primary.opacity(0.14),
                    lineWidth: 0.75
                )
        )
    }
}

#if os(macOS)
/// Horizontal-only AppKit scroller. Vertical wheel / trackpad gestures go to `nextResponder`
/// so a nested table cannot freeze the conversation timeline.
private struct HorizontalOnlyScrollView<Content: View>: NSViewRepresentable {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> HorizontalPassthroughScrollView {
        let scrollView = HorizontalPassthroughScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.verticalScrollElasticity = .none
        scrollView.usesPredominantAxisScrolling = true
        scrollView.scrollerStyle = .overlay
        let hosting = NSHostingView(rootView: content)
        scrollView.documentView = hosting
        context.coordinator.hosting = hosting
        scrollView.layoutDocument()
        return scrollView
    }

    func updateNSView(_ scrollView: HorizontalPassthroughScrollView, context: Context) {
        context.coordinator.hosting?.rootView = content
        scrollView.layoutDocument()
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: HorizontalPassthroughScrollView,
        context: Context
    ) -> CGSize? {
        nsView.layoutDocument()
        let fitting = context.coordinator.hosting?.fittingSize ?? .zero
        let width = proposal.width ?? fitting.width
        return CGSize(width: max(width, 1), height: max(fitting.height, 1))
    }

    final class Coordinator {
        var hosting: NSHostingView<Content>?
    }
}

private final class HorizontalPassthroughScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        if ScrollWheelPassthroughPolicy.shouldForwardToParent(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY
        ) {
            if let nextResponder {
                nextResponder.scrollWheel(with: event)
            } else {
                superview?.scrollWheel(with: event)
            }
            return
        }
        super.scrollWheel(with: event)
    }

    override func layout() {
        super.layout()
        layoutDocument()
    }

    func layoutDocument() {
        guard let hosting = documentView else { return }
        let fitting = hosting.fittingSize
        let height = max(fitting.height, 1)
        let width = max(fitting.width, contentSize.width, 1)
        let size = NSSize(width: width, height: height)
        if hosting.frame.size != size {
            hosting.frame = NSRect(origin: .zero, size: size)
        }
    }
}
#endif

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

#if os(iOS)
/// Dedicated partial-selection sheet. The main timeline stays on lightweight `Text`
/// selection; this sheet hosts a selectable `UITextView` with Share and quote actions.
private struct MessageTextSelectionSheet: View {
    let text: String
    let onQuoteSelection: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedText = ""
    @State private var sharePayload: SharePayload?
    @State private var showEmptySelectionAlert = false

    var body: some View {
        NavigationStack {
            SelectableMessageTextView(text: text, selectedText: $selectedText)
                .padding(.horizontal, 12)
                .navigationTitle("选择文本")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button("引用选中") {
                            quoteSelection()
                        }
                        Button("分享") {
                            shareCurrentText()
                        }
                    }
                }
                .alert("未选中文本", isPresented: $showEmptySelectionAlert) {
                    Button("好", role: .cancel) {}
                } message: {
                    Text("请先选择要引用的文本。")
                }
                .sheet(item: $sharePayload) { payload in
                    ActivityShareSheet(items: [payload.text])
                }
        }
    }

    private func quoteSelection() {
        let trimmed = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showEmptySelectionAlert = true
            return
        }
        onQuoteSelection(MarkdownQuoteFormatter.strippingSoftBreaks(selectedText))
        dismiss()
    }

    private func shareCurrentText() {
        let chosen = selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? text
            : MarkdownQuoteFormatter.strippingSoftBreaks(selectedText)
        sharePayload = SharePayload(text: chosen)
    }
}

private struct SharePayload: Identifiable {
    let id = UUID()
    let text: String
}

private struct SelectableMessageTextView: UIViewRepresentable {
    let text: String
    @Binding var selectedText: String

    func makeCoordinator() -> Coordinator {
        Coordinator(selectedText: $selectedText)
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.delegate = context.coordinator
        view.text = text
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
        context.coordinator.selectedText = $selectedText
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var selectedText: Binding<String>

        init(selectedText: Binding<String>) {
            self.selectedText = selectedText
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            let range = textView.selectedRange
            guard range.length > 0, let text = textView.text else {
                selectedText.wrappedValue = ""
                return
            }
            let ns = text as NSString
            guard NSMaxRange(range) <= ns.length else {
                selectedText.wrappedValue = ""
                return
            }
            selectedText.wrappedValue = ns.substring(with: range)
        }
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif
