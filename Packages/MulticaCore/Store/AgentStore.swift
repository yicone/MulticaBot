import Foundation
import Observation

@MainActor
@Observable
public final class AgentStore {
    public private(set) var agents: [AgentContact] {
        didSet { rebuildAgentsIndex() }
    }
    public private(set) var mode: MulticaDataSourceMode
    public private(set) var isLoading: Bool = false
    public private(set) var lastErrorMessage: String?

    @ObservationIgnored
    private var service: any MulticaServiceProtocol
    @ObservationIgnored
    private var agentsById: [String: AgentContact] = [:]

    public init(
        service: any MulticaServiceProtocol = MockMulticaService(),
        mode: MulticaDataSourceMode? = nil,
        initialAgents: [AgentContact] = []
    ) {
        self.service = service
        self.mode = mode ?? (service is MockMulticaService ? .mock : .live)
        self.agents = initialAgents
        self.agentsById = Dictionary(initialAgents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func rebuildAgentsIndex() {
        var index: [String: AgentContact] = [:]
        index.reserveCapacity(agents.count)
        for agent in agents where index[agent.id] == nil {
            index[agent.id] = agent
        }
        agentsById = index
    }

    public var runningCount: Int {
        agents.filter { $0.status == .running }.count
    }

    public var waitingReviewCount: Int {
        agents.filter { $0.status == .waitingReview }.count
    }

    public var onlineAgents: [AgentContact] {
        agents.filter { $0.status != .offline }
    }

    public func setService(_ service: any MulticaServiceProtocol, mode: MulticaDataSourceMode) {
        self.service = service
        self.mode = mode
        self.lastErrorMessage = nil
    }

    public func clearForWorkspaceSwitch() {
        agents = []
        isLoading = true
        lastErrorMessage = nil
    }

    /// Restores a workspace's agent list without passing through an empty dictionary.
    public func replaceAll(_ agents: [AgentContact]) {
        self.agents = agents
        lastErrorMessage = nil
    }

    public func loadAgents() async {
        isLoading = true
        lastErrorMessage = nil
        defer { isLoading = false }

        do {
            agents = try await service.fetchAgents()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func agent(withId id: String) -> AgentContact? {
        agentsById[id]
    }

    public func updateStatus(_ status: AgentStatus, for agentId: String) {
        guard let index = agents.firstIndex(where: { $0.id == agentId }) else { return }
        agents[index].status = status
    }

    public func upsertAgent(_ agent: AgentContact) {
        if let index = agents.firstIndex(where: { $0.id == agent.id }) {
            agents[index] = agent
        } else {
            agents.append(agent)
        }
    }

    public func applySSEEvent(_ event: MulticaSSEEvent) {
        switch event {
        case .agentStatusUpdated(let agentId, let status, _):
            updateStatus(status, for: agentId)
        case .agentUpserted(let agent):
            upsertAgent(agent)
        default:
            break
        }
    }
}
