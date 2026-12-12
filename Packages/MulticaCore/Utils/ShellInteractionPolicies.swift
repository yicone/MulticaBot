import Foundation

/// Pure-Swift routing policy for Issue / Review Gate notification deep links.
///
/// Ensures iOS notification taps land directly on the Issue detail thread rather than
/// stacking the Diff sheet on top of it (which previously caused Back -> Issue Detail).
public enum IssueNotificationNavigationPolicy {
    public struct ResolvedTarget: Sendable, Equatable {
        public let threadId: String
        public let shouldAutoPresentDiff: Bool

        public init(threadId: String, shouldAutoPresentDiff: Bool) {
            self.threadId = threadId
            self.shouldAutoPresentDiff = shouldAutoPresentDiff
        }
    }

    /// Resolves which thread an Issue / Review Gate notification should open, and whether
    /// Diff should be auto-presented immediately.
    ///
    /// On iOS (`isMobilePlatform == true`), `shouldAutoPresentDiff` is ALWAYS `false` so
    /// the user lands directly on the Issue detail screen and Back returns to the previous view.
    public static func resolveReviewTarget(
        issueId: String,
        preferredThreadId: String?,
        threads: [ChatThread],
        messagesByThread: [String: [ChatMessageItem]],
        isMobilePlatform: Bool
    ) -> ResolvedTarget? {
        let normalizedIssueId = issueId.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Direct match on preferredThreadId if loaded.
        if let preferredThreadId,
           threads.contains(where: { $0.id == preferredThreadId }) {
            return ResolvedTarget(
                threadId: preferredThreadId,
                shouldAutoPresentDiff: !isMobilePlatform
            )
        }

        // 2. Match dedicated Issue thread by activeIssueId, issueIdentifier, or canonical issue thread ID.
        let canonicalIssueThreadId = ChatThread.issueThreadId(issueId: normalizedIssueId)
        if let issueThread = threads.first(where: { thread in
            thread.id == canonicalIssueThreadId
                || thread.activeIssueId == normalizedIssueId
                || (thread.issueIdentifier?.caseInsensitiveCompare(normalizedIssueId) == .orderedSame)
        }) {
            return ResolvedTarget(
                threadId: issueThread.id,
                shouldAutoPresentDiff: !isMobilePlatform
            )
        }

        // 3. Fallback: scan loaded thread messages for a matching reviewGate card.
        for thread in threads {
            let messages = messagesByThread[thread.id] ?? []
            let hasGate = messages.contains { item in
                if case .reviewGate(let existingIssueId, _, _, _, _, _, _) = item.content {
                    return existingIssueId == normalizedIssueId
                }
                return false
            }
            if hasGate {
                return ResolvedTarget(
                    threadId: thread.id,
                    shouldAutoPresentDiff: !isMobilePlatform
                )
            }
        }

        return nil
    }
}

/// Pure-Swift layout & hover-hysteresis policy for the macOS right-edge Conversation Outline.
public enum ConversationOutlineHoverPolicy {
    /// Trailing inset reserved for the native macOS vertical scrollbar (~15-16pt) + safety gap.
    public static let minimapTrailingPadding: Double = 22
    /// Trailing inset for the floating outline card so it clears both scrollbar and minimap.
    public static let floatingCardTrailingPadding: Double = 50
    /// Short hover-in delay before auto-expanding the floating card (prevents accidental flicker).
    public static let openDelayMilliseconds: Int = 140
    /// Grace delay after pointer leaves both minimap and card (allows crossing the gap smoothly).
    public static let closeGraceMilliseconds: Int = 280

    /// Returns `true` when the floating outline overlay should stay visible.
    public static func shouldRemainExpanded(
        isHoveringMinimap: Bool,
        isHoveringCard: Bool,
        isPinnedOpen: Bool
    ) -> Bool {
        isHoveringMinimap || isHoveringCard || isPinnedOpen
    }
}
