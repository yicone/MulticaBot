import Foundation
import XCTest
@testable import MulticaCore

final class MulticaCoreTests: XCTestCase {
    func testServerProfileCodableExcludesAPITokenAndRedactsDescription() throws {
        let profile = ServerProfile(
            name: "Self-Hosted",
            baseURL: URL(string: "https://multica.internal.example")!,
            apiToken: "placeholder-ephemeral-value",
            workspaceId: "ws-01"
        )

        XCTAssertFalse(profile.description.contains("placeholder-ephemeral-value"))
        XCTAssertTrue(profile.description.contains("<redacted>"))

        let encoded = try JSONEncoder().encode(profile)
        let jsonString = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(jsonString.contains("placeholder-ephemeral-value"))
        XCTAssertFalse(jsonString.contains("apiToken"))

        let decoded = try JSONDecoder().decode(ServerProfile.self, from: encoded)
        XCTAssertEqual(decoded.id, profile.id)
        XCTAssertEqual(decoded.name, profile.name)
        XCTAssertEqual(decoded.baseURL, profile.baseURL)
        XCTAssertEqual(decoded.workspaceId, profile.workspaceId)
        XCTAssertEqual(decoded.apiToken, "")
    }

    func testChatMessageItemCodableRoundTripForAllCases() throws {
        let items: [ChatMessageItem] = [
            .userPrompt(text: "Ship it", attachments: [URL(string: "https://example.com/a.png")!]),
            .agentText(senderAgentId: "agent-1", senderName: "Lead Bot", markdown: "Done", isStreaming: false),
            .liveRunStatus(
                runId: "run-1",
                currentStep: "Running tests",
                elapsedSeconds: 42,
                logs: ["line 1", "line 2"],
                isCompleted: true
            ),
            .reviewGate(
                issueId: "ISS-1",
                title: "Add tests",
                filesChanged: 2,
                additions: 50,
                deletions: 10,
                summary: "Summary",
                status: .pending
            ),
            .blockerQuestion(
                issueId: "ISS-2",
                prompt: "Choose strategy?",
                options: ["A", "B"],
                selectedOption: "A"
            ),
        ]

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(items)
        let decoded = try decoder.decode([ChatMessageItem].self, from: data)
        XCTAssertEqual(decoded, items)
    }

    func testRelativeTimeFormatter() {
        let now = Date(timeIntervalSince1970: 1_764_800_000)
        XCTAssertEqual(RelativeTimeFormatter.string(from: now.addingTimeInterval(-2), relativeTo: now), "just now")
        XCTAssertEqual(RelativeTimeFormatter.string(from: now.addingTimeInterval(-45), relativeTo: now), "45s ago")
        XCTAssertEqual(RelativeTimeFormatter.string(from: now.addingTimeInterval(-180), relativeTo: now), "3m ago")
        XCTAssertEqual(RelativeTimeFormatter.string(from: now.addingTimeInterval(-7200), relativeTo: now), "2h ago")

        XCTAssertEqual(RelativeTimeFormatter.elapsedString(seconds: 38), "38s")
        XCTAssertEqual(RelativeTimeFormatter.elapsedString(seconds: 125), "2m 05s")
        XCTAssertEqual(RelativeTimeFormatter.elapsedString(seconds: 3660), "1h 01m")
    }

    func testInMemoryAuthTokenStoreLifecycle() async throws {
        let store = InMemoryAuthTokenStore()
        let key = "multica.server.test"

        let initial = try await store.loadToken(for: key)
        XCTAssertNil(initial)

        try await store.saveToken("mock-token", for: key)
        let saved = try await store.loadToken(for: key)
        XCTAssertEqual(saved, "mock-token")

        try await store.deleteToken(for: key)
        let deleted = try await store.loadToken(for: key)
        XCTAssertNil(deleted)
    }

    @MainActor
    func testStoresLoadDeterministicMockData() async {
        let service = MockMulticaService(stepDelayNanoseconds: 0)
        let agentStore = AgentStore(service: service)
        let runtimeStore = RuntimeStore(service: service)
        let chatStore = ChatStore(service: service)

        await agentStore.loadAgents()
        await runtimeStore.loadRuntimes()
        await chatStore.loadInitialData()

        XCTAssertEqual(agentStore.agents.count, 4)
        XCTAssertEqual(runtimeStore.runtimes.count, 3)
        XCTAssertEqual(runtimeStore.onlineRuntimeCount, 2)
        XCTAssertEqual(chatStore.threads.count, 3)
        XCTAssertEqual(chatStore.selectedThreadId, "thread-lead")
        XCTAssertEqual(chatStore.pendingReviewCount, 1)
    }

    @MainActor
    func testEndToEndDemoFlowAndReviewTransitions() async {
        let service = MockMulticaService(stepDelayNanoseconds: 0)
        let agentStore = AgentStore(service: service)
        let chatStore = ChatStore(service: service)
        chatStore.onAgentStatusChanged = { agentId, status in
            agentStore.updateStatus(status, for: agentId)
        }

        await agentStore.loadAgents()
        await chatStore.loadInitialData()

        let threadId = "thread-lead"
        let initialCount = chatStore.messages(for: threadId).count
        let initialPendingReviews = chatStore.pendingReviewCount

        await chatStore.sendPrompt("Add rate limiting to API gateway", in: threadId)

        let updatedMessages = chatStore.messages(for: threadId)
        // Appends: userPrompt + agentText + liveRunStatus + reviewGate
        XCTAssertEqual(updatedMessages.count, initialCount + 4)
        XCTAssertEqual(chatStore.pendingReviewCount, initialPendingReviews + 1)
        XCTAssertFalse(chatStore.activeStreamingThreadIds.contains(threadId))

        let appended = Array(updatedMessages.suffix(4))

        guard case .userPrompt(let promptText, _) = appended[0].content else {
            return XCTFail("Expected .userPrompt first")
        }
        XCTAssertEqual(promptText, "Add rate limiting to API gateway")

        guard case .agentText(let markdown, let isStreaming) = appended[1].content else {
            return XCTFail("Expected .agentText second")
        }
        XCTAssertFalse(isStreaming)
        XCTAssertTrue(markdown.contains("Add rate limiting to API gateway"))

        guard case .liveRunStatus(_, _, let elapsedSeconds, let logs, let isCompleted) = appended[2].content else {
            return XCTFail("Expected .liveRunStatus third")
        }
        XCTAssertTrue(isCompleted)
        XCTAssertEqual(elapsedSeconds, 36)
        XCTAssertEqual(logs.count, 3)

        let reviewMessage = appended[3]
        guard case .reviewGate(_, _, _, _, _, _, let status) = reviewMessage.content else {
            return XCTFail("Expected .reviewGate fourth")
        }
        XCTAssertEqual(status, .pending)
        XCTAssertEqual(agentStore.agent(withId: "agent-lead")?.status, .waitingReview)

        // Enter Request Changes draft mode first — must NOT auto-send or inject a sticky prefix
        chatStore.beginRequestChanges(messageId: reviewMessage.id, in: threadId)
        XCTAssertNotNil(chatStore.pendingChangeRequest(for: threadId))
        XCTAssertEqual(chatStore.composerDraft(for: threadId), "")
        if let beforeSubmit = chatStore.messages(for: threadId).first(where: { $0.id == reviewMessage.id }),
           case .reviewGate(_, _, _, _, _, _, let pendingStatus) = beforeSubmit.content {
            XCTAssertEqual(pendingStatus, .pending)
        } else {
            XCTFail("Review gate should remain pending before user submits feedback")
        }

        // Submit explicit feedback -> transitions to changesRequested and leaves composer clean
        let submitted = await chatStore.submitPendingChangeRequest(
            feedback: "Please add jitter bounds tests",
            in: threadId
        )
        XCTAssertTrue(submitted)
        XCTAssertNil(chatStore.pendingChangeRequest(for: threadId))
        XCTAssertEqual(chatStore.composerDraft(for: threadId), "")

        if let afterRequest = chatStore.messages(for: threadId).first(where: { $0.id == reviewMessage.id }),
           case .reviewGate(_, _, _, _, _, _, let requestedStatus) = afterRequest.content {
            XCTAssertEqual(requestedStatus, .changesRequested)
        } else {
            XCTFail("Review gate should exist after submitPendingChangeRequest")
        }

        // Transition review gate to approved
        await chatStore.approveReview(messageId: reviewMessage.id, in: threadId)
        if let afterApprove = chatStore.messages(for: threadId).first(where: { $0.id == reviewMessage.id }),
           case .reviewGate(_, _, _, _, _, _, let approvedStatus) = afterApprove.content {
            XCTAssertEqual(approvedStatus, .approved)
        } else {
            XCTFail("Review gate should exist after approveReview")
        }
        XCTAssertEqual(chatStore.pendingReviewCount, initialPendingReviews)
        XCTAssertEqual(agentStore.agent(withId: "agent-lead")?.status, .idle)
    }

    @MainActor
    func testBlockerOptionSelection() async {
        let service = MockMulticaService(stepDelayNanoseconds: 0)
        let chatStore = ChatStore(service: service)
        await chatStore.loadInitialData()

        let threadId = "thread-codex"
        guard let blocker = chatStore.messages(for: threadId).last else {
            return XCTFail("Expected blocker message in thread-codex")
        }

        await chatStore.selectBlockerOption(
            "Use CONCURRENTLY (Recommended)",
            messageId: blocker.id,
            in: threadId
        )

        guard let updated = chatStore.messages(for: threadId).first(where: { $0.id == blocker.id }),
              case .blockerQuestion(_, _, _, let selected) = updated.content else {
            return XCTFail("Expected updated blocker question")
        }
        XCTAssertEqual(selected, "Use CONCURRENTLY (Recommended)")
    }
}
