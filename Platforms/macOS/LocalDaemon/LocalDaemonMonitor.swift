#if os(macOS)
import Foundation
import MulticaCore
import Observation

/// Monitors and controls the local `multica` daemon on this Mac (SPEC.md §5.2).
///
/// Detection always reads real state through the probe. Control goes through the injected
/// controller, which is a dry run in Mock mode so the demo never touches a real daemon.
@MainActor
@Observable
public final class LocalDaemonMonitor {
    public struct ActionReport: Equatable, Sendable {
        public let action: LocalDaemonAction
        public let succeeded: Bool
        public let message: String
        public let date: Date
    }

    public private(set) var snapshot: LocalDaemonSnapshot?
    public private(set) var isRefreshing = false
    public private(set) var runningAction: LocalDaemonAction?
    public private(set) var lastReport: ActionReport?

    private let probe: any LocalDaemonProbing
    private var controller: any LocalDaemonControlling
    private var pollingTask: Task<Void, Never>?
    private var pollingClients = 0

    public init(
        probe: any LocalDaemonProbing = SystemLocalDaemonProbe(),
        controller: any LocalDaemonControlling = DryRunDaemonController()
    ) {
        self.probe = probe
        self.controller = controller
    }

    /// Dry-run control in Mock mode, the real CLI in Live mode. Mock mode runs commands for
    /// real only against a stub CLI (see `LocalDaemonEnvironment.forcesExecution`).
    public static func controller(isMockMode: Bool) -> any LocalDaemonControlling {
        if isMockMode && !LocalDaemonEnvironment.forcesExecution() {
            return DryRunDaemonController()
        }
        return MulticaCLIDaemonController()
    }

    public func setController(_ controller: any LocalDaemonControlling) {
        self.controller = controller
    }

    public var status: LocalDaemonStatus {
        snapshot?.status ?? .unknown
    }

    public var lastCheckedAt: Date? {
        snapshot?.checkedAt
    }

    public var isDryRunControl: Bool {
        controller.isDryRun
    }

    public var setupIssue: LocalDaemonSetupIssue? {
        snapshot?.setupIssue
    }

    public var guidance: LocalDaemonGuidance? {
        snapshot?.guidance
    }

    public var canControlDaemon: Bool {
        (snapshot?.cliPath ?? snapshot?.primary?.executablePath) != nil
    }

    /// Actions that make sense for the current status.
    public var availableActions: [LocalDaemonAction] {
        guard canControlDaemon else { return [] }
        switch status {
        case .running:
            return [.restart, .stop]
        case .stopped:
            return [.start]
        case .notInstalled, .unknown:
            return []
        }
    }

    // MARK: - Detection

    public func refreshStatus() async {
        isRefreshing = true
        let latest = await probe.probe()
        if latest != snapshot {
            snapshot = latest
        }
        isRefreshing = false
    }

    /// Polls while at least one view is showing daemon status. Balanced by `stopPolling()`.
    public func startPolling(interval: Duration = .seconds(10)) {
        pollingClients += 1
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshStatus()
                try? await Task.sleep(for: interval)
            }
        }
    }

    public func stopPolling() {
        pollingClients = max(0, pollingClients - 1)
        if pollingClients == 0 {
            pollingTask?.cancel()
            pollingTask = nil
        }
    }

    // MARK: - Control

    public func startDaemon() async {
        await perform(.start)
    }

    public func restartDaemon() async {
        await perform(.restart)
    }

    public func stopDaemon() async {
        await perform(.stop)
    }

    public func command(for action: LocalDaemonAction) -> LocalDaemonCommand? {
        guard let executablePath = snapshot?.cliPath ?? snapshot?.primary?.executablePath else {
            return nil
        }
        return LocalDaemonCommand(
            action: action,
            profile: snapshot?.primary?.profile ?? "",
            executablePath: executablePath
        )
    }

    public func perform(_ action: LocalDaemonAction) async {
        guard runningAction == nil else { return }
        if snapshot == nil {
            await refreshStatus()
        }
        guard let command = command(for: action) else {
            report(action, succeeded: false, message: LocalDaemonControlError.cliNotFound.localizedDescription)
            return
        }

        runningAction = action
        defer { runningAction = nil }

        do {
            let result = try await controller.run(command)
            if result.timedOut {
                report(action, succeeded: false, message: "\(command.displayString) 超时")
            } else if result.succeeded {
                report(action, succeeded: true, message: result.output.isEmpty ? "\(command.displayString) 已完成" : result.output)
            } else {
                let detail = result.output.isEmpty ? "退出码 \(result.exitCode)" : result.output
                report(action, succeeded: false, message: "\(command.displayString) 失败: \(detail)")
            }
        } catch {
            report(action, succeeded: false, message: error.localizedDescription)
        }

        // The daemon writes its pid and port files shortly after the CLI returns.
        await refreshStatus()
        if !controller.isDryRun {
            try? await Task.sleep(for: .seconds(1.5))
            await refreshStatus()
        }
    }

    private func report(_ action: LocalDaemonAction, succeeded: Bool, message: String) {
        lastReport = ActionReport(action: action, succeeded: succeeded, message: message, date: Date())
    }
}
#endif
