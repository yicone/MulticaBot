#if os(iOS)
import Foundation
import MulticaCore

/// Dispatches a task on behalf of `DispatchMulticaTaskIntent`, which may run while the app
/// is in the background or was launched just for the intent.
@MainActor
final class MulticaTaskDispatcher {
    struct Receipt: Sendable {
        let threadId: String
        let threadTitle: String
        let prompt: String
        /// Runs that existed before the dispatch, to tell the new one apart.
        let knownRunIds: Set<String>
    }

    enum DispatchError: Error, CustomLocalizedStringResourceConvertible {
        case emptyPrompt
        case noLeadAgent

        var localizedStringResource: LocalizedStringResource {
            switch self {
            case .emptyPrompt:
                return "任务描述不能为空。"
            case .noLeadAgent:
                return "没有可用的 Lead Agent 会话，请先打开 MulticaBot 完成连接。"
            }
        }
    }

    /// How long `waitForRunStart` gives the agent to turn the prompt into a run.
    private static let runStartTimeout: Duration = .seconds(6)

    /// Brings Live Activities in line with the store before returning.
    var syncLiveActivities: (@MainActor () async -> Void)?
    /// Ensures Live credentials & service are bootstrapped when launched in the background.
    var ensureBootstrapped: (@MainActor () async -> Void)?

    private let chatStore: ChatStore

    init(
        chatStore: ChatStore,
        ensureBootstrapped: (@MainActor () async -> Void)? = nil
    ) {
        self.chatStore = chatStore
        self.ensureBootstrapped = ensureBootstrapped
    }

    /// Sends `prompt` to the default Lead Agent thread and returns once it is on its way.
    func dispatch(_ prompt: String) async throws -> Receipt {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DispatchError.emptyPrompt
        }

        if let ensureBootstrapped {
            await ensureBootstrapped()
        }
        if chatStore.threads.isEmpty {
            await chatStore.loadInitialData()
        }
        guard let thread = chatStore.leadThread else {
            throw DispatchError.noLeadAgent
        }
        // Lets the Live Activity controller record the runs that exist before this one.
        await syncLiveActivities?()
        let knownRunIds = Set(chatStore.runActivitySnapshots.map(\.id))

        // The reply streams after the intent has returned; hold background time for it.
        let chatStore = chatStore
        let hold = BackgroundTaskHold()
        hold.begin(name: "DispatchMulticaTask")
        Task {
            await chatStore.sendPrompt(trimmed, in: thread.id)
            hold.end()
        }

        return Receipt(threadId: thread.id, threadTitle: thread.title, prompt: trimmed, knownRunIds: knownRunIds)
    }

    /// Waits for the dispatched prompt to start a run and has its Live Activity requested.
    ///
    /// iOS lets a background app start an activity only while a `LiveActivityIntent` is
    /// being performed, so the intent calls this before it returns. When no run shows up in
    /// time the activity starts later, once the app is in the foreground.
    @discardableResult
    func waitForRunStart(after receipt: Receipt) async -> Bool {
        let deadline = ContinuousClock.now + Self.runStartTimeout
        while ContinuousClock.now < deadline {
            let hasNewRun = chatStore.activeRuns.contains { run in
                run.threadId == receipt.threadId && !receipt.knownRunIds.contains(run.id)
            }
            if hasNewRun {
                await syncLiveActivities?()
                return true
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return false
    }
}
#endif
