import SwiftUI
import MulticaCore

/// Step 1 multiplatform app entry — wires mock stores into `MainRootView`.
@main
struct MulticaBotApp: App {
    @State private var chatStore: ChatStore
    @State private var agentStore: AgentStore
    @State private var runtimeStore: RuntimeStore

    #if os(macOS)
    @State private var daemonMonitor = LocalDaemonMonitor()
    #endif

    init() {
        let service = MockMulticaService(stepDelayNanoseconds: 0)
        _chatStore = State(initialValue: ChatStore(service: service))
        _agentStore = State(initialValue: AgentStore(service: service))
        _runtimeStore = State(initialValue: RuntimeStore(service: service))
    }

    var body: some Scene {
        #if os(macOS)
        WindowGroup {
            MainRootView(
                chatStore: chatStore,
                agentStore: agentStore,
                runtimeStore: runtimeStore
            )
            .frame(minWidth: 900, minHeight: 600)
        }
        .defaultSize(width: 1200, height: 800)

        MenuBarExtra("Multica", systemImage: "sparkles") {
            MulticaMenuBarView(chatStore: chatStore, runtimeStore: runtimeStore)
                .task {
                    await daemonMonitor.refreshStatus()
                }
        }
        .menuBarExtraStyle(.window)
        #else
        WindowGroup {
            MainRootView(
                chatStore: chatStore,
                agentStore: agentStore,
                runtimeStore: runtimeStore
            )
        }
        #endif
    }
}
