import XCTest
@testable import MulticaCore

@MainActor
final class DesktopPerformancePassTests: XCTestCase {

    // MARK: - Session-scoped running

    func testSameAgentRunningInOneSessionDoesNotMarkTheOther() {
        let agent = AgentContact(
            id: "agent-shared",
            name: "Worker",
            role: "builder",
            model: "opus",
            runtimeId: "rt-lab",
            status: .running,
            avatarSymbol: "sparkles"
        )
        let atlas = ChatThread(
            id: "chat:atlas",
            title: "Atlas 项目推进",
            isGroup: false,
            participants: [agent]
        )
        let pigi = ChatThread(
            id: "chat:pigi",
            title: "Pigi 项目推进",
            isGroup: false,
            participants: [agent]
        )
        let running = ChatMessageItem.liveRunStatus(
            runId: "run-atlas",
            currentStep: "调用工具",
            elapsedSeconds: 12,
            logs: ["[tool] search"],
            isCompleted: false
        )
        let idle = ChatMessageItem.userPrompt(text: "待命")
        let store = ChatStore(
            initialThreads: [atlas, pigi],
            initialMessagesByThread: [
                atlas.id: [running],
                pigi.id: [idle]
            ]
        )

        XCTAssertTrue(store.isThreadRunning(atlas.id))
        XCTAssertFalse(store.isThreadRunning(pigi.id))
        XCTAssertTrue(SessionRunningScope.composerUsesInterjectMode(
            sessionIsRunning: store.isThreadRunning(atlas.id)
        ))
        XCTAssertFalse(SessionRunningScope.composerUsesInterjectMode(
            sessionIsRunning: store.isThreadRunning(pigi.id)
        ))
        XCTAssertEqual(
            SessionRunningScope.headerStatus(
                sessionIsRunning: false,
                hasPendingReview: false,
                isGroup: false,
                agentStatus: .running,
                agentIsUnresolved: false,
                isLoadingAgent: false
            ),
            .idle
        )
        XCTAssertEqual(
            SessionRunningScope.headerStatus(
                sessionIsRunning: true,
                hasPendingReview: false,
                isGroup: false,
                agentStatus: .running,
                agentIsUnresolved: false,
                isLoadingAgent: false
            ),
            .running
        )
        XCTAssertEqual(SessionRunningScope.rowStatus(sessionIsRunning: true, agentStatus: .idle), .running)
        XCTAssertEqual(SessionRunningScope.rowStatus(sessionIsRunning: false, agentStatus: .running), .idle)
        XCTAssertTrue(store.pinnedBadgeSnapshot(for: atlas).isRunning)
        XCTAssertFalse(store.pinnedBadgeSnapshot(for: pigi).isRunning)
    }

    // MARK: - Execution duration

    func testExecutionDurationFromTimestampsAndMissingFallback() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let ninety = ExecutionDuration.seconds(
            reported: 0,
            startedAt: start,
            createdAt: nil,
            finishedAt: start.addingTimeInterval(90),
            now: start.addingTimeInterval(10_000),
            isCompleted: true
        )
        XCTAssertEqual(ninety, 90)
        XCTAssertEqual(ExecutionDuration.format(seconds: ninety), "1m 30s")

        let subSecond = ExecutionDuration.interval(
            reported: nil,
            startedAt: start,
            createdAt: nil,
            finishedAt: start.addingTimeInterval(0.4),
            now: start.addingTimeInterval(5),
            isCompleted: true
        )
        XCTAssertEqual(subSecond ?? 0, 0.4, accuracy: 0.01)
        XCTAssertEqual(ExecutionDuration.format(interval: 0.4), "0.4s")
        XCTAssertEqual(
            ExecutionDuration.seconds(
                reported: nil,
                startedAt: start,
                createdAt: nil,
                finishedAt: start.addingTimeInterval(0.4),
                now: start.addingTimeInterval(5),
                isCompleted: true
            ),
            1
        )

        XCTAssertEqual(
            ExecutionDuration.seconds(
                reported: nil,
                startedAt: nil,
                createdAt: nil,
                finishedAt: nil,
                now: start,
                isCompleted: true
            ),
            0
        )
        XCTAssertEqual(ExecutionDuration.format(seconds: 0), "0s")
        XCTAssertEqual(ExecutionDuration.format(seconds: 12), "12s")
    }

    func testWireTaskAndWebSocketUseFinishedAtInsteadOfZero() throws {
        let json = """
        {"id":"task-1","status":"completed","started_at":"2026-12-15T01:00:00Z","finished_at":"2026-12-15T01:01:30Z"}
        """.data(using: .utf8)!
        let task = try MulticaJSONCoding.makeDecoder().decode(WireAgentTaskDTO.self, from: json)
        XCTAssertEqual(task.elapsedSeconds, 90)

        let missing = """
        {"id":"task-2","status":"completed"}
        """.data(using: .utf8)!
        let empty = try MulticaJSONCoding.makeDecoder().decode(WireAgentTaskDTO.self, from: missing)
        XCTAssertEqual(empty.elapsedSeconds, 0)

        let events = MulticaWebSocketEventDecoder.decodeEvents(
            from: """
            {"type":"task:completed","payload":{"task_id":"task-90","session_id":"sess-1","started_at":"2026-12-15T01:00:00Z","finished_at":"2026-12-15T01:01:30Z"}}
            """
        )
        let elapsed = events.compactMap { event -> Int? in
            if case .runStatusUpdated(_, _, _, _, _, _, let seconds, _, let completed) = event, completed {
                return seconds
            }
            return nil
        }
        XCTAssertEqual(elapsed, [90])

        let zeroEvents = MulticaWebSocketEventDecoder.decodeEvents(
            from: #"{"type":"task:completed","payload":{"task_id":"task-0","session_id":"sess-1"}}"#
        )
        let zero = zeroEvents.compactMap { event -> Int? in
            if case .runStatusUpdated(_, _, _, _, _, _, let seconds, _, true) = event {
                return seconds
            }
            return nil
        }
        XCTAssertEqual(zero, [0])

        let toolEvents = MulticaWebSocketEventDecoder.decodeEvents(
            from: """
            {"type":"task:message","payload":{"task_id":"task-tool","session_id":"sess-1","type":"tool_use","tool":"bash","started_at":"2026-12-15T01:00:00Z"}}
            """
        )
        let toolElapsed = toolEvents.compactMap { event -> Int? in
            if case .runStatusUpdated(_, _, _, _, _, _, let seconds, _, false) = event {
                return seconds
            }
            return nil
        }
        XCTAssertEqual(toolElapsed.count, 1)
        XCTAssertGreaterThan(toolElapsed[0], 0)
    }

    // MARK: - Pinned running indicator

    func testPinnedRunningFlagSurvivesWorkspaceSwitchAndLegacyDecode() throws {
        let storage = InMemoryPinnedSessionStore()
        let store = PinnedSessionStore(storage: storage)
        let agent = AgentContact(
            id: "agent-shared",
            name: "Worker",
            role: "builder",
            model: "opus",
            runtimeId: "rt",
            status: .running,
            avatarSymbol: "sparkles"
        )
        let atlas = ChatThread(
            id: "chat:atlas",
            title: "Atlas 项目推进",
            isGroup: false,
            participants: [agent]
        )
        store.pin(PinnedSession.capture(
            thread: atlas,
            workspaceId: "ws-lab",
            workspaceLabel: "ACM Lab",
            agent: agent,
            badge: PinnedSessionBadgeSnapshot(unreadCount: 1, isRunning: true)
        ))
        store.pin(PinnedSession(
            sessionId: "chat:other",
            workspaceId: "ws-cloud",
            workspaceLabel: "Cloud",
            title: "Other",
            badge: PinnedSessionBadgeSnapshot(unreadCount: 3, isRunning: false)
        ))

        store.refreshCachedMetadata(
            threads: [atlas],
            workspaceId: "ws-lab",
            workspaceLabel: "ACM Lab",
            badgeForThread: { _ in
                PinnedSessionBadgeSnapshot(unreadCount: 0, isRunning: true)
            }
        )

        let labPin = try XCTUnwrap(store.sessions.first { $0.workspaceId == "ws-lab" })
        let cloudPin = try XCTUnwrap(store.sessions.first { $0.workspaceId == "ws-cloud" })
        XCTAssertTrue(labPin.badge?.isRunning == true)
        XCTAssertFalse(cloudPin.badge?.isRunning == true)

        let away = PinnedSessionBadgeResolver.resolve(
            pin: labPin,
            activeWorkspaceId: "ws-cloud",
            liveThread: nil,
            liveBadge: nil
        )
        XCTAssertTrue(away.isRunning)

        let data = try JSONEncoder().encode(store.sessions)
        let decoded = try JSONDecoder().decode([PinnedSession].self, from: data)
        XCTAssertEqual(decoded.first { $0.workspaceId == "ws-lab" }?.badge?.isRunning, true)

        let legacy = """
        {"unreadCount":2,"hasPendingReview":false,"hasOpenBlocker":true}
        """.data(using: .utf8)!
        let oldBadge = try JSONDecoder().decode(PinnedSessionBadgeSnapshot.self, from: legacy)
        XCTAssertFalse(oldBadge.isRunning)
        XCTAssertEqual(oldBadge.unreadCount, 2)
        XCTAssertTrue(oldBadge.hasOpenBlocker)
    }

    // MARK: - Activation gate, snapshot window

    func testActivationCooldownSkipsRecentSyncAndDebounceAllowsStaleSync() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(ActivationRefreshGate.shouldStartRefresh(
            lastSyncAt: now.addingTimeInterval(-3),
            lastArmedAt: nil,
            now: now,
            force: false
        ))
        XCTAssertTrue(ActivationRefreshGate.shouldStartRefresh(
            lastSyncAt: now.addingTimeInterval(-30),
            lastArmedAt: nil,
            now: now,
            force: false
        ))
        XCTAssertFalse(ActivationRefreshGate.shouldStartRefresh(
            lastSyncAt: now.addingTimeInterval(-30),
            lastArmedAt: now.addingTimeInterval(-1),
            now: now,
            force: false
        ))
        XCTAssertTrue(ActivationRefreshGate.shouldStartRefresh(
            lastSyncAt: now,
            lastArmedAt: now,
            now: now,
            force: true
        ))
        XCTAssertEqual(ActivationRefreshGate.debounce, .milliseconds(250))
        XCTAssertGreaterThanOrEqual(ActivationRefreshGate.minimumCooldown, 5)
        XCTAssertLessThanOrEqual(ActivationRefreshGate.minimumCooldown, 10)

        let profile = ServerProfile(
            id: UUID(),
            name: "Live",
            baseURL: URL(string: "https://example.multica.test")!,
            apiToken: "pat_test_placeholder",
            workspaceId: "ws-live",
            workspaceSlug: "live"
        )
        let auth = AuthManager.inMemory(profiles: [profile], activeProfileId: profile.id)
        let coordinator = MulticaSyncCoordinator(
            mode: .live,
            authManager: auth,
            apiClient: MulticaAPIClient(authManager: auth, transport: EmptyJSONHTTPTransport()),
            mockService: MockMulticaService(stepDelayNanoseconds: 0),
            sseStream: HoldingSSEStream()
        )
        await coordinator.bootstrap()
        let armedBefore = coordinator.activationRefreshScheduleCount
        coordinator.handleDesktopDidBecomeActive(now: Date())
        XCTAssertEqual(coordinator.activationRefreshScheduleCount, armedBefore)

        coordinator.lastSuccessfulSyncAt = Date().addingTimeInterval(-30)
        coordinator.handleDesktopDidBecomeActive(now: Date())
        XCTAssertEqual(coordinator.activationRefreshScheduleCount, armedBefore + 1)
        coordinator.handleDesktopDidBecomeActive(now: Date())
        XCTAssertEqual(coordinator.activationRefreshScheduleCount, armedBefore + 1)
        coordinator.stopEventStream()
    }

    func testDesktopMessageWindowAndOffMainSnapshotTrimStayBounded() async {
        let window = ConversationRenderBudget.makeDesktopWindow()
        let visible = window.visibleRange(of: 400)
        XCTAssertEqual(visible.upperBound, 400)
        XCTAssertGreaterThanOrEqual(visible.count, ConversationRenderBudget.initialCount)
        XCTAssertLessThanOrEqual(
            visible.count,
            ConversationRenderBudget.initialCount + ConversationRenderBudget.alignmentStride
        )
        XCTAssertLessThanOrEqual(visible.count, 32)

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var messages: [ChatMessageItem] = [
            ChatMessageItem.liveRunStatus(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                createdAt: start,
                runId: "run-old",
                currentStep: "仍在执行",
                elapsedSeconds: 4,
                logs: [],
                isCompleted: false
            )
        ]
        for index in 0..<40 {
            messages.append(
                ChatMessageItem.userPrompt(
                    id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 2))!,
                    createdAt: start.addingTimeInterval(TimeInterval(index + 1)),
                    text: "m\(index)"
                )
            )
        }
        let snapshot = WorkspaceDesktopSnapshot(
            workspaceId: "ws-lab",
            threads: [],
            messagesByThread: ["chat:atlas": messages],
            selectedThreadId: "chat:atlas",
            agents: [],
            runtimes: [],
            projects: [],
            settledPendingDecisionCount: 0,
            readWatermarks: [:],
            readsProtectedWhileLoading: []
        )
        let cache = WorkspaceSnapshotCache()
        cache.save(snapshot)
        let trimmed = await Task.detached {
            cache.snapshot(for: "ws-lab").map(WorkspaceSnapshotHydration.trimmedForFirstPaint)
        }.value
        let kept = trimmed?.messagesByThread["chat:atlas"] ?? []
        XCTAssertLessThanOrEqual(kept.count, ConversationRenderBudget.initialCount + 1)
        XCTAssertTrue(kept.contains { item in
            if case .liveRunStatus(let runId, _, _, _, false) = item.content {
                return runId == "run-old"
            }
            return false
        })
        XCTAssertEqual(kept.last?.id, messages.last?.id)
    }

    func testOutlineScrollThrottleDropsDuplicateFrames() {
        let now = Date()
        let node = UUID()
        XCTAssertFalse(OutlineScrollThrottle.shouldCommit(
            lastCommit: now,
            now: now.addingTimeInterval(0.02),
            candidate: node,
            current: nil
        ))
        XCTAssertTrue(OutlineScrollThrottle.shouldCommit(
            lastCommit: now,
            now: now.addingTimeInterval(0.13),
            candidate: node,
            current: nil
        ))
        XCTAssertFalse(OutlineScrollThrottle.shouldCommit(
            lastCommit: now,
            now: now.addingTimeInterval(0.5),
            candidate: node,
            current: node
        ))
    }
}

private actor EmptyJSONHTTPTransport: HTTPTransporting {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://example.multica.test")!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let body = url.path.contains("issues") ? #"{"issues":[]}"# : "[]"
        return (Data(body.utf8), response)
    }
}

private struct HoldingSSEStream: SSEEventStreaming {
    func events(for profile: ServerProfile) -> AsyncThrowingStream<MulticaSSEEvent, Error> {
        events(for: profile, threadId: nil)
    }

    func events(for profile: ServerProfile, threadId: String?) -> AsyncThrowingStream<MulticaSSEEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.connected)
        }
    }
}
