import Foundation
import XCTest
@testable import MulticaCore

@MainActor
final class Phase2P1NotificationAndJankTests: XCTestCase {

    // MARK: - N-4: Workspace Epoch on Any Switch

    func testWorkspaceEpochIncrementsEvenWhenSwitchingWithoutClearingCachedData() {
        let store = ChatStore(service: MockMulticaService(stepDelayNanoseconds: 0), mode: .mock)
        let epochBefore = store.workspaceDataEpoch

        store.setSwitchingWorkspace(true, clearCachedData: false)
        store.setSwitchingWorkspace(false, clearCachedData: false)

        XCTAssertGreaterThan(store.workspaceDataEpoch, epochBefore)
    }

    // MARK: - N-7: Foreground Resume Catch-Up After Background Disconnect

    func testForegroundResumeAfterBackgroundDisconnectTriggersSyncCatchUp() async {
        let liveProfile = ServerProfile(
            id: UUID(),
            name: "Live WS",
            baseURL: URL(string: "https://example.multica.test")!,
            apiToken: "pat_test_placeholder",
            workspaceId: "ws-live-n7",
            workspaceSlug: "live-n7"
        )
        let authManager = AuthManager.inMemory(profiles: [liveProfile], activeProfileId: liveProfile.id)
        let transport = CountingEmptyHTTPTransport()
        let apiClient = MulticaAPIClient(authManager: authManager, transport: transport)
        let sseStream = BlockingNoopSSEStream()

        let coordinator = MulticaSyncCoordinator(
            mode: .live,
            authManager: authManager,
            apiClient: apiClient,
            mockService: MockMulticaService(stepDelayNanoseconds: 0),
            sseStream: sseStream
        )

        await coordinator.startEventStream()
        XCTAssertEqual(coordinator.foregroundCatchUpTriggerCount, 0)

        coordinator.handleDidEnterBackground()
        XCTAssertEqual(coordinator.connectionState, .disconnected)

        let requestsBeforeResume = await transport.requestCount()
        await coordinator.handleDidBecomeActive()
        XCTAssertEqual(coordinator.foregroundCatchUpTriggerCount, 1)

        // Allow the 250ms catch-up debounce task to run and hit REST endpoints.
        try? await Task.sleep(for: .milliseconds(380))
        let requestsAfterResume = await transport.requestCount()
        XCTAssertGreaterThan(requestsAfterResume, requestsBeforeResume)

        coordinator.stopEventStream()
    }

    // MARK: - J-6: Streaming touchThreadActivity & Per-Thread Revision Isolation

    func testStreamingContinuationsAndInProgressRunUpdatesPreserveLeadDispatchSnapshot() async {
        let store = ChatStore(service: MockMulticaService(stepDelayNanoseconds: 0), mode: .mock)
        await store.loadInitialData()
        guard let threadId = store.threads.first?.id else {
            XCTFail("Expected at least one thread")
            return
        }

        // Prime cached LeadDispatch snapshot.
        _ = store.leadDispatchItems
        let msgId = UUID()
        store.applySSEEvent(.agentTextDelta(
            threadId: threadId,
            messageId: msgId,
            senderAgentId: nil,
            senderName: "Bot",
            delta: "Start",
            isStreaming: true
        ))
        _ = store.leadDispatchItems
        let revAfterStart = store.summaryRevision
        let synthCountAfterStart = store.leadDispatchSynthesisCount

        // Even with coalescing disabled so every continuation triggers touchThreadActivity,
        // pure streaming continuations must not wipe snapshots or bump summaryRevision.
        store.streamingCoalesceInterval = .zero
        for i in 1...5 {
            store.applySSEEvent(.agentTextDelta(
                threadId: threadId,
                messageId: msgId,
                senderAgentId: nil,
                senderName: "Bot",
                delta: " chunk\(i)",
                isStreaming: true
            ))
        }

        // Verify cached snapshot is still valid and summaryRevision did not bump.
        _ = store.leadDispatchItems
        XCTAssertEqual(store.summaryRevision, revAfterStart)
        XCTAssertEqual(store.leadDispatchSynthesisCount, synthCountAfterStart)
    }

    func testThreadRevisionIsolatesPerThreadChangesWithoutCrossThreadInvalidation() async {
        let store = ChatStore(service: MockMulticaService(stepDelayNanoseconds: 0), mode: .mock)
        await store.loadInitialData()
        guard store.threads.count >= 2 else {
            XCTFail("Expected at least two threads")
            return
        }

        let threadA = store.threads[0].id
        let threadB = store.threads[1].id
        let revA = store.threadRevision(for: threadA)
        let revB = store.threadRevision(for: threadB)

        // Structural update on thread B must bump thread B's revision without touching thread A.
        store.applySSEEvent(.agentTextDelta(
            threadId: threadB,
            messageId: UUID(),
            senderAgentId: nil,
            senderName: "Bot",
            delta: "Update on B",
            isStreaming: false
        ))

        XCTAssertEqual(store.threadRevision(for: threadA), revA)
        XCTAssertGreaterThan(store.threadRevision(for: threadB), revB)
    }

    // MARK: - J-7: Derived Issue Persistence Deduplication & Batching

    func testBindDerivedIssueSkipsRedundantPersistenceAndBatchesLoopWrites() {
        let spyStore = CountingDerivedIssueLinkStore()
        let directThread = ChatThread(
            id: "chat:lead-1",
            title: "Lead",
            isGroup: false,
            kind: .directChat,
            participants: []
        )
        let issue1 = ChatThread(
            id: "issue:id-1",
            title: "Issue One",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "id-1",
            issueIdentifier: "MUL-101"
        )
        let issue2 = ChatThread(
            id: "issue:id-2",
            title: "Issue Two",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "id-2",
            issueIdentifier: "MUL-102"
        )

        let msg = ChatMessageItem.agentText(
            markdown: "Created MUL-101 and MUL-102 for follow-up.",
            isStreaming: false
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [directThread, issue1, issue2],
            initialMessagesByThread: [directThread.id: [msg], issue1.id: [], issue2.id: []],
            derivedIssueLinkStore: spyStore
        )

        // First scan binds 2 issues in ONE batched persistence write (not 2 separate writes).
        store.scanAndBindReferencedIssues(in: directThread.id)
        XCTAssertEqual(store.linkedDerivedIssues(for: directThread.id).count, 2)
        XCTAssertEqual(spyStore.saveCount, 1)

        // Re-scanning identical messages must perform ZERO redundant persistence writes.
        store.scanAndBindReferencedIssues(in: directThread.id)
        store.syncAllDerivedIssues()
        XCTAssertEqual(spyStore.saveCount, 1)
    }

    // MARK: - J-9: Outline & Search Plain-Inline-Markdown Caching

    func testMessageRenderCacheCachesConversationOutlineAndPlainInlineMarkdown() {
        let cache = MessageRenderCache()
        let thread = ChatThread(
            id: "chat:outline-test",
            title: "Outline Test",
            isGroup: false,
            kind: .directChat,
            participants: []
        )
        let messages = [
            ChatMessageItem.userPrompt(text: "Check **status** of `build`"),
            ChatMessageItem.agentText(markdown: "All **checks** passed.", isStreaming: false)
        ]

        var computeCalls = 0
        let first = cache.conversationOutline(forKey: "chat:outline-test:1") {
            computeCalls += 1
            return ConversationOutlineExtractor.extract(
                sessionTitle: thread.title,
                messages: messages,
                thread: thread
            )
        }
        let second = cache.conversationOutline(forKey: "chat:outline-test:1") {
            computeCalls += 1
            return ConversationOutlineExtractor.extract(
                sessionTitle: thread.title,
                messages: messages,
                thread: thread
            )
        }

        XCTAssertEqual(computeCalls, 1)
        XCTAssertEqual(first, second)

        // Plain inline markdown cache returns clean stripped text and caches repeat calls.
        let plain = cache.plainInlineMarkdown(for: "Hello **world** and `code`")
        XCTAssertEqual(plain, "Hello world and code")
        XCTAssertEqual(cache.plainInlineMarkdown(for: "Hello **world** and `code`"), plain)

        cache.clearAll()
        _ = cache.conversationOutline(forKey: "chat:outline-test:1") {
            computeCalls += 1
            return ConversationOutlineExtractor.extract(
                sessionTitle: thread.title,
                messages: messages,
                thread: thread
            )
        }
        XCTAssertEqual(computeCalls, 2)
    }
}

// MARK: - Test Doubles

private final class CountingDerivedIssueLinkStore: DerivedIssueLinkStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: [DerivedIssueLink]] = [:]
    private var _saveCount = 0

    var saveCount: Int {
        lock.withLock { _saveCount }
    }

    func loadLinks() -> [String: [DerivedIssueLink]] {
        lock.withLock { storage }
    }

    func saveLinks(_ links: [String: [DerivedIssueLink]]) {
        lock.withLock {
            storage = links
            _saveCount += 1
        }
    }
}

private actor CountingEmptyHTTPTransport: HTTPTransporting {
    private var count = 0

    func requestCount() -> Int { count }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        count += 1
        let url = request.url ?? URL(string: "https://example.multica.test")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        let body = url.path.contains("/api/issues") ? #"{"issues":[]}"# : #"[]"#
        return (Data(body.utf8), response)
    }
}

private struct BlockingNoopSSEStream: SSEEventStreaming {
    func events(for profile: ServerProfile) -> AsyncThrowingStream<MulticaSSEEvent, Error> {
        events(for: profile, threadId: nil)
    }

    func events(for profile: ServerProfile, threadId: String?) -> AsyncThrowingStream<MulticaSSEEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.connected)
            // Keep open until cancelled by `stopEventStream()`.
        }
    }
}
