import Foundation

/// Decides when a conversation's message list should stay pinned to its end.
///
/// The list follows new content and a shrinking viewport (keyboard, growing composer) only
/// while the reader is already at the end, never while they are scrolled up in history.
/// The view reports what it measures; the decisions live here so they can be tested.
public struct BottomFollowState: Sendable, Equatable {
    /// How far below the viewport's lower edge the end of the content may sit and still
    /// count as being at the end. Covers the bounce and sub-point rounding.
    public static let bottomTolerance: Double = 24

    /// A shrinking viewport pushes the end of the content out of view just before the new
    /// height is reported. Within this interval the reader still counts as at the end.
    public static let lossGraceInterval: TimeInterval = 0.6

    /// Height changes below this are layout noise, not a keyboard or a composer line.
    public static let minimumShrink: Double = 1

    public private(set) var isAtBottom: Bool
    public private(set) var leftBottomAt: Date?
    public private(set) var viewportHeight: Double

    /// A conversation opens at its end.
    public init(isAtBottom: Bool = true, viewportHeight: Double = 0) {
        self.isAtBottom = isAtBottom
        self.viewportHeight = viewportHeight
    }

    /// Whether the end of the content, at `contentEndOffset` below the viewport's top edge,
    /// is in view.
    public static func isAtBottom(contentEndOffset: Double, viewportHeight: Double) -> Bool {
        contentEndOffset <= viewportHeight + bottomTolerance
    }

    /// Records whether the end of the content is in view.
    public mutating func bottomVisibilityChanged(_ isVisible: Bool, at now: Date = .now) {
        guard isVisible != isAtBottom else { return }
        isAtBottom = isVisible
        leftBottomAt = isVisible ? nil : now
    }

    /// Whether the reader is at the end, or was until a moment ago.
    public func wasAtBottom(at now: Date = .now) -> Bool {
        if isAtBottom { return true }
        guard let leftBottomAt else { return false }
        return now.timeIntervalSince(leftBottomAt) < Self.lossGraceInterval
    }

    /// Records the viewport's new height and returns whether the list should scroll to its
    /// end: only when the viewport shrank under a reader who was at the end.
    public mutating func viewportHeightChanged(to newHeight: Double, at now: Date = .now) -> Bool {
        let didShrink = newHeight < viewportHeight - Self.minimumShrink
        viewportHeight = newHeight
        return didShrink && wasAtBottom(at: now)
    }

    /// Whether new or changed content should pull the list to its end. The reader's own
    /// prompt always does, since sending it is asking to see the answer.
    public func shouldFollowContentChange(lastMessageIsOwnPrompt: Bool) -> Bool {
        isAtBottom || lastMessageIsOwnPrompt
    }
}
