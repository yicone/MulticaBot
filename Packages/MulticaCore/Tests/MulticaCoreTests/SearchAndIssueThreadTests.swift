import XCTest
#if os(macOS)
import AppKit
#endif
@testable import MulticaCore

private enum TestHighlightAttribute: AttributedStringKey {
    typealias Value = Bool
    static let name = "TestHighlight"
}

final class SearchAndIssueThreadTests: XCTestCase {
    private func rowSpans(_ state: ConversationSearchState, _ item: ChatMessageItem) -> [ConversationSearchHighlightSpan] {
        let row = state.rowHighlight(for: item.id)
        return ConversationSearchHighlight.spans(
            in: ConversationSearchEngine.renderedSearchableText(for: item),
            query: row.query,
            activeOccurrenceIndex: row.activeOccurrenceIndex
        )
    }

    private func activeCount(_ state: ConversationSearchState, _ items: [ChatMessageItem]) -> Int {
        items.reduce(0) { $0 + rowSpans(state, $1).filter(\.isActive).count }
    }

    func testFocusMovesWithinOneMessageAndDemotesThePreviousHit() {
        let message = ChatMessageItem.agentText(
            id: UUID(),
            senderAgentId: "agent",
            senderName: "Agent",
            markdown: "Open PR 1, review PR 2, merge PR 3."
        )
        var state = ConversationSearchState()
        state.update(query: "PR", in: [message])
        XCTAssertEqual(rowSpans(state, message).map(\.isActive), [true, false, false])

        let before = state.focus
        state.nextMatch()
        XCTAssertEqual(state.activeOccurrenceIndex(for: message.id), 1)
        XCTAssertEqual(rowSpans(state, message).map(\.isActive), [false, true, false])
        XCTAssertEqual(ConversationSearchFocus.affectedMessageIds(from: before, to: state.focus), [message.id])

        state.previousMatch()
        XCTAssertEqual(rowSpans(state, message).map(\.isActive), [true, false, false])
    }

    func testFocusMovesAcrossMessagesAndLeavesUnmatchedRowsUntouched() {
        let first = ChatMessageItem.userPrompt(id: UUID(), text: "Check PR")
        let unmatched = ChatMessageItem.userPrompt(id: UUID(), text: "Nothing here")
        let second = ChatMessageItem.agentText(
            id: UUID(),
            senderAgentId: "agent",
            senderName: "Agent",
            markdown: "PR merged and PR closed"
        )
        let items = [first, unmatched, second]
        var state = ConversationSearchState()
        state.update(query: "pr", in: items)

        let firstBefore = state.rowHighlight(for: first.id)
        let unmatchedBefore = state.rowHighlight(for: unmatched.id)
        XCTAssertEqual(firstBefore.activeOccurrenceIndex, 0)
        XCTAssertNil(state.rowHighlight(for: second.id).activeOccurrenceIndex)
        XCTAssertEqual(unmatchedBefore, .none)

        let before = state.focus
        state.nextMatch()
        XCTAssertEqual(state.counterText, "2 / 3")
        XCTAssertNil(state.activeOccurrenceIndex(for: first.id))
        XCTAssertEqual(state.activeOccurrenceIndex(for: second.id), 0)
        XCTAssertNotEqual(state.rowHighlight(for: first.id), firstBefore)
        XCTAssertEqual(state.rowHighlight(for: first.id).query, "pr")
        XCTAssertEqual(state.rowHighlight(for: unmatched.id), unmatchedBefore)
        XCTAssertEqual(rowSpans(state, first).map(\.isActive), [false])
        XCTAssertEqual(rowSpans(state, second).map(\.isActive), [true, false])
        XCTAssertEqual(
            ConversationSearchFocus.affectedMessageIds(from: before, to: state.focus),
            [first.id, second.id]
        )
        XCTAssertEqual(activeCount(state, items), 1)

        state.previousMatch()
        XCTAssertEqual(rowSpans(state, first).map(\.isActive), [true])
        XCTAssertEqual(rowSpans(state, second).map(\.isActive), [false, false])
        XCTAssertEqual(activeCount(state, items), 1)
    }

    func testSegmentAndTableRangesOwnExactlyOneFocus() {
        let markdown = """
        1. PR one
        2. PR two

        ```swift
        let pr = 1
        ```

        | [PR](https://example.com/pr) | Status |
        | --- | --- |
        | **PR** | pr ready |

        Done PR
        """
        let message = ChatMessageItem.agentText(id: UUID(), senderAgentId: "agent", senderName: "Agent", markdown: markdown)
        let segments = MessageRenderCache.shared.coalescedSegments(for: markdown)
        let ranges = ConversationSearchHighlight.segmentRanges(for: segments, query: "PR")
        XCTAssertEqual(ranges.map(\.count), [2, 1, 3, 1])
        XCTAssertEqual(ranges.map(\.offset), [0, 2, 3, 6])

        guard case .table(let headers, _, let rows) = segments[2] else {
            return XCTFail("Expected a table segment")
        }
        let cells = ConversationSearchHighlight.tableCellRanges(
            headers: headers,
            rows: rows,
            query: "PR",
            occurrenceOffset: ranges[2].offset
        )
        XCTAssertEqual(cells.map { $0.map(\.offset) }, [[3, 4], [4, 5]])
        XCTAssertEqual(cells.map { $0.map(\.count) }, [[1, 0], [1, 1]])

        var state = ConversationSearchState()
        state.update(query: "PR", in: [message])
        XCTAssertEqual(state.matches.count, 7)
        for expected in 0..<7 {
            let active = state.activeOccurrenceIndex(for: message.id)
            XCTAssertEqual(active, expected)
            let owners = ranges.compactMap { $0.activeOccurrenceIndex(active) }
            XCTAssertEqual(owners, [expected])
            let cellOwners = cells.joined().compactMap { $0.activeOccurrenceIndex(active) }
            XCTAssertEqual(cellOwners, (3..<6).contains(expected) ? [expected] : [])
            state.nextMatch()
        }
    }

    func testAttributedOverlayReplacesThePreviousFocus() {
        let base = AttributedString("PR and PR")
        func render(_ active: Int?) -> [Bool] {
            let spans = ConversationSearchHighlight.spans(in: base, query: "PR", activeOccurrenceIndex: active)
            let result = ConversationSearchHighlight.overlay(spans, on: base) { result, range, span in
                result[range][TestHighlightAttribute.self] = span.isActive
            }
            return result.runs.compactMap { $0[TestHighlightAttribute.self] }
        }
        XCTAssertEqual(render(0), [true, false])
        XCTAssertEqual(render(1), [false, true])
        XCTAssertEqual(render(nil), [false, false])
        XCTAssertNil(base[TestHighlightAttribute.self])
    }

    func testSoftBreaksAndDecorationsKeepOccurrenceNumbering() {
        let broken = "P" + ProseSoftBreak.marker + "R x PR"
        let spans = ConversationSearchHighlight.spans(in: broken, query: "pr", activeOccurrenceIndex: 1)
        XCTAssertEqual(spans.map(\.range), [NSRange(location: 0, length: 3), NSRange(location: 6, length: 2)])
        XCTAssertEqual(spans.map(\.isActive), [false, true])

        var marker = AttributedString("1. ")
        marker[SearchDecorationAttribute.self] = true
        let list = marker + AttributedString("item 1")
        XCTAssertEqual(ConversationSearchHighlight.spans(in: list, query: "1").map(\.range), [NSRange(location: 8, length: 1)])

        let nsList = NSMutableAttributedString(string: "1.\titem 1")
        nsList.addAttribute(.searchDecoration, value: true, range: NSRange(location: 0, length: 3))
        XCTAssertEqual(ConversationSearchHighlight.spans(in: nsList, query: "1").map(\.range), [NSRange(location: 8, length: 1)])
    }

    func testRescanOfTheSameQueryKeepsTheFocusedHit() {
        let message = ChatMessageItem.userPrompt(id: UUID(), text: "PR PR PR")
        var state = ConversationSearchState()
        state.update(query: "PR", in: [message])
        state.nextMatch()

        var rescan = ConversationSearchState()
        rescan.update(query: "PR", in: [message])
        state.adopt(rescan)
        XCTAssertEqual(state.counterText, "2 / 3")

        var changed = ConversationSearchState()
        changed.update(query: "P", in: [message])
        state.adopt(changed)
        XCTAssertEqual(state.counterText, "1 / 3")
    }

    func testActiveAndInactiveHighlightColorsDiffer() {
        for isUserBubble in [false, true] {
            for isDark in [false, true] {
                XCTAssertNotEqual(
                    SearchHighlightColor.background(isActive: true, isUserBubble: isUserBubble, isDark: isDark),
                    SearchHighlightColor.background(isActive: false, isUserBubble: isUserBubble, isDark: isDark)
                )
            }
        }
    }

    #if os(macOS)
    @MainActor
    func testTemporaryHighlightsDemoteThePreviousFocus() {
        let storage = NSTextStorage(string: "PR one PR two")
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(NSTextContainer(size: NSSize(width: 300, height: 1000)))

        func apply(_ active: Int?) {
            let spans = ConversationSearchHighlight.spans(in: storage, query: "PR", activeOccurrenceIndex: active)
            ConversationSearchHighlight.replaceTemporaryHighlights(in: layoutManager, spans: spans) { span in
                span.isActive
                    ? [.backgroundColor: NSColor.orange, .foregroundColor: NSColor.black]
                    : [.backgroundColor: NSColor.yellow]
            }
        }
        func background(at index: Int) -> NSColor? {
            layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: index, effectiveRange: nil) as? NSColor
        }
        func foreground(at index: Int) -> NSColor? {
            layoutManager.temporaryAttribute(.foregroundColor, atCharacterIndex: index, effectiveRange: nil) as? NSColor
        }

        apply(0)
        XCTAssertEqual(background(at: 0), .orange)
        XCTAssertEqual(background(at: 7), .yellow)

        apply(1)
        XCTAssertEqual(background(at: 0), .yellow)
        XCTAssertNil(foreground(at: 0))
        XCTAssertEqual(background(at: 7), .orange)

        apply(nil)
        XCTAssertEqual(background(at: 7), .yellow)
        XCTAssertNil(foreground(at: 7))
        XCTAssertNil(storage.attribute(.backgroundColor, at: 0, effectiveRange: nil))
    }
    #endif

    func testHighlightSpansAreCaseInsensitiveAndMarkTheActiveOccurrence() {
        let spans = ConversationSearchHighlight.spans(
            in: "内容板块与内容板块",
            query: "内容板块",
            occurrenceOffset: 0,
            activeOccurrenceIndex: 1
        )
        XCTAssertEqual(spans.count, 2)
        XCTAssertFalse(spans[0].isActive)
        XCTAssertTrue(spans[1].isActive)
        XCTAssertEqual(spans[1].occurrenceIndex, 1)
    }

    func testIssueThreadsGroupRepliesAndDefaultToLatestAgentThread() {
        let olderRoot = ChatMessageItem.agentText(
            id: UUID(),
            createdAt: Date(timeIntervalSince1970: 10),
            senderAgentId: "agent-a",
            senderName: "Atlas",
            markdown: "先看范围",
            sourceCommentId: "c-root-a",
            parentCommentId: nil
        )
        let olderReply = ChatMessageItem.userPrompt(
            id: UUID(),
            createdAt: Date(timeIntervalSince1970: 40),
            text: "范围可以",
            sourceCommentId: "c-reply-a",
            parentCommentId: "c-root-a"
        )
        let newerRoot = ChatMessageItem.agentText(
            id: UUID(),
            createdAt: Date(timeIntervalSince1970: 20),
            senderAgentId: "agent-b",
            senderName: "Pigi",
            markdown: "内容板块草案",
            sourceCommentId: "c-root-b",
            parentCommentId: nil
        )
        let description = ChatMessageItem.userPrompt(
            id: UUID(),
            createdAt: Date(timeIntervalSince1970: 1),
            text: "Issue description"
        )
        let messages = [description, olderRoot, newerRoot, olderReply]

        let threads = IssueCommentThreads.threads(in: messages)
        XCTAssertEqual(threads.map(\.rootCommentId), ["c-root-a", "c-root-b"])
        XCTAssertEqual(threads[0].messageIds, [olderRoot.id, olderReply.id])

        let grouped = IssueCommentThreads.groupedTimeline(messages)
        XCTAssertEqual(grouped.map(\.id), [description.id, olderRoot.id, olderReply.id, newerRoot.id])

        XCTAssertEqual(
            IssueCommentThreads.defaultReplyTarget(in: messages),
            .thread(rootCommentId: "c-root-a")
        )
        XCTAssertEqual(IssueCommentThreads.parentCommentId(for: .thread(rootCommentId: "c-root-a")), "c-root-a")
        XCTAssertNil(IssueCommentThreads.parentCommentId(for: .newThread))
    }

    func testIssueCommentPostIncludesParentId() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-thread", workspaceSlug: "thread")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_thread")

        let recorder = CommentPostRecorder()
        let transport = MockHTTPTransport { request in
            let url = request.url!
            if request.httpMethod == "POST", url.path == "/api/issues/iss-thread/comments" {
                await recorder.record(request)
                let json = #"{"id":"c-new","issue_id":"iss-thread","author_type":"member","content":"继续","parent_id":"c-root","created_at":"2026-12-05T08:00:00Z"}"#
                return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)!)
            }
            XCTFail("Unexpected request \(request.httpMethod ?? "") \(url.path)")
            return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!)
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)
        let stream = try await client.sendMessage(
            text: "继续",
            attachments: [],
            in: "issue:iss-thread",
            parentCommentId: "c-root"
        )
        for await _ in stream {}

        let parentId = await recorder.parentId
        let content = await recorder.content
        XCTAssertEqual(parentId, "c-root")
        XCTAssertEqual(content, "继续")
    }
}

private actor CommentPostRecorder {
    var parentId: String?
    var content: String?

    func record(_ request: URLRequest) {
        guard let data = request.httpBody,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        parentId = json["parent_id"] as? String
        content = json["content"] as? String
    }
}
