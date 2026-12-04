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

    private let chatStore: ChatStore

    init(chatStore: ChatStore) {
        self.chatStore = chatStore
    }

    /// Sends `prompt` to the default Lead Agent thread and returns once it is on its way.
    func dispatch(_ prompt: String) async throws -> Receipt {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DispatchError.emptyPrompt
        }

        if chatStore.threads.isEmpty {
            await chatStore.loadInitialData()
        }
        guard let thread = chatStore.leadThread else {
            throw DispatchError.noLeadAgent
        }

        // The reply streams after the intent has returned; hold background time for it.
        let chatStore = chatStore
        let hold = BackgroundTaskHold()
        hold.begin(name: "DispatchMulticaTask")
        Task {
            await chatStore.sendPrompt(trimmed, in: thread.id)
            hold.end()
        }

        return Receipt(threadId: thread.id, threadTitle: thread.title, prompt: trimmed)
    }
}
#endif
