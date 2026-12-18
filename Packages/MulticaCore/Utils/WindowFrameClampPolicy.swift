import Foundation

/// Axis-aligned window or screen rectangle in the same coordinate space.
public struct WindowFrameRect: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
}

/// Keeps the main window inside a screen's `visibleFrame`.
///
/// SwiftUI `WindowGroup` restores `NSWindow Frame` from `UserDefaults`. A corrupted
/// persisted height (taller than the display) otherwise survives launch and pushes
/// the composer, linked-issue bar, and sidebar footer off-screen.
public enum WindowFrameClampPolicy: Sendable {
    public static let defaultWidth: Double = 1200
    public static let defaultHeight: Double = 800
    public static let minWidth: Double = 960
    public static let minHeight: Double = 640

    public static func clamped(_ frame: WindowFrameRect, to visible: WindowFrameRect) -> WindowFrameRect {
        let visibleWidth = visible.width.isFinite && visible.width > 1 ? visible.width : defaultWidth
        let visibleHeight = visible.height.isFinite && visible.height > 1 ? visible.height : defaultHeight
        let visibleX = visible.x.isFinite ? visible.x : 0
        let visibleY = visible.y.isFinite ? visible.y : 0

        var width = frame.width
        var height = frame.height
        if !width.isFinite || width <= 0 {
            width = min(defaultWidth, visibleWidth)
        }
        if !height.isFinite || height <= 0 {
            height = min(defaultHeight, visibleHeight)
        }

        let minAllowedWidth = min(minWidth, visibleWidth)
        let minAllowedHeight = min(minHeight, visibleHeight)
        width = min(max(width, minAllowedWidth), visibleWidth)
        height = min(max(height, minAllowedHeight), visibleHeight)

        var x = frame.x.isFinite ? frame.x : visibleX
        var y = frame.y.isFinite ? frame.y : visibleY
        if x < visibleX { x = visibleX }
        if y < visibleY { y = visibleY }
        if x + width > visibleX + visibleWidth {
            x = visibleX + visibleWidth - width
        }
        if y + height > visibleY + visibleHeight {
            y = visibleY + visibleHeight - height
        }
        if x < visibleX { x = visibleX }
        if y < visibleY { y = visibleY }

        return WindowFrameRect(x: x, y: y, width: width, height: height)
    }

    public static func needsClamp(_ frame: WindowFrameRect, to visible: WindowFrameRect) -> Bool {
        clamped(frame, to: visible) != frame
    }
}

/// Appearance token baked into prose render / measure cache keys when colors are applied.
public enum ProseAppearanceToken: String, Sendable, Equatable {
    case light
    case dark

    public init(isDark: Bool) {
        self = isDark ? .dark : .light
    }
}

public enum ProseRenderCacheKey: Sendable {
    public static func make(
        sourceKey: String,
        appearance: ProseAppearanceToken
    ) -> String {
        "\(sourceKey)\u{1e}\(appearance.rawValue)"
    }
}
