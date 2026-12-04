#if os(macOS)
import AppKit
import SwiftUI
import MulticaCore

enum InspectorTab: String, CaseIterable, Sendable {
    case diff
    case terminal

    var title: String {
        switch self {
        case .diff: return "Diff"
        case .terminal: return "终端日志"
        }
    }
}

/// macOS right-side collapsible Inspector panel (SPEC.md §4.1 / §2.2).
///
/// Container for whichever `LiveRunPillView` or `ReviewGateCard` was tapped in the
/// conversation: the Diff tab loads the review's diff into `CodeDiffView` (side by side when
/// the column is wide enough), and the log tab shows the run's full terminal output.
struct DetailInspectorView: View {
    let target: InspectorTarget?
    let chatStore: ChatStore
    @Binding var selectedTab: InspectorTab
    var onClose: (() -> Void)?

    var body: some View {
        let content = InspectorContent(target: target, chatStore: chatStore)

        VStack(spacing: 0) {
            InspectorHeader(title: content.title, subtitle: content.subtitle, onClose: onClose)

            Picker("检视内容", selection: $selectedTab) {
                ForEach(InspectorTab.allCases, id: \.self) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            Divider()

            switch selectedTab {
            case .diff:
                InspectorDiffPane(review: content.review, chatStore: chatStore)
            case .terminal:
                InspectorLogPane(run: content.run)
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

private struct InspectorDiffPane: View {
    let review: ReviewDiffContext?
    let chatStore: ChatStore

    var body: some View {
        if let review {
            VStack(spacing: 0) {
                DiffSummaryHeader(context: review)
                Divider()
                ReviewDiffPane(issueId: review.issueId, threadId: review.threadId, chatStore: chatStore)
            }
        } else {
            ContentUnavailableView(
                "未选择 Diff",
                systemImage: "doc.text.magnifyingglass",
                description: Text("点击对话中的 Review 卡片或 View Diff，在这里查看代码变更。")
            )
        }
    }
}

private struct InspectorLogPane: View {
    let run: InspectorContent.RunLog?

    var body: some View {
        if let run {
            VStack(spacing: 0) {
                InspectorLogHeader(run: run)
                TerminalLogView(lines: run.logs, isLive: run.isLive)
            }
        } else {
            ContentUnavailableView(
                "暂无终端输出",
                systemImage: "terminal",
                description: Text("点击对话中的运行胶囊，在这里查看完整日志。")
            )
        }
    }
}

private struct InspectorLogHeader: View {
    let run: InspectorContent.RunLog

    @State private var didCopy = false

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(run.isLive ? Color.blue : Color.green)
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 1) {
                Text(run.isLive ? "正在执行: \(run.currentStep)" : "已完成: \(run.currentStep)")
                    .font(.caption)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text("\(run.runId) · \(run.isLive ? "已耗时" : "耗时") \(RelativeTimeFormatter.elapsedString(seconds: run.elapsedSeconds)) · \(run.logs.count) 行")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button(action: copyLog) {
                Label(didCopy ? "已复制" : "复制全部", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .disabled(run.logs.isEmpty)
            .help("复制完整日志（不含颜色控制符）")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func copyLog() {
        let text = run.logs.map(ANSIEscape.strip).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        didCopy = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            didCopy = false
        }
    }
}

#Preview("DetailInspectorView · Diff") {
    @Previewable @State var tab: InspectorTab = .diff
    let stores = PreviewStores()
    let review = MockMulticaService.sampleMessages(for: "thread-lead").last
    DetailInspectorView(
        target: review.map { .review(threadId: "thread-lead", messageId: $0.id) },
        chatStore: stores.chatStore,
        selectedTab: $tab
    )
    .frame(width: 600, height: 560)
}

#Preview("DetailInspectorView · 终端日志") {
    @Previewable @State var tab: InspectorTab = .terminal
    let stores = PreviewStores()
    let run = MockMulticaService.sampleMessages(for: "thread-lead").dropLast().last
    DetailInspectorView(
        target: run.map { .run(threadId: "thread-lead", messageId: $0.id) },
        chatStore: stores.chatStore,
        selectedTab: $tab
    )
    .frame(width: 420, height: 480)
}
#endif
