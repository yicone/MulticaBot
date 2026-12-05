#if os(macOS)
import AppKit
import SwiftUI
import MulticaCore

/// Status bar item: the Multica icon plus the pending review count (SPEC.md §5.2).
struct MulticaMenuBarLabel: View {
    let chatStore: ChatStore

    var body: some View {
        let pending = chatStore.pendingReviewCount
        HStack(spacing: 3) {
            Image(systemName: pending > 0 ? "sparkles.rectangle.stack.fill" : "sparkles")
            if pending > 0 {
                Text("\(pending)")
                    .monospacedDigit()
            }
        }
        .accessibilityLabel(pending > 0 ? "Multica，\(pending) 个待审批" : "Multica")
    }
}

/// macOS `MenuBarExtra` popover (`400x520` per SPEC.md §5.2): quick dispatch to the Lead
/// Agent, running runs, one-click review handling, and the local daemon switch.
struct MulticaMenuBarView: View {
    static let mainWindowId = "main"

    let chatStore: ChatStore
    let runtimeStore: RuntimeStore
    let daemonMonitor: LocalDaemonMonitor

    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)

            QuickDispatchField(chatStore: chatStore)
                .padding(.horizontal, 14)
                .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    activeRunsSection
                    pendingReviewsSection
                }
                .padding(14)
            }

            Divider()

            footer
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
        }
        .frame(width: 400, height: 520)
        .task {
            if chatStore.threads.isEmpty, !chatStore.isLoading {
                await chatStore.loadInitialData()
            }
            if runtimeStore.runtimes.isEmpty {
                await runtimeStore.loadRuntimes()
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Label("Multica Bot", systemImage: "sparkles")
                .font(.headline)

            Text(chatStore.mode.displayLabel)
                .font(.caption2)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.quaternary, in: Capsule())

            Spacer()

            Button {
                showMainWindow()
            } label: {
                Label("打开主窗口", systemImage: "macwindow")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("menubar-open-main")
        }
    }

    // MARK: - Runs

    private var activeRunsSection: some View {
        let runs = chatStore.activeRuns

        return VStack(alignment: .leading, spacing: 8) {
            MenuBarSectionTitle(title: "活跃 Run", count: runs.count, tint: .blue)

            if runs.isEmpty {
                MenuBarEmptyRow(text: "当前没有正在执行的 Run")
            } else {
                ForEach(runs) { run in
                    Button {
                        open(.run(runId: run.runId, threadId: run.threadId))
                    } label: {
                        MenuBarRunRow(run: run)
                    }
                    .buttonStyle(.plain)
                    .help("在主窗口查看日志")
                }
            }
        }
        .accessibilityIdentifier("menubar-active-runs")
    }

    // MARK: - Reviews

    private var pendingReviewsSection: some View {
        let reviews = chatStore.pendingReviews

        return VStack(alignment: .leading, spacing: 8) {
            MenuBarSectionTitle(title: "待审批", count: reviews.count, tint: .orange)

            if reviews.isEmpty {
                MenuBarEmptyRow(text: "没有等待审批的 Review")
            } else {
                ForEach(reviews) { review in
                    MenuBarReviewRow(
                        review: review,
                        onApprove: {
                            Task {
                                await chatStore.resolveReview(
                                    issueId: review.issueId,
                                    in: review.threadId,
                                    decision: .approved
                                )
                            }
                        },
                        onViewDiff: {
                            open(.review(issueId: review.issueId, threadId: review.threadId))
                        }
                    )
                }
            }
        }
        .accessibilityIdentifier("menubar-pending-reviews")
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            LocalDaemonStatusView(monitor: daemonMonitor, style: .card)

            HStack {
                Label(
                    "工作区 Runtime \(runtimeStore.onlineRuntimeCount)/\(runtimeStore.runtimes.count) 在线",
                    systemImage: "server.rack"
                )
                .font(.caption2)
                .foregroundStyle(.secondary)

                Spacer()

                Text("⌘⇧M 快速派单")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)

                Button("设置") {
                    MacPlatformServices.ensureRegularActivation(bringToFront: true)
                    openSettings()
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .accessibilityIdentifier("menubar-open-settings")

                Button("退出") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
        }
    }

    // MARK: - Main window

    private func open(_ link: ShellDeepLink) {
        ShellDeepLinkCenter.shared.open(link)
        showMainWindow()
    }

    private func showMainWindow() {
        MacPlatformServices.ensureRegularActivation(bringToFront: true)

        let mainWindow = NSApplication.shared.windows.first { window in
            window.identifier?.rawValue.hasPrefix(Self.mainWindowId) == true
        }
        if let mainWindow {
            if mainWindow.isMiniaturized {
                mainWindow.deminiaturize(nil)
            }
            mainWindow.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: Self.mainWindowId)
        }
    }
}

// MARK: - Quick dispatch

/// One-line task entry that sends to the Lead Agent thread. Shared by the menu bar popover
/// and the global hotkey panel.
struct QuickDispatchField: View {
    let chatStore: ChatStore
    var autoFocus = false
    var onDispatched: (() -> Void)?

    @State private var prompt = ""
    @State private var confirmation: String?
    @FocusState private var isFocused: Bool

    private var trimmedPrompt: String {
        prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "paperplane")
                    .foregroundStyle(.secondary)

                TextField("一句话派发任务给 Lead Agent…", text: $prompt)
                    .textFieldStyle(.plain)
                    .focused($isFocused)
                    .onSubmit(dispatch)
                    .accessibilityIdentifier("quick-dispatch-field")

                Button("派发", action: dispatch)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(trimmedPrompt.isEmpty || chatStore.leadThread == nil)
                    .accessibilityIdentifier("quick-dispatch-send")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))

            if let confirmation {
                Label(confirmation, systemImage: "checkmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.green)
                    .lineLimit(1)
                    .accessibilityIdentifier("quick-dispatch-confirmation")
            }
        }
        .onAppear {
            if autoFocus {
                isFocused = true
            }
        }
    }

    private func dispatch() {
        let text = trimmedPrompt
        guard let thread = chatStore.dispatchQuickTask(text) else { return }
        prompt = ""
        confirmation = "已派发到「\(thread.title)」: \(text)"
        onDispatched?()
    }
}

// MARK: - Rows

private struct MenuBarSectionTitle: View {
    let title: String
    let count: Int
    let tint: Color

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)

            Text("\(count)")
                .font(.caption2)
                .fontWeight(.semibold)
                .monospacedDigit()
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .foregroundStyle(count > 0 ? tint : Color.secondary)
                .background((count > 0 ? tint : Color.secondary).opacity(0.15), in: Capsule())
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(count)")
    }
}

private struct MenuBarEmptyRow: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
    }
}

private struct MenuBarRunRow: View {
    let run: RunActivitySnapshot

    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)

            VStack(alignment: .leading, spacing: 1) {
                Text(run.taskTitle)
                    .font(.callout)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text("\(run.agentName) · \(run.currentStep)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(RelativeTimeFormatter.elapsedString(seconds: run.elapsedSeconds))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

private struct MenuBarReviewRow: View {
    let review: PendingReviewSummary
    let onApprove: () -> Void
    let onViewDiff: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(review.issueId)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.orange)

                Text(review.title)
                    .font(.callout)
                    .fontWeight(.medium)
                    .lineLimit(1)
            }

            HStack(spacing: 8) {
                Text("\(review.filesChanged) 个文件")
                    .foregroundStyle(.secondary)
                Text("+\(review.additions)")
                    .foregroundStyle(.green)
                Text("−\(review.deletions)")
                    .foregroundStyle(.red)
                Text(review.threadTitle)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button("查看 Diff", action: onViewDiff)
                    .controlSize(.small)

                Button("批准", action: onApprove)
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.small)
                    .accessibilityIdentifier("menubar-approve-\(review.issueId)")
            }
            .font(.caption)
            .monospacedDigit()
        }
        .padding(10)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

#Preview("MulticaMenuBarView") {
    let stores = PreviewStores()
    MulticaMenuBarView(
        chatStore: stores.chatStore,
        runtimeStore: stores.runtimeStore,
        daemonMonitor: LocalDaemonMonitor()
    )
}
#endif
