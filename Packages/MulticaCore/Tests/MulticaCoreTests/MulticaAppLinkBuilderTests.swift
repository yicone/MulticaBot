import XCTest
@testable import MulticaCore

final class MulticaAppLinkBuilderTests: XCTestCase {
    func testWebAppBaseURLMappingForCloudLocalAndSelfHosted() {
        XCTAssertEqual(
            MulticaAppLinkBuilder.webAppBaseURL(from: URL(string: "https://api.multica.ai")!).absoluteString,
            "https://multica.ai"
        )
        XCTAssertEqual(
            MulticaAppLinkBuilder.webAppBaseURL(from: URL(string: "http://localhost:8080")!).absoluteString,
            "http://localhost:3000"
        )
        XCTAssertEqual(
            MulticaAppLinkBuilder.webAppBaseURL(from: URL(string: "http://127.0.0.1:8080")!).absoluteString,
            "http://127.0.0.1:3000"
        )
        XCTAssertEqual(
            MulticaAppLinkBuilder.webAppBaseURL(from: URL(string: "https://api.multica.corp")!).absoluteString,
            "https://multica.corp"
        )
        XCTAssertEqual(
            MulticaAppLinkBuilder.webAppBaseURL(from: URL(string: "https://multica.internal.corp/api")!).absoluteString,
            "https://multica.internal.corp"
        )
    }

    func testIssueDeepLinkMatchesMulticaDesktopContract() {
        let profile = ServerProfile.cloud(
            name: "Cloud",
            baseURL: URL(string: "https://api.multica.ai")!,
            workspaceId: "ws-1",
            workspaceSlug: "acme"
        )

        let links = MulticaAppLinkBuilder.links(for: .issue(identifierOrId: "MUL-42"), profile: profile)
        XCTAssertTrue(links.supportsExactDesktopRoute)
        XCTAssertEqual(links.webURL?.absoluteString, "https://multica.ai/acme/issues/MUL-42")

        guard let deepLink = links.desktopDeepLink,
              let components = URLComponents(url: deepLink, resolvingAgainstBaseURL: false) else {
            return XCTFail("Expected valid multica:// issue deep link")
        }
        XCTAssertEqual(components.scheme, "multica")
        XCTAssertEqual(components.host, "open")
        XCTAssertEqual(components.path, "/issue")
        XCTAssertEqual(
            components.queryItems?.first(where: { $0.name == "url" })?.value,
            "https://multica.ai/acme/issues/MUL-42"
        )
    }

    func testChatSessionDeepLinkMatchesMulticaDesktopContract() {
        let profile = ServerProfile.selfHosted(
            name: "Self-Hosted",
            baseURL: URL(string: "https://api.team.example.com")!,
            workspaceId: "ws-2",
            workspaceSlug: "eng"
        )

        let links = MulticaAppLinkBuilder.links(for: .chatSession(sessionId: "sess-123"), profile: profile)
        XCTAssertTrue(links.supportsExactDesktopRoute)
        XCTAssertEqual(links.webURL?.absoluteString, "https://team.example.com/eng/chat?session=sess-123")

        guard let deepLink = links.desktopDeepLink,
              let components = URLComponents(url: deepLink, resolvingAgainstBaseURL: false) else {
            return XCTFail("Expected valid multica:// chat deep link")
        }
        XCTAssertEqual(components.scheme, "multica")
        XCTAssertEqual(components.host, "open")
        XCTAssertEqual(components.path, "/chat")
        XCTAssertEqual(
            components.queryItems?.first(where: { $0.name == "url" })?.value,
            "https://team.example.com/eng/chat?session=sess-123"
        )
    }

    func testAgentAndRuntimeLinksProvideExactWebURLAndWorkspaceDesktopHandoff() {
        let profile = ServerProfile.cloud(workspaceId: "ws-1", workspaceSlug: "core")

        let agentLinks = MulticaAppLinkBuilder.links(for: .agent(agentId: "agent-mika"), profile: profile)
        XCTAssertFalse(agentLinks.supportsExactDesktopRoute)
        XCTAssertEqual(agentLinks.webURL?.absoluteString, "https://multica.ai/core/agents/agent-mika")
        let agentDeepComponents = agentLinks.desktopDeepLink.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        XCTAssertEqual(agentDeepComponents?.path, "/chat")
        XCTAssertEqual(
            agentDeepComponents?.queryItems?.first(where: { $0.name == "url" })?.value,
            "https://multica.ai/core/chat"
        )

        let runtimeLinks = MulticaAppLinkBuilder.links(for: .runtime(runtimeId: "rt-mac-01"), profile: profile)
        XCTAssertFalse(runtimeLinks.supportsExactDesktopRoute)
        XCTAssertEqual(runtimeLinks.webURL?.absoluteString, "https://multica.ai/core/runtimes/rt-mac-01")
    }

    func testThreadTargetPrefersIssueIdentifierAndStripsThreadPrefixes() {
        let issueThread = ChatThread(
            id: ChatThread.issueThreadId(issueId: "uuid-999"),
            title: "Fix avatar loading",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "uuid-999",
            issueIdentifier: "MUL-99"
        )
        XCTAssertEqual(
            MulticaAppLinkBuilder.target(for: issueThread),
            .issue(identifierOrId: "MUL-99")
        )

        let chatThread = ChatThread(
            id: ChatThread.directChatThreadId(sessionId: "session-abc"),
            title: "Mika",
            isGroup: false,
            kind: .directChat,
            participants: []
        )
        XCTAssertEqual(
            MulticaAppLinkBuilder.target(for: chatThread),
            .chatSession(sessionId: "session-abc")
        )
    }

    func testMissingWorkspaceSlugFallsBackGracefullyToAppBaseURL() {
        let profile = ServerProfile.cloud(workspaceId: "ws-only", workspaceSlug: nil)
        let links = MulticaAppLinkBuilder.links(for: .issue(identifierOrId: "MUL-1"), profile: profile)
        XCTAssertNil(links.desktopDeepLink)
        XCTAssertEqual(links.webURL?.absoluteString, "https://multica.ai")
        XCTAssertFalse(links.supportsExactDesktopRoute)
    }
}
