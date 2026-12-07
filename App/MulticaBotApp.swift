import SwiftUI
import MulticaCore

/// Multiplatform app entry — wires `MulticaSyncCoordinator` (backed by Keychain `AuthManager.live()`
/// and persistent Mock/Live preference, defaulting safely to Mock when unconfigured) into
/// `MainRootView` and platform scenes.
@main
struct MulticaBotApp: App {
    @State private var coordinator: MulticaSyncCoordinator
    @State private var workspaceProfiles: [ServerProfile] = []
    @State private var activeWorkspaceId: UUID?

    #if os(macOS)
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    @State private var platform: MacPlatformServices
    #elseif os(iOS)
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
        _platform = State(initialValue: IOSPlatformServices(chatStore: coordinator.chatStore))
        #endif
    }

    /// `MULTICABOT_MOCK_STEP_DELAY_MS` stretches the mock run, so that surfaces which follow a
    /// run from outside the app (Live Activity, menu bar) can be watched step by step.
    private static var mockStepDelayNanoseconds: UInt64 {
        let override = ProcessInfo.processInfo.environment["MULTICABOT_MOCK_STEP_DELAY_MS"].flatMap(UInt64.init)
        return min(override ?? 700, 60_000) * 1_000_000
    }

    /// Fallback demo profiles shown in the sidebar workspace switcher when in Mock mode and
    /// no real profiles have been saved yet.
    private static let demoProfiles: [ServerProfile] = [
        MockMulticaService.sampleServerProfile,
        ServerProfile.selfHosted(
            name: "Self-hosted (Demo)",
            baseURL: URL(string: "https://multica.example.internal") ?? ServerProfile.defaultCloudBaseURL,
            workspaceId: "ws-demo-selfhosted"
        ),
    ]

    var body: some Scene {
        #if os(macOS)
        // No root min-width frame: the Inspector column is added on top of the root's minimum,
        // so column minimums live in `DesktopSplitShell` instead.
        WindowGroup(id: MulticaMenuBarView.mainWindowId) {
            rootView
                .environment(platform.daemonMonitor)
                .environment(coordinator.webhookStore)
        }
        .defaultSize(width: 1200, height: 800)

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
                    Task { await refreshWorkspaces() }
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
                activeProfileId: activeWorkspaceId ?? effectiveWorkspaceProfiles.first?.id,
                onSelect: selectWorkspace
            ),
            localRuntimeId: coordinator.mode == .mock ? MockMulticaService.sampleRuntimes.first?.id : nil,
            onProfilesChanged: {
                Task { await refreshWorkspaces() }
            }
        )
        .task {
            await coordinator.bootstrap()
            await refreshWorkspaces()
        }
    }

    private var effectiveWorkspaceProfiles: [ServerProfile] {
        if !workspaceProfiles.isEmpty {
            return workspaceProfiles
        }
        return coordinator.mode == .mock ? Self.demoProfiles : []
    }

    private func refreshWorkspaces() async {
        workspaceProfiles = await coordinator.authManager.listProfiles()
        activeWorkspaceId = await coordinator.authManager.activeProfile()?.id
    }

    private func selectWorkspace(_ profile: ServerProfile) {
        Task {
            // Only persist real saved profiles; ignore demo placeholder switches in Mock mode.
            let stored = await coordinator.authManager.listProfiles()
            if stored.contains(where: { $0.id == profile.id }) {
                activeWorkspaceId = profile.id
                try? await coordinator.switchProfile(profile, switchToLive: false)
                await refreshWorkspaces()
            } else {
                activeWorkspaceId = profile.id
            }
        }
    }
}
