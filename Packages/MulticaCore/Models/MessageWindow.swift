import Foundation

/// Which part of a thread the conversation view lays out: its most recent messages, with
/// earlier ones revealed a page at a time.
///
/// The conversation lays out every row it shows (see `ConversationView`), so the number of
/// rows has to stay bounded however long the thread's history is.
public struct MessageWindow: Sendable, Equatable {
    /// Messages shown when a thread opens, and added by each `showEarlier()`.
    public static let pageSize = 200

    /// The window's start only moves in steps of this many messages while new ones arrive,
    /// so a reader near the top does not lose a row with every new message.
    public static let trimStride = 50

    /// The fewest messages shown when the thread has at least that many.
    public private(set) var minimumCount: Int

    /// How many additional messages each `showEarlier()` reveals.
    public let stepSize: Int

    /// Start index of the visible tail moves in steps of this many messages.
    /// Defaults to `trimStride` so existing callers keep the historical window.
    public let alignmentStride: Int

    public init(
        minimumCount: Int = MessageWindow.pageSize,
        stepSize: Int = MessageWindow.pageSize,
        alignmentStride: Int = MessageWindow.trimStride
    ) {
        self.minimumCount = max(1, minimumCount)
        self.stepSize = max(1, stepSize)
        self.alignmentStride = max(1, alignmentStride)
    }

    /// The indices shown out of `total` messages: always through the latest one.
    public func visibleRange(of total: Int) -> Range<Int> {
        guard total > minimumCount else { return 0..<max(0, total) }
        let overflow = total - minimumCount
        return (overflow / alignmentStride) * alignmentStride..<total
    }

    /// How many earlier messages are not shown.
    public func hiddenCount(of total: Int) -> Int {
        visibleRange(of: total).lowerBound
    }

    /// How many more messages the next `showEarlier()` reveals.
    public func nextPageCount(of total: Int) -> Int {
        min(hiddenCount(of: total), stepSize)
    }

    /// Reveals one more page of earlier messages.
    public mutating func showEarlier() {
        minimumCount += stepSize
    }

    /// Expands the window just enough so `index` (in `0..<total`) is included in
    /// `visibleRange(of: total)`. Returns `true` if the window expanded.
    @discardableResult
    public mutating func revealIndex(_ index: Int, total: Int) -> Bool {
        guard total > 0, index >= 0, index < total else { return false }
        let range = visibleRange(of: total)
        guard index < range.lowerBound else { return false }
        let needed = total - index
        minimumCount = max(minimumCount, needed)
        return true
    }
}
