import SwiftUI
import MulticaCore

/// Human-in-the-loop blocker prompt with quick option buttons.
///
/// Options lock once one is selected because the answer has already been sent to the agent.
public struct BlockerAlertCard: View {
    public let issueId: String
    public let prompt: String
    public let options: [String]
    public let selectedOption: String?
    public var onSelectOption: (String) -> Void

    public init(
        issueId: String,
        prompt: String,
        options: [String],
        selectedOption: String?,
        onSelectOption: @escaping (String) -> Void = { _ in }
    ) {
        self.issueId = issueId
        self.prompt = prompt
        self.options = options
        self.selectedOption = selectedOption
        self.onSelectOption = onSelectOption
    }

    private var isAnswered: Bool {
        selectedOption != nil
    }

    private var tint: Color {
        isAnswered ? .green : .orange
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(
                isAnswered ? "已回复 · \(issueId)" : "需要你的决定 · \(issueId)",
                systemImage: isAnswered ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
            .font(.caption)
            .fontWeight(.semibold)
            .foregroundStyle(tint)

            Text(InlineMarkdown.attributed(prompt))
                .font(.callout)
                .textSelection(.enabled)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(options, id: \.self) { option in
                    BlockerOptionButton(
                        title: option,
                        isSelected: selectedOption == option,
                        isLocked: isAnswered
                    ) {
                        onSelectOption(option)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(tint.opacity(0.35), lineWidth: 1)
        )
        .animation(.snappy(duration: 0.25), value: selectedOption)
    }
}

private struct BlockerOptionButton: View {
    let title: String
    let isSelected: Bool
    let isLocked: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.green : Color.secondary)
                Text(title)
                    .font(.callout)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                isSelected ? Color.green.opacity(0.16) : Color.primary.opacity(0.05),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.green.opacity(isSelected ? 0.5 : 0), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(isLocked)
        .opacity(isLocked && !isSelected ? 0.45 : 1)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

#Preview("BlockerAlertCard") {
    let prompt = "Migration 019 drops legacy index `idx_tokens_v1`. Should I run it with `CONCURRENTLY` to avoid write locks?"
    let options = ["Use CONCURRENTLY (Recommended)", "Run standard DROP INDEX", "Skip index drop for now"]
    VStack(spacing: 12) {
        BlockerAlertCard(issueId: "ISS-1045", prompt: prompt, options: options, selectedOption: nil)
        BlockerAlertCard(issueId: "ISS-1045", prompt: prompt, options: options, selectedOption: options[0])
    }
    .padding()
    .frame(width: 420)
}
