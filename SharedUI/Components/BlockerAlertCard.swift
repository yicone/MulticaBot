import SwiftUI
import MulticaCore

/// Step 1 cross-platform placeholder for human-in-the-loop blocker decision cards.
///
/// TODO: Step 3 - Add custom free-text response fallback and confirmation feedback.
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

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Input Needed · \(issueId)", systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.orange)

            Text(prompt)
                .font(.callout)
                .foregroundStyle(.primary)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(options, id: \.self) { option in
                    let isSelected = selectedOption == option
                    Button {
                        onSelectOption(option)
                    } label: {
                        HStack {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isSelected ? .green : .secondary)
                            Text(option)
                                .font(.callout)
                                .foregroundStyle(.primary)
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            (isSelected ? Color.green.opacity(0.14) : Color.primary.opacity(0.05)),
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }
}
