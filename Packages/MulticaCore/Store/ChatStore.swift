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

/// Active composer draft session for submitting `Request Changes` feedback on a review gate
/// without auto-sending a placeholder comment.
public struct PendingChangeRequest: Sendable, Equatable, Hashable {
    public let messageId: UUID
    public let issueId: String
    public let title: String

    public init(messageId: UUID, issueId: String, title: String) {
        self.messageId = messageId
        self.issueId = issueId
        self.title = title
    }
}

/// Ephemeral post-send feedback shown before the first streaming token or `liveRunStatus` arrives.
public struct PendingThinkingState: Equatable, Hashable, Sendable {
    public let startedAt: Date
    public let label: String

    public init(startedAt: Date, label: String = "正在思考") {
        self.startedAt = startedAt
        self.label = label
    }
}

@MainActor
@Observable
public final class ChatStore {
    /// Upper bound on retained log lines per `.liveRunStatus` pill to prevent unbounded growth
    /// during long-running builds/tests on memory-constrained iOS devices.
    public nonisolated static let maxRunLogLines = 250
    /// Upper bound on characters per single run log line.
    public nonisolated static let maxRunLogLineLength = 1_000
    /// Upper bound on in-memory messages retained per thread.
    public nonisolated static let maxInMemoryMessagesPerThread = 250
    /// Number of trailing messages kept for inactive threads during background / memory trimming.
    public nonisolated static let maxInactiveThreadMessages = 40
    /// Aggressive trim cap for inactive threads on `didReceiveMemoryWarning`.
    public nonisolated static let maxInactiveThreadMessagesAggressive = 12

    internal struct LeadDispatchSnapshot: Sendable {
        let revision: UInt64
        let items: [LeadDispatchItem]
        let pendingItems: [LeadDispatchItem]
        let pendingSourceThreadIds: Set<String>
        let pendingReviewThreadIds: Set<String>
        let openBlockerThreadIds: Set<String>
        let primarySignalByThreadId: [String: MessageSignalCategory]
    }

    public private(set) var threads: [ChatThread] {
        didSet {
            if !suppressNextLeadDispatchCacheInvalidation {
                invalidateLeadDispatchCache()
            }
        }
    }
    public var selectedThreadId: String?
    /// Thread the next `loadInitialData()` should select when that thread is in the fetched list.
    /// Cross-workspace pin navigation sets this before the workspace reload so the target session
    /// is chosen directly. The id is cleared as soon as that load applies it.
    public var preferredSelectionThreadId: String?
    public private(set) var messagesByThread: [String: [ChatMessageItem]] {
        didSet {
            if !suppressNextLeadDispatchCacheInvalidation {
                invalidateLeadDispatchCache()
            }
            if !suppressTimelineSnapshotPublish {
                rebuildTimelineSnapshots()
            }
        }
    }
    /// Completed rows only. Streaming text continuations do not rewrite this snapshot,
    /// so historical timeline views are not invalidated on every token.
    public private(set) var historicalMessagesByThread: [String: [ChatMessageItem]] = [:]
    /// Actively streaming tail message keyed by thread. Isolated from historical rows.
    public private(set) var streamingTailByThread: [String: ChatMessageItem] = [:]
    public private(set) var activeStreamingThreadIds: Set<String> = []
    /// Timestamps of threads that recently sent a prompt and are awaiting the first token or run pill.
    public private(set) var pendingReplyStartedAtByThread: [String: Date] = [:]
    public var composerDraftByThread: [String: String] = [:]
    /// Threads currently drafting editable `Request Changes` feedback before submitting.
    public private(set) var pendingChangeRequestByThread: [String: PendingChangeRequest] = [:]
    public private(set) var mode: MulticaDataSourceMode
    public private(set) var connectionState: MulticaConnectionState = .disconnected
    public private(set) var isLoading: Bool = false
    public private(set) var isLoadingThreads: Bool = false
    public private(set) var isSwitchingWorkspace: Bool = false
    /// True while `loadInitialData()`'s background thread hydration task is still populating
    /// secondary threads. Observers (notifications, Live Activities) wait for this to clear
    /// before capturing a workspace baseline.
    public private(set) var isHydratingBackgroundThreads: Bool = false
    /// Monotonically incremented whenever workspace data is reset or cold-loaded, so
    /// observers cannot miss a synchronous `isSwitchingWorkspace` toggle.
    public private(set) var workspaceDataEpoch: UInt64 = 0
    public private(set) var loadingMessageThreadIds: Set<String> = []
    /// Local read cursors. A later server payload cannot move these backwards.
    public internal(set) var readWatermarks: [String: ThreadReadWatermark] = [:]
    /// Threads marked read while their history request was still in flight.
    public internal(set) var readsProtectedWhileLoading: Set<String> = []
    /// Sidebar 「待决策」 count published for the current workspace.
    public private(set) var settledPendingDecisionCount: Int = 0
    /// While true, `pendingDecisionCount` stays on `settledPendingDecisionCount`.
    public private(set) var isPendingDecisionPublicationHeld: Bool = false
    @ObservationIgnored
    var keepSettledPendingDecisionBaseline: Bool = false
    public internal(set) var lastErrorMessage: String?
    /// Parsed review diffs keyed by issue id, loaded on demand by `loadDiff`.
    public private(set) var diffStateByIssue: [String: DiffLoadState] = [:]
    /// Linked pull requests keyed by issue id (`GET /api/issues/{id}/pull-requests`).
    public private(set) var pullRequestsByIssue: [String: [MulticaPullRequest]] = [:]
    /// Suggested quick actions pushed via `chat:quick_actions` keyed by thread id.
    public private(set) var quickActionsByThread: [String: [ChatQuickAction]] = [:]
    /// Server-provided quick actions indexed by persisted assistant message UUID (REST + WS).
    public private(set) var quickActionsByMessageId: [UUID: [ChatQuickAction]] = [:]
    /// Direct Chat wakeup promises keyed by thread id (`GET /api/chat/sessions/{id}/wakeups`).
    public private(set) var wakeupsByThread: [String: [ChatWakeupItem]] = [:]
    /// Workspace projects available for Direct Chat Project Context selection (`GET /api/projects`).
    public private(set) var projects: [MulticaProject] = []
    /// Thread IDs currently persisting a Project Context change (`PATCH /api/chat/sessions/{id}`).
    public private(set) var updatingProjectThreadIds: Set<String> = []
    /// Wakeup IDs currently executing a cancel/retry mutation.
    public private(set) var mutatingWakeupIds: Set<String> = []
    /// Non-destructive "仅看需决策" filter for the sidebar / mobile thread list.
    public var isThreadListDecisionsOnly: Bool = false
    /// Non-destructive "仅看需决策" filter scoped to the workspace-level 「待决策」 panel.
    /// Never filters messages inside any Issue or Direct Chat conversation.
    public var isLeadSessionDecisionsOnly: Bool = false
    /// Optional high-signal category pill filter scoped to the workspace-level 「待决策」 panel.
    /// Never filters messages inside any Issue or Direct Chat conversation.
    public var selectedLeadSignalCategory: MessageSignalCategory? = nil
    /// Locally acknowledged workspace decision advisory IDs (for semantic/failure alerts without backend gates).
    public private(set) var acknowledgedLeadItemIds: Set<String> = [] {
        didSet { invalidateLeadDispatchCache() }
    }
    /// Persistent `Thread <-> Derived Issue` associations keyed by source Direct Chat thread ID.
    public internal(set) var derivedIssueLinksByThread: [String: [DerivedIssueLink]] = [:]
    /// Key-milestone feed-back cards rendered inline inside each Direct Chat stream, keyed by source thread ID.
    public internal(set) var derivedProgressCardsByThread: [String: [DerivedIssueProgressCard]] = [:]
    /// User's selected choice for inline `AgentOptionPromptCard`s, keyed by source message ID.
    public internal(set) var selectedOptionChoiceByMessageId: [UUID: AgentOptionChoice] = [:]
    /// Ephemeral draft while configuring a new Agent session (never pollutes `threads` until committed).
    public var activeNewSessionDraft: NewAgentSessionDraft?
    /// True while `createAgentSession` is awaiting the backend/mock service response.
    public private(set) var isCreatingSession: Bool = false
    /// Scoped error shown inside the new-session creation sheet without leaking into unrelated threads.
    public private(set) var sessionCreationError: String?

    public var onAgentStatusChanged: (@MainActor (String, AgentStatus) -> Void)?
    public var onSSEEvent: (@MainActor (MulticaSSEEvent) -> Void)?
    public var resolveAgent: (@MainActor (String) -> AgentContact?)? {
        didSet { invalidateLeadDispatchCache() }
    }

    /// Monotonically incremented when structural thread/message state changes (skipped on pure
    /// streaming text continuations so background observers on iOS do not thrash per token).
    public private(set) var summaryRevision: UInt64 = 0

    /// Per-thread structural revision counter so `ConversationView` outline sync only rebuilds
    /// when the viewed thread changes, never when unrelated background threads update.
    public private(set) var threadRevisionById: [String: UInt64] = [:]

    public func threadRevision(for threadId: String) -> UInt64 {
        threadRevisionById[threadId] ?? 0
    }

    private func bumpThreadRevision(for threadId: String) {
        threadRevisionById[threadId, default: 0] &+= 1
    }

    @ObservationIgnored
    internal var leadDispatchDataRevision: UInt64 = 0
    @ObservationIgnored
    internal var cachedLeadDispatchSnapshot: LeadDispatchSnapshot?
    /// Snapshot frozen for the sidebar 「待决策」 count and list while publication is held.
    @ObservationIgnored
    internal var frozenLeadDispatchSnapshot: LeadDispatchSnapshot?
    @ObservationIgnored
    internal var cachedRunActivitySnapshots: (revision: UInt64, items: [RunActivitySnapshot])?
    @ObservationIgnored
    internal var cachedPendingReviews: (revision: UInt64, items: [PendingReviewSummary])?
    @ObservationIgnored
    internal var leadDispatchSynthesisCount: Int = 0
    @ObservationIgnored
    private var suppressNextLeadDispatchCacheInvalidation: Bool = false
    @ObservationIgnored
    private var suppressTimelineSnapshotPublish: Bool = false

    private struct BufferedStreamingTextDelta {
        let threadId: String
        let messageId: UUID
        var senderAgentId: String?
        var senderName: String?
        var delta: String
        var isFromSSE: Bool
    }

    @ObservationIgnored
    public var streamingCoalesceInterval: Duration = .milliseconds(50)
    @ObservationIgnored
    private var bufferedStreamingDeltas: [String: BufferedStreamingTextDelta] = [:]
    @ObservationIgnored
    private var streamingFlushTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    private var lastStreamingFlushAt: [String: ContinuousClock.Instant] = [:]

    internal func invalidateLeadDispatchCache() {
        leadDispatchDataRevision &+= 1
        summaryRevision = leadDispatchDataRevision
        cachedLeadDispatchSnapshot = nil
        cachedRunActivitySnapshots = nil
        cachedPendingReviews = nil
    }

    @ObservationIgnored
    private var service: any MulticaServiceProtocol
    @ObservationIgnored
    private var backgroundHydrationTask: Task<Void, Never>?
    @ObservationIgnored
    internal let derivedIssueLinkStore: any DerivedIssueLinkStoring
    @ObservationIgnored
    private var activeStreamCountByThread: [String: Int] = [:]
    @ObservationIgnored
    private var streamingMessageIdsByThread: [String: Set<UUID>] = [:]
    @ObservationIgnored
    private var ephemeralStreamMessageIdsByThread: [String: [UUID]] = [:]
    @ObservationIgnored
    private var supersededStreamMessageIdsByThread: [String: Set<UUID>] = [:]
    @ObservationIgnored
    private var optimisticUserMessageIdsByThread: [String: Set<UUID>] = [:]
    @ObservationIgnored
    private var sseTask: Task<Void, Never>?
    @ObservationIgnored
    private var loadGeneration: Int = 0
    /// First time each run pill was observed, used when progress events omit timestamps.
    @ObservationIgnored
    private var runStartedAtByRunId: [String: Date] = [:]
    /// Closed or otherwise unlisted issues opened from identifier search. Kept across list refresh,
    /// and hidden from the default sidebar until the user searches again.
    public private(set) var searchOnlyIssueThreadIds: Set<String> = []

    public init(
        service: any MulticaServiceProtocol = MockMulticaService(),
        mode: MulticaDataSourceMode? = nil,
        initialThreads: [ChatThread] = [],
        initialMessagesByThread: [String: [ChatMessageItem]] = [:],
        derivedIssueLinkStore: any DerivedIssueLinkStoring = InMemoryDerivedIssueLinkStore()
    ) {
        self.service = service
        self.derivedIssueLinkStore = derivedIssueLinkStore
        self.mode = mode ?? (service is MockMulticaService ? .mock : .live)
        self.threads = initialThreads
        self.messagesByThread = initialMessagesByThread
        rebuildTimelineSnapshots()
        self.selectedThreadId = initialThreads.first?.id
        self.derivedIssueLinksByThread = derivedIssueLinkStore.loadLinks()
        if !initialThreads.isEmpty {
            self.syncAllDerivedIssues()
        }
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
        loadGeneration += 1
        self.service = service
        self.mode = mode
        self.lastErrorMessage = nil
        self.diffStateByIssue = [:]
        self.pullRequestsByIssue = [:]
        self.quickActionsByThread = [:]
        self.quickActionsByMessageId = [:]
        self.wakeupsByThread = [:]
        self.mutatingWakeupIds = []
        self.pendingChangeRequestByThread = [:]
        self.acknowledgedLeadItemIds = []
        self.derivedProgressCardsByThread = [:]
        self.selectedOptionChoiceByMessageId = [:]
        self.selectedLeadSignalCategory = nil
        self.loadingMessageThreadIds = []
        self.streamingMessageIdsByThread = [:]
        self.ephemeralStreamMessageIdsByThread = [:]
        self.supersededStreamMessageIdsByThread = [:]
        self.optimisticUserMessageIdsByThread = [:]
        self.activeStreamCountByThread = [:]
        self.activeStreamingThreadIds = []
        self.pendingReplyStartedAtByThread = [:]
        self.activeNewSessionDraft = nil
        self.isCreatingSession = false
        self.sessionCreationError = nil
    }

    public func setSwitchingWorkspace(_ switching: Bool, clearCachedData: Bool = false) {
        isSwitchingWorkspace = switching
        if switching {
            workspaceDataEpoch &+= 1
            isLoading = true
            lastErrorMessage = nil
            activeNewSessionDraft = nil
            sessionCreationError = nil
            if clearCachedData {
                loadGeneration += 1
                backgroundHydrationTask?.cancel()
                backgroundHydrationTask = nil
                isHydratingBackgroundThreads = false
                cancelAllBufferedStreamingDeltas()
                threads = []
                projects = []
                messagesByThread = [:]
                threadRevisionById = [:]
                selectedThreadId = nil
                loadingMessageThreadIds = []
                activeStreamingThreadIds = []
                pendingReplyStartedAtByThread = [:]
                activeStreamCountByThread = [:]
                streamingMessageIdsByThread = [:]
                ephemeralStreamMessageIdsByThread = [:]
                supersededStreamMessageIdsByThread = [:]
                optimisticUserMessageIdsByThread = [:]
                pendingChangeRequestByThread = [:]
                composerDraftByThread = [:]
                quickActionsByThread = [:]
                quickActionsByMessageId = [:]
                wakeupsByThread = [:]
                mutatingWakeupIds = []
                diffStateByIssue = [:]
                pullRequestsByIssue = [:]
                acknowledgedLeadItemIds = []
                derivedProgressCardsByThread = [:]
                selectedOptionChoiceByMessageId = [:]
                selectedLeadSignalCategory = nil
                MessageRenderCache.shared.clearAll()
            }
        } else if !isLoadingThreads {
            isLoading = false
        }
    }

    public func isLoadingMessages(for threadId: String) -> Bool {
        loadingMessageThreadIds.contains(threadId)
    }

    func setThreadHistoryLoad(_ threadId: String, isLoading: Bool) {
        if isLoading {
            loadingMessageThreadIds.insert(threadId)
        } else {
            loadingMessageThreadIds.remove(threadId)
        }
    }

    public func pendingChangeRequest(for threadId: String) -> PendingChangeRequest? {
        pendingChangeRequestByThread[threadId]
    }

    public func hasPendingReview(in threadId: String) -> Bool {
        leadDispatchSnapshot().pendingReviewThreadIds.contains(threadId)
    }

    public func hasOpenBlocker(in threadId: String) -> Bool {
        leadDispatchSnapshot().openBlockerThreadIds.contains(threadId)
    }

    public func pullRequests(forIssueId issueId: String) -> [MulticaPullRequest] {
        pullRequestsByIssue[issueId] ?? []
    }

    public func quickActions(for threadId: String) -> [ChatQuickAction] {
        quickActionsByThread[threadId] ?? []
    }

    public func quickActions(forMessageId messageId: UUID) -> [ChatQuickAction] {
        quickActionsByMessageId[messageId] ?? []
    }

    public func wakeups(for threadId: String) -> [ChatWakeupItem] {
        guard !isIssueThread(threadId) else { return [] }
        return wakeupsByThread[threadId] ?? []
    }

    public func wakeup(withId wakeupId: String, in threadId: String) -> ChatWakeupItem? {
        wakeups(for: threadId).first { $0.id == wakeupId }
    }

    public func isMutatingWakeup(_ wakeupId: String) -> Bool {
        mutatingWakeupIds.contains(wakeupId)
    }

    /// Wakeups anchored to a specific completed Agent message via `sourceMessageId` or `sourceTaskId`.
    public func wakeups(anchoredTo message: ChatMessageItem, in threadId: String) -> [ChatWakeupItem] {
        guard !isIssueThread(threadId) else { return [] }
        guard case .agentText(_, false) = message.content else { return [] }
        let list = wakeupsByThread[threadId] ?? []
        guard !list.isEmpty else { return [] }
        return list.filter { wakeup in
            if let sourceUUID = wakeup.sourceMessageUUID {
                return sourceUUID == message.id
            }
            if let sourceTaskId = wakeup.sourceTaskId, !sourceTaskId.isEmpty,
               let msgTaskId = message.taskId, !msgTaskId.isEmpty {
                return sourceTaskId == msgTaskId
            }
            return false
        }
    }

    /// Active wakeups in a Direct Chat thread whose anchor message is not present in the currently loaded message list.
    public func unanchoredActiveWakeups(in threadId: String) -> [ChatWakeupItem] {
        guard !isIssueThread(threadId) else { return [] }
        let active = (wakeupsByThread[threadId] ?? []).filter { $0.status == .active }
        guard !active.isEmpty else { return [] }

        let loadedMessages = messages(for: threadId)
        var messageIds = Set<UUID>()
        var taskIds = Set<String>()
        for item in loadedMessages {
            guard case .agentText(_, false) = item.content else { continue }
            messageIds.insert(item.id)
            if let taskId = item.taskId, !taskId.isEmpty {
                taskIds.insert(taskId)
            }
        }

        return active.filter { wakeup in
            if let sourceUUID = wakeup.sourceMessageUUID {
                return !messageIds.contains(sourceUUID)
            }
            if let sourceTaskId = wakeup.sourceTaskId, !sourceTaskId.isEmpty {
                return !taskIds.contains(sourceTaskId)
            }
            return true
        }
    }

    /// Fetches and stores wakeups for a Direct Chat thread (`GET /api/chat/sessions/{id}/wakeups`).
    public func loadWakeups(for threadId: String) async {
        guard !isIssueThread(threadId) else { return }
        let generation = loadGeneration
        do {
            let fetched = try await service.fetchChatWakeups(for: threadId)
            guard generation == loadGeneration else { return }
            wakeupsByThread[threadId] = fetched.sorted { $0.createdAt < $1.createdAt }
        } catch {
            // Wakeup endpoint is optional on older servers; avoid surfacing noisy errors.
            if !error.isCancellationError {
                return
            }
        }
    }

    /// Cancels an active Direct Chat wakeup and refreshes the thread's wakeup list.
    public func cancelChatWakeup(_ wakeupId: String, in threadId: String) async {
        guard !isIssueThread(threadId), !mutatingWakeupIds.contains(wakeupId) else { return }
        mutatingWakeupIds.insert(wakeupId)
        defer { mutatingWakeupIds.remove(wakeupId) }
        do {
            try await service.cancelChatWakeup(wakeupId: wakeupId, in: threadId)
            await loadWakeups(for: threadId)
        } catch {
            recordErrorIfNeeded(error)
        }
    }

    /// Retries a failed Direct Chat wakeup and refreshes the thread's wakeup list.
    public func retryChatWakeup(_ wakeupId: String, in threadId: String) async {
        guard !isIssueThread(threadId), !mutatingWakeupIds.contains(wakeupId) else { return }
        mutatingWakeupIds.insert(wakeupId)
        defer { mutatingWakeupIds.remove(wakeupId) }
        do {
            try await service.retryChatWakeup(wakeupId: wakeupId, in: threadId)
            await loadWakeups(for: threadId)
        } catch {
            recordErrorIfNeeded(error)
        }
    }

    public func acknowledgeLeadDispatchItem(_ itemId: String) {
        acknowledgedLeadItemIds.insert(itemId)
    }

    public func clearAcknowledgedLeadDispatchItems() {
        acknowledgedLeadItemIds.removeAll()
    }

    public func clearError() {
        lastErrorMessage = nil
    }

    internal func recordErrorIfNeeded(_ error: Error) {
        guard !error.isCancellationError, !Task.isCancelled else { return }
        lastErrorMessage = error.localizedDescription
    }

    public func setConnectionState(_ state: MulticaConnectionState) {
        connectionState = state
    }

    public func messages(for threadId: String) -> [ChatMessageItem] {
        messagesByThread[threadId] ?? []
    }

    /// Historical rows for the timeline. Does not include the actively streaming tail.
    public func historicalDisplayedMessages(for threadId: String) -> [ChatMessageItem] {
        historicalMessagesByThread[threadId] ?? []
    }

    /// Isolated streaming tail for `threadId`, if the latest message is still growing.
    public func streamingTail(for threadId: String) -> ChatMessageItem? {
        streamingTailByThread[threadId]
    }

    public func timelineMessageCount(for threadId: String) -> Int {
        let historical = historicalMessagesByThread[threadId]?.count ?? 0
        return historical + (streamingTailByThread[threadId] == nil ? 0 : 1)
    }

    private func rebuildTimelineSnapshots() {
        var historical: [String: [ChatMessageItem]] = [:]
        var tails: [String: ChatMessageItem] = [:]
        historical.reserveCapacity(messagesByThread.count)
        for (threadId, list) in messagesByThread {
            if let last = list.last, case .agentText(_, true) = last.content {
                historical[threadId] = Array(list.dropLast())
                tails[threadId] = last
            } else {
                historical[threadId] = list
            }
        }
        historicalMessagesByThread = historical
        streamingTailByThread = tails
    }

    private func publishStreamingTail(_ item: ChatMessageItem, threadId: String) {
        streamingTailByThread[threadId] = item
    }

    public func isThreadRunning(_ threadId: String) -> Bool {
        SessionRunningScope.isSessionRunning(
            threadId: threadId,
            activeStreamingThreadIds: activeStreamingThreadIds,
            hasIncompleteRun: activeRunId(for: threadId) != nil
        )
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

    /// Returns lightweight "thinking" feedback immediately after sending a prompt, triggering a
    /// callback wakeup, or when a thread is running with no visible progress pill or streamed tokens
    /// yet. Yields smoothly to `liveRunStatus` or the first non-empty streaming `agentText` token.
    public func pendingThinkingState(for threadId: String) -> PendingThinkingState? {
        if activeRunId(for: threadId) != nil {
            return nil
        }

        let messages = messagesByThread[threadId] ?? []
        let lastTurnStartIndex = messages.lastIndex { item in
            switch item.content {
            case .userPrompt, .wakeupDivider:
                return true
            default:
                return false
            }
        }
        let isWakeupTurn: Bool = {
            guard let idx = lastTurnStartIndex else { return false }
            if case .wakeupDivider = messages[idx].content { return true }
            return false
        }()
        let trailingSlice: ArraySlice<ChatMessageItem>
        if let lastTurnStartIndex {
            trailingSlice = messages[messages.index(after: lastTurnStartIndex)...]
        } else {
            trailingSlice = messages[...]
        }

        // Once streaming text has emitted its first non-whitespace token (or a completed agent reply
        // or review/blocker card appeared after the latest prompt/wakeup), that message takes over visually.
        for item in trailingSlice {
            switch item.content {
            case .agentText(let markdown, _):
                if !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return nil
                }
            case .reviewGate, .blockerQuestion:
                return nil
            default:
                break
            }
        }

        let thinkingLabel = isWakeupTurn ? "回调唤醒执行中" : "正在思考"

        if let startedAt = pendingReplyStartedAtByThread[threadId] {
            return PendingThinkingState(startedAt: startedAt, label: thinkingLabel)
        }

        if let last = messages.last, case .wakeupDivider(let wakeupId, _) = last.content {
            let matchingWakeup = wakeupId.flatMap { wakeup(withId: $0, in: threadId) }
            let taskStatus = matchingWakeup?.lastTaskStatus?.lowercased()
            let taskIsActive = taskStatus == nil
                || taskStatus == "queued"
                || taskStatus == "dispatched"
                || taskStatus == "running"
                || taskStatus == "waiting_local_directory"
            let wakeupIsInFlight = (matchingWakeup?.status == .fired && taskIsActive)
                || matchingWakeup?.status == .active
                || (matchingWakeup == nil && Date().timeIntervalSince(last.createdAt) < 1800)
            if isThreadRunning(threadId) || wakeupIsInFlight {
                return PendingThinkingState(startedAt: last.createdAt, label: "回调唤醒执行中")
            }
        }

        if isThreadRunning(threadId) {
            if let last = messages.last, case .userPrompt = last.content {
                return PendingThinkingState(startedAt: last.createdAt, label: "正在思考")
            }
            if activeStreamingThreadIds.contains(threadId) {
                return PendingThinkingState(startedAt: messages.last?.createdAt ?? Date(), label: thinkingLabel)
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

    /// Appends a Markdown blockquote to the composer draft without sending.
    public func insertMarkdownQuote(_ source: String, for threadId: String) {
        let next = MarkdownQuoteFormatter.appendingQuote(source, toDraft: composerDraft(for: threadId))
        setComposerDraft(next, for: threadId)
    }

    /// Loads workspace projects (`GET /api/projects`) for the Project Context picker.
    public func loadProjects() async {
        if let fetched = try? await service.fetchProjects() {
            projects = fetched
        }
    }

    /// Resolves the bound `MulticaProject` for `thread` if its `projectId` matches a loaded project.
    public func project(for thread: ChatThread) -> MulticaProject? {
        guard let projectId = thread.projectId, !projectId.isEmpty else { return nil }
        return projects.first(where: { $0.id == projectId })
    }

    /// Optimistically binds or clears `projectId` on a Direct Chat thread and persists it via
    /// `PATCH /api/chat/sessions/{id}`. Reverts and surfaces an error if the request fails.
    @discardableResult
    public func updateThreadProject(_ projectId: String?, for threadId: String) async -> Bool {
        guard let index = threads.firstIndex(where: { $0.id == threadId }),
              threads[index].kind != .issue else {
            return false
        }
        let normalizedProjectId = projectId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetId = (normalizedProjectId?.isEmpty == false) ? normalizedProjectId : nil
        let previousProjectId = threads[index].projectId
        guard previousProjectId != targetId else { return true }

        threads[index].projectId = targetId
        updatingProjectThreadIds.insert(threadId)
        defer { updatingProjectThreadIds.remove(threadId) }

        do {
            try await service.updateChatSessionProject(
                sessionId: ChatThread.extractResourceId(from: threadId),
                projectId: targetId
            )
            return true
        } catch {
            if let revertIndex = threads.firstIndex(where: { $0.id == threadId }) {
                threads[revertIndex].projectId = previousProjectId
            }
            recordErrorIfNeeded(error)
            return false
        }
    }

    /// Optimistically renames a Direct Chat session and persists it via
    /// `PATCH /api/chat/sessions/{id}` `{ "title": "..." }`. Rolls the previous title
    /// back on the thread list when the request fails. Callers also update
    /// `PinnedSessionStore` so the 「已 Pin」 row stays in sync.
    @discardableResult
    public func renameChatSession(
        title: String,
        for threadId: String,
        pinnedStore: PinnedSessionStore? = nil,
        workspaceId: String? = nil
    ) async -> Bool {
        guard let normalized = ChatSessionRenamePolicy.normalizedTitle(title) else {
            lastErrorMessage = "标题不能为空"
            return false
        }
        guard let index = threads.firstIndex(where: { $0.id == threadId }),
              threads[index].kind == .directChat else {
            return false
        }
        let previousTitle = threads[index].title
        guard previousTitle != normalized else { return true }

        threads[index].title = normalized
        pinnedStore?.updateTitle(sessionId: threadId, title: normalized, workspaceId: workspaceId)

        do {
            try await service.updateChatSessionTitle(
                sessionId: ChatThread.extractResourceId(from: threadId),
                title: normalized
            )
            return true
        } catch {
            if let revertIndex = threads.firstIndex(where: { $0.id == threadId }) {
                threads[revertIndex].title = previousTitle
            }
            pinnedStore?.updateTitle(sessionId: threadId, title: previousTitle, workspaceId: workspaceId)
            recordErrorIfNeeded(error)
            return false
        }
    }

    /// Incremental list sync that keeps the current rows, selection, and in-memory messages.
    /// Does not flip `isLoadingThreads` when the list is already populated, so the sidebar
    /// never blanks out during a manual refresh.
    ///
    /// 「待决策」 stays on the pre-refresh snapshot until `fetchThreads` returns both
    /// Direct Chat sessions and Issues, then publishes the new count and list together.
    public func refreshThreadListPreservingSelection() async {
        let preservedSelection = selectedThreadId
        let hadThreads = !threads.isEmpty
        if !hadThreads {
            isLoadingThreads = true
        }
        let startedHold = !isPendingDecisionPublicationHeld
        if startedHold {
            beginPendingDecisionPublicationHold()
        }
        defer {
            if !hadThreads {
                isLoadingThreads = false
            }
            if startedHold {
                endPendingDecisionPublicationHold()
            }
        }

        do {
            let fetchedThreads = try await service.fetchThreads()
            replaceThreadsFromServer(fetchedThreads)
            selectedThreadId = ManualThreadListRefreshPolicy.preservedSelection(
                currentSelection: preservedSelection,
                refreshedThreadIds: fetchedThreads.map(\.id)
            )
        } catch {
            recordErrorIfNeeded(error)
        }
    }

    public func selectThread(_ threadId: String) {
        let started = DesktopPerfLog.begin("session-select")
        defer { DesktopPerfLog.end("session-select", started) }
        let previousThreadId = selectedThreadId
        if let previousThreadId, previousThreadId != threadId {
            lastErrorMessage = nil
            if pendingChangeRequestByThread[previousThreadId] != nil {
                cancelRequestChanges(in: previousThreadId, clearDraft: true)
            }
            if loadingMessageThreadIds.contains(previousThreadId) {
                readsProtectedWhileLoading.insert(previousThreadId)
                zeroUnread(previousThreadId)
            }
        }
        if activeNewSessionDraft != nil {
            cancelNewSessionDraft()
        }
        selectedThreadId = threadId
        if loadingMessageThreadIds.contains(threadId) {
            readsProtectedWhileLoading.insert(threadId)
        }
        markThreadRead(threadId)
    }

    public func readWatermark(for threadId: String) -> ThreadReadWatermark? {
        readWatermarks[threadId]
    }

    /// Clears read cursors. Used when entering a workspace that has no saved snapshot.
    public func clearReadWatermarks() {
        readWatermarks = [:]
        readsProtectedWhileLoading = []
    }

    /// Optimistically marks `threadId` read and moves its watermark forward.
    public func markThreadRead(_ threadId: String, now: Date = Date()) {
        let latest = messagesByThread[threadId]?.last
        advanceReadWatermark(
            for: threadId,
            messageId: latest?.id.uuidString,
            messageAt: latest?.createdAt,
            now: now
        )
        zeroUnread(threadId)
    }

    func advanceReadWatermark(
        for threadId: String,
        messageId: String?,
        messageAt: Date?,
        now: Date = Date()
    ) {
        let existing = readWatermarks[threadId]
        readWatermarks[threadId] = ThreadReadWatermark(
            lastReadMessageId: messageId ?? existing?.lastReadMessageId,
            lastReadAt: ReadWatermarkMerger.advancedReadAt(
                local: existing?.lastReadAt,
                messageAt: messageAt,
                now: now
            )
        )
    }

    func zeroUnread(_ threadId: String) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }),
              threads[index].unreadCount != 0 else { return }
        threads[index].unreadCount = 0
    }

    /// Merges a server thread list with local read watermarks and any participants we already have.
    func replaceThreadsFromServer(_ fetched: [ChatThread], agents: [AgentContact] = []) {
        let previous = Dictionary(uniqueKeysWithValues: threads.map { ($0.id, $0) })
        var merged = fetched.map { server -> ChatThread in
            var copy = server
            if copy.participants.isEmpty,
               let prior = previous[copy.id],
               !prior.participants.isEmpty {
                copy.participants = prior.participants
            }
            copy.unreadCount = ReadWatermarkMerger.mergedUnreadCount(
                serverUnreadCount: server.unreadCount,
                serverLastActivityAt: server.lastActivityAt,
                local: readWatermarks[server.id],
                isViewing: server.id == selectedThreadId,
                leftWhileMessagesLoading: readsProtectedWhileLoading.contains(server.id)
            )
            return copy
        }
        if !agents.isEmpty {
            merged = AgentParticipantRebinder.rebind(threads: merged, agents: agents)
        }
        let mergedIds = Set(merged.map(\.id))
        for threadId in searchOnlyIssueThreadIds where !mergedIds.contains(threadId) {
            if let retained = previous[threadId] {
                merged.append(retained)
            }
        }
        threads = merged
    }

    /// Issue identifiers look like `ACM-1194`. Sidebar search uses this to look up closed issues
    /// that the active-issue list does not load.
    public nonisolated static func isIssueIdentifierQuery(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.range(of: #"^[A-Za-z][A-Za-z0-9]{1,7}-\d{1,6}$"#, options: .regularExpression) != nil
    }

    /// Resolves a bare issue identifier, including done issues, and keeps the thread available for selection.
    public func resolveIssueIdentifierSearch(_ query: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isIssueIdentifierQuery(trimmed) else { return }
        if threads.contains(where: { thread in
            thread.issueIdentifier?.caseInsensitiveCompare(trimmed) == .orderedSame
                || thread.activeIssueId?.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            return
        }
        guard let thread = try? await service.fetchIssueThread(identifierOrId: trimmed) else { return }
        searchOnlyIssueThreadIds.insert(thread.id)
        if let index = threads.firstIndex(where: { $0.id == thread.id }) {
            threads[index] = thread
        } else {
            threads.append(thread)
        }
    }

    public func beginPendingDecisionPublicationHold() {
        if !keepSettledPendingDecisionBaseline {
            let snapshot = leadDispatchSnapshot()
            frozenLeadDispatchSnapshot = snapshot
            settledPendingDecisionCount = snapshot.pendingItems.count
        } else if frozenLeadDispatchSnapshot == nil {
            frozenLeadDispatchSnapshot = leadDispatchSnapshot()
        }
        isPendingDecisionPublicationHeld = true
    }

    public func endPendingDecisionPublicationHold() {
        guard isPendingDecisionPublicationHeld else { return }
        isPendingDecisionPublicationHeld = false
        keepSettledPendingDecisionBaseline = false
        frozenLeadDispatchSnapshot = nil
        settledPendingDecisionCount = livePendingDecisionCount()
    }

    func livePendingDecisionCount() -> Int {
        leadDispatchSnapshot().pendingItems.count
    }

    public func pinnedBadgeSnapshot(for thread: ChatThread) -> PinnedSessionBadgeSnapshot {
        PinnedSessionBadgeSnapshot(
            unreadCount: thread.unreadCount,
            signalCategory: primarySignalCategory(for: thread.id),
            hasPendingReview: hasPendingReview(in: thread.id),
            hasOpenBlocker: hasOpenBlocker(in: thread.id),
            isRunning: isThreadRunning(thread.id)
        )
    }

    public func rebindAgentParticipants(using agents: [AgentContact]) {
        let rebound = AgentParticipantRebinder.rebind(threads: threads, agents: agents)
        guard rebound != threads else { return }
        threads = rebound
    }

    /// Messages worth keeping for the next visit: the open thread, plus a few recent ones.
    public func messagesForWorkspaceSnapshot() -> [String: [ChatMessageItem]] {
        var result: [String: [ChatMessageItem]] = [:]
        if let selectedThreadId, let list = messagesByThread[selectedThreadId], !list.isEmpty {
            result[selectedThreadId] = Array(list.suffix(Self.maxInMemoryMessagesPerThread))
        }
        let others = threads
            .map(\.id)
            .filter { $0 != selectedThreadId }
            .sorted { lhs, rhs in
                let left = threads.first(where: { $0.id == lhs })?.lastActivityAt ?? .distantPast
                let right = threads.first(where: { $0.id == rhs })?.lastActivityAt ?? .distantPast
                return left > right
            }
        for threadId in others.prefix(8) {
            guard let list = messagesByThread[threadId], !list.isEmpty else { continue }
            result[threadId] = Array(list.suffix(Self.maxInactiveThreadMessages))
        }
        return result
    }

    public func restoreDesktopSnapshot(_ snapshot: WorkspaceDesktopSnapshot) {
        let started = DesktopPerfLog.begin("snapshot-restore")
        defer { DesktopPerfLog.end("snapshot-restore", started) }
        threads = snapshot.threads
        messagesByThread = snapshot.messagesByThread
        projects = snapshot.projects
        readWatermarks = snapshot.readWatermarks
        readsProtectedWhileLoading = snapshot.readsProtectedWhileLoading
        settledPendingDecisionCount = snapshot.settledPendingDecisionCount
        keepSettledPendingDecisionBaseline = true
        isPendingDecisionPublicationHeld = false
        if let preferred = preferredSelectionThreadId,
           snapshot.threads.contains(where: { $0.id == preferred }) {
            selectedThreadId = preferred
            markThreadRead(preferred)
        } else if let selected = snapshot.selectedThreadId,
                  snapshot.threads.contains(where: { $0.id == selected }) {
            selectedThreadId = selected
        } else {
            selectedThreadId = snapshot.threads.first?.id
        }
    }

    // MARK: - New Agent Session Lifecycle

    /// Resolves the default Agent for 「新建 Agent 会话」: current Direct Chat's Agent if
    /// viewing a Direct Chat, otherwise the first available Agent in `agents`.
    public func defaultAgentForNewSession(agents: [AgentContact]) -> AgentContact? {
        AgentSessionCreationPolicy.defaultAgent(selectedThread: selectedThread, agents: agents)
    }

    /// Starts an ephemeral new-session draft without mutating `threads` or issuing network calls.
    @discardableResult
    public func startNewSessionDraft(agents: [AgentContact]) -> NewAgentSessionDraft? {
        sessionCreationError = nil
        guard let defaultAgent = defaultAgentForNewSession(agents: agents) else {
            activeNewSessionDraft = nil
            return nil
        }
        let draft = NewAgentSessionDraft(selectedAgentId: defaultAgent.id)
        activeNewSessionDraft = draft
        return draft
    }

    /// Cancels an uncommitted new-session draft, leaving zero ghost threads, drafts, or errors.
    public func cancelNewSessionDraft() {
        activeNewSessionDraft = nil
        sessionCreationError = nil
    }

    /// Creates a new Direct Chat session with `agent`, selects it, refreshes the sidebar thread
    /// list, and optionally sends `initialMessage` right away.
    @discardableResult
    public func createAgentSession(
        agent: AgentContact,
        title: String? = nil,
        initialMessage: String? = nil
    ) async -> ChatThread? {
        guard !isCreatingSession else { return nil }
        isCreatingSession = true
        sessionCreationError = nil
        defer { isCreatingSession = false }

        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTitle = (trimmedTitle?.isEmpty == false) ? trimmedTitle : nil
        let trimmedInitial = initialMessage?.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            var created = try await service.createChatSession(agentId: agent.id, title: effectiveTitle)
            if created.participants.isEmpty {
                created.participants = [agent]
            }
            if created.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                created.title = effectiveTitle ?? agent.name
            }

            if let existingIndex = threads.firstIndex(where: { $0.id == created.id }) {
                threads[existingIndex] = created
            } else {
                threads.insert(created, at: 0)
            }
            if messagesByThread[created.id] == nil {
                messagesByThread[created.id] = []
            }

            activeNewSessionDraft = nil
            sessionCreationError = nil
            selectedThreadId = created.id

            // Refresh sidebar list so server-side ordering/metadata stays in sync while
            // guaranteeing the newly created session remains present and selected.
            if let refreshed = try? await service.fetchThreads() {
                var merged = refreshed
                if let idx = merged.firstIndex(where: { $0.id == created.id }) {
                    if merged[idx].participants.isEmpty {
                        merged[idx].participants = created.participants
                    }
                    merged[idx].unreadCount = 0
                } else {
                    merged.insert(created, at: 0)
                }
                threads = merged
                selectedThreadId = created.id
            }

            if let trimmedInitial, !trimmedInitial.isEmpty {
                await sendPrompt(trimmedInitial, in: created.id)
            }

            return threads.first(where: { $0.id == created.id }) ?? created
        } catch {
            sessionCreationError = error.localizedDescription
            return nil
        }
    }

    /// Awaits any in-flight background hydration started by `loadInitialData()` (useful in tests
    /// that assert secondary threads' messages right after initial load).
    public func waitForBackgroundHydration() async {
        await backgroundHydrationTask?.value
    }

    public func loadInitialData() async {
        loadGeneration += 1
        let generation = loadGeneration
        if threads.isEmpty {
            workspaceDataEpoch &+= 1
        }
        backgroundHydrationTask?.cancel()
        backgroundHydrationTask = nil
        isHydratingBackgroundThreads = false
        cancelAllBufferedStreamingDeltas()
        isLoading = true
        isLoadingThreads = true
        lastErrorMessage = nil
        beginPendingDecisionPublicationHold()
        defer {
            if generation == loadGeneration {
                isLoadingThreads = false
                isLoading = isSwitchingWorkspace
                if !isHydratingBackgroundThreads {
                    endPendingDecisionPublicationHold()
                }
            }
        }

        do {
            let fetchedThreads = try await service.fetchThreads()
            guard generation == loadGeneration else { return }
            replaceThreadsFromServer(fetchedThreads)

            if let preferred = preferredSelectionThreadId {
                preferredSelectionThreadId = nil
                if fetchedThreads.contains(where: { $0.id == preferred }) {
                    selectedThreadId = preferred
                } else {
                    selectedThreadId = nil
                }
            } else if selectedThreadId == nil || !fetchedThreads.contains(where: { $0.id == selectedThreadId }) {
                selectedThreadId = fetchedThreads.first?.id
            }
            if let currentSelectedId = selectedThreadId {
                markThreadRead(currentSelectedId)
            }

            let validThreadIds = Set(fetchedThreads.map(\.id))
            for staleId in Array(messagesByThread.keys) where !validThreadIds.contains(staleId) {
                messagesByThread.removeValue(forKey: staleId)
                wakeupsByThread.removeValue(forKey: staleId)
                streamingMessageIdsByThread.removeValue(forKey: staleId)
                ephemeralStreamMessageIdsByThread.removeValue(forKey: staleId)
                supersededStreamMessageIdsByThread.removeValue(forKey: staleId)
                optimisticUserMessageIdsByThread.removeValue(forKey: staleId)
                activeStreamingThreadIds.remove(staleId)
                pendingChangeRequestByThread.removeValue(forKey: staleId)
            }

            // Unblock the primary workspace UI immediately once the thread & issue list is ready.
            isLoadingThreads = false
            isLoading = false

            let targetSelectedId = selectedThreadId
            var orderedIds: [String] = []
            if let targetSelectedId, fetchedThreads.contains(where: { $0.id == targetSelectedId }) {
                orderedIds.append(targetSelectedId)
            }
            for thread in fetchedThreads where thread.id != targetSelectedId {
                orderedIds.append(thread.id)
            }

            // Fetch ONLY the active selected thread's messages (+ wakeups concurrently, 0 extra RTT)
            // immediately so the open conversation renders right away, while projects and all other
            // threads hydrate asynchronously.
            if let firstId = orderedIds.first {
                loadingMessageThreadIds.insert(firstId)
                defer {
                    if generation == loadGeneration {
                        loadingMessageThreadIds.remove(firstId)
                    }
                }
                let shouldLoadFirstWakeups = !isIssueThread(firstId)
                let currentService = self.service
                async let messagesResult: Result<[ChatMessageItem], Error> = {
                    do {
                        return .success(try await currentService.fetchMessages(for: firstId))
                    } catch {
                        return .failure(error)
                    }
                }()
                async let firstWakeupsResult: [ChatWakeupItem]? = {
                    guard shouldLoadFirstWakeups else { return nil }
                    return try? await currentService.fetchChatWakeups(for: firstId)
                }()
                let (msgResult, firstWakeups) = await (messagesResult, firstWakeupsResult)
                guard generation == loadGeneration else { return }
                switch msgResult {
                case .success(let raw):
                    applyRestMessages(raw, for: firstId)
                case .failure(let error):
                    recordErrorIfNeeded(error)
                }
                if let firstWakeups {
                    wakeupsByThread[firstId] = firstWakeups.sorted { $0.createdAt < $1.createdAt }
                }
            }

            // Kick off projects and remaining thread hydration.
            // In `.live` mode this runs asynchronously so Workspace launch & switching NEVER wait
            // for dozens of secondary HTTP calls; in `.mock` mode (in-memory, ~0ms) we await it so
            // deterministic mock snapshots and tests see the full dataset immediately.
            let remainingIds = Array(orderedIds.dropFirst())
            let currentService = self.service
            if !remainingIds.isEmpty {
                isHydratingBackgroundThreads = true
            }
            let hydrationTask = Task { @MainActor [weak self] in
                defer {
                    if let self, self.loadGeneration == generation {
                        self.isHydratingBackgroundThreads = false
                        self.endPendingDecisionPublicationHold()
                    }
                }
                guard let self, self.loadGeneration == generation, !Task.isCancelled else { return }

                if let fetchedProjects = try? await currentService.fetchProjects(),
                   self.loadGeneration == generation,
                   !Task.isCancelled {
                    self.projects = fetchedProjects
                }

                let batchSize = 6
                var index = 0
                while index < remainingIds.count {
                    guard self.loadGeneration == generation, !Task.isCancelled else { return }
                    let end = min(index + batchSize, remainingIds.count)
                    let batch = Array(remainingIds[index..<end])
                    let results: [(String, Result<[ChatMessageItem], Error>, [ChatWakeupItem]?)] = await withTaskGroup(
                        of: (String, Result<[ChatMessageItem], Error>, [ChatWakeupItem]?).self
                    ) { group in
                        for tid in batch {
                            let shouldLoadWakeups = !tid.hasPrefix(ChatThread.issueIDPrefix)
                            group.addTask {
                                let msgResult: Result<[ChatMessageItem], Error>
                                do {
                                    let msgs = try await currentService.fetchMessages(for: tid)
                                    msgResult = .success(msgs)
                                } catch {
                                    msgResult = .failure(error)
                                }
                                let wakeups: [ChatWakeupItem]? = shouldLoadWakeups
                                    ? (try? await currentService.fetchChatWakeups(for: tid))
                                    : nil
                                return (tid, msgResult, wakeups)
                            }
                        }
                        var collected: [(String, Result<[ChatMessageItem], Error>, [ChatWakeupItem]?)] = []
                        for await result in group {
                            collected.append(result)
                        }
                        return collected
                    }
                    guard self.loadGeneration == generation, !Task.isCancelled else { return }
                    for (tid, result, wakeups) in results {
                        if case .success(let msgs) = result {
                            self.applyRestMessages(msgs, for: tid)
                        }
                        if let wakeups, !self.isIssueThread(tid) {
                            self.wakeupsByThread[tid] = wakeups.sorted { $0.createdAt < $1.createdAt }
                        }
                    }
                    index = end
                }
                if self.loadGeneration == generation, !Task.isCancelled {
                    self.syncAllDerivedIssues()
                }
            }
            backgroundHydrationTask = hydrationTask
            if mode == .mock {
                await hydrationTask.value
            }
            syncAllDerivedIssues()
        } catch {
            if generation == loadGeneration {
                recordErrorIfNeeded(error)
            }
        }
    }

    /// Loads or refreshes messages for a single thread (e.g. when switching threads in the sidebar),
    /// exposing per-thread loading state without clearing cached messages.
    public func loadMessages(for threadId: String, force: Bool = false) async {
        if !force, mode == .mock, messagesByThread[threadId] != nil {
            return
        }
        guard !loadingMessageThreadIds.contains(threadId) else { return }

        let hasCachedMessages = !(messagesByThread[threadId]?.isEmpty ?? true)
        if hasCachedMessages && !force {
            await Task.yield()
        }

        let generation = loadGeneration
        setThreadHistoryLoad(threadId, isLoading: true)
        defer {
            if generation == loadGeneration {
                setThreadHistoryLoad(threadId, isLoading: false)
            }
        }

        do {
            let messageService = service
            let fetched = try await Task.detached {
                try await messageService.fetchMessages(for: threadId)
            }.value
            guard generation == loadGeneration else { return }
            if hasCachedMessages && !force {
                await Task.yield()
            }
            let applyStarted = DesktopPerfLog.begin("apply-messages")
            applyRestMessages(fetched, for: threadId)
            DesktopPerfLog.end("apply-messages", applyStarted)
            if !isIssueThread(threadId) {
                await loadWakeups(for: threadId)
            }
        } catch {
            guard generation == loadGeneration else { return }
            recordErrorIfNeeded(error)
        }
    }

    public func sendPrompt(
        _ text: String,
        attachments: [URL] = [],
        in threadId: String,
        parentCommentId: String? = nil
    ) async {
        if pendingChangeRequestByThread[threadId] != nil {
            _ = await submitPendingChangeRequest(feedback: text, attachments: attachments, in: threadId)
            return
        }

        if isThreadRunning(threadId) {
            await steerRunningAgent(text, attachments: attachments, in: threadId)
            return
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }

        lastErrorMessage = nil
        composerDraftByThread[threadId] = ""
        quickActionsByThread[threadId] = []

        pruneCompletedEphemeralStreamIds(in: threadId)
        supersededStreamMessageIdsByThread.removeValue(forKey: threadId)

        let promptId = UUID()
        let promptItem = ChatMessageItem.userPrompt(
            id: promptId,
            text: trimmed,
            attachments: attachments,
            sourceCommentId: threadId.hasPrefix(ChatThread.issueIDPrefix) ? "local-\(promptId.uuidString)" : nil,
            parentCommentId: parentCommentId
        )
        optimisticUserMessageIdsByThread[threadId, default: []].insert(promptItem.id)
        appendMessage(promptItem, to: threadId)
        pendingReplyStartedAtByThread[threadId] = promptItem.createdAt
        touchThreadActivity(threadId)

        beginStreaming(in: threadId)
        var locallyStreamedMessageIds: Set<UUID> = []
        defer {
            if !locallyStreamedMessageIds.isEmpty {
                finalizeStreamingMessages(in: threadId, matchingMessageIds: locallyStreamedMessageIds)
            }
            if mode == .mock && activeRunId(for: threadId) == nil {
                pendingReplyStartedAtByThread.removeValue(forKey: threadId)
            }
            endStreaming(in: threadId)
        }

        do {
            let stream = try await service.sendMessage(
                text: trimmed,
                attachments: attachments,
                in: threadId,
                parentCommentId: parentCommentId
            )
            for await update in stream {
                if case .upsertMessage(let msg) = update, case .agentText(_, true) = msg.content {
                    locallyStreamedMessageIds.insert(msg.id)
                } else if case .appendAgentTextDelta(let msgId, _, let isStreaming) = update {
                    if isStreaming {
                        locallyStreamedMessageIds.insert(msgId)
                    } else {
                        locallyStreamedMessageIds.remove(msgId)
                    }
                }
                applyStreamUpdate(update, in: threadId)
            }
        } catch {
            pendingReplyStartedAtByThread.removeValue(forKey: threadId)
            recordErrorIfNeeded(error)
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

        pruneCompletedEphemeralStreamIds(in: threadId)

        let promptItem = ChatMessageItem.userPrompt(text: trimmed, attachments: attachments)
        optimisticUserMessageIdsByThread[threadId, default: []].insert(promptItem.id)
        appendMessage(promptItem, to: threadId)
        if activeRunId(for: threadId) == nil {
            pendingReplyStartedAtByThread[threadId] = promptItem.createdAt
        }
        touchThreadActivity(threadId)

        let targetRunId = runId ?? activeRunId(for: threadId)

        beginStreaming(in: threadId)
        var locallyStreamedMessageIds: Set<UUID> = []
        defer {
            if !locallyStreamedMessageIds.isEmpty {
                finalizeStreamingMessages(in: threadId, matchingMessageIds: locallyStreamedMessageIds)
            }
            if mode == .mock && activeRunId(for: threadId) == nil {
                pendingReplyStartedAtByThread.removeValue(forKey: threadId)
            }
            endStreaming(in: threadId)
        }

        do {
            let stream = try await service.steerAgent(
                text: trimmed,
                attachments: attachments,
                in: threadId,
                runId: targetRunId
            )
            for await update in stream {
                if case .upsertMessage(let msg) = update, case .agentText(_, true) = msg.content {
                    locallyStreamedMessageIds.insert(msg.id)
                } else if case .appendAgentTextDelta(let msgId, _, let isStreaming) = update {
                    if isStreaming {
                        locallyStreamedMessageIds.insert(msgId)
                    } else {
                        locallyStreamedMessageIds.remove(msgId)
                    }
                }
                applyStreamUpdate(update, in: threadId)
            }
        } catch {
            pendingReplyStartedAtByThread.removeValue(forKey: threadId)
            recordErrorIfNeeded(error)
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
        if pendingChangeRequestByThread[threadId]?.messageId == messageId {
            cancelRequestChanges(in: threadId, clearDraft: true)
        }
        await transitionReviewGate(
            messageId: messageId,
            in: threadId,
            to: .approved,
            comment: nil
        )
    }

    /// Confirms the current review round passed by posting an issue comment while keeping
    /// the issue in `In Review` (without forcing terminal `Done` status).
    public func confirmReviewPassed(
        messageId: UUID,
        in threadId: String,
        comment: String? = nil
    ) async {
        if pendingChangeRequestByThread[threadId]?.messageId == messageId {
            cancelRequestChanges(in: threadId, clearDraft: true)
        }

        guard var list = messagesByThread[threadId],
              let index = list.firstIndex(where: { $0.id == messageId }),
              case .reviewGate(let issueId, let title, let files, let additions, let deletions, _, _) = list[index].content else {
            return
        }

        let previousContent = list[index].content
        let primaryAgentId = threads.first(where: { $0.id == threadId })?.primaryAgent?.id
        let previousAgentStatus = primaryAgentId.flatMap { id in
            threads.first(where: { $0.id == threadId })?.participants.first(where: { $0.id == id })?.status
        }

        list[index].content = .reviewGate(
            issueId: issueId,
            title: title,
            filesChanged: files,
            additions: additions,
            deletions: deletions,
            summary: "已确认本轮审查通过（保留 In Review），可在 Multica 中继续流转或合并 PR。",
            status: .approved
        )
        messagesByThread[threadId] = list
        touchThreadActivity(threadId)

        if let primaryAgentId {
            updateParticipantStatus(agentId: primaryAgentId, status: .idle)
        }

        do {
            try await service.confirmReviewPassed(for: issueId, in: threadId, comment: comment)
            syncDerivedProgressCards(forIssueThreadId: threadId)
        } catch {
            var reverted = messagesByThread[threadId] ?? []
            if let revertIndex = reverted.firstIndex(where: { $0.id == messageId }) {
                reverted[revertIndex].content = previousContent
                messagesByThread[threadId] = reverted
            }
            if let primaryAgentId, let previousAgentStatus {
                updateParticipantStatus(agentId: primaryAgentId, status: previousAgentStatus)
            }
            recordErrorIfNeeded(error)
        }
    }

    /// Enters an explicit, cancelable `Request Changes` composer draft mode without auto-sending
    /// any message or injecting sticky prefixes.
    public func beginRequestChanges(messageId: UUID, in threadId: String) {
        guard let list = messagesByThread[threadId],
              let item = list.first(where: { $0.id == messageId }),
              case .reviewGate(let issueId, let title, _, _, _, _, let status) = item.content,
              status != .approved && status != .rejected else {
            return
        }
        pendingChangeRequestByThread[threadId] = PendingChangeRequest(
            messageId: messageId,
            issueId: issueId,
            title: title
        )
    }

    /// Exits `Request Changes` draft mode and clears any lingering composer draft text.
    public func cancelRequestChanges(in threadId: String, clearDraft: Bool = true) {
        pendingChangeRequestByThread.removeValue(forKey: threadId)
        if clearDraft {
            composerDraftByThread[threadId] = ""
        }
    }

    /// Submits the user's real `Request Changes` feedback and clears draft state upon success.
    @discardableResult
    public func submitPendingChangeRequest(
        feedback: String,
        attachments: [URL] = [],
        in threadId: String
    ) async -> Bool {
        _ = attachments
        guard let pending = pendingChangeRequestByThread[threadId] else { return false }
        let trimmed = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        lastErrorMessage = nil
        let previousDraft = composerDraftByThread[threadId]
        composerDraftByThread[threadId] = ""
        pendingChangeRequestByThread.removeValue(forKey: threadId)

        let succeeded = await transitionReviewGate(
            messageId: pending.messageId,
            in: threadId,
            to: .changesRequested,
            comment: trimmed
        )

        if succeeded {
            if mode == .mock {
                appendMessage(ChatMessageItem.userPrompt(text: trimmed), to: threadId)
            }
            composerDraftByThread[threadId] = ""
            pendingChangeRequestByThread.removeValue(forKey: threadId)
        } else {
            pendingChangeRequestByThread[threadId] = pending
            composerDraftByThread[threadId] = previousDraft ?? trimmed
        }
        return succeeded
    }

    public func requestChanges(
        messageId: UUID,
        in threadId: String,
        comment: String? = nil
    ) async {
        let trimmedComment = comment?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveComment = (trimmedComment?.isEmpty == false) ? trimmedComment : nil

        let succeeded = await transitionReviewGate(
            messageId: messageId,
            in: threadId,
            to: .changesRequested,
            comment: effectiveComment
        )

        if succeeded {
            pendingChangeRequestByThread.removeValue(forKey: threadId)
            composerDraftByThread[threadId] = ""
        }
    }

    public func rejectReview(
        messageId: UUID,
        in threadId: String,
        reason: String? = nil
    ) async {
        if pendingChangeRequestByThread[threadId]?.messageId == messageId {
            cancelRequestChanges(in: threadId, clearDraft: true)
        }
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
        finalizeStreamingMessages(in: threadId)
        touchThreadActivity(threadId)

        do {
            try await service.answerBlocker(option: option, for: issueId, in: threadId)
            syncDerivedProgressCards(forIssueThreadId: threadId)
        } catch {
            var reverted = messagesByThread[threadId] ?? []
            if let revertIndex = reverted.firstIndex(where: { $0.id == messageId }) {
                reverted[revertIndex].content = previousContent
                messagesByThread[threadId] = reverted
            }
            recordErrorIfNeeded(error)
        }
    }

    /// Submits an inline free-text reply on a blocked issue and resumes it (`in_progress`) in one step.
    @discardableResult
    public func replyAndResumeBlocker(
        _ reply: String,
        messageId: UUID,
        in threadId: String
    ) async -> Bool {
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var list = messagesByThread[threadId],
              let index = list.firstIndex(where: { $0.id == messageId }),
              case .blockerQuestion(let issueId, let prompt, let options, _) = list[index].content else {
            return false
        }

        lastErrorMessage = nil
        let previousContent = list[index].content
        list[index].content = .blockerQuestion(
            issueId: issueId,
            prompt: prompt,
            options: options,
            selectedOption: trimmed
        )
        messagesByThread[threadId] = list
        finalizeStreamingMessages(in: threadId)
        touchThreadActivity(threadId)

        do {
            try await service.replyAndResumeBlocker(reply: trimmed, for: issueId, in: threadId)
            syncDerivedProgressCards(forIssueThreadId: threadId)
            if mode == .mock {
                appendMessage(ChatMessageItem.userPrompt(text: trimmed), to: threadId)
            }
            return true
        } catch {
            var reverted = messagesByThread[threadId] ?? []
            if let revertIndex = reverted.firstIndex(where: { $0.id == messageId }) {
                reverted[revertIndex].content = previousContent
                messagesByThread[threadId] = reverted
            }
            recordErrorIfNeeded(error)
            return false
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
        } catch let error where error.isCancellationError {
            diffStateByIssue[issueId] = .idle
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
            recordErrorIfNeeded(error)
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
            } catch let error where error.isCancellationError {
                self.connectionState = .disconnected
            } catch {
                self.recordErrorIfNeeded(error)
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
            finalizeAllStreamingMessages()

        case .heartbeat, .unknown, .runtimeUpdated, .runtimeStatusUpdated, .syncRefreshRequested:
            break

        case .quickActionsUpdated(let threadId, let messageId, let taskId, let actions, let failed):
            guard !failed else { break }
            let targetMessageId = resolveQuickActionsTargetMessageId(
                in: threadId,
                explicitMessageId: messageId,
                taskId: taskId
            )
            if let targetMessageId {
                quickActionsByMessageId[targetMessageId] = actions
                if var list = messagesByThread[threadId],
                   let idx = list.firstIndex(where: { $0.id == targetMessageId }) {
                    list[idx].quickActions = actions
                    messagesByThread[threadId] = list
                }
                if isLatestConversationalMessage(targetMessageId, in: threadId) {
                    quickActionsByThread[threadId] = actions
                }
            } else if messageId == nil, taskId == nil {
                quickActionsByThread[threadId] = actions
            }

        case .chatWakeupChanged(let threadId, _, let status, let taskId):
            guard !isIssueThread(threadId) else { break }
            let isTriggered = status == .fired || (taskId != nil && status != .cancelled && status != .failed)
            if isTriggered {
                if pendingReplyStartedAtByThread[threadId] == nil {
                    pendingReplyStartedAtByThread[threadId] = Date()
                }
            }
            Task { [weak self] in
                await self?.loadWakeups(for: threadId)
                if isTriggered {
                    await self?.loadMessages(for: threadId, force: true)
                }
            }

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
            finalizeStreamingMessages(in: threadId, completingRunId: taskId)

        case .messageUpserted(let threadId, let rawMessage):
            let message = enrichMessageAuthor(rawMessage, in: threadId)
            if let actions = message.quickActions {
                quickActionsByMessageId[message.id] = actions
            }
            let wasNew = !(messagesByThread[threadId]?.contains(where: { $0.id == message.id }) ?? false)
            switch message.content {
            case .agentText(_, true):
                if wasNew {
                    quickActionsByThread[threadId] = []
                }
                trackEphemeralStreamMessageId(message.id, in: threadId)
                applyStreamUpdate(.upsertMessage(message), in: threadId)
                updateSSEStreamingFlag(threadId: threadId, messageId: message.id, isStreaming: true)
                if wasNew {
                    incrementUnreadIfUnselected(threadId)
                }

            case .agentText(_, false):
                cancelBufferedStreamingDelta(for: threadId)
                let replacedEphemeral = upsertCanonicalAgentMessage(message, in: threadId)
                if wasNew && !replacedEphemeral {
                    quickActionsByThread[threadId] = []
                }
                finalizeStreamingMessages(in: threadId)
                if wasNew && !replacedEphemeral {
                    incrementUnreadIfUnselected(threadId)
                }
                if isDirectChatThread(threadId) {
                    scanAndBindReferencedIssues(in: threadId)
                } else if isIssueThread(threadId) {
                    syncDerivedProgressCards(forIssueThreadId: threadId)
                }

            case .userPrompt(let incomingText, _):
                quickActionsByThread[threadId] = []
                pruneCompletedEphemeralStreamIds(in: threadId)
                supersededStreamMessageIdsByThread.removeValue(forKey: threadId)
                let reconciledOptimistic = upsertCanonicalUserMessage(
                    message,
                    incomingText: incomingText,
                    in: threadId
                )
                regroupIssueTimelineIfNeeded(threadId)
                if wasNew && !reconciledOptimistic {
                    incrementUnreadIfUnselected(threadId)
                }

            case .reviewGate, .blockerQuestion:
                applyStreamUpdate(.upsertMessage(message), in: threadId)
                finalizeStreamingMessages(in: threadId)
                if wasNew {
                    incrementUnreadIfUnselected(threadId)
                }
                if isIssueThread(threadId) {
                    syncDerivedProgressCards(forIssueThreadId: threadId)
                }

            case .liveRunStatus(let runId, _, _, _, true):
                applyStreamUpdate(.upsertMessage(message), in: threadId)
                finalizeStreamingMessages(in: threadId, completingRunId: runId)
                if wasNew {
                    incrementUnreadIfUnselected(threadId)
                }
                if isIssueThread(threadId) {
                    syncDerivedProgressCards(forIssueThreadId: threadId)
                }

            case .liveRunStatus(_, _, _, _, false):
                applyStreamUpdate(.upsertMessage(message), in: threadId)
                if wasNew {
                    incrementUnreadIfUnselected(threadId)
                }

            case .wakeupDivider(let wakeupId, _):
                quickActionsByThread[threadId] = []
                pendingReplyStartedAtByThread[threadId] = message.createdAt
                applyStreamUpdate(.upsertMessage(message), in: threadId)
                if !isIssueThread(threadId) {
                    Task { [weak self] in
                        if let wakeupId, self?.wakeup(withId: wakeupId, in: threadId) == nil {
                            await self?.loadWakeups(for: threadId)
                        }
                        await self?.loadMessages(for: threadId, force: true)
                    }
                }
            }

        case .agentTextDelta(
            let threadId,
            let messageId,
            let senderAgentId,
            let senderName,
            let delta,
            let isStreaming
        ):
            if supersededStreamMessageIdsByThread[threadId]?.contains(messageId) == true {
                if !isStreaming {
                    updateSSEStreamingFlag(threadId: threadId, messageId: messageId, isStreaming: false)
                }
                return
            }

            let thread = threads.first(where: { $0.id == threadId })
            let normalizedIncomingId = AgentContact.normalizedAgentId(senderAgentId)
            let effectiveAgentId: String?
            if let normalizedIncomingId {
                effectiveAgentId = normalizedIncomingId
            } else if AgentContact.isGenericDisplayName(senderName), let thread, !thread.isGroup {
                effectiveAgentId = thread.primaryAgent?.id
            } else {
                effectiveAgentId = nil
            }
            let resolvedName = resolveAgentName(
                effectiveAgentId,
                explicitName: senderName,
                in: threadId
            )

            let list = messagesByThread[threadId] ?? []
            let isPureStreamingContinuation: Bool = {
                guard isStreaming,
                      let index = list.firstIndex(where: { $0.id == messageId }),
                      case .agentText(_, let wasStreaming) = list[index].content else {
                    return false
                }
                return wasStreaming
            }()

            if isPureStreamingContinuation,
               shouldCoalesceStreamingDelta(threadId: threadId, messageId: messageId) {
                enqueueBufferedStreamingDelta(
                    threadId: threadId,
                    messageId: messageId,
                    senderAgentId: effectiveAgentId,
                    senderName: resolvedName,
                    delta: delta,
                    isFromSSE: true
                )
                return
            }

            let pendingPrefix = takeBufferedStreamingDelta(for: threadId, matching: messageId)
            let combinedDelta = pendingPrefix + delta
            applyAgentTextDeltaNow(
                threadId: threadId,
                messageId: messageId,
                effectiveAgentId: effectiveAgentId,
                resolvedName: resolvedName,
                delta: combinedDelta,
                isStreaming: isStreaming,
                isFromSSE: true
            )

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
            if isCompleted && isIssueThread(threadId) {
                syncDerivedProgressCards(forIssueThreadId: threadId)
            }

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
            finalizeStreamingMessages(in: threadId)
            touchThreadActivity(threadId)

            if let agentId = senderAgentId ?? threads.first(where: { $0.id == threadId })?.primaryAgent?.id {
                updateParticipantStatus(agentId: agentId, status: status == .pending ? .waitingReview : .idle)
            }
            if isIssueThread(threadId) {
                syncDerivedProgressCards(forIssueThreadId: threadId)
            }

        case .reviewGateUpdated(let threadId, let issueId, let status):
            finalizeStreamingMessages(in: threadId)
            if var list = messagesByThread[threadId] {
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
            }
            handleDerivedIssueStatusTransition(
                issueId: issueId,
                issueThreadId: threadId,
                reviewDecision: status
            )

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
            finalizeStreamingMessages(in: threadId)
            touchThreadActivity(threadId)
            if isIssueThread(threadId) {
                syncDerivedProgressCards(forIssueThreadId: threadId)
            }

        case .blockerResolved(let threadId, let issueId, let selectedOption):
            if var list = messagesByThread[threadId] {
                var changed = false
                for index in list.indices {
                    if case .blockerQuestion(let existingIssueId, let prompt, let options, let existingSelection) = list[index].content,
                       existingIssueId == issueId,
                       existingSelection == nil {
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
            }
            handleDerivedBlockerResolved(issueId: issueId, selectedOption: selectedOption)

        case .agentStatusUpdated(let agentId, let status, let threadId):
            updateParticipantStatus(agentId: agentId, status: status)
            if status != .running {
                finalizeStreamingMessages(forAgentId: agentId, in: threadId)
            }

        case .agentUpserted(let agent):
            for threadIndex in threads.indices {
                for participantIndex in threads[threadIndex].participants.indices {
                    if threads[threadIndex].participants[participantIndex].id == agent.id {
                        threads[threadIndex].participants[participantIndex] = agent
                    }
                }
            }
            for tid in Array(messagesByThread.keys) {
                guard var list = messagesByThread[tid] else { continue }
                var changed = false
                for idx in list.indices {
                    if list[idx].senderAgentId == agent.id && AgentContact.isGenericDisplayName(list[idx].senderName) {
                        list[idx].senderName = agent.name
                        changed = true
                    }
                }
                if changed {
                    messagesByThread[tid] = list
                }
            }
            if agent.status != .running {
                finalizeStreamingMessages(forAgentId: agent.id, in: nil)
            }
            onAgentStatusChanged?(agent.id, agent.status)
        }
    }

    // MARK: - Private Helpers

    @discardableResult
    private func transitionReviewGate(
        messageId: UUID,
        in threadId: String,
        to decision: ReviewDecision,
        comment: String?
    ) async -> Bool {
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
            return false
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
            syncDerivedProgressCards(forIssueThreadId: threadId)
            return true
        } catch {
            var reverted = messagesByThread[threadId] ?? []
            if let revertIndex = reverted.firstIndex(where: { $0.id == messageId }) {
                reverted[revertIndex].content = previousContent
                messagesByThread[threadId] = reverted
            }
            if let primaryAgentId, let previousAgentStatus {
                updateParticipantStatus(agentId: primaryAgentId, status: previousAgentStatus)
            }
            recordErrorIfNeeded(error)
            return false
        }
    }

    private func applyStreamUpdate(_ update: ChatStreamUpdate, in threadId: String) {
        switch update {
        case .upsertMessage(let rawMessage):
            let message = Self.sanitizedMessageForStorage(rawMessage)
            var list = messagesByThread[threadId] ?? []
            if let index = list.firstIndex(where: { $0.id == message.id }) {
                if case .liveRunStatus(let existingRunId, let existingStep, let existingElapsed, var existingLogs, true) = list[index].content,
                   case .liveRunStatus(_, _, let incomingElapsed, let incomingLogs, false) = message.content {
                    for line in incomingLogs where !existingLogs.contains(line) {
                        existingLogs.append(Self.boundedLogLine(line))
                    }
                    Self.trimRunLogsInPlace(&existingLogs)
                    list[index].content = .liveRunStatus(
                        runId: existingRunId,
                        currentStep: existingStep,
                        elapsedSeconds: resolvedRunElapsed(
                            runId: existingRunId,
                            reported: incomingElapsed,
                            existing: existingElapsed,
                            isCompleted: true
                        ),
                        logs: existingLogs,
                        isCompleted: true
                    )
                } else {
                    list[index] = message
                }
            } else {
                list.append(message)
            }
            Self.trimThreadMessagesInPlace(&list, limit: Self.maxInMemoryMessagesPerThread)
            if threadId.hasPrefix(ChatThread.issueIDPrefix) {
                list = IssueCommentThreads.groupedTimeline(list)
            }
            messagesByThread[threadId] = list
            bumpThreadRevision(for: threadId)
            switch message.content {
            case .agentText(let markdown, _):
                if !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    pendingReplyStartedAtByThread.removeValue(forKey: threadId)
                }
            case .liveRunStatus, .reviewGate, .blockerQuestion:
                pendingReplyStartedAtByThread.removeValue(forKey: threadId)
            case .userPrompt, .wakeupDivider:
                break
            }
            touchThreadActivity(threadId)

        case .appendAgentTextDelta(let messageId, let delta, let isStreaming):
            let list = messagesByThread[threadId] ?? []
            let isPureStreamingContinuation: Bool = {
                guard isStreaming,
                      let index = list.firstIndex(where: { $0.id == messageId }),
                      case .agentText(_, let wasStreaming) = list[index].content else {
                    return false
                }
                return wasStreaming
            }()

            if isPureStreamingContinuation,
               shouldCoalesceStreamingDelta(threadId: threadId, messageId: messageId) {
                enqueueBufferedStreamingDelta(
                    threadId: threadId,
                    messageId: messageId,
                    senderAgentId: nil,
                    senderName: nil,
                    delta: delta,
                    isFromSSE: false
                )
                return
            }

            let pendingPrefix = takeBufferedStreamingDelta(for: threadId, matching: messageId)
            let combinedDelta = pendingPrefix + delta
            applyAgentTextDeltaNow(
                threadId: threadId,
                messageId: messageId,
                effectiveAgentId: nil,
                resolvedName: nil,
                delta: combinedDelta,
                isStreaming: isStreaming,
                isFromSSE: false
            )

        case .updateRunStatus(
            let messageId,
            let runId,
            let currentStep,
            let elapsedSeconds,
            let appendLog,
            let isCompleted
        ):
            pendingReplyStartedAtByThread.removeValue(forKey: threadId)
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
            if status != .running {
                finalizeStreamingMessages(forAgentId: agentId, in: threadId)
            }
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
                existingLogs.append(Self.boundedLogLine(logLine))
                Self.trimRunLogsInPlace(&existingLogs)
            }
            // Monotonic completion guard: once a run pill settles to completed, late or
            // out-of-order in-progress updates (such as a late steer ack) keep the pill
            // completed instead of reopening the spinner forever.
            let mergedIsCompleted = existingIsCompleted || isCompleted
            let mergedStep = (existingIsCompleted && !isCompleted) ? existingStep : currentStep
            let mergedElapsed = resolvedRunElapsed(
                runId: runId,
                reported: elapsedSeconds,
                existing: existingElapsed,
                startedAt: list[index].createdAt,
                isCompleted: mergedIsCompleted
            )
            list[index].content = .liveRunStatus(
                runId: runId,
                currentStep: mergedStep,
                elapsedSeconds: mergedElapsed,
                logs: existingLogs,
                isCompleted: mergedIsCompleted
            )
            if let normalizedId = AgentContact.normalizedAgentId(senderAgentId),
               AgentContact.normalizedAgentId(list[index].senderAgentId) == nil {
                list[index].senderAgentId = normalizedId
            }
            if AgentContact.isGenericDisplayName(list[index].senderName),
               let resolved = resolveAgentName(list[index].senderAgentId, explicitName: senderName, in: threadId) {
                list[index].senderName = resolved
            }
        } else {
            let logs = logLine.flatMap { $0.isEmpty ? nil : [Self.boundedLogLine($0)] } ?? []
            let startedAt = Date()
            list.append(
                ChatMessageItem.liveRunStatus(
                    id: messageId,
                    createdAt: startedAt,
                    senderAgentId: senderAgentId,
                    senderName: senderName ?? resolveAgentName(senderAgentId, in: threadId),
                    runId: runId,
                    currentStep: currentStep,
                    elapsedSeconds: resolvedRunElapsed(
                        runId: runId,
                        reported: elapsedSeconds,
                        existing: 0,
                        startedAt: startedAt,
                        isCompleted: isCompleted
                    ),
                    logs: logs,
                    isCompleted: isCompleted
                )
            )
        }
        let isInProgressRunUpdate = matchedIndex != nil && !isCompleted
        if isInProgressRunUpdate {
            suppressNextLeadDispatchCacheInvalidation = true
            messagesByThread[threadId] = list
            suppressNextLeadDispatchCacheInvalidation = false
        } else {
            messagesByThread[threadId] = list
        }
        if !isInProgressRunUpdate {
            bumpThreadRevision(for: threadId)
        }
        if isCompleted {
            finalizeStreamingMessages(in: threadId, completingRunId: runId)
        }
        touchThreadActivity(
            threadId,
            throttleInterval: isInProgressRunUpdate ? 1.5 : 0,
            suppressCacheInvalidation: isInProgressRunUpdate
        )
    }

    /// Keeps a run clock moving when progress events report `0` because they omitted timestamps.
    private func resolvedRunElapsed(
        runId: String,
        reported: Int,
        existing: Int,
        startedAt: Date? = nil,
        isCompleted: Bool,
        now: Date = Date()
    ) -> Int {
        rememberRunStart(runId: runId, candidate: startedAt ?? now, now: now)
        // A completed pill keeps the duration it already settled on. Recomputing against
        // `now` on a later REST refresh would keep growing the finished clock.
        if isCompleted {
            let settled = max(existing, reported)
            if settled > 0 { return settled }
        }
        let baseline = max(existing, reported)
        let clock = ExecutionDuration.seconds(
            reported: reported > 0 ? reported : nil,
            startedAt: runStartedAtByRunId[runId],
            createdAt: nil,
            finishedAt: isCompleted ? now : nil,
            now: now,
            isCompleted: isCompleted
        )
        // Mock fixtures keep a historical createdAt. A known duration must not jump to
        // that multi-day clock. Live events that report 0 still follow the recorded start.
        if baseline > 0, clock > baseline + 120 {
            return baseline
        }
        return max(baseline, clock)
    }

    private func rememberRunStart(runId: String, candidate: Date, now: Date = Date()) {
        // A start more than a week old is treated as missing, so fixture timestamps cannot
        // become the live clock. The first observation time is used instead.
        let trusted = candidate >= now.addingTimeInterval(-7 * 24 * 3600) ? candidate : now
        if let existing = runStartedAtByRunId[runId] {
            if trusted < existing {
                runStartedAtByRunId[runId] = trusted
            }
        } else {
            runStartedAtByRunId[runId] = trusted
        }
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

    /// Replaces a thread's timeline from REST while ensuring historical messages never show
    /// a stuck streaming cursor, carry deduplicated canonical IDs, and resolve real agent names.
    func applyRestMessages(_ rawMessages: [ChatMessageItem], for threadId: String) {
        cancelBufferedStreamingDelta(for: threadId)
        let previous = messagesByThread[threadId] ?? []
        var sanitized: [ChatMessageItem] = []
        var indexById: [UUID: Int] = [:]
        var hasActiveRun = false

        for item in rawMessages {
            var copy = Self.sanitizedMessageForStorage(item)
            if case .agentText(let markdown, true) = copy.content {
                copy.content = .agentText(markdown: markdown, isStreaming: false)
            } else if case .liveRunStatus(let runId, let step, let elapsed, let logs, let isCompleted) = copy.content {
                if !isCompleted { hasActiveRun = true }
                rememberRunStart(runId: runId, candidate: copy.createdAt)
                copy.content = .liveRunStatus(
                    runId: runId,
                    currentStep: step,
                    elapsedSeconds: resolvedRunElapsed(
                        runId: runId,
                        reported: elapsed,
                        existing: elapsed,
                        startedAt: copy.createdAt,
                        isCompleted: isCompleted
                    ),
                    logs: logs,
                    isCompleted: isCompleted
                )
            }
            copy = enrichMessageAuthor(copy, in: threadId)
            if let actions = copy.quickActions {
                quickActionsByMessageId[copy.id] = actions
            }

            if let existingIndex = indexById[copy.id] {
                sanitized[existingIndex] = copy
            } else {
                indexById[copy.id] = sanitized.count
                sanitized.append(copy)
            }
        }

        let restRunIds = Set(sanitized.compactMap { item -> String? in
            if case .liveRunStatus(let runId, _, _, _, _) = item.content { return runId }
            return nil
        })
        for item in previous {
            guard case .liveRunStatus(let runId, _, _, _, true) = item.content,
                  !restRunIds.contains(runId) else { continue }
            sanitized.append(item)
        }
        sanitized.sort { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        if threadId.hasPrefix(ChatThread.issueIDPrefix) {
            sanitized = IssueCommentThreads.groupedTimeline(sanitized)
        }

        Self.trimThreadMessagesInPlace(&sanitized, limit: Self.maxInMemoryMessagesPerThread)
        messagesByThread[threadId] = sanitized
        bumpThreadRevision(for: threadId)
        syncLatestThreadQuickActions(for: threadId)
        streamingMessageIdsByThread.removeValue(forKey: threadId)
        ephemeralStreamMessageIdsByThread.removeValue(forKey: threadId)
        optimisticUserMessageIdsByThread.removeValue(forKey: threadId)
        if !hasActiveRun {
            supersededStreamMessageIdsByThread.removeValue(forKey: threadId)
        }
        if let last = sanitized.last {
            if case .userPrompt = last.content {
                // Keep pending thinking indicator if the server hasn't produced a reply yet.
            } else {
                pendingReplyStartedAtByThread.removeValue(forKey: threadId)
            }
        } else {
            pendingReplyStartedAtByThread.removeValue(forKey: threadId)
        }
        syncActiveStreamingThreads(for: threadId)
        if threadId == selectedThreadId || readsProtectedWhileLoading.contains(threadId) {
            let latest = sanitized.last
            advanceReadWatermark(
                for: threadId,
                messageId: latest?.id.uuidString,
                messageAt: latest?.createdAt
            )
            zeroUnread(threadId)
            readsProtectedWhileLoading.remove(threadId)
        }
        if isDirectChatThread(threadId) {
            scanAndBindReferencedIssues(in: threadId)
        } else if isIssueThread(threadId) {
            syncDerivedProgressCards(forIssueThreadId: threadId)
        }
    }

    /// Clears `isStreaming = true` on agent text bubbles in `threadId` (optionally scoped to
    /// `matchingMessageIds`) and clears the thread's typing state.
    private func finalizeStreamingMessages(
        in threadId: String,
        completingRunId: String? = nil,
        matchingMessageIds: Set<UUID>? = nil
    ) {
        flushBufferedStreamingDelta(for: threadId)
        pendingReplyStartedAtByThread.removeValue(forKey: threadId)
        if var list = messagesByThread[threadId] {
            var changed = false
            for idx in list.indices {
                if case .agentText(let markdown, true) = list[idx].content {
                    if matchingMessageIds == nil || matchingMessageIds?.contains(list[idx].id) == true {
                        list[idx].content = .agentText(markdown: markdown, isStreaming: false)
                        changed = true
                    }
                } else if let completingRunId,
                          case .liveRunStatus(let runId, let step, let elapsed, let logs, false) = list[idx].content,
                          runId == completingRunId {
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

        if let matchingMessageIds {
            if var set = streamingMessageIdsByThread[threadId] {
                set.subtract(matchingMessageIds)
                if set.isEmpty {
                    streamingMessageIdsByThread.removeValue(forKey: threadId)
                } else {
                    streamingMessageIdsByThread[threadId] = set
                }
            }
        } else {
            streamingMessageIdsByThread.removeValue(forKey: threadId)
        }
        syncActiveStreamingThreads(for: threadId)
    }

    /// Finalizes streaming messages attributed to `agentId` (and optionally `threadId`) when
    /// the agent transitions to a non-running state such as `idle`, `waitingReview` (`blocked`),
    /// or `offline` (`error`).
    private func finalizeStreamingMessages(forAgentId agentId: String, in explicitThreadId: String?) {
        if let explicitThreadId {
            finalizeStreamingMessages(in: explicitThreadId)
        }

        let threadIds = Array(messagesByThread.keys)
        for tid in threadIds where tid != explicitThreadId {
            let thread = threads.first(where: { $0.id == tid })
            let isPrimaryAgentThread = (thread?.isGroup == false) && (thread?.primaryAgent?.id == agentId)
            guard var list = messagesByThread[tid] else { continue }
            var finalizedIds: Set<UUID> = []
            var changed = false
            for idx in list.indices {
                if case .agentText(let markdown, true) = list[idx].content {
                    let matchesSender = list[idx].senderAgentId == agentId
                        || (list[idx].senderAgentId == nil && isPrimaryAgentThread)
                    if matchesSender || isPrimaryAgentThread {
                        list[idx].content = .agentText(markdown: markdown, isStreaming: false)
                        finalizedIds.insert(list[idx].id)
                        changed = true
                    }
                }
            }
            if changed {
                messagesByThread[tid] = list
            }
            if isPrimaryAgentThread {
                streamingMessageIdsByThread.removeValue(forKey: tid)
                syncActiveStreamingThreads(for: tid)
            } else if !finalizedIds.isEmpty {
                if var set = streamingMessageIdsByThread[tid] {
                    set.subtract(finalizedIds)
                    if set.isEmpty {
                        streamingMessageIdsByThread.removeValue(forKey: tid)
                    } else {
                        streamingMessageIdsByThread[tid] = set
                    }
                }
                syncActiveStreamingThreads(for: tid)
            }
        }
    }

    private func finalizeAllStreamingMessages() {
        let allThreadIds = Set(messagesByThread.keys).union(streamingMessageIdsByThread.keys)
        for tid in allThreadIds {
            finalizeStreamingMessages(in: tid)
        }
    }

    private func appendMessage(_ message: ChatMessageItem, to threadId: String) {
        var list = messagesByThread[threadId] ?? []
        list.append(Self.sanitizedMessageForStorage(message))
        Self.trimThreadMessagesInPlace(&list, limit: Self.maxInMemoryMessagesPerThread)
        if threadId.hasPrefix(ChatThread.issueIDPrefix) {
            list = IssueCommentThreads.groupedTimeline(list)
        }
        messagesByThread[threadId] = list
        bumpThreadRevision(for: threadId)
    }

    // MARK: - Memory Convergence & Trimming

    /// Reclaims cached diffs, render caches, inactive thread message tails, and orphaned
    /// per-message metadata under iOS background transitions or system memory warnings.
    public func trimMemory(
        keepingActiveThreadId activeThreadId: String? = nil,
        aggressive: Bool = false
    ) {
        let keptThreadId = activeThreadId ?? selectedThreadId
        let inactiveLimit = aggressive
            ? Self.maxInactiveThreadMessagesAggressive
            : Self.maxInactiveThreadMessages

        // Review diffs are fetched on demand via `loadDiff`; drop all cached parsed diff ASTs.
        diffStateByIssue.removeAll(keepingCapacity: false)
        MessageRenderCache.shared.clearAll()

        var updatedMessages = messagesByThread
        var didTrimAnyThread = false
        for (threadId, var list) in messagesByThread {
            let limit: Int
            if threadId == keptThreadId {
                limit = Self.maxInMemoryMessagesPerThread
            } else if activeRunId(for: threadId) != nil || hasPendingReview(in: threadId) {
                limit = max(inactiveLimit, 60)
            } else {
                limit = inactiveLimit
            }
            if list.count > limit {
                Self.trimThreadMessagesInPlace(&list, limit: limit)
                updatedMessages[threadId] = list
                didTrimAnyThread = true
            }
        }
        if didTrimAnyThread {
            messagesByThread = updatedMessages
        }

        pruneOrphanedMessageMetadata()
    }

    private func pruneOrphanedMessageMetadata() {
        var liveMessageIds = Set<UUID>()
        for list in messagesByThread.values {
            for item in list {
                liveMessageIds.insert(item.id)
            }
        }
        let liveThreadIds = Set(threads.map(\.id)).union(messagesByThread.keys)

        quickActionsByMessageId = quickActionsByMessageId.filter { liveMessageIds.contains($0.key) }
        selectedOptionChoiceByMessageId = selectedOptionChoiceByMessageId.filter { liveMessageIds.contains($0.key) }
        ephemeralStreamMessageIdsByThread = ephemeralStreamMessageIdsByThread.compactMapValues { ids in
            let filtered = ids.filter { liveMessageIds.contains($0) }
            return filtered.isEmpty ? nil : filtered
        }
        supersededStreamMessageIdsByThread = supersededStreamMessageIdsByThread.filter { liveThreadIds.contains($0.key) }
        optimisticUserMessageIdsByThread = optimisticUserMessageIdsByThread.compactMapValues { ids in
            let filtered = ids.filter { liveMessageIds.contains($0) }
            return filtered.isEmpty ? nil : filtered
        }
        pendingReplyStartedAtByThread = pendingReplyStartedAtByThread.filter { liveThreadIds.contains($0.key) }
    }

    nonisolated static func boundedLogLine(_ line: String) -> String {
        guard line.count > maxRunLogLineLength else { return line }
        return String(line.prefix(maxRunLogLineLength)) + "…"
    }

    nonisolated static func trimRunLogsInPlace(_ logs: inout [String]) {
        if logs.count > maxRunLogLines {
            logs.removeFirst(logs.count - maxRunLogLines)
        }
    }

    nonisolated static func sanitizedMessageForStorage(_ message: ChatMessageItem) -> ChatMessageItem {
        guard case .liveRunStatus(let runId, let step, let elapsed, let logs, let isCompleted) = message.content else {
            return message
        }
        let needsTrim = logs.count > maxRunLogLines || logs.contains(where: { $0.count > maxRunLogLineLength })
        guard needsTrim else { return message }
        var bounded = logs.suffix(maxRunLogLines).map(boundedLogLine)
        trimRunLogsInPlace(&bounded)
        var copy = message
        copy.content = .liveRunStatus(
            runId: runId,
            currentStep: step,
            elapsedSeconds: elapsed,
            logs: bounded,
            isCompleted: isCompleted
        )
        return copy
    }

    nonisolated static func trimThreadMessagesInPlace(_ list: inout [ChatMessageItem], limit: Int) {
        guard limit > 0, list.count > limit else { return }
        let dropCount = list.count - limit
        let dropped = list[..<dropCount]
        var kept = Array(list[dropCount...])

        // Preserve any active run pill or unresolved review/blocker card that fell before the window.
        let preserved = dropped.filter { item in
            switch item.content {
            case .liveRunStatus(_, _, _, _, false):
                return true
            case .reviewGate(_, _, _, _, _, _, .pending):
                return true
            case .blockerQuestion(_, _, _, nil):
                return true
            default:
                return false
            }
        }
        if !preserved.isEmpty {
            kept.insert(contentsOf: preserved, at: 0)
        }
        list = kept
    }

    private func touchThreadActivity(
        _ threadId: String,
        throttleInterval: TimeInterval = 0,
        suppressCacheInvalidation: Bool = false
    ) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }) else { return }
        let now = Date()
        if throttleInterval > 0, now.timeIntervalSince(threads[index].lastActivityAt) < throttleInterval {
            return
        }
        if suppressCacheInvalidation {
            suppressNextLeadDispatchCacheInvalidation = true
            threads[index].lastActivityAt = now
            suppressNextLeadDispatchCacheInvalidation = false
        } else {
            threads[index].lastActivityAt = now
        }
    }

    // MARK: - Streaming Delta Coalescing

    private func shouldCoalesceStreamingDelta(threadId: String, messageId: UUID) -> Bool {
        guard streamingCoalesceInterval > .zero else { return false }
        if let existing = bufferedStreamingDeltas[threadId], existing.messageId == messageId {
            return true
        }
        if let lastFlush = lastStreamingFlushAt[threadId],
           lastFlush.duration(to: .now) < streamingCoalesceInterval {
            return true
        }
        return false
    }

    private func enqueueBufferedStreamingDelta(
        threadId: String,
        messageId: UUID,
        senderAgentId: String?,
        senderName: String?,
        delta: String,
        isFromSSE: Bool
    ) {
        if var existing = bufferedStreamingDeltas[threadId] {
            if existing.messageId == messageId {
                existing.delta.append(delta)
                if existing.senderAgentId == nil { existing.senderAgentId = senderAgentId }
                if existing.senderName == nil { existing.senderName = senderName }
                bufferedStreamingDeltas[threadId] = existing
                return
            } else {
                flushBufferedStreamingDelta(for: threadId)
            }
        }

        bufferedStreamingDeltas[threadId] = BufferedStreamingTextDelta(
            threadId: threadId,
            messageId: messageId,
            senderAgentId: senderAgentId,
            senderName: senderName,
            delta: delta,
            isFromSSE: isFromSSE
        )

        if streamingFlushTasks[threadId] == nil {
            let interval = streamingCoalesceInterval
            streamingFlushTasks[threadId] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                self.streamingFlushTasks.removeValue(forKey: threadId)
                self.flushBufferedStreamingDelta(for: threadId)
            }
        }
    }

    private func takeBufferedStreamingDelta(for threadId: String, matching messageId: UUID) -> String {
        guard let buffered = bufferedStreamingDeltas[threadId] else { return "" }
        if buffered.messageId == messageId {
            bufferedStreamingDeltas.removeValue(forKey: threadId)
            streamingFlushTasks[threadId]?.cancel()
            streamingFlushTasks.removeValue(forKey: threadId)
            return buffered.delta
        } else {
            flushBufferedStreamingDelta(for: threadId)
            return ""
        }
    }

    /// Flushes any coalesced streaming text delta for `threadId` immediately.
    public func flushBufferedStreamingDelta(for threadId: String) {
        streamingFlushTasks[threadId]?.cancel()
        streamingFlushTasks.removeValue(forKey: threadId)
        guard let buffered = bufferedStreamingDeltas.removeValue(forKey: threadId) else { return }
        if buffered.isFromSSE,
           supersededStreamMessageIdsByThread[threadId]?.contains(buffered.messageId) == true {
            return
        }
        applyAgentTextDeltaNow(
            threadId: buffered.threadId,
            messageId: buffered.messageId,
            effectiveAgentId: buffered.senderAgentId,
            resolvedName: buffered.senderName,
            delta: buffered.delta,
            isStreaming: true,
            isFromSSE: buffered.isFromSSE
        )
    }

    private func cancelBufferedStreamingDelta(for threadId: String) {
        streamingFlushTasks[threadId]?.cancel()
        streamingFlushTasks.removeValue(forKey: threadId)
        bufferedStreamingDeltas.removeValue(forKey: threadId)
        lastStreamingFlushAt.removeValue(forKey: threadId)
    }

    private func cancelAllBufferedStreamingDeltas() {
        for task in streamingFlushTasks.values {
            task.cancel()
        }
        streamingFlushTasks.removeAll()
        bufferedStreamingDeltas.removeAll()
        lastStreamingFlushAt.removeAll()
    }

    private func applyAgentTextDeltaNow(
        threadId: String,
        messageId: UUID,
        effectiveAgentId: String?,
        resolvedName: String?,
        delta: String,
        isStreaming: Bool,
        isFromSSE: Bool
    ) {
        var list = messagesByThread[threadId] ?? []
        var isPureStreamingContinuation = false
        if let index = list.firstIndex(where: { $0.id == messageId }),
           case .agentText(let existingMarkdown, let wasStreaming) = list[index].content {
            isPureStreamingContinuation = wasStreaming && isStreaming
            list[index].content = .agentText(
                markdown: existingMarkdown + delta,
                isStreaming: isStreaming
            )
            if let effectiveAgentId, AgentContact.normalizedAgentId(list[index].senderAgentId) == nil {
                list[index].senderAgentId = effectiveAgentId
            }
            if let resolvedName, AgentContact.isGenericDisplayName(list[index].senderName) {
                list[index].senderName = resolvedName
            }
        } else {
            if isFromSSE {
                quickActionsByThread[threadId] = []
            }
            list.append(
                ChatMessageItem.agentText(
                    id: messageId,
                    senderAgentId: effectiveAgentId,
                    senderName: resolvedName,
                    markdown: delta,
                    isStreaming: isStreaming
                )
            )
            if isFromSSE {
                incrementUnreadIfUnselected(threadId)
            }
        }

        if isPureStreamingContinuation {
            suppressNextLeadDispatchCacheInvalidation = true
            suppressTimelineSnapshotPublish = true
            messagesByThread[threadId] = list
            if let tail = list.last {
                publishStreamingTail(tail, threadId: threadId)
            }
            suppressTimelineSnapshotPublish = false
            suppressNextLeadDispatchCacheInvalidation = false
        } else {
            messagesByThread[threadId] = list
            bumpThreadRevision(for: threadId)
        }

        if isStreaming {
            lastStreamingFlushAt[threadId] = .now
        } else {
            lastStreamingFlushAt.removeValue(forKey: threadId)
        }

        if isFromSSE {
            trackEphemeralStreamMessageId(messageId, in: threadId)
        }
        if !delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !isStreaming {
            pendingReplyStartedAtByThread.removeValue(forKey: threadId)
        }
        if isFromSSE {
            updateSSEStreamingFlag(threadId: threadId, messageId: messageId, isStreaming: isStreaming)
        }
        touchThreadActivity(
            threadId,
            throttleInterval: isPureStreamingContinuation ? 1.5 : 0,
            suppressCacheInvalidation: isPureStreamingContinuation
        )
        if isFromSSE && !isStreaming && isDirectChatThread(threadId) {
            scanAndBindReferencedIssues(in: threadId)
        }
    }

    private func incrementUnreadIfUnselected(_ threadId: String) {
        if threadId == selectedThreadId {
            let latest = messagesByThread[threadId]?.last
            advanceReadWatermark(
                for: threadId,
                messageId: latest?.id.uuidString,
                messageAt: latest?.createdAt
            )
            zeroUnread(threadId)
            return
        }
        guard let index = threads.firstIndex(where: { $0.id == threadId }) else {
            return
        }
        threads[index].unreadCount += 1
    }

    func lookupAgent(byId agentId: String) -> AgentContact? {
        if let agent = resolveAgent?(agentId) {
            return agent
        }
        for thread in threads {
            if let participant = thread.participants.first(where: { $0.id == agentId }) {
                return participant
            }
        }
        return nil
    }

    private func resolveAgentName(
        _ agentId: String?,
        explicitName: String? = nil,
        in threadId: String
    ) -> String? {
        let thread = threads.first(where: { $0.id == threadId })
        return AgentContact.resolveDisplayName(
            senderAgentId: agentId,
            explicitSenderName: explicitName,
            in: thread,
            lookup: { self.lookupAgent(byId: $0) }
        )
    }

    private func enrichMessageAuthor(_ message: ChatMessageItem, in threadId: String) -> ChatMessageItem {
        switch message.content {
        case .userPrompt, .wakeupDivider:
            return message
        case .agentText:
            var copy = message
            let normalizedId = AgentContact.normalizedAgentId(copy.senderAgentId)
            let thread = threads.first(where: { $0.id == threadId })
            if normalizedId == nil,
               AgentContact.isGenericDisplayName(copy.senderName),
               let thread, !thread.isGroup,
               let primaryId = thread.primaryAgent?.id {
                copy.senderAgentId = primaryId
            } else {
                copy.senderAgentId = normalizedId
            }
            let resolvedName = resolveAgentName(
                copy.senderAgentId,
                explicitName: copy.senderName,
                in: threadId
            )
            copy.senderName = resolvedName
            return copy
        case .liveRunStatus, .reviewGate, .blockerQuestion:
            var copy = message
            let normalizedId = AgentContact.normalizedAgentId(copy.senderAgentId)
            copy.senderAgentId = normalizedId
            if AgentContact.isGenericDisplayName(copy.senderName) {
                copy.senderName = resolveAgentName(normalizedId, explicitName: copy.senderName, in: threadId)
            }
            return copy
        }
    }

    private func trackEphemeralStreamMessageId(_ messageId: UUID, in threadId: String) {
        var ids = ephemeralStreamMessageIdsByThread[threadId] ?? []
        if !ids.contains(messageId) {
            ids.append(messageId)
            ephemeralStreamMessageIdsByThread[threadId] = ids
        }
    }

    /// Retires non-streaming ephemeral stream IDs when a new user turn begins, while keeping any
    /// still-streaming IDs active (for example when steering a running agent mid-turn).
    private func pruneCompletedEphemeralStreamIds(in threadId: String) {
        guard let tracked = ephemeralStreamMessageIdsByThread[threadId], !tracked.isEmpty else { return }
        let list = messagesByThread[threadId] ?? []
        let stillStreaming = tracked.filter { id in
            guard let item = list.first(where: { $0.id == id }),
                  case .agentText(_, true) = item.content else {
                return false
            }
            return true
        }
        if stillStreaming.isEmpty {
            ephemeralStreamMessageIdsByThread.removeValue(forKey: threadId)
        } else {
            ephemeralStreamMessageIdsByThread[threadId] = stillStreaming
        }
    }

    /// Reconciles a canonical final `.agentText` server message (`comment:created`, `chat:done`,
    /// or `chat:message`) against any ephemeral `task:message` streaming placeholders in `threadId`.
    /// Returns `true` when at least one ephemeral streaming bubble was replaced.
    private func upsertCanonicalAgentMessage(_ message: ChatMessageItem, in threadId: String) -> Bool {
        var list = messagesByThread[threadId] ?? []
        let trackedEphemeralIds = ephemeralStreamMessageIdsByThread.removeValue(forKey: threadId) ?? []
        let reusedEphemeralId = trackedEphemeralIds.contains(message.id)
        var idsToReplace = Set(trackedEphemeralIds)

        for item in list where item.id != message.id {
            if case .agentText(_, true) = item.content {
                idsToReplace.insert(item.id)
            }
        }
        idsToReplace.remove(message.id)

        if !idsToReplace.isEmpty {
            supersededStreamMessageIdsByThread[threadId, default: []].formUnion(idsToReplace)
        }
        if let activeRun = activeRunId(for: threadId) {
            let runStreamId = MulticaIdentifierNormalizer.uuid(from: "task-text-\(activeRun)")
            if runStreamId != message.id {
                supersededStreamMessageIdsByThread[threadId, default: []].insert(runStreamId)
            }
        }

        let firstReplacedIndex = list.firstIndex(where: { idsToReplace.contains($0.id) })
        if !idsToReplace.isEmpty {
            list.removeAll { idsToReplace.contains($0.id) }
        }

        if let existingIndex = list.firstIndex(where: { $0.id == message.id }) {
            list[existingIndex] = message
        } else if let insertIndex = firstReplacedIndex {
            list.insert(message, at: min(insertIndex, list.count))
        } else {
            list.append(message)
        }

        if reusedEphemeralId {
            trackEphemeralStreamMessageId(message.id, in: threadId)
        }

        messagesByThread[threadId] = list
        regroupIssueTimelineIfNeeded(threadId)
        touchThreadActivity(threadId)
        return firstReplacedIndex != nil
    }

    private func regroupIssueTimelineIfNeeded(_ threadId: String) {
        guard threadId.hasPrefix(ChatThread.issueIDPrefix),
              var list = messagesByThread[threadId] else { return }
        list = IssueCommentThreads.groupedTimeline(list)
        messagesByThread[threadId] = list
    }

    /// Reconciles a canonical server `.userPrompt` echo against an optimistic local user prompt
    /// appended by `sendPrompt` / `steerRunningAgent` so the user's message is never shown twice.
    private func upsertCanonicalUserMessage(
        _ message: ChatMessageItem,
        incomingText: String,
        in threadId: String
    ) -> Bool {
        var list = messagesByThread[threadId] ?? []
        if let existingIndex = list.firstIndex(where: { $0.id == message.id }) {
            list[existingIndex] = message
            messagesByThread[threadId] = list
            touchThreadActivity(threadId)
            return true
        }

        let normalizedIncoming = incomingText.trimmingCharacters(in: .whitespacesAndNewlines)
        if var optimisticIds = optimisticUserMessageIdsByThread[threadId], !optimisticIds.isEmpty,
           let matchIndex = list.firstIndex(where: { item in
               guard optimisticIds.contains(item.id),
                     case .userPrompt(let existingText, _) = item.content else {
                   return false
               }
               return existingText.trimmingCharacters(in: .whitespacesAndNewlines) == normalizedIncoming
           }) {
            let removedId = list[matchIndex].id
            optimisticIds.remove(removedId)
            if optimisticIds.isEmpty {
                optimisticUserMessageIdsByThread.removeValue(forKey: threadId)
            } else {
                optimisticUserMessageIdsByThread[threadId] = optimisticIds
            }
            var canonical = message
            if canonical.sourceCommentId == nil {
                canonical.sourceCommentId = list[matchIndex].sourceCommentId
            }
            if canonical.parentCommentId == nil {
                canonical.parentCommentId = list[matchIndex].parentCommentId
            }
            list[matchIndex] = canonical
            messagesByThread[threadId] = list
            touchThreadActivity(threadId)
            return true
        }

        list.append(message)
        messagesByThread[threadId] = list
        touchThreadActivity(threadId)
        return false
    }

    private func resolveQuickActionsTargetMessageId(
        in threadId: String,
        explicitMessageId: UUID?,
        taskId: String?
    ) -> UUID? {
        if let explicitMessageId {
            return explicitMessageId
        }
        let list = messagesByThread[threadId] ?? []
        if let taskId, !taskId.isEmpty,
           let matched = list.last(where: { item in
               guard case .agentText = item.content else { return false }
               return item.taskId == taskId
           }) {
            return matched.id
        }
        // Fallback for older servers omitting `message_id` and `task_id`: bind ONLY when the
        // latest conversational message in the thread is a completed non-empty Agent reply.
        for item in list.reversed() {
            switch item.content {
            case .userPrompt, .wakeupDivider:
                return nil
            case .agentText(let markdown, false):
                if !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return item.id
                }
            case .agentText(_, true):
                return nil
            case .liveRunStatus, .reviewGate, .blockerQuestion:
                continue
            }
        }
        return nil
    }

    private func isLatestConversationalMessage(_ messageId: UUID, in threadId: String) -> Bool {
        let list = messagesByThread[threadId] ?? []
        guard let idx = list.firstIndex(where: { $0.id == messageId }) else { return false }
        let hasLater = list[(idx + 1)...].contains { item in
            switch item.content {
            case .userPrompt, .wakeupDivider:
                return true
            case .agentText(let markdown, _):
                return !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .liveRunStatus, .reviewGate, .blockerQuestion:
                return false
            }
        }
        return !hasLater
    }

    private func syncLatestThreadQuickActions(for threadId: String) {
        let list = messagesByThread[threadId] ?? []
        for item in list.reversed() {
            switch item.content {
            case .userPrompt, .wakeupDivider:
                quickActionsByThread[threadId] = []
                return
            case .agentText(let markdown, let isStreaming):
                guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                if isStreaming {
                    quickActionsByThread[threadId] = []
                } else {
                    quickActionsByThread[threadId] = quickActionsByMessageId[item.id] ?? item.quickActions ?? []
                }
                return
            case .liveRunStatus, .reviewGate, .blockerQuestion:
                continue
            }
        }
        quickActionsByThread[threadId] = []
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
