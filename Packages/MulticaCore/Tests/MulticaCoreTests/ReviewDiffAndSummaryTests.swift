import XCTest
@testable import MulticaCore

final class ReviewDiffAndSummaryTests: XCTestCase {
    @MainActor
    func testLoadDiffInMockModeMatchesReviewGateStats() async throws {
        let chatStore = ChatStore(service: MockMulticaService(stepDelayNanoseconds: 0))
        await chatStore.loadInitialData()

        let review = try XCTUnwrap(chatStore.pendingReviews.first)
        XCTAssertEqual(review.issueId, "ISS-1042")
        XCTAssertEqual(chatStore.diffState(forIssueId: review.issueId), .idle)

        await chatStore.loadDiff(forIssueId: review.issueId, in: review.threadId)
        guard case .loaded(let files) = chatStore.diffState(forIssueId: review.issueId) else {
            return XCTFail("Expected a loaded diff")
        }
        XCTAssertEqual(files.count, review.filesChanged)
        XCTAssertEqual(files.totalAdditions, review.additions)
        XCTAssertEqual(files.totalDeletions, review.deletions)
    }

    @MainActor
    func testSimulatedRunDiffQuotesTheRequestAndMatchesItsCard() async throws {
        let chatStore = ChatStore(service: MockMulticaService(stepDelayNanoseconds: 0))
        await chatStore.loadInitialData()
        await chatStore.sendPrompt("Add rate limiting to API gateway", in: "thread-lead")

        let review = try XCTUnwrap(chatStore.pendingReviews.first { $0.title == "Add rate limiting to API gateway" })
        await chatStore.loadDiff(forIssueId: review.issueId, in: review.threadId)
        guard case .loaded(let files) = chatStore.diffState(forIssueId: review.issueId) else {
            return XCTFail("Expected a loaded diff")
        }
        XCTAssertEqual(files.count, review.filesChanged)
        XCTAssertEqual(files.totalAdditions, review.additions)
        XCTAssertEqual(files.totalDeletions, review.deletions)
        let allText = files.flatMap(\.hunks).flatMap(\.lines).map(\.text).joined(separator: "\n")
        XCTAssertTrue(allText.contains("Add rate limiting to API gateway"))
    }

    @MainActor
    func testLoadDiffFailureIsReportedAndRetryable() async throws {
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(
            ServerProfile.cloud(name: "Cloud", workspaceId: "ws", workspaceSlug: "ws-slug"),
            token: "mul_placeholder"
        )
        let transport = MockHTTPTransport { request in
            (
                Data(#"{"error":{"code":"diff_unavailable","message":"PR service unavailable"}}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            )
        }
        let chatStore = ChatStore(service: MulticaAPIClient(authManager: auth, transport: transport))

        await chatStore.loadDiff(forIssueId: "ISS-9", in: "issue:ISS-9")
        guard case .failed(let message) = chatStore.diffState(forIssueId: "ISS-9") else {
            return XCTFail("Expected a failed diff state")
        }
        XCTAssertTrue(message.contains("PR service unavailable"))

        await transport.setHandler { request in
            if request.url?.host == "api.github.com" {
                return (
                    Data("--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-old\n+new\n".utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/plain"])!
                )
            }
            let prPayload = """
            {
              "pull_requests": [
                {
                  "id": "pr-9",
                  "provider": "github",
                  "repo_owner": "acme",
                  "repo_name": "repo",
                  "number": 9,
                  "title": "Update a.txt",
                  "state": "open",
                  "html_url": "https://github.com/acme/repo/pull/9"
                }
              ]
            }
            """
            return (
                Data(prPayload.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            )
        }
        await chatStore.loadDiff(forIssueId: "ISS-9", in: "issue:ISS-9")
        guard case .loaded(let files) = chatStore.diffState(forIssueId: "ISS-9") else {
            return XCTFail("Expected the retry to load")
        }
        XCTAssertEqual(files.map(\.path), ["a.txt"])
        XCTAssertEqual(chatStore.pullRequests(forIssueId: "ISS-9").first?.displayReference, "acme/repo#9")
    }

    @MainActor
    func testLoadDiffFallsBackToPRSummaryWhenPrivateRepoDiffUnavailable() async throws {
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(
            ServerProfile.cloud(name: "Cloud", workspaceId: "ws", workspaceSlug: "ws-slug"),
            token: "mul_placeholder"
        )
        let transport = MockHTTPTransport { request in
            if request.url?.host == "api.github.com" {
                return (
                    Data(#"{"message":"Not Found"}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                )
            }
            let prPayload = """
            {
              "pull_requests": [
                {
                  "id": "pr-7",
                  "provider": "github",
                  "repo_owner": "acme",
                  "repo_name": "secret-repo",
                  "number": 7,
                  "title": "Private fix",
                  "state": "open",
                  "html_url": "https://github.com/acme/secret-repo/pull/7",
                  "checks_rollup": "success"
                }
              ]
            }
            """
            return (
                Data(prPayload.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let chatStore = ChatStore(service: MulticaAPIClient(authManager: auth, transport: transport))
        await chatStore.loadDiff(forIssueId: "ISS-7", in: "issue:ISS-7")
        guard case .loadedPRFallback(let prs, let notice) = chatStore.diffState(forIssueId: "ISS-7") else {
            return XCTFail("Expected PR fallback state")
        }
        XCTAssertEqual(prs.first?.displayReference, "acme/secret-repo#7")
        XCTAssertTrue(notice.contains("GitHub PAT"))
    }

    @MainActor
    func testRunSnapshotsFollowRunThroughReviewLifecycle() async throws {
        let chatStore = ChatStore(service: MockMulticaService(stepDelayNanoseconds: 0))
        await chatStore.loadInitialData()

        // Seed data: run-904 is executing, run-901 finished and its gate is pending.
        XCTAssertEqual(chatStore.activeRuns.map(\.runId), ["run-904"])
        let seeded = try XCTUnwrap(chatStore.runActivitySnapshots.first { $0.runId == "run-901" })
        XCTAssertEqual(seeded.phase, .waitingReview)
        XCTAssertEqual(seeded.issueId, "ISS-1042")
        XCTAssertEqual(seeded.taskTitle, "Fix auth middleware timeout & retry backoff")
        XCTAssertEqual(seeded.agentName, "Lead Bot")

        let running = try XCTUnwrap(chatStore.activeRuns.first)
        XCTAssertEqual(running.taskTitle, "Upgrade the database migration runner to support dry-run mode.")
        XCTAssertNil(running.issueId)

        XCTAssertEqual(chatStore.leadThread?.id, "thread-lead")
        let target = chatStore.dispatchQuickTask("  Ship the changelog  ")
        XCTAssertEqual(target?.id, "thread-lead")
        XCTAssertNil(chatStore.dispatchQuickTask("   "))

        // The dispatched run reaches its own pending gate.
        for _ in 0..<200 where !chatStore.pendingReviews.contains(where: { $0.title == "Ship the changelog" }) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let dispatched = try XCTUnwrap(chatStore.runActivitySnapshots.first { $0.taskTitle == "Ship the changelog" })
        XCTAssertEqual(dispatched.phase, .waitingReview)
        XCTAssertEqual(chatStore.pendingReviewCount, 2)

        let issueId = try XCTUnwrap(dispatched.issueId)
        let approved = await chatStore.resolveReview(issueId: issueId, decision: .approved)
        XCTAssertTrue(approved)
        XCTAssertEqual(chatStore.runActivitySnapshots.first { $0.runId == dispatched.runId }?.phase, .finished)

        let rejected = await chatStore.resolveReview(issueId: "ISS-1042", in: "thread-lead", decision: .rejected)
        XCTAssertTrue(rejected)
        XCTAssertEqual(chatStore.pendingReviewCount, 0)
        XCTAssertEqual(chatStore.runActivitySnapshots.first { $0.runId == "run-901" }?.phase, .finished)
    }

    @MainActor
    func testResolveReviewWithoutLoadedCardCallsServiceDirectly() async throws {
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(
            ServerProfile.cloud(name: "Cloud", workspaceId: "ws", workspaceSlug: "ws-slug"),
            token: "mul_placeholder"
        )
        let transport = MockHTTPTransport { request in
            if request.url?.path == "/api/issue-statuses" {
                let statuses = #"[{"id":"st-done","slug":"done","name":"Done","category":"completed"}]"#
                return (Data(statuses.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let chatStore = ChatStore(service: MulticaAPIClient(authManager: auth, transport: transport))

        let accepted = await chatStore.resolveReview(issueId: "ISS-77", in: "issue:ISS-77", decision: .approved)
        XCTAssertTrue(accepted)
        let request = await transport.lastRequest()
        XCTAssertEqual(request?.httpMethod, "PUT")
        XCTAssertEqual(request?.url?.path, "/api/issues/ISS-77")

        await transport.setHandler { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
        }
        let failed = await chatStore.resolveReview(issueId: "ISS-77", in: "issue:ISS-77", decision: .rejected)
        XCTAssertFalse(failed)
        XCTAssertNotNil(chatStore.lastErrorMessage)
    }

    func testLeadThreadsKeepsAllSessionsOfSameLeadAgentTogetherAndNeverSplitsRegularAgents() {
        let now = Date()
        let mika = AgentContact(
            id: "agent-1",
            name: "助手小美",
            role: "claude",
            model: "claude-sonnet-4",
            runtimeId: "rt-1",
            status: .idle,
            avatarSymbol: "sparkles",
            systemKey: "mika"
        )
        let worker = AgentContact(
            id: "agent-2",
            name: "全栈开发运维",
            role: "codex",
            model: "gpt-5-codex",
            runtimeId: "rt-2",
            status: .idle,
            avatarSymbol: "terminal"
        )

        let mikaOlder = ChatThread(
            id: "chat:m1",
            title: "Mika 会话 1",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            lastActivityAt: now.addingTimeInterval(-300)
        )
        let mikaNewer = ChatThread(
            id: "chat:m2",
            title: "Mika 会话 2",
            isGroup: false,
            kind: .directChat,
            participants: [mika],
            lastActivityAt: now.addingTimeInterval(-30)
        )
        let worker1 = ChatThread(
            id: "chat:w1",
            title: "运维会话 1",
            isGroup: false,
            kind: .directChat,
            participants: [worker],
            lastActivityAt: now.addingTimeInterval(-100)
        )
        let worker2 = ChatThread(
            id: "chat:w2",
            title: "运维会话 2",
            isGroup: false,
            kind: .directChat,
            participants: [worker],
            lastActivityAt: now.addingTimeInterval(-200)
        )

        let mixed = [mikaOlder, worker1, mikaNewer, worker2]
        XCTAssertEqual(mixed.leadThreads.map(\.id), ["chat:m2", "chat:m1"])
        XCTAssertEqual(mixed.leadThread?.id, "chat:m2")

        // When no Lead Agent is present, regular agent sessions are NOT split into leadThreads,
        // while `leadThread` still provides a fallback quick-dispatch target.
        let regularOnly = [worker1, worker2]
        XCTAssertTrue(regularOnly.leadThreads.isEmpty)
        XCTAssertEqual(regularOnly.leadThread?.id, "chat:w1")
    }

    @MainActor
    func testConfirmReviewPassedPostsCommentWithoutForcingDoneAndRollsBackOnError() async throws {
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(
            ServerProfile.cloud(name: "Cloud", workspaceId: "ws", workspaceSlug: "ws-slug"),
            token: "mul_placeholder"
        )
        let recordedPaths = LockedPaths()
        let transport = MockHTTPTransport { request in
            let path = "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"
            recordedPaths.append(path)
            return (Data(#"{"id":"cmt-1"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let client = MulticaAPIClient(authManager: auth, transport: transport)
        let reviewMessage = ChatMessageItem.reviewGate(
            id: UUID(),
            issueId: "iss-88",
            title: "MUL-88: Refine review UX",
            filesChanged: 2,
            additions: 40,
            deletions: 10,
            summary: "关联 PR org/repo#88，等待本轮代码审查。",
            status: .pending
        )
        let thread = ChatThread(
            id: "issue:iss-88",
            title: "Refine review UX",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-88",
            issueIdentifier: "MUL-88"
        )
        let chatStore = ChatStore(
            service: client,
            mode: .live,
            initialThreads: [thread],
            initialMessagesByThread: [thread.id: [reviewMessage]]
        )

        await chatStore.confirmReviewPassed(messageId: reviewMessage.id, in: thread.id)

        // Posts comment ONLY; does NOT force PUT /api/issues/iss-88 {status: done}
        XCTAssertEqual(recordedPaths.snapshot(), ["POST /api/issues/iss-88/comments"])
        if let updated = chatStore.messages(for: thread.id).first,
           case .reviewGate(_, _, _, _, _, let summary, let status) = updated.content {
            XCTAssertEqual(status, .approved)
            XCTAssertTrue(summary.contains("保留 In Review"))
        } else {
            XCTFail("Expected reviewGate message")
        }

        // Failure case rolls back status cleanly
        let failingMessage = ChatMessageItem.reviewGate(
            id: UUID(),
            issueId: "iss-89",
            title: "MUL-89: Error rollback",
            filesChanged: 1,
            additions: 5,
            deletions: 2,
            summary: "当前 Issue 处于 In Review，等待本轮审查确认。",
            status: .pending
        )
        let failingThread = ChatThread(
            id: "issue:iss-89",
            title: "Error rollback",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-89"
        )
        await transport.setHandler { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
        }
        let rollbackStore = ChatStore(
            service: client,
            mode: .live,
            initialThreads: [failingThread],
            initialMessagesByThread: [failingThread.id: [failingMessage]]
        )

        await rollbackStore.confirmReviewPassed(messageId: failingMessage.id, in: failingThread.id)
        if let reverted = rollbackStore.messages(for: failingThread.id).first,
           case .reviewGate(_, _, _, _, _, _, let status) = reverted.content {
            XCTAssertEqual(status, .pending)
        } else {
            XCTFail("Expected reviewGate message to roll back to pending")
        }
        XCTAssertNotNil(rollbackStore.lastErrorMessage)
    }
}

private final class LockedPaths: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}
