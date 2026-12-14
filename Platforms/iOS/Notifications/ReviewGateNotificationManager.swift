#if os(iOS)
import Foundation
import Observation
import UIKit
import UserNotifications
import MulticaCore

public enum ReviewGateNotificationIdentifier {
    public static let category = "REVIEW_GATE_CATEGORY"
    public static let approveAction = "APPROVE_ACTION"
    public static let rejectAction = "REJECT_ACTION"
}

/// What a review gate notification carries in `userInfo`. A remote push uses the same keys
/// next to `aps`:
///
///     {"aps": {"alert": {"title": "…", "body": "…"}, "category": "REVIEW_GATE_CATEGORY"},
///      "issue_id": "ISS-1042", "thread_id": "thread-lead", "workspace_id": "ws-1"}
struct ReviewGateNotificationPayload: Sendable, Equatable {
    static let issueIdKey = "issue_id"
    static let threadIdKey = "thread_id"
    static let workspaceIdKey = "workspace_id"

    let issueId: String
    let threadId: String?
    let workspaceId: String?

    init(issueId: String, threadId: String?, workspaceId: String? = nil) {
        self.issueId = issueId
        self.threadId = threadId
        self.workspaceId = workspaceId
    }

    init?(userInfo: [AnyHashable: Any]) {
        guard let issueId = userInfo[Self.issueIdKey] as? String, !issueId.isEmpty else {
            return nil
        }
        self.issueId = issueId
        self.threadId = userInfo[Self.threadIdKey] as? String
        self.workspaceId = userInfo[Self.workspaceIdKey] as? String
    }

    var userInfo: [String: String] {
        var result = [Self.issueIdKey: issueId]
        result[Self.threadIdKey] = threadId
        result[Self.workspaceIdKey] = workspaceId
        return result
    }
}

/// Interactive review gate notifications (SPEC.md §5.1): registers `REVIEW_GATE_CATEGORY`
/// with `APPROVE_ACTION` / `REJECT_ACTION`, applies the chosen action through `ChatStore`
/// without opening the app, and posts a local notification when a new gate appears.
@MainActor
public final class ReviewGateNotificationManager: NSObject, UNUserNotificationCenterDelegate {
    private let chatStore: ChatStore
    private let center: UNUserNotificationCenter
    private let ensureBootstrapped: (@MainActor () async -> Void)?
    private let activeWorkspaceId: (@MainActor () -> String?)?

    /// Tracks workspace epoch & hydration gating so historical gates are never announced as new
    /// and valid notifications are never prematurely withdrawn while background threads hydrate.
    private var baselineTracker: ReviewGateNotificationBaselineTracker
    private var isObserving = false

    public init(
        chatStore: ChatStore,
        center: UNUserNotificationCenter = .current(),
        ensureBootstrapped: (@MainActor () async -> Void)? = nil,
        activeWorkspaceId: (@MainActor () -> String?)? = nil
    ) {
        self.chatStore = chatStore
        self.center = center
        self.ensureBootstrapped = ensureBootstrapped
        self.activeWorkspaceId = activeWorkspaceId
        self.baselineTracker = ReviewGateNotificationBaselineTracker(initialEpoch: chatStore.workspaceDataEpoch)
    }

    // MARK: - Setup

    /// Must run before the app finishes launching, so that an action which launches the app
    /// in the background finds its delegate.
    public func activate() {
        center.delegate = self
        registerCategories()
    }

    public func registerCategories() {
        // Both decisions change the repository, so they ask for the device to be unlocked.
        let approve = UNNotificationAction(
            identifier: ReviewGateNotificationIdentifier.approveAction,
            title: "批准并合并",
            options: [.authenticationRequired],
            icon: UNNotificationActionIcon(systemImageName: "checkmark.circle")
        )
        let reject = UNNotificationAction(
            identifier: ReviewGateNotificationIdentifier.rejectAction,
            title: "拒绝",
            options: [.destructive, .authenticationRequired],
            icon: UNNotificationActionIcon(systemImageName: "xmark.circle")
        )
        let category = UNNotificationCategory(
            identifier: ReviewGateNotificationIdentifier.category,
            actions: [approve, reject],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
    }

    @discardableResult
    public func requestAuthorization() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    // MARK: - Local notifications for new gates

    /// Posts a notification for each review gate that becomes pending from now on, and
    /// withdraws it once the gate is decided.
    public func startObservingReviews() {
        guard !isObserving else { return }
        isObserving = true
        observe()
        syncPendingReviews()
    }

    private func observe() {
        withObservationTracking {
            // Observe coarse `summaryRevision` and hydration/epoch state instead of rescanning
            // all messages on every streaming token delta.
            _ = chatStore.summaryRevision
            _ = chatStore.isLoading
            _ = chatStore.isSwitchingWorkspace
            _ = chatStore.isHydratingBackgroundThreads
            _ = chatStore.workspaceDataEpoch
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.syncPendingReviews()
                self?.observe()
            }
        }
    }

    private func syncPendingReviews() {
        let pending = chatStore.pendingReviews
        let pendingByKey = Dictionary(
            pending.map { (Self.requestIdentifier(issueId: $0.issueId), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let pendingKeys = Set(pendingByKey.keys)

        let action = baselineTracker.evaluate(
            epoch: chatStore.workspaceDataEpoch,
            isLoading: chatStore.isLoading,
            isSwitchingWorkspace: chatStore.isSwitchingWorkspace,
            isHydratingBackgroundThreads: chatStore.isHydratingBackgroundThreads,
            hasThreads: !chatStore.threads.isEmpty,
            pendingKeys: pendingKeys
        )

        switch action {
        case .deferSync:
            return

        case .establishBaseline(let keeping):
            withdrawStaleNotifications(keeping: keeping)

        case .diff(let toAnnounce, let toWithdraw):
            for key in toAnnounce {
                if let review = pendingByKey[key] {
                    post(review)
                }
            }
            if !toWithdraw.isEmpty {
                let ids = Array(toWithdraw)
                center.removeDeliveredNotifications(withIdentifiers: ids)
                center.removePendingNotificationRequests(withIdentifiers: ids)
            }
        }
    }

    /// Notifications outlive the process. One left by an earlier launch for a gate that is
    /// no longer pending would offer actions on a decision that was already made.
    private func withdrawStaleNotifications(keeping pendingKeys: Set<String>) {
        Task {
            let stale = await center.deliveredNotifications()
                .filter { $0.request.content.categoryIdentifier == ReviewGateNotificationIdentifier.category }
                .map(\.request.identifier)
                .filter { !$0.hasPrefix(Self.failureIdentifierPrefix) && !pendingKeys.contains($0) }
            guard !stale.isEmpty else { return }
            center.removeDeliveredNotifications(withIdentifiers: stale)
        }
    }

    /// Whether a posted gate notification reaches the user as an alert.
    public func deliversAlerts() async -> Bool {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return settings.alertSetting == .enabled
        default:
            return false
        }
    }

    private func post(_ review: PendingReviewSummary) {
        let content = UNMutableNotificationContent()
        content.title = "\(review.issueId) 等待审批"
        content.subtitle = review.title
        content.body = "\(review.threadTitle) · \(review.filesChanged) 个文件 +\(review.additions) −\(review.deletions)"
        content.sound = .default
        content.categoryIdentifier = ReviewGateNotificationIdentifier.category
        content.threadIdentifier = review.threadId
        content.userInfo = ReviewGateNotificationPayload(
            issueId: review.issueId,
            threadId: review.threadId,
            workspaceId: activeWorkspaceId?()
        ).userInfo

        let request = UNNotificationRequest(
            identifier: Self.requestIdentifier(issueId: review.issueId),
            content: content,
            trigger: nil
        )
        center.add(request)
    }

    private static let failureIdentifierPrefix = "review-gate-failure-"

    private static func requestIdentifier(issueId: String) -> String {
        "review-gate-\(issueId)"
    }

    // MARK: - Actions

    /// Applies a notification action. Returns whether the decision was accepted.
    @discardableResult
    func handleAction(_ actionIdentifier: String, payload: ReviewGateNotificationPayload) async -> Bool {
        switch actionIdentifier {
        case ReviewGateNotificationIdentifier.approveAction:
            return await decide(.approved, payload: payload)
        case ReviewGateNotificationIdentifier.rejectAction:
            return await decide(.rejected, payload: payload)
        case UNNotificationDefaultActionIdentifier:
            ShellDeepLinkCenter.shared.open(
                .review(
                    issueId: payload.issueId,
                    threadId: payload.threadId,
                    workspaceId: payload.workspaceId
                )
            )
            return true
        default:
            return false
        }
    }

    private func decide(_ decision: ReviewDecision, payload: ReviewGateNotificationPayload) async -> Bool {
        // A lock-screen action may launch the app in the background before any SwiftUI scene
        // runs `coordinator.bootstrap()`. Bootstrap first so Live credentials/service are active.
        if let ensureBootstrapped {
            await ensureBootstrapped()
        }
        if chatStore.threads.isEmpty {
            await chatStore.loadInitialData()
        }
        if let threadId = payload.threadId, chatStore.messages(for: threadId).isEmpty {
            await chatStore.loadMessages(for: threadId)
        } else if chatStore.isHydratingBackgroundThreads {
            await chatStore.waitForBackgroundHydration()
        }

        let accepted = await chatStore.resolveReview(
            issueId: payload.issueId,
            in: payload.threadId,
            decision: decision,
            comment: decision == .rejected ? "Rejected from notification" : nil
        )
        if !accepted {
            postFailure(decision, payload: payload)
        }
        return accepted
    }

    /// The action ran silently, so a failure has to be surfaced as its own notification.
    private func postFailure(_ decision: ReviewDecision, payload: ReviewGateNotificationPayload) {
        let content = UNMutableNotificationContent()
        content.title = decision == .approved ? "\(payload.issueId) 批准失败" : "\(payload.issueId) 拒绝失败"
        content.body = "操作没有生效，请打开 MulticaBot 重试。"
        content.sound = .default
        content.categoryIdentifier = ReviewGateNotificationIdentifier.category
        content.userInfo = payload.userInfo

        center.add(
            UNNotificationRequest(
                identifier: Self.failureIdentifierPrefix + payload.issueId,
                content: content,
                trigger: nil
            )
        )
    }

    // MARK: - UNUserNotificationCenterDelegate

    // The completion handler forms are used on purpose. With the `async` forms Swift calls
    // the system's completion handler from a background thread once the method returns, and
    // UIKit then aborts the app ("call must be made on main thread") while it updates the
    // snapshot for the handled response.

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let content = notification.request.content
        let payload = ReviewGateNotificationPayload(userInfo: content.userInfo)
        let completion = PresentationCompletion(call: completionHandler)

        Task { @MainActor in
            if let payload, self.shouldSuppressForegroundAlert(for: payload) {
                completion.call([])
            } else {
                completion.call([.banner, .list, .sound])
            }
        }
    }

    private func shouldSuppressForegroundAlert(for payload: ReviewGateNotificationPayload) -> Bool {
        guard UIApplication.shared.applicationState == .active else { return false }
        if let targetWorkspaceId = payload.workspaceId,
           !targetWorkspaceId.isEmpty,
           let currentWorkspaceId = activeWorkspaceId?(),
           targetWorkspaceId != currentWorkspaceId {
            return false
        }
        guard let selectedThreadId = chatStore.selectedThreadId else { return false }
        if let threadId = payload.threadId, selectedThreadId == threadId {
            return true
        }
        if let selectedThread = chatStore.threads.first(where: { $0.id == selectedThreadId }) {
            let normalizedIssue = payload.issueId.trimmingCharacters(in: .whitespacesAndNewlines)
            if selectedThread.activeIssueId == normalizedIssue
                || selectedThread.issueIdentifier?.caseInsensitiveCompare(normalizedIssue) == .orderedSame
                || selectedThread.id == "\(ChatThread.issueIDPrefix)\(normalizedIssue)" {
                return true
            }
        }
        return false
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let content = response.notification.request.content
        let actionIdentifier = response.actionIdentifier
        guard content.categoryIdentifier == ReviewGateNotificationIdentifier.category,
              let payload = ReviewGateNotificationPayload(userInfo: content.userInfo) else {
            completionHandler()
            return
        }

        let completion = ResponseCompletion(call: completionHandler)
        Task { @MainActor in
            await self.handleAction(actionIdentifier, payload: payload)
            completion.call()
        }
    }
}

/// Carries the system's completion handler to the main actor, where it has to be called.
private struct ResponseCompletion: @unchecked Sendable {
    let call: () -> Void
}

private struct PresentationCompletion: @unchecked Sendable {
    let call: (UNNotificationPresentationOptions) -> Void
}
#endif
