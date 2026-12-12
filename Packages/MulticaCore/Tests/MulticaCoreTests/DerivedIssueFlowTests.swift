import Foundation
import XCTest
@testable import MulticaCore

final class DerivedIssueFlowTests: XCTestCase {
    // MARK: - 1. Lightweight Agent Option Prompt Extraction, Clean Labels & Anti-Noise Guards

    func testOptionPromptExtractorRecognizesLetteredNumberedAndBinaryPromptsAndCleansDuplicateKeys() throws {
        // 1. Real Mika screenshot format: `请选一个：` + long comma-separated options.
        let mikaScreenshotMsg = ChatMessageItem.agentText(
            senderAgentId: "agent-mika",
            senderName: "Mika",
            markdown: """
            AA-38 和 AA-16 都已进入审查。

            请选一个：

            A. 两单都确认通过并标完成，AA-38 只本地提交，不 push、不部署，AA-16 只记决断完成交付。
            B. 只把 AA-38 标完成（同样不 push、不部署），AA-16 留在审查。
            """,
            isStreaming: false
        )
        let mikaPrompt = try XCTUnwrap(AgentOptionPromptExtractor.extract(from: mikaScreenshotMsg))
        XCTAssertEqual(mikaPrompt.question, "请选一个")
        XCTAssertEqual(mikaPrompt.choices.count, 2)
        XCTAssertEqual(mikaPrompt.choices[0].key, "A")
        XCTAssertEqual(mikaPrompt.choices[0].label, "两单都确认通过并标完成")
        XCTAssertEqual(mikaPrompt.choices[0].replyText, "选择 A：两单都确认通过并标完成")
        XCTAssertEqual(mikaPrompt.choices[1].key, "B")
        XCTAssertEqual(mikaPrompt.choices[1].label, "只把 AA-38 标完成")

        // 2. Duplicate letter prefix inside option body (e.g. `A. A. ...`) is stripped cleanly.
        let duplicateKeyMsg = ChatMessageItem.agentText(
            markdown: """
            AA-33 及可并行单如何开工？
            - **A.** A. 三单并行开工（推荐） — 同时启动 AA-33、AA-38、AA-16
            - **B.** B、先做 AA-33 — 完成后再串行推进其余两单
            """,
            isStreaming: false
        )
        let dupPrompt = try XCTUnwrap(AgentOptionPromptExtractor.extract(from: duplicateKeyMsg))
        XCTAssertEqual(dupPrompt.question, "AA-33 及可并行单如何开工？")
        XCTAssertEqual(dupPrompt.choices[0].key, "A")
        XCTAssertEqual(dupPrompt.choices[0].label, "三单并行开工")
        XCTAssertFalse(dupPrompt.choices[0].label.hasPrefix("A"))
        XCTAssertTrue(dupPrompt.choices[0].isRecommended)
        XCTAssertEqual(dupPrompt.choices[1].key, "B")
        XCTAssertEqual(dupPrompt.choices[1].label, "先做 AA-33")
        XCTAssertFalse(dupPrompt.choices[1].label.hasPrefix("B"))

        // 3. Numbered options paired with an explicit decision question.
        let numberedDecisionMsg = ChatMessageItem.agentText(
            markdown: """
            这两个迁移方案你倾向哪种？
            1. 增量兼容方案（推荐）
            2. 一次性重写表结构
            """,
            isStreaming: false
        )
        let numberedPrompt = try XCTUnwrap(AgentOptionPromptExtractor.extract(from: numberedDecisionMsg))
        XCTAssertEqual(numberedPrompt.choices.count, 2)
        XCTAssertEqual(numberedPrompt.choices[0].key, "1")
        XCTAssertTrue(numberedPrompt.choices[0].isRecommended)

        // 4. Explicit binary confirmation question at the tail.
        let binaryConfirmMsg = ChatMessageItem.agentText(
            markdown: "我已经整理好任务拆解与指派人选。\n是否确认按此方案建单并开工？",
            isStreaming: false
        )
        let binaryPrompt = try XCTUnwrap(AgentOptionPromptExtractor.extract(from: binaryConfirmMsg))
        XCTAssertEqual(binaryPrompt.choices.count, 2)
        XCTAssertEqual(binaryPrompt.choices[0].label, "确认建单并开工")
        XCTAssertTrue(binaryPrompt.choices[0].isRecommended)

        // 5. Ordinary numbered summary, code blocks, and streaming messages MUST NOT trigger.
        let summaryMsg = ChatMessageItem.agentText(
            markdown: """
            我已完成以下 3 项改动：
            1. 优化了侧边栏布局
            2. 修复了取消请求的错误横幅
            3. 运行了 macOS 和 iOS 双端构建
            """,
            isStreaming: false
        )
        XCTAssertNil(AgentOptionPromptExtractor.extract(from: summaryMsg))

        let codeBlockMsg = ChatMessageItem.agentText(
            markdown: """
            示例输出如下？
            ```
            A. foo
            B. bar
            ```
            """,
            isStreaming: false
        )
        XCTAssertNil(AgentOptionPromptExtractor.extract(from: codeBlockMsg))

        let streamingMsg = ChatMessageItem.agentText(
            markdown: "如何开工？\nA. 并行\nB. 串行",
            isStreaming: true
        )
        XCTAssertNil(AgentOptionPromptExtractor.extract(from: streamingMsg))
    }

    // MARK: - 2. Single Bottom Option Surface: Hides QuickActionsBar When Option Prompt Is Active

    @MainActor
    func testActiveOptionPromptSuppressesCompetingQuickActionsBarAndSendsChoiceOnClick() async throws {
        let mika = AgentContact(
            id: "agent-mika",
            name: "Mika",
            role: "claude",
            model: "claude-opus-4-6",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles",
            systemKey: "mika"
        )
        let leadHub = ChatThread(
            id: "chat:mika-hub",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            isPinned: true
        )
        let workerChat = ChatThread(
            id: "chat:codex-1",
            title: "Codex Worker",
            isGroup: false,
            kind: .directChat,
            participants: [],
            isPinned: false
        )
        let issueThread = ChatThread(
            id: "issue:iss-33",
            title: "AA-33",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-33",
            issueIdentifier: "AA-33"
        )

        let olderPromptMsg = ChatMessageItem.agentText(
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: "先选哪个方向？\nA. 方向一\nB. 方向二",
            isStreaming: false
        )
        let manualFollowUp = ChatMessageItem.userPrompt(text: "先做方向一吧")
        let latestPromptMsg = ChatMessageItem.agentText(
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: "请选一个：\nA. 两单都确认通过并标完成，不 push\nB. 只把 AA-38 标完成",
            isStreaming: false
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadHub, workerChat, issueThread],
            initialMessagesByThread: [
                leadHub.id: [olderPromptMsg, manualFollowUp, latestPromptMsg],
                workerChat.id: [latestPromptMsg],
                issueThread.id: [latestPromptMsg],
            ]
        )

        // Simulate server-pushed quick_actions arriving alongside Mika's A/B reply.
        store.applySSEEvent(
            .quickActionsUpdated(
                threadId: leadHub.id,
                messageId: latestPromptMsg.id,
                taskId: nil,
                actions: [
                    ChatQuickAction(label: "选A全部通过", prompt: "选A"),
                    ChatQuickAction(label: "选B暂缓AA-16", prompt: "选B"),
                    ChatQuickAction(label: "核对两单状态", prompt: "核对"),
                ],
                failed: false
            )
        )

        // Because the latest Agent message renders an active AgentOptionPromptCard,
        // `hasActiveAgentOptionPrompt` is `true` so `QuickActionsBar` hides to avoid two competing rows.
        XCTAssertTrue(store.hasActiveAgentOptionPrompt(in: leadHub.id))
        XCTAssertFalse(store.quickActions(for: leadHub.id).isEmpty)

        // Historical prompt retains its option chips so users can revisit/edit alternate branches;
        // Issue threads never show option prompts.
        XCTAssertNotNil(store.agentOptionPrompt(for: olderPromptMsg, in: leadHub.id))
        let activePrompt = try XCTUnwrap(store.agentOptionPrompt(for: latestPromptMsg, in: leadHub.id))
        XCTAssertEqual(activePrompt.source, .serverQuickActions)
        XCTAssertNotNil(store.agentOptionPrompt(for: latestPromptMsg, in: workerChat.id))
        XCTAssertNil(store.agentOptionPrompt(for: latestPromptMsg, in: issueThread.id))

        let choiceA = try XCTUnwrap(activePrompt.choices.first)
        XCTAssertEqual(choiceA.label, "选A全部通过")
        await store.selectAgentOptionChoice(choiceA, for: activePrompt, in: leadHub.id)

        // After clicking, the choice is sent to the Agent, receipt stays visible, and quickActions clear.
        XCTAssertEqual(store.selectedOptionChoice(for: latestPromptMsg.id), choiceA)
        XCTAssertFalse(store.hasActiveAgentOptionPrompt(in: leadHub.id))
        XCTAssertTrue(store.quickActions(for: leadHub.id).isEmpty)
        XCTAssertTrue(
            store.messages(for: leadHub.id).contains { item in
                if case .userPrompt(let text, _) = item.content {
                    return text == "选A"
                }
                return false
            }
        )
    }

    // MARK: - 3. Extract Issue IDs ONLY From Agent Replies (Never User Prompts) & Persist

    @MainActor
    func testIssueReferencesExtractOnlyFromAgentRepliesNeverFromUserPrompts() {
        let suiteName = "multica.tests.derived.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let linkStore = UserDefaultsDerivedIssueLinkStore(suiteName: suiteName)

        let userPrompt = ChatMessageItem.userPrompt(text: "你好，AA-38 和 AA-16 都已进入审查，下一步怎么处理？")
        let agentReply = ChatMessageItem.agentText(
            senderAgentId: "agent-mika",
            senderName: "Mika",
            markdown: "已开工并追踪 AA-33，忽略 UTF-8、HTTP-2 与不存在的 ZZ-999。"
        )
        XCTAssertTrue(DerivedIssueReferenceExtractor.extractReferencedIssueIdentifiers(from: userPrompt).isEmpty)
        XCTAssertEqual(DerivedIssueReferenceExtractor.extractReferencedIssueIdentifiers(from: agentReply), ["AA-33", "ZZ-999"])

        let mika = AgentContact(
            id: "agent-mika",
            name: "Mika",
            role: "claude",
            model: "claude-opus-4-6",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles",
            systemKey: "mika"
        )
        let leadHub = ChatThread(
            id: "chat:mika-hub",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            isPinned: true
        )
        let issue38 = ChatThread(
            id: "issue:iss-38",
            title: "运行时告警降噪",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-38",
            issueIdentifier: "AA-38"
        )
        let issue33 = ChatThread(
            id: "issue:iss-33",
            title: "重构队列调度",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-33",
            issueIdentifier: "AA-33"
        )

        // User mentions AA-38; Agent only mentions AA-33. Only AA-33 is bound!
        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadHub, issue38, issue33],
            initialMessagesByThread: [
                leadHub.id: [userPrompt, agentReply],
                issue38.id: [],
                issue33.id: [],
            ],
            derivedIssueLinkStore: linkStore
        )

        let links = store.linkedDerivedIssues(for: leadHub.id)
        XCTAssertEqual(links.map(\.issueId), ["iss-33"])
        XCTAssertEqual(links.compactMap(\.issueIdentifier), ["AA-33"])

        // Persisted associations survive app restart.
        let reloadedStore = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadHub, issue38, issue33],
            initialMessagesByThread: [leadHub.id: []],
            derivedIssueLinkStore: linkStore
        )
        XCTAssertEqual(reloadedStore.linkedDerivedIssues(for: leadHub.id).map(\.issueId), ["iss-33"])
    }

    // MARK: - 4. No Duplicate Cards With Watchtower, No Retroactive Back-Fill, Incremental Delivery Feed-Back

    @MainActor
    func testTimelineSuppressesPreExistingAndWatchtowerDuplicatedGatesWhileSurfacingNewDeliveries() async throws {
        let now = Date()
        let mika = AgentContact(
            id: "agent-mika",
            name: "Mika",
            role: "claude",
            model: "claude-opus-4-6",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles",
            systemKey: "mika"
        )
        let worker = AgentContact(
            id: "agent-worker",
            name: "Codex Worker",
            role: "codex",
            model: "gpt-5-codex",
            runtimeId: "rt-1",
            status: .waitingReview,
            avatarSymbol: "terminal"
        )
        let leadHub = ChatThread(
            id: "chat:mika-hub",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            isPinned: true
        )
        let issue38 = ChatThread(
            id: "issue:iss-38",
            title: "告警降噪",
            isGroup: false,
            kind: .issue,
            participants: [worker],
            activeIssueId: "iss-38",
            issueIdentifier: "AA-38"
        )
        let issue36 = ChatThread(
            id: "issue:iss-36",
            title: "实现离线队列回放",
            isGroup: false,
            kind: .issue,
            participants: [worker],
            activeIssueId: "iss-36",
            issueIdentifier: "AA-36"
        )

        // AA-38 ALREADY had a pending reviewGate 30 minutes ago (shown in top Watchtower).
        // Now (at `now`) the user asks about AA-38 and Mika replies mentioning AA-38 & AA-36.
        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadHub, issue38, issue36],
            initialMessagesByThread: [
                leadHub.id: [
                    .userPrompt(createdAt: now.addingTimeInterval(-5), text: "AA-38 状态如何？"),
                    .agentText(createdAt: now, senderAgentId: mika.id, senderName: mika.name, markdown: "AA-38 当前在审查中，同时已启动 AA-36。"),
                ],
                issue38.id: [
                    .reviewGate(
                        createdAt: now.addingTimeInterval(-1800),
                        issueId: "iss-38",
                        title: "AA-38: 告警降噪",
                        filesChanged: 2,
                        additions: 30,
                        deletions: 4,
                        summary: "等待审查",
                        status: .pending
                    )
                ],
                issue36.id: [
                    .agentText(createdAt: now, senderAgentId: worker.id, senderName: worker.name, markdown: "开始执行。")
                ],
            ]
        )

        // 1. AA-38's pre-existing `in_review` gate surfaces in the workspace 「待决策」 panel,
        //    and is NOT retroactively back-filled into the direct chat timeline before the binding timestamp!
        XCTAssertEqual(store.pendingDecisionCount, 1)
        XCTAssertTrue(store.derivedProgressCards(for: leadHub.id).isEmpty)
        XCTAssertTrue(store.storedDerivedProgressCards(for: leadHub.id).isEmpty)

        // 2. Now AA-36 newly enters `in_review` via WS -> both the workspace 「待决策」 panel
        //    and this Direct Chat's derived progress cards surface AA-36 (since the global watchtower
        //    is decoupled from ConversationView).
        let inReviewWS = """
        {"type":"issue:updated","payload":{"issue":{"id":"iss-36","identifier":"AA-36","title":"实现离线队列回放","status":"in_review","assignee_id":"agent-worker"}}}
        """
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: inReviewWS) {
            store.applySSEEvent(event)
        }
        XCTAssertEqual(store.pendingDecisionCount, 2)
        XCTAssertEqual(
            store.storedDerivedProgressCards(for: leadHub.id).filter { $0.issueId == "iss-36" && $0.milestone == .inReview }.count,
            1
        )
        XCTAssertEqual(
            store.derivedProgressCards(for: leadHub.id).filter { $0.issueId == "iss-36" && $0.milestone == .inReview }.count,
            1,
            "Because the workspace watchtower is decoupled from ConversationView, newly arrived derived milestones surface directly in the session timeline."
        )

        // 3. When AA-36 is confirmed passed via Watchtower action, pending count drops and resolved receipt syncs.
        let watchtowerItem = try XCTUnwrap(store.leadDispatchItems.first { $0.issueId == "iss-36" })
        let confirmAction = try XCTUnwrap(watchtowerItem.actions.first {
            if case .confirmReviewPassed = $0.kind { return true }
            return false
        })
        let outcome = await store.executeLeadDispatchAction(confirmAction, inLeadThreadId: leadHub.id)
        XCTAssertTrue(outcome.executed)
        XCTAssertEqual(store.pendingDecisionCount, 1)
        XCTAssertTrue(
            store.storedDerivedProgressCards(for: leadHub.id).first { $0.issueId == "iss-36" && $0.milestone == .inReview }?.isResolved == true
        )

        // 4. When AA-36 later transitions to `done` via WS, a deduplicated `.completed` delivery card
        //    surfaces cleanly in the timeline stream (not duplicated by Watchtower).
        let doneWS = """
        {"type":"issue:updated","payload":{"issue":{"id":"iss-36","identifier":"AA-36","title":"实现离线队列回放","status":"done","assignee_id":"agent-worker"}}}
        """
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: doneWS) {
            store.applySSEEvent(event)
        }
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: doneWS) {
            store.applySSEEvent(event)
        }
        let completed36 = store.derivedProgressCards(for: leadHub.id).filter {
            $0.issueId == "iss-36" && $0.milestone == .completed
        }
        XCTAssertEqual(completed36.count, 1)

        // 5. Hard invariant: Issue threads remain 100% unfiltered with zero derived feed-back cards.
        store.isLeadSessionDecisionsOnly = true
        XCTAssertTrue(store.derivedProgressCards(for: issue36.id).isEmpty)
        XCTAssertEqual(
            store.displayedMessages(for: issue36.id).count,
            store.messages(for: issue36.id).count
        )
    }

    // MARK: - 5. Stale Quick Actions Clear On New Agent Turn & Sidebar Row Badge Consistency

    @MainActor
    func testStaleQuickActionsClearWhenNewAgentReplyArrivesAndPlainConfirmQuestionHasNoInlineOptions() {
        let mika = AgentContact(
            id: "agent-mika",
            name: "Mika",
            role: "claude",
            model: "claude-opus-4-6",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles",
            systemKey: "mika"
        )
        let leadHub = ChatThread(
            id: "chat:mika-hub",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            isPinned: true
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadHub],
            initialMessagesByThread: [leadHub.id: []]
        )

        // Earlier turn received server-pushed speculative `chat:quick_actions`.
        store.applySSEEvent(
            .quickActionsUpdated(
                threadId: leadHub.id,
                messageId: nil,
                taskId: nil,
                actions: [
                    ChatQuickAction(label: "确认修改范围", prompt: "确认修改范围"),
                    ChatQuickAction(label: "要求复验结果", prompt: "要求复验结果"),
                    ChatQuickAction(label: "核对迁移冲突", prompt: "核对迁移冲突"),
                ],
                failed: false
            )
        )
        XCTAssertEqual(store.quickActions(for: leadHub.id).count, 3)

        // When Mika sends a new reply ending with a plain non-multi-choice confirmation question,
        // stale quick actions from the earlier turn are cleared and no inline option prompt is extracted.
        let reply = ChatMessageItem.agentText(
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: "这次只改了逻辑文件和对应测试。\n\n要不要再对 bd4165c 做一次只读的独立复验？",
            isStreaming: false
        )
        store.applySSEEvent(.messageUpserted(threadId: leadHub.id, message: reply))

        XCTAssertTrue(store.quickActions(for: leadHub.id).isEmpty)
        XCTAssertNil(AgentOptionPromptExtractor.extract(from: reply))
        XCTAssertFalse(store.hasActiveAgentOptionPrompt(in: leadHub.id))
    }

    func testSidebarRowBadgePolicyKeepsIssueAndSelectedThreadBadgesConsistent() {
        let issueAA16 = ChatThread(
            id: "issue:iss-16",
            title: "复核 P0/S0 级维护",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-16",
            issueIdentifier: "AA-16",
            unreadCount: 1
        )
        let directMika = ChatThread(
            id: "chat:mika-hub",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [],
            unreadCount: 1
        )

        // Issue row already showing a status pill (`待审查` / `失败` / `阻塞`) must NOT stack a redundant `1` circle.
        XCTAssertFalse(
            SidebarRowBadgePolicy.shouldShowUnreadBadge(
                for: issueAA16,
                isSelected: false,
                signalCategory: .reviewApproval
            )
        )
        XCTAssertFalse(
            SidebarRowBadgePolicy.shouldShowUnreadBadge(
                for: issueAA16,
                isSelected: false,
                signalCategory: .failure
            )
        )

        // Currently selected thread never displays an unread count badge.
        XCTAssertFalse(
            SidebarRowBadgePolicy.shouldShowUnreadBadge(
                for: directMika,
                isSelected: true,
                signalCategory: nil
            )
        )

        // Unselected direct chat with genuine unread messages still displays its unread badge.
        XCTAssertTrue(
            SidebarRowBadgePolicy.shouldShowUnreadBadge(
                for: directMika,
                isSelected: false,
                signalCategory: nil
            )
        )
    }

    // MARK: - 6. App Restart & REST History Reload Preserves Unclicked Last Option Prompt

    @MainActor
    func testUnclickedLastOptionPromptPersistsAcrossRestartAndRESTHistoryReload() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-restart", workspaceSlug: "eng")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_restart")

        // Realistic multi-line numbered & lettered replies persisted on server (including CRLF & sub-bullets).
        let agentReplyWithMultiLineNumberedOptions = """
        我梳理了 AA-38 和 AA-16 接下来的推进路线，先说明下背景：\r
        AA-38 已提交本地分支，不涉及 push 或部署。\r
        AA-16 仍在等待只读复核。\r
        \r
        1）只修 Turnstile 精确过滤（推荐）\r
           - 改动面最小，仅改前端过滤与单测\r
        2）两单一起收尾并归档\r
           - 需要先补完 AA-16 的复核记录\r
        \r
        回个数字就行。
        """

        let transport = MockHTTPTransport { request in
            let path = request.url?.path ?? ""
            let json: String
            switch path {
            case "/api/agents":
                json = #"[{"id":"agent-mika","name":"Mika","runtime_provider":"claude","status":"idle","system_key":"mika"}]"#
            case "/api/chat/sessions":
                json = #"[{"id":"sess-mika","title":"Mika","agent_id":"agent-mika","pinned":true,"updated_at":"2026-12-06T17:00:00Z"}]"#
            case "/api/issues":
                json = #"{"issues":[],"total":0}"#
            case "/api/chat/sessions/sess-mika/messages":
                let escaped = agentReplyWithMultiLineNumberedOptions
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                    .replacingOccurrences(of: "\r", with: "\\r")
                    .replacingOccurrences(of: "\n", with: "\\n")
                json = """
                [
                  {"id":"msg-u1","role":"user","content":"两单怎么推进？","created_at":"2026-12-06T16:59:00Z"},
                  {"id":"msg-a1","role":"assistant","agent_id":"agent-mika","content":"\(escaped)","created_at":"2026-12-06T17:00:00Z"}
                ]
                """
            case "/api/chat/sessions/sess-mika/pending-task":
                json = #"{"task":null}"#
            case "/api/app-requests":
                json = #"[]"#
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

        // Simulate a fresh app launch / restart: brand-new ChatStore reloads history strictly via REST API.
        let apiClient = MulticaAPIClient(authManager: auth, transport: transport)
        let restartedStore = ChatStore(service: apiClient, mode: .live)
        await restartedStore.loadInitialData()

        let threadId = ChatThread.directChatThreadId(sessionId: "sess-mika")
        let loadedMessages = restartedStore.messages(for: threadId)
        XCTAssertEqual(loadedMessages.count, 2)

        let lastAgentMsg = try XCTUnwrap(loadedMessages.last)
        let prompt = try XCTUnwrap(
            restartedStore.agentOptionPrompt(for: lastAgentMsg, in: threadId),
            "Unclicked option-bearing reply at the end of REST history must render AgentOptionPromptCard after restart."
        )
        XCTAssertEqual(prompt.choices.count, 2)
        XCTAssertEqual(prompt.choices[0].key, "1")
        XCTAssertEqual(prompt.choices[0].label, "只修 Turnstile 精确过滤")
        XCTAssertTrue(prompt.choices[0].isRecommended)
        XCTAssertEqual(prompt.choices[1].key, "2")
        XCTAssertEqual(prompt.choices[1].label, "两单一起收尾并归档")
        XCTAssertTrue(restartedStore.hasActiveAgentOptionPrompt(in: threadId))

        // Trailing non-conversational run status or empty artifact must NOT hide the last option card.
        restartedStore.applySSEEvent(
            .runStatusUpdated(
                threadId: threadId,
                messageId: UUID(),
                senderAgentId: "agent-mika",
                senderName: "Mika",
                runId: "run-done",
                currentStep: "执行完成",
                elapsedSeconds: 1,
                logLine: nil,
                isCompleted: true
            )
        )
        XCTAssertNotNil(restartedStore.agentOptionPrompt(for: lastAgentMsg, in: threadId))
        XCTAssertTrue(restartedStore.hasActiveAgentOptionPrompt(in: threadId))

        // Once a subsequent non-empty Agent reply arrives, the historical message still retains its
        // option card for preview/edit/revisit, while `hasActiveAgentOptionPrompt` becomes false.
        let followUpAgentMsg = ChatMessageItem.agentText(
            senderAgentId: "agent-mika",
            senderName: "Mika",
            markdown: "补充一条状态更新：AA-16 的复核记录已经补齐。",
            isStreaming: false
        )
        restartedStore.applySSEEvent(.messageUpserted(threadId: threadId, message: followUpAgentMsg))
        XCTAssertNotNil(restartedStore.agentOptionPrompt(for: lastAgentMsg, in: threadId))
        XCTAssertFalse(restartedStore.hasActiveAgentOptionPrompt(in: threadId))
    }

    func testExtractorHandlesMultiLineLetteredWrappedAndCircledOptionFormatsWithoutFalsePositives() throws {
        // 1. Multi-line 3-option lettered reply (A / B / C) with sub-bullets & zero-width space.
        let threeChoiceLettered = ChatMessageItem.agentText(
            markdown: """
            \u{200B}请选一条路线：
            （A）只修 Turnstile 过滤
            - 不改迁移脚本
            （B）两单一起收尾
            - 先补复核记录
            （C）先暂缓，稍后再定
            - 保持当前分支不变
            """,
            isStreaming: false
        )
        let letteredPrompt = try XCTUnwrap(AgentOptionPromptExtractor.extract(from: threeChoiceLettered))
        XCTAssertEqual(letteredPrompt.choices.map(\.key), ["A", "B", "C"])

        // 2. Circled numbers ① ② with explicit decision cue.
        let circledMsg = ChatMessageItem.agentText(
            markdown: """
            接下来怎么走？
            ① 保持本地提交不 push
            ② 直接推送并触发 CI
            """,
            isStreaming: false
        )
        let circledPrompt = try XCTUnwrap(AgentOptionPromptExtractor.extract(from: circledMsg))
        XCTAssertEqual(circledPrompt.choices.map(\.key), ["1", "2"])

        // 3. Ordinary numbered summary still MUST NOT trigger.
        let plainSummary = ChatMessageItem.agentText(
            markdown: """
            我已完成以下 3 项改动：
            1. 优化了侧边栏布局
            2. 修复了取消请求的错误横幅
            3. 运行了 macOS 和 iOS 双端构建
            """,
            isStreaming: false
        )
        XCTAssertNil(AgentOptionPromptExtractor.extract(from: plainSummary))
    }

    @MainActor
    func testServerQuickActionsFallbackPriorityCrossTurnSafetyAndRestartPersistence() async throws {
        let mika = AgentContact(
            id: "agent-mika",
            name: "Mika",
            role: "claude",
            model: "claude-opus-4-6",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles",
            systemKey: "mika"
        )
        let threadId = "chat:sess-qa-fallback"
        let thread = ChatThread(
            id: threadId,
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            isPinned: true
        )

        let explicitOptionsMsg = ChatMessageItem.agentText(
            id: MulticaIdentifierNormalizer.uuid(from: "msg-explicit-1"),
            createdAt: Date(timeIntervalSince1970: 100),
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: """
            请选一个方案：
            A. 先发灰度
            B. 直接全量
            """,
            isStreaming: false,
            quickActions: [
                ChatQuickAction(label: "服务端建议1", prompt: "执行服务端建议1", primary: true),
            ]
        )

        let plainReplyMsg = ChatMessageItem.agentText(
            id: MulticaIdentifierNormalizer.uuid(from: "msg-plain-2"),
            createdAt: Date(timeIntervalSince1970: 200),
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: "已完成后端接口检查，CI 全部通过。",
            isStreaming: false,
            taskId: "task-2",
            quickActions: [
                ChatQuickAction(label: "运行真机构建", prompt: "请执行真机构建验证", primary: true),
                ChatQuickAction(label: "查看变更摘要", prompt: "请总结这次改动"),
            ]
        )

        let noResponseMsg = ChatMessageItem.agentText(
            id: MulticaIdentifierNormalizer.uuid(from: "msg-noresp-3"),
            createdAt: Date(timeIntervalSince1970: 210),
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: "（无回复）",
            isStreaming: false,
            messageKind: .noResponse,
            quickActions: [ChatQuickAction(label: "不应展示", prompt: "不应展示")]
        )

        // 1. Server `quick_actions` MUST take priority over local regex extraction when non-empty.
        let priorityStore = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [thread],
            initialMessagesByThread: [threadId: [explicitOptionsMsg]]
        )
        let prioritizedPrompt = try XCTUnwrap(priorityStore.agentOptionPrompt(for: explicitOptionsMsg, in: threadId))
        XCTAssertEqual(prioritizedPrompt.source, .serverQuickActions)
        XCTAssertEqual(prioritizedPrompt.question, "建议下一步")
        XCTAssertEqual(prioritizedPrompt.choices.map(\.label), ["服务端建议1"])

        // 2. Restart + REST reload restores persisted `quick_actions` fallback on plain latest reply.
        final class RestartQuickActionsService: MulticaServiceProtocol, @unchecked Sendable {
            let scriptedThreads: [ChatThread]
            let scriptedMessages: [ChatMessageItem]

            init(threads: [ChatThread], messages: [ChatMessageItem]) {
                self.scriptedThreads = threads
                self.scriptedMessages = messages
            }

            func fetchAgents() async throws -> [AgentContact] { [] }
            func fetchRuntimes() async throws -> [RuntimeNode] { [] }
            func fetchThreads() async throws -> [ChatThread] { scriptedThreads }
            func fetchMessages(for threadId: String) async throws -> [ChatMessageItem] { scriptedMessages }
            func sendMessage(text: String, attachments: [URL], in threadId: String) async throws -> AsyncStream<ChatStreamUpdate> {
                AsyncStream { $0.finish() }
            }
            func submitReviewDecision(_ decision: ReviewDecision, for issueId: String, in threadId: String, comment: String?) async throws {}
            func confirmReviewPassed(for issueId: String, in threadId: String, comment: String?) async throws {}
            func answerBlocker(option: String, for issueId: String, in threadId: String) async throws {}
        }

        let restartService = RestartQuickActionsService(
            threads: [thread],
            messages: [explicitOptionsMsg, plainReplyMsg]
        )
        let restartedStore = ChatStore(service: restartService, mode: .live)
        await restartedStore.loadInitialData()

        // Both historical explicit-option replies and latest persisted quick_actions replies render chips.
        XCTAssertNotNil(restartedStore.agentOptionPrompt(for: explicitOptionsMsg, in: threadId))
        let fallbackPrompt = try XCTUnwrap(restartedStore.agentOptionPrompt(for: plainReplyMsg, in: threadId))
        XCTAssertEqual(fallbackPrompt.source, .serverQuickActions)
        XCTAssertEqual(fallbackPrompt.question, "建议下一步")
        XCTAssertEqual(fallbackPrompt.choices.map(\.label), ["运行真机构建", "查看变更摘要"])
        XCTAssertTrue(fallbackPrompt.choices[0].isRecommended)
        XCTAssertEqual(fallbackPrompt.choices[0].replyText, "请执行真机构建验证")
        XCTAssertTrue(restartedStore.hasActiveAgentOptionPrompt(in: threadId))

        // 3. `failed: true` quick_actions update must NOT wipe existing actions.
        restartedStore.applySSEEvent(
            .quickActionsUpdated(
                threadId: threadId,
                messageId: plainReplyMsg.id,
                taskId: "task-2",
                actions: [],
                failed: true
            )
        )
        XCTAssertEqual(restartedStore.quickActions(forMessageId: plainReplyMsg.id).count, 2)

        // 4. Late-arriving quick_actions for an OLDER message_id bind ONLY to that historical message,
        //    never leak onto the newer reply, and never cause `hasActiveAgentOptionPrompt` to misfire.
        let newerPlainMsg = ChatMessageItem.agentText(
            id: MulticaIdentifierNormalizer.uuid(from: "msg-newer-3"),
            createdAt: Date(timeIntervalSince1970: 300),
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: "收到，我来继续跟进。",
            isStreaming: false,
            taskId: "task-3"
        )
        restartedStore.applySSEEvent(.messageUpserted(threadId: threadId, message: newerPlainMsg))
        XCTAssertNotNil(restartedStore.agentOptionPrompt(for: plainReplyMsg, in: threadId))
        XCTAssertNil(restartedStore.agentOptionPrompt(for: newerPlainMsg, in: threadId))
        XCTAssertFalse(restartedStore.hasActiveAgentOptionPrompt(in: threadId))

        restartedStore.applySSEEvent(
            .quickActionsUpdated(
                threadId: threadId,
                messageId: plainReplyMsg.id,
                taskId: "task-2",
                actions: [ChatQuickAction(label: "历史建议", prompt: "执行历史建议", primary: true)],
                failed: false
            )
        )
        XCTAssertNil(
            restartedStore.agentOptionPrompt(for: newerPlainMsg, in: threadId),
            "Late quick_actions bound to an older message_id must never appear on the latest reply"
        )
        XCTAssertEqual(
            restartedStore.agentOptionPrompt(for: plainReplyMsg, in: threadId)?.choices.map(\.label),
            ["历史建议"]
        )
        XCTAssertFalse(
            restartedStore.hasActiveAgentOptionPrompt(in: threadId),
            "Historical message quick_actions must never flip hasActiveAgentOptionPrompt to true"
        )

        // 5. Clicking a fallback suggestion converges into a compact answered receipt.
        restartedStore.applySSEEvent(
            .quickActionsUpdated(
                threadId: threadId,
                messageId: newerPlainMsg.id,
                taskId: "task-3",
                actions: [ChatQuickAction(label: "补充日志", prompt: "请补充详细日志", primary: true)],
                failed: false
            )
        )
        let activeFallback = try XCTUnwrap(restartedStore.agentOptionPrompt(for: newerPlainMsg, in: threadId))
        await restartedStore.selectAgentOptionChoice(activeFallback.choices[0], for: activeFallback, in: threadId)
        XCTAssertEqual(restartedStore.selectedOptionChoice(for: newerPlainMsg.id)?.label, "补充日志")
        XCTAssertNotNil(restartedStore.agentOptionPrompt(for: newerPlainMsg, in: threadId))

        // 6. `no_response` messages never render fallback cards.
        let noRespStore = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [thread],
            initialMessagesByThread: [threadId: [noResponseMsg]]
        )
        XCTAssertNil(noRespStore.agentOptionPrompt(for: noResponseMsg, in: threadId))
    }

    @MainActor
    func testDirectChatWakeupsAnchoringDividerAndIssueIsolation() async throws {
        let mika = AgentContact(
            id: "agent-mika",
            name: "Mika",
            role: "claude",
            model: "claude-opus-4-6",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles",
            systemKey: "mika"
        )
        let chatThreadId = "chat:sess-wakeup-1"
        let issueThreadId = "issue:iss-wakeup-1"
        let chatThread = ChatThread(
            id: chatThreadId,
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            isPinned: true
        )
        let issueThread = ChatThread(
            id: issueThreadId,
            title: "Issue #1",
            isGroup: false,
            kind: .issue,
            participants: [mika],
            activeIssueId: "iss-wakeup-1"
        )

        let msgA = ChatMessageItem.agentText(
            id: MulticaIdentifierNormalizer.uuid(from: "msg-w-1"),
            createdAt: Date(timeIntervalSince1970: 100),
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: "我来盯住 CI，每 5 分钟检查一次。",
            isStreaming: false,
            taskId: "task-w-1",
            quickActions: [ChatQuickAction(label: "手动催一下", prompt: "现在查一下", primary: true)]
        )
        let msgB = ChatMessageItem.agentText(
            id: MulticaIdentifierNormalizer.uuid(from: "msg-w-2"),
            createdAt: Date(timeIntervalSince1970: 120),
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: "已设定打包完成后提醒。",
            isStreaming: false,
            taskId: "task-w-2"
        )

        actor WakeupMockService: MulticaServiceProtocol {
            var wakeups: [ChatWakeupItem]
            var cancelledIds: [String] = []
            var retriedIds: [String] = []
            let threadsList: [ChatThread]
            let messagesMap: [String: [ChatMessageItem]]

            init(threads: [ChatThread], messages: [String: [ChatMessageItem]], wakeups: [ChatWakeupItem]) {
                self.threadsList = threads
                self.messagesMap = messages
                self.wakeups = wakeups
            }

            func fetchAgents() async throws -> [AgentContact] { [] }
            func fetchRuntimes() async throws -> [RuntimeNode] { [] }
            func fetchThreads() async throws -> [ChatThread] { threadsList }
            func fetchMessages(for threadId: String) async throws -> [ChatMessageItem] { messagesMap[threadId] ?? [] }
            func sendMessage(text: String, attachments: [URL], in threadId: String) async throws -> AsyncStream<ChatStreamUpdate> {
                AsyncStream { $0.finish() }
            }
            func submitReviewDecision(_ decision: ReviewDecision, for issueId: String, in threadId: String, comment: String?) async throws {}
            func confirmReviewPassed(for issueId: String, in threadId: String, comment: String?) async throws {}
            func answerBlocker(option: String, for issueId: String, in threadId: String) async throws {}
            func fetchChatWakeups(for threadId: String) async throws -> [ChatWakeupItem] {
                guard !threadId.hasPrefix("issue:") else { return [] }
                return wakeups
            }
            func cancelChatWakeup(wakeupId: String, in threadId: String) async throws {
                cancelledIds.append(wakeupId)
                if let idx = wakeups.firstIndex(where: { $0.id == wakeupId }) {
                    wakeups[idx].status = .cancelled
                }
            }
            func retryChatWakeup(wakeupId: String, in threadId: String) async throws {
                retriedIds.append(wakeupId)
                if let idx = wakeups.firstIndex(where: { $0.id == wakeupId }) {
                    wakeups[idx].status = .active
                }
            }
        }

        let activeWakeupByMsg = ChatWakeupItem(
            id: "wk-1",
            chatSessionId: "sess-wakeup-1",
            agentId: mika.id,
            title: "CI 巡检",
            kind: .check,
            intervalSeconds: 300,
            status: .active,
            checkCount: 2,
            lastCheckNote: "iOS 构建进行中",
            sourceMessageId: "msg-w-1",
            createdAt: Date(timeIntervalSince1970: 101)
        )
        let failedWakeupByTask = ChatWakeupItem(
            id: "wk-2",
            chatSessionId: "sess-wakeup-1",
            agentId: mika.id,
            title: "发版提醒",
            kind: .at,
            status: .failed,
            lastError: "runtime offline",
            sourceMessageId: nil,
            sourceTaskId: "task-w-2",
            createdAt: Date(timeIntervalSince1970: 121)
        )
        let unanchoredActive = ChatWakeupItem(
            id: "wk-3",
            chatSessionId: "sess-wakeup-1",
            agentId: mika.id,
            title: "历史巡检",
            kind: .condition,
            status: .active,
            sourceMessageId: "msg-not-in-page",
            createdAt: Date(timeIntervalSince1970: 50)
        )

        let service = WakeupMockService(
            threads: [chatThread, issueThread],
            messages: [
                chatThreadId: [msgA, msgB],
                issueThreadId: [msgA],
            ],
            wakeups: [activeWakeupByMsg, failedWakeupByTask, unanchoredActive]
        )
        let store = ChatStore(service: service, mode: .live)
        await store.loadInitialData()
        await store.waitForBackgroundHydration()

        // 1. Anchoring via `sourceMessageId` and fallback `sourceTaskId`.
        XCTAssertEqual(store.wakeups(anchoredTo: msgA, in: chatThreadId).map(\.id), ["wk-1"])
        XCTAssertEqual(store.wakeups(anchoredTo: msgB, in: chatThreadId).map(\.id), ["wk-2"])
        XCTAssertEqual(store.unanchoredActiveWakeups(in: chatThreadId).map(\.id), ["wk-3"])
        XCTAssertEqual(store.wakeup(withId: "wk-1", in: chatThreadId)?.title, "CI 巡检")

        // 2. Issue thread stays strictly isolated (no wakeups, full unfiltered messages).
        XCTAssertTrue(store.wakeups(for: issueThreadId).isEmpty)
        XCTAssertTrue(store.unanchoredActiveWakeups(in: issueThreadId).isEmpty)
        XCTAssertEqual(store.messages(for: issueThreadId).count, 1)

        // 3. Cancel active wakeup & retry failed wakeup update state via service + targeted refresh.
        await store.cancelChatWakeup("wk-1", in: chatThreadId)
        XCTAssertEqual(store.wakeup(withId: "wk-1", in: chatThreadId)?.status, .cancelled)
        await store.retryChatWakeup("wk-2", in: chatThreadId)
        XCTAssertEqual(store.wakeup(withId: "wk-2", in: chatThreadId)?.status, .active)

        // 4. `.wakeupDivider` starts a new turn: historical `msgA` still retains its chips for
        //    preview/edit, while `hasActiveAgentOptionPrompt` stays `false` for the new turn.
        let divider = ChatMessageItem.wakeupDivider(
            id: MulticaIdentifierNormalizer.uuid(from: "msg-divider-1"),
            createdAt: Date(timeIntervalSince1970: 200),
            wakeupId: "wk-1"
        )
        store.applySSEEvent(.messageUpserted(threadId: chatThreadId, message: divider))
        XCTAssertNotNil(store.agentOptionPrompt(for: msgA, in: chatThreadId))
        XCTAssertFalse(store.hasActiveAgentOptionPrompt(in: chatThreadId))
        XCTAssertEqual(
            store.classifyMessage(divider, in: chatThreadId).matchedRule,
            "structured.wakeup_divider"
        )
    }

    @MainActor
    func testAllDirectChatSessionsShareEqualDerivedIssueTrackingAndPinnedFirstOrdering() {
        let now = Date()
        let mika = AgentContact(
            id: "agent-mika",
            name: "Mika",
            role: "claude",
            model: "claude-opus-4-6",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles",
            systemKey: "mika"
        )
        let codex = AgentContact(
            id: "agent-codex",
            name: "Codex Worker",
            role: "codex",
            model: "gpt-5-codex",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "terminal"
        )

        let unpinnedRecent = ChatThread(
            id: "chat:codex-1",
            title: "Codex Worker",
            isGroup: false,
            kind: .directChat,
            participants: [codex],
            lastActivityAt: now,
            isPinned: false
        )
        let pinnedOlder = ChatThread(
            id: "chat:mika-1",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            lastActivityAt: now.addingTimeInterval(-3600),
            isPinned: true
        )
        let issue70 = ChatThread(
            id: "issue:iss-70",
            title: "优化缓存淘汰",
            isGroup: false,
            kind: .issue,
            participants: [codex],
            activeIssueId: "iss-70",
            issueIdentifier: "AA-70",
            lastActivityAt: now.addingTimeInterval(-60)
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [unpinnedRecent, pinnedOlder, issue70],
            initialMessagesByThread: [
                unpinnedRecent.id: [
                    .agentText(senderAgentId: codex.id, senderName: codex.name, markdown: "已认领并开始推进 AA-70。")
                ],
                pinnedOlder.id: [],
                issue70.id: [],
            ]
        )

        // Pinned sessions sort first under unified 「Agent 会话」 regardless of older timestamp.
        XCTAssertEqual(store.threads.directChatThreads().map(\.id), [pinnedOlder.id, unpinnedRecent.id])

        // Non-pinned Direct Chat session tracks derived issues identically to a pinned session.
        XCTAssertEqual(store.linkedDerivedIssues(for: unpinnedRecent.id).map(\.issueId), ["iss-70"])
        let doneWS = """
        {"type":"issue:updated","payload":{"issue":{"id":"iss-70","identifier":"AA-70","title":"优化缓存淘汰","status":"done","assignee_id":"agent-codex"}}}
        """
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: doneWS) {
            store.applySSEEvent(event)
        }
        XCTAssertEqual(
            store.derivedProgressCards(for: unpinnedRecent.id).filter { $0.issueId == "iss-70" && $0.milestone == .completed }.count,
            1
        )
        // Issue thread itself never receives derived cards or message filtering.
        XCTAssertTrue(store.derivedProgressCards(for: issue70.id).isEmpty)
        XCTAssertFalse(store.canFilterMessages(in: issue70.id))
    }

    // MARK: - 9. Historical Follow-Up Chips, Edit Prefill & Single-Select Branch Revisit

    @MainActor
    func testHistoricalOptionCardsEditPrefillAndSingleSelectBranchRevisit() async throws {
        let mika = AgentContact(
            id: "agent-mika",
            name: "Mika",
            role: "claude",
            model: "claude-opus-4-6",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles",
            systemKey: "mika"
        )
        let threadId = "chat:sess-followup-preview"
        let thread = ChatThread(
            id: threadId,
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            isPinned: true
        )

        let fullBackupPrompt = "我已确认客户端密钥已经安全备份，再继续关闭 Google 的创建成功对话框。"
        let historicalQuickActionsMsg = ChatMessageItem.agentText(
            id: MulticaIdentifierNormalizer.uuid(from: "msg-hist-qa-1"),
            createdAt: Date(timeIntervalSince1970: 100),
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: "创建成功后务必先保存客户端密钥，关掉就再也看不到这个密钥了。",
            isStreaming: false,
            quickActions: [
                ChatQuickAction(label: "解锁 Bitwarden", prompt: "先帮我确认 Bitwarden 已解锁并新建条目。", primary: true),
                ChatQuickAction(label: "确认密钥已备份", prompt: fullBackupPrompt, primary: false),
                ChatQuickAction(label: "提供测试邮箱", prompt: "使用我的测试邮箱继续下一步配置。", primary: false),
            ]
        )
        let userReply = ChatMessageItem.userPrompt(
            id: MulticaIdentifierNormalizer.uuid(from: "msg-user-2"),
            createdAt: Date(timeIntervalSince1970: 120),
            text: "先等一下"
        )
        let latestPlainReply = ChatMessageItem.agentText(
            id: MulticaIdentifierNormalizer.uuid(from: "msg-plain-3"),
            createdAt: Date(timeIntervalSince1970: 140),
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: "好的，随时告诉我。",
            isStreaming: false
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [thread],
            initialMessagesByThread: [threadId: [historicalQuickActionsMsg, userReply, latestPlainReply]]
        )

        // 1. Historical message keeps its quick_actions prompt while `hasActiveAgentOptionPrompt` stays false.
        let historicalPrompt = try XCTUnwrap(store.agentOptionPrompt(for: historicalQuickActionsMsg, in: threadId))
        XCTAssertEqual(historicalPrompt.choices.count, 3)
        XCTAssertFalse(store.hasActiveAgentOptionPrompt(in: threadId))

        // 2. Preview / Edit text exposes the full untruncated prompt without duplicating `supplementaryDetail`.
        let backupChoice = historicalPrompt.choices[1]
        XCTAssertEqual(backupChoice.label, "确认密钥已备份")
        XCTAssertEqual(backupChoice.editablePromptText, fullBackupPrompt)
        XCTAssertNil(backupChoice.supplementaryDetail)

        // 3. `Edit` prefills the composer draft with full prompt and leaves selection state untouched.
        store.prefillComposerWithOptionChoice(backupChoice, in: threadId)
        XCTAssertEqual(store.composerDraft(for: threadId), fullBackupPrompt)
        XCTAssertNil(store.selectedOptionChoice(for: historicalQuickActionsMsg.id))

        // 4. Direct click (single-select) sends the choice and records the selected receipt.
        await store.selectAgentOptionChoice(backupChoice, for: historicalPrompt, in: threadId)
        XCTAssertEqual(store.selectedOptionChoice(for: historicalQuickActionsMsg.id), backupChoice)
        let sentCountAfterFirstClick = store.messages(for: threadId).filter {
            if case .userPrompt(let text, _) = $0.content { return text == fullBackupPrompt }
            return false
        }.count
        XCTAssertEqual(sentCountAfterFirstClick, 1)

        // 5. Accidental duplicate direct click on the exact same chip does not double-send...
        await store.selectAgentOptionChoice(backupChoice, for: historicalPrompt, in: threadId)
        let sentCountAfterDuplicateTap = store.messages(for: threadId).filter {
            if case .userPrompt(let text, _) = $0.content { return text == fullBackupPrompt }
            return false
        }.count
        XCTAssertEqual(sentCountAfterDuplicateTap, 1)

        // ...while explicit `Send ↑` (`allowResendSameChoice: true`) DOES resend when requested.
        await store.selectAgentOptionChoice(
            backupChoice,
            for: historicalPrompt,
            in: threadId,
            allowResendSameChoice: true
        )
        let sentCountAfterExplicitResend = store.messages(for: threadId).filter {
            if case .userPrompt(let text, _) = $0.content { return text == fullBackupPrompt }
            return false
        }.count
        XCTAssertEqual(sentCountAfterExplicitResend, 2)

        // 6. Revisiting an alternate branch on the same historical card updates the receipt & sends it,
        //    and `Edit` still works afterwards.
        let emailChoice = historicalPrompt.choices[2]
        await store.selectAgentOptionChoice(emailChoice, for: historicalPrompt, in: threadId)
        XCTAssertEqual(store.selectedOptionChoice(for: historicalQuickActionsMsg.id), emailChoice)
        XCTAssertTrue(
            store.messages(for: threadId).contains {
                if case .userPrompt(let text, _) = $0.content {
                    return text == emailChoice.editablePromptText
                }
                return false
            }
        )

        store.prefillComposerWithOptionChoice(historicalPrompt.choices[0], in: threadId)
        XCTAssertEqual(store.composerDraft(for: threadId), historicalPrompt.choices[0].editablePromptText)
        XCTAssertEqual(store.selectedOptionChoice(for: historicalQuickActionsMsg.id), emailChoice)
    }

    @MainActor
    func testAppendComposerWithOptionChoiceHandlesEmptyNonEmptyAndTrailingNewline() {
        let mika = AgentContact(
            id: "agent-mika",
            name: "Mika",
            role: "claude",
            model: "claude-opus-4-6",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles",
            systemKey: "mika"
        )
        let threadId = "chat:sess-followup-append"
        let thread = ChatThread(
            id: threadId,
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            isPinned: true
        )
        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [thread],
            initialMessagesByThread: [threadId: []]
        )

        let choice1 = AgentOptionChoice(
            id: "c-1",
            label: "解锁 Bitwarden",
            replyText: "先帮我确认 Bitwarden 已解锁并新建条目。"
        )
        let choice2 = AgentOptionChoice(
            id: "c-2",
            label: "确认密钥已备份",
            replyText: "我已确认客户端密钥已经安全备份，再继续关闭 Google 的创建成功对话框。"
        )
        let choice3 = AgentOptionChoice(
            id: "c-3",
            label: "提供测试邮箱",
            replyText: "使用我的测试邮箱继续下一步配置。"
        )

        // 1. Empty composer: inserts directly without leading newline.
        store.appendComposerWithOptionChoice(choice1, in: threadId)
        XCTAssertEqual(store.composerDraft(for: threadId), choice1.editablePromptText)

        // 2. Whitespace-only composer: also inserts directly without leading blank line.
        store.setComposerDraft("   \n  \t ", for: threadId)
        store.appendComposerWithOptionChoice(choice1, in: threadId)
        XCTAssertEqual(store.composerDraft(for: threadId), choice1.editablePromptText)

        // 3. Non-empty composer without trailing newline: automatically inserts a single `\n`.
        store.appendComposerWithOptionChoice(choice2, in: threadId)
        XCTAssertEqual(
            store.composerDraft(for: threadId),
            "\(choice1.editablePromptText)\n\(choice2.editablePromptText)"
        )

        // 4. Non-empty composer already ending with `\n`: does NOT duplicate `\n`.
        store.setComposerDraft("\(choice1.editablePromptText)\n", for: threadId)
        store.appendComposerWithOptionChoice(choice2, in: threadId)
        XCTAssertEqual(
            store.composerDraft(for: threadId),
            "\(choice1.editablePromptText)\n\(choice2.editablePromptText)"
        )

        // 5. Chained multi-line append builds a clean 3-line instruction.
        store.appendComposerWithOptionChoice(choice3, in: threadId)
        XCTAssertEqual(
            store.composerDraft(for: threadId),
            "\(choice1.editablePromptText)\n\(choice2.editablePromptText)\n\(choice3.editablePromptText)"
        )
    }
}
