#if os(iOS)
import ActivityKit
import MulticaCore
import SwiftUI
import WidgetKit

/// Lock Screen banner and Dynamic Island presentations of a Multica run (SPEC.md §5.1).
/// Registered by the Widget Extension's bundle; the app only starts and updates activities.
struct MulticaRunLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MulticaRunAttributes.self) { context in
            MulticaRunLockScreenView(attributes: context.attributes, state: context.state)
                .activityBackgroundTint(context.state.stage.backgroundTint)
                .activitySystemActionForegroundColor(context.state.stage == .waitingReview ? .black : .primary)
                .widgetURL(context.attributes.deepLink(for: context.state))
        } dynamicIsland: { context in
            DynamicIsland {
                // The title sits in the bottom region: a centre region squeezes the leading
                // one until the agent name is cut to an ellipsis. The side regions run into
                // the island's rounded corners, hence the horizontal padding.
                DynamicIslandExpandedRegion(.leading) {
                    Label {
                        Text(context.attributes.agentName)
                            .lineLimit(1)
                    } icon: {
                        Image(systemName: context.attributes.agentSymbol)
                    }
                    .font(.caption)
                    .foregroundStyle(context.state.stage.tint)
                    .padding(.leading, 8)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    MulticaRunElapsedText(state: context.state)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 64, alignment: .trailing)
                        .padding(.trailing, 8)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(context.attributes.taskTitle)
                            .font(.subheadline)
                            .fontWeight(.semibold)
                            .lineLimit(1)
                        MulticaRunStepLine(state: context.state)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                }
            } compactLeading: {
                Image(systemName: context.attributes.agentSymbol)
                    .foregroundStyle(context.state.stage.tint)
            } compactTrailing: {
                MulticaRunCompactStatus(state: context.state)
            } minimal: {
                Image(systemName: context.state.stage.symbolName)
                    .foregroundStyle(context.state.stage.tint)
            }
            .keylineTint(context.state.stage.tint)
            .widgetURL(context.attributes.deepLink(for: context.state))
        }
    }
}

// MARK: - Lock Screen

struct MulticaRunLockScreenView: View {
    let attributes: MulticaRunAttributes
    let state: MulticaRunAttributes.ContentState

    /// The waiting-review banner is solid orange. Orange text on an orange tint was close
    /// to unreadable over a light wallpaper, so that state switches to dark text.
    private var isHighlighted: Bool { state.stage == .waitingReview }
    private var accent: Color { isHighlighted ? .black : state.stage.tint }
    private var primary: Color { isHighlighted ? .black : .primary }
    private var secondary: Color { isHighlighted ? .black.opacity(0.65) : .secondary }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: attributes.agentSymbol)
                    .font(.subheadline)
                    .foregroundStyle(accent)
                    .frame(width: 28, height: 28)
                    .background(accent.opacity(0.18), in: Circle())

                VStack(alignment: .leading, spacing: 1) {
                    Text(attributes.taskTitle)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .foregroundStyle(primary)
                        .lineLimit(1)
                    Text(attributes.agentName)
                        .font(.caption2)
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 1) {
                    Text(state.stage.label)
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .foregroundStyle(accent)
                    MulticaRunElapsedText(state: state)
                        .font(.caption)
                        .foregroundStyle(secondary)
                        .frame(maxWidth: 72, alignment: .trailing)
                }
            }

            MulticaRunStepLine(state: state, accent: accent, text: primary)
        }
        .padding(14)
    }
}

// MARK: - Pieces

/// The current command while running, a call to action once a review is waiting, and
/// afterwards what was decided.
struct MulticaRunStepLine: View {
    let state: MulticaRunAttributes.ContentState
    /// Defaults to the stage tint, which suits the Dynamic Island's black background.
    var accent: Color?
    var text: Color = .primary

    private var resolvedAccent: Color { accent ?? state.stage.tint }

    var body: some View {
        let stage = state.stage
        let detail = stage.detail(currentStep: state.currentStep, issueId: state.issueId)

        HStack(spacing: 6) {
            Image(systemName: stage.symbolName)
                .foregroundStyle(resolvedAccent)

            switch stage {
            case .running:
                Text(detail)
                    .font(.caption.monospaced())
                    .foregroundStyle(text)
                    .lineLimit(1)
            case .waitingReview:
                Text(detail)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(resolvedAccent)
                    .lineLimit(1)
            case .completed:
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(text)
                    .lineLimit(1)
            case .approved, .changesRequested, .rejected:
                Text(detail)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(text)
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

/// Dynamic Island compact trailing: a spinner-like timer while running, then the stage's
/// glyph. Each outcome has its own glyph and colour, since there is no room for its label.
struct MulticaRunCompactStatus: View {
    let state: MulticaRunAttributes.ContentState

    var body: some View {
        let stage = state.stage

        switch stage {
        case .running:
            MulticaRunElapsedText(state: state)
                .font(.caption2)
                .foregroundStyle(stage.tint)
                .frame(maxWidth: 44)
        case .waitingReview:
            Label("审批", systemImage: stage.symbolName)
                .font(.caption2)
                .fontWeight(.semibold)
                .foregroundStyle(stage.tint)
        case .completed, .approved, .changesRequested, .rejected:
            Image(systemName: stage.symbolName)
                .foregroundStyle(stage.tint)
                .accessibilityLabel(stage.label)
        }
    }
}

extension RunActivityStage {
    var tint: Color {
        switch tone {
        case .progress: return .blue
        case .attention: return .orange
        case .success: return .green
        case .failure: return .red
        }
    }

    /// The banner turns orange when a review is waiting, the highlighted state from the spec.
    var backgroundTint: Color {
        self == .waitingReview ? Color.orange : Color(.secondarySystemBackground)
    }
}
#endif
