#if os(macOS)
import SwiftUI
import MulticaCore

public enum InspectorTab: String, CaseIterable, Sendable {
    case diff = "Diff"
    case terminal = "Terminal"
}

/// macOS right-side collapsible Detail Inspector (SPEC.md §4.1 & §2.2).
///
/// Hosts the placeholder `CodeDiffView` and the run's log for whichever `LiveRunPillView`
/// or `ReviewGateCard` was tapped in the conversation.
///
/// TODO: Step 4 - Swap the Diff tab to the side-by-side `CodeDiffView` once real diff data
/// exists, and stream raw ANSI terminal output into the Terminal tab.
public struct DetailInspectorView: View {
    public let title: String
    public let subtitle: String?
    public let diffFiles: [DiffFile]
    public let terminalLogs: [String]
    public let isRunLive: Bool
    @Binding private var selectedTab: InspectorTab
    private let onClose: (() -> Void)?

    public init(
        title: String = "检视器",
        subtitle: String? = nil,
        diffFiles: [DiffFile] = [],
        terminalLogs: [String] = [],
        isRunLive: Bool = false,
        selectedTab: Binding<InspectorTab>,
        onClose: (() -> Void)? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.diffFiles = diffFiles
        self.terminalLogs = terminalLogs
        self.isRunLive = isRunLive
        self._selectedTab = selectedTab
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 0) {
            InspectorHeader(title: title, subtitle: subtitle, onClose: onClose)

            Picker("Inspector", selection: $selectedTab) {
                ForEach(InspectorTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            Divider()

            switch selectedTab {
            case .diff:
                CodeDiffView(files: diffFiles)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .terminal:
                InspectorTerminalPane(logs: terminalLogs, isRunLive: isRunLive)
            }
        }
    }
}

private struct InspectorHeader: View {
    let title: String
    let subtitle: String?
    let onClose: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)

            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("收起检视器")
                .accessibilityLabel("收起检视器")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

private struct InspectorTerminalPane: View {
    let logs: [String]
    let isRunLive: Bool

    var body: some View {
        if logs.isEmpty {
            ContentUnavailableView(
                "暂无终端输出",
                systemImage: "terminal",
                description: Text("点击对话中的运行胶囊，在这里查看完整日志。")
            )
        } else {
            TerminalLogView(lines: logs, isLive: isRunLive)
        }
    }
}

#Preview("DetailInspectorView · Terminal") {
    @Previewable @State var tab: InspectorTab = .terminal
    DetailInspectorView(
        title: "Run run-904",
        subtitle: "Running integration suite: npm run test",
        terminalLogs: [
            "[info] Preparing ephemeral postgres container",
            "[exec] npm run test -- --runInBand",
        ],
        isRunLive: true,
        selectedTab: $tab
    )
    .frame(width: 400, height: 480)
}

#Preview("DetailInspectorView · Diff") {
    @Previewable @State var tab: InspectorTab = .diff
    DetailInspectorView(
        title: "ISS-1042",
        subtitle: "Fix auth middleware timeout & retry backoff",
        diffFiles: [DiffFile(path: "Sources/AuthMiddleware.swift", additions: 124, deletions: 38)],
        selectedTab: $tab
    )
    .frame(width: 400, height: 480)
}
#endif
