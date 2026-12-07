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

    public let authManager: any AuthManaging
    public let apiClient: MulticaAPIClient
    public let mockService: MockMulticaService
    public let sseStream: any SSEEventStreaming
    public let modePreferenceStore: MulticaModePreferenceStore?

    public let chatStore: ChatStore
    public let agentStore: AgentStore
    public let runtimeStore: RuntimeStore
    public let webhookStore: WebhookStore

    public var onModeChanged: (@MainActor (MulticaDataSourceMode) -> Void)?

    @ObservationIgnored
    private var streamTask: Task<Void, Never>?
    @ObservationIgnored
    private var catchUpTask: Task<Void, Never>?

    public init(
        mode: MulticaDataSourceMode = .mock,
        authManager: any AuthManaging = AuthManager.inMemory(profiles: [MockMulticaService.sampleServerProfile]),
        apiClient: MulticaAPIClient? = nil,
        mockService: MockMulticaService = MockMulticaService(),
        sseStream: (any SSEEventStreaming)? = nil,
        modePreferenceStore: MulticaModePreferenceStore? = nil,
        webhookStore: WebhookStore? = nil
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
    public func bootstrap() async {
        if let store = modePreferenceStore, store.loadPreferredMode() == .live {
            if let profile = try? await authManager.activeProfileWithToken(),
               !profile.apiToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await switchMode(to: .live, reload: true, autoConnectStream: true)
                return
            }
            // Fall back safely to Mock if saved preference was Live but credentials are absent.
            store.savePreferredMode(.mock)
        }
        await loadAll()
        if mode == .live {
            await startEventStream()
        }
    }

    public func loadAll() async {
        async let agentsTask: Void = agentStore.loadAgents()
        async let runtimesTask: Void = runtimeStore.loadRuntimes()
        _ = await (agentsTask, runtimesTask)
        await chatStore.loadInitialData()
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
        }
        defer {
            if startedOuterSwitch {
                isSwitchingWorkspace = false
                chatStore.setSwitchingWorkspace(false)
            }
        }

        stopEventStream()
        mode = newMode
        modePreferenceStore?.savePreferredMode(newMode)
        lastStreamErrorMessage = nil

        let targetService: any MulticaServiceProtocol = newMode == .live ? apiClient : mockService
        chatStore.setService(targetService, mode: newMode)
        agentStore.setService(targetService, mode: newMode)
        runtimeStore.setService(targetService, mode: newMode)
        onModeChanged?(newMode)

        if reload {
            await loadAll()
        }

        if newMode == .live && autoConnectStream {
            await startEventStream()
        }
    }

    /// Switches the active Cloud or Self-hosted `ServerProfile`, optionally entering `.live` mode.
    public func switchProfile(
        _ profile: ServerProfile,
        token: String? = nil,
        switchToLive: Bool = true,
        reload: Bool = true,
        autoConnectStream: Bool = true
    ) async throws {
        let shouldShowSwitchLoading = (switchToLive || mode == .live) && reload
        if shouldShowSwitchLoading {
            isSwitchingWorkspace = true
            chatStore.setSwitchingWorkspace(true, clearCachedData: true)
        }
        defer {
            if shouldShowSwitchLoading {
                isSwitchingWorkspace = false
                chatStore.setSwitchingWorkspace(false)
            }
        }

        let saved = try await authManager.upsertProfile(profile, token: token)
        _ = try await authManager.selectActiveProfile(id: saved.id)

        if switchToLive {
            await switchMode(to: .live, reload: reload, autoConnectStream: autoConnectStream)
        } else if mode == .live {
            stopEventStream()
            if reload {
                await loadAll()
            }
            if autoConnectStream {
                await startEventStream(for: saved)
            }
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
