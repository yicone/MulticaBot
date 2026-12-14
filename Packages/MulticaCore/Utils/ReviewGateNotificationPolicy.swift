import Foundation

/// Action produced by `ReviewGateNotificationBaselineTracker` for a notification sync pass.
public enum ReviewGateNotificationSyncAction: Equatable, Sendable {
    /// Store is still loading, switching workspaces, or hydrating background threads.
    /// Do not establish a baseline and do not withdraw previously delivered notifications.
    case deferSync
    /// First complete snapshot for the current workspace epoch: record baseline keys and
    /// reconcile delivered notifications against the complete pending set.
    case establishBaseline(keeping: Set<String>)
    /// Incremental update after baseline is established.
    case diff(toAnnounce: Set<String>, toWithdraw: Set<String>)
}

/// Pure, deterministic state machine that prevents historical review gates from being
/// announced (or valid notifications from being prematurely withdrawn) while background
/// thread hydration or workspace switching is in progress.
public struct ReviewGateNotificationBaselineTracker: Sendable, Equatable {
    public private(set) var lastObservedEpoch: UInt64
    public private(set) var announcedKeys: Set<String>?

    public init(initialEpoch: UInt64 = 0) {
        self.lastObservedEpoch = initialEpoch
        self.announcedKeys = nil
    }

    /// Evaluates the current store state and pending review keys, updating internal state
    /// and returning the exact side-effect action to perform.
    public mutating func evaluate(
        epoch: UInt64,
        isLoading: Bool,
        isSwitchingWorkspace: Bool,
        isHydratingBackgroundThreads: Bool,
        hasThreads: Bool,
        pendingKeys: Set<String>
    ) -> ReviewGateNotificationSyncAction {
        if epoch != lastObservedEpoch {
            lastObservedEpoch = epoch
            announcedKeys = nil
        }

        if isSwitchingWorkspace {
            announcedKeys = nil
            return .deferSync
        }

        guard !isLoading, !isHydratingBackgroundThreads, hasThreads else {
            return .deferSync
        }

        guard let previous = announcedKeys else {
            announcedKeys = pendingKeys
            return .establishBaseline(keeping: pendingKeys)
        }

        let toAnnounce = pendingKeys.subtracting(previous)
        let toWithdraw = previous.subtracting(pendingKeys)
        announcedKeys = pendingKeys
        return .diff(toAnnounce: toAnnounce, toWithdraw: toWithdraw)
    }
}
