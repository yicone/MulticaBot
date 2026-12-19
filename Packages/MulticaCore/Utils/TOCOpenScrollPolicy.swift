import Foundation

/// Chooses the table-of-contents row that should be visible when the outline opens.
///
/// The floating card must land on the turn nearest the current timeline viewport.
/// When the reader is parked on the latest messages, that is the last row.
public enum TOCOpenScrollPolicy: Sendable {
    /// Bottom-parked timelines can report a tick a few rows above the newest turn.
    /// Treat that neighborhood as "latest" so the card opens on the last row.
    public static let nearEndCount = 8

    public static func initialNodeId(activeNodeId: UUID?, itemIds: [UUID]) -> UUID? {
        guard !itemIds.isEmpty else { return nil }
        guard let activeNodeId, let index = itemIds.firstIndex(of: activeNodeId) else {
            return itemIds.last
        }
        if itemIds.count - index <= nearEndCount {
            return itemIds.last
        }
        return activeNodeId
    }

    public static func opensAtLatest(activeNodeId: UUID?, itemIds: [UUID]) -> Bool {
        guard let last = itemIds.last else { return false }
        return initialNodeId(activeNodeId: activeNodeId, itemIds: itemIds) == last
    }
}
