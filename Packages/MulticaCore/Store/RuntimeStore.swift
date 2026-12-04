import Foundation
import Observation

@MainActor
@Observable
public final class RuntimeStore {
    public private(set) var runtimes: [RuntimeNode]
    public private(set) var isLoading: Bool = false
    public private(set) var lastErrorMessage: String?

    private let service: any MulticaServiceProtocol

    public init(
        service: any MulticaServiceProtocol = MockMulticaService(),
        initialRuntimes: [RuntimeNode] = []
    ) {
        self.service = service
        self.runtimes = initialRuntimes
    }

    public var onlineRuntimeCount: Int {
        runtimes.filter { $0.status == .online }.count
    }

    public var totalActiveRuns: Int {
        runtimes.reduce(0) { $0 + $1.activeRunCount }
    }

    public var totalCapacity: Int {
        runtimes.reduce(0) { $0 + $1.maxConcurrency }
    }

    public func loadRuntimes() async {
        isLoading = true
        lastErrorMessage = nil
        defer { isLoading = false }

        do {
            runtimes = try await service.fetchRuntimes()
        } catch {
            lastErrorMessage = String(describing: error)
        }
    }

    public func updateRuntime(_ runtime: RuntimeNode) {
        if let index = runtimes.firstIndex(where: { $0.id == runtime.id }) {
            runtimes[index] = runtime
        } else {
            runtimes.append(runtime)
        }
    }
}
