import SwiftUI
import MulticaCore

/// User prompt and agent reply bubbles (SPEC.md §2.2).
public struct ChatBubbleView: View {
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

    public init(
        role: Role,
        createdAt: Date = Date(),
        avatarSymbol: String = "sparkles",
        avatarUrl: String? = nil,
        avatarEmoji: String? = nil,
        agent: AgentContact? = nil,
        signalTags: [MessageSignalCategory] = [],
        requiresDecision: Bool = false
    ) {
        self.role = role
        self.createdAt = createdAt
        self.avatarSymbol = avatarSymbol
        self.avatarUrl = avatarUrl ?? agent?.avatarUrl
        self.avatarEmoji = avatarEmoji ?? agent?.avatarEmoji
        self.agent = agent
        self.signalTags = signalTags
        self.requiresDecision = requiresDecision
    }

    public var body: some View {
        switch role {
        case .user(let text, let attachmentCount):
            UserPromptBubble(text: text, attachmentCount: attachmentCount, createdAt: createdAt)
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
                requiresDecision: requiresDecision
            )
        }
    }
}

// MARK: - User

private struct UserPromptBubble: View {
    let text: String
    let attachmentCount: Int
    let createdAt: Date

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            Spacer(minLength: 48)

            VStack(alignment: .trailing, spacing: 3) {
                VStack(alignment: .leading, spacing: 6) {
                    if !text.isEmpty {
                        Text(InlineMarkdown.attributedForUserBubble(text))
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
                    isAnimatingCaret: shouldAnimate
                )
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(
                            isStreaming
                                ? Color.accentColor.opacity(0.45)
                                : (requiresDecision ? (visibleSignalTags.first?.tint ?? .orange).opacity(0.35) : Color.clear),
                            lineWidth: 1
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
private struct MarkdownMessageBody: View {
    let markdown: String
    let isStreaming: Bool
    let isAnimatingCaret: Bool

    var body: some View {
        let segments = MarkdownSegment.parse(markdown)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                let isLast = index == segments.count - 1
                switch segment {
                case .prose(let text):
                    ProseText(source: text, showsCaret: isStreaming && isLast, isAnimatingCaret: isAnimatingCaret)
                case .code(let code):
                    CodeBlockText(code: code)
                }
            }

            if isStreaming, case .code = segments.last {
                ProseText(source: "", showsCaret: true, isAnimatingCaret: isAnimatingCaret)
            }
        }
    }
}

private struct ProseText: View {
    let source: String
    let showsCaret: Bool
    let isAnimatingCaret: Bool

    var body: some View {
        if showsCaret {
            TimelineView(.animation(minimumInterval: 0.5, paused: !isAnimatingCaret)) { context in
                let isVisible = !isAnimatingCaret || Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
                Text(attributed(caretVisible: isVisible))
                    .font(.body)
                    .textSelection(.enabled)
            }
        } else {
            Text(InlineMarkdown.attributed(source))
                .font(.body)
                .textSelection(.enabled)
        }
    }

    private func attributed(caretVisible: Bool) -> AttributedString {
        var result = InlineMarkdown.attributed(source)
        var caret = AttributedString(" ▍")
        caret.foregroundColor = Color.accentColor.opacity(caretVisible ? 1 : 0)
        result.append(caret)
        return result
    }
}

private struct CodeBlockText: View {
    let code: String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Text(code)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
        }
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}

enum MarkdownSegment: Equatable {
    case prose(String)
    case code(String)

    /// Splits on ``` fences. An unterminated fence (mid-stream) is still treated as code.
    static func parse(_ markdown: String) -> [MarkdownSegment] {
        let parts = markdown.components(separatedBy: "```")
        var segments: [MarkdownSegment] = []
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
