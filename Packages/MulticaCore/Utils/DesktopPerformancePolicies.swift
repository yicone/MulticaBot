import Foundation
import Observation
#if canImport(os)
import os
#endif

// MARK: - Debug timing

/// DEBUG-only hot-path timing. Release builds compile the measurements out so the
/// console stays quiet and the calls disappear.
public enum DesktopPerfLog {
    public static func begin(_ name: String) -> Double {
        #if DEBUG
        _ = name
        return CFAbsoluteTimeGetCurrent()
        #else
        _ = name
        return 0
        #endif
    }

    public static func end(_ name: String, _ start: Double, thresholdMilliseconds: Double = 12) {
        #if DEBUG
        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1_000
        guard elapsed >= thresholdMilliseconds else { return }
        let line = String(format: "%@ %.1fms", name, elapsed)
        Logger(subsystem: "bot.multica.desktop", category: "perf").debug("\(line, privacy: .public)")
        #else
        _ = (name, start, thresholdMilliseconds)
        #endif
    }
}

// MARK: - Render budget

/// How many timeline rows the desktop conversation lays out on first paint.
///
/// The timeline stays a plain `VStack`. A `LazyVStack` of variable-height Markdown
/// rows previously hung the macOS run loop at 100% CPU, so the bound is a window,
/// not a lazy stack.
public enum ConversationRenderBudget {
    public static let initialCount = 24
    public static let pageStep = 24
    public static let alignmentStride = 8

    public static func makeDesktopWindow() -> MessageWindow {
        MessageWindow(
            minimumCount: initialCount,
            stepSize: pageStep,
            alignmentStride: alignmentStride
        )
    }
}

// MARK: - Outline scroll throttle

public enum OutlineScrollThrottle {
    public static let minimumInterval: Duration = .milliseconds(120)
    public static let minimumIntervalSeconds: TimeInterval = 0.120

    public static func shouldCommit(lastCommit: Date, now: Date, candidate: UUID?, current: UUID?) -> Bool {
        guard candidate != current else { return false }
        return now.timeIntervalSince(lastCommit) >= minimumIntervalSeconds
    }
}

/// Shared 100–150ms gate for timeline scroll-driven UI (jump button, TOC ticks).
public enum TimelineScrollThrottle {
    public static let minimumInterval: Duration = .milliseconds(120)
    public static let minimumIntervalSeconds: TimeInterval = 0.120
    public static let minimumAllowedSeconds: TimeInterval = 0.100
    public static let maximumAllowedSeconds: TimeInterval = 0.150

    public static var isWithinRequiredWindow: Bool {
        minimumIntervalSeconds >= minimumAllowedSeconds
            && minimumIntervalSeconds <= maximumAllowedSeconds
    }

    public static func shouldCommit(lastCommit: Date, now: Date) -> Bool {
        now.timeIntervalSince(lastCommit) >= minimumIntervalSeconds
    }
}

/// Coalesces high-frequency scroll samples so parent views are not written every frame.
@MainActor
public final class TimelineScrollThrottleState {
    public let minimumInterval: Duration
    private var lastCommitAt: ContinuousClock.Instant
    private var pending: (@MainActor () -> Void)?
    private var flushTask: Task<Void, Never>?

    public init(minimumInterval: Duration = TimelineScrollThrottle.minimumInterval) {
        self.minimumInterval = minimumInterval
        self.lastCommitAt = .now - minimumInterval
    }

    public func note(_ action: @escaping @MainActor () -> Void) {
        let elapsed = lastCommitAt.duration(to: .now)
        if elapsed >= minimumInterval {
            lastCommitAt = .now
            pending = nil
            action()
            return
        }
        pending = action
        guard flushTask == nil else { return }
        let wait = minimumInterval - elapsed
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: wait)
            guard let self else { return }
            self.flushTask = nil
            self.lastCommitAt = .now
            let work = self.pending
            self.pending = nil
            work?()
        }
    }
}

/// Scroll position for the outline minimap.
///
/// Conversation and message-list bodies must not read `activeNodeId`. Only the
/// minimap and outline card read it, so a wheel tick cannot rebuild the timeline.
@MainActor
@Observable
public final class OutlineScrollActivity {
    public private(set) var activeNodeId: UUID?

    @ObservationIgnored private var pendingNodeId: UUID?
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var lastCommitAt: ContinuousClock.Instant
    @ObservationIgnored public var suppressUntil: Date = .distantPast
    @ObservationIgnored public let minimumInterval: Duration

    public init(minimumInterval: Duration = OutlineScrollThrottle.minimumInterval) {
        self.minimumInterval = minimumInterval
        self.lastCommitAt = .now - minimumInterval
    }

    /// Coalesces scroll-frame candidates. The first candidate after the quiet
    /// interval commits immediately; the rest wait out the remaining interval.
    public func noteScrollCandidate(_ nodeId: UUID?) {
        guard Date() >= suppressUntil else { return }
        guard nodeId != activeNodeId else {
            pendingNodeId = nil
            return
        }
        let elapsed = lastCommitAt.duration(to: .now)
        if elapsed >= minimumInterval {
            commit(nodeId)
            return
        }
        pendingNodeId = nodeId
        guard flushTask == nil else { return }
        let wait = minimumInterval - elapsed
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: wait)
            guard let self else { return }
            self.flushTask = nil
            guard Date() >= self.suppressUntil else {
                self.pendingNodeId = nil
                return
            }
            if let pending = self.pendingNodeId, pending != self.activeNodeId {
                self.commit(pending)
            }
            self.pendingNodeId = nil
        }
    }

    public func commit(_ nodeId: UUID?) {
        flushTask?.cancel()
        flushTask = nil
        pendingNodeId = nil
        lastCommitAt = .now
        guard activeNodeId != nodeId else { return }
        activeNodeId = nodeId
    }
}

// MARK: - Session-scoped running

/// Running and interject state belong to one session, never to every session that
/// shares the agent.
public enum SessionRunningScope {
    public static func isSessionRunning(
        threadId: String,
        activeStreamingThreadIds: Set<String>,
        hasIncompleteRun: Bool
    ) -> Bool {
        activeStreamingThreadIds.contains(threadId) || hasIncompleteRun
    }

    public static func headerStatus(
        sessionIsRunning: Bool,
        hasPendingReview: Bool,
        isGroup: Bool,
        agentStatus: AgentStatus?,
        agentIsUnresolved: Bool,
        isLoadingAgent: Bool,
        missingAgentIsIdle: Bool = false
    ) -> AgentStatus {
        if sessionIsRunning { return .running }
        if hasPendingReview { return .waitingReview }
        if isGroup { return .idle }
        guard let agentStatus else {
            return (isLoadingAgent || missingAgentIsIdle) ? .idle : .offline
        }
        if agentIsUnresolved || (agentStatus == .offline && isLoadingAgent) {
            return .idle
        }
        if agentStatus == .running {
            return .idle
        }
        return agentStatus
    }

    public static func composerUsesInterjectMode(sessionIsRunning: Bool) -> Bool {
        sessionIsRunning
    }

    /// Sidebar and pin avatars. An agent-wide `.running` status does not light an idle session.
    public static func rowStatus(sessionIsRunning: Bool, agentStatus: AgentStatus?) -> AgentStatus? {
        if sessionIsRunning { return .running }
        guard let agentStatus else { return nil }
        if agentStatus == .running { return .idle }
        return agentStatus
    }
}

// MARK: - Execution duration

public enum ExecutionDuration {
    /// Whole seconds for a run pill. A positive sub-second interval becomes 1 so the
    /// status line does not read `耗时 0s` when timestamps exist. `0` is only the
    /// fallback when no timestamp and no positive reported elapsed exist.
    public static func seconds(
        reported: Int?,
        startedAt: Date?,
        createdAt: Date?,
        finishedAt: Date?,
        now: Date,
        isCompleted: Bool
    ) -> Int {
        if let interval = interval(
            reported: reported,
            startedAt: startedAt,
            createdAt: createdAt,
            finishedAt: finishedAt,
            now: now,
            isCompleted: isCompleted
        ) {
            if interval > 0 && interval < 1 { return 1 }
            return max(0, Int(interval.rounded(.down)))
        }
        if let reported, reported > 0 { return reported }
        return 0
    }

    public static func interval(
        reported: Int?,
        startedAt: Date?,
        createdAt: Date?,
        finishedAt: Date?,
        now: Date,
        isCompleted: Bool
    ) -> TimeInterval? {
        let start = startedAt ?? createdAt
        // Completed runs without a finish timestamp still measure against `now` so a
        // known start does not collapse to 0s. In-progress runs do the same.
        _ = isCompleted
        if let start {
            let end = finishedAt ?? now
            let raw = end.timeIntervalSince(start)
            if raw > 0 {
                if let reported, reported > 0 {
                    return max(raw, TimeInterval(reported))
                }
                return raw
            }
        }
        if let reported, reported > 0 {
            return TimeInterval(reported)
        }
        return nil
    }

    public static func format(seconds: Int) -> String {
        RelativeTimeFormatter.elapsedString(seconds: seconds)
    }

    /// Sub-second intervals keep one decimal (`0.4s`). Longer runs use the shared clock format.
    public static func format(interval: TimeInterval) -> String {
        if interval > 0 && interval < 1 {
            return String(format: "%.1fs", interval)
        }
        let whole = Int(interval.rounded(.down))
        return RelativeTimeFormatter.elapsedString(seconds: max(0, whole))
    }
}

// MARK: - Activation refresh

public enum ActivationRefreshGate {
    public static let debounce: Duration = .milliseconds(250)
    public static let minimumCooldown: TimeInterval = 8

    /// Ordinary app-switch refresh. A forced resume (background disconnect) ignores the cooldown.
    public static func shouldStartRefresh(
        lastSyncAt: Date?,
        lastArmedAt: Date?,
        now: Date,
        force: Bool
    ) -> Bool {
        if force { return true }
        if let lastArmedAt, now.timeIntervalSince(lastArmedAt) < minimumCooldown {
            return false
        }
        guard let lastSyncAt else { return true }
        return now.timeIntervalSince(lastSyncAt) >= minimumCooldown
    }
}

// MARK: - Snapshot first paint

public enum WorkspaceSnapshotHydration {
    /// Copies a snapshot down to the desktop render budget, keeping any in-progress run pill
    /// that would otherwise fall outside the tail.
    public static func trimmedForFirstPaint(_ snapshot: WorkspaceDesktopSnapshot) -> WorkspaceDesktopSnapshot {
        var copy = snapshot
        copy.messagesByThread = snapshot.messagesByThread.mapValues { messages in
            trimmedMessages(messages, limit: ConversationRenderBudget.initialCount)
        }
        return copy
    }

    public static func trimmedMessages(_ messages: [ChatMessageItem], limit: Int) -> [ChatMessageItem] {
        guard messages.count > limit, limit > 0 else { return messages }
        let tail = Array(messages.suffix(limit))
        let tailIDs = Set(tail.map(\.id))
        let preserved = messages.filter { item in
            guard !tailIDs.contains(item.id) else { return false }
            if case .liveRunStatus(_, _, _, _, false) = item.content { return true }
            return false
        }
        return preserved + tail
    }
}
