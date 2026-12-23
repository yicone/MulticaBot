import Foundation

/// Wheel routing for nested horizontal scrollers and read-only timeline text.
///
/// On macOS a SwiftUI `ScrollView(.horizontal)` consumes `scrollWheel(with:)` even
/// when the gesture is vertical, so the conversation timeline never moves. Nested
/// chrome should keep a gesture only when the horizontal delta dominates.
public enum ScrollWheelPassthroughPolicy: Sendable {
    /// `true` when the parent timeline should receive the event.
    public static func shouldForwardToParent(deltaX: Double, deltaY: Double) -> Bool {
        abs(deltaY) > abs(deltaX)
    }

    /// Read-only message text never owns scrolling; every wheel event belongs upstream.
    public static func readOnlyTextShouldForwardWheel(deltaX: Double, deltaY: Double) -> Bool {
        _ = (deltaX, deltaY)
        return true
    }
}
