import Foundation
import XCTest
@testable import MulticaCore

final class DerivedIssueFlowTests: XCTestCase {
    // MARK: - 1. Deterministic Draft Extraction & Manual Composer Trigger (No Silent Creation)

    @MainActor
    func testAgentSuggestionAndManualDraftExtractionNeverCallBackendBeforeConfirm() {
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
        let leadHub = ChatThread(
            id: "chat:mika-hub",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            isPinned: true
        )
        let issueThread = ChatThread(
            id: "issue:iss-10",
            title: "已有任务",
            isGroup: false,
            kind: .issue,
            participants: [codex],
            activeIssueId: "iss-10",
            issueIdentifier: "AA-10"
        )

        let suggestionMsg = ChatMessageItem.agentText(
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: """
            建议建单拆分这项优化：
            - **标题**：为 macOS 侧边栏补充键盘导航快捷键
            - **说明**：支持 ↑/↓ 切换会话并保留选中焦点，补充单测。
            - **指派**：Codex Worker
            """,
            isStreaming: false
        )
        let streamingMsg = ChatMessageItem.agentText(
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: "建议建单：标题：流式生成中…",
            isStreaming: true
        )
        let routineMsg = ChatMessageItem.agentText(
            senderAgentId: mika.id,
            senderName: mika.name,
            markdown: "好的，我已经记下你的偏好。",
            isStreaming: false
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadHub, issueThread],
            initialMessagesByThread: [
                leadHub.id: [routineMsg, streamingMsg, suggestionMsg],
                issueThread.id: [suggestionMsg],
            ]
        )

        // Structured suggestion in Lead hub extracts title, description, and recommended worker agent.
        let draft = store.suggestedIssueDraft(for: suggestionMsg, in: leadHub.id, availableAgents: [mika, codex])
        XCTAssertNotNil(draft)
        XCTAssertEqual(draft?.title, "为 macOS 侧边栏补充键盘导航快捷键")
        XCTAssertTrue(draft?.description.contains("支持 ↑/↓ 切换会话") == true)
        XCTAssertEqual(draft?.recommendedAgentId, codex.id)

        // Streaming messages, routine replies, and Issue threads never emit draft cards.
        XCTAssertNil(store.suggestedIssueDraft(for: streamingMsg, in: leadHub.id, availableAgents: [mika, codex]))
        XCTAssertNil(store.suggestedIssueDraft(for: routineMsg, in: leadHub.id, availableAgents: [mika, codex]))
        XCTAssertNil(store.suggestedIssueDraft(for: suggestionMsg, in: issueThread.id, availableAgents: [mika, codex]))

        // Dismissing hides the suggestion card cleanly.
        if let draft {
            store.dismissIssueDraft(draft)
            XCTAssertNil(store.suggestedIssueDraft(for: suggestionMsg, in: leadHub.id, availableAgents: [mika, codex]))
        }

        // Manual composer trigger opens an editable draft without creating any Issue yet.
        store.setComposerDraft("修复登录回调偶发超时，交给 Codex Worker 排查", for: leadHub.id)
        let manual = store.openManualIssueDraft(in: leadHub.id, availableAgents: [mika, codex])
        XCTAssertNotNil(manual)
        XCTAssertEqual(manual?.source, .manualComposer)
        XCTAssertEqual(manual?.recommendedAgentId, codex.id)
        XCTAssertTrue(store.linkedDerivedIssues(for: leadHub.id).isEmpty)
        XCTAssertEqual(store.threads.count, 2)
    }

    // MARK: - 2. Explicit Confirmation Calls POST /api/issues, Binds & Persists Across Restarts

    @MainActor
    func testConfirmCreateIssueCallsPostIssuesAndPersistsAssociationAcrossRestarts() async throws {
        let suiteName = "multica.tests.derived.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let linkStore = UserDefaultsDerivedIssueLinkStore(suiteName: suiteName)

        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(
            ServerProfile.cloud(name: "Cloud", workspaceId: "ws-1", workspaceSlug: "ws-1"),
            token: "mul_test_token"
        )

        let transport = MockHTTPTransport { request in
            let url = try XCTUnwrap(request.url)
            if request.httpMethod == "POST" && url.path == "/api/issues" {
                let bodyText = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                XCTAssertTrue(bodyText.contains("\"title\":\"补齐语音输入回退逻辑\""))
                XCTAssertTrue(bodyText.contains("\"assignee_type\":\"agent\""))
                XCTAssertTrue(bodyText.contains("\"assignee_id\":\"agent-codex\""))
                let json = """
                {
                  "issue": {
                    "id": "iss-42",
                    "identifier": "AA-42",
                    "title": "补齐语音输入回退逻辑",
                    "description": "权限被拒绝时提示用户打开系统设置。",
                    "status": "todo",
                    "assignee_type": "agent",
                    "assignee_id": "agent-codex",
                    "created_at": "2026-12-06T14:20:00Z"
                  }
                }
                """
                let response = HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), response)
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("[]".utf8), response)
        }
        let client = MulticaAPIClient(authManager: auth, transport: transport)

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
        let leadHub = ChatThread(
            id: "chat:mika-hub",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            isPinned: true
        )

        let store = ChatStore(
            service: client,
            mode: .live,
            initialThreads: [leadHub],
            initialMessagesByThread: [leadHub.id: []],
            derivedIssueLinkStore: linkStore
        )
        store.resolveAgent = { id in
            [mika, codex].first { $0.id == id }
        }

        let manualDraft = try XCTUnwrap(store.openManualIssueDraft(in: leadHub.id, availableAgents: [mika, codex]))
        let preConfirmRequests = await transport.allRequests()
        XCTAssertTrue(preConfirmRequests.isEmpty, "Opening a draft must never invoke the backend.")

        let created = await store.confirmCreateIssue(
            from: manualDraft,
            title: "补齐语音输入回退逻辑",
            description: "权限被拒绝时提示用户打开系统设置。",
            assigneeAgentId: codex.id
        )
        XCTAssertEqual(created?.issueId, "iss-42")
        XCTAssertEqual(created?.identifier, "AA-42")
        XCTAssertNil(store.activeManualIssueDraft(for: leadHub.id))

        // Thread upserted into sidebar + created milestone card inserted in Lead stream.
        XCTAssertTrue(store.threads.contains { $0.id == "issue:iss-42" && $0.issueIdentifier == "AA-42" })
        let createdCards = store.derivedProgressCards(for: leadHub.id)
        XCTAssertEqual(createdCards.count, 1)
        XCTAssertEqual(createdCards.first?.milestone, .created)
        XCTAssertEqual(createdCards.first?.issueIdentifier, "AA-42")

        // Verify association survives app restart via UserDefaultsDerivedIssueLinkStore.
        let reloadedStore = ChatStore(
            service: client,
            mode: .live,
            initialThreads: [leadHub],
            initialMessagesByThread: [leadHub.id: []],
            derivedIssueLinkStore: linkStore
        )
        let restoredLinks = reloadedStore.linkedDerivedIssues(for: leadHub.id)
        XCTAssertEqual(restoredLinks.count, 1)
        XCTAssertEqual(restoredLinks.first?.issueId, "iss-42")
        XCTAssertEqual(restoredLinks.first?.issueIdentifier, "AA-42")
        XCTAssertEqual(restoredLinks.first?.origin, .createdFromChat)
    }

    // MARK: - 3. Reference Auto-Binding (Real Workspace Issues Only)

    @MainActor
    func testReferencedIssueIdentifierExtractionAndWorkspaceValidation() {
        let extracted = ChatIssueDraftExtractor.extractReferencedIssueIdentifiers(
            from: "我已经检查了 AA-36 和 MUL-42，另外 UTF-8、HTTP-2、SHA-256 与 GPT-5 不是 Issue，重复提及 AA-36。"
        )
        XCTAssertEqual(extracted, ["AA-36", "MUL-42"])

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
        let realIssue = ChatThread(
            id: "issue:iss-36",
            title: "优化 WS 重连退避",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-36",
            issueIdentifier: "AA-36"
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadHub, realIssue],
            initialMessagesByThread: [
                leadHub.id: [
                    .agentText(
                        senderAgentId: mika.id,
                        senderName: mika.name,
                        markdown: "正在跟进 AA-36，而 ZZ-999 并不存在。"
                    )
                ],
                realIssue.id: [],
            ]
        )

        let links = store.linkedDerivedIssues(for: leadHub.id)
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(links.first?.issueId, "iss-36")
        XCTAssertEqual(links.first?.issueIdentifier, "AA-36")
        XCTAssertEqual(links.first?.origin, .referencedInChat)
    }

    // MARK: - 4. Key-Milestone Feed-Back Deduplication & Closed-Loop Sync with Watchtower

    @MainActor
    func testKeyMilestoneFeedBackDeduplicatesAndSyncsActionsWithWatchtower() async throws {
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
            status: .running,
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
        let derivedIssue = ChatThread(
            id: "issue:iss-36",
            title: "实现离线队列回放",
            isGroup: false,
            kind: .issue,
            participants: [worker],
            activeIssueId: "iss-36",
            issueIdentifier: "AA-36"
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadHub, derivedIssue],
            initialMessagesByThread: [
                leadHub.id: [.agentText(senderAgentId: mika.id, senderName: mika.name, markdown: "已关联 AA-36。")],
                derivedIssue.id: [.agentText(senderAgentId: worker.id, senderName: worker.name, markdown: "开始执行。")],
            ]
        )

        // Routine messages produce ZERO derived progress feed-back cards (no process spam).
        XCTAssertTrue(store.derivedProgressCards(for: leadHub.id).isEmpty)

        // 1. WS `issue:updated` -> `in_review` surfaces one deduplicated `.inReview` card.
        let inReviewWS = """
        {"type":"issue:updated","payload":{"issue":{"id":"iss-36","identifier":"AA-36","title":"实现离线队列回放","status":"in_review","assignee_id":"agent-worker"}}}
        """
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: inReviewWS) {
            store.applySSEEvent(event)
        }
        // Replaying the exact same WS event must NOT insert a duplicate card.
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: inReviewWS) {
            store.applySSEEvent(event)
        }

        let reviewCards = store.derivedProgressCards(for: leadHub.id).filter { $0.milestone == .inReview }
        XCTAssertEqual(reviewCards.count, 1)
        let reviewCard = try XCTUnwrap(reviewCards.first)
        XCTAssertFalse(reviewCard.isResolved)
        XCTAssertEqual(store.pendingDecisionCount, 1)

        // Executing `确认通过` directly from the derived progress card updates BOTH the card and Watchtower.
        let confirmAction = try XCTUnwrap(reviewCard.actions.first {
            if case .confirmReviewPassed = $0.kind { return true }
            return false
        })
        let outcome = await store.executeLeadDispatchAction(confirmAction, inLeadThreadId: leadHub.id)
        XCTAssertTrue(outcome.executed)
        XCTAssertEqual(store.pendingDecisionCount, 0, "Watchtower must immediately clear pending reminder.")
        let updatedReviewCard = try XCTUnwrap(store.derivedProgressCards(for: leadHub.id).first { $0.id == reviewCard.id })
        XCTAssertTrue(updatedReviewCard.isResolved)

        // 2. WS `issue:updated` -> `blocked` inserts `.blocked` card, and `继续执行` resolves BOTH card & Watchtower.
        let blockedWS = """
        {"type":"issue:updated","payload":{"issue":{"id":"iss-36","identifier":"AA-36","title":"实现离线队列回放","status":"blocked","assignee_id":"agent-worker"}}}
        """
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: blockedWS) {
            store.applySSEEvent(event)
        }
        let blockerCard = try XCTUnwrap(store.derivedProgressCards(for: leadHub.id).first { $0.milestone == .blocked })
        XCTAssertFalse(blockerCard.isResolved)
        XCTAssertEqual(store.pendingDecisionCount, 1)

        let resumeAction = try XCTUnwrap(blockerCard.actions.first {
            if case .resumeBlockedIssue = $0.kind { return true }
            return false
        })
        let resumeOutcome = await store.executeLeadDispatchAction(resumeAction, inLeadThreadId: leadHub.id)
        XCTAssertTrue(resumeOutcome.executed)
        XCTAssertEqual(store.pendingDecisionCount, 0)
        XCTAssertTrue(store.derivedProgressCards(for: leadHub.id).first { $0.id == blockerCard.id }?.isResolved == true)

        // 3. WS `task:failed` surfaces `.failed` card; `重试并汇报` acknowledges failure in Watchtower + card.
        let failedWS = """
        {"type":"task:failed","payload":{"task_id":"task-36-fail","issue_id":"iss-36","agent_id":"agent-worker"}}
        """
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: failedWS) {
            store.applySSEEvent(event)
        }
        let failedCard = try XCTUnwrap(store.derivedProgressCards(for: leadHub.id).first { $0.milestone == .failed })
        XCTAssertFalse(failedCard.isResolved)
        let retryAction = try XCTUnwrap(failedCard.actions.first {
            if case .retryOrSteer = $0.kind { return true }
            return false
        })
        _ = await store.executeLeadDispatchAction(retryAction, inLeadThreadId: leadHub.id)
        XCTAssertFalse(store.leadDispatchItems.contains { $0.category == .failure })
        XCTAssertTrue(store.derivedProgressCards(for: leadHub.id).first { $0.id == failedCard.id }?.isResolved == true)

        // 4. WS `issue:updated` -> `done` records a deduplicated `.completed` delivery card.
        let doneWS = """
        {"type":"issue:updated","payload":{"issue":{"id":"iss-36","identifier":"AA-36","title":"实现离线队列回放","status":"done","assignee_id":"agent-worker"}}}
        """
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: doneWS) {
            store.applySSEEvent(event)
        }
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: doneWS) {
            store.applySSEEvent(event)
        }
        let completedCards = store.derivedProgressCards(for: leadHub.id).filter { $0.milestone == .completed }
        XCTAssertEqual(completedCards.count, 1)

        // 5. Hard invariant: Issue thread remains strictly unfiltered and never renders derived cards.
        store.isLeadSessionDecisionsOnly = true
        XCTAssertTrue(store.derivedProgressCards(for: derivedIssue.id).isEmpty)
        XCTAssertEqual(
            store.displayedMessages(for: derivedIssue.id).count,
            store.messages(for: derivedIssue.id).count
        )
    }
}
