import SwiftUI
import MulticaCore

/// Step 1 cross-platform placeholder for the collapsible execution progress pill.
///
/// TODO: Step 3 - Polish shimmer/spinner animation, ANSI color stripping,
/// and macOS Inspector handoff on tap.
public struct LiveRunPillView: View {
    public let runId: String
    public let currentStep: String
    public let elapsedSeconds: Int
    public let logs: [String]
    public let isCompleted: Bool
    public var onInspect: (() -> Void)?

    @State private var isExpanded = false

    public init(
        runId: String,
        currentStep: String,
        elapsedSeconds: Int,
        logs: [String],
        isCompleted: Bool,
        onInspect: (() -> Void)? = nil
    ) {
        self.runId = runId
        self.currentStep = currentStep
        self.elapsedSeconds = elapsedSeconds
        self.logs = logs
        self.isCompleted = isCompleted
        self.onInspect = onInspect
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    if isCompleted {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Text(currentStep)
                        .font(.callout)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .foregroundStyle(.primary)

                    Spacer()

                    Text(RelativeTimeFormatter.elapsedString(seconds: elapsedSeconds))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)

                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Run \(runId)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let onInspect {
                            Button("Inspect", action: onInspect)
                                .font(.caption2)
                                .buttonStyle(.borderless)
                        }
                    }

                    if logs.isEmpty {
                        Text("No logs captured yet.")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(10)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
    }
}
