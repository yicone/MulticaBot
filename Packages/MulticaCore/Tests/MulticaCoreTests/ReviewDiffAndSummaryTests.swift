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
            ServerProfile.cloud(name: "Cloud", baseURL: URL(string: "https://cloud.multica.dev")!, workspaceId: "ws"),
            token: "placeholder-token"
        )
        let transport = MockHTTPTransport { request in
            (
                Data(#"{"error":{"code":"diff_unavailable","message":"Diff is not ready"}}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            )
        }
        let chatStore = ChatStore(service: MulticaAPIClient(authManager: auth, transport: transport))

        await chatStore.loadDiff(forIssueId: "ISS-9", in: "thread-1")
        guard case .failed(let message) = chatStore.diffState(forIssueId: "ISS-9") else {
            return XCTFail("Expected a failed diff state")
        }
        XCTAssertTrue(message.contains("Diff is not ready"))

        await transport.setHandler { request in
            (
                Data("--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-old\n+new\n".utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/x-diff"])!
            )
        }
        await chatStore.loadDiff(forIssueId: "ISS-9", in: "thread-1")
        guard case .loaded(let files) = chatStore.diffState(forIssueId: "ISS-9") else {
            return XCTFail("Expected the retry to load")
        }
        XCTAssertEqual(files.map(\.path), ["a.txt"])

        let request = await transport.lastRequest()
        XCTAssertEqual(
            request?.url?.absoluteString,
            "https://cloud.multica.dev/api/v1/issues/ISS-9/diff?thread_id=thread-1&workspace_id=ws"
        )
        XCTAssertEqual(request?.httpMethod, "GET")
    }

    func testAPIClientFetchDiffAcceptsJSONEnvelope() async throws {
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(
            ServerProfile.cloud(name: "Cloud", baseURL: URL(string: "https://cloud.multica.dev")!, workspaceId: "ws"),
            token: "placeholder-token"
        )
        let transport = MockHTTPTransport { request in
            (
                Data(#"{"data":{"unified_diff":"--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n"}}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let client = MulticaAPIClient(authManager: auth, transport: transport)
        let text = try await client.fetchDiff(forIssueId: "ISS 7/a", in: "")
        XCTAssertEqual(DiffParser().parse(text).first?.path, "x")

        let request = await transport.lastRequest()
        XCTAssertEqual(request?.url?.absoluteString, "https://cloud.multica.dev/api/v1/issues/ISS%207%2Fa/diff?workspace_id=ws")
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
            ServerProfile.cloud(name: "Cloud", baseURL: URL(string: "https://cloud.multica.dev")!, workspaceId: "ws"),
            token: "placeholder-token"
        )
        let transport = MockHTTPTransport { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let chatStore = ChatStore(service: MulticaAPIClient(authManager: auth, transport: transport))

        let accepted = await chatStore.resolveReview(issueId: "ISS-77", in: "thread-9", decision: .approved)
        XCTAssertTrue(accepted)
        let request = await transport.lastRequest()
        XCTAssertEqual(request?.httpMethod, "POST")
        XCTAssertEqual(request?.url?.path, "/api/v1/issues/ISS-77/review/approve")

        await transport.setHandler { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
        }
        let failed = await chatStore.resolveReview(issueId: "ISS-77", in: "thread-9", decision: .rejected)
        XCTAssertFalse(failed)
        XCTAssertNotNil(chatStore.lastErrorMessage)
    }
}
