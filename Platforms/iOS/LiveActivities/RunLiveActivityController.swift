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
        var relevanceScore: Double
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
    /// Snapshot keys whose `Activity.request` is currently executing off-main, preventing duplicate starts.
    private var pendingStartKeys: Set<String> = []
    /// Ended activities that are still on the Lock Screen until their dismissal date.
    private var lingering: [ActivityHandle] = []
    /// Runs that already existed when observation began. Only runs launched afterwards
    /// start an activity, so history does not flood the Lock Screen.
    private var baselineRunIds: Set<String>?
    private var lastObservedEpoch: UInt64
    private var isStarted = false
    private var needsSync = false
    private var syncTask: Task<Void, Never>?
    private let backgroundHold = BackgroundTaskHold()

    init(chatStore: ChatStore) {
        self.chatStore = chatStore
        self.lastObservedEpoch = chatStore.workspaceDataEpoch
    }

    var activeActivityCount: Int {
        tracked.count
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        observe()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.adoptExistingActivitiesOffMain()
            self.scheduleSync()
        }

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
            // Observe coarse `summaryRevision` and hydration/epoch state instead of recomputing
            // `runActivitySnapshots` on every streaming text chunk.
            _ = chatStore.summaryRevision
            _ = chatStore.isLoading
            _ = chatStore.isSwitchingWorkspace
            _ = chatStore.isHydratingBackgroundThreads
            _ = chatStore.workspaceDataEpoch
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

    /// Applies the store's current runs and returns once the activities are requested, for
    /// a caller that has to finish before its permission to start one ends.
    func syncNow() async {
        scheduleSync()
        await syncTask?.value
    }

    /// Activities outlive the process; pick up active ones from a previous launch off-main so
    /// synchronous `liveactivitiesd` XPC never stalls Thread 0 during startup.
    private func adoptExistingActivitiesOffMain() async {
        struct AdoptedSnapshot: Sendable {
            let active: [(key: String, handle: ActivityHandle, state: MulticaRunAttributes.ContentState, relevanceScore: Double)]
            let ended: [ActivityHandle]
        }

        let adopted = await Task.detached(priority: .utility) { () -> AdoptedSnapshot in
            var active: [(key: String, handle: ActivityHandle, state: MulticaRunAttributes.ContentState, relevanceScore: Double)] = []
            var ended: [ActivityHandle] = []
            for activity in Activity<MulticaRunAttributes>.activities {
                let handle = ActivityHandle(activity: activity)
                switch activity.activityState {
                case .active, .stale, .pending:
                    let key = Self.key(runId: activity.attributes.runId, threadId: activity.attributes.threadId)
                    active.append((key, handle, activity.content.state, activity.content.relevanceScore))
                case .ended:
                    ended.append(handle)
                case .dismissed:
                    break
                @unknown default:
                    break
                }
            }
            return AdoptedSnapshot(active: active, ended: ended)
        }.value

        for entry in adopted.active where tracked[entry.key] == nil {
            tracked[entry.key] = Tracked(
                activity: entry.handle,
                state: entry.state,
                relevanceScore: entry.relevanceScore
            )
        }
        lingering.append(contentsOf: adopted.ended)
    }

    // MARK: - Sync

    private func sync() async {
        if chatStore.workspaceDataEpoch != lastObservedEpoch {
            lastObservedEpoch = chatStore.workspaceDataEpoch
            baselineRunIds = nil
        }
        if chatStore.isSwitchingWorkspace {
            baselineRunIds = nil
            return
        }
        // Threads arrive before their messages during the first load and secondary threads
        // hydrate asynchronously; wait until hydration finishes before establishing baseline.
        guard !chatStore.isLoading, !chatStore.isHydratingBackgroundThreads, !chatStore.threads.isEmpty else {
            return
        }
        let snapshots = chatStore.runActivitySnapshots

        let snapshotsByKey = Dictionary(snapshots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let relevanceScores = RunLiveActivityPolicy.relevanceScores(for: snapshots)

        if baselineRunIds == nil {
            baselineRunIds = Set(snapshots.map(\.id))
        }
        let baseline = baselineRunIds ?? []

        // Activities whose run is gone, for example after the data source was reset.
        for (key, entry) in tracked where snapshotsByKey[key] == nil {
            await entry.activity.end(nil, dismissalPolicy: .immediate)
            tracked[key] = nil
        }

        for snapshot in snapshots {
            let relevance = relevanceScores[snapshot.id] ?? RunLiveActivityPolicy.relevanceScore(for: snapshot.stage)
            if let entry = tracked[snapshot.id] {
                await update(entry, with: snapshot, relevanceScore: relevance)
            } else if !pendingStartKeys.contains(snapshot.id),
                      RunLiveActivityPolicy.shouldStartActivity(
                          for: snapshot,
                          baselineKeys: baseline,
                          trackedKeys: Set(tracked.keys)
                      ) {
                await startActivityOffMain(for: snapshot, relevanceScore: relevance)
                if tracked[snapshot.id] != nil {
                    await dismissLingering()
                }
            }
        }

        updateBackgroundTask()
    }

    /// Executes `ActivityAuthorizationInfo` and `Activity.request` off `@MainActor` so
    /// synchronous `com.apple.liveactivitiesd.xpc.ActivityClient` XPC can never stall Thread 0
    /// or trigger a FrontBoard `0x8BADF00D` watchdog termination.
    private func startActivityOffMain(for snapshot: RunActivitySnapshot, relevanceScore: Double) async {
        guard UIApplication.shared.applicationState != .background else { return }
        guard !pendingStartKeys.contains(snapshot.id), tracked[snapshot.id] == nil else { return }
        pendingStartKeys.insert(snapshot.id)
        defer { pendingStartKeys.remove(snapshot.id) }

        let requestEpoch = lastObservedEpoch
        let attributes = MulticaRunAttributes(
            runId: snapshot.runId,
            threadId: snapshot.threadId,
            taskTitle: snapshot.taskTitle,
            agentName: snapshot.agentName,
            agentSymbol: snapshot.agentSymbol
        )
        let initialPhase: MulticaRunAttributes.ContentState.Phase
        switch snapshot.phase {
        case .running: initialPhase = .running
        case .waitingReview: initialPhase = .waitingReview
        case .finished: initialPhase = .completed
        }
        let state = MulticaRunAttributes.ContentState(
            phase: initialPhase,
            currentStep: snapshot.currentStep,
            startedAt: Date().addingTimeInterval(-TimeInterval(snapshot.elapsedSeconds)),
            elapsedSeconds: snapshot.elapsedSeconds,
            issueId: snapshot.issueId,
            outcome: snapshot.outcome
        )
        let content = Self.content(for: state, relevanceScore: relevanceScore)

        let handle: ActivityHandle? = await Task.detached(priority: .utility) {
            guard ActivityAuthorizationInfo().areActivitiesEnabled else { return nil }
            do {
                let activity = try Activity.request(
                    attributes: attributes,
                    content: content,
                    pushType: nil
                )
                return ActivityHandle(activity: activity)
            } catch {
                // Denied in Settings, or the system's limit on concurrent activities was hit.
                return nil
            }
        }.value

        guard let handle else { return }

        // If the workspace switched or the run already disappeared while `Activity.request`
        // was in flight, immediately dismiss the stale activity instead of leaking it.
        let stillValid = requestEpoch == lastObservedEpoch
            && !chatStore.isSwitchingWorkspace
            && chatStore.runActivitySnapshots.contains(where: { $0.id == snapshot.id })
        guard stillValid, tracked[snapshot.id] == nil else {
            await handle.end(nil, dismissalPolicy: .immediate)
            return
        }

        tracked[snapshot.id] = Tracked(
            activity: handle,
            state: state,
            relevanceScore: relevanceScore
        )
    }

    private func update(_ entry: Tracked, with snapshot: RunActivitySnapshot, relevanceScore: Double) async {
        var state = entry.state
        state.currentStep = snapshot.currentStep
        state.elapsedSeconds = snapshot.elapsedSeconds
        state.issueId = snapshot.issueId
        switch snapshot.phase {
        case .running: state.phase = .running
        case .waitingReview: state.phase = .waitingReview
        case .finished: state.phase = .completed
        }
        state.outcome = snapshot.outcome

        let content = Self.content(for: state, relevanceScore: relevanceScore)
        let relevanceChanged = entry.relevanceScore != relevanceScore

        switch state.phase {
        case .running:
            guard state != entry.state || relevanceChanged else { return }
            await entry.activity.update(content)
            tracked[snapshot.id] = Tracked(
                activity: entry.activity,
                state: state,
                relevanceScore: relevanceScore
            )

        case .waitingReview:
            guard state != entry.state || relevanceChanged else { return }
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
            tracked[snapshot.id] = Tracked(
                activity: entry.activity,
                state: state,
                relevanceScore: relevanceScore
            )

        case .completed:
            if entry.state.phase == .waitingReview {
                // The review was decided.
                await finish(entry, key: snapshot.id, content: content)
            } else if let deadline = entry.reviewGraceDeadline {
                if deadline <= Date() {
                    await finish(entry, key: snapshot.id, content: content)
                }
            } else {
                // Just completed: show it, and give the review gate a moment to arrive.
                await entry.activity.update(content)
                tracked[snapshot.id] = Tracked(
                    activity: entry.activity,
                    state: state,
                    relevanceScore: relevanceScore,
                    reviewGraceDeadline: Date().addingTimeInterval(Self.reviewGracePeriod)
                )
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(Self.reviewGracePeriod + 0.1))
                    self?.scheduleSync()
                }
            }
        }
    }

    /// Ends a finished run's activity. Alone, it stays on the Lock Screen for a while as a
    /// receipt. The Lock Screen keeps an app's activities in the order they started, so an
    /// ended one would sit on top of a run that is still going and hide it; in that case,
    /// and as soon as another run starts, it is removed at once.
    private func finish(
        _ entry: Tracked,
        key: String,
        content: ActivityContent<MulticaRunAttributes.ContentState>
    ) async {
        tracked[key] = nil
        switch RunLiveActivityPolicy.dismissalStrategy(
            remainingActiveCount: tracked.count,
            defaultDelay: Self.dismissalDelay
        ) {
        case .afterDelay(let delay):
            let dismissal = ActivityUIDismissalPolicy.after(Date().addingTimeInterval(delay))
            await entry.activity.end(content, dismissalPolicy: dismissal)
            lingering.append(entry.activity)
        case .immediate:
            await entry.activity.end(content, dismissalPolicy: .immediate)
        }
    }

    private func dismissLingering() async {
        let ended = lingering
        lingering = []
        for activity in ended {
            await activity.end(nil, dismissalPolicy: .immediate)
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

    /// When several runs have an activity, the system gives the Dynamic Island to the most
    /// relevant one: a run waiting for a decision comes before one that is still running.
    private static func content(
        for state: MulticaRunAttributes.ContentState,
        relevanceScore: Double
    ) -> ActivityContent<MulticaRunAttributes.ContentState> {
        ActivityContent(state: state, staleDate: nil, relevanceScore: relevanceScore)
    }

    private nonisolated static func key(runId: String, threadId: String) -> String {
        "\(threadId)/\(runId)"
    }
}
#endif
