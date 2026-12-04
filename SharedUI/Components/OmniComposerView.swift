import SwiftUI

/// Step 1 cross-platform composer placeholder that stays interactive while agents run
/// (supporting real-time steering per SPEC.md §4.2).
///
/// TODO: Step 3 - Add `@Agent` / `@Skill` autocomplete popover, image attachments,
/// voice dictation trigger, and `⌘+Enter` keyboard shortcut on macOS.
public struct OmniComposerView: View {
    @Binding public var text: String
    public let isAgentRunning: Bool
    public var onSend: () -> Void

    public init(
        text: Binding<String>,
        isAgentRunning: Bool = false,
        onSend: @escaping () -> Void
    ) {
        self._text = text
        self.isAgentRunning = isAgentRunning
        self.onSend = onSend
    }

    private var placeholder: String {
        isAgentRunning
            ? "Agent is running — send a message to steer..."
            : "Message agent or type @ to mention..."
    }

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField(placeholder, text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...5)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))

            Button(action: onSend) {
                Image(systemName: isAgentRunning ? "arrow.up.circle.fill" : "paperplane.fill")
                    .font(.title3)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canSend)
            .accessibilityLabel("Send message")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
