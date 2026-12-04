#if os(iOS)
#if canImport(UserNotifications)
import Foundation
import UserNotifications

public enum ReviewGateNotificationIdentifier {
    public static let category = "REVIEW_GATE_CATEGORY"
    public static let approveAction = "APPROVE_ACTION"
    public static let rejectAction = "REJECT_ACTION"
}

/// Interactive notification registration placeholder for Lock Screen PR approval (SPEC.md §5.1).
///
/// TODO: Step 4 - Implement `UNUserNotificationCenterDelegate` handler that invokes
/// `MulticaAPIClient.submitReviewDecision` on background notification actions.
@MainActor
public final class ReviewGateNotificationManager {
    public init() {}

    public func registerCategories() {
        let approve = UNNotificationAction(
            identifier: ReviewGateNotificationIdentifier.approveAction,
            title: "Approve & Merge",
            options: [.authenticationRequired]
        )

        let reject = UNNotificationAction(
            identifier: ReviewGateNotificationIdentifier.rejectAction,
            title: "Reject",
            options: [.destructive, .authenticationRequired]
        )

        let category = UNNotificationCategory(
            identifier: ReviewGateNotificationIdentifier.category,
            actions: [approve, reject],
            intentIdentifiers: [],
            options: []
        )

        UNUserNotificationCenter.current().setNotificationCategories([category])
    }
}
#endif
#endif
