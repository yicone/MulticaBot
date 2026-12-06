import Foundation

/// Resource targets that MulticaBot can hand off to the native Multica Desktop app
/// (`multica://`) or the Multica web app.
public enum MulticaLinkTarget: Sendable, Equatable, Hashable {
    case workspace
    case issue(identifierOrId: String)
    case chatSession(sessionId: String)
    case chatWithAgent(agentId: String)
    case agent(agentId: String)
    case runtime(runtimeId: String)

    public var displayTitle: String {
        switch self {
        case .workspace:
            return "Workspace"
        case .issue(let ref):
            return "Issue \(ref)"
        case .chatSession:
            return "会话"
        case .chatWithAgent:
            return "Agent 对话"
        case .agent:
            return "Agent 详情"
        case .runtime:
            return "Runtime 详情"
        }
    }
}

/// Pair of native Desktop deep link and canonical web fallback URL for a Multica resource.
public struct MulticaResolvedLinks: Sendable, Equatable {
    /// `multica://open/...` URL understood by Multica Desktop (`ai.multica.desktop`).
    public let desktopDeepLink: URL?
    /// Canonical web URL (e.g. `https://multica.ai/<slug>/issues/MUL-42`).
    public let webURL: URL?
    /// `true` when Multica Desktop's `handleDeepLink` routes directly to this exact resource
    /// (`multica://open/issue?url=...` and `multica://open/chat?url=...`), rather than
    /// opening the workspace root in the desktop app.
    public let supportsExactDesktopRoute: Bool

    public init(
        desktopDeepLink: URL?,
        webURL: URL?,
        supportsExactDesktopRoute: Bool
    ) {
        self.desktopDeepLink = desktopDeepLink
        self.webURL = webURL
        self.supportsExactDesktopRoute = supportsExactDesktopRoute
    }
}

/// Builds `multica://` deep links and canonical web URLs matching Multica Desktop's
/// `handleDeepLink` / `parseIssueDeepLink` contract (`apps/desktop/src/main/index.ts`).
public enum MulticaAppLinkBuilder: Sendable {
    public static let desktopBundleIdentifier = "ai.multica.desktop"
    public static let desktopURLScheme = "multica"
    public static let defaultCloudWebAppURL = URL(string: "https://multica.ai")!

    /// Derives the Multica web/desktop `appUrl` origin from a `ServerProfile`'s API `baseURL`.
    ///
    /// Multica Desktop validates `new URL(deepLink.searchParams.get("url")).origin === new URL(appUrl).origin`,
    /// where Cloud uses `apiUrl = https://api.multica.ai` and `appUrl = https://multica.ai`, and local dev
    /// uses `apiUrl = http://localhost:8080` and `appUrl = http://localhost:3000`.
    public static func webAppBaseURL(from apiBaseURL: URL) -> URL {
        guard var components = URLComponents(url: apiBaseURL, resolvingAgainstBaseURL: false) else {
            return defaultCloudWebAppURL
        }
        let host = (components.host ?? "").lowercased()

        if host == "api.multica.ai" {
            components.scheme = "https"
            components.host = "multica.ai"
            components.port = nil
            components.path = ""
        } else if (host == "localhost" || host == "127.0.0.1") && components.port == 8080 {
            components.port = 3000
            components.path = ""
        } else if host.hasPrefix("api."), host.count > 4 {
            components.host = String(host.dropFirst(4))
            components.path = stripTrailingAPIPath(components.path)
        } else {
            components.path = stripTrailingAPIPath(components.path)
        }

        components.query = nil
        components.fragment = nil
        return components.url ?? defaultCloudWebAppURL
    }

    public static func links(
        for target: MulticaLinkTarget,
        profile: ServerProfile?
    ) -> MulticaResolvedLinks {
        let appBaseURL = profile.map { webAppBaseURL(from: $0.baseURL) } ?? defaultCloudWebAppURL
        let rawSlug = profile?.workspaceSlug?.trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = (rawSlug?.isEmpty == false) ? rawSlug : nil

        guard let slug else {
            return MulticaResolvedLinks(
                desktopDeepLink: nil,
                webURL: appBaseURL,
                supportsExactDesktopRoute: false
            )
        }

        switch target {
        case .workspace:
            let webURL = buildWebURL(base: appBaseURL, pathSegments: [slug, "issues"])
            let chatRoot = buildWebURL(base: appBaseURL, pathSegments: [slug, "chat"])
            let deepLink = chatRoot.flatMap { buildDesktopDeepLink(kind: "chat", webURL: $0) }
            return MulticaResolvedLinks(
                desktopDeepLink: deepLink,
                webURL: webURL,
                supportsExactDesktopRoute: true
            )

        case .issue(let identifierOrId):
            let trimmed = identifierOrId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return links(for: .workspace, profile: profile)
            }
            let webURL = buildWebURL(base: appBaseURL, pathSegments: [slug, "issues", trimmed])
            let deepLink = webURL.flatMap { buildDesktopDeepLink(kind: "issue", webURL: $0) }
            return MulticaResolvedLinks(
                desktopDeepLink: deepLink,
                webURL: webURL,
                supportsExactDesktopRoute: deepLink != nil
            )

        case .chatSession(let sessionId):
            let trimmed = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
            let queryItems = trimmed.isEmpty ? nil : [URLQueryItem(name: "session", value: trimmed)]
            let webURL = buildWebURL(base: appBaseURL, pathSegments: [slug, "chat"], queryItems: queryItems)
            let deepLink = webURL.flatMap { buildDesktopDeepLink(kind: "chat", webURL: $0) }
            return MulticaResolvedLinks(
                desktopDeepLink: deepLink,
                webURL: webURL,
                supportsExactDesktopRoute: deepLink != nil
            )

        case .chatWithAgent(let agentId):
            let trimmed = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
            let queryItems = trimmed.isEmpty ? nil : [URLQueryItem(name: "agent", value: trimmed)]
            let webURL = buildWebURL(base: appBaseURL, pathSegments: [slug, "chat"], queryItems: queryItems)
            // Multica Desktop's `parseChatPath` strips unknown query params and only accepts `?session=`,
            // so hand off `/<slug>/chat` to focus the workspace chat inside the desktop app.
            let chatRoot = buildWebURL(base: appBaseURL, pathSegments: [slug, "chat"])
            let deepLink = chatRoot.flatMap { buildDesktopDeepLink(kind: "chat", webURL: $0) }
            return MulticaResolvedLinks(
                desktopDeepLink: deepLink,
                webURL: webURL,
                supportsExactDesktopRoute: false
            )

        case .agent(let agentId):
            let trimmed = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
            let segments = trimmed.isEmpty ? [slug, "agents"] : [slug, "agents", trimmed]
            let webURL = buildWebURL(base: appBaseURL, pathSegments: segments)
            let chatRoot = buildWebURL(base: appBaseURL, pathSegments: [slug, "chat"])
            let deepLink = chatRoot.flatMap { buildDesktopDeepLink(kind: "chat", webURL: $0) }
            return MulticaResolvedLinks(
                desktopDeepLink: deepLink,
                webURL: webURL,
                supportsExactDesktopRoute: false
            )

        case .runtime(let runtimeId):
            let trimmed = runtimeId.trimmingCharacters(in: .whitespacesAndNewlines)
            let segments = trimmed.isEmpty ? [slug, "runtimes"] : [slug, "runtimes", trimmed]
            let webURL = buildWebURL(base: appBaseURL, pathSegments: segments)
            let chatRoot = buildWebURL(base: appBaseURL, pathSegments: [slug, "chat"])
            let deepLink = chatRoot.flatMap { buildDesktopDeepLink(kind: "chat", webURL: $0) }
            return MulticaResolvedLinks(
                desktopDeepLink: deepLink,
                webURL: webURL,
                supportsExactDesktopRoute: false
            )
        }
    }

    public static func target(for thread: ChatThread) -> MulticaLinkTarget {
        switch thread.kind {
        case .issue:
            let ref = thread.issueIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let ref, !ref.isEmpty {
                return .issue(identifierOrId: ref)
            }
            if let active = thread.activeIssueId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !active.isEmpty {
                return .issue(identifierOrId: active)
            }
            return .issue(identifierOrId: thread.backendResourceId)

        case .directChat:
            return .chatSession(sessionId: thread.backendResourceId)

        case .squad:
            if let active = thread.activeIssueId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !active.isEmpty {
                return .issue(identifierOrId: active)
            }
            return .workspace
        }
    }

    public static func links(
        for thread: ChatThread,
        profile: ServerProfile?
    ) -> MulticaResolvedLinks {
        links(for: target(for: thread), profile: profile)
    }

    private static func buildWebURL(
        base: URL,
        pathSegments: [String],
        queryItems: [URLQueryItem]? = nil
    ) -> URL? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let encodedSegments = pathSegments.map { segment in
            segment.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? segment
        }
        let prefix = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let joined = encodedSegments.joined(separator: "/")
        components.path = prefix.isEmpty ? "/\(joined)" : "/\(prefix)/\(joined)"
        components.queryItems = queryItems
        components.fragment = nil
        return components.url
    }

    private static func buildDesktopDeepLink(kind: String, webURL: URL) -> URL? {
        var components = URLComponents()
        components.scheme = desktopURLScheme
        components.host = "open"
        components.path = "/\(kind)"
        components.queryItems = [URLQueryItem(name: "url", value: webURL.absoluteString)]
        return components.url
    }

    private static func stripTrailingAPIPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty || trimmed.lowercased() == "api" {
            return ""
        }
        if trimmed.lowercased().hasSuffix("/api") {
            let shortened = String(trimmed.dropLast(4))
            return shortened.isEmpty ? "" : "/\(shortened)"
        }
        return "/\(trimmed)"
    }
}
