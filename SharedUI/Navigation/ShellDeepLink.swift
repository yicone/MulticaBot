import Foundation
import Observation
import MulticaCore

/// A place in the shell that something outside the main window asks to show: a notification
/// tap, a Live Activity tap, the menu bar popover.
enum ShellDeepLink: Equatable, Sendable {
    case thread(threadId: String)
    /// A review gate's diff: the sheet on iOS, the Inspector on macOS.
    case review(issueId: String, threadId: String?)
    case run(runId: String, threadId: String)
    case inbox

    static let urlScheme = "multicabot"

    /// `multicabot://thread/<id>`, `multicabot://review/<issue>?thread=<id>`,
    /// `multicabot://run/<run>?thread=<id>`, `multicabot://inbox`.
    init?(url: URL) {
        guard url.scheme == Self.urlScheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let value = url.pathComponents.dropFirst().first
        let threadId = components.queryItems?.first { $0.name == "thread" }?.value

        switch (url.host(), value) {
        case ("thread", let threadId?):
            self = .thread(threadId: threadId)
        case ("review", let issueId?):
            self = .review(issueId: issueId, threadId: threadId)
        case ("run", let runId?):
            guard let threadId else { return nil }
            self = .run(runId: runId, threadId: threadId)
        case ("inbox", _):
            self = .inbox
        default:
            return nil
        }
    }

    var url: URL? {
        var components = URLComponents()
        components.scheme = Self.urlScheme

        switch self {
        case .thread(let threadId):
            components.host = "thread"
            components.path = "/\(threadId)"
        case .review(let issueId, let threadId):
            components.host = "review"
            components.path = "/\(issueId)"
            components.queryItems = threadId.map { [URLQueryItem(name: "thread", value: $0)] }
        case .run(let runId, let threadId):
            components.host = "run"
            components.path = "/\(runId)"
            components.queryItems = [URLQueryItem(name: "thread", value: threadId)]
        case .inbox:
            components.host = "inbox"
        }
        return components.url
    }
}

/// Hands deep links from app-level code (notification delegate, menu bar) to the shell.
/// The link stays pending until a `MainRootView` with loaded data takes it.
@MainActor
@Observable
final class ShellDeepLinkCenter {
    static let shared = ShellDeepLinkCenter()

    private(set) var pending: ShellDeepLink?

    func open(_ link: ShellDeepLink) {
        pending = link
    }

    func take() -> ShellDeepLink? {
        defer { pending = nil }
        return pending
    }
}

extension MainShellRouter {
    /// Returns false when the data the link points at is not loaded yet.
    @discardableResult
    func open(_ link: ShellDeepLink, chatStore: ChatStore) -> Bool {
        switch link {
        case .inbox:
            #if os(iOS)
            selectedTab = .inbox
            #endif
            return true

        case .thread(let threadId):
            guard chatStore.threads.contains(where: { $0.id == threadId }) else { return false }
            openThread(threadId, in: chatStore)
            return true

        case .review(let issueId, let threadId):
            let threadIds = threadId.map { [$0] } ?? chatStore.threads.map(\.id)
            for candidate in threadIds {
                let gate = chatStore.messages(for: candidate).last { item in
                    if case .reviewGate(let existingIssueId, _, _, _, _, _, _) = item.content {
                        return existingIssueId == issueId
                    }
                    return false
                }
                if let gate, let context = ReviewDiffContext(item: gate, threadId: candidate) {
                    openThread(candidate, in: chatStore)
                    presentDiff(context)
                    return true
                }
            }
            return false

        case .run(let runId, let threadId):
            guard chatStore.threads.contains(where: { $0.id == threadId }) else { return false }
            openThread(threadId, in: chatStore)
            #if os(macOS)
            let run = chatStore.messages(for: threadId).last { item in
                if case .liveRunStatus(let existingRunId, _, _, _, _) = item.content {
                    return existingRunId == runId
                }
                return false
            }
            if let run {
                inspect(.run(threadId: threadId, messageId: run.id))
            }
            #endif
            return true
        }
    }
}
