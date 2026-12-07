import SwiftUI
import MulticaCore

/// Cross-platform connection & data-source settings panel shared by macOS (`Settings`)
/// and iOS (Settings sheet).
///
/// Supports:
/// - Cloud (`https://api.multica.ai`) preset + custom Self-hosted base URL
/// - Multica PAT (`mul_...`) stored in Keychain only
/// - Optional GitHub PAT for private repository diffs, stored in Keychain only
/// - Structured "测试连接" diagnostics (network vs auth vs JSON schema vs success)
/// - Workspace picker populated from `GET /api/workspaces`
/// - Persistent Mock / Live mode switch
public struct ConnectionSettingsView: View {
    public let coordinator: MulticaSyncCoordinator
    public var onProfilesChanged: (() -> Void)?

    private enum ServerPreset: String, CaseIterable, Identifiable {
        case cloud
        case selfHosted

        var id: String { rawValue }

        var title: String {
            switch self {
            case .cloud: return "Multica Cloud"
            case .selfHosted: return "Self-Hosted"
            }
        }
    }

    @State private var preset: ServerPreset = .cloud
    @State private var baseURLString: String = ServerProfile.defaultCloudBaseURL.absoluteString
    @State private var multicaTokenInput: String = ""
    @State private var hasStoredMulticaToken: Bool = false
    @State private var githubTokenInput: String = ""
    @State private var hasStoredGitHubToken: Bool = false

    @State private var discoveredWorkspaces: [MulticaWorkspace] = []
    @State private var savedProfiles: [ServerProfile] = []
    @State private var selectedWorkspaceSlug: String = ""
    @State private var selectedWorkspaceId: String = ""
    @State private var selectedWorkspaceName: String = ""

    @State private var isTestingConnection: Bool = false
    @State private var connectionTestResult: MulticaConnectionTestResult?
    @State private var statusBanner: (isError: Bool, text: String)?
    @State private var isSaving: Bool = false
    @State private var activeProfileId: UUID?

    public init(
        coordinator: MulticaSyncCoordinator,
        onProfilesChanged: (() -> Void)? = nil
    ) {
        self.coordinator = coordinator
        self.onProfilesChanged = onProfilesChanged
    }

    public var body: some View {
        Form {
            modeSection
            serverSection
            credentialsSection
            connectionTestSection
            workspaceSection
            githubDiffSection
            #if os(iOS)
            iosWebhookInfoSection
            #endif
            actionSection
        }
        .formStyle(.grouped)
        .task {
            await loadExistingConfiguration()
        }
    }

    // MARK: - Sections

    private var modeSection: some View {
        Section("数据源与实时连接") {
            Picker("运行模式", selection: modeBinding) {
                Text("Demo (Mock)").tag(MulticaDataSourceMode.mock)
                Text("Live (真实服务)").tag(MulticaDataSourceMode.live)
            }
            .pickerStyle(.segmented)

            LabeledContent("实时状态") {
                HStack(spacing: 6) {
                    Circle()
                        .fill(connectionTint)
                        .frame(width: 8, height: 8)
                    Text(connectionStatusText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if coordinator.mode == .mock {
                Text("当前处于离线 Mock 演示模式。完成下方服务器地址与 PAT 配置并测试通过后，即可切换到 Live 模式连接真实 Multica 工作区。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Live 模式通过 `/api` REST 与 `/ws` WebSocket（首帧 Token 鉴权）实时同步 Direct Chat、Active/In-Review Issues 与审批流。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var serverSection: some View {
        Section("服务器地址") {
            Picker("部署方式", selection: $preset) {
                ForEach(ServerPreset.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: preset) { _, newValue in
                if newValue == .cloud {
                    baseURLString = ServerProfile.defaultCloudBaseURL.absoluteString
                } else if baseURLString == ServerProfile.defaultCloudBaseURL.absoluteString {
                    baseURLString = ""
                }
            }

            TextField("https://api.multica.ai", text: $baseURLString)
                .font(.body.monospaced())
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
                .disabled(preset == .cloud)

            if preset == .cloud {
                Text("官方 Cloud API 默认地址：`https://api.multica.ai`（REST 前缀 `/api`，WebSocket 路径 `/ws`）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("填写你的自托管 Multica API 根地址，例如 `https://api.multica.example.com` 或含路径前缀的地址。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var credentialsSection: some View {
        Section("Multica 鉴权令牌 (Keychain)") {
            HStack(spacing: 8) {
                SecureField(
                    hasStoredMulticaToken ? "已保存在 Keychain（留空则保持不变）" : "输入 Multica PAT（mul_...）",
                    text: $multicaTokenInput
                )
                .font(.body.monospaced())
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()

                if hasStoredMulticaToken {
                    Button("清除", role: .destructive) {
                        Task { await clearMulticaToken() }
                    }
                    .controlSize(.small)
                }
            }

            HStack(spacing: 6) {
                Image(systemName: hasStoredMulticaToken ? "lock.shield.fill" : "key.fill")
                    .foregroundStyle(hasStoredMulticaToken ? .green : .secondary)
                    .font(.caption)
                Text(
                    hasStoredMulticaToken
                        ? "令牌仅存于系统 Keychain，不会写入偏好设置，也不会通过 WebSocket URL 传递。"
                        : "请在 Multica 设置页生成 Personal Access Token（以 mul_ 开头），令牌仅加密存储在系统 Keychain 中。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var connectionTestSection: some View {
        Section("连通性诊断") {
            HStack(spacing: 10) {
                Button {
                    Task { await runConnectionTest() }
                } label: {
                    Label(isTestingConnection ? "测试中…" : "测试连接", systemImage: "antenna.radiowaves.left.and.right")
                }
                .buttonStyle(.borderedProminent)
                .disabled(isTestingConnection)

                if isTestingConnection {
                    ProgressView()
                        .controlSize(.small)
                }

                Spacer()
            }

            if let result = connectionTestResult {
                ConnectionDiagnosticCard(result: result)
            }
        }
    }

    private var workspaceSection: some View {
        Section("Workspace 选择") {
            if !discoveredWorkspaces.isEmpty {
                Picker("目标 Workspace", selection: $selectedWorkspaceId) {
                    ForEach(discoveredWorkspaces) { ws in
                        Text("\(ws.name) (\(ws.slug))").tag(ws.id)
                    }
                }
                .onChange(of: selectedWorkspaceId) { _, newId in
                    if let matched = discoveredWorkspaces.first(where: { $0.id == newId }) {
                        selectedWorkspaceSlug = matched.slug
                        selectedWorkspaceName = matched.name
                    }
                }
            } else if savedProfiles.count > 1 {
                Picker("已保存的 Workspace", selection: $selectedWorkspaceId) {
                    ForEach(savedProfiles) { profile in
                        Text("\(profile.name) (\(profile.workspaceDisplayLabel ?? profile.workspaceId))")
                            .tag(profile.workspaceId)
                    }
                }
                .onChange(of: selectedWorkspaceId) { _, newId in
                    if let matched = savedProfiles.first(where: { $0.workspaceId == newId }) {
                        selectedWorkspaceSlug = matched.workspaceSlug ?? ""
                        selectedWorkspaceName = matched.name
                        baseURLString = matched.baseURL.absoluteString
                        preset = matched.baseURL.host?.lowercased() == ServerProfile.defaultCloudBaseURL.host?.lowercased()
                            ? .cloud
                            : .selfHosted
                    }
                }
                Text("点击上方「测试连接」可从 `GET /api/workspaces` 发现更多工作区。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !selectedWorkspaceId.isEmpty || !selectedWorkspaceSlug.isEmpty {
                LabeledContent("当前已保存") {
                    Text(selectedWorkspaceSlug.isEmpty ? selectedWorkspaceId : "\(selectedWorkspaceName.isEmpty ? selectedWorkspaceSlug : selectedWorkspaceName) (\(selectedWorkspaceSlug))")
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                }
                Text("点击上方「测试连接」可从 `GET /api/workspaces` 刷新并切换可用 Workspace。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("请先点击「测试连接」验证 Token 并拉取你的 Workspace 列表。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var githubDiffSection: some View {
        Section("GitHub PR Diff（可选）") {
            HStack(spacing: 8) {
                SecureField(
                    hasStoredGitHubToken ? "已保存 GitHub PAT（留空保持不变）" : "可选：GitHub 只读 PAT（ghp_ / github_pat_）",
                    text: $githubTokenInput
                )
                .font(.body.monospaced())
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()

                if hasStoredGitHubToken {
                    Button("清除", role: .destructive) {
                        Task { await clearGitHubToken() }
                    }
                    .controlSize(.small)
                }
            }

            Text("公开仓库 PR 可直接内联查看 unified diff；私有仓库配置只读 GitHub PAT（存入 Keychain）后可内联查看 Diff，未配置时自动展示 PR 摘要、CI 状态与 GitHub 外部链接。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    #if os(iOS)
    private var iosWebhookInfoSection: some View {
        Section("Webhook 触发器") {
            LabeledContent("本机 HTTP 监听") {
                Text("仅 macOS 运行")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            LabeledContent("默认本地模板") {
                Text(coordinator.webhookStore.receiverSettings.endpointTemplateURLString)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Text("在任意 Agent 会话右上角点击「Webhook 触发器」可查看与复制该会话的 Endpoint URL / Token 配置，或直接模拟触发测试负载。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
    #endif

    private var actionSection: some View {
        Section {
            HStack(spacing: 10) {
                Button {
                    Task { await saveAndSwitch(toLive: true) }
                } label: {
                    Label("保存并启用 Live", systemImage: "bolt.horizontal.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSaving || isTestingConnection)

                Button {
                    Task { await saveAndSwitch(toLive: false) }
                } label: {
                    Text("仅保存配置")
                }
                .buttonStyle(.bordered)
                .disabled(isSaving || isTestingConnection)

                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if let banner = statusBanner {
                Label(
                    banner.text,
                    systemImage: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(banner.isError ? .red : .green)
            }
        }
    }

    // MARK: - Bindings & Presentation

    private var modeBinding: Binding<MulticaDataSourceMode> {
        Binding(
            get: { coordinator.mode },
            set: { newMode in
                Task { await handleModeSwitch(to: newMode) }
            }
        )
    }

    private var connectionTint: Color {
        if coordinator.mode == .mock { return .blue }
        switch coordinator.connectionState {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .failed: return .red
        case .disconnected: return .gray
        }
    }

    private var connectionStatusText: String {
        if coordinator.mode == .mock {
            return "Mock 演示模式"
        }
        switch coordinator.connectionState {
        case .connected:
            return "WebSocket 已连接"
        case .connecting:
            return "正在连接 WebSocket…"
        case .reconnecting(let attempt, _):
            return "WebSocket 重连中（第 \(attempt) 次）"
        case .failed(let reason):
            return "连接失败：\(reason)"
        case .disconnected:
            return "未连接"
        }
    }

    // MARK: - Actions

    private func loadExistingConfiguration() async {
        savedProfiles = await coordinator.authManager.listProfiles()
        if let active = await coordinator.authManager.activeProfile() {
            activeProfileId = active.id
            baseURLString = active.baseURL.absoluteString
            preset = (active.baseURL.host?.lowercased() == ServerProfile.defaultCloudBaseURL.host?.lowercased())
                ? .cloud
                : .selfHosted
            selectedWorkspaceId = active.workspaceId
            selectedWorkspaceSlug = active.workspaceSlug ?? ""
            selectedWorkspaceName = active.name

            if let storedToken = try? await coordinator.authManager.token(for: active.id),
               !storedToken.isEmpty {
                hasStoredMulticaToken = true
            } else {
                hasStoredMulticaToken = false
            }
        }

        if let storedGH = try? await coordinator.authManager.githubToken(),
           !storedGH.isEmpty {
            hasStoredGitHubToken = true
        } else {
            hasStoredGitHubToken = false
        }
    }

    private func resolvedURL() -> URL? {
        let trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(string: trimmed)
    }

    private func effectiveMulticaToken() async -> String {
        let typed = multicaTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        if let activeProfileId,
           let stored = try? await coordinator.authManager.token(for: activeProfileId) {
            return stored
        }
        return ""
    }

    private func runConnectionTest() async {
        statusBanner = nil
        guard let url = resolvedURL() else {
            connectionTestResult = .networkUnreachable(
                message: "服务器 URL 无效，请填写完整的 http:// 或 https:// 地址。",
                detail: baseURLString
            )
            return
        }

        isTestingConnection = true
        defer { isTestingConnection = false }

        let token = await effectiveMulticaToken()
        let result = await coordinator.testConnection(baseURL: url, apiToken: token)
        connectionTestResult = result

        if case .success(_, let workspaces) = result {
            discoveredWorkspaces = workspaces
            if let existing = workspaces.first(where: { $0.id == selectedWorkspaceId || $0.slug == selectedWorkspaceSlug }) {
                selectedWorkspaceId = existing.id
                selectedWorkspaceSlug = existing.slug
                selectedWorkspaceName = existing.name
            } else if let first = workspaces.first {
                selectedWorkspaceId = first.id
                selectedWorkspaceSlug = first.slug
                selectedWorkspaceName = first.name
            }
        }
    }

    private func saveAndSwitch(toLive: Bool) async {
        statusBanner = nil
        guard let url = resolvedURL() else {
            statusBanner = (true, "请输入合法的服务器地址（https://...）。")
            return
        }

        let token = await effectiveMulticaToken()
        if toLive && token.isEmpty {
            statusBanner = (true, "启用 Live 模式前请先输入有效的 Multica PAT Token。")
            return
        }

        isSaving = true
        defer { isSaving = false }

        do {
            let trimmedGH = githubTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedGH.isEmpty {
                try await coordinator.authManager.saveGitHubToken(trimmedGH)
                githubTokenInput = ""
                hasStoredGitHubToken = true
            }

            let chosenWorkspace = discoveredWorkspaces.first(where: { $0.id == selectedWorkspaceId })
            let workspaceId = chosenWorkspace?.id ?? selectedWorkspaceId
            let workspaceSlug = chosenWorkspace?.slug ?? (selectedWorkspaceSlug.isEmpty ? nil : selectedWorkspaceSlug)
            let profileName: String
            if let wsName = chosenWorkspace?.name, !wsName.isEmpty {
                profileName = wsName
            } else if !selectedWorkspaceName.isEmpty && !selectedWorkspaceName.contains("(Demo)") {
                profileName = selectedWorkspaceName
            } else {
                profileName = preset == .cloud ? "Multica Cloud" : (url.host ?? "Self-Hosted")
            }

            let existingProfiles = await coordinator.authManager.listProfiles()
            let existingMatch = existingProfiles.first(where: {
                $0.workspaceId == workspaceId && $0.baseURL == url
            })
            let profileId: UUID
            if let existingMatch {
                profileId = existingMatch.id
            } else if let activeProfileId,
                      let active = existingProfiles.first(where: { $0.id == activeProfileId }),
                      active.workspaceId.isEmpty || active.workspaceId == workspaceId {
                profileId = activeProfileId
            } else {
                profileId = UUID()
            }

            let profile = ServerProfile(
                id: profileId,
                name: profileName,
                baseURL: url,
                apiToken: "",
                workspaceId: workspaceId,
                workspaceSlug: workspaceSlug
            )

            let typedToken = multicaTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let tokenToPersist: String? = typedToken.isEmpty ? (token.isEmpty ? nil : token) : typedToken

            if toLive || coordinator.mode == .live {
                try await coordinator.switchProfile(
                    profile,
                    token: tokenToPersist,
                    switchToLive: toLive,
                    reload: true,
                    autoConnectStream: true
                )
                activeProfileId = profile.id
            } else {
                let saved = try await coordinator.authManager.upsertProfile(profile, token: tokenToPersist)
                _ = try await coordinator.authManager.selectActiveProfile(id: saved.id)
                activeProfileId = saved.id
            }

            if !typedToken.isEmpty {
                multicaTokenInput = ""
                hasStoredMulticaToken = true
            }

            // Persist all discovered workspaces as selectable profiles (sharing the same server & token).
            if !discoveredWorkspaces.isEmpty, !token.isEmpty {
                let refreshedProfiles = await coordinator.authManager.listProfiles()
                for ws in discoveredWorkspaces where ws.id != workspaceId {
                    let match = refreshedProfiles.first(where: { $0.workspaceId == ws.id && $0.baseURL == url })
                    let peer = ServerProfile(
                        id: match?.id ?? UUID(),
                        name: ws.name,
                        baseURL: url,
                        apiToken: "",
                        workspaceId: ws.id,
                        workspaceSlug: ws.slug
                    )
                    _ = try? await coordinator.authManager.upsertProfile(peer, token: token)
                }
            }

            savedProfiles = await coordinator.authManager.listProfiles()
            await coordinator.refreshAvailableWorkspaces()
            onProfilesChanged?()
            statusBanner = (
                false,
                toLive
                    ? "已保存配置并切换到 Live 模式（\(profileName)）。"
                    : "配置已保存到 Keychain。"
            )
        } catch {
            statusBanner = (true, "保存失败：\(error.localizedDescription)")
        }
    }

    private func handleModeSwitch(to newMode: MulticaDataSourceMode) async {
        statusBanner = nil
        if newMode == .mock {
            await coordinator.switchMode(to: .mock, reload: true, autoConnectStream: false)
            onProfilesChanged?()
            return
        }

        let token = await effectiveMulticaToken()
        guard let url = resolvedURL(), !token.isEmpty else {
            statusBanner = (true, "请先配置服务器地址与 Multica PAT，并点击「保存并启用 Live」。")
            return
        }

        if await coordinator.authManager.activeProfile() == nil || !multicaTokenInput.isEmpty {
            await saveAndSwitch(toLive: true)
        } else {
            _ = url
            await coordinator.switchMode(to: .live, reload: true, autoConnectStream: true)
            onProfilesChanged?()
        }
    }

    private func clearMulticaToken() async {
        if let activeProfileId {
            try? await coordinator.authManager.deleteToken(for: activeProfileId)
        }
        multicaTokenInput = ""
        hasStoredMulticaToken = false
        if coordinator.mode == .live {
            await coordinator.switchMode(to: .mock, reload: true, autoConnectStream: false)
            onProfilesChanged?()
        }
        statusBanner = (false, "已从 Keychain 清除 Multica PAT，并切回 Mock 模式。")
    }

    private func clearGitHubToken() async {
        try? await coordinator.authManager.deleteGitHubToken()
        githubTokenInput = ""
        hasStoredGitHubToken = false
        statusBanner = (false, "已从 Keychain 清除可选 GitHub PAT。")
    }
}

private struct ConnectionDiagnosticCard: View {
    let result: MulticaConnectionTestResult

    private var tint: Color {
        switch result {
        case .success: return .green
        case .networkUnreachable: return .orange
        case .authenticationFailed: return .red
        case .decodingMismatch: return .orange
        case .serverError: return .red
        }
    }

    private var iconName: String {
        switch result {
        case .success: return "checkmark.circle.fill"
        case .networkUnreachable: return "wifi.exclamationmark"
        case .authenticationFailed: return "key.slash.fill"
        case .decodingMismatch: return "doc.questionmark.fill"
        case .serverError: return "exclamationmark.octagon.fill"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: iconName)
                    .foregroundStyle(tint)
                Text(result.categoryTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
            }

            Text(result.summaryMessage)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)

            if let detail = result.detailMessage, !detail.isEmpty {
                Text(detail)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(tint.opacity(0.3), lineWidth: 1)
        )
    }
}

#Preview("ConnectionSettingsView") {
    ConnectionSettingsView(coordinator: MulticaSyncCoordinator(mode: .mock))
        #if os(macOS)
        .frame(width: 560, height: 640)
        #endif
}
