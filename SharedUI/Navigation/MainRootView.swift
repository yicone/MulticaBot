import SwiftUI
import MulticaCore
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Responsive navigation shell (SPEC.md §4.1).
///
/// - iOS compact: three bottom tabs + status pill + Settings sheet (`MobileTabShell`).
/// - iOS regular (iPad): same tabs, Chats becomes a sidebar + conversation split.
/// - macOS: sidebar + chat + collapsible Inspector (`DesktopSplitShell`).
public struct MainRootView: View {
    public let chatStore: ChatStore
    public let agentStore: AgentStore
    public let runtimeStore: RuntimeStore
    public let coordinator: MulticaSyncCoordinator?

    private let workspace: WorkspaceSwitcherModel
    private let localRuntimeId: String?
    private let onProfilesChanged: (() -> Void)?

    @State private var router = MainShellRouter()
    @State private var appLauncher = MulticaAppLauncher()
    @State private var copiedLinkToastVisible = false
    @State private var copiedLinkToastTask: Task<Void, Never>?
    @State private var fallbackWebhookStore = WebhookStore(persistence: InMemoryWebhookConfigStore(), allowsLocalServer: false)
    @State private var handledPinResolutionID: UUID?

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    #endif

    /// - Parameters:
    ///   - coordinator: Optional sync coordinator for Settings & Live/Mock switching (iOS Settings sheet).
    ///   - workspace: Profiles and switch action for the sidebar workspace switcher.
    ///   - localRuntimeId: Runtime hosted on this machine, for the sidebar footer. When nil
    ///     the footer falls back to matching runtime hostnames against this host's name.
    public init(
        chatStore: ChatStore,
        agentStore: AgentStore,
        runtimeStore: RuntimeStore,
        coordinator: MulticaSyncCoordinator? = nil,
        workspace: WorkspaceSwitcherModel = WorkspaceSwitcherModel(),
        localRuntimeId: String? = nil,
        onProfilesChanged: (() -> Void)? = nil
    ) {
        self.chatStore = chatStore
        self.agentStore = agentStore
        self.runtimeStore = runtimeStore
        self.coordinator = coordinator
        self.workspace = workspace
        self.localRuntimeId = localRuntimeId
        self.onProfilesChanged = onProfilesChanged
    }

    public var body: some View {
        shell
            .environment(coordinator?.webhookStore ?? fallbackWebhookStore)
            #if os(macOS)
            .environment(\.agentHoverCardContext, hoverCardContext)
            .onReceive(NotificationCenter.default.publisher(for: .multicaNewAgentSession)) { _ in
                router.presentNewSessionSheet()
            }
            .onReceive(NotificationCenter.default.publisher(for: .multicaFindInConversation)) { _ in
                router.requestConversationSearch()
            }
            #endif
            .observeDesktopActivation(coordinator)
            .environment(\.multicaOpenAction, openInMulticaAction)
            .modifier(MainRootConversationUXModifier(
                profile: workspace.activeProfile,
                toastVisible: copiedLinkToastVisible,
                onRename: renameSessionFromRoot,
                onPresentCopiedToast: showCopiedLinkToast,
                onRefreshLists: refreshListsFromRoot
            ))
            .multicaAppLaunchAlerts(launcher: appLauncher)
            .sheet(isPresented: $router.isShowingNewSessionSheet) {
                NewAgentSessionSheet(
                    chatStore: chatStore,
                    agentStore: agentStore,
                    router: router
                )
            }
            .onChange(of: workspace.activeProfileId) { oldId, newId in
                guard oldId != newId else { return }
                resetNavigationForWorkspaceSwitch()
            }
            .onChange(of: chatStore.isSwitchingWorkspace) { _, isSwitching in
                if isSwitching {
                    resetNavigationForWorkspaceSwitch()
                }
            }
            .task {
                // When coordinator is managed by `MulticaBotApp`, `coordinator.bootstrap()` handles initial load.
                if coordinator == nil {
                    if chatStore.threads.isEmpty {
                        await chatStore.loadInitialData()
                    }
                    if agentStore.agents.isEmpty {
                        await agentStore.loadAgents()
                    }
                    if runtimeStore.runtimes.isEmpty {
                        await runtimeStore.loadRuntimes()
                    }
                }
                consumeDeepLink()
                consumePinnedNavigation()
            }
            .onChange(of: ShellDeepLinkCenter.shared.pendingRequest) {
                consumeDeepLink()
            }
            .onChange(of: chatStore.threads.count) {
                consumeDeepLink()
                consumePinnedNavigation()
            }
            .onChange(of: chatStore.summaryRevision) {
                consumeDeepLink()
                coordinator?.refreshPinnedSessionMetadata()
                consumePinnedNavigation()
            }
            .onChange(of: chatStore.isHydratingBackgroundThreads) {
                consumeDeepLink()
                consumePinnedNavigation()
            }
            .onChange(of: chatStore.isSwitchingWorkspace) {
                consumeDeepLink()
                consumePinnedNavigation()
            }
            .environment(\.multicaImageRequestBuilder, imageRequestBuilder)
            .onOpenURL { url in
                if let link = ShellDeepLink(url: url) {
                    ShellDeepLinkCenter.shared.open(link)
                }
            }
            #if os(iOS)
            .onChange(of: scenePhase) { _, newPhase in
                switch newPhase {
                case .background:
                    // On quick app switches, only evict heavy bitmap images; keep lightweight
                    // text/Markdown caches warm to avoid cold-parse jank on foreground return.
                    MarkdownImageCache.shared.clearAll()
                    coordinator?.handleDidEnterBackground()
                case .active:
                    Task {
                        await coordinator?.handleDidBecomeActive()
                    }
                default:
                    break
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                purgeSharedUICaches()
                coordinator?.handleMemoryPressure(aggressive: true)
            }
            #endif
    }

    #if os(iOS)
    private func purgeSharedUICaches() {
        MessageRenderCache.shared.clearAll()
        InlineMarkdown.clearAll()
        AgentAvatarImageCache.shared.clearAll()
        MarkdownImageCache.shared.clearAll()
    }
    #endif

    private func renameSessionFromRoot(threadId: String, title: String) async -> Bool {
        if let coordinator {
            return await coordinator.renameChatSession(title: title, threadId: threadId)
        }
        return await chatStore.renameChatSession(title: title, for: threadId)
    }

    private func refreshListsFromRoot() async {
        if let coordinator {
            await coordinator.refreshCurrentWorkspaceLists()
        } else {
            await chatStore.refreshThreadListPreservingSelection()
        }
    }

    private func showCopiedLinkToast() {
        copiedLinkToastTask?.cancel()
        withAnimation(.snappy(duration: 0.18)) {
            copiedLinkToastVisible = true
        }
        copiedLinkToastTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1400))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.18)) {
                copiedLinkToastVisible = false
            }
        }
    }

    private func resetNavigationForWorkspaceSwitch() {
        if !router.chatPath.isEmpty {
            router.chatPath = []
        }
        if router.isShowingPendingDecisions {
            router.isShowingPendingDecisions = false
        }
    }

    /// A link that arrives before the first load or before background hydration finishes
    /// stays pending until `router.open` actually resolves and opens it. If the link names a
    /// different workspace, switch to that workspace first and keep the link pending.
    private func consumeDeepLink() {
        guard !chatStore.isSwitchingWorkspace,
              let request = ShellDeepLinkCenter.shared.peek() else { return }

        if let targetWorkspaceId = request.link.targetWorkspaceId,
           !targetWorkspaceId.isEmpty,
           let coordinator,
           coordinator.activeWorkspaceProfile?.workspaceId != targetWorkspaceId {
            if let matchingProfile = coordinator.availableWorkspaces.first(where: { $0.workspaceId == targetWorkspaceId }) {
                Task {
                    coordinator.clearWorkspaceSwitchError()
                    _ = try? await coordinator.switchProfile(matchingProfile, switchToLive: false)
                }
                return
            }
        }

        guard !chatStore.threads.isEmpty else { return }
        if router.open(request.link, chatStore: chatStore) {
            ShellDeepLinkCenter.shared.markConsumed(id: request.id)
        }
    }

    /// Finishes a pin open after workspace hydration. A stale pin stays on the fallback
    /// banner instead of pushing a thread that is not loaded.
    private func consumePinnedNavigation() {
        guard let coordinator, !chatStore.isSwitchingWorkspace else { return }
        Task { @MainActor in
            await coordinator.continuePendingPinnedNavigation()
            guard !chatStore.isSwitchingWorkspace,
                  coordinator.pinnedSessionNavigator.stalePin == nil,
                  let resolution = coordinator.pinnedSessionNavigator.lastResolution,
                  handledPinResolutionID != resolution.id,
                  chatStore.selectedThreadId == resolution.sessionId,
                  chatStore.threads.contains(where: { $0.id == resolution.sessionId })
            else { return }
            handledPinResolutionID = resolution.id
            router.openThread(resolution.sessionId, in: chatStore)
        }
    }

    private var pinnedSidebarModel: PinnedSessionSidebarModel? {
        guard let coordinator else { return nil }
        return PinnedSessionSidebarModel(
            store: coordinator.pinnedSessionStore,
            navigator: coordinator.pinnedSessionNavigator,
            activeWorkspaceId: coordinator.activeWorkspaceProfile?.workspaceId,
            selectedThreadId: chatStore.selectedThreadId,
            onOpen: { pin in
                Task {
                    await coordinator.openPinnedSession(pin)
                    consumePinnedNavigation()
                }
            },
            onToggleThread: { thread in
                coordinator.togglePinnedSession(for: thread)
            },
            onUnpin: { pin in
                coordinator.unpinSession(pin)
            },
            onUnpinStale: {
                coordinator.unpinStalePinnedSession()
            },
            onDismissStale: {
                coordinator.pinnedSessionNavigator.dismissStalePrompt()
            }
        )
    }

    private var imageRequestBuilder: (@Sendable (String) async -> URLRequest?)? {
        guard let client = coordinator?.apiClient else { return nil }
        return { urlString in
            await client.authenticatedImageRequest(for: urlString)
        }
    }

    private var openInMulticaAction: MulticaOpenAction {
        let profile = workspace.activeProfile
        return MulticaOpenAction(
            isDesktopAppInstalled: appLauncher.isDesktopAppInstalled
        ) { target, preferWeb in
            appLauncher.open(target, profile: profile, preferWeb: preferWeb)
        }
    }

    #if os(macOS)
    private var hoverCardContext: AgentHoverCardContext {
        AgentHoverCardContext(
            runtimeName: { agent in
                guard !agent.runtimeId.isEmpty else { return nil }
                return runtimeStore.runtimes.first { $0.id == agent.runtimeId }?.hostname
            },
            runtimeStatus: { agent in
                guard !agent.runtimeId.isEmpty else { return nil }
                return runtimeStore.runtimes.first { $0.id == agent.runtimeId }?.status
            },
            directThreadId: { agent in
                chatStore.threads.first { thread in
                    thread.kind == .directChat && thread.primaryAgent?.id == agent.id
                }?.id ?? chatStore.threads.first { thread in
                    thread.participants.contains { $0.id == agent.id }
                }?.id
            },
            openAgentChat: { agent in
                let targetId = chatStore.threads.first { thread in
                    thread.kind == .directChat && thread.primaryAgent?.id == agent.id
                }?.id ?? chatStore.threads.first { thread in
                    thread.participants.contains { $0.id == agent.id }
                }?.id
                if let targetId {
                    router.openThread(targetId, in: chatStore)
                }
            }
        )
    }
    #endif

    @ViewBuilder
    private var shell: some View {
        #if os(iOS)
        MobileTabShell(
            chatStore: chatStore,
            agentStore: agentStore,
            runtimeStore: runtimeStore,
            coordinator: coordinator,
            router: router,
            workspace: workspace,
            localRuntimeId: localRuntimeId,
            isCompact: horizontalSizeClass == .compact,
            onProfilesChanged: onProfilesChanged,
            pinnedSessions: pinnedSidebarModel
        )
        #elseif os(macOS)
        DesktopSplitShell(
            chatStore: chatStore,
            agentStore: agentStore,
            runtimeStore: runtimeStore,
            router: router,
            workspace: workspace,
            localRuntimeId: localRuntimeId,
            pinnedSessions: pinnedSidebarModel
        )
        #endif
    }
}

private extension View {
    /// Activation refresh lives outside `MainRootView.body` so the shell modifier
    /// chain stays type-checkable. The coordinator itself debounces and cools down.
    @ViewBuilder
    func observeDesktopActivation(_ coordinator: MulticaSyncCoordinator?) -> some View {
        #if os(macOS)
        self
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                coordinator?.handleDesktopDidBecomeActive()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                coordinator?.handleDesktopDidBecomeActive()
            }
        #else
        self
        #endif
    }
}

/// Isolates rename, copy-link toast, and manual list refresh from `MainRootView.body`
/// so the root expression stays type-checkable.
private struct MainRootConversationUXModifier: ViewModifier {
    let profile: ServerProfile?
    let toastVisible: Bool
    let onRename: @MainActor (String, String) async -> Bool
    let onPresentCopiedToast: @MainActor () -> Void
    let onRefreshLists: @MainActor () async -> Void

    func body(content: Content) -> some View {
        content
            .environment(\.multicaActiveProfile, profile)
            .environment(\.renameChatSessionAction, onRename)
            .environment(\.presentCopiedLinkToast, onPresentCopiedToast)
            .environment(\.manualThreadListRefresh, onRefreshLists)
            .overlay(alignment: .bottom) {
                if toastVisible {
                    Text("已复制链接")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.bottom, 24)
                        .transition(.opacity)
                }
            }
            #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: .multicaRefreshThreadList)) { _ in
                Task { await onRefreshLists() }
            }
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
