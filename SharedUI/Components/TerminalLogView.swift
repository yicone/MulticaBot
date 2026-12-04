import SwiftUI

/// Monospaced, auto-following log box shared by `LiveRunPillView` and the macOS Inspector.
///
/// TODO: Step 4 - Render ANSI colors instead of stripping them once the Inspector
/// streams raw terminal output.
struct TerminalLogView: View {
    let lines: [String]
    var isLive: Bool = false
    var emptyText: String = "暂无日志输出"

    private static let bottomAnchor = "terminal-log-bottom"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if lines.isEmpty {
                        Text(emptyText)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.5))
                    }

                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        TerminalLogLine(text: line)
                    }

                    if isLive {
                        TerminalCursor()
                    }

                    Color.clear
                        .frame(height: 1)
                        .id(Self.bottomAnchor)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear {
                proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
            }
            .onChange(of: lines.count) {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
                }
            }
        }
        .background(Color.black.opacity(0.86))
    }
}

private struct TerminalLogLine: View {
    let text: String

    var body: some View {
        let clean = ANSIEscape.strip(text)
        Text(clean)
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(tint(for: clean))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tint(for line: String) -> Color {
        let lowered = line.lowercased()
        if lowered.hasPrefix("[ok]") { return .green }
        if lowered.hasPrefix("[error]") || lowered.hasPrefix("[fail]") { return .red }
        if lowered.hasPrefix("[steer]") || lowered.hasPrefix("[warn]") { return .orange }
        if lowered.hasPrefix("[info]") { return .white.opacity(0.6) }
        return .white.opacity(0.92)
    }
}

private struct TerminalCursor: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let isVisible = Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
            Text("▍")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.green.opacity(isVisible ? 0.9 : 0))
        }
        .accessibilityHidden(true)
    }
}

enum ANSIEscape {
    static func strip(_ text: String) -> String {
        guard text.contains("\u{1B}") else { return text }
        return text.replacing(/\u{1B}\[[0-9;?]*[ -\/]*[@-~]/, with: "")
    }
}

#Preview("TerminalLogView") {
    TerminalLogView(
        lines: [
            "[info] Preparing ephemeral postgres container",
            "[exec] npm run test -- --runInBand",
            "\u{1B}[32m[ok]\u{1B}[0m 24 passed",
            "[steer] Injected user guidance: skip flaky suite",
        ],
        isLive: true
    )
    .frame(width: 420, height: 160)
    .clipShape(RoundedRectangle(cornerRadius: 10))
    .padding()
}
