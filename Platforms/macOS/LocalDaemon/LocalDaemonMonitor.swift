#if os(macOS)
import Foundation
import Observation

public enum LocalDaemonStatus: String, Sendable, Equatable {
    case running
    case stopped
    case unknown
}

/// Monitors a local `multica` daemon running on the current macOS host (SPEC.md §5.2).
///
/// TODO: Step 4 - Probe local daemon health endpoint / process status and provide
/// start/restart controls via `Process` or launchd integration.
@MainActor
@Observable
public final class LocalDaemonMonitor {
    public private(set) var status: LocalDaemonStatus = .unknown
    public private(set) var lastCheckedAt: Date?

    public init() {}

    public func refreshStatus() async {
        // Placeholder until Step 4 local daemon probing is implemented.
        status = .unknown
        lastCheckedAt = Date()
    }

    public func restartDaemon() async {
        // Placeholder until Step 4 daemon lifecycle management is implemented.
        lastCheckedAt = Date()
    }
}
#endif
