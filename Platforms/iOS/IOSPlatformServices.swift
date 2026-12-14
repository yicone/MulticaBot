#if os(iOS)
import AppIntents
import MulticaCore

/// The iOS native integrations, created once at launch: Live Activities, the task dispatch
/// App Intent's dependency, and interactive review notifications.
@MainActor
final class IOSPlatformServices {
    let liveActivities: RunLiveActivityController
    let notifications: ReviewGateNotificationManager
    let taskDispatcher: MulticaTaskDispatcher

    /// Everything here also has to work when the system launches the app in the background
    /// for an intent or a notification action, before any scene exists.
    init(
        chatStore: ChatStore,
        ensureBootstrapped: (@MainActor () async -> Void)? = nil
    ) {
        liveActivities = RunLiveActivityController(chatStore: chatStore)
        notifications = ReviewGateNotificationManager(
            chatStore: chatStore,
            ensureBootstrapped: ensureBootstrapped
        )
        taskDispatcher = MulticaTaskDispatcher(
            chatStore: chatStore,
            ensureBootstrapped: ensureBootstrapped
        )

        notifications.activate()
        notifications.startObservingReviews()

        // One event, one alert: the gate notification carries the actions, so the Live
        // Activity only alerts by itself when that notification would not be shown.
        let notifications = notifications
        liveActivities.shouldAlertOnReview = {
            await !notifications.deliversAlerts()
        }
        liveActivities.start()

        let liveActivities = liveActivities
        taskDispatcher.syncLiveActivities = {
            await liveActivities.syncNow()
        }

        let dispatcher = taskDispatcher
        AppDependencyManager.shared.add(dependency: dispatcher)
        MulticaAppShortcuts.updateAppShortcutParameters()
    }

    /// Called once the main interface is on screen.
    func didShowInterface() async {
        await notifications.requestAuthorization()
    }
}
#endif
