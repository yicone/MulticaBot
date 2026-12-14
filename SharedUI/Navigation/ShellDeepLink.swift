import Foundation
import Observation
import SwiftUI
import MulticaCore
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// A place in the shell that something outside the main window asks to show: a notification
/// tap, a Live Activity tap, the menu bar popover.
enum ShellDeepLink: Equatable, Sendable {
    case thread(threadId: String)
    /// A review gate's diff: the sheet on iOS, the Inspector on macOS.
    case review(issueId: String, threadId: String?, workspaceId: String? = nil)
    case run(runId: String, threadId: String)
    case inbox

    static let urlScheme = "multicabot"

    /// `multicabot://thread/<id>`, `multicabot://review/<issue>?thread=<id>&workspace=<wsId>`,
    /// `multicabot://run/<run>?thread=<id>`, `multicabot://inbox`.
    init?(url: URL) {
        guard url.scheme == Self.urlScheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let value = url.pathComponents.dropFirst().first
        let threadId = components.queryItems?.first { $0.name == "thread" }?.value
        let workspaceId = components.queryItems?.first { $0.name == "workspace" }?.value

        switch (url.host(), value) {
        case ("thread", let threadId?):
            self = .thread(threadId: threadId)
        case ("review", let issueId?):
            self = .review(issueId: issueId, threadId: threadId, workspaceId: workspaceId)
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
        case .review(let issueId, let threadId, let workspaceId):
            components.host = "review"
            components.path = "/\(issueId)"
            var items: [URLQueryItem] = []
            if let threadId {
                items.append(URLQueryItem(name: "thread", value: threadId))
            }
            if let workspaceId {
                items.append(URLQueryItem(name: "workspace", value: workspaceId))
            }
            components.queryItems = items.isEmpty ? nil : items
        case .run(let runId, let threadId):
            components.host = "run"
            components.path = "/\(runId)"
            components.queryItems = [URLQueryItem(name: "thread", value: threadId)]
        case .inbox:
            components.host = "inbox"
        }
        return components.url
    }

    var targetWorkspaceId: String? {
        switch self {
        case .review(_, _, let workspaceId):
            return workspaceId
        case .thread, .run, .inbox:
            return nil
        }
    }
}

/// Hands deep links from app-level code (notification delegate, menu bar) to the shell.
/// The link stays pending until a `MainRootView` with loaded data successfully opens it
/// and calls `markConsumed(id:)`.
@MainActor
@Observable
final class ShellDeepLinkCenter {
    static let shared = ShellDeepLinkCenter()

    private var buffer = PendingDeepLinkBuffer<ShellDeepLink>()

    var pendingRequest: PendingDeepLinkRequest<ShellDeepLink>? {
        buffer.current
    }

    var pending: ShellDeepLink? {
        buffer.current?.link
    }

    func open(_ link: ShellDeepLink) {
        buffer.enqueue(link)
    }

    func peek(now: Date = Date()) -> PendingDeepLinkRequest<ShellDeepLink>? {
        buffer.peek(now: now)
    }

    @discardableResult
    func markConsumed(id: UUID) -> Bool {
        buffer.markConsumed(id: id)
    }
}

extension MainShellRouter {
    /// Returns false when the data the link points at is not loaded yet.
    @discardableResult
    func open(_ link: ShellDeepLink, chatStore: ChatStore) -> Bool {
        switch link {
        case .inbox:
            showPendingDecisions()
            return true

        case .thread(let threadId):
            guard chatStore.threads.contains(where: { $0.id == threadId }) else { return false }
            openThread(threadId, in: chatStore)
            return true

        case .review(let issueId, let threadId, _):
            #if os(iOS)
            let isMobile = true
            #else
            let isMobile = false
            #endif
            guard let target = IssueNotificationNavigationPolicy.resolveReviewTarget(
                issueId: issueId,
                preferredThreadId: threadId,
                threads: chatStore.threads,
                messagesByThread: chatStore.messagesByThread,
                isMobilePlatform: isMobile
            ) else {
                return false
            }

            openThread(target.threadId, in: chatStore)

            if target.shouldAutoPresentDiff {
                let gate = chatStore.messages(for: target.threadId).last { item in
                    if case .reviewGate(let existingIssueId, _, _, _, _, _, _) = item.content {
                        return existingIssueId == issueId
                    }
                    return false
                }
                if let gate, let context = ReviewDiffContext(item: gate, threadId: target.threadId) {
                    presentDiff(context)
                }
            }
            return true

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

// MARK: - Outbound Multica Desktop Deep Link Launcher

/// Coordinates opening Issues, Direct Chats, Agents, and Runtimes in the locally installed
/// native Multica Desktop app (`ai.multica.desktop` / `multica://`), falling back cleanly
/// to a web URL prompt when Multica Desktop is not installed or fails to launch.
@MainActor
@Observable
final class MulticaAppLauncher {
    struct FallbackPrompt: Identifiable, Equatable {
        let id = UUID()
        let title: String
        let message: String
        let webURL: URL?
    }

    var fallbackPrompt: FallbackPrompt?

    var isDesktopAppInstalled: Bool {
        installedDesktopAppURL() != nil
    }

    func installedDesktopAppURL() -> URL? {
        #if os(macOS)
        if let appByBundle = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: MulticaAppLinkBuilder.desktopBundleIdentifier
        ) {
            return appByBundle
        }
        if let schemeProbe = URL(string: "\(MulticaAppLinkBuilder.desktopURLScheme)://"),
           let appByScheme = NSWorkspace.shared.urlForApplication(toOpen: schemeProbe) {
            return appByScheme
        }
        return nil
        #else
        return nil
        #endif
    }

    func open(
        _ target: MulticaLinkTarget,
        profile: ServerProfile?,
        preferWeb: Bool = false
    ) {
        let links = MulticaAppLinkBuilder.links(for: target, profile: profile)

        if preferWeb {
            if let webURL = links.webURL {
                openURLDirectly(webURL)
            } else {
                fallbackPrompt = FallbackPrompt(
                    title: "无法构造网页链接",
                    message: "当前 Workspace 尚未配置有效的服务器地址或 Slug，请在“设置”中完善连接配置。",
                    webURL: nil
                )
            }
            return
        }

        #if os(macOS)
        if let appURL = installedDesktopAppURL() {
            if let deepLink = links.desktopDeepLink {
                if NSWorkspace.shared.open(deepLink) {
                    return
                }
                fallbackPrompt = FallbackPrompt(
                    title: "未能唤起 Multica 应用",
                    message: "尝试通过 \(MulticaAppLinkBuilder.desktopURLScheme):// 链接打开“\(target.displayTitle)”失败，可改用浏览器打开网页版。",
                    webURL: links.webURL
                )
                return
            }

            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { [weak self] _, error in
                guard error != nil else { return }
                Task { @MainActor in
                    self?.fallbackPrompt = FallbackPrompt(
                        title: "未能启动 Multica 应用",
                        message: "无法启动本机 Multica 桌面端，可改用浏览器打开网页版。",
                        webURL: links.webURL
                    )
                }
            }
            return
        }

        fallbackPrompt = FallbackPrompt(
            title: "未检测到 Multica 应用",
            message: links.webURL != nil
                ? "未在本机检测到已安装的 Multica 桌面端（\(MulticaAppLinkBuilder.desktopBundleIdentifier)），可在浏览器中打开网页版查看“\(target.displayTitle)”。"
                : "未在本机检测到已安装的 Multica 桌面端，且当前未配置可回退的网页地址。",
            webURL: links.webURL
        )
        #elseif os(iOS)
        if let deepLink = links.desktopDeepLink {
            UIApplication.shared.open(deepLink, options: [:]) { [weak self] opened in
                guard !opened else { return }
                Task { @MainActor in
                    if let webURL = links.webURL {
                        self?.openURLDirectly(webURL)
                    } else {
                        self?.fallbackPrompt = FallbackPrompt(
                            title: "未检测到 Multica 应用",
                            message: "当前设备未安装 Multica 应用，且无可用的网页链接。",
                            webURL: nil
                        )
                    }
                }
            }
            return
        }
        if let webURL = links.webURL {
            openURLDirectly(webURL)
        } else {
            fallbackPrompt = FallbackPrompt(
                title: "无法打开链接",
                message: "当前 Workspace 缺少可用的 Multica 链接配置。",
                webURL: nil
            )
        }
        #endif
    }

    func openURLDirectly(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #elseif os(iOS)
        UIApplication.shared.open(url)
        #endif
    }
}

struct MulticaOpenAction {
    let isDesktopAppInstalled: Bool
    let openHandler: @MainActor (MulticaLinkTarget, Bool) -> Void

    @MainActor
    func callAsFunction(_ target: MulticaLinkTarget, preferWeb: Bool = false) {
        openHandler(target, preferWeb)
    }

    static let noop = MulticaOpenAction(isDesktopAppInstalled: false) { _, _ in }
}

private struct MulticaOpenActionKey: EnvironmentKey {
    static let defaultValue: MulticaOpenAction = .noop
}

extension EnvironmentValues {
    var multicaOpenAction: MulticaOpenAction {
        get { self[MulticaOpenActionKey.self] }
        set { self[MulticaOpenActionKey.self] = newValue }
    }
}

extension View {
    func multicaAppLaunchAlerts(launcher: MulticaAppLauncher) -> some View {
        alert(
            launcher.fallbackPrompt?.title ?? "",
            isPresented: Binding(
                get: { launcher.fallbackPrompt != nil },
                set: { if !$0 { launcher.fallbackPrompt = nil } }
            ),
            presenting: launcher.fallbackPrompt
        ) { prompt in
            if let webURL = prompt.webURL {
                Button("打开网页版") {
                    launcher.openURLDirectly(webURL)
                }
                Button("取消", role: .cancel) {}
            } else {
                Button("好的", role: .cancel) {}
            }
        } message: { prompt in
            Text(prompt.message)
        }
    }
}
