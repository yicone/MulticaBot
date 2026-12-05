import SwiftUI
import MulticaCore

/// Multiplatform app entry — wires `MulticaSyncCoordinator` (defaulting to deterministic Mock mode)
/// into `MainRootView` and platform scenes.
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
        let coordinator = MulticaSyncCoordinator(
            mode: .mock,
            authManager: AuthManager.inMemory(profiles: Self.demoProfiles),
            mockService: mockService
        )
        _coordinator = State(initialValue: coordinator)

        #if os(macOS)
        _platform = State(
            initialValue: MacPlatformServices(
                chatStore: coordinator.chatStore,
                isMockMode: coordinator.mode == .mock
            )
        )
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

    /// Demo workspaces for the sidebar switcher. Mock mode serves one dataset, so switching
    /// only changes the active profile until Live mode is enabled.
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
        }
        .defaultSize(width: 1200, height: 800)

        MenuBarExtra {
            MulticaMenuBarView(
                chatStore: coordinator.chatStore,
                runtimeStore: coordinator.runtimeStore,
                daemonMonitor: platform.daemonMonitor
            )
        } label: {
            MulticaMenuBarLabel(chatStore: coordinator.chatStore)
        }
        .menuBarExtraStyle(.window)

        Settings {
            MacSettingsView(
                daemonMonitor: platform.daemonMonitor,
                mode: coordinator.mode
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
            workspace: WorkspaceSwitcherModel(
                profiles: workspaceProfiles,
                activeProfileId: activeWorkspaceId,
                onSelect: selectWorkspace
            ),
            localRuntimeId: coordinator.mode == .mock ? MockMulticaService.sampleRuntimes.first?.id : nil
        )
        .task {
            await refreshWorkspaces()
        }
    }

    private func refreshWorkspaces() async {
        workspaceProfiles = await coordinator.authManager.listProfiles()
        activeWorkspaceId = await coordinator.authManager.activeProfile()?.id
    }

    private func selectWorkspace(_ profile: ServerProfile) {
        Task {
            // Stays in the current data source mode; Live mode reloads and reconnects.
            try? await coordinator.switchProfile(profile, switchToLive: false)
            await refreshWorkspaces()
        }
    }
}
