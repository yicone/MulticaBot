import Foundation
import XCTest
@testable import MulticaCore

actor MockHTTPTransport: HTTPTransporting {
    typealias Handler = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private var handler: Handler
    private(set) var recordedRequests: [URLRequest] = []

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func setHandler(_ handler: @escaping Handler) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        recordedRequests.append(request)
        return try await handler(request)
    }

    func lastRequest() -> URLRequest? {
        recordedRequests.last
    }

    func allRequests() -> [URLRequest] {
        recordedRequests
    }
}

final class MulticaAPIClientTests: XCTestCase {
    private static func makeHTTPResponse(
        url: URL,
        statusCode: Int,
        headers: [String: String] = ["Content-Type": "application/json"]
    ) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
    }

    func testCloudAndSelfHostedBaseURLSwitchingAndWorkspaceHeaders() async throws {
        let cloudProfile = ServerProfile.cloud(
            name: "Cloud",
            workspaceId: "ws-cloud-uuid",
            workspaceSlug: "acme-cloud"
        )
        let selfHostedProfile = ServerProfile.selfHosted(
            name: "Self-Hosted",
            baseURL: URL(string: "https://corp.example.com/multica")!,
            workspaceId: "ws-corp-uuid",
            workspaceSlug: "corp-eng"
        )

        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(cloudProfile, token: "mul_cloud_token")
        try await auth.upsertProfile(selfHostedProfile, token: "mul_corp_token")

        let transport = MockHTTPTransport { request in
            (
                Data("[]".utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)

        _ = try await client.fetchAgents()
        let rawFirstReq = await transport.lastRequest()
        let firstReq = try XCTUnwrap(rawFirstReq)
        XCTAssertEqual(firstReq.url?.absoluteString, "https://api.multica.ai/api/agents")
        XCTAssertEqual(firstReq.value(forHTTPHeaderField: "Authorization"), "Bearer mul_cloud_token")
        XCTAssertEqual(firstReq.value(forHTTPHeaderField: "X-Workspace-Slug"), "acme-cloud")
        XCTAssertEqual(firstReq.value(forHTTPHeaderField: "X-Workspace-ID"), "ws-cloud-uuid")
        XCTAssertEqual(firstReq.value(forHTTPHeaderField: "Accept"), "application/json")

        _ = try await auth.selectActiveProfile(id: selfHostedProfile.id)
        _ = try await client.fetchAgents()
        let rawSecondReq = await transport.lastRequest()
        let secondReq = try XCTUnwrap(rawSecondReq)
        XCTAssertEqual(secondReq.url?.absoluteString, "https://corp.example.com/multica/api/agents")
        XCTAssertEqual(secondReq.value(forHTTPHeaderField: "Authorization"), "Bearer mul_corp_token")
        XCTAssertEqual(secondReq.value(forHTTPHeaderField: "X-Workspace-Slug"), "corp-eng")
        XCTAssertEqual(secondReq.value(forHTTPHeaderField: "X-Workspace-ID"), "ws-corp-uuid")
    }

    func testRealMulticaAgentsRuntimesSnapshotAndDualTrackThreadsDecoding() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-1", workspaceSlug: "eng")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_demo")

        let transport = MockHTTPTransport { request in
            let url = request.url!
            let json: String
            switch url.path {
            case "/api/agents":
                json = """
                [
                  {
                    "id": "agent-1",
                    "name": "Lead Claude",
                    "runtime_provider": "claude",
                    "model": "claude-sonnet-4",
                    "runtime_id": "rt-1",
                    "status": "working",
                    "runtime_bound": true
                  },
                  {
                    "id": "agent-2",
                    "name": "Blocked Worker",
                    "runtime_provider": "codex",
                    "runtime_id": "rt-1",
                    "status": "blocked"
                  },
                  {
                    "id": "agent-archived",
                    "name": "Old Agent",
                    "status": "offline",
                    "archived_at": "2026-11-01T00:00:00Z"
                  }
                ]
                """
            case "/api/runtimes":
                json = """
                [
                  {
                    "id": "rt-1",
                    "name": "mbp-16",
                    "custom_name": "Studio Mac",
                    "device_info": "macOS 15.2 arm64",
                    "provider": "claude",
                    "runtime_mode": "local",
                    "status": "online",
                    "max_concurrent_tasks": 4
                  }
                ]
                """
            case "/api/agent-task-snapshot":
                json = """
                [
                  {"id": "task-1", "agent_id": "agent-1", "runtime_id": "rt-1", "status": "running"},
                  {"id": "task-2", "agent_id": "agent-2", "runtime_id": "rt-1", "status": "queued"},
                  {"id": "task-3", "agent_id": "agent-1", "runtime_id": "rt-1", "status": "completed"}
                ]
                """
            case "/api/chat/sessions":
                json = """
                [
                  {
                    "id": "sess-1",
                    "agent_id": "agent-1",
                    "title": "Architecture Sync",
                    "status": "active",
                    "updated_at": "2026-12-05T08:10:00Z"
                  }
                ]
                """
            case "/api/issues":
                json = """
                {
                  "issues": [
                    {
                      "id": "iss-uuid-1",
                      "identifier": "MUL-142",
                      "title": "Harden WebSocket auth handshake",
                      "status": "in_review",
                      "assignee_id": "agent-1",
                      "updated_at": "2026-12-05T08:15:00Z"
                    },
                    {
                      "id": "iss-uuid-done",
                      "identifier": "MUL-100",
                      "title": "Already shipped",
                      "status": "done",
                      "updated_at": "2026-12-05T07:00:00Z"
                    }
                  ],
                  "total": 2
                }
                """
            default:
                XCTFail("Unexpected path: \(url.path)")
                json = "[]"
            }
            return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)

        let agents = try await client.fetchAgents()
        XCTAssertEqual(agents.count, 2, "Archived agents must be excluded")
        XCTAssertEqual(agents[0].status, .running)
        XCTAssertEqual(agents[0].avatarSymbol, "sparkles")
        XCTAssertEqual(agents[1].status, .waitingReview)

        let runtimes = try await client.fetchRuntimes()
        XCTAssertEqual(runtimes.count, 1)
        XCTAssertEqual(runtimes[0].hostname, "Studio Mac")
        XCTAssertEqual(runtimes[0].os, "macOS 15.2 arm64")
        XCTAssertEqual(runtimes[0].activeRunCount, 2, "Must derive activeRunCount from running + queued tasks in /api/agent-task-snapshot")
        XCTAssertEqual(runtimes[0].maxConcurrency, 4)

        let threads = try await client.fetchThreads()
        XCTAssertEqual(threads.count, 2)
        // Sorted by lastActivityAt desc -> Issue (08:15) first, Direct Chat (08:10) second.
        XCTAssertEqual(threads[0].id, "issue:iss-uuid-1")
        XCTAssertEqual(threads[0].kind, .issue)
        XCTAssertEqual(threads[0].issueIdentifier, "MUL-142")
        XCTAssertEqual(threads[0].unreadCount, 0)

        XCTAssertEqual(threads[1].id, "chat:sess-1")
        XCTAssertEqual(threads[1].kind, .directChat)
        XCTAssertEqual(threads[1].title, "Architecture Sync")
    }

    func testDualTrackFetchMessagesForDirectChatAndInReviewIssue() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-1", workspaceSlug: "eng")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_demo")

        let transport = MockHTTPTransport { request in
            let url = request.url!
            let json: String
            switch url.path {
            case "/api/agents":
                json = #"[{"id":"agent-1","name":"Lead Bot","runtime_provider":"claude","status":"working"}]"#
            case "/api/chat/sessions/sess-1/messages":
                json = """
                [
                  {"id":"cm-1","session_id":"sess-1","role":"user","content":"Check staging logs","created_at":"2026-12-05T08:00:00Z"},
                  {"id":"cm-2","session_id":"sess-1","role":"assistant","agent_id":"agent-1","content":"Inspecting now.","created_at":"2026-12-05T08:00:05Z"}
                ]
                """
            case "/api/chat/sessions/sess-1/pending-task":
                json = #"{"id":"task-chat-1","agent_id":"agent-1","status":"running","created_at":"2026-12-05T08:00:06Z"}"#
            case "/api/tasks/task-chat-1/messages":
                json = #"[{"id":"tm-1","type":"tool_use","tool":"grep","content":"grep error"}]"#
            case "/api/issues/iss-1":
                json = """
                {
                  "id": "iss-1",
                  "identifier": "MUL-142",
                  "title": "Refactor WS auth",
                  "description": "Move token out of URL query.",
                  "status": "in_review",
                  "assignee_id": "agent-1",
                  "created_at": "2026-12-05T07:00:00Z",
                  "updated_at": "2026-12-05T08:20:00Z"
                }
                """
            case "/api/issues/iss-1/comments":
                json = """
                [
                  {"id":"c-1","issue_id":"iss-1","author_type":"agent","author_id":"agent-1","content":"PR opened with unit tests.","created_at":"2026-12-05T08:10:00Z"}
                ]
                """
            case "/api/issues/iss-1/task-runs":
                json = #"[{"id":"task-iss-1","agent_id":"agent-1","status":"completed","created_at":"2026-12-05T08:05:00Z","completed_at":"2026-12-05T08:08:00Z"}]"#
            case "/api/tasks/task-iss-1/messages":
                json = #"[{"id":"tm-2","type":"tool_result","tool":"swift_test","output":"All tests passed"}]"#
            case "/api/issues/iss-1/pull-requests":
                json = """
                {
                  "pull_requests": [
                    {
                      "id": "pr-1",
                      "provider": "github",
                      "repo_owner": "multica-ai",
                      "repo_name": "multica",
                      "number": 88,
                      "title": "Move WS auth to first frame",
                      "state": "open",
                      "html_url": "https://github.com/multica-ai/multica/pull/88",
                      "checks_total": 4,
                      "checks_passed": 4,
                      "additions": 90,
                      "deletions": 12,
                      "changed_files": 3
                    }
                  ],
                  "auto_complete": true
                }
                """
            case "/api/app-requests":
                json = """
                [
                  {
                    "id": "req-9",
                    "status": "pending",
                    "issue_id": "iss-1",
                    "app_name": "GitHub",
                    "tool_name": "create_release",
                    "summary": "Create v0.14.2 tag",
                    "created_at": "2026-12-05T08:15:00Z"
                  }
                ]
                """
            default:
                json = "[]"
            }
            return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)

        let chatMessages = try await client.fetchMessages(for: "chat:sess-1")
        XCTAssertEqual(chatMessages.count, 3)
        if case .liveRunStatus(let runId, _, _, let logs, let done) = chatMessages[2].content {
            XCTAssertEqual(runId, "task-chat-1")
            XCTAssertFalse(done)
            XCTAssertEqual(logs, ["[tool] grep"])
        } else {
            XCTFail("Expected pending task run pill in direct chat")
        }

        let issueMessages = try await client.fetchMessages(for: "issue:iss-1")
        XCTAssertTrue(issueMessages.contains { if case .reviewGate(let id, _, let files, let add, let del, _, .pending) = $0.content { return id == "iss-1" && files == 3 && add == 90 && del == 12 }; return false })
        XCTAssertTrue(issueMessages.contains { if case .blockerQuestion(let id, let prompt, let opts, nil) = $0.content { return id == "app-request:req-9" && prompt.contains("create_release") && opts == ["Approve", "Reject"] }; return false })
    }

    func testDualTrackSendSteerSupplementsFallbackReviewAndBlockers() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-ops", workspaceSlug: "ops")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_ops")

        let transport = MockHTTPTransport { request in
            let url = request.url!
            switch (request.httpMethod, url.path) {
            case ("POST", "/api/chat/sessions/sess-1/messages"):
                let json = #"{"task":{"id":"task-100","agent_id":"agent-1","status":"queued"}}"#
                return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))

            case ("POST", "/api/issues/iss-55/tasks/task-active/supplements"):
                let err = #"{"error":{"code":"task_supplement_turn_ended","message":"Turn ended"}}"#
                return (Data(err.utf8), Self.makeHTTPResponse(url: url, statusCode: 409))

            case ("POST", "/api/issues/iss-55/comments"):
                let json = #"{"id":"cmt-1","issue_id":"iss-55","author_type":"member","content":"ok"}"#
                return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 201))

            case ("GET", "/api/issue-statuses"):
                let json = """
                [
                  {"id":"st-1","slug":"in_progress","name":"In Progress","category":"started"},
                  {"id":"st-2","slug":"done","name":"Done","category":"completed"},
                  {"id":"st-3","slug":"cancelled","name":"Cancelled","category":"canceled"}
                ]
                """
                return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))

            case ("PUT", "/api/issues/iss-55"):
                return (Data(#"{"id":"iss-55"}"#.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))

            case ("POST", "/api/app-requests/req-42/approve"),
                 ("POST", "/api/app-requests/req-42/reject"):
                return (Data(#"{"status":"ok"}"#.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))

            default:
                XCTFail("Unexpected request: \(request.httpMethod ?? "") \(url.path)")
                return (Data("{}".utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
            }
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)

        // 1. Direct Chat normal send (`steer: false`)
        let stream = try await client.sendMessage(text: "Build limiter", attachments: [], in: "chat:sess-1")
        var updates: [ChatStreamUpdate] = []
        for await u in stream { updates.append(u) }
        XCTAssertTrue(updates.contains(.agentStatusChanged(agentId: "agent-1", status: .running)))
        let rawSendReq = await transport.lastRequest()
        let sendReq = try XCTUnwrap(rawSendReq)
        let sendBody = try JSONSerialization.jsonObject(with: try XCTUnwrap(sendReq.httpBody)) as? [String: Any]
        XCTAssertEqual(sendBody?["content"] as? String, "Build limiter")
        XCTAssertEqual(sendBody?["steer"] as? Bool, false)

        // 2. Direct Chat steer (`steer: true`)
        _ = try await client.steer(message: "Use token bucket", in: "chat:sess-1", runId: "task-100")
        let rawChatSteerReq = await transport.lastRequest()
        let chatSteerReq = try XCTUnwrap(rawChatSteerReq)
        let chatSteerBody = try JSONSerialization.jsonObject(with: try XCTUnwrap(chatSteerReq.httpBody)) as? [String: Any]
        XCTAssertEqual(chatSteerBody?["steer"] as? Bool, true)

        // 3. Issue steer: tries `/supplements` -> 409 -> falls back to `/comments` with `steer_task_ids`
        _ = try await client.steer(message: "Add benchmarks", in: "issue:iss-55", runId: "task-active")
        let rawFallbackReq = await transport.lastRequest()
        let fallbackReq = try XCTUnwrap(rawFallbackReq)
        XCTAssertEqual(fallbackReq.url?.path, "/api/issues/iss-55/comments")
        let fallbackBody = try JSONSerialization.jsonObject(with: try XCTUnwrap(fallbackReq.httpBody)) as? [String: Any]
        XCTAssertEqual(fallbackBody?["steer_task_ids"] as? [String], ["task-active"])

        // 4. Review Approve -> PUT /api/issues/iss-55 { "status": "done" }
        try await client.submitReviewDecision(.approved, for: "iss-55", in: "issue:iss-55", comment: nil)
        let rawApproveReq = await transport.lastRequest()
        let approveReq = try XCTUnwrap(rawApproveReq)
        XCTAssertEqual(approveReq.httpMethod, "PUT")
        XCTAssertEqual(approveReq.url?.path, "/api/issues/iss-55")
        let approveBody = try JSONSerialization.jsonObject(with: try XCTUnwrap(approveReq.httpBody)) as? [String: Any]
        XCTAssertEqual(approveBody?["status"] as? String, "done")

        // 5. Review Request Changes -> comment + PUT status = in_progress
        try await client.submitReviewDecision(.changesRequested, for: "iss-55", in: "issue:iss-55", comment: "Fix edge case")
        let rawReqChangesReq = await transport.lastRequest()
        let reqChangesReq = try XCTUnwrap(rawReqChangesReq)
        let reqChangesBody = try JSONSerialization.jsonObject(with: try XCTUnwrap(reqChangesReq.httpBody)) as? [String: Any]
        XCTAssertEqual(reqChangesBody?["status"] as? String, "in_progress")

        // 6. Blocker AppRequest approve & reject
        try await client.answerBlocker(option: "Approve", for: "app-request:req-42", in: "issue:iss-55")
        let approveAppReqPath = await transport.lastRequest()?.url?.path
        XCTAssertEqual(approveAppReqPath, "/api/app-requests/req-42/approve")

        try await client.answerBlocker(option: "Reject", for: "app-request:req-42", in: "issue:iss-55")
        let rejectAppReqPath = await transport.lastRequest()?.url?.path
        XCTAssertEqual(rejectAppReqPath, "/api/app-requests/req-42/reject")

        // 7. Blocker on blocked Issue -> comment + PUT in_progress
        try await client.answerBlocker(option: "继续执行 (In Progress)", for: "iss-55", in: "issue:iss-55")
        let rawUnblockedReq = await transport.lastRequest()
        let unblockedReq = try XCTUnwrap(rawUnblockedReq)
        XCTAssertEqual(unblockedReq.httpMethod, "PUT")
        XCTAssertEqual(unblockedReq.url?.path, "/api/issues/iss-55")
    }

    func testConnectionTestClassifiesNetworkAuthDecodeAndSuccess() async throws {
        let auth = AuthManager.inMemory()
        let apiURL = URL(string: "https://api.multica.ai")!

        // 1. Network unreachable
        let networkTransport = MockHTTPTransport { _ in
            throw URLError(.cannotFindHost)
        }
        let networkClient = MulticaAPIClient(authManager: auth, transport: networkTransport)
        let networkResult = await networkClient.testConnection(baseURL: apiURL, apiToken: "mul_test")
        guard case .networkUnreachable = networkResult else {
            return XCTFail("Expected .networkUnreachable, got \(networkResult)")
        }
        XCTAssertEqual(networkResult.categoryTitle, "网络不可达")

        // 2. Authentication failed (401)
        let authFailTransport = MockHTTPTransport { request in
            (
                Data(#"{"error":"invalid token"}"#.utf8),
                Self.makeHTTPResponse(url: request.url!, statusCode: 401)
            )
        }
        let authFailClient = MulticaAPIClient(authManager: auth, transport: authFailTransport)
        let authResult = await authFailClient.testConnection(baseURL: apiURL, apiToken: "mul_bad")
        guard case .authenticationFailed(let code, _) = authResult else {
            return XCTFail("Expected .authenticationFailed, got \(authResult)")
        }
        XCTAssertEqual(code, 401)
        XCTAssertEqual(authResult.categoryTitle, "鉴权失败")

        // 3. JSON decode mismatch (HTML landing page returned with HTTP 200)
        let htmlTransport = MockHTTPTransport { request in
            (
                Data("<!DOCTYPE html><html><body>Multica Web App</body></html>".utf8),
                Self.makeHTTPResponse(url: request.url!, statusCode: 200, headers: ["Content-Type": "text/html"])
            )
        }
        let htmlClient = MulticaAPIClient(authManager: auth, transport: htmlTransport)
        let decodeResult = await htmlClient.testConnection(baseURL: apiURL, apiToken: "mul_test")
        guard case .decodingMismatch(_, let detail) = decodeResult else {
            return XCTFail("Expected .decodingMismatch, got \(decodeResult)")
        }
        XCTAssertEqual(decodeResult.categoryTitle, "JSON 解析不匹配")
        XCTAssertTrue(detail?.contains("HTML") == true)

        // 4. Success: returns user + discovered workspaces
        let successTransport = MockHTTPTransport { request in
            switch request.url?.path {
            case "/api/me":
                return (
                    Data(#"{"id":"usr-1","name":"Alice","email":"alice@example.com"}"#.utf8),
                    Self.makeHTTPResponse(url: request.url!, statusCode: 200)
                )
            case "/api/workspaces":
                return (
                    Data(#"[{"id":"ws-1","name":"Core Eng","slug":"core-eng","issue_prefix":"CORE"}]"#.utf8),
                    Self.makeHTTPResponse(url: request.url!, statusCode: 200)
                )
            default:
                return (Data(), Self.makeHTTPResponse(url: request.url!, statusCode: 404))
            }
        }
        let successClient = MulticaAPIClient(authManager: auth, transport: successTransport)
        let okResult = await successClient.testConnection(baseURL: apiURL, apiToken: "mul_valid")
        guard case .success(let user, let workspaces) = okResult else {
            return XCTFail("Expected .success, got \(okResult)")
        }
        XCTAssertEqual(okResult.categoryTitle, "连接成功")
        XCTAssertEqual(user.name, "Alice")
        XCTAssertEqual(workspaces.map(\.slug), ["core-eng"])
    }

    func testGitHubDiffFetchPublicPrivatePATAndFallback() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-1", workspaceSlug: "eng")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_valid")

        let prJSON = """
        {
          "pull_requests": [
            {
              "id": "pr-1",
              "provider": "github",
              "repo_owner": "acme",
              "repo_name": "private-app",
              "number": 42,
              "title": "Fix race condition",
              "state": "open",
              "html_url": "https://github.com/acme/private-app/pull/42",
              "checks_rollup": "success"
            }
          ]
        }
        """

        // Case 1: Private repo without GitHub PAT -> 404 from GitHub -> graceful PR fallback
        let fallbackTransport = MockHTTPTransport { request in
            if request.url?.host == "api.github.com" {
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github.v3.diff")
                return (Data(#"{"message":"Not Found"}"#.utf8), Self.makeHTTPResponse(url: request.url!, statusCode: 404))
            }
            return (Data(prJSON.utf8), Self.makeHTTPResponse(url: request.url!, statusCode: 200))
        }
        let fallbackClient = MulticaAPIClient(authManager: auth, transport: fallbackTransport)
        let fallback = try await fallbackClient.fetchIssueDiff(forIssueId: "iss-1", in: "issue:iss-1")
        XCTAssertTrue(fallback.files.isEmpty)
        XCTAssertEqual(fallback.pullRequests.count, 1)
        XCTAssertEqual(fallback.pullRequests[0].displayReference, "acme/private-app#42")
        XCTAssertNotNil(fallback.fallbackNotice)

        // Case 2: With optional GitHub PAT in Keychain -> sends Bearer PAT and parses unified diff
        try await auth.saveGitHubToken("ghp_optional_readonly_token")
        let sampleDiff = """
        diff --git a/Sources/App.swift b/Sources/App.swift
        --- a/Sources/App.swift
        +++ b/Sources/App.swift
        @@ -1,2 +1,3 @@
         let a = 1
        -let b = 2
        +let b = 3
        +let c = 4
        """
        let patTransport = MockHTTPTransport { request in
            if request.url?.host == "api.github.com" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer ghp_optional_readonly_token")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github.v3.diff")
                return (Data(sampleDiff.utf8), Self.makeHTTPResponse(url: request.url!, statusCode: 200, headers: ["Content-Type": "text/plain"]))
            }
            return (Data(prJSON.utf8), Self.makeHTTPResponse(url: request.url!, statusCode: 200))
        }
        let patClient = MulticaAPIClient(authManager: auth, transport: patTransport)
        let loaded = try await patClient.fetchIssueDiff(forIssueId: "iss-1", in: "issue:iss-1")
        XCTAssertNil(loaded.fallbackNotice)
        XCTAssertEqual(loaded.files.map(\.path), ["Sources/App.swift"])
        XCTAssertEqual(loaded.pullRequests.count, 1)
    }

    func testMakeWebSocketConnectionRequestNeverPutsTokenInQuery() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-uuid", workspaceSlug: "my-team")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_super_secret")

        let client = MulticaAPIClient(authManager: auth)
        let (request, token) = try await client.makeWebSocketConnectionRequest()

        let urlString = try XCTUnwrap(request.url?.absoluteString)
        XCTAssertTrue(urlString.hasPrefix("wss://api.multica.ai/ws?"))
        XCTAssertTrue(urlString.contains("workspace_slug=my-team"))
        XCTAssertFalse(urlString.contains("mul_super_secret"), "Token MUST NEVER appear in WebSocket URL query")
        XCTAssertFalse(urlString.contains("token="))
        XCTAssertEqual(token, "mul_super_secret")
    }

    func testStructuredHTTPErrorMappingAndMissingToken() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-err")
        let authNoToken = AuthManager.inMemory(profiles: [profile])
        let noopTransport = MockHTTPTransport { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        let noTokenClient = MulticaAPIClient(authManager: authNoToken, transport: noopTransport)
        do {
            _ = try await noTokenClient.fetchAgents()
            XCTFail("Expected missingToken error")
        } catch let error as MulticaAPIError {
            XCTAssertEqual(error, .missingToken)
        }

        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "valid-token")

        let transport = MockHTTPTransport { request in
            let url = request.url!
            return (
                Data(#"{"error":{"code":"invalid_token","message":"Token expired"}}"#.utf8),
                Self.makeHTTPResponse(url: url, statusCode: 401)
            )
        }
        let client = MulticaAPIClient(authManager: auth, transport: transport)

        do {
            _ = try await client.fetchAgents()
            XCTFail("Expected unauthorized")
        } catch let error as MulticaAPIError {
            XCTAssertEqual(error, .unauthorized(message: "Token expired"))
        }

        await transport.setHandler { request in
            let url = request.url!
            return (
                Data(#"{"message":"Slow down"}"#.utf8),
                Self.makeHTTPResponse(url: url, statusCode: 429, headers: ["Retry-After": "12"])
            )
        }
        do {
            _ = try await client.fetchRuntimes()
            XCTFail("Expected rateLimited")
        } catch let error as MulticaAPIError {
            XCTAssertEqual(error, .rateLimited(retryAfterSeconds: 12, message: "Slow down"))
        }

        await transport.setHandler { request in
            let url = request.url!
            return (
                Data(#"{"code":"db_unavailable","message":"Database offline"}"#.utf8),
                Self.makeHTTPResponse(url: url, statusCode: 503)
            )
        }
        do {
            _ = try await client.fetchThreads()
            XCTFail("Expected serverError")
        } catch let error as MulticaAPIError {
            XCTAssertEqual(error, .serverError(statusCode: 503, code: "db_unavailable", message: "Database offline"))
        }
    }

    func testLiveContractShapesIssueStatusesPullRequestsActiveQueryAndTaskLogs() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-live", workspaceSlug: "sample-org")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_synthetic_test")

        let transport = MockHTTPTransport { request in
            let url = request.url!
            switch url.path {
            case "/api/issue-statuses":
                let json = """
                {
                  "categories": ["backlog", "todo", "in_progress", "in_review", "blocked", "done", "cancelled"],
                  "statuses": [
                    {"id": "s-1", "key": "in_progress", "name": "In Progress", "category": "in_progress", "is_system": true},
                    {"id": "s-2", "key": "in_review", "name": "In Review", "category": "in_review", "is_system": true},
                    {"id": "s-3", "key": "shipped", "name": "Shipped", "category": "done", "is_system": false},
                    {"id": "s-4", "key": "dropped", "name": "Dropped", "category": "cancelled", "is_system": false}
                  ],
                  "total": 4
                }
                """
                return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))

            case "/api/issues/iss-live/pull-requests":
                let json = """
                {
                  "auto_complete": {
                    "issue_disabled": false,
                    "pull_request_ids": [],
                    "state": "idle",
                    "target_status": "done",
                    "workspace_enabled": true
                  },
                  "pull_requests": [
                    {
                      "id": "pr-live-1",
                      "provider": "github",
                      "repo_owner": "example-org",
                      "repo_name": "demo-repo",
                      "number": 101,
                      "title": "Synthetic PR",
                      "state": "merged",
                      "html_url": "https://github.com/example-org/demo-repo/pull/101",
                      "branch": "feat/demo",
                      "mergeable": "unknown",
                      "mergeable_state": "clean",
                      "merge_state_status": "unknown",
                      "checks_rollup": null,
                      "checks_conclusion": "success",
                      "checks_total": 0,
                      "checks_passed": 0,
                      "checks_failed": 0,
                      "checks_running": 0,
                      "additions": 12,
                      "deletions": 4,
                      "changed_files": 2
                    },
                    {
                      "id": "pr-live-2",
                      "provider": "github",
                      "repo_owner": "example-org",
                      "repo_name": "demo-repo",
                      "number": 102,
                      "title": "Conflicting PR",
                      "state": "open",
                      "mergeable": "conflicting",
                      "checks_conclusion": "failure"
                    }
                  ]
                }
                """
                return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))

            case "/api/agents":
                return (Data(#"[{"id":"ag-1","name":"Worker","status":"idle"}]"#.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))

            case "/api/chat/sessions":
                let json = """
                [
                  {
                    "id": "sess-live",
                    "agent_id": "ag-1",
                    "title": "Daily Check",
                    "status": "active",
                    "unread_count": 0,
                    "created_at": "2026-12-05T07:00:00Z",
                    "updated_at": "2026-12-05T07:30:00Z",
                    "last_message": {
                      "role": "assistant",
                      "content": "Ready",
                      "created_at": "2026-12-05T09:00:00Z"
                    }
                  }
                ]
                """
                return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))

            case "/api/issues":
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let statusParam = query.first(where: { $0.name == "status" })?.value ?? ""
                XCTAssertTrue(statusParam.contains("in_review"))
                XCTAssertTrue(statusParam.contains("in_progress"))
                XCTAssertTrue(statusParam.contains("blocked"))
                let json = """
                {
                  "issues": [
                    {
                      "id": "iss-live",
                      "identifier": "EX-12",
                      "title": "Active review issue",
                      "status": "in_review",
                      "assignee_id": "ag-1",
                      "updated_at": "2026-12-05T08:00:00Z"
                    }
                  ],
                  "total": 1
                }
                """
                return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))

            case "/api/chat/sessions/sess-live/messages":
                let json = """
                [
                  {
                    "id": "m-1",
                    "chat_session_id": "sess-live",
                    "role": "assistant",
                    "content": "Done",
                    "created_at": "2026-12-05T09:00:00Z"
                  }
                ]
                """
                return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))

            case "/api/chat/sessions/sess-live/pending-task":
                let json = """
                {
                  "can_supplement": true,
                  "supports_queue": true,
                  "task": {
                    "id": "t-live",
                    "agent_id": "ag-1",
                    "status": "running",
                    "error": null,
                    "created_at": "2026-12-05T09:01:00Z"
                  }
                }
                """
                return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))

            case "/api/tasks/t-live/messages":
                let json = """
                [
                  {
                    "call_id": "call-1",
                    "seq": 1,
                    "type": "tool_use",
                    "tool": "bash",
                    "input": {"text": "swift test"},
                    "created_at": "2026-12-05T09:01:02Z"
                  }
                ]
                """
                return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))

            case "/api/app-requests":
                return (
                    Data(#"{"code":"apps_not_configured","error":"Connected apps disabled"}"#.utf8),
                    Self.makeHTTPResponse(url: url, statusCode: 403)
                )

            case "/api/issues/iss-live":
                return (Data(#"{"id":"iss-live"}"#.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))

            default:
                XCTFail("Unexpected path: \(url.path)")
                return (Data("[]".utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
            }
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)

        // 1. Issue statuses wrapped envelope with `key` instead of `slug`
        let statuses = try await client.fetchIssueStatuses(forceRefresh: true)
        XCTAssertEqual(statuses.map(\.slug), ["in_progress", "in_review", "shipped", "dropped"])

        // Approve resolves custom "shipped" slug via category == "done" alias for "completed"
        try await client.submitReviewDecision(.approved, for: "iss-live", in: "issue:iss-live", comment: nil)
        let rawPut = await transport.lastRequest()
        let putBody = try JSONSerialization.jsonObject(with: try XCTUnwrap(rawPut?.httpBody)) as? [String: Any]
        XCTAssertEqual(putBody?["status"] as? String, "shipped")

        // 2. Pull requests with object `auto_complete` + string `mergeable` + `checks_conclusion`
        let prs = try await client.fetchPullRequests(forIssueId: "iss-live")
        XCTAssertEqual(prs.count, 2)
        XCTAssertNil(prs[0].mergeable)
        XCTAssertEqual(prs[0].checksRollup, "success")
        XCTAssertEqual(prs[1].mergeable, false)
        XCTAssertEqual(prs[1].checksRollup, "failure")

        // 3. Dual-track threads queries active issue statuses + uses `last_message.created_at`
        let threads = try await client.fetchThreads()
        XCTAssertEqual(threads.count, 2)
        XCTAssertEqual(threads[0].id, "chat:sess-live")
        XCTAssertEqual(threads[1].id, "issue:iss-live")

        // 4. Direct chat messages + wrapped pending-task + task messages with `input.text` + 403 app-requests degradation
        let messages = try await client.fetchMessages(for: "chat:sess-live")
        XCTAssertEqual(messages.count, 2)
        if case .liveRunStatus(let runId, _, _, let logs, false) = messages[1].content {
            XCTAssertEqual(runId, "t-live")
            XCTAssertEqual(logs, ["[tool] bash: swift test"])
        } else {
            XCTFail("Expected liveRunStatus pill from wrapped pending-task")
        }

        // 5. WS pull_request:updated with `issue_ids` + string `mergeable`
        let wsFrame = """
        {
          "type": "pull_request:updated",
          "payload": {
            "issue_ids": ["iss-a", "iss-b"],
            "pull_request": {
              "id": "pr-ws-1",
              "provider": "github",
              "repo_owner": "example-org",
              "repo_name": "demo-repo",
              "number": 7,
              "title": "WS PR",
              "state": "open",
              "mergeable": "mergeable"
            }
          }
        }
        """
        let wsEvents = MulticaWebSocketEventDecoder.decodeEvents(from: wsFrame)
        XCTAssertEqual(wsEvents.count, 2)
        if case .pullRequestUpdated(let issId, let pr) = wsEvents[0] {
            XCTAssertEqual(issId, "iss-a")
            XCTAssertEqual(pr?.mergeable, true)
        } else {
            XCTFail("Expected pullRequestUpdated event")
        }

        // 6. POST /api/chat/sessions/{id}/messages flat response shape (`message_id`, `task_id`, `message_created_at`)
        await transport.setHandler { request in
            let url = request.url!
            let json = """
            {
              "message_id": "msg-flat-1",
              "task_id": "task-flat-1",
              "message_task_id": "task-flat-1",
              "queued": true,
              "supports_queue": true,
              "created_at": "2026-12-05T15:10:00Z",
              "message_created_at": "2026-12-05T15:10:00Z"
            }
            """
            return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 201))
        }
        let posted = try await client.postMessage(text: "Reply OK", in: "chat:sess-live")
        XCTAssertEqual(posted.runId, "task-flat-1")
        XCTAssertEqual(posted.message?.id, MulticaIdentifierNormalizer.uuid(from: "msg-flat-1"))
    }

    func testAgentAvatarMetadataAndDirectChatAndIssueCommentAuthorResolution() async throws {
        let agentId = "ag-ops-uuid"
        let profile = ServerProfile.cloud(workspaceId: "ws-auth", workspaceSlug: "ops")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_ops_auth")

        let transport = MockHTTPTransport { request in
            let url = request.url!
            let json: String
            switch url.path {
            case "/api/agents":
                json = """
                [
                  {
                    "id": "\(agentId)",
                    "name": "全栈开发运维",
                    "runtime_provider": "claude_code",
                    "model": "claude-sonnet-4",
                    "status": "idle",
                    "emoji": "🛠️",
                    "avatar_url": "https://cdn.example.com/agents/fullstack.png"
                  }
                ]
                """
            case "/api/chat/sessions":
                json = """
                [
                  {
                    "id": "sess-ops",
                    "agent_id": "\(agentId)",
                    "title": "运维对话",
                    "status": "active",
                    "updated_at": "2026-12-06T01:00:00Z"
                  }
                ]
                """
            case "/api/issues":
                json = #"{"issues":[],"total":0}"#
            case "/api/chat/sessions/sess-ops/messages":
                // Assistant message omits both `agent_id` and `sender_name`
                json = """
                [
                  {
                    "id": "cm-ops-1",
                    "chat_session_id": "sess-ops",
                    "role": "assistant",
                    "content": "服务健康检查正常。",
                    "created_at": "2026-12-06T01:00:05Z"
                  }
                ]
                """
            case "/api/chat/sessions/sess-ops/pending-task":
                json = ""
            case "/api/issues/iss-ops":
                json = """
                {
                  "id": "iss-ops",
                  "identifier": "OPS-1",
                  "title": "Check deploy",
                  "status": "in_progress",
                  "assignee_id": null,
                  "created_at": "2026-12-06T01:00:00Z",
                  "updated_at": "2026-12-06T01:00:10Z"
                }
                """
            case "/api/issues/iss-ops/comments":
                json = """
                [
                  {
                    "id": "cmt-ops-1",
                    "issue_id": "iss-ops",
                    "author_type": "agent",
                    "author_id": "\(agentId)",
                    "author_name": "Agent",
                    "content": "部署验证通过。",
                    "created_at": "2026-12-06T01:00:10Z"
                  }
                ]
                """
            case "/api/issues/iss-ops/task-runs", "/api/app-requests":
                json = "[]"
            default:
                json = "[]"
            }
            return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)
        let agents = try await client.fetchAgents()
        XCTAssertEqual(agents.count, 1)
        XCTAssertEqual(agents[0].avatarSymbol, "sparkles")
        XCTAssertEqual(agents[0].avatarEmoji, "🛠️")
        XCTAssertEqual(agents[0].avatarUrl, "https://cdn.example.com/agents/fullstack.png")

        // Populates session -> agent mapping
        _ = try await client.fetchThreads()

        let chatMessages = try await client.fetchMessages(for: "chat:sess-ops")
        XCTAssertEqual(chatMessages.count, 1)
        XCTAssertEqual(chatMessages[0].senderAgentId, agentId)
        XCTAssertEqual(chatMessages[0].senderName, "全栈开发运维")

        let issueMessages = try await client.fetchMessages(for: "issue:iss-ops")
        let agentComment = issueMessages.first {
            if case .agentText = $0.content { return true }
            return false
        }
        XCTAssertEqual(agentComment?.senderAgentId, agentId)
        XCTAssertEqual(agentComment?.senderName, "全栈开发运维")
    }

    func testFetchAgentsResolvesRelativeAvatarsEmojiMarkersAndProfileMetadata() async throws {
        let profile = ServerProfile.cloud(
            name: "Cloud",
            baseURL: URL(string: "https://api.multica.ai")!,
            workspaceId: "ws-meta",
            workspaceSlug: "team"
        )
        let auth = AuthManager.inMemory(
            profiles: [profile],
            tokens: [profile.keychainAccountKey: "mul_meta_token"]
        )

        let transport = MockHTTPTransport { request in
            let url = request.url!
            let json: String
            switch url.path {
            case "/api/agents":
                json = """
                [
                  {
                    "id": "agent-relative",
                    "name": "Mika",
                    "description": "Coordinates tasks and code reviews.",
                    "model": "claude-sonnet-4",
                    "thinking_level": "high",
                    "runtime_id": "rt-1",
                    "runtime_mode": "cloud",
                    "runtime_availability": "online",
                    "status": "idle",
                    "visibility": "workspace",
                    "avatar_url": "/api/avatars/sig123/workspaces/ws-meta/mika.png",
                    "owner_id": "user-42",
                    "skills": [
                      { "id": "s1", "name": "swift", "description": "", "enabled": true },
                      { "id": "s2", "name": "disabled-skill", "description": "", "enabled": false },
                      { "id": "s3", "name": "review", "description": "" }
                    ]
                  },
                  {
                    "id": "agent-emoji",
                    "name": "Fox Bot",
                    "model": "gpt-5-codex",
                    "runtime_id": "rt-2",
                    "status": "working",
                    "avatar_url": "emoji:🦊",
                    "skills": ["postgres", "migrations"]
                  },
                  {
                    "id": "agent-image-url",
                    "name": "Image Bot",
                    "status": "idle",
                    "image_url": "//static.multica.ai/avatars/bot.webp"
                  },
                  {
                    "id": "agent-data-uri",
                    "name": "Inline Bot",
                    "status": "idle",
                    "avatar": "data:image/png;base64,iVBORw0KGgo="
                  }
                ]
                """
            case "/api/workspaces/ws-meta/members":
                json = """
                [
                  {
                    "id": "mem-1",
                    "user_id": "user-42",
                    "name": "Alex Chen"
                  }
                ]
                """
            default:
                json = "[]"
            }
            return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)
        let agents = try await client.fetchAgents()
        XCTAssertEqual(agents.count, 4)

        let mika = try XCTUnwrap(agents.first { $0.id == "agent-relative" })
        XCTAssertEqual(mika.avatarUrl, "https://api.multica.ai/api/avatars/sig123/workspaces/ws-meta/mika.png")
        XCTAssertNil(mika.avatarEmoji)
        XCTAssertEqual(mika.descriptionText, "Coordinates tasks and code reviews.")
        XCTAssertEqual(mika.thinkingLevel, "high")
        XCTAssertEqual(mika.runtimeMode, "cloud")
        XCTAssertEqual(mika.runtimeAvailability, "online")
        XCTAssertEqual(mika.visibility, "workspace")
        XCTAssertEqual(mika.skills, ["swift", "review"])
        XCTAssertEqual(mika.ownerId, "user-42")
        XCTAssertEqual(mika.ownerName, "Alex Chen")

        let fox = try XCTUnwrap(agents.first { $0.id == "agent-emoji" })
        XCTAssertNil(fox.avatarUrl)
        XCTAssertEqual(fox.avatarEmoji, "🦊")
        XCTAssertEqual(fox.skills, ["postgres", "migrations"])

        let imgBot = try XCTUnwrap(agents.first { $0.id == "agent-image-url" })
        XCTAssertEqual(imgBot.avatarUrl, "https://static.multica.ai/avatars/bot.webp")

        let inlineBot = try XCTUnwrap(agents.first { $0.id == "agent-data-uri" })
        XCTAssertEqual(inlineBot.avatarUrl, "data:image/png;base64,iVBORw0KGgo=")
    }

    func testResolveAvatarAvoidsDoublingAPIPathPrefixOnSelfHostedBaseURL() {
        let resolved = AgentContact.resolveAvatar(
            urlCandidates: ["/api/avatars/sig/key.png"],
            baseURL: URL(string: "https://self.example.com/api")!
        )
        XCTAssertEqual(resolved.avatarUrl, "https://self.example.com/api/avatars/sig/key.png")
        XCTAssertNil(resolved.avatarEmoji)
    }

    func testInReviewIssueSummaryIsConciseWithoutDuplicatedFooterBoilerplate() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-rev", workspaceSlug: "rev")
        let auth = AuthManager.inMemory(
            profiles: [profile],
            tokens: [profile.keychainAccountKey: "mul_rev"]
        )
        let transport = MockHTTPTransport { request in
            let url = request.url!
            let json: String
            switch url.path {
            case "/api/issues/iss-rev":
                json = """
                {
                  "id": "iss-rev",
                  "identifier": "MUL-101",
                  "title": "Tighten review copy",
                  "status": "in_review",
                  "updated_at": "2026-12-06T06:00:00Z"
                }
                """
            case "/api/issues/iss-rev/pull-requests":
                json = """
                [
                  {
                    "id": "pr-1",
                    "provider": "github",
                    "repo_owner": "acme",
                    "repo_name": "app",
                    "number": 101,
                    "title": "Tighten review copy",
                    "state": "open",
                    "checks_rollup": "success",
                    "changed_files": 2,
                    "additions": 20,
                    "deletions": 8
                  }
                ]
                """
            default:
                json = "[]"
            }
            return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)
        let messages = try await client.fetchMessages(for: "issue:iss-rev")
        let reviewItem = try XCTUnwrap(messages.first {
            if case .reviewGate = $0.content { return true }
            return false
        })
        if case .reviewGate(_, _, _, _, _, let summary, _) = reviewItem.content {
            XCTAssertTrue(summary.contains("acme/app#101"))
            XCTAssertFalse(summary.contains("不会自动合并"))
            XCTAssertFalse(summary.contains("标记为 Done"))
        } else {
            XCTFail("Expected reviewGate item")
        }
    }

    func testDirectChatMessagesDecodeQuickActionsAndWakeupDivider() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-qa", workspaceSlug: "acme")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_token")

        let transport = MockHTTPTransport { request in
            let url = try XCTUnwrap(request.url)
            let json: String
            switch url.path {
            case "/api/agents":
                json = #"[{"id":"ag-mika","name":"Mika","status":"idle"}]"#
            case "/api/chat/sessions/sess-qa/messages":
                json = """
                [
                  {
                    "id": "m-1",
                    "chat_session_id": "sess-qa",
                    "role": "assistant",
                    "content": "CI 检查已开启。",
                    "task_id": "task-1",
                    "message_kind": "message",
                    "quick_actions": [
                      {"label": "查看日志", "prompt": "请展示完整日志", "primary": true},
                      {"label": "稍后再看", "prompt": ""}
                    ],
                    "created_at": "2026-12-07T01:00:00Z"
                  },
                  {
                    "id": "m-wk-input",
                    "chat_session_id": "sess-qa",
                    "role": "user",
                    "content": "",
                    "task_id": "task-2",
                    "message_kind": "wakeup",
                    "wakeup_id": "wk-100",
                    "created_at": "2026-12-07T01:05:00Z"
                  },
                  {
                    "id": "m-2",
                    "chat_session_id": "sess-qa",
                    "role": "assistant",
                    "content": "回调汇报：构建已绿。",
                    "task_id": "task-2",
                    "message_kind": "message",
                    "created_at": "2026-12-07T01:05:10Z"
                  }
                ]
                """
            case "/api/chat/sessions/sess-qa/pending-task":
                json = "{}"
            default:
                json = "[]"
            }
            return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)
        let messages = try await client.fetchMessages(for: "chat:sess-qa")
        XCTAssertEqual(messages.count, 4)

        // 1. Assistant message preserves `quick_actions`, `task_id`, `message_kind`, and defaults empty prompt to label.
        XCTAssertEqual(messages[0].taskId, "task-1")
        XCTAssertEqual(messages[0].messageKind, .message)
        XCTAssertEqual(messages[0].quickActions?.count, 2)
        XCTAssertEqual(messages[0].quickActions?[0].label, "查看日志")
        XCTAssertEqual(messages[0].quickActions?[0].prompt, "请展示完整日志")
        XCTAssertEqual(messages[0].quickActions?[0].primary, true)
        XCTAssertEqual(messages[0].quickActions?[1].prompt, "稍后再看")

        // 2. `message_kind == "wakeup"` becomes `.wakeupDivider`, NOT an empty `.userPrompt`.
        if case .wakeupDivider(let wakeupId, _) = messages[1].content {
            XCTAssertEqual(wakeupId, "wk-100")
            XCTAssertEqual(messages[1].messageKind, .wakeup)
            XCTAssertEqual(messages[1].taskId, "task-2")
        } else {
            XCTFail("Expected .wakeupDivider for message_kind == wakeup, got \(messages[1].content)")
        }

        // 3. Completed run pill is restored ahead of the callback report, then the assistant text follows.
        if case .liveRunStatus(let runId, _, _, _, true) = messages[2].content {
            XCTAssertEqual(runId, "task-2")
        } else {
            XCTFail("Expected completed run pill for the latest finished task")
        }
        if case .agentText(let md, false) = messages[3].content {
            XCTAssertEqual(md, "回调汇报：构建已绿。")
        } else {
            XCTFail("Expected assistant callback report")
        }
    }

    func testFetchCancelRetryChatWakeupsAnd404Fallback() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-wk", workspaceSlug: "acme")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_token")

        final class RequestRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var calls: [(String, String)] = []
            func record(_ method: String, _ path: String) {
                lock.lock()
                calls.append((method, path))
                lock.unlock()
            }
        }
        let recorder = RequestRecorder()

        let transport = MockHTTPTransport { request in
            let url = try XCTUnwrap(request.url)
            let method = request.httpMethod ?? "GET"
            recorder.record(method, url.path)

            switch (method, url.path) {
            case ("GET", "/api/chat/sessions/sess-ok/wakeups"):
                let json = """
                [
                  {
                    "id": "wk-1",
                    "chat_session_id": "sess-ok",
                    "agent_id": "ag-mika",
                    "title": "CI 状态巡检",
                    "instruction": "检查 GitHub Actions 状态",
                    "kind": "check",
                    "interval_seconds": 600,
                    "expires_at": "2026-12-07T06:00:00Z",
                    "status": "active",
                    "check_count": 3,
                    "last_check_note": "仍在运行",
                    "source_message_id": "m-1",
                    "source_task_id": "task-1",
                    "created_at": "2026-12-07T01:00:00Z",
                    "updated_at": "2026-12-07T01:30:00Z"
                  }
                ]
                """
                return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
            case ("GET", "/api/chat/sessions/sess-old/wakeups"):
                return (Data(#"{"error":"not found"}"#.utf8), Self.makeHTTPResponse(url: url, statusCode: 404))
            case ("POST", "/api/chat/sessions/sess-ok/wakeups/wk-1/cancel"),
                 ("POST", "/api/chat/sessions/sess-ok/wakeups/wk-1/retry"):
                return (Data(), Self.makeHTTPResponse(url: url, statusCode: 204))
            default:
                return (Data("[]".utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
            }
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)

        // 1. 200 decodes full ChatWakeupItem
        let wakeups = try await client.fetchChatWakeups(for: "chat:sess-ok")
        XCTAssertEqual(wakeups.count, 1)
        XCTAssertEqual(wakeups[0].id, "wk-1")
        XCTAssertEqual(wakeups[0].title, "CI 状态巡检")
        XCTAssertEqual(wakeups[0].kind, .check)
        XCTAssertEqual(wakeups[0].status, .active)
        XCTAssertEqual(wakeups[0].intervalSeconds, 600)
        XCTAssertEqual(wakeups[0].checkCount, 3)
        XCTAssertEqual(wakeups[0].lastCheckNote, "仍在运行")
        XCTAssertEqual(wakeups[0].sourceMessageId, "m-1")
        XCTAssertEqual(wakeups[0].sourceTaskId, "task-1")
        XCTAssertTrue(wakeups[0].scheduleSummary().contains("每 10 分钟检查"))
        XCTAssertTrue(wakeups[0].scheduleSummary().contains("已查 3 次"))

        // 2. 404 on older backend degrades cleanly to []
        let emptyWakeups = try await client.fetchChatWakeups(for: "chat:sess-old")
        XCTAssertTrue(emptyWakeups.isEmpty)

        // 3. Issue thread returns [] without issuing any network call
        let issueWakeups = try await client.fetchChatWakeups(for: "issue:iss-1")
        XCTAssertTrue(issueWakeups.isEmpty)

        // 4. Cancel & retry POST to exact Multica routes
        try await client.cancelChatWakeup(wakeupId: "wk-1", in: "chat:sess-ok")
        try await client.retryChatWakeup(wakeupId: "wk-1", in: "chat:sess-ok")
        XCTAssertTrue(recorder.calls.contains { $0.0 == "POST" && $0.1 == "/api/chat/sessions/sess-ok/wakeups/wk-1/cancel" })
        XCTAssertTrue(recorder.calls.contains { $0.0 == "POST" && $0.1 == "/api/chat/sessions/sess-ok/wakeups/wk-1/retry" })
    }

    func testDirectChatReloadRebuildsCompletedRunPillAndIssueLookupAcceptsIdentifier() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-live", workspaceSlug: "sample-org")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_synthetic_test")

        let transport = MockHTTPTransport { request in
            let url = request.url!
            switch url.path {
            case "/api/agents":
                return (Data(#"[{"id":"ag-1","name":"Mika","status":"idle"}]"#.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
            case "/api/chat/sessions/sess-done/messages":
                let json = """
                [
                  {"id":"m-user","role":"user","content":"看一下状态","task_id":"task-done","created_at":"2026-12-05T09:00:00Z"},
                  {"id":"m-agent","role":"assistant","agent_id":"ag-1","content":"已完成","task_id":"task-done","created_at":"2026-12-05T09:00:32Z"}
                ]
                """
                return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
            case "/api/chat/sessions/sess-done/pending-task":
                return (Data(#"{"task":null}"#.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
            case "/api/tasks/task-done/messages":
                return (Data(#"[{"type":"tool_use","tool":"bash","input":{"text":"swift test"}}]"#.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
            case "/api/app-requests":
                return (Data("[]".utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
            case "/api/issues/ACM-1194":
                let json = """
                {"id":"iss-1194","identifier":"ACM-1194","title":"Pigi 收尾","status":"done","created_at":"2026-12-01T00:00:00Z","updated_at":"2026-12-19T10:48:00Z"}
                """
                return (Data(json.utf8), Self.makeHTTPResponse(url: url, statusCode: 200))
            default:
                XCTFail("Unexpected path: \(url.path)")
                return (Data("[]".utf8), Self.makeHTTPResponse(url: url, statusCode: 404))
            }
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)
        let messages = try await client.fetchMessages(for: "chat:sess-done")
        let pill = try XCTUnwrap(messages.compactMap { item -> (String, Int, Bool)? in
            if case .liveRunStatus(let runId, _, let elapsed, _, let completed) = item.content {
                return (runId, elapsed, completed)
            }
            return nil
        }.first)
        XCTAssertEqual(pill.0, "task-done")
        XCTAssertEqual(pill.1, 32)
        XCTAssertTrue(pill.2)

        let issue = try await client.fetchIssueThread(identifierOrId: "ACM-1194")
        XCTAssertEqual(issue?.id, "issue:iss-1194")
        XCTAssertEqual(issue?.issueIdentifier, "ACM-1194")
        XCTAssertEqual(issue?.title, "Pigi 收尾")
    }
}
