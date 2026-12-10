import Foundation
import XCTest
@testable import MulticaCore

final class NewSessionSearchOutlineTests: XCTestCase {

    // MARK: - Feature 1: New Agent Session

    @MainActor
    func testDefaultAgentPrefersCurrentDirectChatAgentAndFallsBackOtherwise() {
        let agents = MockMulticaService.sampleAgents
        let directCodex = ChatThread(
            id: "chat:sess-codex",
            title: "Codex Worker",
            isGroup: false,
            kind: .directChat,
            participants: [agents[1]]
        )
        let issueThread = ChatThread(
            id: "issue:iss-100",
            title: "Fix flaky CI",
            isGroup: false,
            kind: .issue,
            participants: [agents[2]],
            activeIssueId: "iss-100",
            issueIdentifier: "MUL-100"
        )
        let squadThread = ChatThread(
            id: "thread-squad",
            title: "Release Squad",
            isGroup: true,
            kind: .squad,
            participants: [agents[1], agents[2]]
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [directCodex, issueThread, squadThread]
        )

        // Direct Chat selected -> defaults to that session's Agent.
        store.selectThread(directCodex.id)
        XCTAssertEqual(store.defaultAgentForNewSession(agents: agents)?.id, agents[1].id)

        // Issue thread selected -> falls back to first available Agent.
        store.selectThread(issueThread.id)
        XCTAssertEqual(store.defaultAgentForNewSession(agents: agents)?.id, agents[0].id)

        // Squad group chat selected -> falls back to first available Agent.
        store.selectThread(squadThread.id)
        XCTAssertEqual(store.defaultAgentForNewSession(agents: agents)?.id, agents[0].id)

        // Empty agents list -> returns nil when no direct chat agent exists.
        XCTAssertNil(store.defaultAgentForNewSession(agents: []))
    }

    @MainActor
    func testDraftStartCancelAndThreadSwitchLeaveZeroGhostThreadsOrErrors() async {
        let mockService = MockMulticaService(stepDelayNanoseconds: 0)
        let store = ChatStore(service: mockService, mode: .mock)
        await store.loadInitialData()
        let initialThreadIds = store.threads.map(\.id)

        // Start a draft: must not mutate threads or messages.
        let draft = store.startNewSessionDraft(agents: MockMulticaService.sampleAgents)
        XCTAssertNotNil(draft)
        XCTAssertEqual(store.activeNewSessionDraft?.selectedAgentId, MockMulticaService.sampleAgents[0].id)
        XCTAssertEqual(store.threads.map(\.id), initialThreadIds)

        // Cancel draft: zero ghost threads, zero draft, zero error.
        store.cancelNewSessionDraft()
        XCTAssertNil(store.activeNewSessionDraft)
        XCTAssertNil(store.sessionCreationError)
        XCTAssertEqual(store.threads.map(\.id), initialThreadIds)

        // Start again, then switch away to another thread -> draft auto-clears cleanly.
        _ = store.startNewSessionDraft(agents: MockMulticaService.sampleAgents)
        XCTAssertNotNil(store.activeNewSessionDraft)
        store.selectThread("thread-codex")
        XCTAssertNil(store.activeNewSessionDraft)
        XCTAssertNil(store.sessionCreationError)
        XCTAssertEqual(store.threads.map(\.id), initialThreadIds)
    }

    @MainActor
    func testMockCreateEmptySessionAndSessionWithInitialMessage() async {
        let mockService = MockMulticaService(stepDelayNanoseconds: 0)
        let store = ChatStore(service: mockService, mode: .mock)
        await store.loadInitialData()
        let initialCount = store.threads.count

        // 1. Create empty session with Cursor Reviewer.
        let cursorAgent = MockMulticaService.sampleAgents[2]
        let emptySession = await store.createAgentSession(
            agent: cursorAgent,
            title: "安全审计会话",
            initialMessage: nil
        )

        XCTAssertNotNil(emptySession)
        guard let emptySession else { return }
        XCTAssertEqual(emptySession.title, "安全审计会话")
        XCTAssertEqual(emptySession.kind, .directChat)
        XCTAssertEqual(emptySession.primaryAgent?.id, cursorAgent.id)
        XCTAssertEqual(store.selectedThreadId, emptySession.id)
        XCTAssertEqual(store.threads.count, initialCount + 1)
        XCTAssertTrue(store.messages(for: emptySession.id).isEmpty)
        XCTAssertNil(store.activeNewSessionDraft)
        XCTAssertNil(store.sessionCreationError)

        // 2. Create session with an immediate initial message -> creates, selects, and sends prompt.
        let codexAgent = MockMulticaService.sampleAgents[1]
        let activeSession = await store.createAgentSession(
            agent: codexAgent,
            title: nil,
            initialMessage: "Run integration smoke tests"
        )

        XCTAssertNotNil(activeSession)
        guard let activeSession else { return }
        XCTAssertEqual(activeSession.title, codexAgent.name)
        XCTAssertEqual(store.selectedThreadId, activeSession.id)
        XCTAssertEqual(store.threads.count, initialCount + 2)

        let msgs = store.messages(for: activeSession.id)
        XCTAssertTrue(msgs.contains {
            if case .userPrompt(let text, _) = $0.content {
                return text == "Run integration smoke tests"
            }
            return false
        })
        XCTAssertTrue(msgs.contains {
            if case .agentText = $0.content {
                return $0.senderAgentId == codexAgent.id
            }
            return false
        })
    }

    @MainActor
    func testLiveCreateAgentSessionHitsBackendEndpointAndHandlesFailureCleanly() async throws {
        let profile = ServerProfile(
            id: UUID(),
            name: "Live Test",
            baseURL: URL(string: "https://api.multica.example")!,
            apiToken: "",
            workspaceId: "ws-live-1",
            workspaceSlug: "live-ws"
        )
        let authManager = AuthManager.inMemory()
        _ = try await authManager.upsertProfile(profile, token: "mul_test_token")

        let recorder = SessionCreationTransportStub()
        let apiClient = MulticaAPIClient(authManager: authManager, transport: recorder)
        let chatStore = ChatStore(service: apiClient, mode: .live)
        let targetAgent = AgentContact(
            id: "agent-live-mika",
            name: "Mika",
            role: "Lead Engineer",
            model: "claude-opus-4-6",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles"
        )

        let created = await chatStore.createAgentSession(
            agent: targetAgent,
            title: "Release Checklist",
            initialMessage: "Prepare release notes"
        )

        XCTAssertNotNil(created)
        XCTAssertEqual(created?.id, "chat:sess-created-42")
        XCTAssertEqual(created?.title, "Release Checklist")
        XCTAssertEqual(created?.primaryAgent?.id, "agent-live-mika")
        XCTAssertEqual(chatStore.selectedThreadId, "chat:sess-created-42")
        XCTAssertTrue(chatStore.threads.contains(where: { $0.id == "chat:sess-created-42" }))

        let recorded = await recorder.snapshot()
        let createCall = try XCTUnwrap(recorded.first { $0.method == "POST" && $0.path == "/api/chat/sessions" })
        XCTAssertEqual(createCall.body["agent_id"] as? String, "agent-live-mika")
        XCTAssertEqual(createCall.body["title"] as? String, "Release Checklist")

        // Initial message sent to the newly created session endpoint.
        let sendCall = try XCTUnwrap(recorded.first { $0.method == "POST" && $0.path == "/api/chat/sessions/sess-created-42/messages" })
        XCTAssertEqual(sendCall.body["content"] as? String, "Prepare release notes")

        // Verify failure leaves no ghost threads and records scoped sessionCreationError.
        await recorder.setShouldFailSessionCreate(true)
        let threadCountBeforeFailure = chatStore.threads.count
        let failed = await chatStore.createAgentSession(agent: targetAgent, title: "Should Fail")
        XCTAssertNil(failed)
        XCTAssertEqual(chatStore.threads.count, threadCountBeforeFailure)
        XCTAssertNotNil(chatStore.sessionCreationError)

        // Cancelling draft clears scoped error cleanly.
        chatStore.cancelNewSessionDraft()
        XCTAssertNil(chatStore.sessionCreationError)
    }

    // MARK: - Feature 2: In-Conversation Search & Highlighting

    func testSearchCaseInsensitiveMultiMatchIndexingAndWrapAroundNavigation() {
        let m1 = ChatMessageItem.userPrompt(
            id: UUID(),
            text: "Please check Timeout handling in AuthMiddleware."
        )
        let m2 = ChatMessageItem.agentText(
            id: UUID(),
            senderAgentId: "agent-lead",
            senderName: "Lead Bot",
            markdown: "Updated **timeout** policy and added `timeout` tests:\n\n```swift\nlet timeout = 30\n```"
        )
        let m3 = ChatMessageItem.reviewGate(
            id: UUID(),
            senderAgentId: "agent-lead",
            senderName: "Lead Bot",
            issueId: "ISS-1",
            title: "Fix auth TIMEOUT guard",
            filesChanged: 2,
            additions: 12,
            deletions: 3,
            summary: "No regressions."
        )
        let messages = [m1, m2, m3]

        var state = ConversationSearchState()
        XCTAssertEqual(state.counterText, "0 / 0")
        XCTAssertNil(state.activeMatch)

        // Query matches: 1 in m1, 3 in m2 (bold + inline code + code block), 1 in m3 = 5 total.
        let first = state.update(query: "timeout", in: messages)
        XCTAssertEqual(state.matches.count, 5)
        XCTAssertEqual(state.counterText, "1 / 5")
        XCTAssertEqual(first?.messageId, m1.id)
        XCTAssertEqual(first?.occurrenceIndexInMessage, 0)
        XCTAssertEqual(state.activeOccurrenceIndex(for: m1.id), 0)
        XCTAssertNil(state.activeOccurrenceIndex(for: m2.id))

        // Wrap-around backwards from 1 / 5 -> 5 / 5 (m3).
        let wrappedBack = state.previousMatch()
        XCTAssertEqual(state.counterText, "5 / 5")
        XCTAssertEqual(wrappedBack?.messageId, m3.id)
        XCTAssertEqual(wrappedBack?.messageIndex, 2)

        // Wrap-around forward from 5 / 5 -> 1 / 5 (m1).
        let wrappedForward = state.nextMatch()
        XCTAssertEqual(state.counterText, "1 / 5")
        XCTAssertEqual(wrappedForward?.messageId, m1.id)

        // Stepping forward moves through all 3 occurrences inside m2.
        let hit2 = state.nextMatch()
        XCTAssertEqual(hit2?.messageId, m2.id)
        XCTAssertEqual(hit2?.occurrenceIndexInMessage, 0)
        let hit3 = state.nextMatch()
        XCTAssertEqual(hit3?.messageId, m2.id)
        XCTAssertEqual(hit3?.occurrenceIndexInMessage, 1)
        XCTAssertEqual(state.activeOccurrenceIndex(for: m2.id), 1)
        let hit4 = state.nextMatch()
        XCTAssertEqual(hit4?.messageId, m2.id)
        XCTAssertEqual(hit4?.occurrenceIndexInMessage, 2)
        XCTAssertEqual(state.counterText, "4 / 5")

        // Non-matching query yields 0 / 0.
        XCTAssertNil(state.update(query: "nonexistent-needle", in: messages))
        XCTAssertEqual(state.counterText, "0 / 0")
        XCTAssertTrue(state.matches.isEmpty)

        // Clear resets everything.
        state.clear()
        XCTAssertEqual(state.query, "")
        XCTAssertTrue(state.matches.isEmpty)
        XCTAssertEqual(state.counterText, "0 / 0")
    }

    func testHighlightSegmentsMarkAllHitsAndDistinctActiveHitWithOffset() {
        let text = "Retry retry RETRY policy"
        let segments = ConversationSearchEngine.highlightSegments(
            in: text,
            query: "retry",
            activeOccurrenceIndex: 4,
            occurrenceOffset: 3
        )

        let matched = segments.filter(\.isMatch)
        XCTAssertEqual(matched.count, 3)
        XCTAssertEqual(matched.map(\.text), ["Retry", "retry", "RETRY"])
        XCTAssertEqual(matched.map(\.occurrenceIndex), [3, 4, 5])
        XCTAssertEqual(matched.map(\.isActiveMatch), [false, true, false])
        XCTAssertEqual(segments.map(\.text).joined(), text)
    }

    func testMessageWindowRevealIndexExpandsOnlyClippedTargets() {
        // Simulate iOS window (minimumCount: 60) over 260 messages.
        var window = MessageWindow(minimumCount: 60)
        let initialRange = window.visibleRange(of: 260)
        XCTAssertEqual(initialRange, 200..<260)

        // Already visible index -> no expansion.
        XCTAssertFalse(window.revealIndex(215, total: 260))
        XCTAssertEqual(window.visibleRange(of: 260), 200..<260)

        // Clipped older index (e.g. search match or outline node at index 42) -> expands to include 42.
        XCTAssertTrue(window.revealIndex(42, total: 260))
        let expandedRange = window.visibleRange(of: 260)
        XCTAssertTrue(expandedRange.contains(42))
        XCTAssertEqual(expandedRange.upperBound, 260)

        // Out-of-bounds indices safely return false.
        XCTAssertFalse(window.revealIndex(-1, total: 260))
        XCTAssertFalse(window.revealIndex(260, total: 260))
    }

    // MARK: - Feature 3: Conversation Outline Extraction & Position Mapping

    func testOutlineExtractorBuildsParentUserTurnsAndNestedAgentChildren() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let mika = AgentContact(
            id: "agent-mika",
            name: "Mika",
            role: "Lead",
            model: "claude-opus-4-6",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles",
            avatarEmoji: "✨"
        )
        let thread = ChatThread(
            id: "chat:sess-outline",
            title: "重构消息列表与目录导航",
            isGroup: false,
            kind: .directChat,
            participants: [mika]
        )

        let u1 = ChatMessageItem.userPrompt(
            id: UUID(),
            createdAt: now.addingTimeInterval(-17 * 3600),
            text: "请先分析当前滚动卡顿的根因"
        )
        let emptyNoise = ChatMessageItem.agentText(
            id: UUID(),
            createdAt: now.addingTimeInterval(-16 * 3600),
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: "   \n  ",
            isStreaming: false
        )
        let a1 = ChatMessageItem.agentText(
            id: UUID(),
            createdAt: now.addingTimeInterval(-17 * 3600 + 120),
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: "已定位到 **MessageRenderCache** 与图片解码主线程阻塞问题。",
            isStreaming: false
        )
        let r1 = ChatMessageItem.liveRunStatus(
            id: UUID(),
            createdAt: now.addingTimeInterval(-9 * 3600),
            senderAgentId: mika.id,
            senderName: mika.name,
            runId: "run-1",
            currentStep: "All 32 unit tests passed",
            elapsedSeconds: 18,
            isCompleted: true
        )
        let u2 = ChatMessageItem.userPrompt(
            id: UUID(),
            createdAt: now.addingTimeInterval(-2 * 3600),
            text: "继续补充会话内搜索与目录浮窗"
        )
        let g2 = ChatMessageItem.reviewGate(
            id: UUID(),
            createdAt: now.addingTimeInterval(-1800),
            senderAgentId: mika.id,
            senderName: mika.name,
            issueId: "ISS-99",
            title: "Add search & outline",
            filesChanged: 5,
            additions: 240,
            deletions: 12,
            summary: "Ready for review",
            status: .pending
        )

        let messages = [u1, emptyNoise, a1, r1, u2, g2]
        let outline = ConversationOutlineExtractor.extract(
            sessionTitle: thread.title,
            messages: messages,
            thread: thread,
            resolveAgent: { $0 == mika.id ? mika : nil },
            referenceDate: now
        )

        XCTAssertEqual(outline.sessionTitle, "重构消息列表与目录导航")
        XCTAssertEqual(outline.parents.count, 2)
        // Empty noise row skipped: 2 parents + 3 children = 5 ticks.
        XCTAssertEqual(outline.totalNodeCount, 5)
        XCTAssertFalse(outline.contains(nodeId: emptyNoise.id))

        let firstParent = outline.parents[0]
        XCTAssertEqual(firstParent.messageId, u1.id)
        XCTAssertEqual(firstParent.title, "请先分析当前滚动卡顿的根因")
        XCTAssertEqual(firstParent.children.count, 2)
        // Participating avatars include both Agent and User.
        XCTAssertTrue(firstParent.participantAvatars.contains { !$0.isUser && $0.name == "Mika" })
        XCTAssertTrue(firstParent.participantAvatars.contains { $0.isUser })

        XCTAssertEqual(firstParent.children[0].messageId, a1.id)
        XCTAssertEqual(firstParent.children[0].summary, "已定位到 MessageRenderCache 与图片解码主线程阻塞问题。")
        XCTAssertEqual(firstParent.children[0].relativeTimeText, "16h ago")

        XCTAssertEqual(firstParent.children[1].messageId, r1.id)
        XCTAssertEqual(firstParent.children[1].summary, "All 32 unit tests passed")
        XCTAssertEqual(firstParent.children[1].relativeTimeText, "9h ago")

        let secondParent = outline.parents[1]
        XCTAssertEqual(secondParent.messageId, u2.id)
        XCTAssertEqual(secondParent.children.count, 1)
        XCTAssertEqual(secondParent.children[0].kind, .reviewGate)
        XCTAssertEqual(secondParent.children[0].relativeTimeText, "30m ago")

        // Minimap normalized positions map 0.0 -> 1.0 cleanly.
        XCTAssertEqual(outline.normalizedPosition(forNodeId: u1.id) ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(outline.normalizedPosition(forNodeId: g2.id) ?? -1, 1.0, accuracy: 0.001)
        XCTAssertEqual(outline.messageIndex(forNodeId: r1.id), 3)
    }

    func testOutlineExtractorHandlesIssueThreadsWithoutLeadingUserPrompt() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let worker = MockMulticaService.sampleAgents[1]
        let issueThread = ChatThread(
            id: "issue:ISS-501",
            title: "Upgrade Ingress NGINX",
            isGroup: false,
            kind: .issue,
            participants: [worker],
            activeIssueId: "ISS-501",
            issueIdentifier: "ISS-501"
        )

        let gate = ChatMessageItem.reviewGate(
            id: UUID(),
            createdAt: now.addingTimeInterval(-3600),
            senderAgentId: worker.id,
            senderName: worker.name,
            issueId: "ISS-501",
            title: "Ingress canary rollout",
            filesChanged: 3,
            additions: 40,
            deletions: 10,
            summary: "Verified in staging"
        )
        let followUp = ChatMessageItem.agentText(
            id: UUID(),
            createdAt: now.addingTimeInterval(-1800),
            senderAgentId: worker.id,
            senderName: worker.name,
            markdown: "All staging probes green."
        )
        let humanComment = ChatMessageItem.userPrompt(
            id: UUID(),
            createdAt: now.addingTimeInterval(-600),
            text: "Looks great, please proceed."
        )

        let outline = ConversationOutlineExtractor.extract(
            sessionTitle: issueThread.title,
            messages: [gate, followUp, humanComment],
            thread: issueThread,
            referenceDate: now
        )

        XCTAssertEqual(outline.parents.count, 2)
        XCTAssertEqual(outline.parents[0].messageId, gate.id)
        XCTAssertEqual(outline.parents[0].children.count, 1)
        XCTAssertEqual(outline.parents[0].children[0].messageId, followUp.id)
        XCTAssertEqual(outline.parents[1].messageId, humanComment.id)
        XCTAssertTrue(outline.parents[1].children.isEmpty)
    }

    func testOutlineActiveNodeLookupAndScrollProgressSync() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let u1 = ChatMessageItem.userPrompt(id: UUID(), createdAt: now.addingTimeInterval(-500), text: "Step 1")
        let a1 = ChatMessageItem.agentText(id: UUID(), createdAt: now.addingTimeInterval(-400), senderName: "Bot", markdown: "Done 1")
        let noise = ChatMessageItem.agentText(id: UUID(), createdAt: now.addingTimeInterval(-350), senderName: "Bot", markdown: "")
        let u2 = ChatMessageItem.userPrompt(id: UUID(), createdAt: now.addingTimeInterval(-200), text: "Step 2")
        let a2 = ChatMessageItem.agentText(id: UUID(), createdAt: now.addingTimeInterval(-100), senderName: "Bot", markdown: "Done 2")
        let messages = [u1, a1, noise, u2, a2]

        let outline = ConversationOutlineExtractor.extract(
            sessionTitle: "Sync Test",
            messages: messages,
            referenceDate: now
        )

        // Direct message index lookup (including unindexed noise index 2 -> resolves to preceding node a1).
        XCTAssertEqual(outline.activeNodeId(forMessageIndex: 0), u1.id)
        XCTAssertEqual(outline.activeNodeId(forMessageIndex: 1), a1.id)
        XCTAssertEqual(outline.activeNodeId(forMessageIndex: 2), a1.id)
        XCTAssertEqual(outline.activeNodeId(forMessageIndex: 3), u2.id)
        XCTAssertEqual(outline.activeNodeId(forMessageIndex: 4), a2.id)

        // Scroll progress across full window 0..<5.
        XCTAssertEqual(outline.activeNodeId(scrollProgress: 0.0, visibleWindowRange: 0..<5), u1.id)
        XCTAssertEqual(outline.activeNodeId(scrollProgress: 0.75, visibleWindowRange: 0..<5), u2.id)
        XCTAssertEqual(outline.activeNodeId(scrollProgress: 1.0, visibleWindowRange: 0..<5), a2.id)

        // Scroll progress across a clipped trailing MessageWindow (e.g. indices 3..<5).
        XCTAssertEqual(outline.activeNodeId(scrollProgress: 0.0, visibleWindowRange: 3..<5), u2.id)
        XCTAssertEqual(outline.activeNodeId(scrollProgress: 1.0, visibleWindowRange: 3..<5), a2.id)

        // Visible message ID lookup prefers topmost visible outline node, or preceding node for noise.
        let orderedIds = messages.map(\.id)
        XCTAssertEqual(
            outline.activeNodeId(forVisibleMessageIds: [u2.id, a2.id], orderedMessageIds: orderedIds),
            u2.id
        )
        XCTAssertEqual(
            outline.activeNodeId(forVisibleMessageIds: [noise.id], orderedMessageIds: orderedIds),
            a1.id
        )
    }
}

// MARK: - Stub HTTP Transport for Live Session Creation

private actor SessionCreationTransportStub: HTTPTransporting {
    struct RecordedRequest: @unchecked Sendable {
        let method: String
        let path: String
        let body: [String: Any]
    }

    private var requests: [RecordedRequest] = []
    private var shouldFailSessionCreate = false

    func setShouldFailSessionCreate(_ value: Bool) {
        shouldFailSessionCreate = value
    }

    func snapshot() -> [RecordedRequest] {
        requests
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let method = request.httpMethod ?? "GET"
        let path = url.path
        let parsedBody: [String: Any]
        if let httpBody = request.httpBody,
           let json = try? JSONSerialization.jsonObject(with: httpBody) as? [String: Any] {
            parsedBody = json
        } else {
            parsedBody = [:]
        }
        requests.append(RecordedRequest(method: method, path: path, body: parsedBody))

        func response(statusCode: Int, json: String) -> (Data, URLResponse) {
            let http = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (Data(json.utf8), http)
        }

        switch (method, path) {
        case ("GET", "/api/agents"):
            return response(
                statusCode: 200,
                json: """
                [
                  {
                    "id": "agent-live-mika",
                    "name": "Mika",
                    "description": "Lead Engineer",
                    "model": "claude-opus-4-6",
                    "runtime_id": "rt-1",
                    "status": "idle"
                  }
                ]
                """
            )

        case ("POST", "/api/chat/sessions"):
            if shouldFailSessionCreate {
                return response(
                    statusCode: 500,
                    json: #"{"error":{"code":"internal_error","message":"failed to create session"}}"#
                )
            }
            let title = (parsedBody["title"] as? String) ?? "Mika"
            let agentId = (parsedBody["agent_id"] as? String) ?? "agent-live-mika"
            return response(
                statusCode: 201,
                json: """
                {
                  "id": "sess-created-42",
                  "agent_id": "\(agentId)",
                  "title": "\(title)",
                  "status": "active",
                  "unread_count": 0,
                  "pinned": false,
                  "created_at": "2026-12-10T10:00:00Z",
                  "updated_at": "2026-12-10T10:00:00Z"
                }
                """
            )

        case ("GET", "/api/chat/sessions"):
            return response(
                statusCode: 200,
                json: """
                [
                  {
                    "id": "sess-created-42",
                    "agent_id": "agent-live-mika",
                    "title": "Release Checklist",
                    "status": "active",
                    "unread_count": 0,
                    "pinned": false,
                    "created_at": "2026-12-10T10:00:00Z",
                    "updated_at": "2026-12-10T10:00:00Z"
                  }
                ]
                """
            )

        case ("GET", "/api/issues"):
            return response(statusCode: 200, json: #"{"issues":[],"total":0}"#)

        case ("POST", "/api/chat/sessions/sess-created-42/messages"):
            return response(
                statusCode: 201,
                json: """
                {
                  "message_id": "msg-101",
                  "task_id": "task-101",
                  "created_at": "2026-12-10T10:00:05Z"
                }
                """
            )

        default:
            return response(statusCode: 200, json: "[]")
        }
    }
}
