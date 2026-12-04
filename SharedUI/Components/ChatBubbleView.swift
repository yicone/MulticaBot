import SwiftUI
import MulticaCore

/// Step 1 cross-platform placeholder view for user prompt and agent text bubbles.
///
/// TODO: Step 3 - Add full Markdown code-block rendering, attachment thumbnails,
/// copy actions, and avatar badges.
public struct ChatBubbleView: View {
    public enum Role: Sendable, Equatable {
        case user(text: String, attachmentCount: Int)
        case agent(senderName: String?, markdown: String, isStreaming: Bool)
    }

    public let role: Role
    public let createdAt: Date

    public init(role: Role, createdAt: Date = Date()) {
        self.role = role
        self.createdAt = createdAt
    }

    public var body: some View {
        switch role {
        case .user(let text, let attachmentCount):
            HStack {
                Spacer(minLength: 40)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(text)
                        .font(.body)
                        .foregroundStyle(.white)
                        .textSelection(.enabled)

                    if attachmentCount > 0 {
                        Label("\(attachmentCount) attachment(s)", systemImage: "paperclip")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 14))
            }

        case .agent(let senderName, let markdown, let isStreaming):
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(senderName ?? "Agent")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(.secondary)

                        if isStreaming {
                            ProgressView()
                                .controlSize(.mini)
                        }

                        Spacer()

                        Text(RelativeTimeFormatter.string(from: createdAt))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }

                    Text(markdown)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))

                Spacer(minLength: 40)
            }
        }
    }
}
