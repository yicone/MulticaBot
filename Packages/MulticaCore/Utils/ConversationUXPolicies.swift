import Foundation
import Observation

/// Quantized jump-to-bottom button visibility. Crossing the threshold flips a boolean;
/// in-between distances do not produce a new published value.
public enum ScrollToBottomButtonPolicy: Sendable {
    /// Show the floating button once the reader is more than this far from the end.
    public static let showThreshold: Double = 200

    public static func shouldShowButton(distanceFromBottom: Double) -> Bool {
        distanceFromBottom > showThreshold
    }

    /// Distance from the viewport's lower edge to the end of the content.
    public static func distanceFromBottom(contentEndOffset: Double, viewportHeight: Double) -> Double {
        contentEndOffset - viewportHeight
    }
}

/// Isolated jump-button flags. The conversation timeline must not read these during
/// layout; only the overlay button observes them.
@MainActor
@Observable
public final class ScrollToBottomButtonState {
    public private(set) var isVisible: Bool = false
    public private(set) var hasNewMessages: Bool = false

    public init() {}

    public func noteDistanceFromBottom(_ distance: Double) {
        let visible = ScrollToBottomButtonPolicy.shouldShowButton(distanceFromBottom: distance)
        guard visible != isVisible else { return }
        isVisible = visible
        if !visible {
            hasNewMessages = false
        }
    }

    public func noteIncomingContent(isAwayFromBottom: Bool) {
        guard isAwayFromBottom else { return }
        if !hasNewMessages {
            hasNewMessages = true
        }
        if !isVisible {
            isVisible = true
        }
    }

    public func noteReturnedToBottom() {
        if isVisible { isVisible = false }
        if hasNewMessages { hasNewMessages = false }
    }
}

/// Manual session-list refresh must keep the current rows, selection, and reading position.
public enum ManualThreadListRefreshPolicy: Sendable {
    /// Full-screen / sidebar blocking loaders stay off while a populated list is refreshing.
    public static func showsBlockingLoader(isRefreshing: Bool, hasThreads: Bool) -> Bool {
        isRefreshing && !hasThreads
    }

    public static func preservedSelection(
        currentSelection: String?,
        refreshedThreadIds: [String]
    ) -> String? {
        guard let currentSelection, !currentSelection.isEmpty else { return currentSelection }
        if refreshedThreadIds.contains(currentSelection) {
            return currentSelection
        }
        return currentSelection
    }
}

/// Chat session rename validation matching Multica `PATCH /api/chat/sessions/{id}`.
public enum ChatSessionRenamePolicy: Sendable {
    /// Official backend cap (`chatSessionTitleMaxLen` in `server/internal/handler/chat.go`).
    public static let maxTitleLength = 200

    public static func normalizedTitle(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.unicodeScalars.count <= maxTitleLength else { return nil }
        return trimmed
    }
}

/// Official Multica web URLs for Chat and Issue resources.
public enum MulticaWebLinkCopy: Sendable {
    public static func webURL(for thread: ChatThread, profile: ServerProfile?) -> URL? {
        MulticaAppLinkBuilder.links(for: thread, profile: profile).webURL
    }

    public static func webURLString(for thread: ChatThread, profile: ServerProfile?) -> String? {
        webURL(for: thread, profile: profile)?.absoluteString
    }
}
