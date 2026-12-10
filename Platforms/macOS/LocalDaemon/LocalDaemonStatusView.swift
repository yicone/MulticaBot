#if os(macOS)
import AppKit
import SwiftUI
import MulticaCore

/// Local `multica` daemon status with start / restart / stop controls (SPEC.md §5.2).
/// Shown as the sidebar footer and as a card in the menu bar popover.
struct LocalDaemonStatusView: View {
    enum Style {
        /// One compact row for the sidebar footer.
        case footer
        /// Adds the profile line and the last control result.
        case card
    }

    let monitor: LocalDaemonMonitor
    var style: Style = .footer

    @Environment(\.openSettings) private var openSettings
    @State private var pendingConfirmation: LocalDaemonAction?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusIndicatorTint)
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 0) {
                    Text("本机 Daemon · \(statusTitle)")
                        .font(.caption)
                        .fontWeight(.medium)
                    Text(detail)
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(monitor.setupIssue != nil && monitor.status != .running ? Color.orange : Color.secondary)
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)

                Spacer(minLength: 4)

                if monitor.runningAction != nil || (monitor.isRefreshing && monitor.snapshot == nil) {
                    ProgressView()
                        .controlSize(.small)
                }

                controlMenu
            }

            if style == .footer, let guidance = monitor.guidance {
                footerGuidanceRow(guidance)
            }

            if style == .card {
                cardDetails
            }
        }
        .accessibilityIdentifier("local-daemon-status")
        .onAppear { monitor.startPolling() }
        .onDisappear { monitor.stopPolling() }
        .confirmationDialog(
            confirmationTitle,
            isPresented: Binding(
                get: { pendingConfirmation != nil },
                set: { if !$0 { pendingConfirmation = nil } }
            ),
            presenting: pendingConfirmation
        ) { action in
            Button(action.localizedLabel, role: action == .stop ? .destructive : nil) {
                run(action)
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("正在执行的任务会被中断。")
        }
    }

    // MARK: - Controls

    private var controlMenu: some View {
        Menu {
            ForEach(monitor.availableActions, id: \.self) { action in
                Button {
                    request(action)
                } label: {
                    Label(action.localizedLabel, systemImage: action.systemImage)
                }
            }

            if let guidance = monitor.guidance {
                Text(guidance.title)
                Button {
                    openDaemonSettings()
                } label: {
                    Label("查看配置指引…", systemImage: "wrench.and.screwdriver")
                }
            }

            Divider()

            Button {
                Task { await monitor.refreshStatus() }
            } label: {
                Label("刷新状态", systemImage: "arrow.clockwise")
            }

            Button {
                openDaemonSettings()
            } label: {
                Label("本机 Daemon 设置…", systemImage: "gearshape")
            }

            if monitor.isDryRunControl {
                Divider()
                Text("Mock 模式: 控制命令仅演练，不会执行")
            }
        } label: {
            Image(systemName: monitor.setupIssue != nil && monitor.status != .running ? "exclamationmark.triangle" : "power")
                .font(.caption)
                .foregroundStyle(monitor.setupIssue != nil && monitor.status != .running ? Color.orange : Color.primary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(monitor.runningAction != nil)
        .help(monitor.guidance?.title ?? "Daemon 控制")
        .accessibilityLabel("Daemon 控制")
        .accessibilityIdentifier("local-daemon-control")
    }

    private func openDaemonSettings() {
        MacPlatformServices.ensureRegularActivation(bringToFront: true)
        openSettings()
    }

    private func request(_ action: LocalDaemonAction) {
        // Starting is harmless; stopping or restarting a real daemon interrupts its tasks.
        if action == .start || monitor.isDryRunControl {
            run(action)
        } else {
            pendingConfirmation = action
        }
    }

    private func run(_ action: LocalDaemonAction) {
        Task { await monitor.perform(action) }
    }

    private var confirmationTitle: String {
        guard let pendingConfirmation else { return "" }
        return "\(pendingConfirmation.localizedLabel)本机 multica daemon？"
    }

    // MARK: - Text

    private var statusIndicatorTint: Color {
        if monitor.setupIssue != nil && monitor.status != .running {
            return .orange
        }
        return monitor.status.tint
    }

    private var statusTitle: String {
        if monitor.status == .stopped, monitor.setupIssue == .missingConfigDirectory {
            return "未初始化"
        }
        return monitor.status.localizedLabel
    }

    private var detail: String {
        guard let snapshot = monitor.snapshot else { return "正在检测…" }

        switch snapshot.status {
        case .running:
            guard let instance = snapshot.primary else { return "" }
            var parts: [String] = []
            if let pid = instance.pid {
                parts.append("PID \(pid)")
            }
            if let port = instance.port {
                parts.append("端口 \(port)")
            }
            // The sidebar footer only has room for the process and port.
            if style == .card {
                if let version = instance.health?.cliVersion {
                    parts.append("v\(version)")
                }
                if let running = instance.health?.runningTaskCount {
                    parts.append("\(running) 个任务")
                }
            }
            return parts.joined(separator: " · ")
        case .stopped:
            if let guidance = snapshot.guidance {
                return guidance.footerSummary
            }
            if let instance = snapshot.primary, let lastActivity = instance.lastActivity {
                return "上次活动 \(RelativeTimeFormatter.string(from: lastActivity))"
            }
            return "已安装，未运行"
        case .notInstalled:
            return snapshot.guidance?.footerSummary ?? "此 Mac 未安装 multica"
        case .unknown:
            return "正在检测…"
        }
    }

    private func footerGuidanceRow(_ guidance: LocalDaemonGuidance) -> some View {
        HStack(spacing: 6) {
            Text(guidance.suggestedCommand)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            Button("配置指引") {
                openDaemonSettings()
            }
            .buttonStyle(.link)
            .font(.caption2)
            .accessibilityIdentifier("local-daemon-open-settings")
        }
        .padding(.leading, 16)
    }

    @ViewBuilder
    private var cardDetails: some View {
        if let instance = monitor.snapshot?.primary {
            let agents = instance.health?.agents?.count
            Text(
                [
                    "Profile: \(instance.displayName)",
                    instance.health?.uptime.map { "已运行 \($0)" },
                    agents.map { "\($0) 个 Agent" },
                ]
                .compactMap { $0 }
                .joined(separator: " · ")
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }

        if let guidance = monitor.guidance {
            VStack(alignment: .leading, spacing: 4) {
                Text(guidance.explanation)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    Text(guidance.suggestedCommand)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 4)

                    Button("打开设置") {
                        openDaemonSettings()
                    }
                    .buttonStyle(.link)
                    .font(.caption2)
                }
            }
            .padding(8)
            .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityIdentifier("local-daemon-guidance-card")
        }

        if let report = monitor.lastReport {
            Label(report.message, systemImage: report.succeeded ? "checkmark.circle" : "exclamationmark.triangle")
                .font(.caption2)
                .foregroundStyle(report.succeeded ? Color.secondary : Color.orange)
                .lineLimit(2)
                .accessibilityIdentifier("local-daemon-report")
        }
    }
}

/// Sidebar footer on macOS: the local daemon, live Webhook receiver status, plus workspace runtime count.
struct LocalDaemonSidebarFooter: View {
    let runtimeStore: RuntimeStore

    @Environment(LocalDaemonMonitor.self) private var monitor: LocalDaemonMonitor?
    @Environment(WebhookStore.self) private var webhookStore: WebhookStore?
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        if let monitor {
            VStack(spacing: 0) {
                Divider()

                VStack(alignment: .leading, spacing: 5) {
                    LocalDaemonStatusView(monitor: monitor, style: .footer)

                    if let webhookStore {
                        webhookStatusRow(webhookStore)
                    }

                    Text("工作区 Runtime \(runtimeStore.onlineRuntimeCount)/\(runtimeStore.runtimes.count) 在线")
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.leading, 16)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .background(.bar)
        }
    }

    private func webhookStatusRow(_ webhookStore: WebhookStore) -> some View {
        let errorDetail = webhookStore.serverStatus.errorMessage ?? webhookStore.lastServerError
        let hasError = errorDetail != nil
        let tooltipText = webhookHelpText(for: webhookStore, errorDetail: errorDetail)

        return HStack(alignment: hasError ? .top : .center, spacing: 8) {
            Circle()
                .fill(webhookTint(for: webhookStore.serverStatus))
                .frame(width: 8, height: 8)
                .padding(.top, hasError ? 3 : 0)

            Text(webhookSummaryText(for: webhookStore))
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(hasError ? Color.red : Color.secondary)
                .lineLimit(hasError ? nil : 1)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .help(tooltipText)

            Spacer(minLength: 4)

            Menu {
                if webhookStore.receiverSettings.isEnabled {
                    Button {
                        webhookStore.setReceiverEnabled(false)
                    } label: {
                        Label("停止 Webhook 接收器", systemImage: "stop.fill")
                    }
                    Button {
                        webhookStore.restartServer()
                    } label: {
                        Label("重启监听", systemImage: "arrow.clockwise")
                    }
                } else {
                    Button {
                        webhookStore.setReceiverEnabled(true)
                    } label: {
                        Label("启动 Webhook 接收器", systemImage: "play.fill")
                    }
                }

                Divider()

                Button {
                    MacPlatformServices.ensureRegularActivation(bringToFront: true)
                    openSettings()
                } label: {
                    Label("Webhook 接收器设置…", systemImage: "gearshape")
                }
            } label: {
                Image(systemName: "bolt.horizontal.circle")
                    .font(.caption2)
                    .foregroundStyle(webhookStore.serverStatus.isRunning ? Color.accentColor : Color.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(tooltipText)
        }
        .help(tooltipText)
    }

    private func webhookHelpText(for webhookStore: WebhookStore, errorDetail: String?) -> String {
        if let errorDetail, !errorDetail.isEmpty {
            return "本机 Webhook 接收器异常（端口 \(webhookStore.receiverSettings.port)）：\n\(errorDetail)\n\n可点击右侧按钮选择「重启监听」，或在设置中更换监听端口。"
        }
        switch webhookStore.serverStatus {
        case .running(let port):
            return "本机 Webhook 接收器运行中：http://127.0.0.1:\(port)"
        case .starting:
            return "本机 Webhook 接收器正在启动（127.0.0.1:\(webhookStore.receiverSettings.port)）…"
        case .stopped:
            return "本机 Webhook 接收器已停止"
        case .failed(let message):
            return "本机 Webhook 接收器异常：\n\(message)"
        }
    }

    private func webhookTint(for status: WebhookServerStatus) -> Color {
        switch status {
        case .running: return .green
        case .starting: return .orange
        case .failed: return .red
        case .stopped: return .gray
        }
    }

    private func webhookSummaryText(for webhookStore: WebhookStore) -> String {
        switch webhookStore.serverStatus {
        case .running(let port):
            return "Webhook · 127.0.0.1:\(port)"
        case .starting:
            return "Webhook · 启动中…"
        case .stopped:
            return "Webhook · 已停止"
        case .failed(let message):
            return "Webhook · 异常（\(message)）"
        }
    }
}

extension LocalDaemonStatus {
    var localizedLabel: String {
        switch self {
        case .running: return "运行中"
        case .stopped: return "已停止"
        case .notInstalled: return "未安装"
        case .unknown: return "检测中"
        }
    }

    var tint: Color {
        switch self {
        case .running: return .green
        case .stopped: return .orange
        case .notInstalled, .unknown: return .gray
        }
    }
}

extension LocalDaemonAction {
    var localizedLabel: String {
        switch self {
        case .start: return "启动"
        case .restart: return "重启"
        case .stop: return "停止"
        }
    }

    var systemImage: String {
        switch self {
        case .start: return "play.fill"
        case .restart: return "arrow.clockwise.circle"
        case .stop: return "stop.fill"
        }
    }
}

#Preview("LocalDaemonStatusView") {
    let monitor = LocalDaemonMonitor()
    VStack(spacing: 16) {
        LocalDaemonStatusView(monitor: monitor, style: .footer)
        LocalDaemonStatusView(monitor: monitor, style: .card)
    }
    .padding()
    .frame(width: 320)
}
#endif
