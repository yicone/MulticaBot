import XCTest
@testable import MulticaCore

final class ViewportVisibilityTests: XCTestCase {
    func testVisibilityChecksInsideAboveBelowAndPartialOverlap() {
        // Fully inside viewport [0, 600]
        XCTAssertTrue(ViewportVisibility.isVisible(itemMinY: 120, itemMaxY: 180, viewportMinY: 0, viewportMaxY: 600))

        // Partially overlapping top edge
        XCTAssertTrue(ViewportVisibility.isVisible(itemMinY: -40, itemMaxY: 12, viewportMinY: 0, viewportMaxY: 600))

        // Partially overlapping bottom edge
        XCTAssertTrue(ViewportVisibility.isVisible(itemMinY: 590, itemMaxY: 640, viewportMinY: 0, viewportMaxY: 600))

        // Completely scrolled off top
        XCTAssertFalse(ViewportVisibility.isVisible(itemMinY: -120, itemMaxY: -1, viewportMinY: 0, viewportMaxY: 600))

        // Completely scrolled off bottom
        XCTAssertFalse(ViewportVisibility.isVisible(itemMinY: 601, itemMaxY: 680, viewportMinY: 0, viewportMaxY: 600))

        // Zero-height / unlaid-out viewport
        XCTAssertFalse(ViewportVisibility.isVisible(itemMinY: 0, itemMaxY: 40, viewportMinY: 0, viewportMaxY: 0))

        // Margin allows near-edge prefetch
        XCTAssertTrue(ViewportVisibility.isVisible(itemMinY: 610, itemMaxY: 650, viewportMinY: 0, viewportMaxY: 600, margin: 20))
    }

    func testShouldAnimateRequiresActiveVisibleActiveSceneAndNoReduceMotion() {
        XCTAssertTrue(ViewportVisibility.shouldAnimate(
            isActive: true,
            isVisibleInViewport: true,
            isSceneActive: true,
            reduceMotion: false
        ))
        XCTAssertFalse(ViewportVisibility.shouldAnimate(
            isActive: false,
            isVisibleInViewport: true,
            isSceneActive: true,
            reduceMotion: false
        ))
        XCTAssertFalse(ViewportVisibility.shouldAnimate(
            isActive: true,
            isVisibleInViewport: false,
            isSceneActive: true,
            reduceMotion: false
        ))
        XCTAssertFalse(ViewportVisibility.shouldAnimate(
            isActive: true,
            isVisibleInViewport: true,
            isSceneActive: false,
            reduceMotion: false
        ))
        XCTAssertFalse(ViewportVisibility.shouldAnimate(
            isActive: true,
            isVisibleInViewport: true,
            isSceneActive: true,
            reduceMotion: true
        ))
    }
}
