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
/// Cloud/Self-hosted profile switching, and SSE event fan-out across
/// `ChatStore`, `AgentStore`, and `RuntimeStore`.
@MainActor
@Observable
public final class MulticaSyncCoordinator {
    public private(set) var mode: MulticaDataSourceMode
    public private(set) var connectionState: MulticaConnectionState = .disconnected
    public private(set) var lastStreamErrorMessage: String?

    public let authManager: any AuthManaging
    public let apiClient: MulticaAPIClient
    public let mockService: MockMulticaService
    public let sseStream: any SSEEventStreaming

    public let chatStore: ChatStore
    public let agentStore: AgentStore
    public let runtimeStore: RuntimeStore

    @ObservationIgnored
    private var streamTask: Task<Void, Never>?

    public init(
        mode: MulticaDataSourceMode = .mock,
        authManager: any AuthManaging = AuthManager.inMemory(profiles: [MockMulticaService.sampleServerProfile]),
        apiClient: MulticaAPIClient? = nil,
        mockService: MockMulticaService = MockMulticaService(),
        sseStream: (any SSEEventStreaming)? = nil
    ) {
        let resolvedClient = apiClient ?? MulticaAPIClient(authManager: authManager)
        let resolvedSSE = sseStream ?? SSEEventStream(apiClient: resolvedClient)
        let activeService: any MulticaServiceProtocol = mode == .live ? resolvedClient : mockService

        self.mode = mode
        self.authManager = authManager
        self.apiClient = resolvedClient
        self.mockService = mockService
        self.sseStream = resolvedSSE

        self.chatStore = ChatStore(service: activeService, mode: mode)
        self.agentStore = AgentStore(service: activeService, mode: mode)
        self.runtimeStore = RuntimeStore(service: activeService, mode: mode)

        let agentStoreRef = self.agentStore
        self.chatStore.onAgentStatusChanged = { agentId, status in
            agentStoreRef.updateStatus(status, for: agentId)
        }
    }

    public func loadAll() async {
        await agentStore.loadAgents()
        await runtimeStore.loadRuntimes()
        await chatStore.loadInitialData()
    }

    /// Switches all stores atomically between `.mock` and `.live` modes.
    public func switchMode(
        to newMode: MulticaDataSourceMode,
        reload: Bool = true,
        autoConnectStream: Bool = true
    ) async {
        stopEventStream()
        mode = newMode
        lastStreamErrorMessage = nil

        let targetService: any MulticaServiceProtocol = newMode == .live ? apiClient : mockService
        chatStore.setService(targetService, mode: newMode)
        agentStore.setService(targetService, mode: newMode)
        runtimeStore.setService(targetService, mode: newMode)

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

    /// Starts consuming `MulticaSSEEvent` updates for the active (or specified) `ServerProfile`.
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
            } catch is CancellationError {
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
        connectionState = .disconnected
        chatStore.setConnectionState(.disconnected)
    }

    /// Applies a single `MulticaSSEEvent` across all managed stores.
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
        default:
            break
        }

        chatStore.applySSEEvent(event)
        agentStore.applySSEEvent(event)
        runtimeStore.applySSEEvent(event)
    }
}
