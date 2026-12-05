import Foundation
import XCTest
@testable import MulticaCore

final class StoreIntegrationTests: XCTestCase {
    @MainActor
    func testStoresApplyAllSSEEventTypes() async {
        let mockService = MockMulticaService(stepDelayNanoseconds: 0)
        let coordinator = MulticaSyncCoordinator(mode: .mock, mockService: mockService)
        await coordinator.loadAll()

        let threadId = "thread-lead"
        let nonSelectedThreadId = "thread-codex"
        coordinator.chatStore.selectThread(threadId)

        let msgId = UUID()
        // 1. Streaming agent text deltas on non-selected thread increments unreadCount and sets streaming state.
        let initialUnread = coordinator.chatStore.threads.first(where: { $0.id == nonSelectedThreadId })?.unreadCount ?? 0
        coordinator.applySSEEvent(
            .agentTextDelta(
                threadId: nonSelectedThreadId,
                messageId: msgId,
                senderAgentId: "agent-codex",
                senderName: "Codex Worker",
                delta: "Analyzing ",
                isStreaming: true
            )
        )
        XCTAssertTrue(coordinator.chatStore.activeStreamingThreadIds.contains(nonSelectedThreadId))
        XCTAssertEqual(
            coordinator.chatStore.threads.first(where: { $0.id == nonSelectedThreadId })?.unreadCount,
            initialUnread + 1
        )

        coordinator.applySSEEvent(
            .agentTextDelta(
                threadId: nonSelectedThreadId,
                messageId: msgId,
                senderAgentId: "agent-codex",
                senderName: "Codex Worker",
                delta: "migrations...",
                isStreaming: false
            )
        )
        XCTAssertFalse(coordinator.chatStore.activeStreamingThreadIds.contains(nonSelectedThreadId))

        let streamedMsg = coordinator.chatStore.messages(for: nonSelectedThreadId).first(where: { $0.id == msgId })
        if case .agentText(let markdown, let isStreaming) = streamedMsg?.content {
            XCTAssertEqual(markdown, "Analyzing migrations...")
            XCTAssertFalse(isStreaming)
        } else {
            XCTFail("Expected merged agentText message")
        }

        // 2. Live run pill status update appends logs in place by runId.
        let runMsgId = UUID()
        coordinator.applySSEEvent(
            .runStatusUpdated(
                threadId: threadId,
                messageId: runMsgId,
                senderAgentId: "agent-lead",
                senderName: "Lead Bot",
                runId: "run-sse-1",
                currentStep: "Building",
                elapsedSeconds: 5,
                logLine: "[info] swift build",
                isCompleted: false
            )
        )
        coordinator.applySSEEvent(
            .runStatusUpdated(
                threadId: threadId,
                messageId: UUID(), // Different messageId, same runId -> still updates in place.
                senderAgentId: "agent-lead",
                senderName: "Lead Bot",
                runId: "run-sse-1",
                currentStep: "Tests passed",
                elapsedSeconds: 18,
                logLine: "[ok] 12 tests passed",
                isCompleted: true
            )
        )
        let matchingRuns = coordinator.chatStore.messages(for: threadId).filter {
            if case .liveRunStatus(let rId, _, _, _, _) = $0.content { return rId == "run-sse-1" }
            return false
        }
        XCTAssertEqual(matchingRuns.count, 1)
        if case .liveRunStatus(_, let step, let elapsed, let logs, let done) = matchingRuns[0].content {
            XCTAssertEqual(step, "Tests passed")
            XCTAssertEqual(elapsed, 18)
            XCTAssertEqual(logs, ["[info] swift build", "[ok] 12 tests passed"])
            XCTAssertTrue(done)
        }

        // 3. Review gate opened & resolved syncs AgentStore status.
        let initialPending = coordinator.chatStore.pendingReviewCount
        coordinator.applySSEEvent(
            .reviewGateOpened(
                threadId: threadId,
                messageId: UUID(),
                senderAgentId: "agent-lead",
                senderName: "Lead Bot",
                issueId: "ISS-777",
                title: "Implement SSE",
                filesChanged: 4,
                additions: 200,
                deletions: 15,
                summary: "Complete SSE stack",
                status: .pending
            )
        )
        XCTAssertEqual(coordinator.chatStore.pendingReviewCount, initialPending + 1)
        XCTAssertEqual(coordinator.agentStore.agent(withId: "agent-lead")?.status, .waitingReview)

        coordinator.applySSEEvent(
            .reviewGateUpdated(threadId: threadId, issueId: "ISS-777", status: .approved)
        )
        XCTAssertEqual(coordinator.chatStore.pendingReviewCount, initialPending)
        XCTAssertEqual(coordinator.agentStore.agent(withId: "agent-lead")?.status, .idle)

        // 4. Blocker raised & resolved.
        coordinator.applySSEEvent(
            .blockerRaised(
                threadId: threadId,
                messageId: UUID(),
                senderAgentId: "agent-lead",
                senderName: "Lead Bot",
                issueId: "ISS-888",
                prompt: "Enable strict mode?",
                options: ["Yes", "No"]
            )
        )
        coordinator.applySSEEvent(
            .blockerResolved(threadId: threadId, issueId: "ISS-888", selectedOption: "Yes")
        )
        let resolvedBlocker = coordinator.chatStore.messages(for: threadId).first {
            if case .blockerQuestion(let id, _, _, _) = $0.content { return id == "ISS-888" }
            return false
        }
        if case .blockerQuestion(_, _, _, let selected) = resolvedBlocker?.content {
            XCTAssertEqual(selected, "Yes")
        } else {
            XCTFail("Expected resolved blocker question")
        }

        // 5. Runtime status updates reflect in RuntimeStore.
        coordinator.applySSEEvent(
            .runtimeStatusUpdated(
                runtimeId: "rt-edge-eu",
                status: .online,
                activeRunCount: 2,
                maxConcurrency: 4
            )
        )
        XCTAssertEqual(coordinator.runtimeStore.onlineRuntimeCount, 3)
        XCTAssertEqual(coordinator.runtimeStore.runtimes.first(where: { $0.id == "rt-edge-eu" })?.maxConcurrency, 4)
    }

    @MainActor
    func testSendPromptAutomaticallySteersRunningThreadInMockMode() async {
        let mockService = MockMulticaService(stepDelayNanoseconds: 0)
        let chatStore = ChatStore(service: mockService)
        await chatStore.loadInitialData()

        // thread-codex has agent-codex (.running) and active incomplete run "run-904".
        XCTAssertTrue(chatStore.isThreadRunning("thread-codex"))
        XCTAssertEqual(chatStore.activeRunId(for: "thread-codex"), "run-904")

        await chatStore.sendPrompt("Skip slow seed script", in: "thread-codex")

        let messages = chatStore.messages(for: "thread-codex")
        let steerAck = messages.first {
            if case .agentText(let md, _) = $0.content {
                return md.contains("Steer received for `run-904`")
            }
            return false
        }
        XCTAssertNotNil(steerAck)

        let updatedRun = messages.first {
            if case .liveRunStatus(let id, _, _, let logs, let isCompleted) = $0.content {
                return id == "run-904"
                    && isCompleted
                    && logs.contains(where: { $0.contains("[steer] Injected user guidance: Skip slow seed script") })
            }
            return false
        }
        XCTAssertNotNil(updatedRun, "Steered standalone mock run should inject guidance and settle to completed")
        XCTAssertEqual(
            chatStore.threads.first(where: { $0.id == "thread-codex" })?.primaryAgent?.status,
            .idle
        )
    }

    @MainActor
    func testMidRunAndEarlySteerContinueCleanlyToCompletionWithoutStuckPill() async throws {
        let mockService = MockMulticaService(stepDelayNanoseconds: 25_000_000)
        let chatStore = ChatStore(service: mockService)
        await chatStore.loadInitialData()

        // 1. Mid-run steer: wait until the new run pill appears, then steer it.
        let runTask = Task {
            await chatStore.sendPrompt("Implement retry metrics", in: "thread-lead")
        }

        var activeRunId: String?
        for _ in 0..<80 {
            if let current = chatStore.activeRunId(for: "thread-lead") {
                activeRunId = current
                break
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let midRunId = try XCTUnwrap(activeRunId, "Expected simulated run pill to appear")

        let steerTask = Task {
            await chatStore.sendPrompt("Add histogram buckets too", in: "thread-lead")
        }

        await runTask.value
        await steerTask.value

        let midRunPill = chatStore.messages(for: "thread-lead").last { item in
            if case .liveRunStatus(let id, _, _, _, _) = item.content { return id == midRunId }
            return false
        }
        guard case .liveRunStatus(_, _, _, let midLogs, let midCompleted) = midRunPill?.content else {
            return XCTFail("Expected steered run pill")
        }
        XCTAssertTrue(midCompleted, "Steered run pill must settle to completed instead of spinning forever")
        XCTAssertTrue(midLogs.contains(where: { $0.contains("Add histogram buckets too") }))

        // 2. Early steer: steer immediately while text is still streaming (before pill exists).
        let earlyRunTask = Task {
            await chatStore.sendPrompt("Harden webhook signature check", in: "thread-lead")
        }
        try await Task.sleep(nanoseconds: 5_000_000)
        let earlySteerTask = Task {
            await chatStore.sendPrompt("Reject replay timestamps over 5m", in: "thread-lead")
        }

        await earlyRunTask.value
        await earlySteerTask.value

        let leadPills: [(runId: String, logs: [String], isCompleted: Bool)] = chatStore.messages(for: "thread-lead").compactMap { item in
            guard case .liveRunStatus(let id, _, _, let logs, let done) = item.content else { return nil }
            return (id, logs, done)
        }
        XCTAssertFalse(leadPills.contains(where: { $0.runId == "run-904" }), "Early steer must never spawn a bogus run-904 pill")
        XCTAssertTrue(leadPills.allSatisfy(\.isCompleted), "Every finished pill must be completed")
        XCTAssertTrue(leadPills.last?.logs.contains(where: { $0.contains("Reject replay timestamps over 5m") }) ?? false)
    }

    @MainActor
    func testLateSteerOrOutOfOrderSSEUpdateNeverReopensCompletedRunPill() async throws {
        let chatStore = ChatStore(service: MockMulticaService(stepDelayNanoseconds: 0))
        await chatStore.loadInitialData()

        let pillId = UUID()
        chatStore.applySSEEvent(
            .runStatusUpdated(
                threadId: "thread-lead",
                messageId: pillId,
                senderAgentId: "agent-lead",
                senderName: "Lead Bot",
                runId: "run-live-late",
                currentStep: "Running tests",
                elapsedSeconds: 12,
                logLine: "[exec] swift test",
                isCompleted: false
            )
        )
        chatStore.applySSEEvent(
            .runStatusUpdated(
                threadId: "thread-lead",
                messageId: pillId,
                senderAgentId: "agent-lead",
                senderName: "Lead Bot",
                runId: "run-live-late",
                currentStep: "All tests passed",
                elapsedSeconds: 30,
                logLine: "[ok] 12/12 passed",
                isCompleted: true
            )
        )
        // Late steer update arrives after completion with isCompleted == false and smaller elapsedSeconds.
        chatStore.applySSEEvent(
            .runStatusUpdated(
                threadId: "thread-lead",
                messageId: UUID(),
                senderAgentId: "agent-lead",
                senderName: "Lead Bot",
                runId: "run-live-late",
                currentStep: "Steered run: check edge cases",
                elapsedSeconds: 22,
                logLine: "[steer] Injected user guidance: check edge cases",
                isCompleted: false
            )
        )

        let pill = try XCTUnwrap(chatStore.messages(for: "thread-lead").first(where: { $0.id == pillId }))
        guard case .liveRunStatus(_, let step, let elapsed, let logs, let isCompleted) = pill.content else {
            return XCTFail("Expected liveRunStatus pill")
        }
        XCTAssertTrue(isCompleted, "Late in-progress steer update must not revert a completed pill back to running")
        XCTAssertEqual(step, "All tests passed")
        XCTAssertEqual(elapsed, 30, "Elapsed time must remain monotonic")
        XCTAssertTrue(logs.contains("[steer] Injected user guidance: check edge cases"))
    }

    @MainActor
    func testTwoConcurrentActiveRunsStayIsolatedWithDistinctIdsAndPriorities() async throws {
        let chatStore = ChatStore(service: MockMulticaService(stepDelayNanoseconds: 15_000_000))
        await chatStore.loadInitialData()

        let prompt = "Audit rate limiter burst window"
        async let leadRun: Void = chatStore.sendPrompt(prompt, in: "thread-lead")
        async let squadRun: Void = chatStore.sendPrompt(prompt, in: "thread-squad")
        _ = await (leadRun, squadRun)

        let matching = chatStore.runActivitySnapshots.filter { $0.taskTitle == prompt }
        XCTAssertEqual(matching.count, 2)
        XCTAssertEqual(Set(matching.map(\.runId)).count, 2)
        XCTAssertEqual(Set(matching.map(\.issueId)).count, 2)
        XCTAssertEqual(Set(matching.map(\.id)).count, 2)
        XCTAssertEqual(Set(matching.map(\.threadId)), ["thread-lead", "thread-squad"])
        XCTAssertTrue(matching.allSatisfy { $0.phase == .waitingReview })
    }

    @MainActor
    func testOneSwitchMockToLiveModeWithWebSocketAndProfileSwitching() async throws {
        let cloudProfile = ServerProfile.cloud(workspaceId: "ws-live", workspaceSlug: "live-team")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(cloudProfile, token: "mul_live_token")

        let httpTransport = MockHTTPTransport { request in
            let url = request.url!
            let json: String
            switch url.path {
            case "/api/agents":
                json = """
                [
                  {
                    "id": "live-agent-1",
                    "name": "Live Agent",
                    "runtime_provider": "claude",
                    "model": "claude-sonnet-4",
                    "runtime_id": "live-rt-1",
                    "status": "working"
                  }
                ]
                """
            case "/api/runtimes":
                json = """
                [
                  {
                    "id": "live-rt-1",
                    "name": "prod-runner-01",
                    "device_info": "Ubuntu 24.04",
                    "status": "online",
                    "max_concurrent_tasks": 6
                  }
                ]
                """
            case "/api/agent-task-snapshot":
                json = #"[{"id":"t-active","agent_id":"live-agent-1","runtime_id":"live-rt-1","status":"running"}]"#
            case "/api/chat/sessions":
                json = """
                [
                  {
                    "id": "sess-live-1",
                    "agent_id": "live-agent-1",
                    "title": "Live Agent",
                    "status": "active",
                    "updated_at": "2026-12-05T08:00:00Z"
                  }
                ]
                """
            case "/api/issues":
                json = #"{"issues":[],"total":0}"#
            case "/api/chat/sessions/sess-live-1/messages":
                json = "[]"
            case "/api/chat/sessions/sess-live-1/pending-task":
                json = ""
            case "/api/app-requests":
                json = "[]"
            default:
                json = "{}"
            }
            return (
                Data(json.utf8),
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }

        let wsConn = ScriptedWebSocketConnection(steps: [
            .message(.text(#"{"type":"auth_ack"}"#)),
            .message(.text(#"{"type":"task:message","payload":{"task_id":"task-live-1","chat_session_id":"sess-live-1","agent_id":"live-agent-1","type":"text","content":"Streaming from live WebSocket!"}}"#)),
            .message(.text(#"{"type":"chat:done","payload":{"session_id":"sess-live-1","task_id":"task-live-1"}}"#)),
            .message(.text(#"{"type":"chat:quick_actions","payload":{"session_id":"sess-live-1","actions":[{"label":"Ship it","prompt":"Deploy to staging","primary":true}]}}"#)),
            .message(.text(#"{"type":"daemon:heartbeat","payload":{"runtime_id":"live-rt-1","status":"online","active_run_count":4,"max_concurrent_tasks":6}}"#)),
            .holdOpen,
        ])
        let wsTransport = MockWebSocketTransport(connections: [wsConn])

        let apiClient = MulticaAPIClient(authManager: auth, transport: httpTransport)
        let wsStream = MulticaWebSocketStream(
            apiClient: apiClient,
            transport: wsTransport,
            reconnectPolicy: SSEReconnectPolicy(initialDelay: 0.01, maxRetries: 1, jitterFactor: 0),
            keepaliveIntervalSeconds: 0,
            sleep: { _ in }
        )

        let suiteName = "test.multica.mode.\(UUID().uuidString)"
        let modeStore = MulticaModePreferenceStore(suiteName: suiteName)

        let coordinator = MulticaSyncCoordinator(
            mode: .mock,
            authManager: auth,
            apiClient: apiClient,
            mockService: MockMulticaService(stepDelayNanoseconds: 0),
            sseStream: wsStream,
            modePreferenceStore: modeStore
        )

        // Start in Mock mode.
        await coordinator.loadAll()
        XCTAssertEqual(coordinator.mode, .mock)
        XCTAssertEqual(coordinator.agentStore.agents.count, 4)
        XCTAssertEqual(coordinator.chatStore.threads.count, 3)

        // One-switch into Live mode -> reloads from live /api + connects live /ws stream + persists mode.
        await coordinator.switchMode(to: .live, reload: true, autoConnectStream: true)
        XCTAssertEqual(coordinator.mode, .live)
        XCTAssertEqual(modeStore.loadPreferredMode(), .live)
        XCTAssertEqual(coordinator.agentStore.agents.map(\.id), ["live-agent-1"])
        XCTAssertEqual(coordinator.chatStore.threads.map(\.id), ["chat:sess-live-1"])

        // Wait briefly for the background WebSocket task to deliver scripted events.
        for _ in 0..<40 {
            if coordinator.chatStore.messages(for: "chat:sess-live-1").count == 1
                && coordinator.runtimeStore.runtimes.first?.activeRunCount == 4
                && coordinator.chatStore.quickActions(for: "chat:sess-live-1").count == 1 {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertTrue(coordinator.connectionState.isConnected)
        XCTAssertEqual(coordinator.runtimeStore.runtimes.first?.activeRunCount, 4)
        XCTAssertEqual(coordinator.chatStore.quickActions(for: "chat:sess-live-1").first?.label, "Ship it")
        if case .agentText(let md, let streaming) = coordinator.chatStore.messages(for: "chat:sess-live-1").first?.content {
            XCTAssertEqual(md, "Streaming from live WebSocket!")
            XCTAssertFalse(streaming)
        } else {
            XCTFail("Expected live WebSocket agentText message")
        }

        // Sending prompt in Direct Chat hits POST /api/chat/sessions/sess-live-1/messages and clears quick actions.
        await coordinator.chatStore.sendPrompt("Focus on unit tests", in: "chat:sess-live-1")
        let rawLastReq = await httpTransport.lastRequest()
        let lastReq = try XCTUnwrap(rawLastReq)
        XCTAssertEqual(lastReq.url?.path, "/api/chat/sessions/sess-live-1/messages")
        XCTAssertTrue(coordinator.chatStore.quickActions(for: "chat:sess-live-1").isEmpty)

        // Switch back to Mock mode -> stops WebSocket stream, persists .mock, and restores demo data.
        await coordinator.switchMode(to: .mock, reload: true)
        XCTAssertEqual(coordinator.mode, .mock)
        XCTAssertEqual(modeStore.loadPreferredMode(), .mock)
        XCTAssertEqual(coordinator.connectionState, .disconnected)
        XCTAssertEqual(coordinator.agentStore.agents.count, 4)
        XCTAssertEqual(coordinator.chatStore.threads.count, 3)

        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }

    @MainActor
    func testLiveReviewAndBlockerOptimisticRollbackOnServerError() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-fail")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "fail-token")

        let failingTransport = MockHTTPTransport { request in
            (
                Data(#"{"message":"Internal failure"}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            )
        }

        let apiClient = MulticaAPIClient(authManager: auth, transport: failingTransport)

        let reviewMsg = ChatMessageItem.reviewGate(
            issueId: "ISS-ERR-1",
            title: "Risky patch",
            filesChanged: 1,
            additions: 10,
            deletions: 2,
            summary: "Test rollback",
            status: .pending
        )
        let blockerMsg = ChatMessageItem.blockerQuestion(
            issueId: "ISS-ERR-2",
            prompt: "Continue?",
            options: ["Yes", "No"],
            selectedOption: nil
        )
        let thread = ChatThread(
            id: "t-err",
            title: "Lead Bot",
            isGroup: false,
            participants: [MockMulticaService.sampleAgents[0]]
        )

        let chatStore = ChatStore(
            service: apiClient,
            mode: .live,
            initialThreads: [thread],
            initialMessagesByThread: ["t-err": [reviewMsg, blockerMsg]]
        )

        await chatStore.approveReview(messageId: reviewMsg.id, in: "t-err")
        if case .reviewGate(_, _, _, _, _, _, let status) = chatStore.messages(for: "t-err")[0].content {
            XCTAssertEqual(status, .pending)
        } else {
            XCTFail("Expected reviewGate")
        }
        XCTAssertEqual(chatStore.threads[0].primaryAgent?.status, .waitingReview)
        XCTAssertNotNil(chatStore.lastErrorMessage)

        await chatStore.selectBlockerOption("Yes", messageId: blockerMsg.id, in: "t-err")
        if case .blockerQuestion(_, _, _, let selected) = chatStore.messages(for: "t-err")[1].content {
            XCTAssertNil(selected)
        } else {
            XCTFail("Expected blockerQuestion")
        }
    }

    @MainActor
    func testRequestChangesDoesNotAutoSendAndClearsDraftOnSubmitCancelOrThreadSwitch() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-rc")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "rc-token")

        actor RequestRecorder {
            var paths: [(String, String, String)] = []
            func record(method: String, path: String, body: String) {
                paths.append((method, path, body))
            }
            func all() -> [(String, String, String)] { paths }
        }
        let recorder = RequestRecorder()

        let transport = MockHTTPTransport { request in
            let url = request.url!
            let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            await recorder.record(method: request.httpMethod ?? "GET", path: url.path, body: body)
            if url.path == "/api/issue-statuses" {
                return (
                    Data(#"[{"id":"st-prog","key":"in_progress","name":"In Progress","category":"started"}]"#.utf8),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        let apiClient = MulticaAPIClient(authManager: auth, transport: transport)
        let reviewMsg = ChatMessageItem.reviewGate(
            issueId: "iss-rc-1",
            title: "MUL-88: Fix sidebar layout",
            filesChanged: 2,
            additions: 40,
            deletions: 10,
            summary: "Ready for review",
            status: .pending
        )
        let issueThread = ChatThread(
            id: "issue:iss-rc-1",
            title: "Fix sidebar layout",
            isGroup: false,
            kind: .issue,
            participants: [MockMulticaService.sampleAgents[0]],
            activeIssueId: "iss-rc-1",
            issueIdentifier: "MUL-88"
        )
        let otherThread = ChatThread(
            id: "chat:sess-other",
            title: "Lead Bot",
            isGroup: false,
            participants: [MockMulticaService.sampleAgents[0]]
        )

        let chatStore = ChatStore(
            service: apiClient,
            mode: .live,
            initialThreads: [issueThread, otherThread],
            initialMessagesByThread: [issueThread.id: [reviewMsg], otherThread.id: []]
        )

        // 1. Clicking Request Changes enters draft mode with ZERO HTTP requests and NO sticky prefix.
        chatStore.beginRequestChanges(messageId: reviewMsg.id, in: issueThread.id)
        XCTAssertEqual(chatStore.pendingChangeRequest(for: issueThread.id)?.issueId, "iss-rc-1")
        XCTAssertEqual(chatStore.composerDraft(for: issueThread.id), "")
        let requestsAfterBegin = await recorder.all()
        XCTAssertTrue(requestsAfterBegin.isEmpty, "beginRequestChanges must never auto-send")

        // 2. Switching threads cancels pending Request Changes and clears draft text.
        chatStore.setComposerDraft("Unfinished note", for: issueThread.id)
        chatStore.selectThread(otherThread.id)
        XCTAssertNil(chatStore.pendingChangeRequest(for: issueThread.id))
        XCTAssertEqual(chatStore.composerDraft(for: issueThread.id), "")

        // 3. Re-entering and submitting real feedback posts the exact user comment + moves to in_progress, then cleans up.
        chatStore.selectThread(issueThread.id)
        chatStore.beginRequestChanges(messageId: reviewMsg.id, in: issueThread.id)
        chatStore.setComposerDraft("请补上 Sidebar 底部遮挡的边界用例", for: issueThread.id)
        let ok = await chatStore.submitPendingChangeRequest(
            feedback: chatStore.composerDraft(for: issueThread.id),
            in: issueThread.id
        )
        XCTAssertTrue(ok)
        XCTAssertNil(chatStore.pendingChangeRequest(for: issueThread.id))
        XCTAssertEqual(chatStore.composerDraft(for: issueThread.id), "")

        let recorded = await recorder.all()
        XCTAssertTrue(recorded.contains { $0.0 == "POST" && $0.1 == "/api/issues/iss-rc-1/comments" && $0.2.contains("请补上 Sidebar 底部遮挡的边界用例") })
        XCTAssertFalse(recorded.contains { $0.2.contains("Request Changes：请根据 Review 反馈修改后重新提交") })
        XCTAssertTrue(recorded.contains { $0.0 == "PUT" && $0.1 == "/api/issues/iss-rc-1" && $0.2.contains("in_progress") })
    }

    @MainActor
    func testStreamingAndTypingStateAlwaysClearOnCompletionBlockedAgentStatusAndRestRefresh() async throws {
        let agent = AgentContact(
            id: "ag-stream",
            name: "全栈开发运维",
            role: "claude",
            model: "claude-sonnet-4",
            runtimeId: "rt-1",
            status: .running,
            avatarSymbol: "sparkles"
        )
        let issueThread = ChatThread(
            id: "issue:iss-stream",
            title: "Fix streaming caret",
            isGroup: false,
            kind: .issue,
            participants: [agent],
            activeIssueId: "iss-stream",
            issueIdentifier: "MUL-99"
        )

        struct StubRestService: MulticaServiceProtocol {
            let messagesToReturn: [ChatMessageItem]
            func fetchAgents() async throws -> [AgentContact] { [] }
            func fetchRuntimes() async throws -> [RuntimeNode] { [] }
            func fetchThreads() async throws -> [ChatThread] { [] }
            func fetchMessages(for threadId: String) async throws -> [ChatMessageItem] { messagesToReturn }
            func sendMessage(text: String, attachments: [URL], in threadId: String) async throws -> AsyncStream<ChatStreamUpdate> {
                AsyncStream { $0.finish() }
            }
            func submitReviewDecision(_ decision: ReviewDecision, for issueId: String, in threadId: String, comment: String?) async throws {}
            func answerBlocker(option: String, for issueId: String, in threadId: String) async throws {}
        }

        let restHistoricalStreamingMsg = ChatMessageItem.agentText(
            senderAgentId: agent.id,
            senderName: agent.name,
            markdown: "Historical reply from REST",
            isStreaming: true
        )
        let chatStore = ChatStore(
            service: StubRestService(messagesToReturn: [restHistoricalStreamingMsg]),
            mode: .live,
            initialThreads: [issueThread],
            initialMessagesByThread: [issueThread.id: []]
        )

        func startStreamingMessage(label: String) -> UUID {
            let id = UUID()
            chatStore.applySSEEvent(
                .agentTextDelta(
                    threadId: issueThread.id,
                    messageId: id,
                    senderAgentId: agent.id,
                    senderName: agent.name,
                    delta: label,
                    isStreaming: true
                )
            )
            XCTAssertTrue(chatStore.activeStreamingThreadIds.contains(issueThread.id))
            return id
        }

        func assertAllFinalized(_ context: String) {
            XCTAssertFalse(chatStore.activeStreamingThreadIds.contains(issueThread.id), "activeStreamingThreadIds should clear on \(context)")
            for item in chatStore.messages(for: issueThread.id) {
                if case .agentText(_, let isStreaming) = item.content {
                    XCTAssertFalse(isStreaming, "No agentText message may remain isStreaming=true after \(context)")
                }
            }
        }

        // 1. chat:done -> chatTurnFinished clears streaming
        _ = startStreamingMessage(label: "chunk 1")
        chatStore.applySSEEvent(.chatTurnFinished(threadId: issueThread.id, taskId: "task-1"))
        assertAllFinalized("chatTurnFinished")

        // 2. task:completed -> runStatusUpdated(isCompleted: true) clears streaming
        _ = startStreamingMessage(label: "chunk 2")
        chatStore.applySSEEvent(
            .runStatusUpdated(
                threadId: issueThread.id,
                messageId: UUID(),
                senderAgentId: agent.id,
                senderName: agent.name,
                runId: "task-2",
                currentStep: "执行完成",
                elapsedSeconds: 10,
                logLine: nil,
                isCompleted: true
            )
        )
        assertAllFinalized("runStatusUpdated(isCompleted: true)")

        // 3. issue:updated -> blocked (blockerRaised) clears streaming
        _ = startStreamingMessage(label: "chunk 3")
        chatStore.applySSEEvent(
            .blockerRaised(
                threadId: issueThread.id,
                messageId: UUID(),
                senderAgentId: agent.id,
                senderName: agent.name,
                issueId: "iss-stream",
                prompt: "需要确认方案",
                options: ["直接继续执行 (In Progress)", "取消任务"]
            )
        )
        assertAllFinalized("blockerRaised")

        // 4. agent:status transitioning to .idle / .waitingReview (blocked) / .offline (error) clears streaming
        for status in [AgentStatus.idle, .waitingReview, .offline] {
            _ = startStreamingMessage(label: "chunk-\(status.rawValue)")
            chatStore.applySSEEvent(.agentStatusUpdated(agentId: agent.id, status: status, threadId: nil))
            assertAllFinalized("agentStatusUpdated(.\(status.rawValue))")
        }

        // 5. Final agentText message upsert clears earlier streaming bubbles
        _ = startStreamingMessage(label: "chunk 5")
        chatStore.applySSEEvent(
            .messageUpserted(
                threadId: issueThread.id,
                message: .agentText(senderAgentId: agent.id, senderName: agent.name, markdown: "Final comment", isStreaming: false)
            )
        )
        assertAllFinalized("final agentText upsert")

        // 6. REST refresh sanitizes historical isStreaming=true to false and clears typing state
        _ = startStreamingMessage(label: "chunk 6")
        await chatStore.loadMessages(for: issueThread.id, force: true)
        assertAllFinalized("REST loadMessages refresh")
        XCTAssertEqual(chatStore.messages(for: issueThread.id).count, 1)
    }

    @MainActor
    func testBlockedReplyAndResumeSubmitsCommentAndTransitionsToInProgressEvenWithCancelWord() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-blk")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "blk-token")

        actor RequestLog {
            var entries: [(String, String, String)] = []
            func append(_ method: String, _ path: String, _ body: String) {
                entries.append((method, path, body))
            }
            func snapshot() -> [(String, String, String)] { entries }
        }
        let log = RequestLog()

        let transport = MockHTTPTransport { request in
            let url = request.url!
            let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            await log.append(request.httpMethod ?? "GET", url.path, body)
            if url.path == "/api/issue-statuses" {
                return (
                    Data(#"[{"id":"st-prog","key":"in_progress","name":"In Progress","category":"started"},{"id":"st-can","key":"cancelled","name":"Cancelled","category":"canceled"}]"#.utf8),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        let apiClient = MulticaAPIClient(authManager: auth, transport: transport)
        let blocker = ChatMessageItem.blockerQuestion(
            issueId: "iss-blk-1",
            prompt: "请提供 Review 修改建议",
            options: ["直接继续执行 (In Progress)", "取消任务"],
            selectedOption: nil
        )
        let thread = ChatThread(
            id: "issue:iss-blk-1",
            title: "Blocked Issue",
            isGroup: false,
            kind: .issue,
            participants: [MockMulticaService.sampleAgents[0]],
            activeIssueId: "iss-blk-1",
            issueIdentifier: "MUL-77"
        )

        let chatStore = ChatStore(
            service: apiClient,
            mode: .live,
            initialThreads: [thread],
            initialMessagesByThread: [thread.id: [blocker]]
        )

        let feedback = "不要取消现有缓存逻辑，补充超时的单元测试后继续执行"
        let succeeded = await chatStore.replyAndResumeBlocker(feedback, messageId: blocker.id, in: thread.id)
        XCTAssertTrue(succeeded)

        if case .blockerQuestion(_, _, _, let selected) = chatStore.messages(for: thread.id).first?.content {
            XCTAssertEqual(selected, feedback)
        } else {
            XCTFail("Expected updated blockerQuestion with user reply")
        }

        let entries = await log.snapshot()
        XCTAssertTrue(entries.contains { $0.0 == "POST" && $0.1 == "/api/issues/iss-blk-1/comments" && $0.2.contains(feedback) })
        XCTAssertTrue(entries.contains { $0.0 == "PUT" && $0.1 == "/api/issues/iss-blk-1" && $0.2.contains("in_progress") })
        XCTAssertFalse(entries.contains { $0.0 == "PUT" && $0.1 == "/api/issues/iss-blk-1" && $0.2.contains("cancelled") })
    }

    @MainActor
    func testLoadingFlagsTrackInitialLoadWorkspaceSwitchAndThreadMessageRefresh() async throws {
        actor Gate {
            private var continuations: [CheckedContinuation<Void, Never>] = []
            func wait() async {
                await withCheckedContinuation { continuations.append($0) }
            }
            func releaseAll() {
                let pending = continuations
                continuations.removeAll()
                pending.forEach { $0.resume() }
            }
        }

        let threadsGate = Gate()
        let messagesGate = Gate()

        struct GatedService: MulticaServiceProtocol {
            let threadsGate: Gate
            let messagesGate: Gate
            let thread: ChatThread
            let message: ChatMessageItem

            func fetchAgents() async throws -> [AgentContact] { [] }
            func fetchRuntimes() async throws -> [RuntimeNode] { [] }
            func fetchThreads() async throws -> [ChatThread] {
                await threadsGate.wait()
                return [thread]
            }
            func fetchMessages(for threadId: String) async throws -> [ChatMessageItem] {
                await messagesGate.wait()
                return [message]
            }
            func sendMessage(text: String, attachments: [URL], in threadId: String) async throws -> AsyncStream<ChatStreamUpdate> {
                AsyncStream { $0.finish() }
            }
            func submitReviewDecision(_ decision: ReviewDecision, for issueId: String, in threadId: String, comment: String?) async throws {}
            func answerBlocker(option: String, for issueId: String, in threadId: String) async throws {}
        }

        let thread = ChatThread(
            id: "chat:sess-gated",
            title: "Gated Agent",
            isGroup: false,
            participants: [MockMulticaService.sampleAgents[0]]
        )
        let msg = ChatMessageItem.agentText(senderName: "Gated Agent", markdown: "Loaded!", isStreaming: false)
        let service = GatedService(threadsGate: threadsGate, messagesGate: messagesGate, thread: thread, message: msg)
        let chatStore = ChatStore(service: service, mode: .live)

        // 1. Initial load transitions isLoadingThreads -> false before per-thread message fetch finishes
        let initialTask = Task {
            await chatStore.loadInitialData()
        }
        for _ in 0..<20 where !chatStore.isLoadingThreads {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(chatStore.isLoading)
        XCTAssertTrue(chatStore.isLoadingThreads)

        await threadsGate.releaseAll()
        for _ in 0..<40 where chatStore.isLoadingThreads || !chatStore.isLoadingMessages(for: thread.id) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertFalse(chatStore.isLoadingThreads)
        XCTAssertEqual(chatStore.threads.map(\.id), [thread.id])
        XCTAssertTrue(chatStore.isLoadingMessages(for: thread.id))

        await messagesGate.releaseAll()
        await initialTask.value
        XCTAssertFalse(chatStore.isLoading)
        XCTAssertFalse(chatStore.isLoadingThreads)
        XCTAssertFalse(chatStore.isLoadingMessages(for: thread.id))
        XCTAssertEqual(chatStore.messages(for: thread.id).count, 1)

        // 2. Per-thread refresh preserves cached messages while isLoadingMessages(for:) is true
        let refreshTask = Task {
            await chatStore.loadMessages(for: thread.id, force: true)
        }
        for _ in 0..<20 where !chatStore.isLoadingMessages(for: thread.id) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(chatStore.isLoadingMessages(for: thread.id))
        XCTAssertEqual(chatStore.messages(for: thread.id).count, 1, "Cached messages must stay visible while refreshing")

        await messagesGate.releaseAll()
        await refreshTask.value
        XCTAssertFalse(chatStore.isLoadingMessages(for: thread.id))

        // 3. Workspace switch flag clears stale data and resets cleanly
        chatStore.setSwitchingWorkspace(true, clearCachedData: true)
        XCTAssertTrue(chatStore.isSwitchingWorkspace)
        XCTAssertTrue(chatStore.isLoading)
        XCTAssertTrue(chatStore.threads.isEmpty)

        chatStore.setSwitchingWorkspace(false)
        XCTAssertFalse(chatStore.isSwitchingWorkspace)
        XCTAssertFalse(chatStore.isLoading)
    }
}
