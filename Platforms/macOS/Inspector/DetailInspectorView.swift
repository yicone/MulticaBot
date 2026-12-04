#if os(macOS)
import SwiftUI
import MulticaCore

public enum InspectorTab: String, CaseIterable, Sendable {
    case diff = "Diff"
    case terminal = "Terminal"
}

/// macOS right-side collapsible Detail Inspector placeholder (SPEC.md §4.1 & §2.2).
///
/// TODO: Step 4 - Embed side-by-side `CodeDiffView` and streaming ANSI terminal logs
/// synchronized with the selected `LiveRunPillView` or `ReviewGateCard`.
public struct DetailInspectorView: View {
    public let diffFiles: [DiffFile]
    public let terminalLogs: [String]

    @State private var selectedTab: InspectorTab = .diff

    public init(diffFiles: [DiffFile] = [], terminalLogs: [String] = []) {
        self.diffFiles = diffFiles
        self.terminalLogs = terminalLogs
    }

    public var body: some View {
        VStack(spacing: 0) {
            Picker("Inspector", selection: $selectedTab) {
                ForEach(InspectorTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding()

            Divider()

            switch selectedTab {
            case .diff:
                if diffFiles.isEmpty {
                    ContentUnavailableView(
                        "No Diff Loaded",
                        systemImage: "doc.text.magnifyingglass",
                        description: Text("Select a Review Gate card to inspect changes here.")
                    )
                } else {
                    List(diffFiles) { file in
                        HStack {
                            Text(file.path)
                                .font(.callout)
                            Spacer()
                            Text("+\(file.additions)")
                                .font(.caption)
                                .foregroundStyle(.green)
                            Text("-\(file.deletions)")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }

            case .terminal:
                if terminalLogs.isEmpty {
                    ContentUnavailableView(
                        "No Terminal Output",
                        systemImage: "terminal",
                        description: Text("Select a Live Run pill to stream terminal logs here.")
                    )
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(terminalLogs.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding()
                    }
                }
            }
        }
        .frame(minWidth: 380)
    }
}
#endif
