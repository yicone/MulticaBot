import SwiftUI
import MulticaCore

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
        activeSearchOccurrenceIndex: Int? = nil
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
    }

    public var body: some View {
        switch role {
        case .user(let text, let attachmentCount):
            UserPromptBubble(
                text: text,
                attachmentCount: attachmentCount,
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
    let createdAt: Date
    let searchQuery: String
    let activeSearchOccurrenceIndex: Int?

    private var renderedText: AttributedString {
        let base = InlineMarkdown.attributedForUserBubble(text)
        guard !searchQuery.isEmpty else { return base }
        return InlineMarkdown.applySearchHighlight(
            to: base,
            query: searchQuery,
            activeOccurrenceIndex: activeSearchOccurrenceIndex,
            occurrenceOffset: 0,
            isUserBubble: true
        ).attributed
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            Spacer(minLength: 48)

            VStack(alignment: .trailing, spacing: 3) {
                VStack(alignment: .leading, spacing: 6) {
                    if !text.isEmpty {
                        Text(renderedText)
                            .font(.body)
                            .tint(.white)
                            .textSelection(.enabled)
                    }

                    if attachmentCount > 0 {
                        Label("\(attachmentCount) 个附件", systemImage: "paperclip")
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

/// Renders prose with inline Markdown and fenced code blocks as monospaced boxes.
private struct MarkdownMessageBody: View, Equatable {
    let markdown: String
    let isStreaming: Bool
    let isAnimatingCaret: Bool
    let searchQuery: String
    let activeSearchOccurrenceIndex: Int?

    var body: some View {
        let segments = isStreaming
            ? MessageRenderCache.parseMarkdownSegments(markdown)
            : MessageRenderCache.shared.markdownSegments(for: markdown)
        let segmentOffsets = computeOccurrenceOffsets(for: segments)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                let isLast = index == segments.count - 1
                let offset = segmentOffsets[index]
                switch segment {
                case .prose(let text):
                    ProseText(
                        source: text,
                        showsCaret: isStreaming && isLast,
                        isAnimatingCaret: isAnimatingCaret,
                        searchQuery: searchQuery,
                        activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                        occurrenceOffset: offset
                    )
                case .code(let code):
                    CodeBlockText(
                        code: code,
                        searchQuery: searchQuery,
                        activeSearchOccurrenceIndex: activeSearchOccurrenceIndex,
                        occurrenceOffset: offset
                    )
                }
            }

            if isStreaming, case .code = segments.last {
                ProseText(
                    source: "",
                    showsCaret: true,
                    isAnimatingCaret: isAnimatingCaret,
                    searchQuery: "",
                    activeSearchOccurrenceIndex: nil,
                    occurrenceOffset: 0
                )
            }
        }
    }

    private func computeOccurrenceOffsets(for segments: [CachedMarkdownSegment]) -> [Int] {
        guard !searchQuery.isEmpty else {
            return Array(repeating: 0, count: segments.count)
        }
        var offsets: [Int] = []
        offsets.reserveCapacity(segments.count)
        var running = 0
        for segment in segments {
            offsets.append(running)
            switch segment {
            case .prose(let prose):
                let base = isStreaming
                    ? InlineMarkdown.attributedUncached(prose)
                    : InlineMarkdown.attributed(prose)
                running += InlineMarkdown.applySearchHighlight(
                    to: base,
                    query: searchQuery,
                    activeOccurrenceIndex: nil,
                    occurrenceOffset: running
                ).matchCount
            case .code(let code):
                running += ConversationSearchEngine.matchRanges(of: searchQuery, in: code).count
            }
        }
        return offsets
    }
}

private struct ProseText: View, Equatable {
    let source: String
    let showsCaret: Bool
    let isAnimatingCaret: Bool
    let searchQuery: String
    let activeSearchOccurrenceIndex: Int?
    let occurrenceOffset: Int

    var body: some View {
        if showsCaret {
            TimelineView(.animation(minimumInterval: 0.5, paused: !isAnimatingCaret)) { context in
                let isVisible = !isAnimatingCaret || Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
                Text(attributed(caretVisible: isVisible))
                    .font(.body)
                    .textSelection(.enabled)
            }
        } else {
            Text(renderedAttributed)
                .font(.body)
                .textSelection(.enabled)
        }
    }

    private var renderedAttributed: AttributedString {
        let base = InlineMarkdown.attributed(source)
        guard !searchQuery.isEmpty else { return base }
        return InlineMarkdown.applySearchHighlight(
            to: base,
            query: searchQuery,
            activeOccurrenceIndex: activeSearchOccurrenceIndex,
            occurrenceOffset: occurrenceOffset
        ).attributed
    }

    private func attributed(caretVisible: Bool) -> AttributedString {
        var result = InlineMarkdown.attributedUncached(source)
        if !searchQuery.isEmpty {
            result = InlineMarkdown.applySearchHighlight(
                to: result,
                query: searchQuery,
                activeOccurrenceIndex: activeSearchOccurrenceIndex,
                occurrenceOffset: occurrenceOffset
            ).attributed
        }
        var caret = AttributedString(" ▍")
        caret.foregroundColor = Color.accentColor.opacity(caretVisible ? 1 : 0)
        result.append(caret)
        return result
    }
}

private struct CodeBlockText: View, Equatable {
    let code: String
    let searchQuery: String
    let activeSearchOccurrenceIndex: Int?
    let occurrenceOffset: Int

    private var renderedCode: AttributedString {
        let base = AttributedString(code)
        guard !searchQuery.isEmpty else { return base }
        return InlineMarkdown.applySearchHighlight(
            to: base,
            query: searchQuery,
            activeOccurrenceIndex: activeSearchOccurrenceIndex,
            occurrenceOffset: occurrenceOffset
        ).attributed
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Text(renderedCode)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
        }
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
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
