import SwiftUI
import MulticaCore

/// Responsive navigation shell (SPEC.md §4.1).
///
/// - iOS compact: three bottom tabs + status pill (`MobileTabShell`).
/// - iOS regular (iPad): same tabs, Chats becomes a sidebar + conversation split.
/// - macOS: sidebar + chat + collapsible Inspector (`DesktopSplitShell`).
public struct MainRootView: View {
    public let chatStore: ChatStore
    public let agentStore: AgentStore
    public let runtimeStore: RuntimeStore

    private let workspace: WorkspaceSwitcherModel
    private let localRuntimeId: String?

    @State private var router = MainShellRouter()

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    /// - Parameters:
    ///   - workspace: Profiles and switch action for the sidebar workspace switcher.
    ///   - localRuntimeId: Runtime hosted on this machine, for the sidebar footer. When nil
    ///     the footer falls back to matching runtime hostnames against this host's name.
    public init(
        chatStore: ChatStore,
        agentStore: AgentStore,
        runtimeStore: RuntimeStore,
        workspace: WorkspaceSwitcherModel = WorkspaceSwitcherModel(),
        localRuntimeId: String? = nil
    ) {
        self.chatStore = chatStore
        self.agentStore = agentStore
        self.runtimeStore = runtimeStore
        self.workspace = workspace
        self.localRuntimeId = localRuntimeId
    }

    public var body: some View {
        shell
            .task {
                if chatStore.threads.isEmpty {
                    await chatStore.loadInitialData()
                }
                if agentStore.agents.isEmpty {
                    await agentStore.loadAgents()
                }
                if runtimeStore.runtimes.isEmpty {
                    await runtimeStore.loadRuntimes()
                }
                consumeDeepLink()
            }
            .onChange(of: ShellDeepLinkCenter.shared.pending) {
                consumeDeepLink()
            }
            .onOpenURL { url in
                if let link = ShellDeepLink(url: url) {
                    ShellDeepLinkCenter.shared.open(link)
                }
            }
    }

    /// A link that arrives before the first load stays pending until the load finishes.
    private func consumeDeepLink() {
        guard !chatStore.threads.isEmpty, let link = ShellDeepLinkCenter.shared.take() else { return }
        router.open(link, chatStore: chatStore)
    }

    @ViewBuilder
    private var shell: some View {
        #if os(iOS)
        MobileTabShell(
            chatStore: chatStore,
            agentStore: agentStore,
            runtimeStore: runtimeStore,
            router: router,
            workspace: workspace,
            localRuntimeId: localRuntimeId,
            isCompact: horizontalSizeClass == .compact
        )
        #elseif os(macOS)
        DesktopSplitShell(
            chatStore: chatStore,
            agentStore: agentStore,
            runtimeStore: runtimeStore,
            router: router,
            workspace: workspace,
            localRuntimeId: localRuntimeId
        )
        #endif
    }
}

#Preview("MainRootView") {
    let stores = PreviewStores()
    MainRootView(
        chatStore: stores.chatStore,
        agentStore: stores.agentStore,
        runtimeStore: stores.runtimeStore,
        workspace: WorkspaceSwitcherModel(
            profiles: [MockMulticaService.sampleServerProfile],
            activeProfileId: MockMulticaService.sampleServerProfile.id
        ),
        localRuntimeId: MockMulticaService.sampleRuntimes.first?.id
    )
    #if os(macOS)
    .frame(minWidth: 1100, minHeight: 680)
    #endif
}
