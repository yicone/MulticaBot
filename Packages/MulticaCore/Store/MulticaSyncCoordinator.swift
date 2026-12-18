import Foundation
import Observation

public enum MulticaDataSourceMode: String, Codable, Sendable, Hashable, CaseIterable {
    case mock
    case live

    public var displayLabel: String {
        switch self {
        case .mock:
            return "Mock"
        case .live:
            return "Live"
        }
    }
}

public enum MulticaConnectionState: Sendable, Equatable {
    case disconnected
    case connecting
    case connected
    case reconnecting(attempt: Int, reason: String?)
    case failed(String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

/// Unified `@Observable` coordinator managing Mock vs Live mode switching,
/// Cloud/Self-hosted profile switching, realtime WebSocket event fan-out, and
/// automatic REST catch-up across `ChatStore`, `AgentStore`, and `RuntimeStore`.
@MainActor
@Observable
public final class MulticaSyncCoordinator {
    public private(set) var mode: MulticaDataSourceMode
    public private(set) var connectionState: MulticaConnectionState = .disconnected
    public private(set) var lastStreamErrorMessage: String?
    public private(set) var isSwitchingWorkspace: Bool = false
    public private(set) var availableWorkspaces: [ServerProfile] = []
    public private(set) var activeWorkspaceProfile: ServerProfile?
    public private(set) var isDiscoveringWorkspaces: Bool = false
    public private(set) var workspaceSwitchError: String?

    public let authManager: any AuthManaging
    public let apiClient: MulticaAPIClient
    public let mockService: MockMulticaService
    public let sseStream: any SSEEventStreaming
    public let modePreferenceStore: MulticaModePreferenceStore?

    public let chatStore: ChatStore
    public let agentStore: AgentStore
    public let runtimeStore: RuntimeStore
    public let webhookStore: WebhookStore
    public let pinnedSessionStore: PinnedSessionStore
    public let pinnedSessionNavigator: PinnedSessionNavigator
    public let workspaceSnapshotCache: WorkspaceSnapshotCache

    public var onModeChanged: (@MainActor (MulticaDataSourceMode) -> Void)?

    @ObservationIgnored
    private var streamTask: Task<Void, Never>?
    private var auxiliaryLoadTask: Task<Void, Never>?
    @ObservationIgnored
    private var catchUpTask: Task<Void, Never>?
    @ObservationIgnored
    private var bootstrapTask: Task<Void, Never>?
    public private(set) var hasBootstrapped: Bool = false
    @ObservationIgnored
    private var shouldResumeStreamOnForeground = false
    @ObservationIgnored
    private var didDisconnectForBackground = false
    @ObservationIgnored
    private var isHandlingPinnedOpen = false
    @ObservationIgnored
    internal var foregroundCatchUpTriggerCount: Int = 0
    @ObservationIgnored
    internal var lastSuccessfulSyncAt: Date?
    @ObservationIgnored
    internal var activationRefreshScheduleCount: Int = 0
    @ObservationIgnored
    private var lastActivationArmedAt: Date?
    @ObservationIgnored
    private var activationRefreshTask: Task<Void, Never>?

    public init(
        mode: MulticaDataSourceMode = .mock,
        authManager: any AuthManaging = AuthManager.inMemory(profiles: [MockMulticaService.sampleServerProfile]),
        apiClient: MulticaAPIClient? = nil,
        mockService: MockMulticaService = MockMulticaService(),
        sseStream: (any SSEEventStreaming)? = nil,
        modePreferenceStore: MulticaModePreferenceStore? = nil,
        webhookStore: WebhookStore? = nil,
        pinnedSessionStore: PinnedSessionStore? = nil
    ) {
        let resolvedClient = apiClient ?? MulticaAPIClient(authManager: authManager)
        let resolvedStream = sseStream ?? MulticaWebSocketStream(apiClient: resolvedClient)
        let activeService: any MulticaServiceProtocol = mode == .live ? resolvedClient : mockService

        self.mode = mode
        self.authManager = authManager
        self.apiClient = resolvedClient
        self.mockService = mockService
        self.sseStream = resolvedStream
        self.modePreferenceStore = modePreferenceStore

        self.chatStore = ChatStore(
            service: activeService,
            mode: mode,
            derivedIssueLinkStore: UserDefaultsDerivedIssueLinkStore()
        )
        self.agentStore = AgentStore(service: activeService, mode: mode)
        self.runtimeStore = RuntimeStore(service: activeService, mode: mode)
        self.webhookStore = webhookStore ?? WebhookStore()
        self.pinnedSessionStore = pinnedSessionStore ?? PinnedSessionStore()
        self.pinnedSessionNavigator = PinnedSessionNavigator()
        self.workspaceSnapshotCache = WorkspaceSnapshotCache()

        let agentStoreRef = self.agentStore
        self.chatStore.onAgentStatusChanged = { agentId, status in
            agentStoreRef.updateStatus(status, for: agentId)
        }
        self.chatStore.resolveAgent = { agentId in
            agentStoreRef.agent(withId: agentId)
        }
        let chatStoreRef = self.chatStore
        self.webhookStore.onWakeupAgent = { threadId, formattedPrompt in
            await chatStoreRef.sendPrompt(formattedPrompt, in: threadId)
        }
    }

    /// Loads initial data, restoring persisted `.live` mode only when a valid active profile
    /// and Multica PAT token exist in Keychain; otherwise safely boots into `.mock`.
    ///
    /// Idempotent and coalesced: concurrent callers (e.g. `MainRootView.task` and a background
    /// lock-screen notification action or App Intent) share the same in-flight bootstrap task.
    public func bootstrap() async {
        if hasBootstrapped {
            return
        }
        if let existing = bootstrapTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performBootstrap()
        }
        bootstrapTask = task
        await task.value
        bootstrapTask = nil
    }

    private func performBootstrap() async {
        await refreshAvailableWorkspaces()
        if let store = modePreferenceStore, store.loadPreferredMode() == .live {
            if let profile = try? await authManager.activeProfileWithToken(),
               !profile.apiToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await switchMode(to: .live, reload: true, autoConnectStream: true)
                await discoverRemoteWorkspacesIfNeeded()
                hasBootstrapped = true
                return
            }
            // Fall back safely to Mock if saved preference was Live but credentials are absent.
            store.savePreferredMode(.mock)
        }
        if mode == .mock, let active = activeWorkspaceProfile {
            mockService.setActiveWorkspaceId(active.workspaceId)
        }
        await loadAll()
        if mode == .live {
            await startEventStream()
            await discoverRemoteWorkspacesIfNeeded()
        }
        hasBootstrapped = true
    }

    /// Synchronizes `availableWorkspaces` and `activeWorkspaceProfile` from `authManager`
    /// (falling back to deterministic demo workspaces when in `.mock` mode with no saved profiles).
    public func refreshAvailableWorkspaces() async {
        let stored = await authManager.listProfiles()
        if !stored.isEmpty {
            availableWorkspaces = stored
            let active = await authManager.activeProfile()
            activeWorkspaceProfile = active ?? stored.first
        } else if mode == .mock {
            availableWorkspaces = MockMulticaService.demoServerProfiles
            if let current = activeWorkspaceProfile,
               availableWorkspaces.contains(where: { $0.id == current.id }) {
                activeWorkspaceProfile = current
            } else {
                activeWorkspaceProfile = availableWorkspaces.first
            }
        } else {
            availableWorkspaces = []
            activeWorkspaceProfile = nil
        }
    }

    /// Queries `GET /api/workspaces` for the active Live profile and persists all accessible
    /// workspaces sharing the same server URL & Keychain PAT without duplicating existing IDs.
    @discardableResult
    public func discoverRemoteWorkspaces() async -> [ServerProfile] {
        guard mode == .live else {
            await refreshAvailableWorkspaces()
            return availableWorkspaces
        }
        guard !isDiscoveringWorkspaces else { return availableWorkspaces }

        isDiscoveringWorkspaces = true
        defer { isDiscoveringWorkspaces = false }

        guard let active = try? await authManager.activeProfileWithToken(),
              !active.apiToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            await refreshAvailableWorkspaces()
            return availableWorkspaces
        }

        let result = await apiClient.testConnection(baseURL: active.baseURL, apiToken: active.apiToken)
        guard case .success(_, let workspaces) = result, !workspaces.isEmpty else {
            await refreshAvailableWorkspaces()
            return availableWorkspaces
        }

        let existing = await authManager.listProfiles()
        for ws in workspaces {
            let existingMatch = existing.first(where: {
                $0.baseURL == active.baseURL && (
                    $0.workspaceId == ws.id
                        || (!ws.slug.isEmpty && $0.workspaceSlug?.caseInsensitiveCompare(ws.slug) == .orderedSame)
                )
            })
            let profile = ServerProfile(
                id: existingMatch?.id ?? UUID(),
                name: ws.name.isEmpty ? ws.slug : ws.name,
                baseURL: active.baseURL,
                apiToken: "",
                workspaceId: ws.id,
                workspaceSlug: ws.slug
            )
            _ = try? await authManager.upsertProfile(profile, token: active.apiToken)
        }

        await refreshAvailableWorkspaces()
        return availableWorkspaces
    }

    private func discoverRemoteWorkspacesIfNeeded() async {
        guard mode == .live else { return }
        if availableWorkspaces.count <= 1 {
            _ = await discoverRemoteWorkspaces()
        }
    }

    public func clearWorkspaceSwitchError() {
        workspaceSwitchError = nil
    }

    public func pinnedWorkspaceSnapshot() -> PinnedSessionWorkspaceSnapshot {
        PinnedSessionWorkspaceSnapshot(
            activeWorkspaceId: activeWorkspaceProfile?.workspaceId,
            availableWorkspaceIds: availableWorkspaces.map(\.workspaceId),
            threadIds: chatStore.threads.map(\.id),
            isSwitchingWorkspace: isSwitchingWorkspace || chatStore.isSwitchingWorkspace,
            isLoadingThreads: chatStore.isLoadingThreads,
            isLoading: chatStore.isLoading,
            isHydratingBackgroundThreads: chatStore.isHydratingBackgroundThreads
        )
    }

    /// Refreshes cached pin metadata for the active workspace only.
    public func refreshPinnedSessionMetadata() {
        guard let profile = activeWorkspaceProfile else { return }
        pinnedSessionStore.refreshCachedMetadata(
            threads: chatStore.threads,
            workspaceId: profile.workspaceId,
            workspaceLabel: PinnedSession.workspaceLabel(for: profile),
            resolveAgent: { [agentStore] agentId in
                agentStore.agent(withId: agentId)
            },
            badgeForThread: { [chatStore] thread in
                chatStore.pinnedBadgeSnapshot(for: thread)
            }
        )
    }

    public func unpinSession(_ pin: PinnedSession) {
        pinnedSessionStore.unpin(sessionId: pin.sessionId, workspaceId: pin.workspaceId)
        pinnedSessionNavigator.cancelIfMatches(sessionId: pin.sessionId, workspaceId: pin.workspaceId)
        clearPreferredSelection(for: pin)
    }

    public func togglePinnedSession(for thread: ChatThread) {
        guard let profile = activeWorkspaceProfile, !profile.workspaceId.isEmpty else { return }
        let workspaceId = profile.workspaceId
        if pinnedSessionStore.isPinned(sessionId: thread.id, workspaceId: workspaceId) {
            unpinSession(
                PinnedSession(
                    sessionId: thread.id,
                    workspaceId: workspaceId,
                    workspaceLabel: PinnedSession.workspaceLabel(for: profile),
                    title: thread.title
                )
            )
        } else {
            let resolved = thread.primaryAgent.flatMap { agentStore.agent(withId: $0.id) } ?? thread.primaryAgent
            pinnedSessionStore.pin(
                PinnedSession.capture(
                    thread: thread,
                    workspaceId: workspaceId,
                    workspaceLabel: PinnedSession.workspaceLabel(for: profile),
                    agent: resolved
                )
            )
        }
    }

    /// Opens a pinned session, switching workspaces when the pin belongs elsewhere.
    /// Selection waits until the workspace reload has settled. A missing session or
    /// unavailable workspace becomes `pinnedSessionNavigator.stalePin` instead of a stuck load.
    public func openPinnedSession(_ pin: PinnedSession) async {
        if isHandlingPinnedOpen { return }
        isHandlingPinnedOpen = true
        defer { isHandlingPinnedOpen = false }

        switch pinnedSessionNavigator.beginOpen(pin, snapshot: pinnedWorkspaceSnapshot()) {
        case .select(let sessionId):
            selectPinnedSession(sessionId)
        case .wait:
            break
        case .stale:
            clearPreferredSelection(for: pin)
        case .switchWorkspace(let workspaceId):
            await switchWorkspaceForPinnedSession(pin, workspaceId: workspaceId)
        }
    }

    /// Continues a pin open that was waiting for workspace hydration.
    public func continuePendingPinnedNavigation() async {
        guard pinnedSessionNavigator.hasPending, !isHandlingPinnedOpen else { return }
        guard let pin = pinnedSessionNavigator.activePin else { return }
        switch pinnedSessionNavigator.reconcile(snapshot: pinnedWorkspaceSnapshot()) {
        case .select(let sessionId):
            selectPinnedSession(sessionId)
        case .switchWorkspace:
            await openPinnedSession(pin)
        case .wait, .stale:
            break
        }
    }

    /// Removes the stale pin and clears any pending navigation so the shell cannot stay on a spinner.
    public func unpinStalePinnedSession() {
        guard let pin = pinnedSessionNavigator.takeStalePinForRemoval() else {
            pinnedSessionNavigator.dismissStalePrompt()
            return
        }
        pinnedSessionStore.unpin(sessionId: pin.sessionId, workspaceId: pin.workspaceId)
        clearPreferredSelection(for: pin)
    }

    private func switchWorkspaceForPinnedSession(_ pin: PinnedSession, workspaceId: String) async {
        guard let profile = availableWorkspaces.first(where: { $0.workspaceId == workspaceId }) else {
            failPinnedOpen(pin, reason: .workspaceUnavailable)
            return
        }
        chatStore.preferredSelectionThreadId = pin.sessionId
        do {
            clearWorkspaceSwitchError()
            try await switchProfile(profile, switchToLive: false)
        } catch {
            failPinnedOpen(pin, reason: .switchFailed)
            return
        }
        guard pinnedSessionStore.isPinned(sessionId: pin.sessionId, workspaceId: pin.workspaceId) else {
            pinnedSessionNavigator.cancelIfMatches(sessionId: pin.sessionId, workspaceId: pin.workspaceId)
            clearPreferredSelection(for: pin)
            return
        }
        switch pinnedSessionNavigator.reconcile(snapshot: pinnedWorkspaceSnapshot()) {
        case .select(let sessionId):
            selectPinnedSession(sessionId)
        case .switchWorkspace:
            failPinnedOpen(pin, reason: .switchFailed)
        case .wait:
            break
        case .stale:
            clearPreferredSelection(for: pin)
        }
        refreshPinnedSessionMetadata()
    }

    private func selectPinnedSession(_ sessionId: String) {
        if chatStore.selectedThreadId != sessionId {
            chatStore.selectThread(sessionId)
        }
        pinnedSessionNavigator.noteResolved(sessionId: sessionId)
    }

    private func failPinnedOpen(_ pin: PinnedSession, reason: PinnedSessionStaleReason) {
        clearPreferredSelection(for: pin)
        pinnedSessionNavigator.noteStale(pin, reason: reason)
    }

    private func clearPreferredSelection(for pin: PinnedSession) {
        if chatStore.preferredSelectionThreadId == pin.sessionId {
            chatStore.preferredSelectionThreadId = nil
        }
    }

    public func loadAll() async {
        // Kick off secondary stores (agents + runtimes) concurrently without blocking the
        // primary thread/issue list & active conversation from becoming interactive immediately.
        auxiliaryLoadTask?.cancel()
        let auxTask = Task { @MainActor [weak self] in
            guard let self else { return }
            async let agentsTask: Void = self.agentStore.loadAgents()
            async let runtimesTask: Void = self.runtimeStore.loadRuntimes()
            _ = await (agentsTask, runtimesTask)
            guard !Task.isCancelled else { return }
            self.chatStore.rebindAgentParticipants(using: self.agentStore.agents)
            await self.apiClient.primeCachedAgents(self.agentStore.agents)
            self.refreshPinnedSessionMetadata()
        }
        auxiliaryLoadTask = auxTask
        await chatStore.loadInitialData()
        if mode == .mock {
            await auxTask.value
        }
        refreshPinnedSessionMetadata()
        await continuePendingPinnedNavigation()
        lastSuccessfulSyncAt = Date()
    }

    /// Manual / pull-to-refresh of the current workspace list. Keeps the visible rows,
    /// active selection, and in-memory messages while chats, issues, and badges update.
    /// 「待决策」 stays frozen until both sessions and issues finish fetching.
    public func refreshCurrentWorkspaceLists() async {
        await chatStore.refreshThreadListPreservingSelection()
        refreshPinnedSessionMetadata()
        lastSuccessfulSyncAt = Date()
    }

    /// Renames a Direct Chat session and keeps sidebar, pins, and the open header in sync.
    @discardableResult
    public func renameChatSession(title: String, threadId: String) async -> Bool {
        await chatStore.renameChatSession(
            title: title,
            for: threadId,
            pinnedStore: pinnedSessionStore,
            workspaceId: activeWorkspaceProfile?.workspaceId
        )
    }

    /// Tests connectivity to a candidate Multica server URL and PAT token.
    public func testConnection(baseURL: URL, apiToken: String) async -> MulticaConnectionTestResult {
        await apiClient.testConnection(baseURL: baseURL, apiToken: apiToken)
    }

    /// Switches all stores atomically between `.mock` and `.live` modes.
    public func switchMode(
        to newMode: MulticaDataSourceMode,
        reload: Bool = true,
        autoConnectStream: Bool = true
    ) async {
        let startedOuterSwitch = !isSwitchingWorkspace
        if startedOuterSwitch {
            isSwitchingWorkspace = true
            chatStore.setSwitchingWorkspace(true, clearCachedData: reload)
            if reload {
                agentStore.clearForWorkspaceSwitch()
                runtimeStore.clearForWorkspaceSwitch()
            }
        }
        defer {
            if startedOuterSwitch {
                isSwitchingWorkspace = false
                chatStore.setSwitchingWorkspace(false)
            }
        }

        stopEventStream()
        mode = newMode
        workspaceSwitchError = nil
        modePreferenceStore?.savePreferredMode(newMode)
        lastStreamErrorMessage = nil

        let targetService: any MulticaServiceProtocol = newMode == .live ? apiClient : mockService
        chatStore.setService(targetService, mode: newMode)
        agentStore.setService(targetService, mode: newMode)
        runtimeStore.setService(targetService, mode: newMode)
        onModeChanged?(newMode)

        await refreshAvailableWorkspaces()
        if newMode == .mock, let active = activeWorkspaceProfile {
            mockService.setActiveWorkspaceId(active.workspaceId)
        }

        if reload {
            await loadAll()
        }

        if newMode == .live && autoConnectStream {
            Task { @MainActor [weak self] in
                await self?.startEventStream()
            }
        }
    }

    private func makeDesktopSnapshot(workspaceId: String) -> WorkspaceDesktopSnapshot {
        WorkspaceDesktopSnapshot(
            workspaceId: workspaceId,
            threads: chatStore.threads,
            messagesByThread: chatStore.messagesForWorkspaceSnapshot(),
            selectedThreadId: chatStore.selectedThreadId,
            agents: agentStore.agents,
            runtimes: runtimeStore.runtimes,
            projects: chatStore.projects,
            settledPendingDecisionCount: chatStore.pendingDecisionCount,
            readWatermarks: chatStore.readWatermarks,
            readsProtectedWhileLoading: chatStore.readsProtectedWhileLoading
        )
    }

    /// Saves the workspace being left and restores the target immediately when a snapshot exists.
    private func prepareWorkspaceContent(from leavingWorkspaceId: String?, to targetWorkspaceId: String) async {
        guard leavingWorkspaceId != targetWorkspaceId else { return }
        if let leavingWorkspaceId, !leavingWorkspaceId.isEmpty, !chatStore.threads.isEmpty {
            let label = availableWorkspaces.first(where: { $0.workspaceId == leavingWorkspaceId })
                .map { PinnedSession.workspaceLabel(for: $0) } ?? leavingWorkspaceId
            pinnedSessionStore.refreshCachedMetadata(
                threads: chatStore.threads,
                workspaceId: leavingWorkspaceId,
                workspaceLabel: label,
                resolveAgent: { [agentStore] agentId in
                    agentStore.agent(withId: agentId)
                },
                badgeForThread: { [chatStore] thread in
                    chatStore.pinnedBadgeSnapshot(for: thread)
                }
            )
            workspaceSnapshotCache.save(makeDesktopSnapshot(workspaceId: leavingWorkspaceId))
        }
        let snapshotCache = workspaceSnapshotCache
        let cached = await Task.detached {
            snapshotCache.snapshot(for: targetWorkspaceId)
        }.value
        if let cached {
            let firstPaint = WorkspaceSnapshotHydration.trimmedForFirstPaint(cached)
            chatStore.restoreDesktopSnapshot(firstPaint)
            agentStore.replaceAll(cached.agents)
            runtimeStore.replaceAll(cached.runtimes)
            await Task.yield()
            await apiClient.primeCachedAgents(cached.agents)
            chatStore.restoreDesktopSnapshot(cached)
        } else {
            chatStore.setSwitchingWorkspace(true, clearCachedData: true)
            chatStore.clearReadWatermarks()
            agentStore.clearForWorkspaceSwitch()
            runtimeStore.clearForWorkspaceSwitch()
            await apiClient.invalidateCachedAgents()
        }
    }

    /// Switches the active Cloud or Self-hosted `ServerProfile`, optionally entering `.live` mode.
    /// Works seamlessly in both `.live` (updates Keychain/AuthManager active profile, API headers,
    /// WebSocket connection, and reloads all stores) and `.mock` (switches demo workspace dataset
    /// and reloads all stores).
    public func switchProfile(
        _ profile: ServerProfile,
        token: String? = nil,
        switchToLive: Bool = true,
        reload: Bool = true,
        autoConnectStream: Bool = true
    ) async throws {
        workspaceSwitchError = nil
        let leavingWorkspaceId = activeWorkspaceProfile?.workspaceId
        let targetWillBeLive = switchToLive || mode == .live
        let shouldShowSwitchLoading = reload
        if shouldShowSwitchLoading {
            isSwitchingWorkspace = true
            chatStore.setSwitchingWorkspace(true, clearCachedData: false)
        }
        defer {
            if shouldShowSwitchLoading {
                isSwitchingWorkspace = false
                chatStore.setSwitchingWorkspace(false)
            }
        }

        do {
            let storedProfiles = await authManager.listProfiles()
            let isDemoOnlyProfile = !targetWillBeLive
                && !storedProfiles.contains(where: { $0.id == profile.id })
                && MockMulticaService.demoServerProfiles.contains(where: { $0.id == profile.id })

            var resolvedToken = token
            if targetWillBeLive {
                let existingOwnToken = (try? await authManager.token(for: profile.id))?.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedInputToken = resolvedToken?.trimmingCharacters(in: .whitespacesAndNewlines)
                if (trimmedInputToken == nil || trimmedInputToken?.isEmpty == true),
                   (existingOwnToken == nil || existingOwnToken?.isEmpty == true) {
                    // Reuse token from a peer workspace profile on the same server host when available.
                    for peer in storedProfiles where peer.baseURL == profile.baseURL {
                        if let peerToken = try? await authManager.token(for: peer.id),
                           !peerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            resolvedToken = peerToken
                            break
                        }
                    }
                    let finalToken = resolvedToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if finalToken.isEmpty {
                        throw AuthError.tokenNotFound
                    }
                }
            }

            let saved: ServerProfile
            if isDemoOnlyProfile {
                saved = profile
                activeWorkspaceProfile = profile
            } else {
                saved = try await authManager.upsertProfile(profile, token: resolvedToken)
                _ = try await authManager.selectActiveProfile(id: saved.id)
                activeWorkspaceProfile = saved
            }

            if reload {
                await prepareWorkspaceContent(from: leavingWorkspaceId, to: saved.workspaceId)
            }

            if switchToLive {
                await switchMode(to: .live, reload: reload, autoConnectStream: autoConnectStream)
            } else if mode == .live {
                stopEventStream()
                await refreshAvailableWorkspaces()
                if reload {
                    await loadAll()
                }
                if autoConnectStream {
                    await startEventStream(for: saved)
                }
            } else {
                mockService.setActiveWorkspaceId(saved.workspaceId)
                await refreshAvailableWorkspaces()
                if isDemoOnlyProfile {
                    activeWorkspaceProfile = saved
                }
                if reload {
                    await loadAll()
                }
            }
        } catch {
            workspaceSwitchError = error.localizedDescription
            throw error
        }
    }

    /// Starts consuming realtime events for the active (or specified) `ServerProfile`.
    public func startEventStream(
        for explicitProfile: ServerProfile? = nil,
        threadId: String? = nil
    ) async {
        stopEventStream()

        guard mode == .live else {
            connectionState = .disconnected
            return
        }

        let resolvedProfile: ServerProfile?
        if let explicitProfile {
            resolvedProfile = explicitProfile
        } else {
            resolvedProfile = await authManager.activeProfile()
        }

        guard let profile = resolvedProfile else {
            connectionState = .failed(MulticaAPIError.noActiveProfile.localizedDescription)
            lastStreamErrorMessage = MulticaAPIError.noActiveProfile.localizedDescription
            return
        }

        lastStreamErrorMessage = nil
        connectionState = .connecting
        chatStore.setConnectionState(.connecting)

        let stream = sseStream.events(for: profile, threadId: threadId)
        streamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                for try await event in stream {
                    if Task.isCancelled { break }
                    self.applySSEEvent(event)
                }
                if !Task.isCancelled && self.connectionState != .disconnected {
                    self.connectionState = .disconnected
                    self.chatStore.setConnectionState(.disconnected)
                }
            } catch let error where error.isCancellationError {
                self.connectionState = .disconnected
                self.chatStore.setConnectionState(.disconnected)
            } catch {
                let message = error.localizedDescription
                self.lastStreamErrorMessage = message
                self.connectionState = .failed(message)
                self.chatStore.setConnectionState(.failed(message))
            }
        }
    }

    public func stopEventStream() {
        streamTask?.cancel()
        streamTask = nil
        catchUpTask?.cancel()
        catchUpTask = nil
        connectionState = .disconnected
        chatStore.setConnectionState(.disconnected)
    }

    /// Reclaims in-memory caches and inactive thread histories under system memory pressure.
    public func handleMemoryPressure(aggressive: Bool = true) {
        chatStore.trimMemory(
            keepingActiveThreadId: chatStore.selectedThreadId,
            aggressive: aggressive
        )
        URLCache.shared.removeAllCachedResponses()
    }

    /// Pauses background WebSocket churn and trims inactive caches when iOS backgrounds the app.
    public func handleDidEnterBackground() {
        if mode == .live && (streamTask != nil || connectionState != .disconnected) {
            shouldResumeStreamOnForeground = true
            didDisconnectForBackground = true
            stopEventStream()
        }
        handleMemoryPressure(aggressive: false)
    }

    /// Resumes the live WebSocket stream when returning to the foreground, and triggers REST
    /// catch-up when recovering from a background disconnect (because a freshly created
    /// WebSocket stream resets `hasConnectedBefore = false` and would otherwise skip catch-up).
    public func handleDidBecomeActive() async {
        guard mode == .live else { return }
        let wasBackgroundDisconnected = didDisconnectForBackground
        let needsReconnect = shouldResumeStreamOnForeground
            || wasBackgroundDisconnected
            || (streamTask == nil && connectionState == .disconnected)
        shouldResumeStreamOnForeground = false
        didDisconnectForBackground = false
        if needsReconnect {
            await startEventStream()
            if wasBackgroundDisconnected {
                foregroundCatchUpTriggerCount += 1
                scheduleCatchUpRefresh(reason: "foreground_resume")
                return
            }
        }
        handleDesktopDidBecomeActive()
    }

    /// App-switch / window-key refresh. Never reads disk or diffs the workspace on the
    /// calling turn. A refresh is scheduled only after the debounce, and skipped when a
    /// sync already landed inside the cooldown.
    public func handleDesktopDidBecomeActive(now: Date = Date()) {
        guard hasBootstrapped, mode == .live else { return }
        let started = DesktopPerfLog.begin("window-activation")
        defer { DesktopPerfLog.end("window-activation", started, thresholdMilliseconds: 4) }
        guard ActivationRefreshGate.shouldStartRefresh(
            lastSyncAt: lastSuccessfulSyncAt,
            lastArmedAt: lastActivationArmedAt,
            now: now,
            force: false
        ) else { return }
        lastActivationArmedAt = now
        activationRefreshScheduleCount += 1
        activationRefreshTask?.cancel()
        activationRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: ActivationRefreshGate.debounce)
            guard let self, !Task.isCancelled, self.mode == .live else { return }
            guard ActivationRefreshGate.shouldStartRefresh(
                lastSyncAt: self.lastSuccessfulSyncAt,
                lastArmedAt: nil,
                now: Date(),
                force: false
            ) else { return }
            await self.loadAll()
        }
    }

    /// Applies a single realtime event across all managed stores.
    public func applySSEEvent(_ event: MulticaSSEEvent) {
        switch event {
        case .connected:
            connectionState = .connected
            lastStreamErrorMessage = nil
        case .reconnecting(let attempt, _, _, let reason):
            connectionState = .reconnecting(attempt: attempt, reason: reason)
        case .disconnected(let reason):
            if let reason, !reason.isEmpty {
                connectionState = .failed(reason)
                lastStreamErrorMessage = reason
            } else {
                connectionState = .disconnected
            }
        case .syncRefreshRequested(let reason):
            scheduleCatchUpRefresh(reason: reason)
        default:
            break
        }

        chatStore.applySSEEvent(event)
        agentStore.applySSEEvent(event)
        runtimeStore.applySSEEvent(event)
    }

    private func scheduleCatchUpRefresh(reason: String) {
        guard mode == .live else { return }
        _ = reason
        catchUpTask?.cancel()
        catchUpTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Coalesce rapid bursts of WS events before pulling REST catch-up.
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, self.mode == .live else { return }
            await self.loadAll()
        }
    }
}
