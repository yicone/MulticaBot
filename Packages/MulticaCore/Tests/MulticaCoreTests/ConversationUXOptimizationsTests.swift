import Foundation
import XCTest
@testable import MulticaCore

final class ConversationUXOptimizationsTests: XCTestCase {
    func testMarkdownQuoteSingleLineAndTrailingBlankLine() {
        XCTAssertEqual(
            MarkdownQuoteFormatter.blockquote(from: "Ship the retry patch"),
            "> Ship the retry patch\n\n"
        )
    }

    func testMarkdownQuoteMultiLinePrefixesEveryLine() {
        XCTAssertEqual(
            MarkdownQuoteFormatter.blockquote(from: "first\nsecond\n"),
            "> first\n> second\n> \n\n"
        )
    }

    func testMarkdownQuoteStripsSoftBreaks() {
        let source = "https://example.com/very-long-path\u{200B}/token"
        XCTAssertEqual(
            MarkdownQuoteFormatter.blockquote(from: source),
            "> https://example.com/very-long-path/token\n\n"
        )
    }

    func testMarkdownQuoteAppendsToExistingDraftInsteadOfOverwriting() {
        XCTAssertEqual(
            MarkdownQuoteFormatter.appendingQuote("quoted", toDraft: ""),
            "> quoted\n\n"
        )
        XCTAssertEqual(
            MarkdownQuoteFormatter.appendingQuote("quoted", toDraft: "Please review"),
            "Please review\n\n> quoted\n\n"
        )
        XCTAssertEqual(
            MarkdownQuoteFormatter.appendingQuote("quoted", toDraft: "Please review\n"),
            "Please review\n\n> quoted\n\n"
        )
        XCTAssertEqual(
            MarkdownQuoteFormatter.appendingQuote("quoted", toDraft: "Please review\n\n"),
            "Please review\n\n> quoted\n\n"
        )
    }

    func testOfficialChatAndIssueWebURLConstruction() {
        let cloud = ServerProfile.cloud(
            name: "Cloud",
            baseURL: URL(string: "https://api.multica.ai")!,
            workspaceId: "ws-1",
            workspaceSlug: "acme"
        )
        let issue = ChatThread(
            id: ChatThread.issueThreadId(issueId: "uuid-42"),
            title: "Fix login",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "uuid-42",
            issueIdentifier: "MUL-42"
        )
        XCTAssertEqual(
            MulticaWebLinkCopy.webURLString(for: issue, profile: cloud),
            "https://multica.ai/acme/issues/MUL-42"
        )

        let chat = ChatThread(
            id: ChatThread.directChatThreadId(sessionId: "sess-123"),
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: []
        )
        XCTAssertEqual(
            MulticaWebLinkCopy.webURLString(for: chat, profile: cloud),
            "https://multica.ai/acme/chat?session=sess-123"
        )

        let selfHosted = ServerProfile.selfHosted(
            name: "Lab",
            baseURL: URL(string: "https://api.team.example.com")!,
            workspaceId: "ws-2",
            workspaceSlug: "eng"
        )
        XCTAssertEqual(
            MulticaWebLinkCopy.webURLString(for: chat, profile: selfHosted),
            "https://team.example.com/eng/chat?session=sess-123"
        )
        XCTAssertEqual(
            MulticaWebLinkCopy.webURLString(for: issue, profile: selfHosted),
            "https://team.example.com/eng/issues/MUL-42"
        )
    }

    func testScrollToBottomButtonThresholdIsQuantized() {
        XCTAssertFalse(ScrollToBottomButtonPolicy.shouldShowButton(distanceFromBottom: 200))
        XCTAssertTrue(ScrollToBottomButtonPolicy.shouldShowButton(distanceFromBottom: 201))
        XCTAssertEqual(
            ScrollToBottomButtonPolicy.distanceFromBottom(contentEndOffset: 900, viewportHeight: 600),
            300
        )
    }

    func testRenamePolicyRejectsWhitespaceOnlyTitles() {
        XCTAssertNil(ChatSessionRenamePolicy.normalizedTitle("   \n"))
        XCTAssertEqual(ChatSessionRenamePolicy.normalizedTitle("  New title  "), "New title")
    }

    func testManualRefreshPolicyKeepsSelectionAndAvoidsBlockingLoader() {
        XCTAssertFalse(ManualThreadListRefreshPolicy.showsBlockingLoader(isRefreshing: true, hasThreads: true))
        XCTAssertTrue(ManualThreadListRefreshPolicy.showsBlockingLoader(isRefreshing: true, hasThreads: false))
        XCTAssertEqual(
            ManualThreadListRefreshPolicy.preservedSelection(
                currentSelection: "chat:keep",
                refreshedThreadIds: ["chat:other"]
            ),
            "chat:keep"
        )
    }
}

@MainActor
final class ChatSessionRenameAndRefreshTests: XCTestCase {
    func testRenameUpdatesSidebarPinAndRollsBackOnAPIError() async {
        let thread = ChatThread(
            id: ChatThread.directChatThreadId(sessionId: "sess-rename"),
            title: "Original",
            isGroup: false,
            kind: .directChat,
            participants: []
        )
        let pins = PinnedSessionStore(storage: InMemoryPinnedSessionStore())
        pins.pin(
            PinnedSession(
                sessionId: thread.id,
                workspaceId: "ws-1",
                workspaceLabel: "Cloud",
                title: "Original"
            )
        )

        let successStore = ChatStore(
            service: RenameStubService(threads: [thread], shouldFail: false),
            mode: .live,
            initialThreads: [thread]
        )
        let renamed = await successStore.renameChatSession(
            title: "Renamed",
            for: thread.id,
            pinnedStore: pins,
            workspaceId: "ws-1"
        )
        XCTAssertTrue(renamed)
        XCTAssertEqual(successStore.threads.first?.title, "Renamed")
        XCTAssertEqual(pins.sessions.first?.title, "Renamed")

        pins.updateTitle(sessionId: thread.id, title: "Original", workspaceId: "ws-1")
        let failingStore = ChatStore(
            service: RenameStubService(threads: [thread], shouldFail: true),
            mode: .live,
            initialThreads: [thread]
        )
        let failed = await failingStore.renameChatSession(
            title: "Broken",
            for: thread.id,
            pinnedStore: pins,
            workspaceId: "ws-1"
        )
        XCTAssertFalse(failed)
        XCTAssertEqual(failingStore.threads.first?.title, "Original")
        XCTAssertEqual(pins.sessions.first?.title, "Original")
        XCTAssertNotNil(failingStore.lastErrorMessage)
    }

    func testManualRefreshPreservesSelectionVisibleListAndMessages() async {
        let first = ChatThread(
            id: ChatThread.directChatThreadId(sessionId: "sess-a"),
            title: "Alpha",
            isGroup: false,
            kind: .directChat,
            participants: [],
            unreadCount: 2
        )
        let second = ChatThread(
            id: ChatThread.issueThreadId(issueId: "iss-b"),
            title: "Beta",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-b",
            issueIdentifier: "MUL-9",
            unreadCount: 1
        )
        let message = ChatMessageItem.userPrompt(text: "keep me")
        let service = RefreshStubService(
            threads: [
                ChatThread(
                    id: first.id,
                    title: "Alpha",
                    isGroup: false,
                    kind: .directChat,
                    participants: [],
                    unreadCount: 0
                ),
                second
            ]
        )
        let store = ChatStore(
            service: service,
            mode: .live,
            initialThreads: [first, second],
            initialMessagesByThread: [first.id: [message]]
        )
        store.selectThread(first.id)

        await store.refreshThreadListPreservingSelection()

        XCTAssertEqual(store.selectedThreadId, first.id)
        XCTAssertEqual(store.threads.map(\.id), [first.id, second.id])
        XCTAssertEqual(store.threads.first?.unreadCount, 0)
        XCTAssertEqual(store.messages(for: first.id).map(\.id), [message.id])
        XCTAssertFalse(store.isLoadingThreads)
        XCTAssertEqual(store.threads.count, 2)
    }

    func testRenameAPIUsesPatchTitleBody() async throws {
        let profile = ServerProfile.cloud(
            name: "Cloud",
            workspaceId: "ws-cloud-uuid",
            workspaceSlug: "acme-cloud"
        )
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_cloud_token")

        let transport = MockHTTPTransport { request in
            (
                Data("{}".utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let client = MulticaAPIClient(authManager: auth, transport: transport)
        try await client.updateChatSessionTitle(sessionId: "sess-123", title: "  New Title  ")

        let recorded = await transport.lastRequest()
        let request = try XCTUnwrap(recorded)
        XCTAssertEqual(request.httpMethod, "PATCH")
        XCTAssertEqual(request.url?.path, "/api/chat/sessions/sess-123")
        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["title"] as? String, "New Title")
        XCTAssertNil(json["project_id"])
    }
}

private struct RenameStubService: MulticaServiceProtocol {
    let threads: [ChatThread]
    let shouldFail: Bool

    func fetchAgents() async throws -> [AgentContact] { [] }
    func fetchRuntimes() async throws -> [RuntimeNode] { [] }
    func fetchThreads() async throws -> [ChatThread] { threads }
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
    func updateChatSessionTitle(sessionId: String, title: String) async throws {
        if shouldFail {
            throw MulticaAPIError.httpError(statusCode: 500, code: "server_error", message: "重命名失败")
        }
    }
}

private struct RefreshStubService: MulticaServiceProtocol {
    let threads: [ChatThread]

    func fetchAgents() async throws -> [AgentContact] { [] }
    func fetchRuntimes() async throws -> [RuntimeNode] { [] }
    func fetchThreads() async throws -> [ChatThread] { threads }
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
}
