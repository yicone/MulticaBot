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
    func testOneSwitchMockToLiveModeWithSSEAndProfileSwitching() async throws {
        let cloudProfile = ServerProfile.cloud(workspaceId: "ws-live")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(cloudProfile, token: "live-token")

        let httpTransport = MockHTTPTransport { request in
            let url = request.url!
            let json: String
            switch url.path {
            case "/api/v1/agents":
                json = """
                {
                  "agents": [
                    {
                      "id": "live-agent-1",
                      "name": "Live Agent",
                      "role": "claude",
                      "model": "claude-sonnet-4",
                      "runtime_id": "live-rt-1",
                      "status": "running"
                    }
                  ]
                }
                """
            case "/api/v1/runtimes":
                json = """
                {
                  "runtimes": [
                    {
                      "id": "live-rt-1",
                      "hostname": "prod-runner-01",
                      "os": "Ubuntu 24.04",
                      "status": "online",
                      "active_run_count": 1,
                      "max_concurrency": 6
                    }
                  ]
                }
                """
            case "/api/v1/threads":
                json = """
                {
                  "threads": [
                    {
                      "id": "live-thread-1",
                      "title": "Live Agent",
                      "is_group": false,
                      "participants": [
                        {
                          "id": "live-agent-1",
                          "name": "Live Agent",
                          "role": "claude",
                          "model": "claude-sonnet-4",
                          "runtime_id": "live-rt-1",
                          "status": "running"
                        }
                      ],
                      "active_issue_id": "ISS-LIVE-1"
                    }
                  ]
                }
                """
            case "/api/v1/threads/live-thread-1/messages":
                json = #"{"messages":[]}"#
            case "/api/v1/threads/live-thread-1/steer":
                json = #"{"thread_id":"live-thread-1","accepted":true}"#
            default:
                json = "{}"
            }
            return (
                Data(json.utf8),
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }

        let liveEventPayload =
            "id: live-evt-1\n"
            + "event: agent.text.delta\n"
            + #"data: {"thread_id":"live-thread-1","message_id":"live-msg-1","sender_agent_id":"live-agent-1","sender_name":"Live Agent","delta":"Streaming from live SSE!","is_streaming":false}"# + "\n\n"
            + "id: live-evt-2\n"
            + "event: runtime.status.updated\n"
            + #"data: {"runtime_id":"live-rt-1","status":"online","active_run_count":4,"max_concurrency":6}"# + "\n\n"

        let sseTransport = MockSSETransport(scripts: [
            .init(
                chunks: [
                    .connected(statusCode: 200, contentType: "text/event-stream", retryAfterSeconds: nil),
                    .bytes(Array(liveEventPayload.utf8)),
                ],
                holdOpenUntilCancelled: true
            ),
        ])

        let apiClient = MulticaAPIClient(authManager: auth, transport: httpTransport)
        let sseStream = SSEEventStream(
            apiClient: apiClient,
            transport: sseTransport,
            reconnectPolicy: SSEReconnectPolicy(initialDelay: 0.01, maxRetries: 1)
        )

        let coordinator = MulticaSyncCoordinator(
            mode: .mock,
            authManager: auth,
            apiClient: apiClient,
            mockService: MockMulticaService(stepDelayNanoseconds: 0),
            sseStream: sseStream
        )

        // Start in Mock mode.
        await coordinator.loadAll()
        XCTAssertEqual(coordinator.mode, .mock)
        XCTAssertEqual(coordinator.agentStore.agents.count, 4)
        XCTAssertEqual(coordinator.chatStore.threads.count, 3)

        // One-switch into Live mode -> reloads from live API + connects live SSE stream.
        await coordinator.switchMode(to: .live, reload: true, autoConnectStream: true)
        XCTAssertEqual(coordinator.mode, .live)
        XCTAssertEqual(coordinator.chatStore.mode, .live)
        XCTAssertEqual(coordinator.agentStore.mode, .live)
        XCTAssertEqual(coordinator.runtimeStore.mode, .live)
        XCTAssertEqual(coordinator.agentStore.agents.map(\.id), ["live-agent-1"])
        XCTAssertEqual(coordinator.chatStore.threads.map(\.id), ["live-thread-1"])

        // Wait briefly for the background SSE task to deliver both scripted events.
        for _ in 0..<40 {
            if coordinator.chatStore.messages(for: "live-thread-1").count == 1
                && coordinator.runtimeStore.runtimes.first?.activeRunCount == 4 {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertTrue(coordinator.connectionState.isConnected)
        XCTAssertEqual(coordinator.runtimeStore.runtimes.first?.activeRunCount, 4)
        if case .agentText(let md, let streaming) = coordinator.chatStore.messages(for: "live-thread-1").first?.content {
            XCTAssertEqual(md, "Streaming from live SSE!")
            XCTAssertFalse(streaming)
        } else {
            XCTFail("Expected live SSE agentText message")
        }

        // Sending prompt while live agent is .running hits /steer.
        await coordinator.chatStore.sendPrompt("Focus on unit tests", in: "live-thread-1")
        let rawLastReq = await httpTransport.lastRequest()
        let lastReq = try XCTUnwrap(rawLastReq)
        XCTAssertEqual(lastReq.url?.path, "/api/v1/threads/live-thread-1/steer")

        // Switch back to Mock mode -> stops SSE stream and restores deterministic mock data.
        await coordinator.switchMode(to: .mock, reload: true)
        XCTAssertEqual(coordinator.mode, .mock)
        XCTAssertEqual(coordinator.connectionState, .disconnected)
        XCTAssertEqual(coordinator.agentStore.agents.count, 4)
        XCTAssertEqual(coordinator.chatStore.threads.count, 3)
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
}
