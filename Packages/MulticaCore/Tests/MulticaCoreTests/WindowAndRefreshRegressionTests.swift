import Foundation
import XCTest
#if os(macOS)
import AppKit
#endif
@testable import MulticaCore

@MainActor
final class WindowAndRefreshRegressionTests: XCTestCase {

    func testWindowFrameClampShrinksOversizedHeightWidthAndOrigin() {
        let visible = WindowFrameRect(x: 0, y: 0, width: 1920, height: 1050)
        let oversized = WindowFrameRect(x: -40, y: -548, width: 2560, height: 1961)
        let clamped = WindowFrameClampPolicy.clamped(oversized, to: visible)

        XCTAssertEqual(clamped.width, 1920)
        XCTAssertEqual(clamped.height, 1050)
        XCTAssertEqual(clamped.x, 0)
        XCTAssertEqual(clamped.y, 0)
        XCTAssertLessThanOrEqual(clamped.maxX, visible.maxX)
        XCTAssertLessThanOrEqual(clamped.maxY, visible.maxY)
        XCTAssertTrue(WindowFrameClampPolicy.needsClamp(oversized, to: visible))
    }

    func testWindowFrameClampLeavesFittingFrameUnchanged() {
        let visible = WindowFrameRect(x: 2560, y: 0, width: 1920, height: 1050)
        let fitting = WindowFrameRect(x: 2920, y: 125, width: 1200, height: 800)
        XCTAssertEqual(WindowFrameClampPolicy.clamped(fitting, to: visible), fitting)
        XCTAssertFalse(WindowFrameClampPolicy.needsClamp(fitting, to: visible))
    }

    func testWindowFrameClampNudgesOffscreenOriginBackInsideVisibleFrame() {
        let visible = WindowFrameRect(x: 0, y: 49, width: 2560, height: 1361)
        let hanging = WindowFrameRect(x: 2000, y: -200, width: 1200, height: 800)
        let clamped = WindowFrameClampPolicy.clamped(hanging, to: visible)
        XCTAssertEqual(clamped.width, 1200)
        XCTAssertEqual(clamped.height, 800)
        XCTAssertGreaterThanOrEqual(clamped.x, visible.x)
        XCTAssertGreaterThanOrEqual(clamped.y, visible.y)
        XCTAssertLessThanOrEqual(clamped.maxX, visible.maxX)
        XCTAssertLessThanOrEqual(clamped.maxY, visible.maxY)
    }

    func testProseRenderCacheKeyIncludesAppearance() {
        let light = ProseRenderCacheKey.make(sourceKey: "hello", appearance: .light)
        let dark = ProseRenderCacheKey.make(sourceKey: "hello", appearance: .dark)
        XCTAssertNotEqual(light, dark)
        XCTAssertTrue(light.hasSuffix("light"))
        XCTAssertTrue(dark.hasSuffix("dark"))
        XCTAssertEqual(ProseAppearanceToken(isDark: true), .dark)
        XCTAssertEqual(ProseAppearanceToken(isDark: false), .light)
    }

    #if os(macOS)
    func testDynamicProseForegroundResolvesBrightInDarkModeAndDarkInLightMode() {
        func bodyColor(named appearanceName: NSAppearance.Name) -> NSColor {
            let appearance = NSAppearance(named: appearanceName)!
            let text = NSMutableAttributedString(string: "Paragraph")
            var resolved = NSColor.black
            appearance.performAsCurrentDrawingAppearance {
                SelectableProseMeasuring.applyDynamicForegroundColors(
                    to: text,
                    range: NSRange(location: 0, length: text.length),
                    isLightText: false
                )
                let raw = text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as! NSColor
                resolved = raw.usingColorSpace(.sRGB) ?? raw
            }
            return resolved
        }

        let dark = bodyColor(named: .darkAqua)
        let light = bodyColor(named: .aqua)
        XCTAssertGreaterThan(dark.redComponent, 0.75, "Dark Mode labelColor must stay bright, not near-black")
        XCTAssertGreaterThan(dark.greenComponent, 0.75)
        XCTAssertGreaterThan(dark.blueComponent, 0.75)
        XCTAssertLessThan(light.redComponent, 0.2, "Light Mode labelColor must stay dark")
        XCTAssertLessThan(light.greenComponent, 0.2)
        XCTAssertLessThan(light.blueComponent, 0.2)
        XCTAssertNotEqual(dark, light)
    }
    #endif

    func testManualRefreshHoldsPendingDecisionCountUntilSessionsAndIssuesFinish() async {
        let chat = ChatThread(
            id: ChatThread.directChatThreadId(sessionId: "sess-hold"),
            title: "Hold Chat",
            isGroup: false,
            kind: .directChat,
            participants: [],
            unreadCount: 0
        )
        let issue = ChatThread(
            id: ChatThread.issueThreadId(issueId: "iss-hold"),
            title: "Hold Issue",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-hold",
            issueIdentifier: "MUL-51"
        )
        let chatDecision = ChatMessageItem.blockerQuestion(
            issueId: "app-request:chat",
            prompt: "Approve chat tool?",
            options: ["Yes", "No"]
        )
        let issueDecision = ChatMessageItem.reviewGate(
            issueId: "iss-hold",
            title: "Review",
            filesChanged: 1,
            additions: 2,
            deletions: 0,
            summary: "please review"
        )

        let gate = RefreshHoldGate()
        let service = GatedRefreshService(
            gate: gate,
            threads: [chat, issue],
            messagesByThread: [
                chat.id: [chatDecision],
                issue.id: [issueDecision]
            ]
        )
        let store = ChatStore(
            service: service,
            mode: .live,
            initialThreads: [chat, issue],
            initialMessagesByThread: [
                chat.id: [chatDecision],
                issue.id: [issueDecision]
            ]
        )
        let baseline = store.pendingDecisionCount
        XCTAssertGreaterThanOrEqual(baseline, 2)
        let baselineItems = store.pendingLeadDecisionItems.map(\.id)

        let refreshTask = Task { @MainActor in
            await store.refreshThreadListPreservingSelection()
        }

        await gate.waitUntilFetchStarted()
        XCTAssertEqual(store.pendingDecisionCount, baseline)
        XCTAssertEqual(store.pendingLeadDecisionItems.map(\.id), baselineItems)
        XCTAssertTrue(store.isPendingDecisionPublicationHeld)

        // Mid-refresh the live synthesizer would otherwise publish a partial count.
        store.applySSEEvent(.messageUpserted(
            threadId: chat.id,
            message: ChatMessageItem.blockerQuestion(
                issueId: "app-request:chat-2",
                prompt: "Second approval?",
                options: ["A", "B"]
            )
        ))
        XCTAssertEqual(store.pendingDecisionCount, baseline)
        XCTAssertEqual(store.pendingLeadDecisionItems.map(\.id), baselineItems)

        await gate.releaseFetch()
        await refreshTask.value

        XCTAssertFalse(store.isPendingDecisionPublicationHeld)
        XCTAssertGreaterThan(store.pendingDecisionCount, baseline)
        XCTAssertEqual(store.settledPendingDecisionCount, store.pendingDecisionCount)
        XCTAssertEqual(store.threads.map(\.id).sorted(), [chat.id, issue.id].sorted())
    }
}

private actor RefreshHoldGate {
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var fetchWaiters: [CheckedContinuation<Void, Never>] = []
    private var released = false

    func markFetchStarted() {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func waitUntilFetchStarted() async {
        if started { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func waitForRelease() async {
        if released { return }
        await withCheckedContinuation { continuation in
            fetchWaiters.append(continuation)
        }
    }

    func releaseFetch() {
        released = true
        let waiters = fetchWaiters
        fetchWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private struct GatedRefreshService: MulticaServiceProtocol {
    let gate: RefreshHoldGate
    let threads: [ChatThread]
    let messagesByThread: [String: [ChatMessageItem]]

    func fetchAgents() async throws -> [AgentContact] { [] }
    func fetchRuntimes() async throws -> [RuntimeNode] { [] }
    func fetchThreads() async throws -> [ChatThread] {
        await gate.markFetchStarted()
        await gate.waitForRelease()
        return threads
    }
    func fetchMessages(for threadId: String) async throws -> [ChatMessageItem] {
        messagesByThread[threadId] ?? []
    }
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
