import XCTest
@testable import MulticaCore

final class MessageWindowTests: XCTestCase {
    func testShortThreadIsShownWhole() {
        let window = MessageWindow()
        XCTAssertEqual(window.visibleRange(of: 0), 0..<0)
        XCTAssertEqual(window.visibleRange(of: 1), 0..<1)
        XCTAssertEqual(window.visibleRange(of: MessageWindow.pageSize), 0..<MessageWindow.pageSize)
        XCTAssertEqual(window.hiddenCount(of: MessageWindow.pageSize), 0)
        XCTAssertEqual(window.nextPageCount(of: MessageWindow.pageSize), 0)
    }

    func testLongThreadShowsItsLatestMessages() {
        let window = MessageWindow()
        let range = window.visibleRange(of: 1_000)
        XCTAssertEqual(range, 800..<1_000)
        XCTAssertEqual(window.hiddenCount(of: 1_000), 800)
        XCTAssertEqual(window.nextPageCount(of: 1_000), MessageWindow.pageSize)
    }

    func testWindowAlwaysEndsAtTheLatestMessageAndStaysBounded() {
        let window = MessageWindow()
        for total in 0...1_500 {
            let range = window.visibleRange(of: total)
            XCTAssertEqual(range.upperBound, total)
            XCTAssertGreaterThanOrEqual(range.count, min(total, MessageWindow.pageSize))
            XCTAssertLessThan(range.count, MessageWindow.pageSize + MessageWindow.trimStride)
        }
    }

    func testStartMovesInStridesWhileMessagesArrive() {
        let window = MessageWindow()
        var starts: [Int] = []
        for total in 200...300 {
            let start = window.visibleRange(of: total).lowerBound
            if starts.last != start { starts.append(start) }
        }
        XCTAssertEqual(starts, [0, 50, 100])
    }

    func testShowEarlierRevealsOnePageAtATime() {
        var window = MessageWindow()
        let total = 530
        XCTAssertEqual(window.visibleRange(of: total), 300..<530)
        XCTAssertEqual(window.nextPageCount(of: total), 200)

        window.showEarlier()
        XCTAssertEqual(window.visibleRange(of: total), 100..<530)
        XCTAssertEqual(window.nextPageCount(of: total), 100)

        window.showEarlier()
        XCTAssertEqual(window.visibleRange(of: total), 0..<530)
        XCTAssertEqual(window.nextPageCount(of: total), 0)
    }

    func testNextPageCountMatchesWhatShowEarlierReveals() {
        for total in stride(from: 0, through: 1_200, by: 7) {
            var window = MessageWindow()
            while window.hiddenCount(of: total) > 0 {
                let before = window.hiddenCount(of: total)
                let announced = window.nextPageCount(of: total)
                window.showEarlier()
                XCTAssertEqual(before - window.hiddenCount(of: total), announced, "total \(total)")
            }
        }
    }

    func testMinimumCountIsAtLeastOne() {
        XCTAssertEqual(MessageWindow(minimumCount: 0).minimumCount, 1)
        XCTAssertEqual(MessageWindow(minimumCount: -5).visibleRange(of: 3), 0..<3)
    }
}
