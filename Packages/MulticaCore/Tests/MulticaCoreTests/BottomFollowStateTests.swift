import XCTest
@testable import MulticaCore

final class BottomFollowStateTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    func testConversationOpensAtItsEnd() {
        let state = BottomFollowState()
        XCTAssertTrue(state.isAtBottom)
        XCTAssertNil(state.leftBottomAt)
        XCTAssertTrue(state.shouldFollowContentChange(lastMessageIsOwnPrompt: false))
    }

    func testEndOfContentCountsAsVisibleWithinTolerance() {
        let viewport = 600.0
        XCTAssertTrue(BottomFollowState.isAtBottom(contentEndOffset: 420, viewportHeight: viewport))
        XCTAssertTrue(BottomFollowState.isAtBottom(contentEndOffset: 600, viewportHeight: viewport))
        XCTAssertTrue(
            BottomFollowState.isAtBottom(
                contentEndOffset: viewport + BottomFollowState.bottomTolerance,
                viewportHeight: viewport
            )
        )
        XCTAssertFalse(
            BottomFollowState.isAtBottom(
                contentEndOffset: viewport + BottomFollowState.bottomTolerance + 1,
                viewportHeight: viewport
            )
        )
    }

    func testContentChangeIsFollowedOnlyAtTheEndOrAfterOwnPrompt() {
        var state = BottomFollowState()
        state.bottomVisibilityChanged(false, at: start)

        XCTAssertFalse(state.shouldFollowContentChange(lastMessageIsOwnPrompt: false))
        XCTAssertTrue(state.shouldFollowContentChange(lastMessageIsOwnPrompt: true))

        state.bottomVisibilityChanged(true, at: start.addingTimeInterval(5))
        XCTAssertTrue(state.shouldFollowContentChange(lastMessageIsOwnPrompt: false))
        XCTAssertNil(state.leftBottomAt)
    }

    func testShrinkingViewportIsFollowedAtTheEnd() {
        var state = BottomFollowState()
        XCTAssertFalse(state.viewportHeightChanged(to: 640, at: start), "The first report is not a shrink")
        XCTAssertEqual(state.viewportHeight, 640)

        // Keyboard comes up.
        XCTAssertTrue(state.viewportHeightChanged(to: 304, at: start.addingTimeInterval(1)))
        XCTAssertEqual(state.viewportHeight, 304)
    }

    func testGrowingOrSteadyViewportIsNotFollowed() {
        var state = BottomFollowState(viewportHeight: 304)
        XCTAssertFalse(state.viewportHeightChanged(to: 640, at: start))
        XCTAssertFalse(state.viewportHeightChanged(to: 640, at: start))
        XCTAssertFalse(
            state.viewportHeightChanged(to: 640 - BottomFollowState.minimumShrink, at: start),
            "A change within the noise threshold is not a shrink"
        )
    }

    func testShrinkingViewportIsNotFollowedWhileReadingHistory() {
        var state = BottomFollowState(viewportHeight: 640)
        state.bottomVisibilityChanged(false, at: start)

        let later = start.addingTimeInterval(BottomFollowState.lossGraceInterval + 0.1)
        XCTAssertFalse(state.wasAtBottom(at: later))
        XCTAssertFalse(state.viewportHeightChanged(to: 304, at: later))
        XCTAssertEqual(state.viewportHeight, 304, "The height is recorded even when it is not followed")
    }

    func testShrinkThatPushedTheEndOutOfViewIsStillFollowed() {
        var state = BottomFollowState(viewportHeight: 640)

        // The keyboard's inset moves the end of the content out of view first, and the new
        // height is reported a moment later.
        state.bottomVisibilityChanged(false, at: start)
        let justAfter = start.addingTimeInterval(BottomFollowState.lossGraceInterval / 2)
        XCTAssertTrue(state.wasAtBottom(at: justAfter))
        XCTAssertTrue(state.viewportHeightChanged(to: 304, at: justAfter))
    }

    func testGraceIntervalStartsWhenTheEndWasLost() {
        var state = BottomFollowState()
        state.bottomVisibilityChanged(false, at: start)
        // A repeated report must not restart the interval.
        state.bottomVisibilityChanged(false, at: start.addingTimeInterval(10))
        XCTAssertEqual(state.leftBottomAt, start)
        XCTAssertFalse(state.wasAtBottom(at: start.addingTimeInterval(10.1)))
    }
}
