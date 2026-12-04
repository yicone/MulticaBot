import SwiftUI
import MulticaCore

/// Multiplatform app entry — wires `MulticaSyncCoordinator` (defaulting to deterministic Mock mode)
/// into `MainRootView` and platform scenes.
@main
struct MulticaBotApp: App {
    @State private var coordinator: MulticaSyncCoordinator

    #if os(macOS)
    @State private var daemonMonitor = LocalDaemonMonitor()
    #endif

    init() {
        let mockService = MockMulticaService(stepDelayNanoseconds: 0)
        _coordinator = State(
            initialValue: MulticaSyncCoordinator(
                mode: .mock,
                mockService: mockService
            )
        )
    }

    var body: some Scene {
        #if os(macOS)
        WindowGroup {
            MainRootView(
                chatStore: coordinator.chatStore,
                agentStore: coordinator.agentStore,
                runtimeStore: coordinator.runtimeStore
            )
            .frame(minWidth: 900, minHeight: 600)
        }
        .defaultSize(width: 1200, height: 800)

        MenuBarExtra("Multica", systemImage: "sparkles") {
            MulticaMenuBarView(
                chatStore: coordinator.chatStore,
                runtimeStore: coordinator.runtimeStore
            )
            .task {
                await daemonMonitor.refreshStatus()
            }
        }
        .menuBarExtraStyle(.window)
        #else
        WindowGroup {
            MainRootView(
                chatStore: coordinator.chatStore,
                agentStore: coordinator.agentStore,
                runtimeStore: coordinator.runtimeStore
            )
        }
        #endif
    }
}
