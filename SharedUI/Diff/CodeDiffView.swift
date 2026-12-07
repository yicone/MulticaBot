import SwiftUI
import MulticaCore

/// How `CodeDiffView` lays out its rows.
public enum CodeDiffLayout: String, CaseIterable, Sendable {
    /// Side by side when the view is wide enough, otherwise a single column.
    case automatic
    case unified
    case sideBySide
}

/// Adaptive code diff renderer (SPEC.md §4.1 / §4.2).
///
/// The same view serves both hosts: a narrow container such as the iOS diff sheet gets a
/// compact single column with one line-number gutter, while a wide one such as the macOS
/// Inspector gets old and new side by side, with a control to switch back to one column.
public struct CodeDiffView: View {
    public let files: [DiffFile]

    @State private var preferredLayout: CodeDiffLayout
    @State private var collapsedFileIds: Set<String> = []
    @State private var isWideEnoughForSplit = false

    #if os(iOS)
    @ScaledMetric(relativeTo: .caption) private var fontSize: CGFloat = 12
    #else
    @ScaledMetric(relativeTo: .caption) private var fontSize: CGFloat = 11
    #endif

    /// Below this width a side-by-side row leaves too little room for code.
    nonisolated static let sideBySideMinimumWidth: CGFloat = 520

    public init(files: [DiffFile], layout: CodeDiffLayout = .automatic) {
        self.files = files
        self._preferredLayout = State(initialValue: layout)
    }

    public init(unifiedDiff: String, layout: CodeDiffLayout = .automatic, parser: DiffParser = DiffParser()) {
        self.init(files: parser.parse(unifiedDiff), layout: layout)
    }

    private var isSideBySide: Bool {
        isWideEnoughForSplit && preferredLayout != .unified
    }

    private var metrics: DiffRowMetrics {
        let maxLineNumber = files
            .flatMap(\.hunks)
            .map { max($0.oldStart + $0.oldCount, $0.newStart + $0.newCount) }
            .max() ?? 0
        return DiffRowMetrics(fontSize: fontSize, lineNumberDigits: max(2, String(maxLineNumber).count))
    }

    public var body: some View {
        Group {
            if files.isEmpty {
                ContentUnavailableView(
                    "没有可显示的变更",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("这次审查没有文本差异。")
                )
            } else {
                VStack(spacing: 0) {
                    DiffOverviewBar(
                        files: files,
                        showsLayoutPicker: isWideEnoughForSplit,
                        isSideBySide: isSideBySide,
                        allCollapsed: collapsedFileIds.count == files.count,
                        onSelectLayout: { preferredLayout = $0 },
                        onToggleAll: toggleAll
                    )
                    Divider()
                    diffScroll
                }
            }
        }
        .onGeometryChange(for: Bool.self) { proxy in
            proxy.size.width >= Self.sideBySideMinimumWidth
        } action: { isWide in
            isWideEnoughForSplit = isWide
        }
        .accessibilityIdentifier("code-diff-view")
    }

    private var diffScroll: some View {
        let metrics = metrics
        let isSideBySide = isSideBySide

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                ForEach(files) { file in
                    let isCollapsed = collapsedFileIds.contains(file.id)
                    Section {
                        if !isCollapsed {
                            fileBody(file, metrics: metrics, isSideBySide: isSideBySide)
                        }
                    } header: {
                        DiffFileHeader(file: file, isCollapsed: isCollapsed) {
                            toggle(file)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func fileBody(_ file: DiffFile, metrics: DiffRowMetrics, isSideBySide: Bool) -> some View {
        if file.isBinary {
            DiffFileNotice(text: "二进制文件，未显示差异")
        } else if file.hunks.isEmpty {
            DiffFileNotice(text: file.change == .renamed ? "仅重命名，内容未变" : "没有文本变更")
        } else {
            let highlighter = DiffSyntaxHighlighter(language: .init(path: file.path))
            ForEach(DiffRowItem.items(for: file, isSideBySide: isSideBySide)) { item in
                switch item {
                case .hunkHeader(let hunk):
                    DiffHunkHeaderRow(header: hunk.header, metrics: metrics)
                case .unified(let line):
                    UnifiedDiffRow(line: line, highlighter: highlighter, metrics: metrics)
                case .split(let row):
                    SplitDiffRow(row: row, highlighter: highlighter, metrics: metrics)
                }
            }
        }
    }

    private func toggle(_ file: DiffFile) {
        withAnimation(.snappy(duration: 0.2)) {
            if collapsedFileIds.contains(file.id) {
                collapsedFileIds.remove(file.id)
            } else {
                collapsedFileIds.insert(file.id)
            }
        }
    }

    private func toggleAll() {
        withAnimation(.snappy(duration: 0.2)) {
            if collapsedFileIds.count == files.count {
                collapsedFileIds.removeAll()
            } else {
                collapsedFileIds = Set(files.map(\.id))
            }
        }
    }
}

// MARK: - Rows

/// One row of a file's body. A file is a single flat list so the lazy stack sees one id
/// space, and the ids differ per layout: a row id reused across hunks or across the two
/// layouts makes the stack keep a stale row instead of building the new one.
private enum DiffRowItem: Identifiable {
    case hunkHeader(DiffHunk)
    case unified(DiffLine)
    case split(DiffSplitRow)

    var id: String {
        switch self {
        case .hunkHeader(let hunk): return "hunk-\(hunk.id)"
        case .unified(let line): return "line-\(line.id)"
        case .split(let row): return "pair-\(row.id)"
        }
    }

    static func items(for file: DiffFile, isSideBySide: Bool) -> [DiffRowItem] {
        var items: [DiffRowItem] = []
        items.reserveCapacity(file.lineCount + file.hunks.count)
        for hunk in file.hunks {
            items.append(.hunkHeader(hunk))
            if isSideBySide {
                items.append(contentsOf: DiffSplitLayout.rows(for: hunk).map(DiffRowItem.split))
            } else {
                items.append(contentsOf: hunk.lines.map(DiffRowItem.unified))
            }
        }
        return items
    }
}

// MARK: - Metrics & palette

struct DiffRowMetrics {
    let fontSize: CGFloat
    let lineNumberDigits: Int

    var font: Font { .system(size: fontSize, design: .monospaced) }
    var gutterFont: Font { .system(size: fontSize * 0.9, design: .monospaced) }
    /// A monospaced digit is about 0.62 em wide.
    var gutterWidth: CGFloat { CGFloat(lineNumberDigits) * fontSize * 0.62 + 10 }
    var markerWidth: CGFloat { fontSize * 1.1 }
}

private enum DiffPalette {
    static func rowBackground(for kind: DiffLineKind?) -> Color {
        switch kind {
        case .addition: return Color.green.opacity(0.16)
        case .deletion: return Color.red.opacity(0.14)
        case .context, .noNewlineMarker: return .clear
        // The blank half of a side-by-side row that only adds or only removes a line.
        case nil: return Color.secondary.opacity(0.07)
        }
    }

    static func marker(for kind: DiffLineKind) -> String {
        switch kind {
        case .addition: return "+"
        case .deletion: return "-"
        case .context, .noNewlineMarker: return " "
        }
    }

    static func markerColor(for kind: DiffLineKind) -> Color {
        switch kind {
        case .addition: return .green
        case .deletion: return .red
        case .context, .noNewlineMarker: return .secondary
        }
    }
}

// MARK: - Overview bar

private struct DiffOverviewBar: View {
    let files: [DiffFile]
    let showsLayoutPicker: Bool
    let isSideBySide: Bool
    let allCollapsed: Bool
    let onSelectLayout: (CodeDiffLayout) -> Void
    let onToggleAll: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Label("\(files.count) 个文件", systemImage: "doc.on.doc")
                .foregroundStyle(.secondary)

            Text("+\(files.totalAdditions)")
                .foregroundStyle(.green)
            Text("-\(files.totalDeletions)")
                .foregroundStyle(.red)

            Spacer(minLength: 8)

            if showsLayoutPicker {
                Picker("布局", selection: Binding(
                    get: { isSideBySide ? CodeDiffLayout.sideBySide : .unified },
                    set: { onSelectLayout($0) }
                )) {
                    Label("单栏", systemImage: "rectangle").tag(CodeDiffLayout.unified)
                    Label("并排", systemImage: "rectangle.split.2x1").tag(CodeDiffLayout.sideBySide)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("diff-layout-picker")
            }

            Button(action: onToggleAll) {
                Image(systemName: allCollapsed ? "arrow.up.and.line.horizontal.and.arrow.down" : "arrow.down.and.line.horizontal.and.arrow.up")
            }
            .buttonStyle(.borderless)
            .help(allCollapsed ? "展开全部文件" : "折叠全部文件")
            .accessibilityLabel(allCollapsed ? "展开全部文件" : "折叠全部文件")
        }
        .font(.caption)
        .monospacedDigit()
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

// MARK: - File header

private struct DiffFileHeader: View {
    let file: DiffFile
    let isCollapsed: Bool
    let onToggle: () -> Void

    private var fileName: String {
        file.path.split(separator: "/").last.map(String.init) ?? file.path
    }

    private var directory: String {
        let parts = file.path.split(separator: "/").dropLast()
        return parts.isEmpty ? "" : parts.joined(separator: "/") + "/"
    }

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))

                DiffChangeBadge(change: file.change)

                // The file name keeps its room; a long directory truncates at its head.
                HStack(spacing: 0) {
                    Text(directory)
                        .foregroundStyle(.secondary)
                        .truncationMode(.head)
                    Text(fileName)
                        .fontWeight(.semibold)
                        .layoutPriority(1)
                }
                .lineLimit(1)

                if let oldPath = file.oldPath {
                    Text("← \(oldPath)")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }

                Spacer(minLength: 6)

                Text("+\(file.additions)")
                    .foregroundStyle(.green)
                    .fixedSize()
                Text("-\(file.deletions)")
                    .foregroundStyle(.red)
                    .fixedSize()
            }
            .font(.caption)
            .monospacedDigit()
            .padding(.horizontal, 12)
            #if os(iOS)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            #else
            .padding(.vertical, 7)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .background(Color(.secondarySystemGroupedBackground))
        #else
        .background(.bar)
        #endif
        .overlay(alignment: .bottom) {
            Divider()
        }
        .accessibilityIdentifier("diff-file-\(file.path)")
        .accessibilityHint(isCollapsed ? "展开文件" : "折叠文件")
    }
}

private struct DiffChangeBadge: View {
    let change: DiffFileChange

    private var letter: String {
        switch change {
        case .added: return "A"
        case .deleted: return "D"
        case .modified: return "M"
        case .renamed: return "R"
        }
    }

    private var tint: Color {
        switch change {
        case .added: return .green
        case .deleted: return .red
        case .modified: return .orange
        case .renamed: return .blue
        }
    }

    private var label: String {
        switch change {
        case .added: return "新增文件"
        case .deleted: return "删除文件"
        case .modified: return "修改文件"
        case .renamed: return "重命名文件"
        }
    }

    var body: some View {
        Text(letter)
            .font(.caption2.weight(.bold).monospaced())
            .foregroundStyle(tint)
            .frame(width: 16, height: 16)
            .background(tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
            .accessibilityLabel(label)
    }
}

private struct DiffFileNotice: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
    }
}

// MARK: - Rows

private struct DiffHunkHeaderRow: View {
    let header: String
    let metrics: DiffRowMetrics

    var body: some View {
        Text(header)
            .font(metrics.gutterFont)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 3)
            .background(Color.blue.opacity(0.09))
    }
}

private struct DiffLineNumberCell: View {
    let number: Int?
    let metrics: DiffRowMetrics

    var body: some View {
        Text(number.map(String.init) ?? "")
            .font(metrics.gutterFont)
            .foregroundStyle(.tertiary)
            .frame(width: metrics.gutterWidth, alignment: .trailing)
    }
}

private struct DiffCodeText: View {
    let line: DiffLine
    let highlighter: DiffSyntaxHighlighter
    let metrics: DiffRowMetrics

    var body: some View {
        Group {
            if line.kind == .noNewlineMarker {
                Text("\\ \(line.text)")
                    .foregroundStyle(.secondary)
                    .italic()
            } else {
                // An empty Text collapses to zero height, which would drop blank lines.
                Text(line.text.isEmpty ? AttributedString(" ") : highlighter.highlight(line.text))
                    .textSelection(.enabled)
            }
        }
        .font(metrics.font)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Single-column row. Regular widths show old and new numbers; compact width keeps one
/// gutter (the new number, or the old one for a removed line) to leave room for code.
private struct UnifiedDiffRow: View {
    let line: DiffLine
    let highlighter: DiffSyntaxHighlighter
    let metrics: DiffRowMetrics

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private var showsBothGutters: Bool { horizontalSizeClass != .compact }
    #else
    private let showsBothGutters = true
    #endif

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            if showsBothGutters {
                DiffLineNumberCell(number: line.oldLineNumber, metrics: metrics)
                DiffLineNumberCell(number: line.newLineNumber, metrics: metrics)
            } else {
                DiffLineNumberCell(number: line.newLineNumber ?? line.oldLineNumber, metrics: metrics)
            }

            DiffMarkerCell(kind: line.kind, metrics: metrics)
            DiffCodeText(line: line, highlighter: highlighter, metrics: metrics)
        }
        .padding(.vertical, 1)
        .padding(.trailing, 8)
        .background(DiffPalette.rowBackground(for: line.kind))
        .accessibilityElement(children: .combine)
    }
}

private struct DiffMarkerCell: View {
    let kind: DiffLineKind
    let metrics: DiffRowMetrics

    private var label: String {
        switch kind {
        case .addition: return "新增"
        case .deletion: return "删除"
        case .context, .noNewlineMarker: return ""
        }
    }

    var body: some View {
        Text(DiffPalette.marker(for: kind))
            .font(metrics.font)
            .fontWeight(.semibold)
            .foregroundStyle(DiffPalette.markerColor(for: kind))
            .frame(width: metrics.markerWidth, alignment: .center)
            .padding(.leading, 4)
            .accessibilityLabel(label)
    }
}

/// Side-by-side row: old line on the left, new line on the right, equal widths.
private struct SplitDiffRow: View {
    let row: DiffSplitRow
    let highlighter: DiffSyntaxHighlighter
    let metrics: DiffRowMetrics

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            SplitDiffCell(line: row.left, number: row.left?.oldLineNumber, highlighter: highlighter, metrics: metrics)

            Rectangle()
                .fill(Color.secondary.opacity(0.25))
                .frame(width: 1)

            SplitDiffCell(line: row.right, number: row.right?.newLineNumber, highlighter: highlighter, metrics: metrics)
        }
        // Lets both halves take the height of the taller one when a long line wraps.
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct SplitDiffCell: View {
    let line: DiffLine?
    let number: Int?
    let highlighter: DiffSyntaxHighlighter
    let metrics: DiffRowMetrics

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            DiffLineNumberCell(number: number, metrics: metrics)

            if let line {
                DiffMarkerCell(kind: line.kind, metrics: metrics)
                DiffCodeText(line: line, highlighter: highlighter, metrics: metrics)
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 1)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DiffPalette.rowBackground(for: line?.kind))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Previews

#Preview("CodeDiffView · 单栏") {
    CodeDiffView(unifiedDiff: MockDiffLibrary.unifiedDiff(forIssueId: MockDiffLibrary.authIssueId))
        .frame(width: 390, height: 640)
}

#Preview("CodeDiffView · 并排") {
    CodeDiffView(unifiedDiff: MockDiffLibrary.unifiedDiff(forIssueId: MockDiffLibrary.authIssueId))
        .frame(width: 760, height: 640)
}
