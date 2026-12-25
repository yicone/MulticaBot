import XCTest
@testable import MulticaCore

final class SearchAndIssueThreadTests: XCTestCase {
    func testHighlightSpansAreCaseInsensitiveAndMarkTheActiveOccurrence() {
        let spans = ConversationSearchHighlight.spans(
            in: "内容板块与内容板块",
            query: "内容板块",
            occurrenceOffset: 0,
            activeOccurrenceIndex: 1
        )
        XCTAssertEqual(spans.count, 2)
        XCTAssertFalse(spans[0].isActive)
        XCTAssertTrue(spans[1].isActive)
        XCTAssertEqual(spans[1].occurrenceIndex, 1)
    }

    func testIssueThreadsGroupRepliesAndDefaultToLatestAgentThread() {
        let olderRoot = ChatMessageItem.agentText(
            id: UUID(),
            createdAt: Date(timeIntervalSince1970: 10),
            senderAgentId: "agent-a",
            senderName: "Atlas",
            markdown: "先看范围",
            sourceCommentId: "c-root-a",
            parentCommentId: nil
        )
        let olderReply = ChatMessageItem.userPrompt(
            id: UUID(),
            createdAt: Date(timeIntervalSince1970: 40),
            text: "范围可以",
            sourceCommentId: "c-reply-a",
            parentCommentId: "c-root-a"
        )
        let newerRoot = ChatMessageItem.agentText(
            id: UUID(),
            createdAt: Date(timeIntervalSince1970: 20),
            senderAgentId: "agent-b",
            senderName: "Pigi",
            markdown: "内容板块草案",
            sourceCommentId: "c-root-b",
            parentCommentId: nil
        )
        let description = ChatMessageItem.userPrompt(
            id: UUID(),
            createdAt: Date(timeIntervalSince1970: 1),
            text: "Issue description"
        )
        let messages = [description, olderRoot, newerRoot, olderReply]

        let threads = IssueCommentThreads.threads(in: messages)
        XCTAssertEqual(threads.map(\.rootCommentId), ["c-root-a", "c-root-b"])
        XCTAssertEqual(threads[0].messageIds, [olderRoot.id, olderReply.id])

        let grouped = IssueCommentThreads.groupedTimeline(messages)
        XCTAssertEqual(grouped.map(\.id), [description.id, olderRoot.id, olderReply.id, newerRoot.id])

        XCTAssertEqual(
            IssueCommentThreads.defaultReplyTarget(in: messages),
            .thread(rootCommentId: "c-root-a")
        )
        XCTAssertEqual(IssueCommentThreads.parentCommentId(for: .thread(rootCommentId: "c-root-a")), "c-root-a")
        XCTAssertNil(IssueCommentThreads.parentCommentId(for: .newThread))
    }

    func testIssueCommentPostIncludesParentId() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-thread", workspaceSlug: "thread")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "mul_thread")

        let recorder = CommentPostRecorder()
        let transport = MockHTTPTransport { request in
            let url = request.url!
            if request.httpMethod == "POST", url.path == "/api/issues/iss-thread/comments" {
                await recorder.record(request)
                let json = #"{"id":"c-new","issue_id":"iss-thread","author_type":"member","content":"继续","parent_id":"c-root","created_at":"2026-12-05T08:00:00Z"}"#
                return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)!)
            }
            XCTFail("Unexpected request \(request.httpMethod ?? "") \(url.path)")
            return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!)
        }

        let client = MulticaAPIClient(authManager: auth, transport: transport)
        let stream = try await client.sendMessage(
            text: "继续",
            attachments: [],
            in: "issue:iss-thread",
            parentCommentId: "c-root"
        )
        for await _ in stream {}

        let parentId = await recorder.parentId
        let content = await recorder.content
        XCTAssertEqual(parentId, "c-root")
        XCTAssertEqual(content, "继续")
    }
}

private actor CommentPostRecorder {
    var parentId: String?
    var content: String?

    func record(_ request: URLRequest) {
        guard let data = request.httpBody,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        parentId = json["parent_id"] as? String
        content = json["content"] as? String
    }
}
