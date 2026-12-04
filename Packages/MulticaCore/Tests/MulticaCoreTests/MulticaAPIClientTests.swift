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

    func testCloudAndSelfHostedBaseURLSwitchingAndHeaders() async throws {
        let cloudProfile = ServerProfile.cloud(
            name: "Cloud",
            baseURL: URL(string: "https://cloud.multica.dev")!,
            workspaceId: "ws-cloud"
        )
        let selfHostedProfile = ServerProfile.selfHosted(
            name: "Self-Hosted",
            baseURL: URL(string: "https://corp.example.com/multica")!,
            workspaceId: "ws-corp"
        )

        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(cloudProfile, token: "cloud-bearer-token")
        try await auth.upsertProfile(selfHostedProfile, token: "corp-bearer-token")

        let transport = MockHTTPTransport { request in
            let url = request.url!
            let payload = Data(#"{"agents":[]}"#.utf8)
            return (
                payload,
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)

        _ = try await client.fetchAgents()
        let rawFirstReq = await transport.lastRequest()
        let firstReq = try XCTUnwrap(rawFirstReq)
        XCTAssertEqual(firstReq.url?.absoluteString, "https://cloud.multica.dev/api/v1/agents?workspace_id=ws-cloud")
        XCTAssertEqual(firstReq.value(forHTTPHeaderField: "Authorization"), "Bearer cloud-bearer-token")
        XCTAssertEqual(firstReq.value(forHTTPHeaderField: "X-Workspace-Id"), "ws-cloud")
        XCTAssertEqual(firstReq.value(forHTTPHeaderField: "Accept"), "application/json")

        // Switch active profile to self-hosted subpath instance.
        _ = try await auth.selectActiveProfile(id: selfHostedProfile.id)

        _ = try await client.fetchAgents()
        let rawSecondReq = await transport.lastRequest()
        let secondReq = try XCTUnwrap(rawSecondReq)
        XCTAssertEqual(secondReq.url?.absoluteString, "https://corp.example.com/multica/api/v1/agents?workspace_id=ws-corp")
        XCTAssertEqual(secondReq.value(forHTTPHeaderField: "Authorization"), "Bearer corp-bearer-token")
        XCTAssertEqual(secondReq.value(forHTTPHeaderField: "X-Workspace-Id"), "ws-corp")
    }

    func testFetchAgentsRuntimesThreadsAndWireMessagesDecoding() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-demo")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "demo-token")

        let transport = MockHTTPTransport { request in
            let url = request.url!
            let path = url.path
            let json: String
            switch path {
            case "/api/v1/agents":
                json = """
                {
                  "agents": [
                    {
                      "id": "agent-1",
                      "name": "Lead Bot",
                      "role": "claude",
                      "model": "claude-sonnet-4",
                      "runtime_id": "rt-1",
                      "status": "waiting_review"
                    }
                  ]
                }
                """
            case "/api/v1/runtimes":
                json = """
                {
                  "data": [
                    {
                      "id": "rt-1",
                      "hostname": "runner-01",
                      "os": "Linux",
                      "status": "degraded",
                      "active_run_count": 2,
                      "max_concurrency": 4
                    }
                  ]
                }
                """
            case "/api/v1/threads":
                json = """
                [
                  {
                    "id": "thread-1",
                    "title": "Lead Bot",
                    "is_group": false,
                    "participants": [
                      {
                        "id": "agent-1",
                        "name": "Lead Bot",
                        "role": "claude",
                        "model": "claude-sonnet-4",
                        "runtime_id": "rt-1",
                        "status": "running"
                      }
                    ],
                    "active_issue_id": "ISS-42",
                    "unread_count": 3,
                    "last_activity_at": "2026-12-04T07:00:00.123Z"
                  }
                ]
                """
            case "/api/v1/threads/thread-1/messages":
                json = """
                {
                  "messages": [
                    {
                      "id": "msg-user-1",
                      "type": "user_prompt",
                      "created_at": "2026-12-04T07:00:00Z",
                      "text": "Fix timeout"
                    },
                    {
                      "id": "msg-agent-1",
                      "type": "agent_text",
                      "sender_agent_id": "agent-1",
                      "sender_name": "Lead Bot",
                      "markdown": "Working on it",
                      "is_streaming": false
                    },
                    {
                      "id": "msg-run-1",
                      "type": "live_run_status",
                      "run_id": "run-55",
                      "current_step": "swift test",
                      "elapsed_seconds": 12,
                      "logs": ["[exec] swift test"],
                      "is_completed": false
                    },
                    {
                      "id": "msg-review-1",
                      "type": "review_gate",
                      "issue_id": "ISS-42",
                      "title": "Fix timeout",
                      "files_changed": 2,
                      "additions": 40,
                      "deletions": 8,
                      "summary": "Added backoff",
                      "status": "in_review"
                    },
                    {
                      "id": "msg-blocker-1",
                      "type": "blocker_question",
                      "issue_id": "ISS-42",
                      "prompt": "Proceed?",
                      "options": ["Yes", "No"]
                    }
                  ]
                }
                """
            default:
                XCTFail("Unexpected path: \(path)")
                json = "{}"
            }
            return (
                Data(json.utf8),
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)

        let agents = try await client.fetchAgents()
        XCTAssertEqual(agents.count, 1)
        XCTAssertEqual(agents[0].status, .waitingReview)
        XCTAssertEqual(agents[0].avatarSymbol, "sparkles")

        let runtimes = try await client.fetchRuntimes()
        XCTAssertEqual(runtimes.count, 1)
        XCTAssertEqual(runtimes[0].status, .unstable)
        XCTAssertEqual(runtimes[0].activeRunCount, 2)

        let threads = try await client.fetchThreads()
        XCTAssertEqual(threads.count, 1)
        XCTAssertEqual(threads[0].activeIssueId, "ISS-42")
        XCTAssertEqual(threads[0].unreadCount, 3)

        let messages = try await client.fetchMessages(for: "thread-1")
        XCTAssertEqual(messages.count, 5)
        XCTAssertEqual(messages[0].id, MulticaIdentifierNormalizer.uuid(from: "msg-user-1"))

        if case .reviewGate(let issueId, _, let files, let add, let del, _, let status) = messages[3].content {
            XCTAssertEqual(issueId, "ISS-42")
            XCTAssertEqual(files, 2)
            XCTAssertEqual(add, 40)
            XCTAssertEqual(del, 8)
            XCTAssertEqual(status, .pending)
        } else {
            XCTFail("Expected reviewGate message")
        }

        if case .blockerQuestion(let issueId, let prompt, let options, let selected) = messages[4].content {
            XCTAssertEqual(issueId, "ISS-42")
            XCTAssertEqual(prompt, "Proceed?")
            XCTAssertEqual(options, ["Yes", "No"])
            XCTAssertNil(selected)
        } else {
            XCTFail("Expected blockerQuestion message")
        }
    }

    func testSendMessageSteerReviewActionsAndBlockerAnswer() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-ops")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "ops-token")

        let transport = MockHTTPTransport { request in
            let url = request.url!
            let responseJSON: String
            switch url.path {
            case "/api/v1/threads/thread-1/messages":
                responseJSON = """
                {
                  "thread_id": "thread-1",
                  "run_id": "run-100",
                  "agent_id": "agent-1"
                }
                """
            case "/api/v1/threads/thread-1/steer":
                responseJSON = """
                {
                  "thread_id": "thread-1",
                  "run_id": "run-100",
                  "accepted": true
                }
                """
            case "/api/v1/issues/ISS-99/review/approve":
                responseJSON = #"{"issue_id":"ISS-99","decision":"approved"}"#
            case "/api/v1/issues/ISS-99/review/reject":
                responseJSON = #"{"issue_id":"ISS-99","decision":"rejected"}"#
            case "/api/v1/issues/ISS-99/review/request-changes":
                responseJSON = #"{"issue_id":"ISS-99","decision":"changes_requested"}"#
            case "/api/v1/issues/ISS-99/blocker/answer":
                responseJSON = #"{"issue_id":"ISS-99","selected_option":"Use CONCURRENTLY","accepted":true}"#
            default:
                XCTFail("Unexpected endpoint: \(url.path)")
                responseJSON = "{}"
            }
            return (
                Data(responseJSON.utf8),
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)

        let sendStream = try await client.sendMessage(
            text: "Build rate limiter",
            attachments: [URL(string: "https://example.com/spec.png")!],
            in: "thread-1"
        )
        var updates: [ChatStreamUpdate] = []
        for await update in sendStream {
            updates.append(update)
        }
        XCTAssertEqual(updates, [.agentStatusChanged(agentId: "agent-1", status: .running)])

        let rawSendReq = await transport.lastRequest()
        let sendReq = try XCTUnwrap(rawSendReq)
        XCTAssertEqual(sendReq.httpMethod, "POST")
        let sendBody = try JSONSerialization.jsonObject(with: try XCTUnwrap(sendReq.httpBody)) as? [String: Any]
        XCTAssertEqual(sendBody?["text"] as? String, "Build rate limiter")
        XCTAssertEqual(sendBody?["workspace_id"] as? String, "ws-ops")

        let steerResp = try await client.steer(
            message: "Use token bucket algorithm",
            in: "thread-1",
            runId: "run-100"
        )
        XCTAssertTrue(steerResp.accepted)
        XCTAssertEqual(steerResp.runId, "run-100")
        let rawSteerReq = await transport.lastRequest()
        let steerReq = try XCTUnwrap(rawSteerReq)
        let steerBody = try JSONSerialization.jsonObject(with: try XCTUnwrap(steerReq.httpBody)) as? [String: Any]
        XCTAssertEqual(steerBody?["message"] as? String, "Use token bucket algorithm")
        XCTAssertEqual(steerBody?["run_id"] as? String, "run-100")

        let approveResp = try await client.approveReviewGate(issueId: "ISS-99", in: "thread-1")
        XCTAssertEqual(approveResp.decision, .approved)

        let rejectResp = try await client.rejectReviewGate(issueId: "ISS-99", in: "thread-1", reason: "Needs refactor")
        XCTAssertEqual(rejectResp.decision, .rejected)

        try await client.submitReviewDecision(.changesRequested, for: "ISS-99", in: "thread-1", comment: "Add tests")
        let rawChangesReq = await transport.lastRequest()
        let changesReq = try XCTUnwrap(rawChangesReq)
        XCTAssertTrue(changesReq.url?.path.hasSuffix("/issues/ISS-99/review/request-changes") == true)

        let blockerResp = try await client.answerBlockerQuestion(
            option: "Use CONCURRENTLY",
            for: "ISS-99",
            in: "thread-1"
        )
        XCTAssertEqual(blockerResp.selectedOption, "Use CONCURRENTLY")
        XCTAssertTrue(blockerResp.accepted)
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

    func testMakeEventStreamRequestIncludesSSEHeadersAndLastEventId() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-sse")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "sse-token")

        let client = MulticaAPIClient(authManager: auth)
        let request = try await client.makeEventStreamRequest(
            lastEventId: "evt-42",
            threadId: "thread-lead"
        )

        XCTAssertEqual(
            request.url?.absoluteString,
            "https://cloud.multica.dev/api/v1/events/stream?workspace_id=ws-sse&thread_id=thread-lead"
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sse-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Workspace-Id"), "ws-sse")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Last-Event-ID"), "evt-42")
    }
}
