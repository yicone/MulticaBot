import Foundation
import Observation

@MainActor
@Observable
public final class AgentStore {
    public private(set) var agents: [AgentContact]
    public private(set) var isLoading: Bool = false
    public private(set) var lastErrorMessage: String?

    private let service: any MulticaServiceProtocol

    public init(
        service: any MulticaServiceProtocol = MockMulticaService(),
        initialAgents: [AgentContact] = []
    ) {
        self.service = service
        self.agents = initialAgents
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

    public func loadAgents() async {
        isLoading = true
        lastErrorMessage = nil
        defer { isLoading = false }

        do {
            agents = try await service.fetchAgents()
        } catch {
            lastErrorMessage = String(describing: error)
        }
    }

    public func agent(withId id: String) -> AgentContact? {
        agents.first { $0.id == id }
    }

    public func updateStatus(_ status: AgentStatus, for agentId: String) {
        guard let index = agents.firstIndex(where: { $0.id == agentId }) else { return }
        agents[index].status = status
    }
}
