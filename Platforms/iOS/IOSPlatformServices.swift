#if os(iOS)
import AppIntents
import UIKit
import UserNotifications
import MulticaCore

/// Anchors `UNUserNotificationCenter.current().delegate` before
/// `application(_:didFinishLaunchingWithOptions:)` returns (Apple requirement for cold-launch
/// notification taps & background lock-screen actions).
@MainActor
final class MulticaIOSAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        IOSPlatformServices.activeInstance?.notifications.activate()
        return true
    }
}

/// The iOS native integrations, created once at launch: Live Activities, the task dispatch
/// App Intent's dependency, and interactive review notifications.
@MainActor
final class IOSPlatformServices {
    static private(set) var activeInstance: IOSPlatformServices?

    let liveActivities: RunLiveActivityController
    let notifications: ReviewGateNotificationManager
    let taskDispatcher: MulticaTaskDispatcher

    /// Returns a process-scoped instance so SwiftUI recreating `MulticaBotApp` never spawns
    /// duplicate notification or Live Activity observation loops.
    static func shared(
        chatStore: ChatStore,
        ensureBootstrapped: (@MainActor () async -> Void)? = nil,
        activeWorkspaceId: (@MainActor () -> String?)? = nil
    ) -> IOSPlatformServices {
        if let existing = activeInstance, existing.chatStore === chatStore {
            return existing
        }
        let created = IOSPlatformServices(
            chatStore: chatStore,
            ensureBootstrapped: ensureBootstrapped,
            activeWorkspaceId: activeWorkspaceId
        )
        activeInstance = created
        return created
    }

    private let chatStore: ChatStore

    /// Everything here also has to work when the system launches the app in the background
    /// for an intent or a notification action, before any scene exists.
    init(
        chatStore: ChatStore,
        ensureBootstrapped: (@MainActor () async -> Void)? = nil,
        activeWorkspaceId: (@MainActor () -> String?)? = nil
    ) {
        self.chatStore = chatStore
        liveActivities = RunLiveActivityController(chatStore: chatStore)
        notifications = ReviewGateNotificationManager(
            chatStore: chatStore,
            ensureBootstrapped: ensureBootstrapped,
            activeWorkspaceId: activeWorkspaceId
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
