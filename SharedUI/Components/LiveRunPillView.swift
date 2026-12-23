import SwiftUI
import MulticaCore

/// Collapsible execution progress pill (SPEC.md §4.2.1).
///
/// Collapsed by default into one dense status line; tapping expands a monospaced log box inline.
/// `onInspect` is triggered only by the explicit "在检视器中查看" action inside the expanded panel.
public struct LiveRunPillView: View {
    public let runId: String
    public let currentStep: String
    public let elapsedSeconds: Int
    public let logs: [String]
    public let isCompleted: Bool
    public var onInspect: (() -> Void)?

    @State private var isExpanded: Bool
    @State private var isVisibleInViewport = true
    @State private var tickAnchor = Date()
    @State private var tickBaseline = 0
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        runId: String,
        currentStep: String,
        elapsedSeconds: Int,
        logs: [String],
        isCompleted: Bool,
        initiallyExpanded: Bool = false,
        onInspect: (() -> Void)? = nil
    ) {
        self.runId = runId
        self.currentStep = currentStep
        self.elapsedSeconds = elapsedSeconds
        self.logs = logs
        self.isCompleted = isCompleted
        self.onInspect = onInspect
        self._isExpanded = State(initialValue: initiallyExpanded)
        self._tickBaseline = State(initialValue: elapsedSeconds)
    }

    private var shouldAnimate: Bool {
        ViewportVisibility.shouldAnimate(
            isActive: !isCompleted,
            isVisibleInViewport: isVisibleInViewport,
            isSceneActive: scenePhase == .active,
            reduceMotion: reduceMotion
        )
    }

    public var body: some View {
        TimelineView(.periodic(from: .now, by: isCompleted ? 60 : 1)) { context in
            VStack(alignment: .leading, spacing: 0) {
                Button(action: toggle) {
                    RunPillStatusLine(
                        currentStep: currentStep,
                        elapsedSeconds: displayedElapsed(at: context.date),
                        isCompleted: isCompleted,
                        isExpanded: isExpanded,
                        isAnimating: shouldAnimate
                    )
                }
                .buttonStyle(.plain)
                .accessibilityHint(isExpanded ? "收起日志" : "展开日志")
                .onAppear {
                    tickAnchor = Date()
                    tickBaseline = elapsedSeconds
                }
                .onChange(of: elapsedSeconds) { _, newValue in
                    tickAnchor = Date()
                    tickBaseline = newValue
                }

                if isExpanded {
                    RunLogPanel(
                        runId: runId,
                        logs: logs,
                        isCompleted: isCompleted,
                        isAnimationActive: shouldAnimate,
                        onInspect: onInspect
                    )
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
        .background(Color.secondary.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.accentColor.opacity(isCompleted ? 0 : 0.3), lineWidth: 1)
        )
        .trackScrollViewportVisibility(when: !isCompleted, isVisible: $isVisibleInViewport)
    }

    private func displayedElapsed(at date: Date) -> Int {
        guard !isCompleted else { return elapsedSeconds }
        let extra = max(0, Int(date.timeIntervalSince(tickAnchor)))
        return max(elapsedSeconds, tickBaseline + extra)
    }

    private func toggle() {
        withAnimation(.snappy(duration: 0.28)) {
            isExpanded.toggle()
        }
    }
}

// MARK: - Collapsed status line

private struct RunPillStatusLine: View {
    let currentStep: String
    let elapsedSeconds: Int
    let isCompleted: Bool
    let isExpanded: Bool
    let isAnimating: Bool

    var body: some View {
        HStack(spacing: 8) {
            RunStateGlyph(isCompleted: isCompleted, isAnimating: isAnimating)

            Text(isCompleted ? "已完成: \(currentStep)" : "正在执行: \(currentStep)")
                .font(.callout)
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.tail)
                // On compact widths the step keeps its room and the affordance
                // falls back to the bare chevron.
                .layoutPriority(1)

            Text("· \(isCompleted ? "耗时" : "已耗时") \(ExecutionDuration.format(seconds: elapsedSeconds))")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()

            Spacer(minLength: 4)

            ExpandAffordance(isExpanded: isExpanded)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
    }
}

private struct ExpandAffordance: View {
    let isExpanded: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 3) {
                Text(isExpanded ? "收起日志" : "展开日志")
                chevron
            }
            chevron
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var chevron: some View {
        Image(systemName: "chevron.down")
            .rotationEffect(.degrees(isExpanded ? 180 : 0))
    }
}

private struct RunStateGlyph: View {
    let isCompleted: Bool
    let isAnimating: Bool

    @State private var isSpinning = false

    var body: some View {
        if isCompleted {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        } else {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundStyle(
                    AngularGradient(
                        colors: [.accentColor, .accentColor.opacity(0.25), .accentColor],
                        center: .center
                    )
                )
                .rotationEffect(.degrees(isSpinning ? 360 : 0))
                .animation(
                    isSpinning
                        ? .linear(duration: 1.6).repeatForever(autoreverses: false)
                        : .default,
                    value: isSpinning
                )
                .onAppear {
                    isSpinning = isAnimating
                }
                .onChange(of: isAnimating) { _, active in
                    isSpinning = active
                }
                .accessibilityLabel("运行中")
        }
    }
}

// MARK: - Expanded log

private struct RunLogPanel: View {
    let runId: String
    let logs: [String]
    let isCompleted: Bool
    let isAnimationActive: Bool
    let onInspect: (() -> Void)?

    /// Short logs are shown whole; longer ones scroll inside a box of this height.
    private static let maxLogHeight: CGFloat = 200

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Run \(runId) · \(logs.count) 行日志")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Spacer()

                if let onInspect {
                    Button(action: onInspect) {
                        Label("在检视器中查看", systemImage: "sidebar.trailing")
                    }
                    .font(.caption2)
                    .buttonStyle(.borderless)
                }
            }

            TerminalLogView(
                lines: logs,
                isLive: !isCompleted,
                isAnimationActive: isAnimationActive,
                fitsContentUpTo: Self.maxLogHeight
            )
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }
}

#Preview("LiveRunPillView") {
    VStack(alignment: .leading, spacing: 12) {
        LiveRunPillView(
            runId: "run-904",
            currentStep: "npm run test",
            elapsedSeconds: 38,
            logs: ["[info] Preparing ephemeral postgres container", "[exec] npm run test -- --runInBand"],
            isCompleted: false
        )
        LiveRunPillView(
            runId: "run-904",
            currentStep: "npm run test",
            elapsedSeconds: 38,
            logs: ["[info] Preparing ephemeral postgres container", "[exec] npm run test -- --runInBand"],
            isCompleted: false,
            initiallyExpanded: true,
            onInspect: {}
        )
        LiveRunPillView(
            runId: "run-901",
            currentStep: "All 24 unit tests passed",
            elapsedSeconds: 96,
            logs: ["[ok] Executed 24 tests, with 0 failures in 3.412s"],
            isCompleted: true
        )
    }
    .padding()
    .frame(width: 460)
}
