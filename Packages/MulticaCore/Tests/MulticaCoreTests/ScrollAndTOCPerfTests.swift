import Foundation
import Testing
@testable import MulticaCore

@Suite("Coalesced prose, render cache, TOC items, and scroll throttle")
struct ScrollAndTOCPerfTests {
    @Test("multi-paragraph headings lists and quotes coalesce into one prose segment")
    func coalescesNonInteractiveMarkdownIntoOneProseSegment() {
        let markdown = """
        # 进展摘要
        ## 细节

        第一段说明。

        第二段继续。

        > 注意：请核对截图。

        1. 给 Runtime 配上图标
        2. 修复地图页问题

        - 子项 A
        - 子项 B

        ---

        收尾段落。
        """
        let blocks = MarkdownDocumentParser.parse(markdown)
        let segments = MarkdownProseCoalescer.segments(from: blocks)
        #expect(segments.count == 1)
        #expect(segments[0].isProse)
        if case .prose(let prose) = segments[0] {
            #expect(prose.contains { if case .heading(1, _) = $0 { return true }; return false })
            #expect(prose.contains { if case .heading(2, _) = $0 { return true }; return false })
            #expect(prose.contains { if case .paragraph = $0 { return true }; return false })
            #expect(prose.contains { if case .blockquote = $0 { return true }; return false })
            #expect(prose.contains { if case .orderedList = $0 { return true }; return false })
            #expect(prose.contains { if case .unorderedList = $0 { return true }; return false })
            #expect(prose.contains { if case .thematicBreak = $0 { return true }; return false })
        }
    }

    @Test("splits only at fenced code, tables, and images")
    func splitsOnlyAtInteractiveStandaloneBlocks() {
        let markdown = """
        前言段落。

        ```swift
        let ready = true
        ```

        中间说明。

        | 模块 | 状态 |
        | :--- | ---: |
        | IME | 完成 |

        ![shot](https://example.com/demo.png)

        结尾。
        """
        let segments = MarkdownProseCoalescer.segments(from: MarkdownDocumentParser.parse(markdown))
        #expect(segments.count == 6)
        #expect(segments[0].isProse)
        if case .codeBlock(let language, let code) = segments[1] {
            #expect(language == "swift")
            #expect(code.contains("let ready = true"))
        } else {
            Issue.record("expected a code block segment")
        }
        #expect(segments[2].isProse)
        if case .table = segments[3] {
            // split at the table
        } else {
            Issue.record("expected a table segment")
        }
        if case .image(let node) = segments[4] {
            #expect(node.urlString.contains("demo.png"))
        } else {
            Issue.record("expected an image segment")
        }
        #expect(segments[5].isProse)
        #expect(MarkdownProseCoalescer.proseSegmentCount(in: segments) == 3)
    }

    @Test("render cache hits on messageId, contentHash, colorScheme, and width bucket")
    func renderCacheKeyHitsForUnchangedMessages() {
        let cache = MessageRenderCache()
        cache.resetProseCacheStats()
        let markdown = "Hello **world**\n\n- one\n- two"
        let first = cache.coalescedSegments(for: markdown)
        let second = cache.coalescedSegments(for: markdown)
        #expect(first == second)
        #expect(cache.proseCacheStats.parseMisses == 1)
        #expect(cache.proseCacheStats.parseHits == 1)

        let key = MessageProseCacheKey.make(
            messageId: "msg-1",
            markdown: markdown,
            colorScheme: .dark,
            containerWidth: 423,
            segmentIndex: 0
        )
        #expect(key.containerWidthBucket == 416)
        #expect(key.contentHash == MessageProseCacheKey.contentHash(for: markdown))

        let same = MessageProseCacheKey.make(
            messageId: "msg-1",
            markdown: markdown,
            colorScheme: .dark,
            containerWidth: 420,
            segmentIndex: 0
        )
        #expect(same == key)

        let otherAppearance = MessageProseCacheKey.make(
            messageId: "msg-1",
            markdown: markdown,
            colorScheme: .light,
            containerWidth: 423,
            segmentIndex: 0
        )
        #expect(otherAppearance != key)

        let attributed = NSAttributedString(string: "cached prose")
        #expect(cache.cachedAttributedProse(for: key) == nil)
        cache.storeAttributedProse(attributed, for: key)
        let hit = cache.cachedAttributedProse(for: key)
        #expect(hit?.string == "cached prose")
        #expect(cache.proseCacheStats.attributedMisses == 1)
        #expect(cache.proseCacheStats.attributedHits == 1)
        #expect(cache.cachedAttributedProse(for: otherAppearance) == nil)
    }

    @Test("TOCItem pre-truncates summaries and compares by value")
    func tocItemTruncationAndEquality() {
        let long = String(repeating: "目录摘要", count: 40)
        let truncated = TOCItemBuilder.truncatedSummary(long)
        #expect(truncated.count <= TOCItemBuilder.maxSummaryLength)
        #expect(truncated.hasSuffix("…"))
        #expect(TOCItemBuilder.truncatedSummary("  短标题  ") == "短标题")

        let id = UUID()
        let lhs = TOCItem(
            messageId: id,
            summary: truncated,
            isParent: true,
            indentLevel: 0,
            relativeTimeText: "1m",
            kind: .userTurn
        )
        let rhs = TOCItem(
            messageId: id,
            summary: truncated,
            isParent: true,
            indentLevel: 0,
            relativeTimeText: "1m",
            kind: .userTurn
        )
        #expect(lhs == rhs)
        #expect(lhs.id == id)
    }

    @Test("TOC popover refreshes only when thread or turn count changes")
    func tocPopoverIsolationRules() {
        #expect(
            TOCPopoverIsolation.shouldRefresh(
                previousThreadId: "chat:pigi",
                threadId: "chat:pigi",
                previousTurnCount: 12,
                turnCount: 12
            ) == false
        )
        #expect(
            TOCPopoverIsolation.shouldRefresh(
                previousThreadId: "chat:pigi",
                threadId: "chat:pigi",
                previousTurnCount: 12,
                turnCount: 13
            )
        )
        #expect(
            TOCPopoverIsolation.shouldRefresh(
                previousThreadId: "chat:pigi",
                threadId: "chat:other",
                previousTurnCount: 12,
                turnCount: 12
            )
        )
        #expect(
            TOCPopoverIsolation.shouldRefresh(
                previousThreadId: nil,
                threadId: "chat:pigi",
                previousTurnCount: 0,
                turnCount: 4
            )
        )
    }

    @Test("vertical wheel forwards to the parent unless horizontal delta dominates")
    func verticalWheelPassthroughPolicy() {
        #expect(ScrollWheelPassthroughPolicy.shouldForwardToParent(deltaX: 0.4, deltaY: 6.0))
        #expect(ScrollWheelPassthroughPolicy.shouldForwardToParent(deltaX: -1.0, deltaY: -8.0))
        #expect(ScrollWheelPassthroughPolicy.shouldForwardToParent(deltaX: 9.0, deltaY: 1.5) == false)
        #expect(ScrollWheelPassthroughPolicy.shouldForwardToParent(deltaX: 3.0, deltaY: 3.0) == false)
        #expect(ScrollWheelPassthroughPolicy.readOnlyTextShouldForwardWheel(deltaX: 12, deltaY: 0))
        #expect(ScrollWheelPassthroughPolicy.readOnlyTextShouldForwardWheel(deltaX: 0, deltaY: 12))
    }

    @Test("TOC open scroll lands on the active turn, otherwise the latest row")
    func tocOpenScrollPolicy() {
        let oldest = UUID()
        let middle = UUID()
        let latest = UUID()
        let ids = [oldest, middle, latest]
        #expect(TOCOpenScrollPolicy.initialNodeId(activeNodeId: nil, itemIds: ids) == latest)
        #expect(TOCOpenScrollPolicy.initialNodeId(activeNodeId: UUID(), itemIds: ids) == latest)
        #expect(TOCOpenScrollPolicy.initialNodeId(activeNodeId: latest, itemIds: []) == nil)
        #expect(TOCOpenScrollPolicy.opensAtLatest(activeNodeId: latest, itemIds: ids))
        #expect(TOCOpenScrollPolicy.opensAtLatest(activeNodeId: nil, itemIds: ids))
        #expect(TOCOpenScrollPolicy.opensAtLatest(activeNodeId: middle, itemIds: ids))

        let nearEnd = (0..<12).map { _ in UUID() }
        #expect(TOCOpenScrollPolicy.initialNodeId(activeNodeId: nearEnd[10], itemIds: nearEnd) == nearEnd.last)
        #expect(TOCOpenScrollPolicy.initialNodeId(activeNodeId: nearEnd[2], itemIds: nearEnd) == nearEnd[2])
        #expect(TOCOpenScrollPolicy.opensAtLatest(activeNodeId: nearEnd[2], itemIds: nearEnd) == false)
    }

    @Test("scroll and TOC updates throttle inside 100-150ms")
    func scrollAndTOCThrottleWindow() {
        #expect(TimelineScrollThrottle.isWithinRequiredWindow)
        #expect(TimelineScrollThrottle.minimumIntervalSeconds >= 0.100)
        #expect(TimelineScrollThrottle.minimumIntervalSeconds <= 0.150)
        #expect(OutlineScrollThrottle.minimumIntervalSeconds >= 0.100)
        #expect(OutlineScrollThrottle.minimumIntervalSeconds <= 0.150)

        let now = Date()
        #expect(
            TimelineScrollThrottle.shouldCommit(
                lastCommit: now,
                now: now.addingTimeInterval(0.02)
            ) == false
        )
        #expect(
            TimelineScrollThrottle.shouldCommit(
                lastCommit: now,
                now: now.addingTimeInterval(0.12)
            )
        )
        let node = UUID()
        #expect(
            OutlineScrollThrottle.shouldCommit(
                lastCommit: now,
                now: now.addingTimeInterval(0.05),
                candidate: node,
                current: nil
            ) == false
        )
        #expect(
            OutlineScrollThrottle.shouldCommit(
                lastCommit: now,
                now: now.addingTimeInterval(0.13),
                candidate: node,
                current: nil
            )
        )
    }
}

@Suite("Streaming tail isolation")
@MainActor
struct StreamingTailIsolationTests {
    @Test("pure streaming continuations leave historical rows unchanged")
    func streamingContinuationDoesNotRewriteHistoricalSnapshot() {
        let thread = ChatThread(
            id: "chat:stream-iso",
            title: "Isolation",
            isGroup: false,
            participants: []
        )
        let historical = ChatMessageItem.userPrompt(text: "请总结进展")
        let store = ChatStore(
            initialThreads: [thread],
            initialMessagesByThread: [thread.id: [historical]]
        )
        store.streamingCoalesceInterval = .zero
        let messageId = UUID()
        store.applySSEEvent(.agentTextDelta(
            threadId: thread.id,
            messageId: messageId,
            senderAgentId: nil,
            senderName: "Mika",
            delta: "开始",
            isStreaming: true
        ))
        let historicalAfterStart = store.historicalDisplayedMessages(for: thread.id)
        #expect(historicalAfterStart.map(\.id) == [historical.id])
        #expect(store.streamingTail(for: thread.id)?.id == messageId)

        store.applySSEEvent(.agentTextDelta(
            threadId: thread.id,
            messageId: messageId,
            senderAgentId: nil,
            senderName: "Mika",
            delta: " 继续输出",
            isStreaming: true
        ))
        #expect(store.historicalDisplayedMessages(for: thread.id).map(\.id) == [historical.id])
        if case .agentText(let markdown, true) = store.streamingTail(for: thread.id)?.content {
            #expect(markdown.contains("继续输出"))
        } else {
            Issue.record("streaming tail should keep growing in place")
        }
        #expect(store.displayedMessages(for: thread.id).count == 2)
    }
}
