import SwiftUI
import MulticaCore

/// One `@` completion entry offered by `OmniComposerView`.
public struct MentionSuggestion: Identifiable, Hashable, Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case agent
        case skill

        var sectionTitle: String {
            switch self {
            case .agent: return "Agents"
            case .skill: return "Skills"
            }
        }
    }

    public let id: String
    public let kind: Kind
    /// Text inserted after `@`; never contains whitespace.
    public let handle: String
    public let title: String
    public let subtitle: String
    public let symbol: String
    public let avatarUrl: String?
    public let avatarEmoji: String?

    public init(
        id: String,
        kind: Kind,
        handle: String,
        title: String,
        subtitle: String,
        symbol: String,
        avatarUrl: String? = nil,
        avatarEmoji: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.handle = handle
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.avatarUrl = avatarUrl
        self.avatarEmoji = avatarEmoji
    }

    /// Uses the same space-stripped handle as `ChatStore.requestChanges`.
    public static func agent(_ agent: AgentContact) -> MentionSuggestion {
        MentionSuggestion(
            id: "agent:\(agent.id)",
            kind: .agent,
            handle: agent.name.replacingOccurrences(of: " ", with: ""),
            title: agent.name,
            subtitle: "\(agent.role) · \(agent.status.localizedLabel)",
            symbol: agent.avatarSymbol,
            avatarUrl: agent.avatarUrl,
            avatarEmoji: agent.avatarEmoji
        )
    }

    /// Placeholder skill catalog: MulticaCore has no Skill model or endpoint yet.
    public static let placeholderSkills: [MentionSuggestion] = [
        MentionSuggestion(id: "skill:code-review", kind: .skill, handle: "code-review", title: "Code Review", subtitle: "审查当前变更", symbol: "checklist"),
        MentionSuggestion(id: "skill:run-tests", kind: .skill, handle: "run-tests", title: "Run Tests", subtitle: "运行测试套件", symbol: "testtube.2"),
        MentionSuggestion(id: "skill:deploy-preview", kind: .skill, handle: "deploy-preview", title: "Deploy Preview", subtitle: "部署预览环境", symbol: "paperplane"),
        MentionSuggestion(id: "skill:write-docs", kind: .skill, handle: "write-docs", title: "Write Docs", subtitle: "生成变更文档", symbol: "doc.richtext"),
    ]
}

/// Mention detection works on the token at the end of the draft, not at the caret:
/// SwiftUI text inputs do not expose the selection on iOS 17 / macOS 14.
enum MentionQuery {
    /// The `@token` being typed at the end of `text`, without the `@`. Nil when none is active.
    static func activeToken(in text: String) -> String? {
        guard let atIndex = text.lastIndex(of: "@") else { return nil }
        let token = text[text.index(after: atIndex)...]
        guard !token.contains(where: \.isWhitespace) else { return nil }

        if atIndex != text.startIndex {
            let previous = text[text.index(before: atIndex)]
            // "user@example.com" is not a mention; "请@Lead" is.
            if previous.isASCII && (previous.isLetter || previous.isNumber) {
                return nil
            }
        }
        return String(token)
    }

    static func matches(_ candidates: [MentionSuggestion], token: String, limit: Int = 6) -> [MentionSuggestion] {
        let needle = token.lowercased()
        let filtered = candidates.filter { candidate in
            needle.isEmpty
                || candidate.handle.lowercased().contains(needle)
                || candidate.title.lowercased().contains(needle)
        }
        let agents = filtered.filter { $0.kind == .agent }
        let skills = filtered.filter { $0.kind == .skill }
        return Array((agents + skills).prefix(limit))
    }

    static func completing(_ text: String, with suggestion: MentionSuggestion) -> String {
        guard let atIndex = text.lastIndex(of: "@") else { return text }
        return String(text[..<atIndex]) + "@\(suggestion.handle) "
    }
}

/// Floating completion list shown above the composer while an `@token` is active.
struct MentionSuggestionList: View {
    let suggestions: [MentionSuggestion]
    let highlightedId: MentionSuggestion.ID?
    let onSelect: (MentionSuggestion) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(MentionSuggestion.Kind.allCases, id: \.self) { kind in
                let rows = suggestions.filter { $0.kind == kind }
                if !rows.isEmpty {
                    Text(kind.sectionTitle)
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.top, 4)

                    ForEach(rows) { suggestion in
                        MentionSuggestionRow(
                            suggestion: suggestion,
                            isHighlighted: suggestion.id == highlightedId
                        ) {
                            onSelect(suggestion)
                        }
                    }
                }
            }
        }
        .padding(6)
        .frame(width: 280, alignment: .leading)
        #if os(iOS)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
        #else
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        #endif
    }
}

private struct MentionSuggestionRow: View {
    let suggestion: MentionSuggestion
    let isHighlighted: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                AgentAvatarView(
                    symbol: suggestion.symbol,
                    size: 24,
                    tint: suggestion.kind == .agent ? .accentColor : .purple,
                    avatarUrl: suggestion.avatarUrl,
                    avatarEmoji: suggestion.avatarEmoji
                )

                VStack(alignment: .leading, spacing: 0) {
                    Text("@\(suggestion.handle)")
                        .font(.callout)
                        .fontWeight(.medium)
                    Text(suggestion.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
            .background(
                Color.accentColor.opacity(isHighlighted ? 0.18 : 0),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}

#Preview("MentionSuggestionList") {
    let suggestions = MockMulticaService.sampleAgents.prefix(3).map(MentionSuggestion.agent)
        + MentionSuggestion.placeholderSkills.prefix(2)
    MentionSuggestionList(
        suggestions: suggestions,
        highlightedId: suggestions.first?.id,
        onSelect: { _ in }
    )
    .padding(24)
}
