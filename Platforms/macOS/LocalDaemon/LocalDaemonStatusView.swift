#if os(macOS)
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

    @State private var pendingConfirmation: LocalDaemonAction?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(monitor.status.tint)
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 0) {
                    Text("本机 Daemon · \(monitor.status.localizedLabel)")
                        .font(.caption)
                        .fontWeight(.medium)
                    Text(detail)
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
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

            if monitor.status == .notInstalled {
                Text("未找到 multica 命令行工具")
            }

            Divider()

            Button {
                Task { await monitor.refreshStatus() }
            } label: {
                Label("刷新状态", systemImage: "arrow.clockwise")
            }

            if monitor.isDryRunControl {
                Divider()
                Text("Mock 模式: 控制命令仅演练，不会执行")
            }
        } label: {
            Image(systemName: "power")
                .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(monitor.runningAction != nil)
        .help("Daemon 控制")
        .accessibilityLabel("Daemon 控制")
        .accessibilityIdentifier("local-daemon-control")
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
            if let instance = snapshot.primary, let lastActivity = instance.lastActivity {
                return "上次活动 \(RelativeTimeFormatter.string(from: lastActivity))"
            }
            return "已安装，未运行"
        case .notInstalled:
            return "此 Mac 未安装 multica"
        case .unknown:
            return "正在检测…"
        }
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

        if let report = monitor.lastReport {
            Label(report.message, systemImage: report.succeeded ? "checkmark.circle" : "exclamationmark.triangle")
                .font(.caption2)
                .foregroundStyle(report.succeeded ? Color.secondary : Color.orange)
                .lineLimit(2)
                .accessibilityIdentifier("local-daemon-report")
        }
    }
}

/// Sidebar footer on macOS: the local daemon, plus the workspace's online runtime count.
struct LocalDaemonSidebarFooter: View {
    let runtimeStore: RuntimeStore

    @Environment(LocalDaemonMonitor.self) private var monitor: LocalDaemonMonitor?

    var body: some View {
        if let monitor {
            VStack(spacing: 0) {
                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    LocalDaemonStatusView(monitor: monitor, style: .footer)

                    Text("工作区 Runtime \(runtimeStore.onlineRuntimeCount)/\(runtimeStore.runtimes.count) 在线")
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.leading, 16)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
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
