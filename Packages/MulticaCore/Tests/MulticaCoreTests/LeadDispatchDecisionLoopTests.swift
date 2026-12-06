import Foundation
import XCTest
@testable import MulticaCore

final class LeadDispatchDecisionLoopTests: XCTestCase {

    // MARK: - 1. Deterministic Local Classification Rules

    func testClassifyStructuredReviewGateStates() {
        let pending = ChatMessageItem.reviewGate(
            issueId: "ISS-101",
            title: "MUL-101: Add rate limiter",
            filesChanged: 3,
            additions: 80,
            deletions: 12,
            summary: "等待本轮审查确认",
            status: .pending
        )
        let pendingClass = MessageSignalClassifier.classify(pending)
        XCTAssertEqual(pendingClass.primaryCategory, .reviewApproval)
        XCTAssertEqual(pendingClass.tags, [.reviewApproval])
        XCTAssertTrue(pendingClass.requiresDecision)
        XCTAssertEqual(pendingClass.matchedRule, "structured.review_gate.pending")

        let approved = ChatMessageItem.reviewGate(
            issueId: "ISS-101",
            title: "MUL-101: Add rate limiter",
            filesChanged: 3,
            additions: 80,
            deletions: 12,
            summary: "已通过",
            status: .approved
        )
        let approvedClass = MessageSignalClassifier.classify(approved)
        XCTAssertEqual(approvedClass.primaryCategory, .verification)
        XCTAssertFalse(approvedClass.requiresDecision)

        let changes = ChatMessageItem.reviewGate(
            issueId: "ISS-101",
            title: "MUL-101: Add rate limiter",
            filesChanged: 3,
            additions: 80,
            deletions: 12,
            summary: "退回修改",
            status: .changesRequested
        )
        let changesClass = MessageSignalClassifier.classify(changes)
        XCTAssertEqual(changesClass.primaryCategory, .milestone)
        XCTAssertFalse(changesClass.requiresDecision)
    }

    func testClassifyStructuredBlockersAndAppRequests() {
        let openBlocker = ChatMessageItem.blockerQuestion(
            issueId: "ISS-202",
            prompt: "Issue MUL-202 当前处于 Blocked 状态，等待你的反馈。",
            options: ["直接继续执行 (In Progress)", "取消任务"],
            selectedOption: nil
        )
        let openBlockerClass = MessageSignalClassifier.classify(openBlocker)
        XCTAssertEqual(openBlockerClass.primaryCategory, .blocked)
        XCTAssertEqual(openBlockerClass.tags, [.blocked])
        XCTAssertTrue(openBlockerClass.requiresDecision)

        let appRequest = ChatMessageItem.blockerQuestion(
            issueId: "app-request:req-42",
            prompt: "[GitHub] 请求审批执行 `create_release`。",
            options: ["Approve", "Reject"],
            selectedOption: nil
        )
        let appReqClass = MessageSignalClassifier.classify(appRequest)
        XCTAssertEqual(appReqClass.primaryCategory, .approvalRequest)
        XCTAssertEqual(appReqClass.tags, [.approvalRequest, .blocked])
        XCTAssertTrue(appReqClass.requiresDecision)

        let resolvedBlocker = ChatMessageItem.blockerQuestion(
            issueId: "ISS-202",
            prompt: "Issue MUL-202 当前处于 Blocked 状态。",
            options: ["直接继续执行 (In Progress)", "取消任务"],
            selectedOption: "直接继续执行 (In Progress)"
        )
        let resolvedClass = MessageSignalClassifier.classify(resolvedBlocker)
        XCTAssertEqual(resolvedClass.primaryCategory, .milestone)
        XCTAssertFalse(resolvedClass.requiresDecision)
    }

    func testClassifyRunStatusFailuresWaitingAndVerification() {
        let failedRun = ChatMessageItem.liveRunStatus(
            runId: "run-fail-1",
            currentStep: "执行失败（详情请查看任务记录）",
            elapsedSeconds: 14,
            logs: ["[exec] swift test", "[error] Task run-fail-1 failed"],
            isCompleted: true
        )
        let failedClass = MessageSignalClassifier.classify(failedRun)
        XCTAssertEqual(failedClass.primaryCategory, .failure)
        XCTAssertTrue(failedClass.requiresDecision)
        XCTAssertEqual(failedClass.matchedRule, "structured.run.failed")

        let waitingRun = ChatMessageItem.liveRunStatus(
            runId: "run-wait-1",
            currentStep: "等待本机目录: repo checkout busy",
            elapsedSeconds: 5,
            logs: ["[wait] repo checkout busy"],
            isCompleted: false
        )
        let waitingClass = MessageSignalClassifier.classify(waitingRun)
        XCTAssertEqual(waitingClass.primaryCategory, .blocked)
        XCTAssertTrue(waitingClass.requiresDecision)

        let verifiedRun = ChatMessageItem.liveRunStatus(
            runId: "run-ok-1",
            currentStep: "All 24 unit tests passed",
            elapsedSeconds: 32,
            logs: ["[ok] Executed 24 tests, with 0 failures in 3.4s"],
            isCompleted: true
        )
        let verifiedClass = MessageSignalClassifier.classify(verifiedRun)
        XCTAssertEqual(verifiedClass.primaryCategory, .verification)
        XCTAssertFalse(verifiedClass.requiresDecision)
    }

    func testClassifySemanticAgentTextRules() {
        // 1. in_review
        let inReview = ChatMessageItem.agentText(markdown: "PR #128 已更新并进入 In Review，请审查核心改动。")
        let inReviewClass = MessageSignalClassifier.classify(inReview)
        XCTAssertEqual(inReviewClass.primaryCategory, .reviewApproval)
        XCTAssertTrue(inReviewClass.requiresDecision)

        // 2. blocked
        let blocked = ChatMessageItem.agentText(markdown: "部署脚本缺少生产环境变量权限，当前已阻塞，等待你的指示。")
        let blockedClass = MessageSignalClassifier.classify(blocked)
        XCTAssertEqual(blockedClass.primaryCategory, .blocked)
        XCTAssertTrue(blockedClass.requiresDecision)

        // 3. 请批 / decision request
        let approval = ChatMessageItem.agentText(markdown: "请批：需要确认是否采用方案 B 在低峰窗口执行数据库迁移？")
        let approvalClass = MessageSignalClassifier.classify(approval)
        XCTAssertEqual(approvalClass.primaryCategory, .approvalRequest)
        XCTAssertTrue(approvalClass.requiresDecision)

        // 4. 验收结论 (pure conclusion -> non-decision verification)
        let verificationOnly = ChatMessageItem.agentText(markdown: "验收结论：全部 42 个单元测试和 macOS/iOS 双端构建均通过。")
        let verificationOnlyClass = MessageSignalClassifier.classify(verificationOnly)
        XCTAssertEqual(verificationOnlyClass.primaryCategory, .verification)
        XCTAssertEqual(verificationOnlyClass.tags, [.verification])
        XCTAssertFalse(verificationOnlyClass.requiresDecision)

        // 5. 验收结论 + 请确认 (combined tags, requires decision)
        let verificationWithSignOff = ChatMessageItem.agentText(markdown: "验收结论：全部测试通过（0 failures），请确认是否合并发布。")
        let combinedClass = MessageSignalClassifier.classify(verificationWithSignOff)
        XCTAssertEqual(combinedClass.primaryCategory, .approvalRequest)
        XCTAssertEqual(combinedClass.tags, [.approvalRequest, .verification])
        XCTAssertTrue(combinedClass.requiresDecision)

        // 6. 失败
        let failure = ChatMessageItem.agentText(markdown: "构建失败：exit code 1，AuthMiddlewareTests 出现 2 个断言失败。")
        let failureClass = MessageSignalClassifier.classify(failure)
        XCTAssertEqual(failureClass.primaryCategory, .failure)
        XCTAssertTrue(failureClass.requiresDecision)

        // 7. Negated failure phrasing must NOT false-positive as failure
        let repaired = ChatMessageItem.agentText(markdown: "已修复构建失败，重新执行后 0 failures，全部测试通过。")
        let repairedClass = MessageSignalClassifier.classify(repaired)
        XCTAssertEqual(repairedClass.primaryCategory, .verification)
        XCTAssertFalse(repairedClass.requiresDecision)

        // 8. Regular chatter & user prompt
        let chatter = ChatMessageItem.agentText(markdown: "好的，我先查看一下 SidebarView.swift 的布局实现。")
        let chatterClass = MessageSignalClassifier.classify(chatter)
        XCTAssertEqual(chatterClass.primaryCategory, .general)
        XCTAssertTrue(chatterClass.tags.isEmpty)
        XCTAssertFalse(chatterClass.requiresDecision)

        let userPrompt = ChatMessageItem.userPrompt(text: "帮我检查一下今天的构建失败原因")
        let userClass = MessageSignalClassifier.classify(userPrompt)
        XCTAssertEqual(userClass.primaryCategory, .general)
        XCTAssertFalse(userClass.requiresDecision)
    }

    // MARK: - 2. Non-Destructive Filtering & Unfiltered Issue Invariant

    @MainActor
    func testNonDestructiveFilteringOnLeadSessionAndUnfilteredIssueThreads() {
        let leadAgent = AgentContact(
            id: "agent-mika",
            name: "Mika",
            role: "claude",
            model: "claude-opus-4-6",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles",
            systemKey: "mika"
        )
        let workerAgent = AgentContact(
            id: "agent-worker",
            name: "Codex Worker",
            role: "codex",
            model: "gpt-5-codex",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "terminal"
        )

        let leadThread = ChatThread(
            id: "chat:lead-1",
            title: "Mika 主调度",
            isGroup: false,
            kind: .directChat,
            participants: [leadAgent]
        )
        let issueThread = ChatThread(
            id: "issue:iss-42",
            title: "修复登录态刷新",
            isGroup: false,
            kind: .issue,
            participants: [workerAgent],
            activeIssueId: "iss-42",
            issueIdentifier: "MUL-42"
        )
        let quietThread = ChatThread(
            id: "chat:worker-quiet",
            title: "Codex Worker",
            isGroup: false,
            kind: .directChat,
            participants: [workerAgent]
        )

        let leadMessages: [ChatMessageItem] = [
            .userPrompt(text: "帮我巡检一下今天所有活跃 Issue"),
            .agentText(senderAgentId: "agent-mika", senderName: "Mika", markdown: "好的，正在拉取各个任务状态。"),
            .agentText(senderAgentId: "agent-mika", senderName: "Mika", markdown: "请批：MUL-42 的热修需要确认是否立即合入 release 分支？"),
            .agentText(senderAgentId: "agent-mika", senderName: "Mika", markdown: "验收结论：MUL-39 回归全部通过。")
        ]
        let issueMessages: [ChatMessageItem] = [
            .userPrompt(text: "Issue 描述：修复 Token 过期时的并发刷新竞态"),
            .agentText(senderAgentId: "agent-worker", senderName: "Codex Worker", markdown: "收到，我先复现竞态问题。"),
            .liveRunStatus(runId: "run-42", currentStep: "执行中", elapsedSeconds: 10, logs: ["[info] running"], isCompleted: false),
            .reviewGate(
                issueId: "iss-42",
                title: "MUL-42: 修复登录态刷新",
                filesChanged: 2,
                additions: 40,
                deletions: 10,
                summary: "已添加单飞锁并补充并发单测",
                status: .pending
            )
        ]
        let quietMessages: [ChatMessageItem] = [
            .userPrompt(text: "早安"),
            .agentText(senderAgentId: "agent-worker", senderName: "Codex Worker", markdown: "早安，随时待命。")
        ]

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadThread, issueThread, quietThread],
            initialMessagesByThread: [
                leadThread.id: leadMessages,
                issueThread.id: issueMessages,
                quietThread.id: quietMessages,
            ]
        )

        // Lead supports filtering; Issue strictly does NOT.
        XCTAssertTrue(store.isLeadThread(leadThread.id))
        XCTAssertTrue(store.canFilterMessages(in: leadThread.id))
        XCTAssertTrue(store.isIssueThread(issueThread.id))
        XCTAssertFalse(store.canFilterMessages(in: issueThread.id))

        // Turn ON "仅看需决策" in Lead session & category filter
        store.isLeadSessionDecisionsOnly = true
        let filteredLead = store.displayedMessages(for: leadThread.id)
        XCTAssertEqual(filteredLead.count, 1)
        XCTAssertEqual(store.hiddenMessageCount(in: leadThread.id), 3)
        // Raw stream is NEVER mutated or truncated.
        XCTAssertEqual(store.messages(for: leadThread.id).count, 4)

        // Issue thread MUST remain 100% unfiltered even while Lead filters are active!
        store.selectedLeadSignalCategory = .failure
        XCTAssertEqual(store.displayedMessages(for: issueThread.id).count, issueMessages.count)
        XCTAssertEqual(store.displayedMessages(for: issueThread.id), issueMessages)
        XCTAssertEqual(store.hiddenMessageCount(in: issueThread.id), 0)

        // Toggling Lead filters OFF restores full stream verbatim.
        store.resetLeadSessionFilters()
        XCTAssertEqual(store.displayedMessages(for: leadThread.id), leadMessages)
        XCTAssertEqual(store.hiddenMessageCount(in: leadThread.id), 0)

        // Sidebar non-destructive "仅看需决策" thread list filter:
        // Keeps Issue with pending review + Lead watchtower, hides quiet thread.
        store.isThreadListDecisionsOnly = true
        let decisionThreads = store.visibleThreads()
        XCTAssertEqual(Set(decisionThreads.map(\.id)), [leadThread.id, issueThread.id])
        XCTAssertFalse(decisionThreads.contains(where: { $0.id == quietThread.id }))

        // Toggling thread list filter OFF restores all 3 threads.
        store.isThreadListDecisionsOnly = false
        XCTAssertEqual(store.visibleThreads().count, 3)
    }

    // MARK: - 3. Lead Dispatch Synthesis & Post-Action State Sync Closed Loop

    @MainActor
    func testLeadDispatchClosedLoopConfirmReviewAndResumeBlockerSyncImmediately() async throws {
        let leadAgent = AgentContact(
            id: "agent-mika",
            name: "Mika",
            role: "claude",
            model: "claude-opus-4-6",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles",
            systemKey: "mika"
        )
        let workerAgent = AgentContact(
            id: "agent-codex",
            name: "Codex Worker",
            role: "codex",
            model: "gpt-5-codex",
            runtimeId: "rt-1",
            status: .waitingReview,
            avatarSymbol: "terminal"
        )

        let leadThread = ChatThread(
            id: "chat:mika-main",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [leadAgent]
        )
        let reviewIssue = ChatThread(
            id: "issue:iss-review",
            title: "优化 Sidebar 渲染性能",
            isGroup: false,
            kind: .issue,
            participants: [workerAgent],
            activeIssueId: "iss-review",
            issueIdentifier: "MUL-51"
        )
        let blockedIssue = ChatThread(
            id: "issue:iss-blocked",
            title: "迁移索引 019",
            isGroup: false,
            kind: .issue,
            participants: [workerAgent],
            activeIssueId: "iss-blocked",
            issueIdentifier: "MUL-52"
        )

        let reviewMsgId = UUID()
        let blockerMsgId = UUID()

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadThread, reviewIssue, blockedIssue],
            initialMessagesByThread: [
                leadThread.id: [.agentText(senderAgentId: "agent-mika", senderName: "Mika", markdown: "主调度在线。")],
                reviewIssue.id: [
                    .reviewGate(
                        id: reviewMsgId,
                        senderAgentId: "agent-codex",
                        senderName: "Codex Worker",
                        issueId: "iss-review",
                        title: "MUL-51: 优化 Sidebar 渲染性能",
                        filesChanged: 2,
                        additions: 55,
                        deletions: 18,
                        summary: "已通过基准测试，等待审查",
                        status: .pending
                    )
                ],
                blockedIssue.id: [
                    .blockerQuestion(
                        id: blockerMsgId,
                        senderAgentId: "agent-codex",
                        senderName: "Codex Worker",
                        issueId: "iss-blocked",
                        prompt: "Issue MUL-52 处于 Blocked，请确认是否继续执行。",
                        options: ["直接继续执行 (In Progress)", "取消任务"],
                        selectedOption: nil
                    )
                ],
            ]
        )

        // Both cross-Issue items surface in Lead Dispatch watchtower, ordered by priority.
        XCTAssertEqual(store.pendingDecisionCount, 2)
        XCTAssertEqual(store.pendingLeadDecisionItems.map(\.category), [.reviewApproval, .blocked])

        // Action 1: Confirm Review Passed directly from Lead Dispatch card -> syncs immediately.
        let reviewItem = try XCTUnwrap(store.pendingLeadDecisionItems.first { $0.sourceThreadId == reviewIssue.id })
        let confirmAction = try XCTUnwrap(reviewItem.actions.first {
            if case .confirmReviewPassed = $0.kind { return true }
            return false
        })
        let confirmOutcome = await store.executeLeadDispatchAction(confirmAction, inLeadThreadId: leadThread.id)
        XCTAssertTrue(confirmOutcome.executed)
        XCTAssertFalse(store.hasPendingReview(in: reviewIssue.id))
        XCTAssertEqual(store.pendingDecisionCount, 1)
        XCTAssertFalse(store.pendingLeadDecisionItems.contains { $0.sourceThreadId == reviewIssue.id })

        // Action 2: Resume Blocked Issue directly from Lead Dispatch card -> syncs immediately.
        let blockerItem = try XCTUnwrap(store.pendingLeadDecisionItems.first { $0.sourceThreadId == blockedIssue.id })
        let resumeAction = try XCTUnwrap(blockerItem.actions.first {
            if case .resumeBlockedIssue = $0.kind { return true }
            return false
        })
        let resumeOutcome = await store.executeLeadDispatchAction(resumeAction, inLeadThreadId: leadThread.id)
        XCTAssertTrue(resumeOutcome.executed)
        XCTAssertFalse(store.hasOpenBlocker(in: blockedIssue.id))
        XCTAssertEqual(store.pendingDecisionCount, 0)
        XCTAssertTrue(store.pendingLeadDecisionItems.isEmpty)
    }

    @MainActor
    func testLeadDispatchReactsToRealtimeWSEventsAndSupersedesResolvedFailures() async throws {
        let leadAgent = AgentContact(
            id: "agent-lead",
            name: "Lead Bot",
            role: "claude",
            model: "claude-sonnet-4",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles",
            systemKey: "mika"
        )
        let workerAgent = AgentContact(
            id: "agent-worker",
            name: "Codex Worker",
            role: "codex",
            model: "gpt-5-codex",
            runtimeId: "rt-1",
            status: .running,
            avatarSymbol: "terminal"
        )
        let leadThread = ChatThread(
            id: "chat:lead",
            title: "Lead Bot",
            isGroup: false,
            kind: .directChat,
            participants: [leadAgent]
        )
        let issueThread = ChatThread(
            id: "issue:iss-77",
            title: "修复 CI 流水线",
            isGroup: false,
            kind: .issue,
            participants: [workerAgent],
            activeIssueId: "iss-77",
            issueIdentifier: "MUL-77"
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadThread, issueThread],
            initialMessagesByThread: [
                leadThread.id: [],
                issueThread.id: [],
            ]
        )

        // 1. WS `task:failed` surfaces a `.failure` advisory in Lead Dispatch.
        let failFrame = """
        {"type":"task:failed","payload":{"task_id":"task-77-1","issue_id":"iss-77","agent_id":"agent-worker"}}
        """
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: failFrame) {
            store.applySSEEvent(event)
        }
        XCTAssertEqual(store.pendingDecisionCount, 1)
        XCTAssertEqual(store.pendingLeadDecisionItems.first?.category, .failure)
        XCTAssertEqual(store.primarySignalCategory(for: issueThread.id), .failure)

        // 2. Subsequent successful run automatically supersedes the old failure.
        let okFrame = """
        {"type":"task:completed","payload":{"task_id":"task-77-2","issue_id":"iss-77","agent_id":"agent-worker"}}
        """
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: okFrame) {
            store.applySSEEvent(event)
        }
        XCTAssertEqual(store.pendingDecisionCount, 0)

        // 3. WS `issue:updated` -> `blocked` raises blocker in Lead Dispatch, then `in_progress` resolves it!
        let blockedFrame = """
        {"type":"issue:updated","payload":{"issue":{"id":"iss-77","identifier":"MUL-77","title":"修复 CI 流水线","status":"blocked","assignee_id":"agent-worker"}}}
        """
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: blockedFrame) {
            store.applySSEEvent(event)
        }
        XCTAssertEqual(store.pendingDecisionCount, 1)
        XCTAssertEqual(store.pendingLeadDecisionItems.first?.category, .blocked)

        let unblockedFrame = """
        {"type":"issue:updated","payload":{"issue":{"id":"iss-77","identifier":"MUL-77","title":"修复 CI 流水线","status":"in_progress","assignee_id":"agent-worker"}}}
        """
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: unblockedFrame) {
            store.applySSEEvent(event)
        }
        XCTAssertEqual(store.pendingDecisionCount, 0)
        XCTAssertFalse(store.hasOpenBlocker(in: issueThread.id))

        // 4. Prefill Lead follow-up & acknowledge semantic alert
        let semanticCommentFrame = """
        {"type":"comment:created","payload":{"issue_id":"iss-77","comment":{"id":"c-77","author_type":"agent","author_id":"agent-worker","author_name":"Codex Worker","content":"请批：CI 需要升级 Xcode runner 镜像，请确认是否继续？"}}}
        """
        for event in MulticaWebSocketEventDecoder.decodeEvents(from: semanticCommentFrame) {
            store.applySSEEvent(event)
        }
        XCTAssertEqual(store.pendingDecisionCount, 1)
        let semanticItem = try XCTUnwrap(store.pendingLeadDecisionItems.first)
        XCTAssertEqual(semanticItem.category, .approvalRequest)

        let prefillAction = try XCTUnwrap(semanticItem.actions.first {
            if case .sendLeadFollowUp(_, true) = $0.kind { return true }
            return false
        })
        let prefillOutcome = await store.executeLeadDispatchAction(prefillAction, inLeadThreadId: leadThread.id)
        XCTAssertTrue(prefillOutcome.executed)
        XCTAssertEqual(prefillOutcome.navigateToThreadId, leadThread.id)
        XCTAssertTrue(prefillOutcome.focusComposer)
        XCTAssertTrue(store.composerDraft(for: leadThread.id).contains("MUL-77"))

        let ackAction = try XCTUnwrap(semanticItem.actions.first {
            if case .acknowledge = $0.kind { return true }
            return false
        })
        _ = await store.executeLeadDispatchAction(ackAction, inLeadThreadId: leadThread.id)
        XCTAssertEqual(store.pendingDecisionCount, 0)

        // Jump to issue resolves threadId cleanly.
        XCTAssertEqual(store.jumpToIssue("MUL-77"), issueThread.id)
        XCTAssertEqual(store.selectedThreadId, issueThread.id)
    }

    // MARK: - 4. Single Unique Lead Hub Convergence & Secondary Mika Sessions

    @MainActor
    func testSinglePrimaryLeadHubPrefersPinnedAndExcludesSecondaryMikaChatsFromGlobalWatchtower() {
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

        let mikaPinned = ChatThread(
            id: "chat:mika-hub",
            title: "Mika 主调度",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            lastActivityAt: now.addingTimeInterval(-600),
            isPinned: true
        )
        let mikaSecondary1 = ChatThread(
            id: "chat:mika-extra-1",
            title: "Mika 临时问答",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            lastActivityAt: now.addingTimeInterval(-30),
            isPinned: false
        )
        let mikaSecondary2 = ChatThread(
            id: "chat:mika-extra-2",
            title: "Mika 调研记录",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            lastActivityAt: now.addingTimeInterval(-120),
            isPinned: false
        )
        let reviewIssue = ChatThread(
            id: "issue:iss-aa32",
            title: "支持语音输入",
            isGroup: false,
            kind: .issue,
            participants: [worker],
            activeIssueId: "iss-aa32",
            issueIdentifier: "AA-32",
            lastActivityAt: now.addingTimeInterval(-10)
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [mikaSecondary1, mikaSecondary2, mikaPinned, reviewIssue],
            initialMessagesByThread: [
                mikaPinned.id: [.agentText(senderAgentId: "agent-mika", senderName: "Mika", markdown: "主调度在线。")],
                mikaSecondary1.id: [.agentText(senderAgentId: "agent-mika", senderName: "Mika", markdown: "好的，收到。")],
                mikaSecondary2.id: [.agentText(senderAgentId: "agent-mika", senderName: "Mika", markdown: "这是调研记录。")],
                reviewIssue.id: [
                    .reviewGate(
                        issueId: "iss-aa32",
                        title: "AA-32: 支持语音输入",
                        filesChanged: 2,
                        additions: 40,
                        deletions: 5,
                        summary: "等待本轮审查确认",
                        status: .pending
                    )
                ],
            ]
        )

        // 1. Pinned Mika session is the single unique primary Lead hub.
        XCTAssertEqual(store.primaryLeadThreadId, mikaPinned.id)
        XCTAssertTrue(store.isLeadThread(mikaPinned.id))
        XCTAssertTrue(store.canFilterMessages(in: mikaPinned.id))

        // 2. Neither the Lead hub row nor secondary Mika chats mirror workspace-wide `待审查` badges;
        //    the Lead hub stays reachable under the `待决策` filter while Issue rows carry `待审查`.
        XCTAssertFalse(store.isLeadThread(mikaSecondary1.id))
        XCTAssertFalse(store.isLeadThread(mikaSecondary2.id))
        XCTAssertFalse(store.canFilterMessages(in: mikaSecondary1.id))
        XCTAssertFalse(store.canFilterMessages(in: mikaSecondary2.id))
        XCTAssertNil(store.primarySignalCategory(for: mikaPinned.id))
        XCTAssertEqual(store.primarySignalCategory(for: reviewIssue.id), .reviewApproval)
        XCTAssertNil(store.primarySignalCategory(for: mikaSecondary1.id))
        XCTAssertNil(store.primarySignalCategory(for: mikaSecondary2.id))
        XCTAssertTrue(store.threadRequiresDecision(mikaPinned.id))
        XCTAssertEqual(store.leadOnlyPendingDecisionCount, 0)
        XCTAssertFalse(store.shouldShowLeadCategoryFilterBar)

        // 3. Under "待决策" thread list filter, only the unique hub + pending Issue appear;
        //    secondary quiet Mika chats are excluded.
        store.isThreadListDecisionsOnly = true
        let filteredIds = Set(store.visibleThreads().map(\.id))
        XCTAssertEqual(filteredIds, [mikaPinned.id, reviewIssue.id])

        // 4. Explicit designatedLeadHubThreadId override shifts hub ownership cleanly.
        store.designatedLeadHubThreadId = mikaSecondary1.id
        XCTAssertEqual(store.primaryLeadThreadId, mikaSecondary1.id)
        XCTAssertTrue(store.isLeadThread(mikaSecondary1.id))
        XCTAssertFalse(store.isLeadThread(mikaPinned.id))
    }

    // MARK: - 5. Cancellation Error Suppression & Text/Preview Sanitization

    @MainActor
    func testCancelledNetworkRequestsNeverPopulateErrorBanner() async throws {
        XCTAssertTrue(CancellationError().isCancellationError)
        XCTAssertTrue(URLError(.cancelled).isCancellationError)
        XCTAssertTrue(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled).isCancellationError)
        XCTAssertTrue(MulticaAPIError.networkFailure("cancelled").isCancellationError)
        XCTAssertFalse(URLError(.cannotFindHost).isCancellationError)

        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(
            ServerProfile.cloud(name: "Cloud", workspaceId: "ws-1", workspaceSlug: "ws-slug"),
            token: "mul_placeholder"
        )
        let transport = MockHTTPTransport { _ in
            throw URLError(.cancelled)
        }
        let client = MulticaAPIClient(authManager: auth, transport: transport)
        let thread = ChatThread(
            id: "chat:s-1",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: []
        )
        let store = ChatStore(service: client, mode: .live, initialThreads: [thread])

        await store.loadMessages(for: thread.id, force: true)
        XCTAssertNil(store.lastErrorMessage)

        // Genuine network failure still surfaces a user-visible error and clears on dismiss/switch.
        await transport.setHandler { _ in
            throw URLError(.cannotFindHost)
        }
        await store.loadMessages(for: thread.id, force: true)
        XCTAssertNotNil(store.lastErrorMessage)

        store.clearError()
        XCTAssertNil(store.lastErrorMessage)
    }

    func testMailtoLinkNormalizationAndSidebarBracketStripping() {
        XCTAssertEqual(
            MessageTextSanitizer.normalizeRedundantMailtoLinks("请发邮件到 [demo@qq.com](mailto:demo@qq.com) 确认"),
            "请发邮件到 demo@qq.com 确认"
        )
        XCTAssertEqual(
            MessageTextSanitizer.normalizeRedundantMailtoLinks("[Admin@Example.com](mailto:admin@example.com)"),
            "Admin@Example.com"
        )
        // Distinct label links remain intact for Markdown link rendering.
        XCTAssertEqual(
            MessageTextSanitizer.normalizeRedundantMailtoLinks("[联系支持](mailto:support@example.com)"),
            "[联系支持](mailto:support@example.com)"
        )

        XCTAssertEqual(
            MessageTextSanitizer.stripLeadingStatusBracket("[待审查] AA-32: 优化流程"),
            "AA-32: 优化流程"
        )
        XCTAssertEqual(
            MessageTextSanitizer.stripLeadingStatusBracket("[待审批] 修复登录"),
            "修复登录"
        )
        XCTAssertEqual(
            MessageTextSanitizer.stripLeadingStatusBracket("[需要决定] 请选择索引方案"),
            "请选择索引方案"
        )
    }

    // MARK: - 6. Unified Vocabulary, Redundant Badge Suppression & Single-Category Watchtower

    @MainActor
    func testDecisionHierarchySuppressesRedundantBadgesAndSingleCategoryFilterBar() {
        // Stage labels avoid synonym overlap ("需决策" / "待处理") and declare whether they already imply action.
        XCTAssertTrue(MessageSignalCategory.reviewApproval.impliesHumanIntervention)
        XCTAssertTrue(MessageSignalCategory.blocked.impliesHumanIntervention)
        XCTAssertTrue(MessageSignalCategory.approvalRequest.impliesHumanIntervention)
        XCTAssertFalse(MessageSignalCategory.failure.impliesHumanIntervention)
        XCTAssertFalse(MessageSignalCategory.verification.impliesHumanIntervention)
        XCTAssertEqual(MessageSignalCategory.reviewApproval.displayLabel, "待审查")
        XCTAssertEqual(MessageSignalCategory.blocked.displayLabel, "阻塞")
        XCTAssertEqual(MessageSignalCategory.approvalRequest.displayLabel, "待审批")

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
        let leadHub = ChatThread(
            id: "chat:mika-hub",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            lastActivityAt: now,
            isPinned: true
        )
        let issue1 = ChatThread(
            id: "issue:iss-aa32",
            title: "支持语音输入",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-aa32",
            issueIdentifier: "AA-32",
            lastActivityAt: now.addingTimeInterval(-10)
        )
        let issue2 = ChatThread(
            id: "issue:iss-aa4",
            title: "重构同步机制",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-aa4",
            issueIdentifier: "AA-4",
            lastActivityAt: now.addingTimeInterval(-20)
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadHub, issue1, issue2],
            initialMessagesByThread: [
                leadHub.id: [.agentText(senderAgentId: "agent-mika", senderName: "Mika", markdown: "主调度在线。")],
                issue1.id: [
                    .reviewGate(
                        issueId: "iss-aa32",
                        title: "AA-32",
                        filesChanged: 1,
                        additions: 12,
                        deletions: 2,
                        summary: "",
                        status: .pending
                    )
                ],
                issue2.id: [
                    .reviewGate(
                        issueId: "iss-aa4",
                        title: "AA-4",
                        filesChanged: 3,
                        additions: 50,
                        deletions: 10,
                        summary: "",
                        status: .pending
                    )
                ],
            ]
        )

        // Single-category watchtower (only 2 `待审查` items):
        // - No redundant category filter bar (`全部 2` / `待审查 2`)
        // - Lead hub row carries NO `待审查` badge and 0 lead-only pending count
        // - Review cards do NOT stack a separate `待决策` pill next to `待审查`
        XCTAssertEqual(store.pendingDecisionCount, 2)
        XCTAssertEqual(store.leadOnlyPendingDecisionCount, 0)
        XCTAssertNil(store.primarySignalCategory(for: leadHub.id))
        XCTAssertEqual(store.populatedLeadCategories.count, 1)
        XCTAssertFalse(store.shouldShowLeadCategoryFilterBar)
        for item in store.leadDispatchItems {
            XCTAssertEqual(item.primaryDisplayTags, [.reviewApproval])
            XCTAssertFalse(item.showsSeparateDecisionHint)
        }

        // Once a second distinct category (`failure`) and a direct Lead approval blocker appear:
        // - Category filter bar activates (`shouldShowLeadCategoryFilterBar == true`)
        // - Failure alert keeps a separate `待决策` hint (since `.failure` is an alert, not a stage)
        // - Direct approval inside the Lead hub increments `leadOnlyPendingDecisionCount`
        //   without ever putting a `待审查` badge on the Lead chat row.
        let issue3 = ChatThread(
            id: "issue:iss-aa9",
            title: "修复编译错误",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-aa9",
            issueIdentifier: "AA-9",
            lastActivityAt: now.addingTimeInterval(-5)
        )
        let multiCategoryStore = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadHub, issue1, issue2, issue3],
            initialMessagesByThread: [
                leadHub.id: [
                    .agentText(senderAgentId: "agent-mika", senderName: "Mika", markdown: "主调度在线。"),
                    .blockerQuestion(
                        issueId: "app-request:req-1",
                        prompt: "允许运行部署脚本？",
                        options: ["Approve", "Reject"]
                    ),
                ],
                issue1.id: [
                    .reviewGate(
                        issueId: "iss-aa32",
                        title: "AA-32",
                        filesChanged: 1,
                        additions: 12,
                        deletions: 2,
                        summary: "",
                        status: .pending
                    )
                ],
                issue2.id: [
                    .reviewGate(
                        issueId: "iss-aa4",
                        title: "AA-4",
                        filesChanged: 3,
                        additions: 50,
                        deletions: 10,
                        summary: "",
                        status: .pending
                    )
                ],
                issue3.id: [
                    .liveRunStatus(
                        runId: "run-fail",
                        currentStep: "[error] build failed",
                        elapsedSeconds: 12,
                        logs: ["error: cannot find type"],
                        isCompleted: true
                    )
                ],
            ]
        )
        XCTAssertEqual(multiCategoryStore.populatedLeadCategories.count, 3)
        XCTAssertTrue(multiCategoryStore.shouldShowLeadCategoryFilterBar)
        XCTAssertEqual(multiCategoryStore.leadOnlyPendingDecisionCount, 1)
        XCTAssertEqual(multiCategoryStore.primarySignalCategory(for: leadHub.id), .approvalRequest)

        let failureItem = multiCategoryStore.leadDispatchItems.first(where: { $0.category == .failure })
        XCTAssertEqual(failureItem?.primaryDisplayTags, [.failure])
        XCTAssertEqual(failureItem?.showsSeparateDecisionHint, true)

        let approvalItem = multiCategoryStore.leadDispatchItems.first(where: { $0.category == .approvalRequest })
        XCTAssertEqual(approvalItem?.primaryDisplayTags, [.approvalRequest])
        XCTAssertEqual(approvalItem?.showsSeparateDecisionHint, false)
    }

    @MainActor
    func testLeadDispatchSnapshotCachePreventsRedundantSynthesisAcrossRepeatedSidebarReadsAndInvalidatesOnMutations() {
        let leadAgent = AgentContact(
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
            participants: [leadAgent],
            isPinned: true
        )

        let longBody = String(repeating: "这是一段包含大量上下文和常规日志分析的普通回复，无失败，无阻塞，继续推进。", count: 40)
        var allThreads: [ChatThread] = [leadHub]
        var initialMessages: [String: [ChatMessageItem]] = [
            leadHub.id: [.agentText(senderAgentId: leadAgent.id, senderName: leadAgent.name, markdown: longBody)],
        ]

        for idx in 1...40 {
            let tid = "issue:iss-\(idx)"
            allThreads.append(
                ChatThread(
                    id: tid,
                    title: "Task #\(idx)",
                    isGroup: false,
                    kind: .issue,
                    participants: [],
                    activeIssueId: "iss-\(idx)",
                    issueIdentifier: "AA-\(idx)"
                )
            )
            if idx == 1 {
                initialMessages[tid] = [
                    .reviewGate(
                        issueId: "iss-1",
                        title: "AA-1",
                        filesChanged: 2,
                        additions: 20,
                        deletions: 3,
                        summary: "等待审查",
                        status: .pending
                    )
                ]
            } else {
                initialMessages[tid] = [
                    .agentText(senderAgentId: "agent-worker", senderName: "Worker", markdown: longBody),
                ]
            }
        }

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: allThreads,
            initialMessagesByThread: initialMessages
        )
        let baselineCount = store.leadDispatchSynthesisCount

        // Simulate repeated Sidebar sorting + row badge lookups + Watchtower queries in a single render pass.
        for _ in 0..<5 {
            _ = store.leadDispatchItems
            _ = store.pendingLeadDecisionItems
            _ = store.pendingDecisionCount
            _ = store.leadOnlyPendingDecisionCount
            _ = store.populatedLeadCategories
            _ = store.shouldShowLeadCategoryFilterBar
            for thread in allThreads {
                _ = store.threadRequiresDecision(thread.id)
                _ = store.primarySignalCategory(for: thread.id)
            }
        }

        XCTAssertEqual(
            store.leadDispatchSynthesisCount - baselineCount,
            1,
            "Repeated reads without underlying mutations must hit the O(1) cached LeadDispatchSnapshot."
        )
        XCTAssertEqual(store.pendingDecisionCount, 1)
        XCTAssertTrue(store.threadRequiresDecision("issue:iss-1"))
        XCTAssertEqual(store.primarySignalCategory(for: "issue:iss-1"), .reviewApproval)

        // Mutating messages invalidates the cache immediately on the next read.
        store.applySSEEvent(
            .reviewGateOpened(
                threadId: "issue:iss-2",
                messageId: UUID(),
                senderAgentId: "agent-worker",
                senderName: "Worker",
                issueId: "iss-2",
                title: "AA-2",
                filesChanged: 1,
                additions: 5,
                deletions: 1,
                summary: "等待审查",
                status: .pending
            )
        )
        XCTAssertEqual(store.pendingDecisionCount, 2)
        XCTAssertEqual(store.leadDispatchSynthesisCount - baselineCount, 2)
    }

    @MainActor
    func testHighFrequencyStreamingChunksDoNotReSynthesizeWatchtowerUntilFinalized() {
        let leadAgent = AgentContact(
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
            participants: [leadAgent],
            isPinned: true
        )

        let store = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [leadHub],
            initialMessagesByThread: [leadHub.id: []]
        )

        let streamMsgId = UUID()
        // First chunk creates the streaming message.
        store.applySSEEvent(
            .agentTextDelta(
                threadId: leadHub.id,
                messageId: streamMsgId,
                senderAgentId: leadAgent.id,
                senderName: leadAgent.name,
                delta: "正在整理方案",
                isStreaming: true
            )
        )
        _ = store.leadDispatchItems
        let countAfterFirstChunk = store.leadDispatchSynthesisCount

        // 50 streaming continuation chunks must NOT invalidate or re-synthesize the watchtower.
        for i in 1...50 {
            store.applySSEEvent(
                .agentTextDelta(
                    threadId: leadHub.id,
                    messageId: streamMsgId,
                    senderAgentId: leadAgent.id,
                    senderName: leadAgent.name,
                    delta: "，片段\(i)",
                    isStreaming: true
                )
            )
            _ = store.leadDispatchItems
            _ = store.threadRequiresDecision(leadHub.id)
        }
        XCTAssertEqual(
            store.leadDispatchSynthesisCount,
            countAfterFirstChunk,
            "Streaming token continuations must not trigger repeated watchtower synthesis."
        )

        // Finalizing the message (`isStreaming: false`) immediately updates the watchtower.
        store.applySSEEvent(
            .agentTextDelta(
                threadId: leadHub.id,
                messageId: streamMsgId,
                senderAgentId: leadAgent.id,
                senderName: leadAgent.name,
                delta: "，请确认方案是否立即执行？",
                isStreaming: false
            )
        )
        XCTAssertEqual(store.pendingDecisionCount, 1)
        XCTAssertEqual(store.primarySignalCategory(for: leadHub.id), .approvalRequest)
        XCTAssertEqual(store.leadDispatchSynthesisCount, countAfterFirstChunk + 1)
    }
}
