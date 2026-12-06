import Foundation
import XCTest
@testable import MulticaCore

final class DerivedIssueFlowTests: XCTestCase {
    // MARK: - 1. Lightweight Agent Option Prompt Extraction & Anti-False-Positive Guards

    func testOptionPromptExtractorRecognizesLetteredNumberedAndBinaryPromptsAndRejectsNoise() throws {
        // 1. Lettered options (real Lead Dispatch kickoff confirmation style).
        let kickoffMsg = ChatMessageItem.agentText(
            senderAgentId: "agent-mika",
            senderName: "Mika",
            markdown: """
            盘点完当前范围，以下是建议拆单与执行节奏。
            AA-33 及可并行单如何开工？
            - **A. 三单并行开工（推荐）** — 同时启动 AA-33、AA-38、AA-16
            - **B. 先做 AA-33** — 完成后再串行推进其余两单
            - **C. 仅拆单暂不开工** — 先建好 Issue，等你确认后再派发
            """,
            isStreaming: false
        )
        let kickoffPrompt = try XCTUnwrap(AgentOptionPromptExtractor.extract(from: kickoffMsg))
        XCTAssertEqual(kickoffPrompt.question, "AA-33 及可并行单如何开工？")
        XCTAssertEqual(kickoffPrompt.choices.count, 3)
        XCTAssertEqual(kickoffPrompt.choices[0].key, "A")
        XCTAssertEqual(kickoffPrompt.choices[0].label, "三单并行开工")
        XCTAssertTrue(kickoffPrompt.choices[0].isRecommended)
        XCTAssertEqual(kickoffPrompt.choices[0].replyText, "选择 A：三单并行开工")
        XCTAssertEqual(kickoffPrompt.choices[1].key, "B")
        XCTAssertFalse(kickoffPrompt.choices[1].isRecommended)
        XCTAssertEqual(kickoffPrompt.choices[2].key, "C")

        // 2. Numbered options paired with an explicit decision question.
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

        // 3. Explicit binary confirmation question at the tail.
        let binaryConfirmMsg = ChatMessageItem.agentText(
            markdown: "我已经整理好任务拆解与指派人选。\n是否确认按此方案建单并开工？",
            isStreaming: false
        )
        let binaryPrompt = try XCTUnwrap(AgentOptionPromptExtractor.extract(from: binaryConfirmMsg))
        XCTAssertEqual(binaryPrompt.choices.count, 2)
        XCTAssertEqual(binaryPrompt.choices[0].label, "确认建单并开工")
        XCTAssertTrue(binaryPrompt.choices[0].isRecommended)

        // 4. Ordinary numbered summary MUST NOT trigger a false-positive option card.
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

        // 5. Fenced code blocks and streaming messages MUST NOT trigger option cards.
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

    // MARK: - 2. Clicking an Option Sends User Reply to Agent & Prevents Stale Cards

    @MainActor
    func testSelectingOptionChoiceSendsReplyToAgentAndHidesStalePrompts() async throws {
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
            markdown: "AA-33 及可并行单如何开工？\nA. 三单并行开工（推荐）\nB. 先做 AA-33",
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

        // Older prompt already followed by a manual user reply is hidden (no stale buttons).
        XCTAssertNil(store.agentOptionPrompt(for: olderPromptMsg, in: leadHub.id))
        // Latest prompt in both Lead hub and regular Agent chat is active; Issue thread stays untouched.
        let activePrompt = try XCTUnwrap(store.agentOptionPrompt(for: latestPromptMsg, in: leadHub.id))
        XCTAssertNotNil(store.agentOptionPrompt(for: latestPromptMsg, in: workerChat.id))
        XCTAssertNil(store.agentOptionPrompt(for: latestPromptMsg, in: issueThread.id))

        let choiceA = try XCTUnwrap(activePrompt.choices.first)
        await store.selectAgentOptionChoice(choiceA, for: activePrompt, in: leadHub.id)

        // Records selection receipt and sends the choice as a real user message to the Agent.
        XCTAssertEqual(store.selectedOptionChoice(for: latestPromptMsg.id), choiceA)
        XCTAssertTrue(
            store.messages(for: leadHub.id).contains { item in
                if case .userPrompt(let text, _) = item.content {
                    return text == "选择 A：三单并行开工"
                }
                return false
            }
        )
        // Answered prompt still resolves so UI displays the compact `✓ 已选择` receipt.
        XCTAssertNotNil(store.agentOptionPrompt(for: latestPromptMsg, in: leadHub.id))
    }

    // MARK: - 3. Auto-Bind Real Workspace Issues Mentioned/Created by Lead & Persist Across Restarts

    @MainActor
    func testAutoBindReferencedAndNewlySyncedIssuesPersistsAcrossRestarts() async throws {
        let suiteName = "multica.tests.derived.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let linkStore = UserDefaultsDerivedIssueLinkStore(suiteName: suiteName)

        let extracted = DerivedIssueReferenceExtractor.extractReferencedIssueIdentifiers(
            from: "已创建并启动 AA-33、AA-38 和 AA-16；UTF-8、HTTP-2、SHA-256 与 GPT-5 忽略，重复提及 AA-38。"
        )
        XCTAssertEqual(extracted, ["AA-33", "AA-38", "AA-16"])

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
        let issue33 = ChatThread(
            id: "issue:iss-33",
            title: "重构队列调度",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-33",
            issueIdentifier: "AA-33"
        )
        let issue38 = ChatThread(
            id: "issue:iss-38",
            title: "补齐离线重试",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-38",
            issueIdentifier: "AA-38"
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadHub, issue33, issue38],
            initialMessagesByThread: [
                leadHub.id: [
                    .agentText(
                        senderAgentId: mika.id,
                        senderName: mika.name,
                        markdown: "已按你的确认创建并开工 AA-33、AA-38，而 ZZ-999 不在当前工作区。"
                    )
                ],
                issue33.id: [],
                issue38.id: [],
            ],
            derivedIssueLinkStore: linkStore
        )

        let links = store.linkedDerivedIssues(for: leadHub.id)
        XCTAssertEqual(Set(links.map(\.issueId)), ["iss-33", "iss-38"])
        XCTAssertEqual(Set(links.compactMap(\.issueIdentifier)), ["AA-33", "AA-38"])

        // Verify persisted associations survive app restart via UserDefaultsDerivedIssueLinkStore.
        let reloadedStore = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadHub, issue33, issue38],
            initialMessagesByThread: [leadHub.id: []],
            derivedIssueLinkStore: linkStore
        )
        XCTAssertEqual(Set(reloadedStore.linkedDerivedIssues(for: leadHub.id).map(\.issueId)), ["iss-33", "iss-38"])
    }

    // MARK: - 4. Key-Milestone Feed-Back (in_review / blocked / failed / acceptance / done) & Sync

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
        let issue36 = ChatThread(
            id: "issue:iss-36",
            title: "实现离线队列回放",
            isGroup: false,
            kind: .issue,
            participants: [worker],
            activeIssueId: "iss-36",
            issueIdentifier: "AA-36"
        )
        let issue38 = ChatThread(
            id: "issue:iss-38",
            title: "补齐双端验收测试",
            isGroup: false,
            kind: .issue,
            participants: [worker],
            activeIssueId: "iss-38",
            issueIdentifier: "AA-38"
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadHub, issue36, issue38],
            initialMessagesByThread: [
                leadHub.id: [.agentText(senderAgentId: mika.id, senderName: mika.name, markdown: "已开工 AA-36 和 AA-38。")],
                issue36.id: [.agentText(senderAgentId: worker.id, senderName: worker.name, markdown: "开始执行。")],
                issue38.id: [.agentText(senderAgentId: worker.id, senderName: worker.name, markdown: "正在排查。")],
            ]
        )

        // Routine in-progress chatter produces ZERO derived feed-back cards.
        XCTAssertTrue(store.derivedProgressCards(for: leadHub.id).isEmpty)

        // 1. WS `issue:updated` -> `in_review` surfaces one deduplicated `.inReview` card.
        let inReviewWS = """
        {"type":"issue:updated","payload":{"issue":{"id":"iss-36","identifier":"AA-36","title":"实现离线队列回放","status":"in_review","assignee_id":"agent-worker"}}}
        """
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: inReviewWS) {
            store.applySSEEvent(event)
        }
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: inReviewWS) {
            store.applySSEEvent(event)
        }

        let reviewCards = store.derivedProgressCards(for: leadHub.id).filter { $0.milestone == .inReview }
        XCTAssertEqual(reviewCards.count, 1)
        let reviewCard = try XCTUnwrap(reviewCards.first)
        XCTAssertFalse(reviewCard.isResolved)
        XCTAssertEqual(store.pendingDecisionCount, 1)

        // Clicking `确认通过` updates remote, Watchtower, and the inline derived card together.
        let confirmAction = try XCTUnwrap(reviewCard.actions.first {
            if case .confirmReviewPassed = $0.kind { return true }
            return false
        })
        let outcome = await store.executeLeadDispatchAction(confirmAction, inLeadThreadId: leadHub.id)
        XCTAssertTrue(outcome.executed)
        XCTAssertEqual(store.pendingDecisionCount, 0)
        XCTAssertTrue(store.derivedProgressCards(for: leadHub.id).first { $0.id == reviewCard.id }?.isResolved == true)

        // 2. WS `issue:updated` -> `blocked` surfaces `.blocked` card; `继续执行` resolves both card & Watchtower.
        let blockedWS = """
        {"type":"issue:updated","payload":{"issue":{"id":"iss-36","identifier":"AA-36","title":"实现离线队列回放","status":"blocked","assignee_id":"agent-worker"}}}
        """
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: blockedWS) {
            store.applySSEEvent(event)
        }
        let blockerCard = try XCTUnwrap(store.derivedProgressCards(for: leadHub.id).first { $0.milestone == .blocked })
        let resumeAction = try XCTUnwrap(blockerCard.actions.first {
            if case .resumeBlockedIssue = $0.kind { return true }
            return false
        })
        _ = await store.executeLeadDispatchAction(resumeAction, inLeadThreadId: leadHub.id)
        XCTAssertEqual(store.pendingDecisionCount, 0)
        XCTAssertTrue(store.derivedProgressCards(for: leadHub.id).first { $0.id == blockerCard.id }?.isResolved == true)

        // 3. WS `task:failed` surfaces `.failed` card; `重试并汇报` clears `.failure` reminder everywhere.
        let failedWS = """
        {"type":"task:failed","payload":{"task_id":"task-36-fail","issue_id":"iss-36","agent_id":"agent-worker"}}
        """
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: failedWS) {
            store.applySSEEvent(event)
        }
        let failedCard = try XCTUnwrap(store.derivedProgressCards(for: leadHub.id).first { $0.milestone == .failed })
        let retryAction = try XCTUnwrap(failedCard.actions.first {
            if case .retryOrSteer = $0.kind { return true }
            return false
        })
        _ = await store.executeLeadDispatchAction(retryAction, inLeadThreadId: leadHub.id)
        XCTAssertFalse(store.leadDispatchItems.contains { $0.category == .failure })
        XCTAssertTrue(store.derivedProgressCards(for: leadHub.id).first { $0.id == failedCard.id }?.isResolved == true)

        // 4. Acceptance / verification conclusion emitted on linked Issue `AA-38` feeds back into Lead stream.
        let verifyComment = ChatMessageItem.agentText(
            senderAgentId: worker.id,
            senderName: worker.name,
            markdown: "验收通过：130/130 单元测试全绿，macOS 与 iOS 双端 BUILD SUCCEEDED。"
        )
        store.applySSEEvent(.messageUpserted(threadId: issue38.id, message: verifyComment))
        let verifyCards = store.derivedProgressCards(for: leadHub.id).filter {
            $0.issueId == "iss-38" && $0.milestone == .completed
        }
        XCTAssertEqual(verifyCards.count, 1)
        XCTAssertEqual(verifyCards.first?.resolutionNote, "已产出验收结论")

        // 5. WS `issue:updated` -> `done` records a deduplicated `.completed` delivery card.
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

        // 6. Hard invariant: Issue threads remain 100% unfiltered with zero derived feed-back cards.
        store.isLeadSessionDecisionsOnly = true
        XCTAssertTrue(store.derivedProgressCards(for: issue36.id).isEmpty)
        XCTAssertEqual(
            store.displayedMessages(for: issue36.id).count,
            store.messages(for: issue36.id).count
        )
    }
}
