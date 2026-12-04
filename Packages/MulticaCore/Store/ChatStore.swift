import Foundation
import Observation

@MainActor
@Observable
public final class ChatStore {
    public private(set) var threads: [ChatThread]
    public var selectedThreadId: String?
    public private(set) var messagesByThread: [String: [ChatMessageItem]]
    public private(set) var activeStreamingThreadIds: Set<String> = []
    public var composerDraftByThread: [String: String] = [:]
    public private(set) var isLoading: Bool = false
    public private(set) var lastErrorMessage: String?

    public var onAgentStatusChanged: (@MainActor (String, AgentStatus) -> Void)?

    private let service: any MulticaServiceProtocol

    public init(
        service: any MulticaServiceProtocol = MockMulticaService(),
        initialThreads: [ChatThread] = [],
        initialMessagesByThread: [String: [ChatMessageItem]] = [:]
    ) {
        self.service = service
        self.threads = initialThreads
        self.messagesByThread = initialMessagesByThread
        self.selectedThreadId = initialThreads.first?.id
    }

    public var selectedThread: ChatThread? {
        guard let selectedThreadId else { return nil }
        return threads.first { $0.id == selectedThreadId }
    }

    public var pendingReviewCount: Int {
        messagesByThread.values.reduce(0) { partialResult, messages in
            let count = messages.reduce(0) { acc, item in
                if case .reviewGate(_, _, _, _, _, _, let status) = item.content, status == .pending {
                    return acc + 1
                }
                return acc
            }
            return partialResult + count
        }
    }

    public func messages(for threadId: String) -> [ChatMessageItem] {
        messagesByThread[threadId] ?? []
    }

    public func isThreadRunning(_ threadId: String) -> Bool {
        if activeStreamingThreadIds.contains(threadId) {
            return true
        }
        return threads.first(where: { $0.id == threadId })?.hasRunningAgent ?? false
    }

    public func composerDraft(for threadId: String) -> String {
        composerDraftByThread[threadId] ?? ""
    }

    public func setComposerDraft(_ text: String, for threadId: String) {
        composerDraftByThread[threadId] = text
    }

    public func selectThread(_ threadId: String) {
        selectedThreadId = threadId
        if let index = threads.firstIndex(where: { $0.id == threadId }) {
            threads[index].unreadCount = 0
        }
    }

    public func loadInitialData() async {
        isLoading = true
        lastErrorMessage = nil
        defer { isLoading = false }

        do {
            let fetchedThreads = try await service.fetchThreads()
            threads = fetchedThreads

            var loadedMessages: [String: [ChatMessageItem]] = [:]
            for thread in fetchedThreads {
                loadedMessages[thread.id] = try await service.fetchMessages(for: thread.id)
            }
            messagesByThread = loadedMessages

            if selectedThreadId == nil || !fetchedThreads.contains(where: { $0.id == selectedThreadId }) {
                selectedThreadId = fetchedThreads.first?.id
            }
        } catch {
            lastErrorMessage = String(describing: error)
        }
    }

    public func sendPrompt(
        _ text: String,
        attachments: [URL] = [],
        in threadId: String
    ) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }

        lastErrorMessage = nil
        composerDraftByThread[threadId] = ""

        let promptItem = ChatMessageItem.userPrompt(text: trimmed, attachments: attachments)
        appendMessage(promptItem, to: threadId)
        touchThreadActivity(threadId)

        activeStreamingThreadIds.insert(threadId)
        defer { activeStreamingThreadIds.remove(threadId) }

        do {
            let stream = try await service.sendMessage(text: trimmed, attachments: attachments, in: threadId)
            for await update in stream {
                applyStreamUpdate(update, in: threadId)
            }
        } catch {
            lastErrorMessage = String(describing: error)
        }
    }

    public func runDemoSimulation(
        prompt: String = "Add rate-limiting middleware with unit tests",
        in threadId: String? = nil
    ) async {
        guard let targetThreadId = threadId ?? selectedThreadId ?? threads.first?.id else { return }
        await sendPrompt(prompt, in: targetThreadId)
    }

    public func approveReview(messageId: UUID, in threadId: String) async {
        await transitionReviewGate(
            messageId: messageId,
            in: threadId,
            to: .approved,
            comment: nil
        )
    }

    public func requestChanges(
        messageId: UUID,
        in threadId: String,
        comment: String? = nil
    ) async {
        let agentHandle = threads
            .first(where: { $0.id == threadId })?
            .primaryAgent?
            .name
            .replacingOccurrences(of: " ", with: "") ?? "Agent"

        let prefix = "@\(agentHandle) 修改意见: "
        if let comment, !comment.isEmpty {
            composerDraftByThread[threadId] = comment
        } else {
            composerDraftByThread[threadId] = prefix
        }

        await transitionReviewGate(
            messageId: messageId,
            in: threadId,
            to: .changesRequested,
            comment: comment
        )
    }

    public func rejectReview(
        messageId: UUID,
        in threadId: String,
        reason: String? = nil
    ) async {
        await transitionReviewGate(
            messageId: messageId,
            in: threadId,
            to: .rejected,
            comment: reason
        )
    }

    public func selectBlockerOption(
        _ option: String,
        messageId: UUID,
        in threadId: String
    ) async {
        guard var list = messagesByThread[threadId],
              let index = list.firstIndex(where: { $0.id == messageId }),
              case .blockerQuestion(let issueId, let prompt, let options, _) = list[index].content else {
            return
        }

        let previousContent = list[index].content
        list[index].content = .blockerQuestion(
            issueId: issueId,
            prompt: prompt,
            options: options,
            selectedOption: option
        )
        messagesByThread[threadId] = list
        touchThreadActivity(threadId)

        do {
            try await service.answerBlocker(option: option, for: issueId, in: threadId)
        } catch {
            var reverted = messagesByThread[threadId] ?? []
            if let revertIndex = reverted.firstIndex(where: { $0.id == messageId }) {
                reverted[revertIndex].content = previousContent
                messagesByThread[threadId] = reverted
            }
            lastErrorMessage = String(describing: error)
        }
    }

    private func transitionReviewGate(
        messageId: UUID,
        in threadId: String,
        to decision: ReviewDecision,
        comment: String?
    ) async {
        guard var list = messagesByThread[threadId],
              let index = list.firstIndex(where: { $0.id == messageId }),
              case .reviewGate(
                let issueId,
                let title,
                let filesChanged,
                let additions,
                let deletions,
                let summary,
                _
              ) = list[index].content else {
            return
        }

        let previousContent = list[index].content
        list[index].content = .reviewGate(
            issueId: issueId,
            title: title,
            filesChanged: filesChanged,
            additions: additions,
            deletions: deletions,
            summary: summary,
            status: decision
        )
        messagesByThread[threadId] = list
        touchThreadActivity(threadId)

        if let primaryAgentId = threads.first(where: { $0.id == threadId })?.primaryAgent?.id {
            let nextAgentStatus: AgentStatus = decision == .pending ? .waitingReview : .idle
            updateParticipantStatus(agentId: primaryAgentId, status: nextAgentStatus)
        }

        do {
            try await service.submitReviewDecision(decision, for: issueId, in: threadId, comment: comment)
        } catch {
            var reverted = messagesByThread[threadId] ?? []
            if let revertIndex = reverted.firstIndex(where: { $0.id == messageId }) {
                reverted[revertIndex].content = previousContent
                messagesByThread[threadId] = reverted
            }
            lastErrorMessage = String(describing: error)
        }
    }

    private func applyStreamUpdate(_ update: ChatStreamUpdate, in threadId: String) {
        switch update {
        case .upsertMessage(let message):
            var list = messagesByThread[threadId] ?? []
            if let index = list.firstIndex(where: { $0.id == message.id }) {
                list[index] = message
            } else {
                list.append(message)
            }
            messagesByThread[threadId] = list
            touchThreadActivity(threadId)

        case .appendAgentTextDelta(let messageId, let delta, let isStreaming):
            var list = messagesByThread[threadId] ?? []
            if let index = list.firstIndex(where: { $0.id == messageId }),
               case .agentText(let existingMarkdown, _) = list[index].content {
                list[index].content = .agentText(
                    markdown: existingMarkdown + delta,
                    isStreaming: isStreaming
                )
            } else {
                list.append(
                    ChatMessageItem.agentText(
                        id: messageId,
                        markdown: delta,
                        isStreaming: isStreaming
                    )
                )
            }
            messagesByThread[threadId] = list
            touchThreadActivity(threadId)

        case .updateRunStatus(
            let messageId,
            let runId,
            let currentStep,
            let elapsedSeconds,
            let appendLog,
            let isCompleted
        ):
            var list = messagesByThread[threadId] ?? []
            if let index = list.firstIndex(where: { $0.id == messageId }),
               case .liveRunStatus(_, _, _, var existingLogs, _) = list[index].content {
                if let appendLog {
                    existingLogs.append(appendLog)
                }
                list[index].content = .liveRunStatus(
                    runId: runId,
                    currentStep: currentStep,
                    elapsedSeconds: elapsedSeconds,
                    logs: existingLogs,
                    isCompleted: isCompleted
                )
            } else {
                let logs = appendLog.map { [$0] } ?? []
                list.append(
                    ChatMessageItem.liveRunStatus(
                        id: messageId,
                        runId: runId,
                        currentStep: currentStep,
                        elapsedSeconds: elapsedSeconds,
                        logs: logs,
                        isCompleted: isCompleted
                    )
                )
            }
            messagesByThread[threadId] = list
            touchThreadActivity(threadId)

        case .agentStatusChanged(let agentId, let status):
            updateParticipantStatus(agentId: agentId, status: status)
        }
    }

    private func appendMessage(_ message: ChatMessageItem, to threadId: String) {
        var list = messagesByThread[threadId] ?? []
        list.append(message)
        messagesByThread[threadId] = list
    }

    private func touchThreadActivity(_ threadId: String) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }) else { return }
        threads[index].lastActivityAt = Date()
    }

    private func updateParticipantStatus(agentId: String, status: AgentStatus) {
        for threadIndex in threads.indices {
            for participantIndex in threads[threadIndex].participants.indices {
                if threads[threadIndex].participants[participantIndex].id == agentId {
                    threads[threadIndex].participants[participantIndex].status = status
                }
            }
        }
        onAgentStatusChanged?(agentId, status)
    }
}
