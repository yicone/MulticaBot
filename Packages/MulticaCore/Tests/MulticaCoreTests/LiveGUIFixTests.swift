import XCTest
@testable import MulticaCore

@MainActor
final class LiveGUIFixTests: XCTestCase {
    func testZeroElapsedProgressUsesRecordedRunStart() {
        let thread = ChatThread(
            id: "chat:pigi",
            title: "Pigi 项目推进",
            isGroup: false,
            participants: []
        )
        let started = Date().addingTimeInterval(-24)
        let pill = ChatMessageItem.liveRunStatus(
            createdAt: started,
            runId: "run-pigi",
            currentStep: "调用工具: run_command",
            elapsedSeconds: 0,
            isCompleted: false
        )
        let store = ChatStore(
            initialThreads: [thread],
            initialMessagesByThread: [thread.id: [pill]]
        )
        store.applyRestMessagesForTesting([pill], for: thread.id)
        store.applySSEEvent(
            .runStatusUpdated(
                threadId: thread.id,
                messageId: pill.id,
                senderAgentId: nil,
                senderName: nil,
                runId: "run-pigi",
                currentStep: "完成工具: run_command",
                elapsedSeconds: 0,
                logLine: "[result run_command] done",
                isCompleted: false
            )
        )

        let updated = store.messages(for: thread.id).first
        guard case .liveRunStatus(_, _, let elapsed, _, false) = updated?.content else {
            return XCTFail("Expected in-progress run pill")
        }
        XCTAssertGreaterThanOrEqual(elapsed, 23)
    }

    func testHistoricalFixtureStartDoesNotInflateKnownElapsed() {
        let thread = ChatThread(
            id: "chat:codex",
            title: "Codex Worker",
            isGroup: false,
            participants: []
        )
        let pill = ChatMessageItem.liveRunStatus(
            createdAt: Date(timeIntervalSince1970: 1_764_800_000),
            runId: "run-904",
            currentStep: "Running integration suite: npm run test",
            elapsedSeconds: 22,
            isCompleted: false
        )
        let store = ChatStore(
            initialThreads: [thread],
            initialMessagesByThread: [thread.id: [pill]]
        )
        store.applyRestMessagesForTesting([pill], for: thread.id)

        let updated = store.messages(for: thread.id).first
        guard case .liveRunStatus(_, _, let elapsed, _, false) = updated?.content else {
            return XCTFail("Expected in-progress run pill")
        }
        XCTAssertEqual(elapsed, 22)
        XCTAssertLessThan(elapsed, 3600)
    }

    func testRestReloadKeepsCompletedDirectChatRunPill() {
        let thread = ChatThread(
            id: "chat:pigi",
            title: "Pigi 项目推进",
            isGroup: false,
            participants: []
        )
        let user = ChatMessageItem.userPrompt(
            createdAt: Date().addingTimeInterval(-40),
            text: "帮我看一下状态"
        )
        let completed = ChatMessageItem.liveRunStatus(
            createdAt: Date().addingTimeInterval(-38),
            runId: "run-done",
            currentStep: "执行完成",
            elapsedSeconds: 32,
            logs: ["[ok] done"],
            isCompleted: true
        )
        let reply = ChatMessageItem.agentText(
            createdAt: Date().addingTimeInterval(-8),
            markdown: "已完成复核",
            taskId: "run-done"
        )
        let store = ChatStore(
            initialThreads: [thread],
            initialMessagesByThread: [thread.id: [user, completed, reply]]
        )

        store.applyRestMessagesForTesting([user, reply], for: thread.id)

        let pills = store.messages(for: thread.id).compactMap { item -> (String, Int, Bool)? in
            if case .liveRunStatus(let runId, _, let elapsed, _, let isCompleted) = item.content {
                return (runId, elapsed, isCompleted)
            }
            return nil
        }
        XCTAssertEqual(pills.count, 1)
        XCTAssertEqual(pills[0].0, "run-done")
        XCTAssertEqual(pills[0].1, 32)
        XCTAssertTrue(pills[0].2)
    }

    func testIssueIdentifierSearchLoadsClosedIssue() async {
        let service = ClosedIssueSearchService()
        let store = ChatStore(service: service, mode: .live, initialThreads: [])
        XCTAssertTrue(ChatStore.isIssueIdentifierQuery("ACM-1194"))
        XCTAssertFalse(ChatStore.isIssueIdentifierQuery("Pigi"))

        await store.resolveIssueIdentifierSearch("ACM-1194")

        XCTAssertEqual(store.threads.map(\.issueIdentifier), ["ACM-1194"])
        XCTAssertTrue(store.searchOnlyIssueThreadIds.contains("issue:iss-1194"))
        store.replaceThreadsFromServer([])
        XCTAssertEqual(store.threads.map(\.id), ["issue:iss-1194"])
    }

    func testIssueHeaderWithoutAgentIsIdleRatherThanOffline() {
        XCTAssertEqual(
            SessionRunningScope.headerStatus(
                sessionIsRunning: false,
                hasPendingReview: false,
                isGroup: false,
                agentStatus: nil,
                agentIsUnresolved: false,
                isLoadingAgent: false,
                missingAgentIsIdle: true
            ),
            .idle
        )
        XCTAssertEqual(
            SessionRunningScope.headerStatus(
                sessionIsRunning: false,
                hasPendingReview: true,
                isGroup: false,
                agentStatus: nil,
                agentIsUnresolved: false,
                isLoadingAgent: false,
                missingAgentIsIdle: true
            ),
            .waitingReview
        )
        XCTAssertEqual(
            SessionRunningScope.headerStatus(
                sessionIsRunning: false,
                hasPendingReview: false,
                isGroup: false,
                agentStatus: .offline,
                agentIsUnresolved: false,
                isLoadingAgent: false,
                missingAgentIsIdle: true
            ),
            .offline
        )
    }
}

private struct ClosedIssueSearchService: MulticaServiceProtocol {
    func fetchAgents() async throws -> [AgentContact] { [] }
    func fetchRuntimes() async throws -> [RuntimeNode] { [] }
    func fetchThreads() async throws -> [ChatThread] { [] }
    func fetchMessages(for threadId: String) async throws -> [ChatMessageItem] { [] }
    func sendMessage(text: String, attachments: [URL], in threadId: String) async throws -> AsyncStream<ChatStreamUpdate> {
        AsyncStream { $0.finish() }
    }
    func steerAgent(text: String, attachments: [URL], in threadId: String, runId: String?) async throws -> AsyncStream<ChatStreamUpdate> {
        AsyncStream { $0.finish() }
    }
    func submitReviewDecision(_ decision: ReviewDecision, for issueId: String, in threadId: String, comment: String?) async throws {}
    func confirmReviewPassed(for issueId: String, in threadId: String, comment: String?) async throws {}
    func answerBlocker(option: String, for issueId: String, in threadId: String) async throws {}
    func replyAndResumeBlocker(reply: String, for issueId: String, in threadId: String) async throws {}
    func fetchDiff(forIssueId issueId: String, in threadId: String) async throws -> String { "" }
    func fetchPullRequests(forIssueId issueId: String) async throws -> [MulticaPullRequest] { [] }
    func fetchIssueDiff(forIssueId issueId: String, in threadId: String) async throws -> IssueDiffResult {
        throw MulticaAPIError.notImplemented
    }
    func fetchChatWakeups(for threadId: String) async throws -> [ChatWakeupItem] { [] }
    func cancelChatWakeup(wakeupId: String, in threadId: String) async throws {}
    func retryChatWakeup(wakeupId: String, in threadId: String) async throws {}
    func fetchIssueThread(identifierOrId: String) async throws -> ChatThread? {
        guard identifierOrId.caseInsensitiveCompare("ACM-1194") == .orderedSame else { return nil }
        return ChatThread(
            id: "issue:iss-1194",
            title: "Pigi 项目推进收尾",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-1194",
            issueIdentifier: "ACM-1194"
        )
    }
}
