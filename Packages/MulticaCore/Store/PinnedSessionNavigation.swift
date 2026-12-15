import Foundation
import Observation

public enum PinnedSessionStaleReason: String, Codable, Sendable, Equatable {
    /// The workspace finished loading and the session is gone.
    case sessionMissing
    /// No available profile matches the pin's workspace.
    case workspaceUnavailable
    /// `switchProfile` failed before the target workspace could load.
    case switchFailed
    /// The deferred open expired before hydration settled.
    case navigationExpired
}

public struct PinnedSessionNavigationTarget: Equatable, Sendable {
    public var sessionId: String
    public var workspaceId: String

    public init(sessionId: String, workspaceId: String) {
        self.sessionId = sessionId
        self.workspaceId = workspaceId
    }
}

/// Workspace and hydration facts the pin navigator needs. UI-free so tests can drive it.
public struct PinnedSessionWorkspaceSnapshot: Equatable, Sendable {
    public var activeWorkspaceId: String?
    public var availableWorkspaceIds: [String]
    public var threadIds: [String]
    public var isSwitchingWorkspace: Bool
    public var isLoadingThreads: Bool
    public var isLoading: Bool
    public var isHydratingBackgroundThreads: Bool

    public init(
        activeWorkspaceId: String?,
        availableWorkspaceIds: [String],
        threadIds: [String],
        isSwitchingWorkspace: Bool = false,
        isLoadingThreads: Bool = false,
        isLoading: Bool = false,
        isHydratingBackgroundThreads: Bool = false
    ) {
        self.activeWorkspaceId = activeWorkspaceId
        self.availableWorkspaceIds = availableWorkspaceIds
        self.threadIds = threadIds
        self.isSwitchingWorkspace = isSwitchingWorkspace
        self.isLoadingThreads = isLoadingThreads
        self.isLoading = isLoading
        self.isHydratingBackgroundThreads = isHydratingBackgroundThreads
    }

    public var isSettled: Bool {
        !isSwitchingWorkspace && !isLoadingThreads && !isLoading
    }

    /// A missing session is reported only after the thread list and background hydration have both finished.
    public var canDeclareSessionMissing: Bool {
        isSettled && !isHydratingBackgroundThreads
    }
}

public enum PinnedSessionOpenDirective: Equatable, Sendable {
    case select(sessionId: String)
    case switchWorkspace(workspaceId: String)
    case wait
    case stale(PinnedSessionStaleReason)
}

public struct PinnedSessionResolution: Equatable, Sendable {
    public var id: UUID
    public var sessionId: String

    public init(id: UUID = UUID(), sessionId: String) {
        self.id = id
        self.sessionId = sessionId
    }
}

/// Deferred pin-open state. The pending target stays buffered until hydration settles,
/// using the same consume-on-success rule as `PendingDeepLinkBuffer`.
public struct PinnedSessionNavigation: Equatable, Sendable {
    public private(set) var buffer: PendingDeepLinkBuffer<PinnedSessionNavigationTarget>
    public private(set) var activePin: PinnedSession?
    public private(set) var stalePin: PinnedSession?
    public private(set) var staleReason: PinnedSessionStaleReason?

    public init(
        buffer: PendingDeepLinkBuffer<PinnedSessionNavigationTarget> = PendingDeepLinkBuffer(),
        activePin: PinnedSession? = nil,
        stalePin: PinnedSession? = nil,
        staleReason: PinnedSessionStaleReason? = nil
    ) {
        self.buffer = buffer
        self.activePin = activePin
        self.stalePin = stalePin
        self.staleReason = staleReason
    }

    public var pendingTarget: PinnedSessionNavigationTarget? {
        buffer.current?.link
    }

    public var hasPending: Bool {
        buffer.current != nil
    }

    public mutating func beginOpen(
        _ pin: PinnedSession,
        snapshot: PinnedSessionWorkspaceSnapshot,
        now: Date = Date()
    ) -> PinnedSessionOpenDirective {
        activePin = pin
        stalePin = nil
        staleReason = nil
        let target = PinnedSessionNavigationTarget(sessionId: pin.sessionId, workspaceId: pin.workspaceId)

        if snapshot.activeWorkspaceId != pin.workspaceId {
            guard snapshot.availableWorkspaceIds.contains(pin.workspaceId) else {
                return markStale(pin, reason: .workspaceUnavailable)
            }
            buffer.enqueue(target, now: now)
            return .switchWorkspace(workspaceId: pin.workspaceId)
        }

        if !snapshot.isSettled || (!snapshot.threadIds.contains(pin.sessionId) && !snapshot.canDeclareSessionMissing) {
            buffer.enqueue(target, now: now)
            return .wait
        }

        if snapshot.threadIds.contains(pin.sessionId) {
            buffer.clear()
            activePin = nil
            return .select(sessionId: pin.sessionId)
        }

        return markStale(pin, reason: .sessionMissing)
    }

    public mutating func reconcile(
        snapshot: PinnedSessionWorkspaceSnapshot,
        now: Date = Date()
    ) -> PinnedSessionOpenDirective {
        guard let pin = activePin else {
            if let staleReason {
                return .stale(staleReason)
            }
            return .wait
        }
        guard buffer.current != nil else {
            if let staleReason {
                return .stale(staleReason)
            }
            return .wait
        }
        guard let request = buffer.peek(now: now) else {
            return markStale(pin, reason: .navigationExpired)
        }

        if snapshot.activeWorkspaceId != pin.workspaceId {
            if snapshot.isSwitchingWorkspace || snapshot.isLoading || snapshot.isLoadingThreads {
                return .wait
            }
            guard snapshot.availableWorkspaceIds.contains(pin.workspaceId) else {
                return markStale(pin, reason: .workspaceUnavailable)
            }
            return .switchWorkspace(workspaceId: pin.workspaceId)
        }

        if snapshot.threadIds.contains(pin.sessionId) && snapshot.isSettled {
            buffer.markConsumed(id: request.id)
            activePin = nil
            return .select(sessionId: pin.sessionId)
        }

        if snapshot.canDeclareSessionMissing {
            return markStale(pin, reason: .sessionMissing)
        }

        return .wait
    }

    public mutating func noteStale(_ pin: PinnedSession, reason: PinnedSessionStaleReason) -> PinnedSessionOpenDirective {
        markStale(pin, reason: reason)
    }

    /// Drops the fallback prompt and any in-flight navigation without deleting the stored pin.
    public mutating func dismissStalePrompt() {
        stalePin = nil
        staleReason = nil
        activePin = nil
        buffer.clear()
    }

    /// Clears fallback and pending navigation, and returns the pin the caller should delete.
    public mutating func takeStalePinForRemoval() -> PinnedSession? {
        let pin = stalePin ?? activePin
        dismissStalePrompt()
        return pin
    }

    public mutating func cancelIfMatches(sessionId: String, workspaceId: String) {
        let matchesPending = pendingTarget?.sessionId == sessionId && pendingTarget?.workspaceId == workspaceId
        let matchesStale = stalePin?.sessionId == sessionId && stalePin?.workspaceId == workspaceId
        let matchesActive = activePin?.sessionId == sessionId && activePin?.workspaceId == workspaceId
        guard matchesPending || matchesStale || matchesActive else { return }
        dismissStalePrompt()
    }

    @discardableResult
    private mutating func markStale(
        _ pin: PinnedSession,
        reason: PinnedSessionStaleReason
    ) -> PinnedSessionOpenDirective {
        stalePin = pin
        staleReason = reason
        activePin = nil
        buffer.clear()
        return .stale(reason)
    }
}

/// Observable wrapper around `PinnedSessionNavigation` for the shell.
@MainActor
@Observable
public final class PinnedSessionNavigator {
    public private(set) var state: PinnedSessionNavigation
    public private(set) var lastResolution: PinnedSessionResolution?

    public init(state: PinnedSessionNavigation = PinnedSessionNavigation()) {
        self.state = state
    }

    public var stalePin: PinnedSession? { state.stalePin }
    public var staleReason: PinnedSessionStaleReason? { state.staleReason }
    public var activePin: PinnedSession? { state.activePin }
    public var pendingTarget: PinnedSessionNavigationTarget? { state.pendingTarget }
    public var hasPending: Bool { state.hasPending }

    @discardableResult
    public func beginOpen(
        _ pin: PinnedSession,
        snapshot: PinnedSessionWorkspaceSnapshot,
        now: Date = Date()
    ) -> PinnedSessionOpenDirective {
        mutate { $0.beginOpen(pin, snapshot: snapshot, now: now) }
    }

    @discardableResult
    public func reconcile(
        snapshot: PinnedSessionWorkspaceSnapshot,
        now: Date = Date()
    ) -> PinnedSessionOpenDirective {
        mutate { $0.reconcile(snapshot: snapshot, now: now) }
    }

    public func noteStale(_ pin: PinnedSession, reason: PinnedSessionStaleReason) {
        _ = mutate { $0.noteStale(pin, reason: reason) }
    }

    public func noteResolved(sessionId: String) {
        lastResolution = PinnedSessionResolution(sessionId: sessionId)
    }

    public func dismissStalePrompt() {
        mutate { $0.dismissStalePrompt() }
    }

    public func takeStalePinForRemoval() -> PinnedSession? {
        mutate { $0.takeStalePinForRemoval() }
    }

    public func cancelIfMatches(sessionId: String, workspaceId: String) {
        mutate { $0.cancelIfMatches(sessionId: sessionId, workspaceId: workspaceId) }
    }

    private func mutate<T>(_ body: (inout PinnedSessionNavigation) -> T) -> T {
        var copy = state
        let result = body(&copy)
        state = copy
        return result
    }
}
