import Foundation
import XCTest
@testable import MulticaCore

actor ScriptedWebSocketConnection: WebSocketConnecting {
    enum Step: Sendable {
        case message(WebSocketMessage)
        case fail(Error)
        case holdOpen
    }

    private var steps: [Step]
    private(set) var sentMessages: [WebSocketMessage] = []
    private(set) var closedCount: Int = 0
    var hasDeliveredAllMessages: Bool { steps.isEmpty }

    init(steps: [Step]) {
        self.steps = steps
    }

    func send(_ message: WebSocketMessage) async throws {
        sentMessages.append(message)
    }

    func receive() async throws -> WebSocketMessage {
        guard !steps.isEmpty else {
            throw URLError(.networkConnectionLost)
        }
        let next = steps.removeFirst()
        switch next {
        case .message(let msg):
            return msg
        case .fail(let err):
            throw err
        case .holdOpen:
            while !Task.isCancelled {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            throw CancellationError()
        }
    }

    func sendPing() async throws {}

    func close(code: URLSessionWebSocketTask.CloseCode, reason: String?) async {
        _ = (code, reason)
        closedCount += 1
    }

    func recordedSentMessages() -> [WebSocketMessage] {
        sentMessages
    }
}

actor MockWebSocketTransport: WebSocketTransporting {
    private var connections: [ScriptedWebSocketConnection]
    private(set) var recordedRequests: [URLRequest] = []

    init(connections: [ScriptedWebSocketConnection]) {
        self.connections = connections
    }

    func connect(to request: URLRequest) async throws -> any WebSocketConnecting {
        recordedRequests.append(request)
        guard !connections.isEmpty else {
            throw URLError(.cannotConnectToHost)
        }
        return connections.removeFirst()
    }

    func allRequests() -> [URLRequest] {
        recordedRequests
    }
}

final class MulticaWebSocketStreamTests: XCTestCase {
    func testFirstFrameAuthHandshakeEventsAndReconnectCatchUp() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-1", workspaceSlug: "acme")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_ws_token")

        let firstConn = ScriptedWebSocketConnection(steps: [
            .message(.text(#"{"type":"auth_ack"}"#)),
            .message(.text(#"{"type":"task:message","payload":{"task_id":"t-1","chat_session_id":"sess-1","type":"text","content":"Hello from WS"}}"#)),
            .message(.text(#"{"type":"chat:quick_actions","payload":{"session_id":"sess-1","actions":[{"label":"Run tests","prompt":"Run swift test","primary":true}]}}"#)),
            .fail(URLError(.networkConnectionLost)),
        ])

        let secondConn = ScriptedWebSocketConnection(steps: [
            .message(.text(#"{"type":"auth_ack"}"#)),
            .message(.text(#"{"type":"chat:done","payload":{"session_id":"sess-1","task_id":"t-1"}}"#)),
            .holdOpen,
        ])

        let transport = MockWebSocketTransport(connections: [firstConn, secondConn])
        let apiClient = MulticaAPIClient(authManager: auth)
        let stream = MulticaWebSocketStream(
            apiClient: apiClient,
            transport: transport,
            reconnectPolicy: SSEReconnectPolicy(initialDelay: 0.01, maxDelay: 0.05, maxRetries: 2, jitterFactor: 0),
            authTimeoutSeconds: 2.0,
            keepaliveIntervalSeconds: 0,
            sleep: { _ in }
        )

        let consumer = Task<[MulticaSSEEvent], Error> {
            var collected: [MulticaSSEEvent] = []
            for try await event in stream.events(for: profile) {
                collected.append(event)
                if case .chatTurnFinished = event {
                    break
                }
            }
            return collected
        }
        let received = try await consumer.value

        // Verify URL NEVER contains token and auth frame sent first on both connections.
        let requests = await transport.allRequests()
        XCTAssertEqual(requests.count, 2)
        for req in requests {
            let urlStr = try XCTUnwrap(req.url?.absoluteString)
            XCTAssertTrue(urlStr.contains("workspace_slug=acme"))
            XCTAssertFalse(urlStr.contains("mul_ws_token"))
        }

        let firstSent = await firstConn.recordedSentMessages()
        XCTAssertEqual(firstSent.count, 1)
        if case .text(let authJSON) = firstSent[0] {
            let parsed = try JSONSerialization.jsonObject(with: Data(authJSON.utf8)) as? [String: Any]
            XCTAssertEqual(parsed?["type"] as? String, "auth")
            let payload = parsed?["payload"] as? [String: Any]
            XCTAssertEqual(payload?["token"] as? String, "mul_ws_token")
        } else {
            XCTFail("Expected JSON text auth frame")
        }

        // Verify connected -> delta -> quickActions -> reconnecting -> connected -> syncRefreshRequested -> chatTurnFinished
        XCTAssertTrue(received.contains(.connected))
        XCTAssertTrue(received.contains { if case .agentTextDelta(let tid, _, _, _, let delta, true) = $0 { return tid == "chat:sess-1" && delta == "Hello from WS" }; return false })
        XCTAssertTrue(received.contains { if case .quickActionsUpdated(let tid, _, _, let actions, false) = $0 { return tid == "chat:sess-1" && actions.first?.label == "Run tests" }; return false })
        XCTAssertTrue(received.contains { if case .reconnecting(let attempt, _, _, _) = $0 { return attempt == 1 }; return false })
        XCTAssertTrue(received.contains(.syncRefreshRequested(reason: "websocket_reconnected")))
        XCTAssertTrue(received.contains(.chatTurnFinished(threadId: "chat:sess-1", taskId: "t-1")))
    }

    func testAuthRejectionStopsImmediatelyWithoutRetry() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-1", workspaceSlug: "acme")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_expired")

        let rejectedConn = ScriptedWebSocketConnection(steps: [
            .message(.text(#"{"error":"invalid or expired token"}"#)),
        ])
        let transport = MockWebSocketTransport(connections: [rejectedConn])
        let apiClient = MulticaAPIClient(authManager: auth)
        let stream = MulticaWebSocketStream(
            apiClient: apiClient,
            transport: transport,
            reconnectPolicy: SSEReconnectPolicy(initialDelay: 0.01, maxRetries: 5, jitterFactor: 0),
            keepaliveIntervalSeconds: 0,
            sleep: { _ in }
        )

        do {
            for try await _ in stream.events(for: profile) {}
            XCTFail("Expected unauthorized error")
        } catch let error as MulticaAPIError {
            XCTAssertEqual(error, .unauthorized(message: "invalid or expired token"))
        }

        let requests = await transport.allRequests()
        XCTAssertEqual(requests.count, 1, "Auth failure must NOT retry")
    }

    func testDecoderHandlesRealDomainActionEvents() {
        // 1. task:message tool_use
        let toolEvents = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"task:message","payload":{"task_id":"t-9","issue_id":"iss-2","type":"tool_use","tool":"bash","input":{"cmd":"swift test"}}}"#
        )
        XCTAssertTrue(toolEvents.contains {
            if case .runStatusUpdated(let tid, _, _, _, let rid, let step, _, let log, false) = $0 {
                return tid == "issue:iss-2" && rid == "t-9" && step.contains("bash") && (log?.contains("bash") == true)
            }
            return false
        })

        // 2. issue:updated -> in_review opens reviewGate
        let reviewEvents = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"issue:updated","payload":{"issue":{"id":"iss-2","identifier":"MUL-50","title":"Add WS","status":"in_review","assignee_id":"ag-1"}}}"#
        )
        XCTAssertTrue(reviewEvents.contains {
            if case .reviewGateOpened(let tid, _, _, _, let issueId, let title, _, _, _, _, .pending) = $0 {
                return tid == "issue:iss-2" && issueId == "iss-2" && title.contains("MUL-50")
            }
            return false
        })

        // 3. comment:created -> messageUpserted
        let commentEvents = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"comment:created","payload":{"issue_id":"iss-2","comment":{"id":"c-7","author_type":"agent","author_id":"ag-1","author_name":"Claude","content":"Ready for review"}}}"#
        )
        XCTAssertTrue(commentEvents.contains {
            if case .messageUpserted(let tid, let msg) = $0,
               case .agentText(let md, false) = msg.content {
                return tid == "issue:iss-2" && md == "Ready for review"
            }
            return false
        })

        // 4. daemon:heartbeat -> runtimeStatusUpdated
        let hbEvents = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"daemon:heartbeat","payload":{"runtime_id":"rt-mac","status":"online","active_run_count":2,"max_concurrent_tasks":6}}"#
        )
        XCTAssertEqual(hbEvents, [
            .runtimeStatusUpdated(runtimeId: "rt-mac", status: .online, activeRunCount: 2, maxConcurrency: 6)
        ])

        // 5. app_request:changed -> blockerRaised & blockerResolved
        let appReqPending = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"app_request:changed","payload":{"app_request":{"id":"ar-1","issue_id":"iss-2","status":"pending","app_name":"Linear","tool_name":"close_cycle"}}}"#
        )
        XCTAssertTrue(appReqPending.contains {
            if case .blockerRaised(let tid, _, _, _, let iid, let prompt, let opts) = $0 {
                return tid == "issue:iss-2" && iid == "app-request:ar-1" && prompt.contains("close_cycle") && opts == ["Approve", "Reject"]
            }
            return false
        })

        let appReqApproved = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"app_request:changed","payload":{"app_request":{"id":"ar-1","issue_id":"iss-2","status":"approved"}}}"#
        )
        XCTAssertEqual(appReqApproved, [
            .blockerResolved(threadId: "issue:iss-2", issueId: "app-request:ar-1", selectedOption: "Approve")
        ])

        // 6. pull_request:linked -> pullRequestUpdated
        let prEvents = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"pull_request:linked","payload":{"issue_id":"iss-2","pull_request":{"id":"pr-5","provider":"github","repo_owner":"multica-ai","repo_name":"multica","number":99,"title":"WS support","state":"open","html_url":"https://github.com/multica-ai/multica/pull/99"}}}"#
        )
        XCTAssertTrue(prEvents.contains {
            if case .pullRequestUpdated(let issueId, let pr) = $0 {
                return issueId == "iss-2" && pr?.displayReference == "multica-ai/multica#99"
            }
            return false
        })
    }

    func testLiveDirectChatStreamingContextRoutingChatDoneContentQuickActionsAndBenignFrames() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-live", workspaceSlug: "sample-org")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_synthetic_ws")

        let conn = ScriptedWebSocketConnection(steps: [
            .message(.text(#"{"type":"auth_ack"}"#)),
            .message(.text(#"{"type":"subscriber:added","payload":{}}"#)),
            .message(.text(#"{"type":"chat:message","payload":{"chat_session_id":"sess-live","message_id":"msg-user-1","role":"user","content":"Reply OK","created_at":"2026-12-05T15:00:00Z","task_id":"task-live-1"}}"#)),
            .message(.text(#"{"type":"task:queued","payload":{"task_id":"task-live-1","chat_session_id":"sess-live","issue_id":"","agent_id":"ag-live","status":"queued"}}"#)),
            // Real Multica `task:message` omits `chat_session_id` and `issue_id`!
            .message(.text(#"{"type":"task:message","payload":{"task_id":"task-live-1","seq":1,"type":"text","content":"OK","created_at":"2026-12-05T15:00:02Z"}}"#)),
            .message(.text(#"{"type":"task:usage","payload":{"task_id":"task-live-1"}}"#)),
            .message(.text(#"{"type":"activity:created","payload":{"issue_id":"iss-1"}}"#)),
            .message(.text(#"{"type":"agent:status","payload":{"agent":{"id":"ag-live","status":"idle"}}}"#)),
            // Real Multica `chat:done` carries final assistant `content` and `message_id`.
            .message(.text(#"{"type":"chat:done","payload":{"chat_session_id":"sess-live","task_id":"task-live-1","message_id":"msg-asst-1","content":"OK","created_at":"2026-12-05T15:00:03Z"}}"#)),
            // Real Multica `chat:quick_actions` uses `quick_actions` array key.
            .message(.text(#"{"type":"chat:quick_actions","payload":{"chat_session_id":"sess-live","message_id":"msg-asst-1","task_id":"task-live-1","quick_actions":[{"label":"Continue","prompt":"Continue","primary":true},{"label":"Summary","prompt":"Summarize","primary":false}]}}"#)),
            .holdOpen,
        ])

        let transport = MockWebSocketTransport(connections: [conn])
        let apiClient = MulticaAPIClient(authManager: auth)
        let stream = MulticaWebSocketStream(
            apiClient: apiClient,
            transport: transport,
            reconnectPolicy: SSEReconnectPolicy(initialDelay: 0.01, maxRetries: 0, jitterFactor: 0),
            keepaliveIntervalSeconds: 0,
            sleep: { _ in }
        )

        let consumer = Task<[MulticaSSEEvent], Error> {
            var collected: [MulticaSSEEvent] = []
            for try await event in stream.events(for: profile) {
                collected.append(event)
                if case .quickActionsUpdated = event {
                    break
                }
            }
            return collected
        }
        let received = try await consumer.value

        // 1. User message ID comes from `message_id` (not random UUID)
        let expectedUserId = MulticaIdentifierNormalizer.uuid(from: "msg-user-1")
        XCTAssertTrue(received.contains {
            if case .messageUpserted(let tid, let msg) = $0,
               case .userPrompt(let text, _) = msg.content {
                return tid == "chat:sess-live" && msg.id == expectedUserId && text == "Reply OK"
            }
            return false
        })

        // 2. `task:message` without `chat_session_id` is routed via tracked `task_id` context
        XCTAssertTrue(received.contains {
            if case .agentTextDelta(let tid, _, let agentId, _, let delta, true) = $0 {
                return tid == "chat:sess-live" && agentId == "ag-live" && delta == "OK"
            }
            return false
        })

        // 3. `chat:done` upserts final assistant message using `message_id` and `content`
        let expectedAssistantId = MulticaIdentifierNormalizer.uuid(from: "msg-asst-1")
        XCTAssertTrue(received.contains {
            if case .messageUpserted(let tid, let msg) = $0,
               case .agentText(let md, false) = msg.content {
                return tid == "chat:sess-live" && msg.id == expectedAssistantId && md == "OK"
            }
            return false
        })

        // 4. `chat:quick_actions` parses `quick_actions` key
        XCTAssertTrue(received.contains {
            if case .quickActionsUpdated(let tid, _, _, let actions, false) = $0 {
                return tid == "chat:sess-live" && actions.count == 2 && actions[0].label == "Continue" && actions[0].primary
            }
            return false
        })

        // 5. Nested `agent:status` decodes directly and benign frames produce zero `.unknown`
        XCTAssertTrue(received.contains(.agentStatusUpdated(agentId: "ag-live", status: .idle, threadId: nil)))
        XCTAssertFalse(received.contains { if case .unknown = $0 { return true }; return false })
    }

    func testKeepaliveLoopSendsJSONPingFramesSafelyWithoutCrashing() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-ka", workspaceSlug: "acme")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_ka")

        let conn = ScriptedWebSocketConnection(steps: [
            .message(.text(#"{"type":"auth_ack"}"#)),
            .holdOpen,
        ])
        let transport = MockWebSocketTransport(connections: [conn])
        let apiClient = MulticaAPIClient(authManager: auth)
        let stream = MulticaWebSocketStream(
            apiClient: apiClient,
            transport: transport,
            reconnectPolicy: SSEReconnectPolicy(initialDelay: 0.01, maxRetries: 0, jitterFactor: 0),
            keepaliveIntervalSeconds: 0.02
        )

        let task = Task {
            for try await _ in stream.events(for: profile) {}
        }
        try await Task.sleep(nanoseconds: 90_000_000)
        task.cancel()
        _ = await task.result

        let sent = await conn.recordedSentMessages()
        let pingCount = sent.filter { msg in
            if case .text(let t) = msg { return t == #"{"type":"ping"}"# }
            return false
        }.count
        XCTAssertGreaterThanOrEqual(pingCount, 2)
    }

    func testTaskCompletionAndIssueBlockedTransitionsEmitTurnFinishedForIssueThreads() {
        let context: [String: MulticaWebSocketEventDecoder.TaskStreamContext] = [
            "task-iss-9": .init(threadId: "issue:iss-9", agentId: "ag-9")
        ]

        // task:completed on an Issue thread (even when payload omits issue_id!) resolves via taskContext
        // and emits chatTurnFinished so streaming cursors never stick.
        let completed = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"task:completed","payload":{"task_id":"task-iss-9"}}"#,
            taskContext: context
        )
        XCTAssertTrue(completed.contains(.chatTurnFinished(threadId: "issue:iss-9", taskId: "task-iss-9")))
        XCTAssertTrue(completed.contains(.agentStatusUpdated(agentId: "ag-9", status: .idle, threadId: "issue:iss-9")))

        let failed = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"task:failed","payload":{"task_id":"task-iss-9"}}"#,
            taskContext: context
        )
        XCTAssertTrue(failed.contains(.chatTurnFinished(threadId: "issue:iss-9", taskId: "task-iss-9")))

        let cancelled = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"task:cancelled","payload":{"task_id":"task-iss-9"}}"#,
            taskContext: context
        )
        XCTAssertTrue(cancelled.contains(.chatTurnFinished(threadId: "issue:iss-9", taskId: "task-iss-9")))

        // issue:updated -> blocked, in_review, done, cancelled all emit chatTurnFinished.
        for status in ["blocked", "in_review", "done", "cancelled"] {
            let events = MulticaWebSocketEventDecoder.decodeEvents(
                from: #"{"type":"issue:updated","payload":{"issue":{"id":"iss-9","identifier":"MUL-9","title":"Fix bug","status":"\#(status)","assignee_id":"ag-9"}}}"#
            )
            XCTAssertTrue(
                events.contains(.chatTurnFinished(threadId: "issue:iss-9", taskId: nil)),
                "Expected chatTurnFinished when issue transitions to \(status)"
            )
        }
    }

    func testDecoderPreservesRealAgentUUIDAndIgnoresNonAgentActorId() {
        // 1. comment:created with author_type="agent", author_id UUID, no author_name (or generic "Agent")
        let commentEvents = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"comment:created","actor_type":"member","actor_id":"usr-human-1","payload":{"issue_id":"iss-1","comment":{"id":"c-42","author_type":"agent","author_id":"ag-uuid-42","author_name":"Agent","content":"Final reply"}}}"#
        )
        XCTAssertEqual(commentEvents.count, 1)
        if case .messageUpserted(let tid, let msg) = commentEvents[0] {
            XCTAssertEqual(tid, "issue:iss-1")
            XCTAssertEqual(msg.senderAgentId, "ag-uuid-42")
            XCTAssertNil(msg.senderName, "Generic 'Agent' label should be normalized to nil so AgentStore resolves the real name")
        } else {
            XCTFail("Expected messageUpserted for comment:created")
        }

        // 2. task:message triggered by a human actor without payload agent_id must NOT copy human actor_id into senderAgentId
        let taskMsgEvents = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"task:message","actor_type":"member","actor_id":"usr-human-1","payload":{"task_id":"t-77","issue_id":"iss-1","type":"text","content":"Working..."}}"#
        )
        if case .agentTextDelta(_, _, let senderAgentId, _, _, true) = taskMsgEvents.first {
            XCTAssertNil(senderAgentId, "Human member actor_id must never overwrite senderAgentId")
        } else {
            XCTFail("Expected agentTextDelta")
        }
    }

    func testDecoderHandlesQuickActionsMetadataChatDoneInlineAndWakeupEvents() {
        // 1. `chat:done` with inline `quick_actions`, `message_kind`, `task_id`
        let doneEvents = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"chat:done","payload":{"chat_session_id":"sess-9","task_id":"t-9","message_id":"msg-9","content":"Done.","message_kind":"message","quick_actions":[{"label":"Run tests","prompt":"Run the unit tests","primary":true}]}}"#
        )
        let expectedMsgId = MulticaIdentifierNormalizer.uuid(from: "msg-9")
        XCTAssertTrue(doneEvents.contains {
            if case .messageUpserted(let tid, let msg) = $0 {
                return tid == "chat:sess-9"
                    && msg.id == expectedMsgId
                    && msg.taskId == "t-9"
                    && msg.messageKind == .message
                    && msg.quickActions?.first?.label == "Run tests"
            }
            return false
        })
        XCTAssertTrue(doneEvents.contains {
            if case .quickActionsUpdated(let tid, let mid, let taskId, let actions, let failed) = $0 {
                return tid == "chat:sess-9"
                    && mid == expectedMsgId
                    && taskId == "t-9"
                    && actions.count == 1
                    && failed == false
            }
            return false
        })

        // 2. `chat:quick_actions` preserves `message_id`, `task_id`, and `failed` flag
        let qaFailed = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"chat:quick_actions","payload":{"chat_session_id":"sess-9","task_id":"t-9","message_id":"msg-9","quick_actions":[],"failed":true}}"#
        )
        XCTAssertEqual(
            qaFailed,
            [.quickActionsUpdated(threadId: "chat:sess-9", messageId: expectedMsgId, taskId: "t-9", actions: [], failed: true)]
        )

        // 3. `chat:message` with `message_kind == "wakeup"` decodes to `.wakeupDivider` (never blank userPrompt)
        let wakeupMsgEvents = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"chat:message","payload":{"chat_session_id":"sess-9","message":{"id":"msg-wk-1","role":"user","content":"","message_kind":"wakeup","wakeup_id":"wk-9","task_id":"t-wk-9"}}}"#
        )
        XCTAssertEqual(wakeupMsgEvents.count, 1)
        if case .messageUpserted(let tid, let msg) = wakeupMsgEvents[0],
           case .wakeupDivider(let wakeupId, _) = msg.content {
            XCTAssertEqual(tid, "chat:sess-9")
            XCTAssertEqual(wakeupId, "wk-9")
            XCTAssertEqual(msg.messageKind, .wakeup)
            XCTAssertEqual(msg.taskId, "t-wk-9")
        } else {
            XCTFail("Expected wakeupDivider for message_kind == wakeup")
        }

        // 4. `chat:wakeup_changed` decodes to targeted `.chatWakeupChanged`
        let wakeupChanged = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"chat:wakeup_changed","payload":{"chat_session_id":"sess-9","wakeup_id":"wk-9","status":"fired","task_id":"t-wk-9"}}"#
        )
        XCTAssertEqual(
            wakeupChanged,
            [.chatWakeupChanged(threadId: "chat:sess-9", wakeupId: "wk-9", status: .fired, taskId: "t-wk-9")]
        )
    }
}
