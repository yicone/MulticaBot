import XCTest
@testable import MulticaCore

@MainActor
final class WorkspaceSwitchingAndRenderCacheTests: XCTestCase {

    // MARK: - Mock Mode Workspace Switching

    func testMockModeWorkspaceSwitchReloadsThreadsAgentsRuntimesAndUpdatesActiveProfile() async throws {
        let authManager = AuthManager.inMemory()
        let mockService = MockMulticaService(stepDelayNanoseconds: 0)
        let coordinator = MulticaSyncCoordinator(
            mode: .mock,
            authManager: authManager,
            mockService: mockService,
            modePreferenceStore: MulticaModePreferenceStore(
                suiteName: "test.ws.\(UUID().uuidString)"
            )
        )

        await coordinator.bootstrap()

        XCTAssertEqual(coordinator.mode, .mock)
        XCTAssertEqual(coordinator.availableWorkspaces.count, 2)
        XCTAssertEqual(coordinator.activeWorkspaceProfile?.workspaceId, MockMulticaService.sampleServerProfile.workspaceId)
        XCTAssertTrue(coordinator.chatStore.threads.contains(where: { $0.id == "thread-lead" }))
        XCTAssertFalse(coordinator.chatStore.threads.contains(where: { $0.id == "thread-infra-lead" }))
        XCTAssertTrue(coordinator.agentStore.agents.contains(where: { $0.name == "Lead Bot" }))
        XCTAssertEqual(coordinator.runtimeStore.runtimes.count, MockMulticaService.sampleRuntimes.count)

        // Switch to Self-hosted Lab (Demo)
        try await coordinator.switchProfile(MockMulticaService.sampleSelfHostedProfile, switchToLive: false)

        XCTAssertFalse(coordinator.chatStore.isSwitchingWorkspace)
        XCTAssertNil(coordinator.workspaceSwitchError)
        XCTAssertEqual(coordinator.activeWorkspaceProfile?.workspaceId, MockMulticaService.sampleSelfHostedProfile.workspaceId)
        XCTAssertTrue(coordinator.chatStore.threads.contains(where: { $0.id == "thread-infra-lead" }))
        XCTAssertFalse(coordinator.chatStore.threads.contains(where: { $0.id == "thread-lead" }))
        XCTAssertTrue(coordinator.agentStore.agents.contains(where: { $0.name == "Infra Lead" }))
        XCTAssertFalse(coordinator.agentStore.agents.contains(where: { $0.name == "Lead Bot" }))
        XCTAssertEqual(coordinator.runtimeStore.runtimes.count, MockMulticaService.selfHostedRuntimes.count)
        XCTAssertTrue(coordinator.chatStore.hasPendingReview(in: "issue:INFRA-209"))
        XCTAssertFalse(coordinator.chatStore.hasPendingReview(in: "thread-infra-lead"))

        // Switch back to Multica Cloud (Demo)
        try await coordinator.switchProfile(MockMulticaService.sampleServerProfile, switchToLive: false)

        XCTAssertEqual(coordinator.activeWorkspaceProfile?.workspaceId, MockMulticaService.sampleServerProfile.workspaceId)
        XCTAssertTrue(coordinator.chatStore.threads.contains(where: { $0.id == "thread-lead" }))
        XCTAssertFalse(coordinator.chatStore.threads.contains(where: { $0.id == "thread-infra-lead" }))
        XCTAssertTrue(coordinator.chatStore.hasPendingReview(in: "thread-lead"))
        XCTAssertTrue(coordinator.chatStore.hasOpenBlocker(in: "thread-codex"))
    }

    // MARK: - Live Mode Workspace Switching, Peer Token Reuse & Remote Discovery

    func testLiveWorkspaceSwitchUpdatesHeadersReusesPeerTokenReloadsStoresAndDiscoversWorkspaces() async throws {
        let baseURL = URL(string: "https://api.multica.example")!
        let profileA = ServerProfile(
            name: "Alpha Workspace",
            baseURL: baseURL,
            workspaceId: "ws-alpha",
            workspaceSlug: "alpha"
        )
        let profileB = ServerProfile(
            name: "Beta Workspace",
            baseURL: baseURL,
            workspaceId: "ws-beta",
            workspaceSlug: "beta"
        )

        let authManager = AuthManager.inMemory()
        // Store token ONLY on profileA; profileB has no direct token and must reuse peer token on same baseURL.
        _ = try await authManager.upsertProfile(profileA, token: "mul_shared_test_token")
        _ = try await authManager.upsertProfile(profileB, token: nil)
        _ = try await authManager.selectActiveProfile(id: profileA.id)

        final class RequestRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var headersByPath: [(path: String, slug: String?, id: String?, auth: String?)] = []

            func record(_ request: URLRequest) {
                lock.lock()
                defer { lock.unlock() }
                headersByPath.append((
                    path: request.url?.path ?? "",
                    slug: request.value(forHTTPHeaderField: "X-Workspace-Slug"),
                    id: request.value(forHTTPHeaderField: "X-Workspace-ID"),
                    auth: request.value(forHTTPHeaderField: "Authorization")
                ))
            }

            func snapshot() -> [(path: String, slug: String?, id: String?, auth: String?)] {
                lock.lock()
                defer { lock.unlock() }
                return headersByPath
            }
        }

        let recorder = RequestRecorder()
        let transport = MockHTTPTransport { request in
            recorder.record(request)
            let path = request.url?.path ?? ""
            let slug = request.value(forHTTPHeaderField: "X-Workspace-Slug")
            let wsId = request.value(forHTTPHeaderField: "X-Workspace-ID")
            let isBeta = slug == "beta" || wsId == "ws-beta"

            let json: String
            switch path {
            case "/api/me":
                json = #"{"id":"user-1","name":"Test User","email":"test@example.com"}"#
            case "/api/workspaces":
                json = """
                [
                  {"id":"ws-alpha","name":"Alpha Workspace","slug":"alpha"},
                  {"id":"ws-beta","name":"Beta Workspace","slug":"beta"},
                  {"id":"ws-gamma","name":"Gamma Workspace","slug":"gamma"}
                ]
                """
            case "/api/agents":
                json = isBeta
                    ? #"[{"id":"ag-beta","name":"Beta Agent","status":"idle","runtime_id":"rt-beta"}]"#
                    : #"[{"id":"ag-alpha","name":"Alpha Agent","status":"working","runtime_id":"rt-alpha"}]"#
            case "/api/runtimes":
                json = isBeta
                    ? #"[{"id":"rt-beta","name":"beta-node","status":"online"}]"#
                    : #"[{"id":"rt-alpha","name":"alpha-node","status":"online"}]"#
            case "/api/chat/sessions":
                json = isBeta
                    ? #"[{"id":"sess-beta-1","agent_id":"ag-beta","title":"Beta Direct Chat","updated_at":"2026-12-07T10:00:00Z"}]"#
                    : #"[{"id":"sess-alpha-1","agent_id":"ag-alpha","title":"Alpha Direct Chat","updated_at":"2026-12-07T10:00:00Z"}]"#
            case "/api/issues":
                json = #"{"issues":[]}"#
            default:
                json = #"[]"#
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (Data(json.utf8), response)
        }

        let apiClient = MulticaAPIClient(authManager: authManager, transport: transport)
        let coordinator = MulticaSyncCoordinator(
            mode: .live,
            authManager: authManager,
            apiClient: apiClient,
            modePreferenceStore: MulticaModePreferenceStore(
                suiteName: "test.live.ws.\(UUID().uuidString)"
            )
        )

        // Initial Live load for Alpha
        try await coordinator.switchProfile(profileA, switchToLive: true, reload: true, autoConnectStream: false)
        XCTAssertEqual(coordinator.activeWorkspaceProfile?.workspaceId, "ws-alpha")
        XCTAssertTrue(coordinator.chatStore.threads.contains(where: { $0.id == "chat:sess-alpha-1" }))
        XCTAssertTrue(coordinator.agentStore.agents.contains(where: { $0.id == "ag-alpha" }))
        XCTAssertTrue(coordinator.runtimeStore.runtimes.contains(where: { $0.id == "rt-alpha" }))

        // Switch to Beta (no explicit token passed, no token directly stored on profileB -> reuses peer token)
        try await coordinator.switchProfile(profileB, switchToLive: false, reload: true, autoConnectStream: false)

        XCTAssertNil(coordinator.workspaceSwitchError)
        XCTAssertFalse(coordinator.chatStore.isSwitchingWorkspace)
        XCTAssertEqual(coordinator.activeWorkspaceProfile?.workspaceId, "ws-beta")
        XCTAssertTrue(coordinator.chatStore.threads.contains(where: { $0.id == "chat:sess-beta-1" }))
        XCTAssertFalse(coordinator.chatStore.threads.contains(where: { $0.id == "chat:sess-alpha-1" }))
        XCTAssertTrue(coordinator.agentStore.agents.contains(where: { $0.id == "ag-beta" }))
        XCTAssertFalse(coordinator.agentStore.agents.contains(where: { $0.id == "ag-alpha" }))
        XCTAssertTrue(coordinator.runtimeStore.runtimes.contains(where: { $0.id == "rt-beta" }))
        XCTAssertFalse(coordinator.runtimeStore.runtimes.contains(where: { $0.id == "rt-alpha" }))

        // Verify X-Workspace-Slug and X-Workspace-ID headers actually switched to beta
        let betaRequests = recorder.snapshot().filter { $0.slug == "beta" && $0.id == "ws-beta" }
        XCTAssertFalse(betaRequests.isEmpty, "Live requests after workspace switch must carry Beta workspace headers")
        XCTAssertTrue(betaRequests.allSatisfy { $0.auth == "Bearer mul_shared_test_token" })

        // Verify remote workspace discovery adds Gamma without duplicating Alpha/Beta
        await coordinator.discoverRemoteWorkspaces()
        let discoveredIds = Set(coordinator.availableWorkspaces.map { $0.workspaceId })
        XCTAssertEqual(discoveredIds, ["ws-alpha", "ws-beta", "ws-gamma"])
        XCTAssertEqual(coordinator.availableWorkspaces.count, 3)
    }

    func testLiveWorkspaceSwitchWithoutTokenSetsErrorAndClearsSwitchingFlag() async throws {
        let authManager = AuthManager.inMemory()
        let profile = ServerProfile(
            name: "Unauthenticated Server",
            baseURL: URL(string: "https://unauth.multica.example")!,
            workspaceId: "ws-unauth",
            workspaceSlug: "unauth"
        )
        _ = try await authManager.upsertProfile(profile, token: nil)

        let coordinator = MulticaSyncCoordinator(
            mode: .live,
            authManager: authManager,
            modePreferenceStore: MulticaModePreferenceStore(
                suiteName: "test.unauth.ws.\(UUID().uuidString)"
            )
        )

        do {
            try await coordinator.switchProfile(profile, switchToLive: true, reload: true, autoConnectStream: false)
            XCTFail("Expected missingToken error")
        } catch {
            // Expected
        }

        XCTAssertFalse(coordinator.chatStore.isSwitchingWorkspace)
        XCTAssertNotNil(coordinator.workspaceSwitchError)
        coordinator.clearWorkspaceSwitchError()
        XCTAssertNil(coordinator.workspaceSwitchError)
    }

    // MARK: - MessageRenderCache & SummaryRevision Performance Invariants

    func testMessageRenderCacheSegmentsPlainPreviewAndClearAll() {
        let cache = MessageRenderCache.shared
        cache.clearAll()

        let markdown = """
        Analyzed `AuthMiddleware.swift` and updated **backoff** via [PR #42](https://example.com/pr/42).

        ```swift
        let delay = min(base * 2, cap)
        ```
        """
        let segments1 = cache.markdownSegments(for: markdown)
        let segments2 = cache.markdownSegments(for: markdown)
        XCTAssertEqual(segments1, segments2)
        XCTAssertEqual(segments1.count, 2)
        if case .prose(let prose) = segments1[0] {
            XCTAssertTrue(prose.contains("AuthMiddleware.swift"))
        } else {
            XCTFail("Expected prose first")
        }
        if case .code(let code) = segments1[1] {
            XCTAssertEqual(code, "let delay = min(base * 2, cap)")
        } else {
            XCTFail("Expected fenced code block second")
        }

        let preview = cache.plainPreviewText(for: "**Done** — check [diff](https://example.com/diff) in `Core.swift`\nNext line")
        XCTAssertEqual(preview, "Done — check diff in Core.swift Next line")
        XCTAssertFalse(preview.contains("**"))
        XCTAssertFalse(preview.contains("https://"))
        XCTAssertFalse(preview.contains("\n"))

        let mermaidPreview = cache.plainPreviewText(
            for: "部署路径如下\n```mermaid\ngraph TD\nA-->B\n```\n"
        )
        XCTAssertEqual(mermaidPreview, "部署路径如下")
        XCTAssertFalse(mermaidPreview.contains("graph"))
        XCTAssertEqual(cache.plainPreviewText(for: "```mermaid\ngraph TD\nA-->B\n```"), "图表")

        cache.clearAll()
        XCTAssertEqual(cache.markdownSegments(for: markdown), segments1)
    }

    func testSummaryRevisionDoesNotBumpOnPureStreamingTextContinuations() async {
        let service = MockMulticaService(stepDelayNanoseconds: 0)
        let chatStore = ChatStore(service: service)
        await chatStore.loadInitialData()

        let threadId = "thread-lead"
        let msgId = UUID()
        // Initial streaming chunk creates the message -> may bump revision once.
        chatStore.applySSEEvent(.agentTextDelta(
            threadId: threadId,
            messageId: msgId,
            senderAgentId: "agent-lead",
            senderName: "Lead Bot",
            delta: "Hello ",
            isStreaming: true
        ))
        let revisionDuringStream = chatStore.summaryRevision

        // Pure streaming text continuations must NOT bump summaryRevision (prevents per-token iOS rescanning).
        chatStore.applySSEEvent(.agentTextDelta(
            threadId: threadId,
            messageId: msgId,
            senderAgentId: "agent-lead",
            senderName: "Lead Bot",
            delta: "world ",
            isStreaming: true
        ))
        chatStore.applySSEEvent(.agentTextDelta(
            threadId: threadId,
            messageId: msgId,
            senderAgentId: "agent-lead",
            senderName: "Lead Bot",
            delta: "from streaming",
            isStreaming: true
        ))
        XCTAssertEqual(chatStore.summaryRevision, revisionDuringStream)

        // Finishing the message DOES bump summaryRevision.
        chatStore.applySSEEvent(.agentTextDelta(
            threadId: threadId,
            messageId: msgId,
            senderAgentId: "agent-lead",
            senderName: "Lead Bot",
            delta: "!",
            isStreaming: false
        ))
        XCTAssertGreaterThan(chatStore.summaryRevision, revisionDuringStream)
    }

    // MARK: - Server Quick Actions Attach Independently of Numbered Markdown

    func testServerQuickActionsAttachIndependentlyOfNumberedMarkdown() throws {
        let agent = AgentContact(
            id: "agent-mika",
            name: "Mika",
            role: "Lead",
            model: "grok-4.7",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles"
        )
        let threadId = "chat:sess-qa-priority"
        let thread = ChatThread(
            id: threadId,
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [agent],
            unreadCount: 0,
            lastActivityAt: Date(),
            isPinned: true
        )

        let msgId = MulticaIdentifierNormalizer.uuid(from: "msg-numbered-confirm")
        let numberedReply = ChatMessageItem.agentText(
            id: msgId,
            createdAt: Date(timeIntervalSince1970: 1_000),
            senderAgentId: agent.id,
            senderName: agent.name,
            markdown: """
            ### 建单前请你确认两点
            1. 骨架屏策略：倾向 A. 先只删路由级 loading.jsx 拿真 404？
            2. 建单状态：确认后是否需要我现在在项目里创建这张 issue？
            """,
            isStreaming: false,
            taskId: "task-qa-1"
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .live,
            initialThreads: [thread],
            initialMessagesByThread: [threadId: [numberedReply]]
        )

        // Numbered confirmation prose alone produces no follow-up card.
        XCTAssertNil(store.agentOptionPrompt(for: numberedReply, in: threadId))
        XCTAssertTrue(store.quickActions(forMessageId: numberedReply.id).isEmpty)

        // When async `chat:quick_actions` arrives after `chat:done`, only those server suggestions render.
        store.applySSEEvent(
            .quickActionsUpdated(
                threadId: threadId,
                messageId: msgId,
                taskId: "task-qa-1",
                actions: [
                    ChatQuickAction(label: "开启 Speed Insights", prompt: "请开启 Speed Insights", primary: true),
                    ChatQuickAction(label: "验收线上页面", prompt: "请验收线上页面"),
                    ChatQuickAction(label: "拆分后续任务", prompt: "请拆分后续任务"),
                ],
                failed: false
            )
        )

        let upgradedPrompt = try XCTUnwrap(store.agentOptionPrompt(for: numberedReply, in: threadId))
        XCTAssertEqual(upgradedPrompt.source, .serverQuickActions)
        XCTAssertEqual(upgradedPrompt.question, "建议下一步")
        XCTAssertEqual(
            upgradedPrompt.choices.map(\.label),
            ["开启 Speed Insights", "验收线上页面", "拆分后续任务"]
        )
        XCTAssertTrue(upgradedPrompt.choices[0].isRecommended)
    }

    // MARK: - Composer Caret Policy (Normal Typing / IME / Edit / Append)

    func testComposerCaretPolicyPreservesNormalTypingAndPositionsEndOnEditAndAppend() {
        // Normal typing keeps requestedToken == 0 -> never resets caret.
        XCTAssertFalse(
            ComposerCaretPolicy.shouldApplyProgrammaticCaretMove(
                requestedToken: 0,
                lastAppliedToken: 0,
                hasMarkedText: false
            )
        )

        // Explicit Edit / Append increments token -> applies exactly once, never while IME has marked text.
        XCTAssertFalse(
            ComposerCaretPolicy.shouldApplyProgrammaticCaretMove(
                requestedToken: 1,
                lastAppliedToken: 0,
                hasMarkedText: true
            )
        )
        XCTAssertTrue(
            ComposerCaretPolicy.shouldApplyProgrammaticCaretMove(
                requestedToken: 1,
                lastAppliedToken: 0,
                hasMarkedText: false
            )
        )
        // Re-evaluating with the same token during subsequent keystrokes must NOT move the caret again.
        XCTAssertFalse(
            ComposerCaretPolicy.shouldApplyProgrammaticCaretMove(
                requestedToken: 1,
                lastAppliedToken: 1,
                hasMarkedText: false
            )
        )

        // UTF-16 end location handles ASCII, CJK, emoji surrogate pairs, and multi-line Append cleanly.
        XCTAssertEqual(ComposerCaretPolicy.endCaretUTF16Location(for: "gujiaping"), 9)
        let store = ChatStore(service: MockMulticaService(stepDelayNanoseconds: 0))
        let threadId = "thread-caret"
        let choiceA = AgentOptionChoice(id: "c1", key: nil, label: "开启", detail: nil, replyText: "开启 Speed Insights ✨")
        let choiceB = AgentOptionChoice(id: "c2", key: nil, label: "验收", detail: nil, replyText: "验收线上页面")

        store.prefillComposerWithOptionChoice(choiceA, in: threadId)
        let editedDraft = store.composerDraft(for: threadId)
        XCTAssertEqual(editedDraft, "开启 Speed Insights ✨")
        XCTAssertEqual(ComposerCaretPolicy.endCaretUTF16Location(for: editedDraft), editedDraft.utf16.count)

        store.appendComposerWithOptionChoice(choiceB, in: threadId)
        let appendedDraft = store.composerDraft(for: threadId)
        XCTAssertEqual(appendedDraft, "开启 Speed Insights ✨\n验收线上页面")
        XCTAssertEqual(ComposerCaretPolicy.endCaretUTF16Location(for: appendedDraft), appendedDraft.utf16.count)
    }

    // MARK: - Post-Send Immediate Thinking Feedback

    func testPendingThinkingStateAppearsImmediatelyAfterSendAndYieldsSmoothlyToLiveRunAndStreamingText() async {
        let thread = ChatThread(
            id: "chat:sess-thinking",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [
                AgentContact(
                    id: "agent-mika",
                    name: "Mika",
                    role: "Lead",
                    model: "claude-sonnet",
                    runtimeId: "rt-1",
                    status: .idle,
                    avatarSymbol: "sparkles"
                )
            ]
        )
        let stubService = LiveDeferredReplyStubService(threads: [thread])
        let store = ChatStore(
            service: stubService,
            mode: .live,
            initialThreads: [thread],
            initialMessagesByThread: [thread.id: []]
        )

        XCTAssertNil(store.pendingThinkingState(for: thread.id))

        // 1. Send prompt in live mode (REST POST finishes before WebSocket streams anything)
        await store.sendPrompt("请核验 Speed Insights 并收口", in: thread.id)
        let thinkingAfterSend = store.pendingThinkingState(for: thread.id)
        XCTAssertNotNil(thinkingAfterSend, "Thinking feedback must appear immediately after send before first token")
        XCTAssertEqual(thinkingAfterSend?.label, "正在思考")

        // 2. Active liveRunStatus arrives via WebSocket -> thinking row smoothly hands off to LiveRunPillView
        let runMsg = ChatMessageItem.liveRunStatus(
            runId: "run-live-1",
            currentStep: "完成工具: run_command",
            elapsedSeconds: 2,
            logs: ["[exec] verifying"],
            isCompleted: false
        )
        store.applySSEEvent(.messageUpserted(threadId: thread.id, message: runMsg))
        XCTAssertNil(store.pendingThinkingState(for: thread.id))

        // Complete the run and send a second prompt
        let completedRun = ChatMessageItem.liveRunStatus(
            id: runMsg.id,
            runId: "run-live-1",
            currentStep: "完成工具: run_command",
            elapsedSeconds: 5,
            logs: ["[exec] done"],
            isCompleted: true
        )
        store.applySSEEvent(.messageUpserted(threadId: thread.id, message: completedRun))
        store.applySSEEvent(.chatTurnFinished(threadId: thread.id, taskId: "run-live-1"))

        await store.sendPrompt("继续处理下一个 PR", in: thread.id)
        XCTAssertNotNil(store.pendingThinkingState(for: thread.id))

        // 3. First non-empty streaming agentTextDelta arrives -> thinking row yields to streaming bubble
        let streamMsgId = UUID()
        store.applySSEEvent(
            .agentTextDelta(
                threadId: thread.id,
                messageId: streamMsgId,
                senderAgentId: "agent-mika",
                senderName: "Mika",
                delta: "好的，正在查看",
                isStreaming: true
            )
        )
        XCTAssertNil(store.pendingThinkingState(for: thread.id))

        // 4. Send a third prompt and finish turn with chat:done -> thinking row clears cleanly
        store.applySSEEvent(.chatTurnFinished(threadId: thread.id, taskId: nil))
        await store.sendPrompt("确认结束", in: thread.id)
        XCTAssertNotNil(store.pendingThinkingState(for: thread.id))
        store.applySSEEvent(.chatTurnFinished(threadId: thread.id, taskId: nil))
        XCTAssertNil(store.pendingThinkingState(for: thread.id))
    }

    // MARK: - Memory Convergence (Log Capping, Inactive Thread Trimming, Metadata Pruning)

    func testChatStoreCapsRunLogsAndTrimMemoryEvictsDiffsAndInactiveThreads() async {
        let activeThread = ChatThread(
            id: "chat:active",
            title: "Active",
            isGroup: false,
            kind: .directChat,
            participants: []
        )
        let inactiveThread = ChatThread(
            id: "chat:inactive",
            title: "Inactive",
            isGroup: false,
            kind: .directChat,
            participants: []
        )

        let inactiveMessages = (0..<80).map { idx in
            ChatMessageItem.agentText(
                senderAgentId: "agent-1",
                senderName: "Mika",
                markdown: "Message #\(idx)",
                isStreaming: false,
                quickActions: [ChatQuickAction(label: "Act \(idx)", prompt: "Prompt \(idx)")]
            )
        }
        let activeMessages = (0..<50).map { idx in
            ChatMessageItem.agentText(
                senderAgentId: "agent-1",
                senderName: "Mika",
                markdown: "Active #\(idx)",
                isStreaming: false
            )
        }

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [activeThread, inactiveThread],
            initialMessagesByThread: [
                activeThread.id: activeMessages,
                inactiveThread.id: inactiveMessages,
            ]
        )
        store.selectThread(activeThread.id)

        // 1. Streaming 300+ run log lines + an overlong line must stay bounded to maxRunLogLines / maxRunLogLineLength.
        let runMsgId = UUID()
        let overlongLine = String(repeating: "x", count: ChatStore.maxRunLogLineLength + 250)
        for i in 0..<(ChatStore.maxRunLogLines + 60) {
            let line = i == 0 ? overlongLine : "log-line-\(i)"
            store.applySSEEvent(
                .runStatusUpdated(
                    threadId: activeThread.id,
                    messageId: runMsgId,
                    senderAgentId: "agent-1",
                    senderName: "Mika",
                    runId: "run-mem-1",
                    currentStep: "running",
                    elapsedSeconds: i,
                    logLine: line,
                    isCompleted: false
                )
            )
        }
        let runItem = store.messages(for: activeThread.id).last(where: { $0.id == runMsgId })
        if case .liveRunStatus(_, _, _, let logs, _) = runItem?.content {
            XCTAssertEqual(logs.count, ChatStore.maxRunLogLines)
            XCTAssertEqual(logs.last, "log-line-\(ChatStore.maxRunLogLines + 59)")
        } else {
            XCTFail("Expected bounded liveRunStatus message")
        }
        XCTAssertLessThanOrEqual(
            ChatStore.boundedLogLine(overlongLine).count,
            ChatStore.maxRunLogLineLength + 1
        )

        // 2. Populate diff cache and orphaned quickActions metadata, then run aggressive trimMemory.
        await store.loadDiff(forIssueId: "ISS-42", in: activeThread.id)
        XCTAssertNotNil(store.diffStateByIssue["ISS-42"])

        let orphanedMessageId = inactiveMessages[0].id
        store.applySSEEvent(
            .quickActionsUpdated(
                threadId: inactiveThread.id,
                messageId: orphanedMessageId,
                taskId: nil,
                actions: [ChatQuickAction(label: "Old", prompt: "Old")],
                failed: false
            )
        )
        XCTAssertNotNil(store.quickActionsByMessageId[orphanedMessageId])

        store.trimMemory(keepingActiveThreadId: activeThread.id, aggressive: true)

        XCTAssertTrue(store.diffStateByIssue.isEmpty, "Cached review diffs should be evicted under memory pressure")
        XCTAssertEqual(
            store.messages(for: inactiveThread.id).count,
            ChatStore.maxInactiveThreadMessagesAggressive,
            "Inactive thread history should be trimmed to aggressive cap"
        )
        XCTAssertEqual(
            store.messages(for: activeThread.id).count,
            51,
            "Active thread messages should remain intact"
        )
        XCTAssertNil(
            store.quickActionsByMessageId[orphanedMessageId],
            "Orphaned quickActions metadata for trimmed messages should be pruned"
        )
    }
}

private final class LiveDeferredReplyStubService: MulticaServiceProtocol, @unchecked Sendable {
    let threads: [ChatThread]

    init(threads: [ChatThread]) {
        self.threads = threads
    }

    func fetchThreads() async throws -> [ChatThread] { threads }
    func fetchMessages(for threadId: String) async throws -> [ChatMessageItem] { [] }
    func fetchAgents() async throws -> [AgentContact] { threads.flatMap(\.participants) }
    func fetchRuntimes() async throws -> [RuntimeNode] { [] }
    func sendMessage(text: String, attachments: [URL], in threadId: String) async throws -> AsyncStream<ChatStreamUpdate> {
        // Mirrors MulticaAPIClient.sendMessage: REST POST succeeds and closes stream; reply arrives later via WS.
        AsyncStream { continuation in
            continuation.finish()
        }
    }
    func steerAgent(text: String, attachments: [URL], in threadId: String, runId: String?) async throws -> AsyncStream<ChatStreamUpdate> {
        AsyncStream { continuation in
            continuation.finish()
        }
    }
    func submitReviewDecision(_ decision: ReviewDecision, for issueId: String, in threadId: String, comment: String?) async throws {}
    func confirmReviewPassed(for issueId: String, in threadId: String, comment: String?) async throws {}
    func answerBlocker(option: String, for issueId: String, in threadId: String) async throws {}
    func replyAndResumeBlocker(reply: String, for issueId: String, in threadId: String) async throws {}
}
