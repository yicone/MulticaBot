import SwiftUI
import MulticaCore

/// Multiplatform app entry — wires `MulticaSyncCoordinator` (backed by Keychain `AuthManager.live()`
/// and persistent Mock/Live preference, defaulting safely to Mock when unconfigured) into
/// `MainRootView` and platform scenes.
@main
struct MulticaBotApp: App {
    @State private var coordinator: MulticaSyncCoordinator

    #if os(macOS)
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    @State private var platform: MacPlatformServices
    #elseif os(iOS)
    @UIApplicationDelegateAdaptor(MulticaIOSAppDelegate.self) private var appDelegate
    @State private var platform: IOSPlatformServices
    #endif

    init() {
        // A visible step delay so streaming replies and run pill updates can be watched in Mock mode.
        let mockService = MockMulticaService(stepDelayNanoseconds: Self.mockStepDelayNanoseconds)
        let authManager = AuthManager.live()
        let modeStore = MulticaModePreferenceStore()
        let coordinator = MulticaSyncCoordinator(
            mode: .mock,
            authManager: authManager,
            mockService: mockService,
            modePreferenceStore: modeStore
        )
        _coordinator = State(initialValue: coordinator)

        #if os(macOS)
        let macPlatform = MacPlatformServices(
            chatStore: coordinator.chatStore,
            webhookStore: coordinator.webhookStore,
            isMockMode: coordinator.mode == .mock
        )
        coordinator.onModeChanged = { newMode in
            macPlatform.daemonMonitor.setController(
                LocalDaemonMonitor.controller(isMockMode: newMode == .mock)
            )
        }
        _platform = State(initialValue: macPlatform)
        #elseif os(iOS)
        let iosPlatform = IOSPlatformServices.shared(
            chatStore: coordinator.chatStore,
            ensureBootstrapped: { await coordinator.bootstrap() },
            activeWorkspaceId: { coordinator.activeWorkspaceProfile?.workspaceId }
        )
        _platform = State(initialValue: iosPlatform)
        #endif
    }

    /// `MULTICABOT_MOCK_STEP_DELAY_MS` stretches the mock run, so that surfaces which follow a
    /// run from outside the app (Live Activity, menu bar) can be watched step by step.
    private static var mockStepDelayNanoseconds: UInt64 {
        let override = ProcessInfo.processInfo.environment["MULTICABOT_MOCK_STEP_DELAY_MS"].flatMap(UInt64.init)
        return min(override ?? 700, 60_000) * 1_000_000
    }

    var body: some Scene {
        #if os(macOS)
        // No root min-width frame: the Inspector column is added on top of the root's minimum,
        // so column minimums live in `DesktopSplitShell` instead.
        WindowGroup(id: MulticaMenuBarView.mainWindowId) {
            rootView
                .environment(platform.daemonMonitor)
                .environment(coordinator.webhookStore)
                .frame(
                    minWidth: WindowFrameClampPolicy.minWidth,
                    minHeight: WindowFrameClampPolicy.minHeight
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MainWindowFrameClampView())
        }
        .defaultSize(
            width: WindowFrameClampPolicy.defaultWidth,
            height: WindowFrameClampPolicy.defaultHeight
        )
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建 Agent 会话") {
                    NotificationCenter.default.post(name: .multicaNewAgentSession, object: nil)
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            CommandGroup(after: .textEditing) {
                Button("在会话中搜索…") {
                    NotificationCenter.default.post(name: .multicaFindInConversation, object: nil)
                }
                .keyboardShortcut("f", modifiers: .command)
            }
            CommandGroup(after: .toolbar) {
                Button("刷新会话列表") {
                    NotificationCenter.default.post(name: .multicaRefreshThreadList, object: nil)
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }

        MenuBarExtra {
            MulticaMenuBarView(
                chatStore: coordinator.chatStore,
                runtimeStore: coordinator.runtimeStore,
                daemonMonitor: platform.daemonMonitor
            )
            .environment(coordinator.webhookStore)
        } label: {
            MulticaMenuBarLabel(chatStore: coordinator.chatStore)
        }
        .menuBarExtraStyle(.window)

        Settings {
            MacSettingsView(
                coordinator: coordinator,
                daemonMonitor: platform.daemonMonitor,
                onProfilesChanged: {
                    Task { await coordinator.refreshAvailableWorkspaces() }
                }
            )
        }
        #else
        WindowGroup {
            rootView
                .task {
                    await platform.didShowInterface()
                }
        }
        #endif
    }

    private var rootView: some View {
        MainRootView(
            chatStore: coordinator.chatStore,
            agentStore: coordinator.agentStore,
            runtimeStore: coordinator.runtimeStore,
            coordinator: coordinator,
            workspace: WorkspaceSwitcherModel(
                profiles: effectiveWorkspaceProfiles,
                activeProfileId: coordinator.activeWorkspaceProfile?.id ?? effectiveWorkspaceProfiles.first?.id,
                isDiscovering: coordinator.isDiscoveringWorkspaces,
                errorMessage: coordinator.workspaceSwitchError,
                onRefresh: coordinator.mode == .live ? {
                    Task { await coordinator.discoverRemoteWorkspaces() }
                } : nil,
                onSelect: selectWorkspace
            ),
            localRuntimeId: coordinator.mode == .mock ? coordinator.runtimeStore.runtimes.first?.id : nil,
            onProfilesChanged: {
                Task { await coordinator.refreshAvailableWorkspaces() }
            }
        )
        .task {
            await coordinator.bootstrap()
        }
    }

    private var effectiveWorkspaceProfiles: [ServerProfile] {
        if !coordinator.availableWorkspaces.isEmpty {
            return coordinator.availableWorkspaces
        }
        return coordinator.mode == .mock ? MockMulticaService.demoServerProfiles : []
    }

    private func selectWorkspace(_ profile: ServerProfile) {
        Task {
            coordinator.clearWorkspaceSwitchError()
            _ = try? await coordinator.switchProfile(profile, switchToLive: false)
        }
    }
}
