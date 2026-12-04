#if os(iOS)
import ActivityKit
import Foundation
import Observation
import UIKit
import MulticaCore

/// Mirrors runs from `ChatStore` into Live Activities (SPEC.md §5.1): starts one when a run
/// is launched, updates it as the step changes, highlights it when its review gate is
/// waiting, and ends it once the review is decided.
///
/// Updates are local, so they flow while the app is running or within its background time.
/// Updating a suspended app's activity needs ActivityKit push from the server. iOS only lets
/// a foreground app start an activity, so a run that begins in the background gets one when
/// the app next comes forward and the run is still going, or through push-to-start.
@MainActor
final class RunLiveActivityController {
    /// `Activity` is not marked `Sendable`, though its async methods run off the main actor
    /// and ActivityKit synchronises them itself. Calls go through this wrapper so the
    /// activity never crosses an isolation boundary as a bare value.
    private struct ActivityHandle: @unchecked Sendable {
        let activity: Activity<MulticaRunAttributes>

        nonisolated func update(
            _ content: ActivityContent<MulticaRunAttributes.ContentState>,
            alert: AlertConfiguration? = nil
        ) async {
            await activity.update(content, alertConfiguration: alert)
        }

        nonisolated func end(
            _ content: ActivityContent<MulticaRunAttributes.ContentState>?,
            dismissalPolicy: ActivityUIDismissalPolicy
        ) async {
            await activity.end(content, dismissalPolicy: dismissalPolicy)
        }
    }

    private struct Tracked {
        let activity: ActivityHandle
        var state: MulticaRunAttributes.ContentState
        /// When a completed run with no review gate yet stops waiting for one.
        var reviewGraceDeadline: Date?
    }

    /// A run's review gate arrives as a separate event shortly after the run completes.
    private static let reviewGracePeriod: TimeInterval = 6
    private static let dismissalDelay: TimeInterval = 120

    /// Whether the waiting-review update should alert by itself. The review gate
    /// notification already alerts for the same event, so the app turns this off while
    /// those notifications are delivered.
    var shouldAlertOnReview: @MainActor () async -> Bool = { true }

    private let chatStore: ChatStore
    private var foregroundObserver: (any NSObjectProtocol)?
    private var tracked: [String: Tracked] = [:]
    /// Runs that already existed when observation began. Only runs launched afterwards
    /// start an activity, so history does not flood the Lock Screen.
    private var baselineRunIds: Set<String>?
    private var isStarted = false
    private var needsSync = false
    private var syncTask: Task<Void, Never>?
    private let backgroundHold = BackgroundTaskHold()

    init(chatStore: ChatStore) {
        self.chatStore = chatStore
    }

    var activeActivityCount: Int {
        tracked.count
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        adoptExistingActivities()
        observe()
        scheduleSync()

        // iOS refuses to start an activity while the app is in the background. A run that
        // began there gets its activity when the app comes forward, if it is still running.
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleSync()
            }
        }
    }

    // MARK: - Observation

    private func observe() {
        withObservationTracking {
            _ = chatStore.runActivitySnapshots
            _ = chatStore.isLoading
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.scheduleSync()
                self?.observe()
            }
        }
    }

    /// Activity updates are async; one loop applies them in order.
    private func scheduleSync() {
        needsSync = true
        guard syncTask == nil else { return }
        syncTask = Task { [weak self] in
            while let self, self.needsSync {
                self.needsSync = false
                await self.sync()
            }
            self?.syncTask = nil
        }
    }

    /// Activities outlive the process; pick up the ones a previous launch started.
    private func adoptExistingActivities() {
        for activity in Activity<MulticaRunAttributes>.activities {
            let key = Self.key(runId: activity.attributes.runId, threadId: activity.attributes.threadId)
            tracked[key] = Tracked(activity: ActivityHandle(activity: activity), state: activity.content.state)
        }
    }

    // MARK: - Sync

    private func sync() async {
        // Threads arrive before their messages during the first load; a baseline taken in
        // between would make every existing run look new.
        guard !chatStore.isLoading, !chatStore.threads.isEmpty else { return }
        let snapshots = chatStore.runActivitySnapshots

        let snapshotsByKey = Dictionary(snapshots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        if baselineRunIds == nil {
            baselineRunIds = Set(snapshots.map(\.id))
        }

        // Activities whose run is gone, for example after the data source was reset.
        for (key, entry) in tracked where snapshotsByKey[key] == nil {
            await entry.activity.end(nil, dismissalPolicy: .immediate)
            tracked[key] = nil
        }

        for snapshot in snapshots {
            if let entry = tracked[snapshot.id] {
                await update(entry, with: snapshot)
            } else if snapshot.phase == .running, baselineRunIds?.contains(snapshot.id) == false {
                startActivity(for: snapshot)
            }
        }

        updateBackgroundTask()
    }

    private func startActivity(for snapshot: RunActivitySnapshot) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        let attributes = MulticaRunAttributes(
            runId: snapshot.runId,
            threadId: snapshot.threadId,
            taskTitle: snapshot.taskTitle,
            agentName: snapshot.agentName,
            agentSymbol: snapshot.agentSymbol
        )
        let state = MulticaRunAttributes.ContentState(
            phase: .running,
            currentStep: snapshot.currentStep,
            startedAt: Date().addingTimeInterval(-TimeInterval(snapshot.elapsedSeconds)),
            elapsedSeconds: snapshot.elapsedSeconds,
            issueId: snapshot.issueId
        )

        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: ActivityContent(state: state, staleDate: nil),
                pushType: nil
            )
            tracked[snapshot.id] = Tracked(activity: ActivityHandle(activity: activity), state: state)
        } catch {
            // Denied in Settings, or the system's limit on concurrent activities was hit.
        }
    }

    private func update(_ entry: Tracked, with snapshot: RunActivitySnapshot) async {
        var state = entry.state
        state.currentStep = snapshot.currentStep
        state.elapsedSeconds = snapshot.elapsedSeconds
        state.issueId = snapshot.issueId
        switch snapshot.phase {
        case .running: state.phase = .running
        case .waitingReview: state.phase = .waitingReview
        case .finished: state.phase = .completed
        }

        let content = ActivityContent(state: state, staleDate: nil)

        switch state.phase {
        case .running:
            guard state != entry.state else { return }
            await entry.activity.update(content)
            tracked[snapshot.id] = Tracked(activity: entry.activity, state: state)

        case .waitingReview:
            guard state != entry.state else { return }
            // The alert expands the Dynamic Island and lights the Lock Screen once.
            var alert: AlertConfiguration?
            if entry.state.phase != .waitingReview, await shouldAlertOnReview() {
                alert = AlertConfiguration(
                    title: "\(snapshot.issueId ?? snapshot.taskTitle) 等待审批",
                    body: "\(snapshot.agentName) 已完成，等待你的 Review",
                    sound: .default
                )
            }
            await entry.activity.update(content, alert: alert)
            tracked[snapshot.id] = Tracked(activity: entry.activity, state: state)

        case .completed:
            let dismissal = ActivityUIDismissalPolicy.after(Date().addingTimeInterval(Self.dismissalDelay))

            if entry.state.phase == .waitingReview {
                // The review was decided.
                await entry.activity.end(content, dismissalPolicy: dismissal)
                tracked[snapshot.id] = nil
            } else if let deadline = entry.reviewGraceDeadline {
                if deadline <= Date() {
                    await entry.activity.end(content, dismissalPolicy: dismissal)
                    tracked[snapshot.id] = nil
                }
            } else {
                // Just completed: show it, and give the review gate a moment to arrive.
                await entry.activity.update(content)
                tracked[snapshot.id] = Tracked(
                    activity: entry.activity,
                    state: state,
                    reviewGraceDeadline: Date().addingTimeInterval(Self.reviewGracePeriod)
                )
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(Self.reviewGracePeriod + 0.1))
                    self?.scheduleSync()
                }
            }
        }
    }

    // MARK: - Background time

    /// Holds background time while a run is still running, so a short run can finish
    /// updating its activity after the user locks the phone.
    private func updateBackgroundTask() {
        let hasRunningActivity = tracked.values.contains { entry in
            entry.state.phase == .running || entry.reviewGraceDeadline != nil
        }

        if hasRunningActivity {
            backgroundHold.begin(name: "MulticaRunLiveActivity")
        } else {
            backgroundHold.end()
        }
    }

    private static func key(runId: String, threadId: String) -> String {
        "\(threadId)/\(runId)"
    }
}
#endif
