import SwiftUI
import MulticaCore

/// Step 1 cross-platform placeholder for the adaptive code diff renderer.
///
/// TODO: Step 4 - Render single-column compact unified diff on iOS and
/// side-by-side syntax-highlighted split diff on macOS.
public struct CodeDiffView: View {
    public let files: [DiffFile]

    public init(files: [DiffFile]) {
        self.files = files
    }

    public init(unifiedDiff: String, parser: DiffParser = DiffParser()) {
        self.files = parser.parse(unifiedDiff)
    }

    public var body: some View {
        if files.isEmpty {
            ContentUnavailableView(
                "No Diff Selected",
                systemImage: "doc.text.magnifyingglass",
                description: Text("Select a Review Gate card to inspect code changes.")
            )
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(files) { file in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(file.path)
                                    .font(.headline)
                                Spacer()
                                Text("+\(file.additions)")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                                Text("-\(file.deletions)")
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }

                            ForEach(file.hunks) { hunk in
                                ForEach(hunk.lines) { line in
                                    Text(line.text)
                                        .font(.system(.caption, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 2)
                                        .background(backgroundColor(for: line.kind))
                                }
                            }
                        }
                        .padding(12)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                .padding()
            }
        }
    }

    private func backgroundColor(for kind: DiffLineKind) -> Color {
        switch kind {
        case .addition:
            return Color.green.opacity(0.15)
        case .deletion:
            return Color.red.opacity(0.15)
        case .header:
            return Color.blue.opacity(0.12)
        case .context:
            return Color.clear
        }
    }
}
