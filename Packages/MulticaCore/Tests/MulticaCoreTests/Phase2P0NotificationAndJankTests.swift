import Foundation
import XCTest
@testable import MulticaCore

@MainActor
final class Phase2P0NotificationAndJankTests: XCTestCase {

    // MARK: - N-1: Hydration Baseline & Workspace Epoch

    func testNotificationBaselineWaitsForBackgroundHydrationAndDoesNotAnnounceHistoricalReviews() async {
        let primaryThread = ChatThread(
            id: "chat:lead",
            title: "Lead",
            isGroup: false,
            kind: .directChat,
            participants: []
        )
        let secondaryIssueThread = ChatThread(
            id: "issue:ISS-HIST",
            title: "Historical Review Issue",
            isGroup: false,
            kind: .issue,
            participants: []
        )

        let historicalGate = ChatMessageItem(
            id: UUID(),
            createdAt: Date().addingTimeInterval(-300),
            content: .reviewGate(
                issueId: "ISS-HIST",
                title: "Historical PR",
                filesChanged: 3,
                additions: 40,
                deletions: 10,
                summary: "Already pending before app launch",
                status: .pending
            )
        )

        let stub = SlowHydrationStubService(
            threads: [primaryThread, secondaryIssueThread],
            messagesByThread: [
                primaryThread.id: [ChatMessageItem.agentText(markdown: "Welcome", isStreaming: false)],
                secondaryIssueThread.id: [historicalGate]
            ],
            secondaryDelayNanoseconds: 60_000_000
        )

        let store = ChatStore(service: stub, mode: .live)
        var tracker = ReviewGateNotificationBaselineTracker(initialEpoch: store.workspaceDataEpoch)

        await store.loadInitialData()

        // Immediately after loadInitialData returns in .live mode, background hydration is still running.
        XCTAssertTrue(store.isHydratingBackgroundThreads)
        let duringHydrationAction = tracker.evaluate(
            epoch: store.workspaceDataEpoch,
            isLoading: store.isLoading,
            isSwitchingWorkspace: store.isSwitchingWorkspace,
            isHydratingBackgroundThreads: store.isHydratingBackgroundThreads,
            hasThreads: !store.threads.isEmpty,
            pendingKeys: Set(store.pendingReviews.map { "review-gate-\($0.issueId)" })
        )
        XCTAssertEqual(duringHydrationAction, .deferSync)
        XCTAssertNil(tracker.announcedKeys)

        // Wait for background hydration to finish.
        await store.waitForBackgroundHydration()
        XCTAssertFalse(store.isHydratingBackgroundThreads)

        let hydratedPendingKeys = Set(store.pendingReviews.map { "review-gate-\($0.issueId)" })
        XCTAssertEqual(hydratedPendingKeys, ["review-gate-ISS-HIST"])

        let baselineAction = tracker.evaluate(
            epoch: store.workspaceDataEpoch,
            isLoading: store.isLoading,
            isSwitchingWorkspace: store.isSwitchingWorkspace,
            isHydratingBackgroundThreads: store.isHydratingBackgroundThreads,
            hasThreads: !store.threads.isEmpty,
            pendingKeys: hydratedPendingKeys
        )
        XCTAssertEqual(baselineAction, .establishBaseline(keeping: ["review-gate-ISS-HIST"]))

        // A genuinely new review gate arriving via SSE after baseline IS announced.
        store.applySSEEvent(
            .reviewGateOpened(
                threadId: primaryThread.id,
                messageId: UUID(),
                senderAgentId: nil,
                senderName: "Bot",
                issueId: "ISS-NEW",
                title: "Fresh PR",
                filesChanged: 1,
                additions: 5,
                deletions: 1,
                summary: "New gate",
                status: .pending
            )
        )
        let updatedPendingKeys = Set(store.pendingReviews.map { "review-gate-\($0.issueId)" })
        let diffAction = tracker.evaluate(
            epoch: store.workspaceDataEpoch,
            isLoading: store.isLoading,
            isSwitchingWorkspace: store.isSwitchingWorkspace,
            isHydratingBackgroundThreads: store.isHydratingBackgroundThreads,
            hasThreads: !store.threads.isEmpty,
            pendingKeys: updatedPendingKeys
        )
        XCTAssertEqual(diffAction, .diff(toAnnounce: ["review-gate-ISS-NEW"], toWithdraw: []))
    }

    func testWorkspaceEpochChangeResetsBaselineEvenWhenSwitchingFlagTogglesSynchronously() {
        let store = ChatStore(service: MockMulticaService(stepDelayNanoseconds: 0), mode: .mock)
        var tracker = ReviewGateNotificationBaselineTracker(initialEpoch: store.workspaceDataEpoch)

        // Establish initial baseline in workspace A.
        let initialAction = tracker.evaluate(
            epoch: store.workspaceDataEpoch,
            isLoading: false,
            isSwitchingWorkspace: false,
            isHydratingBackgroundThreads: false,
            hasThreads: true,
            pendingKeys: ["review-gate-WS-A"]
        )
        XCTAssertEqual(initialAction, .establishBaseline(keeping: ["review-gate-WS-A"]))

        // Simulate a fast synchronous workspace switch where `isSwitchingWorkspace` already
        // returned to `false` before the observer runs.
        let epochBefore = store.workspaceDataEpoch
        store.setSwitchingWorkspace(true, clearCachedData: true)
        store.setSwitchingWorkspace(false, clearCachedData: false)
        XCTAssertGreaterThan(store.workspaceDataEpoch, epochBefore)

        // Observer runs with `isSwitchingWorkspace == false`, yet the incremented epoch resets
        // the baseline so workspace B's historical gate is NOT announced as brand-new.
        let postSwitchAction = tracker.evaluate(
            epoch: store.workspaceDataEpoch,
            isLoading: false,
            isSwitchingWorkspace: false,
            isHydratingBackgroundThreads: false,
            hasThreads: true,
            pendingKeys: ["review-gate-WS-B"]
        )
        XCTAssertEqual(postSwitchAction, .establishBaseline(keeping: ["review-gate-WS-B"]))
    }

    // MARK: - N-2: Non-Destructive Pending Deep Link Buffer

    func testPendingDeepLinkSurvivesUntilThreadsHydrateAndConsumesOnceResolved() {
        var buffer = PendingDeepLinkBuffer<String>()
        let t0 = Date(timeIntervalSince1970: 1_000)

        let first = buffer.enqueue("review:ISS-42", now: t0)

        // Multiple peeks before data hydrates never destroy the pending link.
        XCTAssertEqual(buffer.peek(now: t0.addingTimeInterval(1))?.id, first.id)
        XCTAssertEqual(buffer.peek(now: t0.addingTimeInterval(5))?.link, "review:ISS-42")

        // Wrong request ID cannot consume it.
        XCTAssertFalse(buffer.markConsumed(id: UUID()))
        XCTAssertNotNil(buffer.peek(now: t0.addingTimeInterval(6)))

        // Matching request ID consumes it cleanly.
        XCTAssertTrue(buffer.markConsumed(id: first.id))
        XCTAssertNil(buffer.peek(now: t0.addingTimeInterval(7)))

        // Re-tapping the exact same link generates a distinct request ID.
        let second = buffer.enqueue("review:ISS-42", now: t0.addingTimeInterval(10))
        XCTAssertNotEqual(second.id, first.id)

        // Expired links are dropped automatically after TTL.
        XCTAssertNil(buffer.peek(now: t0.addingTimeInterval(10 + 31), ttl: 30))
    }

    // MARK: - N-3: Coalesced Idempotent Coordinator Bootstrap

    func testBackgroundBootstrapIsIdempotentAndSwitchesToLiveMode() async {
        let liveProfile = ServerProfile(
            id: UUID(),
            name: "Live WS",
            baseURL: URL(string: "https://example.multica.test")!,
            apiToken: "pat_test_placeholder",
            workspaceId: "ws-live-1",
            workspaceSlug: "live-ws"
        )
        let authManager = AuthManager.inMemory(profiles: [liveProfile], activeProfileId: liveProfile.id)

        let suiteName = "MulticaCoreTests.N3.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let modeStore = MulticaModePreferenceStore(suiteName: suiteName, modeKey: "mode")
        modeStore.savePreferredMode(.live)

        let transport = InstantEmptyHTTPTransport()
        let apiClient = MulticaAPIClient(authManager: authManager, transport: transport)
        let sseStream = InstantNoopSSEStream()

        let coordinator = MulticaSyncCoordinator(
            mode: .mock,
            authManager: authManager,
            apiClient: apiClient,
            mockService: MockMulticaService(stepDelayNanoseconds: 0),
            sseStream: sseStream,
            modePreferenceStore: modeStore
        )

        XCTAssertEqual(coordinator.mode, .mock)
        XCTAssertFalse(coordinator.hasBootstrapped)

        // Concurrent bootstrap calls (e.g. background notification action + scene startup) coalesce safely.
        async let b1: Void = coordinator.bootstrap()
        async let b2: Void = coordinator.bootstrap()
        _ = await (b1, b2)

        XCTAssertEqual(coordinator.mode, .live)
        XCTAssertTrue(coordinator.hasBootstrapped)
        coordinator.stopEventStream()
    }

    // MARK: - J-2: Incremental Streaming Markdown Split & Delta Coalescing

    func testStreamingMarkdownSplitPreservesStablePrefixAndRespectsOpenCodeFences() {
        // Single paragraph -> no split.
        let single = MarkdownDocumentParser.splitStreamingPrefixAndTail("Hello world")
        XCTAssertEqual(single.stablePrefix, "")
        XCTAssertEqual(single.activeTail, "Hello world")

        // Multiple paragraphs -> splits at the last blank line.
        let multi = MarkdownDocumentParser.splitStreamingPrefixAndTail("Para 1\n\nPara 2\n\nStreaming tail")
        XCTAssertEqual(multi.stablePrefix, "Para 1\n\nPara 2")
        XCTAssertEqual(multi.activeTail, "Streaming tail")

        // Blank line INSIDE an unclosed code fence must NOT split the fence.
        let openFence = MarkdownDocumentParser.splitStreamingPrefixAndTail(
            "Intro paragraph\n\n```swift\nlet a = 1\n\nlet b = 2"
        )
        XCTAssertEqual(openFence.stablePrefix, "Intro paragraph")
        XCTAssertEqual(openFence.activeTail, "```swift\nlet a = 1\n\nlet b = 2")

        // Once the code fence closes and a blank line follows, the fence moves into stablePrefix.
        let closedFence = MarkdownDocumentParser.splitStreamingPrefixAndTail(
            "Intro\n\n```swift\nlet a = 1\n\nlet b = 2\n```\n\nNext paragraph"
        )
        XCTAssertEqual(closedFence.stablePrefix, "Intro\n\n```swift\nlet a = 1\n\nlet b = 2\n```")
        XCTAssertEqual(closedFence.activeTail, "Next paragraph")
    }

    func testStreamingTextDeltaCoalescingMergesRapidChunksAndFlushesOnCompletion() async {
        let store = ChatStore(service: MockMulticaService(stepDelayNanoseconds: 0), mode: .mock)
        await store.loadInitialData()
        guard let threadId = store.threads.first?.id else {
            XCTFail("Expected at least one thread")
            return
        }

        let msgId = UUID()
        store.applySSEEvent(.agentTextDelta(
            threadId: threadId,
            messageId: msgId,
            senderAgentId: nil,
            senderName: "Bot",
            delta: "Hello",
            isStreaming: true
        ))
        let revisionAfterStart = store.summaryRevision

        // Rapid continuation chunks within 50ms are coalesced without bumping summaryRevision.
        for i in 1...10 {
            store.applySSEEvent(.agentTextDelta(
                threadId: threadId,
                messageId: msgId,
                senderAgentId: nil,
                senderName: "Bot",
                delta: " \(i)",
                isStreaming: true
            ))
        }
        XCTAssertEqual(store.summaryRevision, revisionAfterStart)

        // Wait past the 50ms coalesce window and verify all buffered tokens flushed.
        try? await Task.sleep(for: .milliseconds(80))
        if let msg = store.messages(for: threadId).first(where: { $0.id == msgId }),
           case .agentText(let md, let streaming) = msg.content {
            XCTAssertEqual(md, "Hello 1 2 3 4 5 6 7 8 9 10")
            XCTAssertTrue(streaming)
        } else {
            XCTFail("Expected coalesced streaming message")
        }
        XCTAssertEqual(store.summaryRevision, revisionAfterStart)

        // Finalizing chunk flushes immediately and bumps summaryRevision.
        store.applySSEEvent(.agentTextDelta(
            threadId: threadId,
            messageId: msgId,
            senderAgentId: nil,
            senderName: "Bot",
            delta: "!",
            isStreaming: false
        ))
        if let msg = store.messages(for: threadId).first(where: { $0.id == msgId }),
           case .agentText(let md, let streaming) = msg.content {
            XCTAssertEqual(md, "Hello 1 2 3 4 5 6 7 8 9 10!")
            XCTAssertFalse(streaming)
        } else {
            XCTFail("Expected finalized message")
        }
        XCTAssertGreaterThan(store.summaryRevision, revisionAfterStart)
    }

    // MARK: - J-3: MessageWindow Step Size & AgentStore O(1) Index

    func testMessageWindowCustomStepSizeBoundsInitialAndPagedCounts() {
        var iosWindow = MessageWindow(minimumCount: 30, stepSize: 40)
        XCTAssertEqual(iosWindow.visibleRange(of: 200).count, 50) // 200 - (170/50)*50 = 50
        XCTAssertEqual(iosWindow.nextPageCount(of: 200), 40)
        iosWindow.showEarlier()
        XCTAssertEqual(iosWindow.minimumCount, 70)

        // Default MessageWindow retains pageSize == 200 for macOS & existing callers.
        let macWindow = MessageWindow()
        XCTAssertEqual(macWindow.minimumCount, 200)
        XCTAssertEqual(macWindow.stepSize, 200)
    }

    func testAgentStoreIndexedLookupMatchesUpsertsAndWorkspaceClear() {
        let a1 = AgentContact(id: "agent-1", name: "Alpha", role: "Lead", model: "gpt", runtimeId: "rt-1", status: .idle, avatarSymbol: "sparkles")
        let a2 = AgentContact(id: "agent-2", name: "Beta", role: "Worker", model: "claude", runtimeId: "rt-1", status: .running, avatarSymbol: "terminal")
        let store = AgentStore(initialAgents: [a1, a2])

        XCTAssertEqual(store.agent(withId: "agent-1")?.name, "Alpha")
        XCTAssertEqual(store.agent(withId: "agent-2")?.status, .running)
        XCTAssertNil(store.agent(withId: "missing"))

        store.updateStatus(.waitingReview, for: "agent-1")
        XCTAssertEqual(store.agent(withId: "agent-1")?.status, .waitingReview)

        let a3 = AgentContact(id: "agent-3", name: "Gamma", role: "QA", model: "gemini", runtimeId: "rt-2", status: .idle, avatarSymbol: "cpu")
        store.upsertAgent(a3)
        XCTAssertEqual(store.agent(withId: "agent-3")?.name, "Gamma")

        store.clearForWorkspaceSwitch()
        XCTAssertNil(store.agent(withId: "agent-1"))
        XCTAssertNil(store.agent(withId: "agent-3"))
    }
}

// MARK: - Test Stub

private final class SlowHydrationStubService: MulticaServiceProtocol, @unchecked Sendable {
    let threads: [ChatThread]
    let messagesByThread: [String: [ChatMessageItem]]
    let secondaryDelayNanoseconds: UInt64

    init(
        threads: [ChatThread],
        messagesByThread: [String: [ChatMessageItem]],
        secondaryDelayNanoseconds: UInt64
    ) {
        self.threads = threads
        self.messagesByThread = messagesByThread
        self.secondaryDelayNanoseconds = secondaryDelayNanoseconds
    }

    func fetchAgents() async throws -> [AgentContact] { [] }
    func fetchRuntimes() async throws -> [RuntimeNode] { [] }
    func fetchThreads() async throws -> [ChatThread] { threads }

    func fetchMessages(for threadId: String) async throws -> [ChatMessageItem] {
        if threadId != threads.first?.id {
            try? await Task.sleep(nanoseconds: secondaryDelayNanoseconds)
        }
        return messagesByThread[threadId] ?? []
    }

    func sendMessage(text: String, attachments: [URL], in threadId: String) async throws -> AsyncStream<ChatStreamUpdate> {
        AsyncStream { $0.finish() }
    }
    func steerActiveRun(message: String, in threadId: String, runId: String?) async throws -> AsyncStream<ChatStreamUpdate> {
        AsyncStream { $0.finish() }
    }
    func submitReviewDecision(_ decision: ReviewDecision, for issueId: String, in threadId: String, comment: String?) async throws {}
    func submitReviewDecision(_ decision: ReviewDecision, for issueId: String, in threadId: String, comment: String?, attachments: [URL]) async throws {}
    func answerBlocker(option: String, for issueId: String, in threadId: String) async throws {}
}

private struct InstantEmptyHTTPTransport: HTTPTransporting {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://example.multica.test")!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        let body: String
        if url.path.contains("/api/issues") {
            body = #"{"issues":[]}"#
        } else {
            body = #"[]"#
        }
        return (Data(body.utf8), response)
    }
}

private struct InstantNoopSSEStream: SSEEventStreaming {
    func events(for profile: ServerProfile) -> AsyncThrowingStream<MulticaSSEEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func events(for profile: ServerProfile, threadId: String?) -> AsyncThrowingStream<MulticaSSEEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
