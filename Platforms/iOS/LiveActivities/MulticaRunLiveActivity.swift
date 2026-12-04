#if os(iOS)
import ActivityKit
import SwiftUI
import WidgetKit

/// Lock Screen banner and Dynamic Island presentations of a Multica run (SPEC.md §5.1).
/// Registered by the Widget Extension's bundle; the app only starts and updates activities.
struct MulticaRunLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MulticaRunAttributes.self) { context in
            MulticaRunLockScreenView(attributes: context.attributes, state: context.state)
                .activityBackgroundTint(context.state.phase.backgroundTint)
                .activitySystemActionForegroundColor(.primary)
                .widgetURL(context.attributes.deepLink(for: context.state))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label {
                        Text(context.attributes.agentName)
                            .lineLimit(1)
                    } icon: {
                        Image(systemName: context.attributes.agentSymbol)
                    }
                    .font(.caption)
                    .foregroundStyle(context.state.phase.tint)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    MulticaRunElapsedText(state: context.state)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 64, alignment: .trailing)
                }

                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.taskTitle)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    MulticaRunStepLine(state: context.state)
                }
            } compactLeading: {
                Image(systemName: context.attributes.agentSymbol)
                    .foregroundStyle(context.state.phase.tint)
            } compactTrailing: {
                MulticaRunCompactStatus(state: context.state)
            } minimal: {
                Image(systemName: context.state.phase.symbol)
                    .foregroundStyle(context.state.phase.tint)
            }
            .keylineTint(context.state.phase.tint)
            .widgetURL(context.attributes.deepLink(for: context.state))
        }
    }
}

// MARK: - Lock Screen

struct MulticaRunLockScreenView: View {
    let attributes: MulticaRunAttributes
    let state: MulticaRunAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: attributes.agentSymbol)
                    .font(.subheadline)
                    .foregroundStyle(state.phase.tint)
                    .frame(width: 28, height: 28)
                    .background(state.phase.tint.opacity(0.18), in: Circle())

                VStack(alignment: .leading, spacing: 1) {
                    Text(attributes.taskTitle)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    Text(attributes.agentName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 1) {
                    Text(state.phase.label)
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .foregroundStyle(state.phase.tint)
                    MulticaRunElapsedText(state: state)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 72, alignment: .trailing)
                }
            }

            MulticaRunStepLine(state: state)
        }
        .padding(14)
    }
}

// MARK: - Pieces

/// The current command while running, a call to action once a review is waiting.
struct MulticaRunStepLine: View {
    let state: MulticaRunAttributes.ContentState

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: state.phase.symbol)
                .foregroundStyle(state.phase.tint)

            switch state.phase {
            case .running:
                Text(state.currentStep)
                    .font(.caption.monospaced())
                    .lineLimit(1)
            case .waitingReview:
                Text(state.issueId.map { "\($0) 等待审批，轻点查看 Diff" } ?? "等待审批")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(state.phase.tint)
                    .lineLimit(1)
            case .completed:
                Text(state.currentStep)
                    .font(.caption)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
    }
}

/// Ticks while the run is running, then shows the final elapsed time.
struct MulticaRunElapsedText: View {
    let state: MulticaRunAttributes.ContentState

    var body: some View {
        Group {
            if state.phase == .running {
                Text(timerInterval: state.startedAt...Date.distantFuture, countsDown: false)
            } else {
                Text(Self.formatted(seconds: state.elapsedSeconds))
            }
        }
        .monospacedDigit()
        .multilineTextAlignment(.trailing)
    }

    static func formatted(seconds: Int) -> String {
        let clamped = max(0, seconds)
        return clamped < 3600
            ? String(format: "%d:%02d", clamped / 60, clamped % 60)
            : String(format: "%d:%02d:%02d", clamped / 3600, (clamped % 3600) / 60, clamped % 60)
    }
}

/// Dynamic Island compact trailing: a spinner-like timer while running, a status glyph after.
struct MulticaRunCompactStatus: View {
    let state: MulticaRunAttributes.ContentState

    var body: some View {
        switch state.phase {
        case .running:
            MulticaRunElapsedText(state: state)
                .font(.caption2)
                .foregroundStyle(state.phase.tint)
                .frame(maxWidth: 44)
        case .waitingReview:
            Label("审批", systemImage: state.phase.symbol)
                .font(.caption2)
                .fontWeight(.semibold)
                .foregroundStyle(state.phase.tint)
        case .completed:
            Image(systemName: state.phase.symbol)
                .foregroundStyle(state.phase.tint)
        }
    }
}

extension MulticaRunAttributes.ContentState.Phase {
    var label: String {
        switch self {
        case .running: return "执行中"
        case .waitingReview: return "待审批"
        case .completed: return "已完成"
        }
    }

    var symbol: String {
        switch self {
        case .running: return "terminal"
        case .waitingReview: return "exclamationmark.bubble.fill"
        case .completed: return "checkmark.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .running: return .blue
        case .waitingReview: return .orange
        case .completed: return .green
        }
    }

    /// The banner turns orange when a review is waiting, the highlighted state from the spec.
    var backgroundTint: Color {
        switch self {
        case .running, .completed: return Color(.secondarySystemBackground)
        case .waitingReview: return Color.orange.opacity(0.28)
        }
    }
}
#endif
