import Foundation
import XCTest
@testable import MulticaCore

final class WebhookTests: XCTestCase {

    // MARK: - 1. Config Persistence, Token Reset & History Capping

    @MainActor
    func testPersistentWebhookConfigStoreRoundTripTokenResetAndTriggerHistoryLimit() throws {
        let suiteName = "multica.tests.webhook.\(UUID().uuidString)"
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("multica-webhook-tests-\(UUID().uuidString)", isDirectory: true)
        defer {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let persistence = PersistentWebhookConfigStore(
            suiteName: suiteName,
            directoryURL: tempDir
        )
        let store = WebhookStore(persistence: persistence, allowsLocalServer: false)

        // Default receiver settings
        XCTAssertEqual(store.receiverSettings.port, WebhookReceiverSettings.defaultPort)
        XCTAssertEqual(store.receiverSettings.baseURLString, "http://127.0.0.1:18765")

        // Create per-session config for a Direct Chat thread
        let thread = ChatThread(
            id: "chat:sess-alpha",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: []
        )
        let created = store.ensureConfig(for: thread)
        XCTAssertEqual(created.sessionId, "sess-alpha")
        XCTAssertEqual(created.threadId, "chat:sess-alpha")
        XCTAssertEqual(created.endpointPath, "/webhooks/chat/sess-alpha")
        XCTAssertFalse(created.enabled)
        XCTAssertTrue(created.token.hasPrefix("whk_"))
        XCTAssertGreaterThanOrEqual(created.token.count, 40)

        // Enable & update receiver settings
        store.setSessionEnabled(true, for: thread)
        store.setReceiverPort(19876)
        store.setReceiverEnabled(true)

        // Reset token generates a brand new secret immediately
        let oldToken = created.token
        let newToken = store.resetToken(for: thread).token
        XCTAssertNotEqual(oldToken, newToken)
        XCTAssertTrue(newToken.hasPrefix("whk_"))

        // Record 25 triggers -> capped to latest 20
        for idx in 1...25 {
            store.recordTrigger(
                WebhookTriggerRecord(
                    source: "Generic",
                    eventType: "event_\(idx)",
                    statusCode: 202,
                    succeeded: true,
                    summary: "Trigger #\(idx)"
                ),
                forSessionId: "sess-alpha"
            )
        }
        XCTAssertEqual(store.config(forSessionId: "sess-alpha")?.recentTriggers.count, SessionWebhookConfig.maxRecentTriggers)
        XCTAssertEqual(store.config(forSessionId: "sess-alpha")?.recentTriggers.first?.summary, "Trigger #25")

        // Reload into a brand new WebhookStore instance -> state survives restart
        let reloaded = WebhookStore(persistence: persistence, allowsLocalServer: false)
        XCTAssertEqual(reloaded.receiverSettings.port, 19876)
        XCTAssertTrue(reloaded.receiverSettings.isEnabled)
        let reloadedConfig = try XCTUnwrap(reloaded.config(forSessionId: "sess-alpha"))
        XCTAssertTrue(reloadedConfig.enabled)
        XCTAssertEqual(reloadedConfig.token, newToken)
        XCTAssertEqual(reloadedConfig.recentTriggers.count, SessionWebhookConfig.maxRecentTriggers)
        XCTAssertEqual(reloadedConfig.recentTriggers.first?.summary, "Trigger #25")
        XCTAssertEqual(
            reloadedConfig.endpointURL(port: 19876),
            "http://127.0.0.1:19876/webhooks/chat/sess-alpha"
        )
    }

    // MARK: - 2. Payload Parser & Envelope Round-Trip

    func testWebhookPayloadParserExplicitMessageAndPromptFields() throws {
        let msgBody = Data(#"{"message":"Deploy hotfix v2.4.1 immediately","source":"ReleaseBot","event":"deploy"}"#.utf8)
        let parsedMessage = try WebhookPayloadParser.parse(body: msgBody, headers: [:])
        XCTAssertEqual(parsedMessage.source, "ReleaseBot")
        XCTAssertEqual(parsedMessage.eventType, "deploy")
        XCTAssertEqual(parsedMessage.summary, "Deploy hotfix v2.4.1 immediately")
        XCTAssertEqual(parsedMessage.explicitMessage, "Deploy hotfix v2.4.1 immediately")

        let promptBody = Data(#"{"prompt":"Review nightly benchmark regression","title":"Nightly Bench"}"#.utf8)
        let parsedPrompt = try WebhookPayloadParser.parse(body: promptBody, headers: [:])
        XCTAssertTrue(parsedPrompt.summary.contains("Nightly Bench"))
        XCTAssertTrue(parsedPrompt.summary.contains("Review nightly benchmark regression"))
        XCTAssertEqual(parsedPrompt.explicitMessage, "Review nightly benchmark regression")
    }

    func testWebhookPayloadParserGitHubSentryVercelAndGeneric() throws {
        // 1. GitHub pull_request
        let ghBody = Data("""
        {
          "action": "opened",
          "repository": { "full_name": "acme/multica-bot" },
          "pull_request": {
            "number": 142,
            "title": "Add loopback webhook receiver",
            "html_url": "https://github.com/acme/multica-bot/pull/142"
          },
          "sender": { "login": "octocat" }
        }
        """.utf8)
        let ghParsed = try WebhookPayloadParser.parse(
            body: ghBody,
            headers: ["x-github-event": "pull_request"]
        )
        XCTAssertEqual(ghParsed.source, "GitHub")
        XCTAssertEqual(ghParsed.eventType, "pull_request.opened")
        XCTAssertTrue(ghParsed.summary.contains("acme/multica-bot"))
        XCTAssertTrue(ghParsed.summary.contains("#142"))
        XCTAssertTrue(ghParsed.summary.contains("opened"))
        XCTAssertTrue(ghParsed.prettyJSON.contains("https://github.com/acme/multica-bot/pull/142"))

        // 2. GitHub workflow_run
        let wfBody = Data("""
        {
          "action": "completed",
          "repository": { "full_name": "acme/multica-bot" },
          "workflow_run": {
            "name": "iOS CI",
            "conclusion": "failure",
            "head_branch": "main",
            "html_url": "https://github.com/acme/multica-bot/actions/runs/99"
          }
        }
        """.utf8)
        let wfParsed = try WebhookPayloadParser.parse(
            body: wfBody,
            headers: ["x-github-event": "workflow_run"]
        )
        XCTAssertEqual(wfParsed.source, "GitHub")
        XCTAssertTrue(wfParsed.summary.contains("iOS CI"))
        XCTAssertTrue(wfParsed.summary.contains("failure"))

        // 3. Sentry issue alert
        let sentryBody = Data("""
        {
          "action": "triggered",
          "data": {
            "issue": {
              "title": "EXC_BAD_ACCESS in WebSocketClient",
              "culprit": "WebSocketClient.swift:128",
              "level": "error",
              "project": { "slug": "multica-ios" },
              "permalink": "https://sentry.io/issues/5512"
            }
          }
        }
        """.utf8)
        let sentryParsed = try WebhookPayloadParser.parse(
            body: sentryBody,
            headers: ["sentry-hook-resource": "issue"]
        )
        XCTAssertEqual(sentryParsed.source, "Sentry")
        XCTAssertTrue(sentryParsed.summary.contains("multica-ios"))
        XCTAssertTrue(sentryParsed.summary.contains("EXC_BAD_ACCESS"))

        // 4. Vercel deployment
        let vercelBody = Data("""
        {
          "type": "deployment.error",
          "payload": {
            "name": "multica-web",
            "url": "multica-web-abc123.vercel.app",
            "target": "production",
            "deployment": {
              "name": "multica-web",
              "url": "multica-web-abc123.vercel.app",
              "state": "ERROR"
            }
          }
        }
        """.utf8)
        let vercelParsed = try WebhookPayloadParser.parse(
            body: vercelBody,
            headers: ["x-vercel-signature": "sig-demo"]
        )
        XCTAssertEqual(vercelParsed.source, "Vercel")
        XCTAssertEqual(vercelParsed.eventType, "deployment.error")
        XCTAssertTrue(vercelParsed.summary.contains("multica-web"))

        // 5. Generic JSON fallback
        let genericBody = Data(#"{"type":"alert.budget","title":"Monthly API quota at 90%","usage":90}"#.utf8)
        let genericParsed = try WebhookPayloadParser.parse(body: genericBody, headers: [:])
        XCTAssertEqual(genericParsed.source, "Webhook")
        XCTAssertEqual(genericParsed.eventType, "alert.budget")
        XCTAssertTrue(genericParsed.summary.contains("Monthly API quota at 90%"))

        // 6. Envelope deterministic round-trip & MessageSignalClassifier integration
        let prompt = WebhookEnvelope.formatPrompt(from: ghParsed)
        let decoded = try XCTUnwrap(WebhookEnvelope.parse(from: prompt))
        XCTAssertEqual(decoded.source, "GitHub")
        XCTAssertEqual(decoded.eventType, "pull_request.opened")
        XCTAssertEqual(decoded.summary, ghParsed.summary)
        XCTAssertTrue(decoded.rawPayloadJSON.contains("acme/multica-bot"))

        let messageItem = ChatMessageItem.userPrompt(text: prompt)
        let classified = MessageSignalClassifier.classify(messageItem)
        XCTAssertEqual(classified.matchedRule, "webhook.trigger")
        XCTAssertTrue(classified.summary.contains("GitHub"))
        XCTAssertTrue(classified.summary.contains(ghParsed.summary))
        XCTAssertFalse(classified.requiresDecision)

        // Regular user prompt MUST NOT match WebhookEnvelope
        XCTAssertNil(WebhookEnvelope.parse(from: "请帮我检查一下今天的构建日志"))
    }

    // MARK: - 3. HTTP Parsing, Auth Verification & Status Codes

    @MainActor
    func testWebhookHTTPRequestAuthenticationAndStatusCodes() async throws {
        let store = WebhookStore(persistence: InMemoryWebhookConfigStore(), allowsLocalServer: false)
        let thread = ChatThread(
            id: "chat:sess-auth",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: []
        )
        let config = store.ensureConfig(for: thread)

        var receivedWakeups: [(threadId: String, prompt: String)] = []
        store.onWakeupAgent = { threadId, prompt in
            receivedWakeups.append((threadId, prompt))
        }

        // Health endpoint -> 200 OK
        let healthResp = await store.handleIncomingHTTPRequest(
            WebhookHTTPRequest(method: "GET", rawTarget: "/health", path: "/health")
        )
        XCTAssertEqual(healthResp.statusCode, 200)

        // Unknown route -> 404
        let unknownPathResp = await store.handleIncomingHTTPRequest(
            WebhookHTTPRequest(method: "POST", rawTarget: "/other", path: "/other")
        )
        XCTAssertEqual(unknownPathResp.statusCode, 404)

        // Wrong HTTP method -> 405
        let wrongMethodResp = await store.handleIncomingHTTPRequest(
            WebhookHTTPRequest(method: "GET", rawTarget: "/webhooks/chat/sess-auth", path: "/webhooks/chat/sess-auth")
        )
        XCTAssertEqual(wrongMethodResp.statusCode, 405)

        // Unknown session -> 404
        let unknownSessionResp = await store.handleIncomingHTTPRequest(
            WebhookHTTPRequest(
                method: "POST",
                rawTarget: "/webhooks/chat/does-not-exist",
                path: "/webhooks/chat/does-not-exist",
                headers: ["authorization": "Bearer \(config.token)"],
                body: Data(#"{"message":"hi"}"#.utf8)
            )
        )
        XCTAssertEqual(unknownSessionResp.statusCode, 404)

        // Disabled session -> 403
        let disabledResp = await store.handleIncomingHTTPRequest(
            WebhookHTTPRequest(
                method: "POST",
                rawTarget: "/webhooks/chat/sess-auth",
                path: "/webhooks/chat/sess-auth",
                headers: ["authorization": "Bearer \(config.token)"],
                body: Data(#"{"message":"hi"}"#.utf8)
            )
        )
        XCTAssertEqual(disabledResp.statusCode, 403)

        // Enable session
        store.setSessionEnabled(true, for: thread)

        // Missing token -> 401
        let missingTokenResp = await store.handleIncomingHTTPRequest(
            WebhookHTTPRequest(
                method: "POST",
                rawTarget: "/webhooks/chat/sess-auth",
                path: "/webhooks/chat/sess-auth",
                headers: [:],
                body: Data(#"{"message":"hi"}"#.utf8)
            )
        )
        XCTAssertEqual(missingTokenResp.statusCode, 401)

        // Invalid token -> 401
        let invalidTokenResp = await store.handleIncomingHTTPRequest(
            WebhookHTTPRequest(
                method: "POST",
                rawTarget: "/webhooks/chat/sess-auth",
                path: "/webhooks/chat/sess-auth",
                headers: ["authorization": "Bearer wrong-secret"],
                body: Data(#"{"message":"hi"}"#.utf8)
            )
        )
        XCTAssertEqual(invalidTokenResp.statusCode, 401)

        // Invalid JSON -> 400
        let invalidJSONResp = await store.handleIncomingHTTPRequest(
            WebhookHTTPRequest(
                method: "POST",
                rawTarget: "/webhooks/chat/sess-auth",
                path: "/webhooks/chat/sess-auth",
                headers: ["authorization": "Bearer \(config.token)"],
                body: Data("not-json".utf8)
            )
        )
        XCTAssertEqual(invalidJSONResp.statusCode, 400)

        // Valid Authorization: Bearer <token> -> 202 Accepted
        let bearerResp = await store.handleIncomingHTTPRequest(
            WebhookHTTPRequest(
                method: "POST",
                rawTarget: "/webhooks/chat/sess-auth",
                path: "/webhooks/chat/sess-auth",
                headers: ["authorization": "Bearer \(config.token)"],
                body: Data(#"{"message":"Wake via Bearer"}"#.utf8)
            )
        )
        XCTAssertEqual(bearerResp.statusCode, 202)
        await Task.yield()
        XCTAssertEqual(receivedWakeups.count, 1)
        XCTAssertEqual(receivedWakeups.first?.threadId, "chat:sess-auth")
        XCTAssertEqual(WebhookEnvelope.parse(from: receivedWakeups.first?.prompt ?? "")?.summary, "Wake via Bearer")

        // Valid ?token=<token> query parameter -> 202 Accepted
        let queryResp = await store.handleIncomingHTTPRequest(
            WebhookHTTPRequest(
                method: "POST",
                rawTarget: "/webhooks/chat/sess-auth?token=\(config.token)",
                path: "/webhooks/chat/sess-auth",
                queryItems: ["token": config.token],
                headers: [:],
                body: Data(#"{"prompt":"Wake via Query Param"}"#.utf8)
            )
        )
        XCTAssertEqual(queryResp.statusCode, 202)
        await Task.yield()
        XCTAssertEqual(receivedWakeups.count, 2)
        XCTAssertEqual(WebhookEnvelope.parse(from: receivedWakeups.last?.prompt ?? "")?.summary, "Wake via Query Param")
    }

    func testWebhookHTTPIncrementalParserHandlesSplitChunksAndPayloadTooLarge() {
        var parser = WebhookHTTPRequestParser(maxBodyBytes: 64)
        let part1 = Data("POST /webhooks/chat/s1 HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 16\r\n\r\n{\"message\":".utf8)
        let part2 = Data("\"ok\"}".utf8)

        XCTAssertEqual(parser.append(part1), .incomplete)
        if case .complete(let request) = parser.append(part2) {
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.path, "/webhooks/chat/s1")
            XCTAssertEqual(String(data: request.body, encoding: .utf8), #"{"message":"ok"}"#)
        } else {
            XCTFail("Expected complete HTTP request after second TCP chunk")
        }

        var oversizeParser = WebhookHTTPRequestParser(maxBodyBytes: 16)
        let tooLarge = Data("POST /webhooks/chat/s1 HTTP/1.1\r\nContent-Length: 100\r\n\r\n{}".utf8)
        if case .error(let statusCode, _) = oversizeParser.append(tooLarge) {
            XCTAssertEqual(statusCode, 413)
        } else {
            XCTFail("Expected 413 Payload Too Large error")
        }
    }

    // MARK: - 4. Live Loopback NWListener End-to-End Test

    #if canImport(Network)
    @MainActor
    func testLiveLoopbackNWListenerReceivesWebhookAndWakesAgentInChatStore() async throws {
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
        let directThread = ChatThread(
            id: "chat:live-hook-1",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: [mika]
        )
        let chatStore = ChatStore(
            service: MockMulticaService(stepDelayNanoseconds: 0),
            mode: .mock,
            initialThreads: [directThread],
            initialMessagesByThread: [directThread.id: []]
        )

        var wakeupCount = 0
        let webhookStore = WebhookStore(persistence: InMemoryWebhookConfigStore(), allowsLocalServer: true)
        webhookStore.onWakeupAgent = { [weak chatStore] threadId, formattedPrompt in
            wakeupCount += 1
            guard let chatStore else { return }
            await chatStore.sendPrompt(formattedPrompt, in: threadId)
        }

        let config = webhookStore.ensureConfig(for: directThread)
        webhookStore.setSessionEnabled(true, for: directThread)

        let port = try await webhookStore.startServerAndWait(port: 0)
        defer { webhookStore.stopServer() }
        XCTAssertGreaterThan(port, 0)

        // 1. Send unauthorized request over loopback TCP -> expect 401
        let endpointURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/webhooks/chat/live-hook-1"))
        var unauthRequest = URLRequest(url: endpointURL)
        unauthRequest.httpMethod = "POST"
        unauthRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        unauthRequest.httpBody = Data(#"{"message":"unauthorized"}"#.utf8)
        let (_, unauthHTTP) = try await URLSession.shared.data(for: unauthRequest)
        XCTAssertEqual((unauthHTTP as? HTTPURLResponse)?.statusCode, 401)

        // 2. Send authorized GitHub webhook over loopback TCP -> expect 202 + Agent wakeup
        var authRequest = URLRequest(url: endpointURL)
        authRequest.httpMethod = "POST"
        authRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authRequest.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        authRequest.setValue("issues", forHTTPHeaderField: "X-GitHub-Event")
        authRequest.httpBody = Data("""
        {
          "action": "opened",
          "repository": { "full_name": "acme/multica-bot" },
          "issue": {
            "number": 88,
            "title": "Crash on reconnect",
            "html_url": "https://github.com/acme/multica-bot/issues/88"
          }
        }
        """.utf8)

        let (_, authHTTP) = try await URLSession.shared.data(for: authRequest)
        XCTAssertEqual((authHTTP as? HTTPURLResponse)?.statusCode, 202)

        // Verify ChatStore received the structured WebhookEnvelope user prompt and woke the agent
        for _ in 0..<20 where chatStore.messages(for: directThread.id).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let messages = chatStore.messages(for: directThread.id)
        let injectedPromptText: String? = messages.compactMap { item in
            if case .userPrompt(let text, _) = item.content {
                return text
            }
            return nil
        }.first
        let rawPrompt = try XCTUnwrap(injectedPromptText)
        let parsedEnvelope = try XCTUnwrap(WebhookEnvelope.parse(from: rawPrompt))
        XCTAssertEqual(parsedEnvelope.source, "GitHub")
        XCTAssertEqual(parsedEnvelope.eventType, "issues.opened")
        XCTAssertTrue(parsedEnvelope.summary.contains("acme/multica-bot"))
        XCTAssertTrue(parsedEnvelope.summary.contains("#88"))

        // Verify trigger history recorded the 202 delivery
        let latestRecord = try XCTUnwrap(webhookStore.config(forSessionId: "live-hook-1")?.recentTriggers.first)
        XCTAssertEqual(latestRecord.statusCode, 202)
        XCTAssertTrue(latestRecord.succeeded)
        XCTAssertEqual(latestRecord.outcomeLabel, "已成功")
        XCTAssertEqual(latestRecord.source, "GitHub")

        // 3. Disable session toggle -> BOTH live HTTP POST and sendTestSamplePayload strictly reject (403) without waking Agent
        webhookStore.setSessionEnabled(false, for: directThread)
        let userPromptsBeforeDisable = chatStore.messages(for: directThread.id).filter {
            if case .userPrompt = $0.content { return true }
            return false
        }.count
        let wakeupCountBeforeDisable = wakeupCount

        let (_, disabledHTTP) = try await URLSession.shared.data(for: authRequest)
        XCTAssertEqual((disabledHTTP as? HTTPURLResponse)?.statusCode, 403)
        try await Task.sleep(for: .milliseconds(25))
        let userPromptsAfterHTTP = chatStore.messages(for: directThread.id).filter {
            if case .userPrompt = $0.content { return true }
            return false
        }.count
        XCTAssertEqual(
            userPromptsAfterHTTP,
            userPromptsBeforeDisable,
            "Disabled session must NOT inject messages on external HTTP POST"
        )
        XCTAssertEqual(
            wakeupCount,
            wakeupCountBeforeDisable,
            "Disabled session must NOT wake Agent on external HTTP POST"
        )
        let rejectedRecord = try XCTUnwrap(webhookStore.config(forSessionId: "live-hook-1")?.recentTriggers.first)
        XCTAssertEqual(rejectedRecord.statusCode, 403)
        XCTAssertFalse(rejectedRecord.succeeded)
        XCTAssertTrue(rejectedRecord.isRejected)
        XCTAssertEqual(rejectedRecord.outcomeLabel, "已拒绝")

        let disabledSampleResult = await webhookStore.sendTestSamplePayload(for: directThread)
        XCTAssertFalse(disabledSampleResult.succeeded)
        XCTAssertEqual(disabledSampleResult.statusCode, 403)
        try await Task.sleep(for: .milliseconds(25))
        let userPromptsAfterSample = chatStore.messages(for: directThread.id).filter {
            if case .userPrompt = $0.content { return true }
            return false
        }.count
        XCTAssertEqual(
            userPromptsAfterSample,
            userPromptsBeforeDisable,
            "sendTestSamplePayload must NOT inject messages while session toggle is OFF"
        )
        XCTAssertEqual(
            wakeupCount,
            wakeupCountBeforeDisable,
            "sendTestSamplePayload must NOT wake Agent while session toggle is OFF"
        )
    }
    #endif

    @MainActor
    func testSendTestSamplePayloadStrictlyRespectsSessionToggleAndReceiverEnabledGuard() async throws {
        let store = WebhookStore(persistence: InMemoryWebhookConfigStore(), allowsLocalServer: false)
        let thread = ChatThread(
            id: "chat:sess-toggle-guard",
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: []
        )
        let config = store.ensureConfig(for: thread)
        var wakeups: [(String, String)] = []
        store.onWakeupAgent = { tid, prompt in
            wakeups.append((tid, prompt))
        }

        // 1. Session disabled by default -> sendTestSamplePayload refuses (403) and triggers zero wakeups
        let blocked = await store.sendTestSamplePayload(for: thread)
        XCTAssertFalse(blocked.succeeded)
        XCTAssertEqual(blocked.statusCode, 403)
        XCTAssertFalse(blocked.deliveredViaHTTP)
        await Task.yield()
        XCTAssertTrue(wakeups.isEmpty)

        // 2. Enable session -> sendTestSamplePayload succeeds and wakes Agent
        store.setSessionEnabled(true, for: thread)
        let allowed = await store.sendTestSamplePayload(for: thread)
        XCTAssertTrue(allowed.succeeded)
        XCTAssertEqual(allowed.statusCode, 202)
        await Task.yield()
        XCTAssertEqual(wakeups.count, 1)

        // 3. Global receiver disabled -> handleIncomingHTTPRequest rejects with 503 and does NOT wake Agent
        store.setReceiverEnabled(false)
        let receiverOffResp = await store.handleIncomingHTTPRequest(
            WebhookHTTPRequest(
                method: "POST",
                rawTarget: "/webhooks/chat/sess-toggle-guard",
                path: "/webhooks/chat/sess-toggle-guard",
                headers: ["authorization": "Bearer \(config.token)"],
                body: Data(#"{"message":"should not fire"}"#.utf8)
            )
        )
        XCTAssertEqual(receiverOffResp.statusCode, 503)
        await Task.yield()
        XCTAssertEqual(wakeups.count, 1)
        let latestRecord = try XCTUnwrap(store.config(forSessionId: "sess-toggle-guard")?.recentTriggers.first)
        XCTAssertEqual(latestRecord.statusCode, 503)
        XCTAssertTrue(latestRecord.isRejected)
        XCTAssertEqual(latestRecord.outcomeLabel, "已拒绝")
    }

    #if os(macOS)
    @MainActor
    func testWebhookServerRestartOnSameExplicitPortSucceedsAndPreservesFullConflictError() async throws {
        let store = WebhookStore(persistence: InMemoryWebhookConfigStore(), allowsLocalServer: true)
        defer { store.stopServer() }

        // Obtain a free loopback port, then explicitly rebind & restart on that exact same port multiple times.
        let initialPort = try await store.startServerAndWait(port: 0)
        XCTAssertEqual(store.serverStatus, .running(port: initialPort))
        XCTAssertNil(store.lastServerError)

        store.setReceiverPort(initialPort)
        store.setReceiverEnabled(true)

        for _ in 0..<3 {
            let rebound = try await store.startServerAndWait(port: initialPort)
            XCTAssertEqual(rebound, initialPort)
            XCTAssertEqual(store.serverStatus, .running(port: initialPort))
            XCTAssertNil(store.lastServerError)
        }

        // Trigger fire-and-forget restartServer() (the exact UI action) and wait for clean recovery.
        store.restartServer()
        var recovered = false
        for _ in 0..<50 {
            if store.serverStatus == .running(port: initialPort) {
                recovered = true
                break
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(recovered, "restartServer() must cleanly release and rebind the same port, got \(store.serverStatus)")
        XCTAssertNil(store.lastServerError)

        // Now start a second independent store on the occupied port -> must fail with full untruncated conflict detail.
        let competingStore = WebhookStore(persistence: InMemoryWebhookConfigStore(), allowsLocalServer: true)
        defer { competingStore.stopServer() }

        do {
            _ = try await competingStore.startServerAndWait(port: initialPort)
            XCTFail("Expected bind failure when port \(initialPort) is already occupied")
        } catch let error as LocalWebhookServerError {
            XCTAssertTrue(error.isAddressInUse)
            let fullError = try XCTUnwrap(competingStore.lastServerError)
            XCTAssertTrue(fullError.contains("127.0.0.1:\(initialPort)"), "Error should include host:port, got: \(fullError)")
            XCTAssertTrue(fullError.contains("端口已被占用"), "Error should explain port conflict, got: \(fullError)")
            XCTAssertEqual(competingStore.serverStatus, .failed(fullError))
        }
    }
    #endif
}
