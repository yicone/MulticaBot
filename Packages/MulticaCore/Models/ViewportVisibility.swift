import Foundation

/// Pure geometry and animation-gating rules used by non-lazy conversation rows (such as
/// `LiveRunPillView` and streaming bubbles) so off-screen rows pause continuous animations
/// and consume zero idle CPU.
public enum ViewportVisibility {
    /// Returns whether an item spanning `itemMinY...itemMaxY` in a scroll view's coordinate
    /// space intersects the visible vertical viewport `viewportMinY...viewportMaxY`.
    public static func isVisible(
        itemMinY: Double,
        itemMaxY: Double,
        viewportMinY: Double,
        viewportMaxY: Double,
        margin: Double = 0
    ) -> Bool {
        guard viewportMaxY > viewportMinY, itemMaxY >= itemMinY else {
            return false
        }
        return itemMaxY >= (viewportMinY - margin) && itemMinY <= (viewportMaxY + margin)
    }

    /// Returns whether a continuous row animation (spinner, blinking cursor) should tick.
    public static func shouldAnimate(
        isActive: Bool,
        isVisibleInViewport: Bool,
        isSceneActive: Bool,
        reduceMotion: Bool
    ) -> Bool {
        isActive && isVisibleInViewport && isSceneActive && !reduceMotion
    }
}
