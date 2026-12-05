import SwiftUI

/// Monospaced, auto-following log box shared by `LiveRunPillView` and the macOS Inspector.
/// ANSI colour and bold sequences are rendered; other escape sequences are dropped.
struct TerminalLogView: View {
    let lines: [String]
    var isLive: Bool = false
    /// Allows an enclosing scroll container to pause the blinking cursor when scrolled off-screen.
    var isAnimationActive: Bool = true
    var emptyText: String = "暂无日志输出"
    /// When set, the box hugs its content up to this height and scrolls beyond it.
    /// Leave `nil` to fill the space the parent offers (Inspector).
    var fitsContentUpTo: CGFloat?

    @State private var contentHeight: CGFloat = 0
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let bottomAnchor = "terminal-log-bottom"

    /// Measured rather than estimated from the line count: long lines wrap on narrow widths.
    private var fittedHeight: CGFloat? {
        fitsContentUpTo.map { min($0, max(contentHeight, 36)) }
    }

    private var shouldBlinkCursor: Bool {
        isLive && isAnimationActive && scenePhase == .active && !reduceMotion
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                logContent
            }
            .frame(height: fittedHeight)
            .onAppear {
                proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
            }
            .onChange(of: lines.count) {
                proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
            }
        }
        .background(Color.black.opacity(0.86))
    }

    @ViewBuilder
    private var logContent: some View {
        let stack = LazyVStack(alignment: .leading, spacing: 2) {
            if lines.isEmpty {
                Text(emptyText)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.5))
            }

            ForEach(lines.indices, id: \.self) { index in
                TerminalLogLine(text: lines[index])
            }

            if isLive {
                TerminalCursor(isBlinking: shouldBlinkCursor)
            }

            Color.clear
                .frame(height: 1)
                .id(Self.bottomAnchor)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)

        if fitsContentUpTo != nil {
            stack.onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                if abs(contentHeight - height) > 0.5 {
                    contentHeight = height
                }
            }
        } else {
            stack
        }
    }
}

private struct TerminalLogLine: View {
    let text: String

    var body: some View {
        Text(ANSIEscape.attributed(text, defaultColor: tint(for: ANSIEscape.strip(text))))
            .font(.system(.caption, design: .monospaced))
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
    let isBlinking: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.5, paused: !isBlinking)) { context in
            let isVisible = !isBlinking || Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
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

    /// Applies SGR foreground colours and bold (`ESC[…m`). Text outside any colour sequence
    /// uses `defaultColor`.
    static func attributed(_ text: String, defaultColor: Color) -> AttributedString {
        guard text.contains("\u{1B}") else {
            var plain = AttributedString(text)
            plain.foregroundColor = defaultColor
            return plain
        }

        var output = AttributedString()
        var color: Color?
        var isBold = false
        var cursor = text.startIndex

        func append(_ segment: Substring) {
            guard !segment.isEmpty else { return }
            var piece = AttributedString(String(segment))
            piece.foregroundColor = color ?? defaultColor
            if isBold {
                piece.inlinePresentationIntent = .stronglyEmphasized
            }
            output.append(piece)
        }

        for match in text.matches(of: /\u{1B}\[([0-9;?]*)[ -\/]*([@-~])/) {
            append(text[cursor..<match.range.lowerBound])
            cursor = match.range.upperBound
            guard match.output.2 == "m" else { continue }

            var codes = match.output.1.split(separator: ";").compactMap { Int($0) }
            if codes.isEmpty {
                codes = [0]
            }
            var index = 0
            while index < codes.count {
                let code = codes[index]
                switch code {
                case 0:
                    color = nil
                    isBold = false
                case 1:
                    isBold = true
                case 22:
                    isBold = false
                case 30...37:
                    color = basicColor(code - 30)
                case 90...97:
                    color = basicColor(code - 90)
                case 39:
                    color = nil
                case 38, 48:
                    // Extended colour: `38;5;n` or `38;2;r;g;b`. Backgrounds are skipped.
                    let isForeground = code == 38
                    if index + 2 < codes.count, codes[index + 1] == 5 {
                        if isForeground, codes[index + 2] < 16 {
                            color = basicColor(codes[index + 2] % 8)
                        }
                        index += 2
                    } else if index + 4 < codes.count, codes[index + 1] == 2 {
                        if isForeground {
                            color = Color(
                                red: Double(codes[index + 2]) / 255,
                                green: Double(codes[index + 3]) / 255,
                                blue: Double(codes[index + 4]) / 255
                            )
                        }
                        index += 4
                    }
                default:
                    break
                }
                index += 1
            }
        }
        append(text[cursor...])
        return output
    }

    /// The eight ANSI colours, tuned for the log box's dark background.
    private static func basicColor(_ index: Int) -> Color {
        switch index {
        case 0: return .gray
        case 1: return .red
        case 2: return .green
        case 3: return .yellow
        case 4: return Color(red: 0.45, green: 0.65, blue: 1)
        case 5: return .pink
        case 6: return .cyan
        default: return .white
        }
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
