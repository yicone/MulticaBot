#if os(macOS)
import AppKit
import MulticaCore
import SwiftUI

/// macOS Settings view (`⌘,`) combining:
/// 1. Server, Keychain PAT, connection diagnostics, Workspace picker, and Mock/Live switching
/// 2. Local `multica` CLI, `~/.multica` config directory state, daemon controls, and setup guidance
struct MacSettingsView: View {
    let coordinator: MulticaSyncCoordinator
    let daemonMonitor: LocalDaemonMonitor
    var onProfilesChanged: (() -> Void)?

    @State private var pendingConfirmation: LocalDaemonAction?
    @State private var didCopyCommand = false
    @State private var webhookPortInput = ""
    @State private var webhookPortError: String?
    @State private var didCopyWebhookURL = false

    init(
        coordinator: MulticaSyncCoordinator = MulticaSyncCoordinator(mode: .mock),
        daemonMonitor: LocalDaemonMonitor,
        onProfilesChanged: (() -> Void)? = nil
    ) {
        self.coordinator = coordinator
        self.daemonMonitor = daemonMonitor
        self.onProfilesChanged = onProfilesChanged
        _webhookPortInput = State(initialValue: String(coordinator.webhookStore.receiverSettings.port))
    }

    var body: some View {
        TabView {
            ConnectionSettingsView(
                coordinator: coordinator,
                onProfilesChanged: onProfilesChanged
            )
            .tabItem {
                Label("服务器与连接", systemImage: "network")
            }

            localDaemonSettingsTab
                .tabItem {
                    Label("本机 Daemon", systemImage: "cpu")
                }

            webhookReceiverSettingsTab
                .tabItem {
                    Label("Webhook 接收器", systemImage: "bolt.horizontal.circle")
                }
        }
        .frame(width: 600, height: 640)
    }

    private var webhookReceiverSettingsTab: some View {
        let webhookStore = coordinator.webhookStore

        return Form {
            Section("本机 HTTP Webhook 接收器") {
                Toggle(
                    "启用本机回环 HTTP 监听",
                    isOn: Binding(
                        get: { webhookStore.receiverSettings.isEnabled },
                        set: { webhookStore.setReceiverEnabled($0) }
                    )
                )

                LabeledContent("运行状态") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(webhookStatusColor(webhookStore.serverStatus))
                            .frame(width: 8, height: 8)
                        Text(webhookStore.serverStatus.localizedLabel)
                            .fontWeight(.medium)
                    }
                }

                if let error = webhookStore.lastServerError, !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .help(error)
                }

                LabeledContent("监听地址") {
                    Text(WebhookReceiverSettings.defaultHost)
                        .font(.body.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                HStack(spacing: 8) {
                    TextField("端口（1024–65535）", text: $webhookPortInput)
                        .font(.body.monospaced())
                        .frame(width: 140)
                        .onSubmit(applyWebhookPort)

                    Button("应用端口", action: applyWebhookPort)
                        .buttonStyle(.bordered)

                    Spacer()

                    if webhookStore.receiverSettings.isEnabled {
                        Button {
                            webhookStore.restartServer()
                        } label: {
                            Label("重启监听", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                    }
                }

                if let webhookPortError {
                    Text(webhookPortError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Text("仅绑定到本机回环地址 127.0.0.1，通过 Bearer Token 或 ?token= 验证每个会话的专属密钥后，自动唤醒对应 Agent 会话。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Endpoint 地址模板") {
                HStack(spacing: 8) {
                    Text(webhookStore.receiverSettings.endpointTemplateURLString)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)

                    Spacer(minLength: 8)

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(
                            webhookStore.receiverSettings.endpointTemplateURLString,
                            forType: .string
                        )
                        didCopyWebhookURL = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            didCopyWebhookURL = false
                        }
                    } label: {
                        Label(
                            didCopyWebhookURL ? "已复制" : "复制模板",
                            systemImage: didCopyWebhookURL ? "checkmark" : "doc.on.doc"
                        )
                        .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                LabeledContent("已启用会话数") {
                    Text("\(webhookStore.enabledSessionCount) / \(webhookStore.configsBySessionId.count)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                Text("在任意 Agent 会话右上角点击「Webhook 触发器」即可启用该会话、复制完整 URL / curl 命令或发送测试 Payload。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            webhookPortInput = String(webhookStore.receiverSettings.port)
        }
    }

    private func webhookStatusColor(_ status: WebhookServerStatus) -> Color {
        switch status {
        case .running: return .green
        case .starting: return .orange
        case .failed: return .red
        case .stopped: return .gray
        }
    }

    private func applyWebhookPort() {
        guard let parsed = WebhookReceiverSettings.validatedPort(from: webhookPortInput) else {
            webhookPortError = "请输入 \(WebhookReceiverSettings.minPort)–\(WebhookReceiverSettings.maxPort) 之间的有效端口号。"
            return
        }
        webhookPortError = nil
        webhookPortInput = String(parsed)
        coordinator.webhookStore.setReceiverPort(parsed)
    }

    private var localDaemonSettingsTab: some View {
        Form {
            daemonStatusSection
            environmentSection

            if let guidance = daemonMonitor.guidance {
                guidanceSection(guidance)
            }
        }
        .formStyle(.grouped)
        .onAppear { daemonMonitor.startPolling() }
        .onDisappear { daemonMonitor.stopPolling() }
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

    // MARK: - Sections

    private var daemonStatusSection: some View {
        Section("本机 Daemon") {
            LabeledContent("运行状态") {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusIndicatorColor)
                        .frame(width: 8, height: 8)
                    Text(daemonMonitor.status.localizedLabel)
                        .fontWeight(.medium)
                }
            }

            if let instance = daemonMonitor.snapshot?.primary {
                LabeledContent("Profile") {
                    Text(instance.displayName)
                        .textSelection(.enabled)
                }

                if let pid = instance.pid, instance.isRunning {
                    LabeledContent("进程与端口") {
                        Text(processSummary(for: instance, pid: pid))
                            .monospacedDigit()
                            .textSelection(.enabled)
                    }
                }
            }

            LabeledContent("当前模式") {
                Text(daemonMonitor.isDryRunControl ? "\(coordinator.mode.displayLabel)（控制命令仅演练）" : coordinator.mode.displayLabel)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                ForEach(daemonMonitor.availableActions, id: \.self) { action in
                    Button {
                        request(action)
                    } label: {
                        Label(action.localizedLabel, systemImage: action.systemImage)
                    }
                    .disabled(daemonMonitor.runningAction != nil)
                }

                Spacer()

                if daemonMonitor.runningAction != nil || daemonMonitor.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                }

                Button {
                    Task { await daemonMonitor.refreshStatus() }
                } label: {
                    Label("刷新状态", systemImage: "arrow.clockwise")
                }
                .disabled(daemonMonitor.isRefreshing)
            }

            if let report = daemonMonitor.lastReport {
                Label(
                    report.message,
                    systemImage: report.succeeded ? "checkmark.circle" : "exclamationmark.triangle"
                )
                .font(.caption)
                .foregroundStyle(report.succeeded ? Color.secondary : Color.orange)
                .textSelection(.enabled)
            }
        }
    }

    private var environmentSection: some View {
        let diagnostics = daemonMonitor.snapshot?.diagnostics

        return Section("本机环境与配置目录") {
            LabeledContent("multica CLI") {
                if let cliPath = diagnostics?.cliPath {
                    VStack(alignment: .trailing, spacing: 2) {
                        Label("已检测到", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(cliPath)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                } else if diagnostics != nil {
                    Label("未找到可执行文件", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                } else {
                    Text("正在检测…")
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent("配置目录") {
                if let diagnostics {
                    VStack(alignment: .trailing, spacing: 4) {
                        if diagnostics.configDirectoryExists {
                            Label("已就绪", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else {
                            Label("目录不存在", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }

                        HStack(spacing: 6) {
                            Text(diagnostics.displayConfigDirectoryPath())
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)

                            if diagnostics.configDirectoryExists {
                                Button("在 Finder 中显示") {
                                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: diagnostics.configDirectoryPath)
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                            }
                        }
                    }
                } else {
                    Text("正在检测…")
                        .foregroundStyle(.secondary)
                }
            }

            Text("macOS App Sandbox 已关闭，应用可直接读取 ~/.multica 状态文件并在 Live 模式下管理本机 multica daemon。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func guidanceSection(_ guidance: LocalDaemonGuidance) -> some View {
        Section("配置指引") {
            VStack(alignment: .leading, spacing: 10) {
                Label(guidance.title, systemImage: "wrench.and.screwdriver.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)

                Text(guidance.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(guidance.steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .top, spacing: 6) {
                            Text("\(index + 1).")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(step)
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                HStack(spacing: 8) {
                    Text(guidance.suggestedCommand)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 8)

                    Button {
                        copyCommand(guidance.suggestedCommand)
                    } label: {
                        Label(didCopyCommand ? "已复制" : "复制命令", systemImage: didCopyCommand ? "checkmark" : "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Helpers

    private var statusIndicatorColor: Color {
        if daemonMonitor.setupIssue != nil && daemonMonitor.status != .running {
            return .orange
        }
        return daemonMonitor.status.tint
    }

    private func processSummary(for instance: LocalDaemonInstance, pid: Int32) -> String {
        var parts = ["PID \(pid)"]
        if let port = instance.port {
            parts.append("端口 \(port)")
        }
        if let version = instance.health?.cliVersion {
            parts.append("v\(version)")
        }
        if let uptime = instance.health?.uptime {
            parts.append("已运行 \(uptime)")
        }
        return parts.joined(separator: " · ")
    }

    private func request(_ action: LocalDaemonAction) {
        if action == .start || daemonMonitor.isDryRunControl {
            run(action)
        } else {
            pendingConfirmation = action
        }
    }

    private func run(_ action: LocalDaemonAction) {
        Task { await daemonMonitor.perform(action) }
    }

    private var confirmationTitle: String {
        guard let pendingConfirmation else { return "" }
        return "\(pendingConfirmation.localizedLabel)本机 multica daemon？"
    }

    private func copyCommand(_ command: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        didCopyCommand = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            didCopyCommand = false
        }
    }
}

#Preview("MacSettingsView") {
    MacSettingsView(
        coordinator: MulticaSyncCoordinator(mode: .mock),
        daemonMonitor: LocalDaemonMonitor()
    )
}
#endif
