import Foundation
import Observation

@MainActor
@Observable
public final class RuntimeStore {
    public private(set) var runtimes: [RuntimeNode]
    public private(set) var mode: MulticaDataSourceMode
    public private(set) var isLoading: Bool = false
    public private(set) var lastErrorMessage: String?

    @ObservationIgnored
    private var service: any MulticaServiceProtocol

    public init(
        service: any MulticaServiceProtocol = MockMulticaService(),
        mode: MulticaDataSourceMode? = nil,
        initialRuntimes: [RuntimeNode] = []
    ) {
        self.service = service
        self.mode = mode ?? (service is MockMulticaService ? .mock : .live)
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

    public func setService(_ service: any MulticaServiceProtocol, mode: MulticaDataSourceMode) {
        self.service = service
        self.mode = mode
        self.lastErrorMessage = nil
    }

    public func clearForWorkspaceSwitch() {
        runtimes = []
        isLoading = true
        lastErrorMessage = nil
    }

    public func replaceAll(_ runtimes: [RuntimeNode]) {
        self.runtimes = runtimes
        lastErrorMessage = nil
    }

    public func loadRuntimes() async {
        isLoading = true
        lastErrorMessage = nil
        defer { isLoading = false }

        do {
            runtimes = try await service.fetchRuntimes()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func updateRuntime(_ runtime: RuntimeNode) {
        if let index = runtimes.firstIndex(where: { $0.id == runtime.id }) {
            runtimes[index] = runtime
        } else {
            runtimes.append(runtime)
        }
    }

    public func updateRuntimeStatus(
        _ status: RuntimeStatus,
        activeRunCount: Int? = nil,
        maxConcurrency: Int? = nil,
        for runtimeId: String
    ) {
        guard let index = runtimes.firstIndex(where: { $0.id == runtimeId }) else { return }
        runtimes[index].status = status
        if let activeRunCount {
            runtimes[index].activeRunCount = activeRunCount
        }
        if let maxConcurrency {
            runtimes[index].maxConcurrency = maxConcurrency
        }
    }

    public func applySSEEvent(_ event: MulticaSSEEvent) {
        switch event {
        case .runtimeUpdated(let runtime):
            updateRuntime(runtime)
        case .runtimeStatusUpdated(let runtimeId, let status, let activeRunCount, let maxConcurrency):
            updateRuntimeStatus(
                status,
                activeRunCount: activeRunCount,
                maxConcurrency: maxConcurrency,
                for: runtimeId
            )
        default:
            break
        }
    }
}
