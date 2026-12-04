import SwiftUI
import MulticaCore

/// Mock-backed stores preloaded with `MockMulticaService` samples, for `#Preview` blocks.
@MainActor
struct PreviewStores {
    let chatStore: ChatStore
    let agentStore: AgentStore
    let runtimeStore: RuntimeStore

    init(service: MockMulticaService = MockMulticaService(stepDelayNanoseconds: 500_000_000)) {
        let threads = MockMulticaService.sampleThreads
        let messages = Dictionary(
            uniqueKeysWithValues: threads.map { ($0.id, MockMulticaService.sampleMessages(for: $0.id)) }
        )
        let agentStore = AgentStore(service: service, initialAgents: MockMulticaService.sampleAgents)

        self.chatStore = ChatStore(service: service, initialThreads: threads, initialMessagesByThread: messages)
        self.agentStore = agentStore
        self.runtimeStore = RuntimeStore(service: service, initialRuntimes: MockMulticaService.sampleRuntimes)

        self.chatStore.onAgentStatusChanged = { agentId, status in
            agentStore.updateStatus(status, for: agentId)
        }
    }
}
