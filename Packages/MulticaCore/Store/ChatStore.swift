import Foundation
import Observation

/// Load state of one issue's review diff.
public enum DiffLoadState: Sendable, Equatable {
    case idle
    case loading
    case loaded([DiffFile])
    case loadedPRFallback(pullRequests: [MulticaPullRequest], notice: String)
    case failed(String)
}

@MainActor
@Observable
public final class ChatStore {
    public private(set) var threads: [ChatThread]
    public var selectedThreadId: String?
    public private(set) var messagesByThread: [String: [ChatMessageItem]]
    public private(set) var activeStreamingThreadIds: Set<String> = []
    public var composerDraftByThread: [String: String] = [:]
    public private(set) var mode: MulticaDataSourceMode
    public private(set) var connectionState: MulticaConnectionState = .disconnected
    public private(set) var isLoading: Bool = false
    public private(set) var lastErrorMessage: String?
    /// Parsed review diffs keyed by issue id, loaded on demand by `loadDiff`.
    public private(set) var diffStateByIssue: [String: DiffLoadState] = [:]
    /// Linked pull requests keyed by issue id (`GET /api/issues/{id}/pull-requests`).
    public private(set) var pullRequestsByIssue: [String: [MulticaPullRequest]] = [:]
    /// Suggested quick actions pushed via `chat:quick_actions` keyed by thread id.
    public private(set) var quickActionsByThread: [String: [ChatQuickAction]] = [:]

    public var onAgentStatusChanged: (@MainActor (String, AgentStatus) -> Void)?
    public var onSSEEvent: (@MainActor (MulticaSSEEvent) -> Void)?

    @ObservationIgnored
    private var service: any MulticaServiceProtocol
    @ObservationIgnored
    private var activeStreamCountByThread: [String: Int] = [:]
    @ObservationIgnored
    private var streamingMessageIdsByThread: [String: Set<UUID>] = [:]
    @ObservationIgnored
    private var sseTask: Task<Void, Never>?

    public init(
        service: any MulticaServiceProtocol = MockMulticaService(),
        mode: MulticaDataSourceMode? = nil,
        initialThreads: [ChatThread] = [],
        initialMessagesByThread: [String: [ChatMessageItem]] = [:]
    ) {
        self.service = service
        self.mode = mode ?? (service is MockMulticaService ? .mock : .live)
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

    public func setService(_ service: any MulticaServiceProtocol, mode: MulticaDataSourceMode) {
        stopEventStream()
        self.service = service
        self.mode = mode
        self.lastErrorMessage = nil
        self.diffStateByIssue = [:]
        self.pullRequestsByIssue = [:]
        self.quickActionsByThread = [:]
    }

    public func pullRequests(forIssueId issueId: String) -> [MulticaPullRequest] {
        pullRequestsByIssue[issueId] ?? []
    }

    public func quickActions(for threadId: String) -> [ChatQuickAction] {
        quickActionsByThread[threadId] ?? []
    }

    public func setConnectionState(_ state: MulticaConnectionState) {
        connectionState = state
    }

    public func messages(for threadId: String) -> [ChatMessageItem] {
        messagesByThread[threadId] ?? []
    }

    public func isThreadRunning(_ threadId: String) -> Bool {
        if activeStreamingThreadIds.contains(threadId) || activeRunId(for: threadId) != nil {
            return true
        }
        guard let thread = threads.first(where: { $0.id == threadId }) else {
            return false
        }
        // A Squad shares participants with their 1:1 threads; only runs/streams belonging to
        // this thread itself should route new prompts into steering.
        if thread.isGroup {
            return false
        }
        return thread.hasRunningAgent
    }

    public func activeRunId(for threadId: String) -> String? {
        guard let messages = messagesByThread[threadId] else { return nil }
        for item in messages.reversed() {
            if case .liveRunStatus(let runId, _, _, _, let isCompleted) = item.content, !isCompleted {
                return runId
            }
        }
        return nil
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
            lastErrorMessage = error.localizedDescription
        }
    }

    public func sendPrompt(
        _ text: String,
        attachments: [URL] = [],
        in threadId: String
    ) async {
        if isThreadRunning(threadId) {
            await steerRunningAgent(text, attachments: attachments, in: threadId)
            return
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }

        lastErrorMessage = nil
        composerDraftByThread[threadId] = ""
        quickActionsByThread[threadId] = []

        let promptItem = ChatMessageItem.userPrompt(text: trimmed, attachments: attachments)
        appendMessage(promptItem, to: threadId)
        touchThreadActivity(threadId)

        beginStreaming(in: threadId)
        defer { endStreaming(in: threadId) }

        do {
            let stream = try await service.sendMessage(text: trimmed, attachments: attachments, in: threadId)
            for await update in stream {
                applyStreamUpdate(update, in: threadId)
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    /// Sends real-time steering instructions to an already running agent in `threadId`.
    public func steerRunningAgent(
        _ text: String,
        attachments: [URL] = [],
        in threadId: String,
        runId: String? = nil
    ) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }

        lastErrorMessage = nil
        composerDraftByThread[threadId] = ""
        quickActionsByThread[threadId] = []

        let promptItem = ChatMessageItem.userPrompt(text: trimmed, attachments: attachments)
        appendMessage(promptItem, to: threadId)
        touchThreadActivity(threadId)

        let targetRunId = runId ?? activeRunId(for: threadId)

        beginStreaming(in: threadId)
        defer { endStreaming(in: threadId) }

        do {
            let stream = try await service.steerAgent(
                text: trimmed,
                attachments: attachments,
                in: threadId,
                runId: targetRunId
            )
            for await update in stream {
                applyStreamUpdate(update, in: threadId)
            }
        } catch {
            lastErrorMessage = error.localizedDescription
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
            lastErrorMessage = error.localizedDescription
        }
    }

    // MARK: - Review Diff

    public func diffState(forIssueId issueId: String) -> DiffLoadState {
        diffStateByIssue[issueId] ?? .idle
    }

    /// Fetches and parses the diff for `issueId` using `pr_plus_github_diff` when in Live mode.
    /// A loaded or in-flight diff is reused unless `force` is set.
    public func loadDiff(forIssueId issueId: String, in threadId: String, force: Bool = false) async {
        switch diffState(forIssueId: issueId) {
        case .loading:
            return
        case .loaded where !force, .loadedPRFallback where !force:
            return
        case .idle, .failed, .loaded, .loadedPRFallback:
            break
        }

        diffStateByIssue[issueId] = .loading
        do {
            let result = try await service.fetchIssueDiff(forIssueId: issueId, in: threadId)
            if !result.pullRequests.isEmpty || result.fallbackNotice != nil {
                pullRequestsByIssue[issueId] = result.pullRequests
            }
            if !result.files.isEmpty {
                diffStateByIssue[issueId] = .loaded(result.files)
            } else if let notice = result.fallbackNotice {
                diffStateByIssue[issueId] = .loadedPRFallback(pullRequests: result.pullRequests, notice: notice)
            } else {
                diffStateByIssue[issueId] = .loaded([])
            }
        } catch {
            diffStateByIssue[issueId] = .failed(error.localizedDescription)
        }
    }

    /// Submits a review decision for an issue that has no loaded review gate card,
    /// such as one acted on from a notification before the thread was fetched.
    func submitReviewDecisionWithoutCard(
        _ decision: ReviewDecision,
        forIssueId issueId: String,
        in threadId: String,
        comment: String?
    ) async -> Bool {
        do {
            try await service.submitReviewDecision(decision, for: issueId, in: threadId, comment: comment)
            return true
        } catch {
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - SSE Event Consumption

    public func startEventStream(
        using streamProvider: any SSEEventStreaming,
        profile: ServerProfile,
        threadId: String? = nil
    ) {
        stopEventStream()
        connectionState = .connecting
        lastErrorMessage = nil

        let stream = streamProvider.events(for: profile, threadId: threadId)
        sseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                for try await event in stream {
                    if Task.isCancelled { break }
                    self.applySSEEvent(event)
                    self.onSSEEvent?(event)
                }
                if !Task.isCancelled && self.connectionState != .disconnected {
                    self.connectionState = .disconnected
                }
            } catch is CancellationError {
                self.connectionState = .disconnected
            } catch {
                self.lastErrorMessage = error.localizedDescription
                self.connectionState = .failed(error.localizedDescription)
            }
        }
    }

    public func stopEventStream() {
        sseTask?.cancel()
        sseTask = nil
        connectionState = .disconnected
    }

    public func applySSEEvent(_ event: MulticaSSEEvent) {
        switch event {
        case .connected:
            connectionState = .connected

        case .reconnecting(let attempt, _, _, let reason):
            connectionState = .reconnecting(attempt: attempt, reason: reason)

        case .disconnected(let reason):
            if let reason, !reason.isEmpty {
                connectionState = .failed(reason)
            } else {
                connectionState = .disconnected
            }

        case .heartbeat, .unknown, .runtimeUpdated, .runtimeStatusUpdated, .syncRefreshRequested:
            break

        case .quickActionsUpdated(let threadId, let actions):
            quickActionsByThread[threadId] = actions

        case .pullRequestUpdated(let issueId, let pullRequest):
            if let pullRequest {
                var existing = pullRequestsByIssue[issueId] ?? []
                if let idx = existing.firstIndex(where: { $0.id == pullRequest.id }) {
                    existing[idx] = pullRequest
                } else {
                    existing.append(pullRequest)
                }
                pullRequestsByIssue[issueId] = existing
            }
            diffStateByIssue.removeValue(forKey: issueId)

        case .chatTurnFinished(let threadId, let taskId):
            if var list = messagesByThread[threadId] {
                var changed = false
                for idx in list.indices {
                    if case .agentText(let markdown, true) = list[idx].content {
                        list[idx].content = .agentText(markdown: markdown, isStreaming: false)
                        changed = true
                    } else if let taskId,
                              case .liveRunStatus(let runId, let step, let elapsed, let logs, false) = list[idx].content,
                              runId == taskId {
                        list[idx].content = .liveRunStatus(
                            runId: runId,
                            currentStep: step,
                            elapsedSeconds: elapsed,
                            logs: logs,
                            isCompleted: true
                        )
                        changed = true
                    }
                }
                if changed {
                    messagesByThread[threadId] = list
                }
            }
            streamingMessageIdsByThread.removeValue(forKey: threadId)
            syncActiveStreamingThreads(for: threadId)

        case .messageUpserted(let threadId, let message):
            let wasNew = !(messagesByThread[threadId]?.contains(where: { $0.id == message.id }) ?? false)
            applyStreamUpdate(.upsertMessage(message), in: threadId)
            if wasNew {
                incrementUnreadIfUnselected(threadId)
            }

        case .agentTextDelta(
            let threadId,
            let messageId,
            let senderAgentId,
            let senderName,
            let delta,
            let isStreaming
        ):
            var list = messagesByThread[threadId] ?? []
            if let index = list.firstIndex(where: { $0.id == messageId }),
               case .agentText(let existingMarkdown, _) = list[index].content {
                list[index].content = .agentText(
                    markdown: existingMarkdown + delta,
                    isStreaming: isStreaming
                )
                if let senderAgentId, list[index].senderAgentId == nil {
                    list[index].senderAgentId = senderAgentId
                }
                if let senderName, list[index].senderName == nil {
                    list[index].senderName = senderName
                }
            } else {
                list.append(
                    ChatMessageItem.agentText(
                        id: messageId,
                        senderAgentId: senderAgentId,
                        senderName: senderName ?? resolveAgentName(senderAgentId, in: threadId),
                        markdown: delta,
                        isStreaming: isStreaming
                    )
                )
                incrementUnreadIfUnselected(threadId)
            }
            messagesByThread[threadId] = list
            updateSSEStreamingFlag(threadId: threadId, messageId: messageId, isStreaming: isStreaming)
            touchThreadActivity(threadId)

        case .runStatusUpdated(
            let threadId,
            let messageId,
            let senderAgentId,
            let senderName,
            let runId,
            let currentStep,
            let elapsedSeconds,
            let logLine,
            let isCompleted
        ):
            applyRunStatusUpdate(
                threadId: threadId,
                messageId: messageId,
                senderAgentId: senderAgentId,
                senderName: senderName,
                runId: runId,
                currentStep: currentStep,
                elapsedSeconds: elapsedSeconds,
                logLine: logLine,
                isCompleted: isCompleted
            )

        case .reviewGateOpened(
            let threadId,
            let messageId,
            let senderAgentId,
            let senderName,
            let issueId,
            let title,
            let filesChanged,
            let additions,
            let deletions,
            let summary,
            let status
        ):
            var list = messagesByThread[threadId] ?? []
            let matchedIndex = list.firstIndex(where: { item in
                if item.id == messageId { return true }
                if case .reviewGate(let existingIssueId, _, _, _, _, _, _) = item.content {
                    return existingIssueId == issueId
                }
                return false
            })

            let card = ChatMessageItem.reviewGate(
                id: matchedIndex.map { list[$0].id } ?? messageId,
                senderAgentId: senderAgentId,
                senderName: senderName ?? resolveAgentName(senderAgentId, in: threadId),
                issueId: issueId,
                title: title,
                filesChanged: filesChanged,
                additions: additions,
                deletions: deletions,
                summary: summary,
                status: status
            )

            if let index = matchedIndex {
                list[index] = card
            } else {
                list.append(card)
                incrementUnreadIfUnselected(threadId)
            }
            messagesByThread[threadId] = list
            touchThreadActivity(threadId)

            if let agentId = senderAgentId ?? threads.first(where: { $0.id == threadId })?.primaryAgent?.id {
                updateParticipantStatus(agentId: agentId, status: status == .pending ? .waitingReview : .idle)
            }

        case .reviewGateUpdated(let threadId, let issueId, let status):
            guard var list = messagesByThread[threadId] else { return }
            var changed = false
            for index in list.indices {
                if case .reviewGate(
                    let existingIssueId,
                    let title,
                    let filesChanged,
                    let additions,
                    let deletions,
                    let summary,
                    _
                ) = list[index].content, existingIssueId == issueId {
                    list[index].content = .reviewGate(
                        issueId: existingIssueId,
                        title: title,
                        filesChanged: filesChanged,
                        additions: additions,
                        deletions: deletions,
                        summary: summary,
                        status: status
                    )
                    changed = true
                }
            }
            if changed {
                messagesByThread[threadId] = list
                touchThreadActivity(threadId)
                if let primaryAgentId = threads.first(where: { $0.id == threadId })?.primaryAgent?.id {
                    updateParticipantStatus(agentId: primaryAgentId, status: status == .pending ? .waitingReview : .idle)
                }
            }

        case .blockerRaised(
            let threadId,
            let messageId,
            let senderAgentId,
            let senderName,
            let issueId,
            let prompt,
            let options
        ):
            var list = messagesByThread[threadId] ?? []
            let matchedIndex = list.firstIndex(where: { item in
                if item.id == messageId { return true }
                if case .blockerQuestion(let existingIssueId, _, _, _) = item.content {
                    return existingIssueId == issueId
                }
                return false
            })

            let blocker = ChatMessageItem.blockerQuestion(
                id: matchedIndex.map { list[$0].id } ?? messageId,
                senderAgentId: senderAgentId,
                senderName: senderName ?? resolveAgentName(senderAgentId, in: threadId),
                issueId: issueId,
                prompt: prompt,
                options: options,
                selectedOption: nil
            )

            if let index = matchedIndex {
                list[index] = blocker
            } else {
                list.append(blocker)
                incrementUnreadIfUnselected(threadId)
            }
            messagesByThread[threadId] = list
            touchThreadActivity(threadId)

        case .blockerResolved(let threadId, let issueId, let selectedOption):
            guard var list = messagesByThread[threadId] else { return }
            var changed = false
            for index in list.indices {
                if case .blockerQuestion(let existingIssueId, let prompt, let options, _) = list[index].content,
                   existingIssueId == issueId {
                    list[index].content = .blockerQuestion(
                        issueId: existingIssueId,
                        prompt: prompt,
                        options: options,
                        selectedOption: selectedOption
                    )
                    changed = true
                }
            }
            if changed {
                messagesByThread[threadId] = list
                touchThreadActivity(threadId)
            }

        case .agentStatusUpdated(let agentId, let status, _):
            updateParticipantStatus(agentId: agentId, status: status)

        case .agentUpserted(let agent):
            for threadIndex in threads.indices {
                for participantIndex in threads[threadIndex].participants.indices {
                    if threads[threadIndex].participants[participantIndex].id == agent.id {
                        threads[threadIndex].participants[participantIndex] = agent
                    }
                }
            }
            onAgentStatusChanged?(agent.id, agent.status)
        }
    }

    // MARK: - Private Helpers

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
        let primaryAgentId = threads.first(where: { $0.id == threadId })?.primaryAgent?.id
        let previousAgentStatus = threads.first(where: { $0.id == threadId })?.primaryAgent?.status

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

        if let primaryAgentId {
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
            if let primaryAgentId, let previousAgentStatus {
                updateParticipantStatus(agentId: primaryAgentId, status: previousAgentStatus)
            }
            lastErrorMessage = error.localizedDescription
        }
    }

    private func applyStreamUpdate(_ update: ChatStreamUpdate, in threadId: String) {
        switch update {
        case .upsertMessage(let message):
            var list = messagesByThread[threadId] ?? []
            if let index = list.firstIndex(where: { $0.id == message.id }) {
                if case .liveRunStatus(let existingRunId, let existingStep, let existingElapsed, var existingLogs, true) = list[index].content,
                   case .liveRunStatus(_, _, let incomingElapsed, let incomingLogs, false) = message.content {
                    for line in incomingLogs where !existingLogs.contains(line) {
                        existingLogs.append(line)
                    }
                    list[index].content = .liveRunStatus(
                        runId: existingRunId,
                        currentStep: existingStep,
                        elapsedSeconds: max(existingElapsed, incomingElapsed),
                        logs: existingLogs,
                        isCompleted: true
                    )
                } else {
                    list[index] = message
                }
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
            applyRunStatusUpdate(
                threadId: threadId,
                messageId: messageId,
                senderAgentId: nil,
                senderName: nil,
                runId: runId,
                currentStep: currentStep,
                elapsedSeconds: elapsedSeconds,
                logLine: appendLog,
                isCompleted: isCompleted
            )

        case .agentStatusChanged(let agentId, let status):
            updateParticipantStatus(agentId: agentId, status: status)
        }
    }

    private func applyRunStatusUpdate(
        threadId: String,
        messageId: UUID,
        senderAgentId: String?,
        senderName: String?,
        runId: String,
        currentStep: String,
        elapsedSeconds: Int,
        logLine: String?,
        isCompleted: Bool
    ) {
        var list = messagesByThread[threadId] ?? []
        let matchedIndex = Self.runStatusIndex(in: list, messageId: messageId, runId: runId)

        if let index = matchedIndex,
           case .liveRunStatus(
               _,
               let existingStep,
               let existingElapsed,
               var existingLogs,
               let existingIsCompleted
           ) = list[index].content {
            if let logLine, !logLine.isEmpty {
                existingLogs.append(logLine)
            }
            // Monotonic completion guard: once a run pill settles to completed, late or
            // out-of-order in-progress updates (such as a late steer ack) keep the pill
            // completed instead of reopening the spinner forever.
            let mergedIsCompleted = existingIsCompleted || isCompleted
            let mergedStep = (existingIsCompleted && !isCompleted) ? existingStep : currentStep
            let mergedElapsed = max(existingElapsed, elapsedSeconds)
            list[index].content = .liveRunStatus(
                runId: runId,
                currentStep: mergedStep,
                elapsedSeconds: mergedElapsed,
                logs: existingLogs,
                isCompleted: mergedIsCompleted
            )
        } else {
            let logs = logLine.flatMap { $0.isEmpty ? nil : [$0] } ?? []
            list.append(
                ChatMessageItem.liveRunStatus(
                    id: messageId,
                    senderAgentId: senderAgentId,
                    senderName: senderName ?? resolveAgentName(senderAgentId, in: threadId),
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
    }

    /// The run pill a status update belongs to: the message it names, or else the latest
    /// pill of the same run. Only the latest, because a run id can come round again (the
    /// mock derives it from the prompt) and an earlier run's pill is finished business.
    nonisolated static func runStatusIndex(in list: [ChatMessageItem], messageId: UUID, runId: String) -> Int? {
        if let exact = list.firstIndex(where: { $0.id == messageId }) {
            return exact
        }
        return list.lastIndex(where: { item in
            if case .liveRunStatus(let existingRunId, _, _, _, _) = item.content {
                return existingRunId == runId
            }
            return false
        })
    }

    private func beginStreaming(in threadId: String) {
        let next = (activeStreamCountByThread[threadId] ?? 0) + 1
        activeStreamCountByThread[threadId] = next
        syncActiveStreamingThreads(for: threadId)
    }

    private func endStreaming(in threadId: String) {
        let current = activeStreamCountByThread[threadId] ?? 0
        let next = max(0, current - 1)
        if next == 0 {
            activeStreamCountByThread.removeValue(forKey: threadId)
        } else {
            activeStreamCountByThread[threadId] = next
        }
        syncActiveStreamingThreads(for: threadId)
    }

    private func updateSSEStreamingFlag(threadId: String, messageId: UUID, isStreaming: Bool) {
        var set = streamingMessageIdsByThread[threadId] ?? []
        if isStreaming {
            set.insert(messageId)
        } else {
            set.remove(messageId)
        }
        if set.isEmpty {
            streamingMessageIdsByThread.removeValue(forKey: threadId)
        } else {
            streamingMessageIdsByThread[threadId] = set
        }
        syncActiveStreamingThreads(for: threadId)
    }

    private func syncActiveStreamingThreads(for threadId: String) {
        let hasActiveCall = (activeStreamCountByThread[threadId] ?? 0) > 0
        let hasStreamingMessage = !(streamingMessageIdsByThread[threadId]?.isEmpty ?? true)
        if hasActiveCall || hasStreamingMessage {
            activeStreamingThreadIds.insert(threadId)
        } else {
            activeStreamingThreadIds.remove(threadId)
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

    private func incrementUnreadIfUnselected(_ threadId: String) {
        guard threadId != selectedThreadId,
              let index = threads.firstIndex(where: { $0.id == threadId }) else {
            return
        }
        threads[index].unreadCount += 1
    }

    private func resolveAgentName(_ agentId: String?, in threadId: String) -> String? {
        guard let thread = threads.first(where: { $0.id == threadId }) else { return nil }
        if let agentId {
            return thread.participants.first(where: { $0.id == agentId })?.name
        }
        return thread.primaryAgent?.name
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
