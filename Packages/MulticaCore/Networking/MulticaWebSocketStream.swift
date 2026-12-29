import Foundation

// MARK: - Injectable WebSocket Transport Abstractions

public enum WebSocketMessage: Sendable, Equatable {
    case text(String)
    case data(Data)
}

public protocol WebSocketConnecting: Sendable {
    func send(_ message: WebSocketMessage) async throws
    func receive() async throws -> WebSocketMessage
    func sendPing() async throws
    func close(code: URLSessionWebSocketTask.CloseCode, reason: String?) async
}

public protocol WebSocketTransporting: Sendable {
    func connect(to request: URLRequest) async throws -> any WebSocketConnecting
}

public final class URLSessionWebSocketConnection: WebSocketConnecting, Sendable {
    private let task: URLSessionWebSocketTask

    public init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    public func send(_ message: WebSocketMessage) async throws {
        switch message {
        case .text(let string):
            try await task.send(.string(string))
        case .data(let data):
            try await task.send(.data(data))
        }
    }

    public func receive() async throws -> WebSocketMessage {
        let incoming = try await task.receive()
        switch incoming {
        case .string(let string):
            return .text(string)
        case .data(let data):
            return .data(data)
        @unknown default:
            return .text("")
        }
    }

    public func sendPing() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            task.sendPing { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    public func close(code: URLSessionWebSocketTask.CloseCode, reason: String?) async {
        task.cancel(with: code, reason: reason.map { Data($0.utf8) })
    }
}

public final class URLSessionWebSocketTransport: WebSocketTransporting, Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func connect(to request: URLRequest) async throws -> any WebSocketConnecting {
        let task = session.webSocketTask(with: request)
        task.resume()
        return URLSessionWebSocketConnection(task: task)
    }
}

// MARK: - Real Multica WebSocket Event Decoder

public enum MulticaWebSocketEventDecoder: Sendable {
    public enum HandshakeFrame: Sendable, Equatable {
        case authAck
        case error(String)
        case other
    }

    public static func decodeHandshake(from text: String) -> HandshakeFrame {
        let data = Data(text.utf8)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .other
        }
        if let type = json["type"] as? String, type == "auth_ack" {
            return .authAck
        }
        if let err = json["error"] as? String, !err.isEmpty {
            return .error(err)
        }
        return .other
    }

    public struct TaskStreamContext: Sendable, Equatable {
        public let threadId: String
        public let agentId: String?

        public init(threadId: String, agentId: String? = nil) {
            self.threadId = threadId
            self.agentId = agentId
        }
    }

    /// Extracts `(taskId, TaskStreamContext)` from lifecycle or chat frames so subsequent
    /// `task:message` frames (which carry `task_id` without `chat_session_id`/`issue_id`)
    /// can be routed to the exact thread.
    public static func extractTaskContext(from text: String) -> (taskId: String, context: TaskStreamContext)? {
        let rawData = Data(text.utf8)
        guard let envelope = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
              let payload = envelope["payload"] as? [String: Any] else {
            return nil
        }
        let taskDict = payload["task"] as? [String: Any]
        guard let taskId = stringValue(payload["task_id"] ?? taskDict?["id"]),
              let threadId = resolveThreadId(from: payload) ?? taskDict.flatMap(resolveThreadId(from:)) else {
            return nil
        }
        let actorId = envelope["actor_id"] as? String
        let actorType = (envelope["actor_type"] as? String)?.lowercased()
        let agentId = agentIdValue(payload["agent_id"] ?? taskDict?["agent_id"])
            ?? (actorType == "agent" ? agentIdValue(actorId) : nil)
        return (taskId, TaskStreamContext(threadId: threadId, agentId: agentId))
    }

    /// Decodes a real Multica WebSocket envelope `{"type":"domain:action","payload":{...}}`
    /// into one or more `MulticaSSEEvent` items for store consumption.
    public static func decodeEvents(
        from text: String,
        taskContext: [String: TaskStreamContext] = [:],
        baseURL: URL? = nil
    ) -> [MulticaSSEEvent] {
        let rawData = Data(text.utf8)
        guard let envelope = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] else {
            return [.unknown(event: "invalid_json", data: text, id: nil)]
        }

        if let errorText = envelope["error"] as? String {
            return [.disconnected(reason: errorText)]
        }

        guard let eventType = envelope["type"] as? String, !eventType.isEmpty else {
            return [.unknown(event: "missing_type", data: text, id: nil)]
        }

        let payload = (envelope["payload"] as? [String: Any]) ?? [:]
        let actorId = envelope["actor_id"] as? String
        let actorType = envelope["actor_type"] as? String

        switch eventType {
        case "pong", "ping", "auth_ack", "subscribe_ack", "unsubscribe_ack":
            return [.heartbeat]

        case "task:usage", "activity:created", "subscriber:added", "subscriber:removed":
            return []

        case "task:message":
            return decodeTaskMessage(
                payload: payload,
                actorId: actorId,
                actorType: actorType,
                taskContext: taskContext
            )

        case "task:queued", "task:coalesced", "task:dispatch", "task:running",
             "task:waiting_local_directory", "task:progress",
             "task:completed", "task:failed", "task:cancelled":
            return decodeTaskLifecycle(
                eventType: eventType,
                payload: payload,
                actorId: actorId,
                actorType: actorType,
                taskContext: taskContext
            )

        case "chat:message":
            return decodeChatMessage(
                payload: payload,
                actorId: actorId,
                actorType: actorType,
                taskContext: taskContext
            )

        case "chat:done", "chat:cancel_finalized":
            guard let sessionId = stringValue(payload["session_id"] ?? payload["chat_session_id"]) else {
                return [.syncRefreshRequested(reason: eventType)]
            }
            let threadId = ChatThread.directChatThreadId(sessionId: sessionId)
            let taskId = stringValue(payload["task_id"])
            let messageKind = ChatMessageKind.parse(stringValue(payload["message_kind"]))
            let wakeupId = stringValue(payload["wakeup_id"])
            let resolvedAgentId = agentIdValue(payload["agent_id"])
                ?? taskId.flatMap { taskContext[$0]?.agentId }
                ?? (actorType?.lowercased() == "agent" ? agentIdValue(actorId) : nil)
            let hasQuickActionsField = payload["quick_actions"] != nil || payload["actions"] != nil
            let parsedQuickActions = parseQuickActions(from: payload)
            var events: [MulticaSSEEvent] = []
            let rawMessageId = stringValue(payload["message_id"] ?? payload["id"])
            let resolvedMessageUUID = rawMessageId.map(MulticaIdentifierNormalizer.uuid(from:))
            if let finalContent = stringValue(payload["content"]) {
                let msgIdRaw = rawMessageId
                    ?? taskId.map { "task-text-\($0)" }
                    ?? UUID().uuidString
                let msgUUID = MulticaIdentifierNormalizer.uuid(from: msgIdRaw)
                let createdAt = stringValue(payload["created_at"]).flatMap(MulticaJSONCoding.parseISO8601) ?? Date()
                let assistantMessage = ChatMessageItem.agentText(
                    id: msgUUID,
                    createdAt: createdAt,
                    senderAgentId: resolvedAgentId,
                    senderName: nonGenericAgentName(stringValue(payload["sender_name"] ?? payload["agent_name"])),
                    markdown: finalContent,
                    isStreaming: false,
                    messageKind: messageKind,
                    taskId: taskId,
                    wakeupId: wakeupId,
                    quickActions: hasQuickActionsField ? parsedQuickActions : nil
                )
                events.append(.messageUpserted(threadId: threadId, message: assistantMessage))
            }
            if hasQuickActionsField {
                events.append(
                    .quickActionsUpdated(
                        threadId: threadId,
                        messageId: resolvedMessageUUID,
                        taskId: taskId,
                        actions: parsedQuickActions,
                        failed: false
                    )
                )
            }
            events.append(.chatTurnFinished(threadId: threadId, taskId: taskId))
            if let agentId = resolvedAgentId {
                events.append(.agentStatusUpdated(agentId: agentId, status: .idle, threadId: threadId))
            }
            return events

        case "chat:quick_actions":
            return decodeChatQuickActions(payload: payload)

        case "chat:wakeup_changed":
            return decodeChatWakeupChanged(payload: payload)

        case "chat:session_created", "chat:session_updated", "chat:session_deleted",
             "chat:session_read", "chat:reply_notification":
            return [.syncRefreshRequested(reason: eventType)]

        case "issue:updated":
            return decodeIssueUpdated(payload: payload, actorId: actorId, actorType: actorType)

        case "issue:created", "issue:deleted":
            return [.syncRefreshRequested(reason: eventType)]

        case "comment:created":
            return decodeCommentCreated(payload: payload, actorId: actorId, actorType: actorType)

        case "comment:updated", "comment:deleted", "comment:resolved", "comment:unresolved":
            return [.syncRefreshRequested(reason: eventType)]

        case "agent:status":
            let agentDict = (payload["agent"] as? [String: Any]) ?? payload
            if let agentId = stringValue(agentDict["agent_id"] ?? agentDict["id"] ?? payload["agent_id"] ?? payload["id"]),
               let statusRaw = stringValue(agentDict["status"] ?? payload["status"]) {
                let resolvedThreadId = resolveThreadId(from: payload) ?? resolveThreadId(from: agentDict)
                return [
                    .agentStatusUpdated(
                        agentId: agentId,
                        status: WireStatusParser.agentStatus(from: statusRaw),
                        threadId: resolvedThreadId
                    )
                ]
            }
            return [.syncRefreshRequested(reason: eventType)]

        case "agent:created", "agent:archived", "agent:restored":
            if let agentObj = payload["agent"] ?? (payload["id"] != nil ? payload : nil),
               let agentData = try? JSONSerialization.data(withJSONObject: agentObj),
               let dto = try? MulticaJSONCoding.makeDecoder().decode(WireAgentDTO.self, from: agentData) {
                return [.agentUpserted(dto.toDomain(baseURL: baseURL))]
            }
            return [.syncRefreshRequested(reason: eventType)]

        case "daemon:heartbeat":
            if let runtimeId = stringValue(payload["runtime_id"] ?? payload["id"]) {
                let statusRaw = stringValue(payload["status"]) ?? "online"
                let activeCount = intValue(payload["active_run_count"] ?? payload["running_task_count"])
                let maxConcurrency = intValue(payload["max_concurrent_tasks"] ?? payload["max_concurrency"])
                return [
                    .runtimeStatusUpdated(
                        runtimeId: runtimeId,
                        status: WireStatusParser.runtimeStatus(from: statusRaw),
                        activeRunCount: activeCount,
                        maxConcurrency: maxConcurrency
                    )
                ]
            }
            return [.heartbeat]

        case "daemon:register":
            return [.syncRefreshRequested(reason: eventType)]

        case "pull_request:linked", "pull_request:updated", "pull_request:unlinked":
            return decodePullRequestEvent(eventType: eventType, payload: payload)

        case "app_request:changed":
            return decodeAppRequestChanged(payload: payload, actorId: actorId)

        default:
            return [.unknown(event: eventType, data: text, id: nil)]
        }
    }

    // MARK: - Event-Specific Decoders

    private static func decodeTaskMessage(
        payload: [String: Any],
        actorId: String?,
        actorType: String?,
        taskContext: [String: TaskStreamContext] = [:]
    ) -> [MulticaSSEEvent] {
        let taskId = stringValue(payload["task_id"]) ?? "task-unknown"
        let mappedContext = taskContext[taskId]
        guard let threadId = resolveThreadId(from: payload) ?? mappedContext?.threadId else {
            return []
        }
        let messageType = (stringValue(payload["type"]) ?? "text").lowercased()
        let content = stringValue(payload["content"]) ?? ""
        let tool = stringValue(payload["tool"])
        let senderAgentId = agentIdValue(payload["agent_id"])
            ?? mappedContext?.agentId
            ?? (actorType?.lowercased() == "agent" ? agentIdValue(actorId) : nil)

        switch messageType {
        case "text":
            guard !content.isEmpty else { return [] }
            let messageId = MulticaIdentifierNormalizer.uuid(from: "task-text-\(taskId)")
            return [
                .agentTextDelta(
                    threadId: threadId,
                    messageId: messageId,
                    senderAgentId: senderAgentId,
                    senderName: nil,
                    delta: content,
                    isStreaming: true
                )
            ]

        case "thinking":
            let snippet = truncatedLog(content, prefix: "[thinking]")
            return [
                .runStatusUpdated(
                    threadId: threadId,
                    messageId: MulticaIdentifierNormalizer.uuid(from: "task-run-\(taskId)"),
                    senderAgentId: senderAgentId,
                    senderName: nil,
                    runId: taskId,
                    currentStep: "思考中…",
                    elapsedSeconds: Self.elapsedSeconds(from: payload, isCompleted: false),
                    logLine: snippet,
                    isCompleted: false
                )
            ]

        case "tool_use":
            let toolLabel = tool ?? "tool"
            let inputSummary = compactJSONString(payload["input"])
            let logLine = inputSummary.isEmpty ? "[tool] \(toolLabel)" : "[tool] \(toolLabel): \(inputSummary)"
            return [
                .runStatusUpdated(
                    threadId: threadId,
                    messageId: MulticaIdentifierNormalizer.uuid(from: "task-run-\(taskId)"),
                    senderAgentId: senderAgentId,
                    senderName: nil,
                    runId: taskId,
                    currentStep: "调用工具: \(toolLabel)",
                    elapsedSeconds: Self.elapsedSeconds(from: payload, isCompleted: false),
                    logLine: logLine,
                    isCompleted: false
                )
            ]

        case "tool_result":
            let toolLabel = tool ?? "tool"
            let outputText = stringValue(payload["output"]) ?? content
            let logLine = truncatedLog(outputText.isEmpty ? "done" : outputText, prefix: "[result \(toolLabel)]")
            return [
                .runStatusUpdated(
                    threadId: threadId,
                    messageId: MulticaIdentifierNormalizer.uuid(from: "task-run-\(taskId)"),
                    senderAgentId: senderAgentId,
                    senderName: nil,
                    runId: taskId,
                    currentStep: "完成工具: \(toolLabel)",
                    elapsedSeconds: Self.elapsedSeconds(from: payload, isCompleted: false),
                    logLine: logLine,
                    isCompleted: false
                )
            ]

        case "error":
            let errorText = content.isEmpty ? "执行出错" : content
            return [
                .runStatusUpdated(
                    threadId: threadId,
                    messageId: MulticaIdentifierNormalizer.uuid(from: "task-run-\(taskId)"),
                    senderAgentId: senderAgentId,
                    senderName: nil,
                    runId: taskId,
                    currentStep: "执行出错",
                    elapsedSeconds: Self.elapsedSeconds(from: payload, isCompleted: false),
                    logLine: "[error] \(errorText)",
                    isCompleted: false
                )
            ]

        default:
            return []
        }
    }

    private static func decodeTaskLifecycle(
        eventType: String,
        payload: [String: Any],
        actorId: String?,
        actorType: String?,
        taskContext: [String: TaskStreamContext] = [:]
    ) -> [MulticaSSEEvent] {
        let taskId = stringValue(payload["task_id"] ?? payload["id"]) ?? "task-unknown"
        let mappedContext = taskContext[taskId]
        let agentId = agentIdValue(payload["agent_id"])
            ?? mappedContext?.agentId
            ?? (actorType?.lowercased() == "agent" ? agentIdValue(actorId) : nil)
        let threadId = resolveThreadId(from: payload) ?? mappedContext?.threadId
        var events: [MulticaSSEEvent] = []

        let step: String
        let logLine: String?
        let isCompleted: Bool
        let nextAgentStatus: AgentStatus?

        switch eventType {
        case "task:queued", "task:coalesced":
            step = "已加入执行队列"
            logLine = "[queue] Task \(taskId) queued"
            isCompleted = false
            nextAgentStatus = .running
        case "task:dispatch":
            step = "正在派发到 Runtime"
            logLine = "[dispatch] Task \(taskId) dispatched"
            isCompleted = false
            nextAgentStatus = .running
        case "task:running":
            step = "Agent 执行中"
            logLine = "[run] Task \(taskId) started"
            isCompleted = false
            nextAgentStatus = .running
        case "task:waiting_local_directory":
            let reason = stringValue(payload["wait_reason"]) ?? "等待本机工作目录就绪"
            step = "等待本机目录: \(reason)"
            logLine = "[wait] \(reason)"
            isCompleted = false
            nextAgentStatus = .waitingReview
        case "task:progress":
            step = stringValue(payload["step"] ?? payload["message"] ?? payload["status"]) ?? "执行中"
            logLine = stringValue(payload["log"] ?? payload["message"])
            isCompleted = false
            nextAgentStatus = .running
        case "task:completed":
            step = "执行完成"
            logLine = "[ok] Task \(taskId) completed"
            isCompleted = true
            nextAgentStatus = .idle
        case "task:failed":
            // Server strips raw error details from WS `task:failed` broadcasts (`internalOnlyPayloadKeys`).
            step = "执行失败（详情请查看任务记录）"
            logLine = "[error] Task \(taskId) failed"
            isCompleted = true
            nextAgentStatus = .idle
        case "task:cancelled":
            step = "任务已取消"
            logLine = "[cancelled] Task \(taskId) cancelled"
            isCompleted = true
            nextAgentStatus = .idle
        default:
            step = eventType
            logLine = nil
            isCompleted = false
            nextAgentStatus = nil
        }

        if let threadId {
            events.append(
                .runStatusUpdated(
                    threadId: threadId,
                    messageId: MulticaIdentifierNormalizer.uuid(from: "task-run-\(taskId)"),
                    senderAgentId: agentId,
                    senderName: nil,
                    runId: taskId,
                    currentStep: step,
                    elapsedSeconds: Self.elapsedSeconds(from: payload, isCompleted: isCompleted),
                    logLine: logLine,
                    isCompleted: isCompleted
                )
            )
            if isCompleted {
                events.append(.chatTurnFinished(threadId: threadId, taskId: taskId))
            }
        }

        if let agentId, let nextAgentStatus {
            events.append(.agentStatusUpdated(agentId: agentId, status: nextAgentStatus, threadId: threadId))
        }

        if let runtimeId = stringValue(payload["runtime_id"]) {
            events.append(.syncRefreshRequested(reason: "\(eventType):\(runtimeId)"))
        }

        return events
    }

    private static func decodeChatMessage(
        payload: [String: Any],
        actorId: String?,
        actorType: String?,
        taskContext: [String: TaskStreamContext] = [:]
    ) -> [MulticaSSEEvent] {
        let messageDict = (payload["message"] as? [String: Any]) ?? payload
        guard let sessionId = stringValue(payload["session_id"] ?? payload["chat_session_id"] ?? messageDict["session_id"] ?? messageDict["chat_session_id"]) else {
            return []
        }
        let threadId = ChatThread.directChatThreadId(sessionId: sessionId)
        let rawId = stringValue(messageDict["id"] ?? messageDict["message_id"] ?? payload["message_id"]) ?? UUID().uuidString
        let role = (stringValue(messageDict["role"]) ?? "assistant").lowercased()
        let content = stringValue(messageDict["content"]) ?? ""
        let createdAt = stringValue(messageDict["created_at"]).flatMap(MulticaJSONCoding.parseISO8601) ?? Date()
        let taskId = stringValue(payload["task_id"] ?? messageDict["task_id"])
        let messageKind = ChatMessageKind.parse(stringValue(messageDict["message_kind"] ?? payload["message_kind"]))
        let wakeupId = stringValue(messageDict["wakeup_id"] ?? payload["wakeup_id"])
        let hasQuickActions = messageDict["quick_actions"] != nil || payload["quick_actions"] != nil
        let quickActions = hasQuickActions ? parseQuickActions(from: messageDict["quick_actions"] != nil ? messageDict : payload) : nil
        let senderAgentId = agentIdValue(messageDict["agent_id"] ?? payload["agent_id"])
            ?? taskId.flatMap { taskContext[$0]?.agentId }
            ?? (actorType?.lowercased() == "agent" ? agentIdValue(actorId) : nil)
        let senderName = nonGenericAgentName(stringValue(messageDict["sender_name"] ?? payload["sender_name"]))

        let item: ChatMessageItem
        if messageKind == .wakeup {
            item = ChatMessageItem.wakeupDivider(
                id: MulticaIdentifierNormalizer.uuid(from: rawId),
                createdAt: createdAt,
                wakeupId: wakeupId,
                title: nil,
                taskId: taskId
            )
        } else if role == "user" || role == "member" {
            item = ChatMessageItem.userPrompt(
                id: MulticaIdentifierNormalizer.uuid(from: rawId),
                createdAt: createdAt,
                text: content,
                messageKind: messageKind,
                taskId: taskId,
                wakeupId: wakeupId
            )
        } else {
            item = ChatMessageItem.agentText(
                id: MulticaIdentifierNormalizer.uuid(from: rawId),
                createdAt: createdAt,
                senderAgentId: senderAgentId,
                senderName: senderName,
                markdown: content,
                isStreaming: false,
                messageKind: messageKind,
                taskId: taskId,
                wakeupId: wakeupId,
                quickActions: quickActions
            )
        }
        return [.messageUpserted(threadId: threadId, message: item)]
    }

    private static func parseQuickActions(from dict: [String: Any]) -> [ChatQuickAction] {
        let rawActions = (dict["quick_actions"] as? [[String: Any]])
            ?? (dict["actions"] as? [[String: Any]])
            ?? []
        return rawActions.compactMap { entry in
            guard let label = stringValue(entry["label"]), !label.isEmpty else {
                return nil
            }
            let rawPrompt = stringValue(entry["prompt"]) ?? ""
            let prompt = rawPrompt.isEmpty ? label : rawPrompt
            let primary = (entry["primary"] as? Bool) ?? false
            return ChatQuickAction(label: label, prompt: prompt, primary: primary)
        }
    }

    private static func decodeChatQuickActions(payload: [String: Any]) -> [MulticaSSEEvent] {
        guard let sessionId = stringValue(payload["session_id"] ?? payload["chat_session_id"]) else {
            return []
        }
        let messageId = stringValue(payload["message_id"]).map(MulticaIdentifierNormalizer.uuid(from:))
        let taskId = stringValue(payload["task_id"])
        let failed = (payload["failed"] as? Bool) ?? false
        let actions = parseQuickActions(from: payload)
        return [
            .quickActionsUpdated(
                threadId: ChatThread.directChatThreadId(sessionId: sessionId),
                messageId: messageId,
                taskId: taskId,
                actions: actions,
                failed: failed
            )
        ]
    }

    private static func decodeChatWakeupChanged(payload: [String: Any]) -> [MulticaSSEEvent] {
        guard let sessionId = stringValue(payload["chat_session_id"] ?? payload["session_id"]),
              let wakeupId = stringValue(payload["wakeup_id"]) else {
            return [.syncRefreshRequested(reason: "chat:wakeup_changed")]
        }
        let status = ChatWakeupStatus.parse(stringValue(payload["status"]))
        let taskId = stringValue(payload["task_id"])
        return [
            .chatWakeupChanged(
                threadId: ChatThread.directChatThreadId(sessionId: sessionId),
                wakeupId: wakeupId,
                status: status,
                taskId: taskId
            )
        ]
    }

    private static func decodeIssueUpdated(
        payload: [String: Any],
        actorId: String?,
        actorType: String?
    ) -> [MulticaSSEEvent] {
        let issueDict = (payload["issue"] as? [String: Any]) ?? payload
        guard let issueId = stringValue(issueDict["id"] ?? payload["issue_id"]) else {
            return [.syncRefreshRequested(reason: "issue:updated")]
        }

        let threadId = ChatThread.issueThreadId(issueId: issueId)
        let status = (stringValue(issueDict["status"]) ?? "").lowercased()
        let title = stringValue(issueDict["title"]) ?? "Issue \(issueId)"
        let identifier = stringValue(issueDict["identifier"]) ?? issueId
        let assigneeId = agentIdValue(issueDict["assignee_id"])
            ?? (actorType?.lowercased() == "agent" ? agentIdValue(actorId) : nil)

        switch status {
        case "in_review":
            return [
                .chatTurnFinished(threadId: threadId, taskId: nil),
                .reviewGateOpened(
                    threadId: threadId,
                    messageId: MulticaIdentifierNormalizer.uuid(from: "review-\(issueId)"),
                    senderAgentId: assigneeId,
                    senderName: nil,
                    issueId: issueId,
                    title: "\(identifier): \(title)",
                    filesChanged: 0,
                    additions: 0,
                    deletions: 0,
                    summary: "当前 Issue 已进入 In Review，可查看 Diff 并确认本轮审查。",
                    status: .pending
                ),
                .syncRefreshRequested(reason: "issue:in_review")
            ]

        case "done", "completed":
            return [
                .chatTurnFinished(threadId: threadId, taskId: nil),
                .reviewGateUpdated(threadId: threadId, issueId: issueId, status: .approved),
                .blockerResolved(threadId: threadId, issueId: issueId, selectedOption: "已完成 (Done)")
            ]

        case "cancelled", "canceled":
            return [
                .chatTurnFinished(threadId: threadId, taskId: nil),
                .reviewGateUpdated(threadId: threadId, issueId: issueId, status: .rejected),
                .blockerResolved(threadId: threadId, issueId: issueId, selectedOption: "取消任务")
            ]

        case "in_progress":
            return [
                .reviewGateUpdated(threadId: threadId, issueId: issueId, status: .changesRequested),
                .blockerResolved(threadId: threadId, issueId: issueId, selectedOption: "已恢复执行 (In Progress)")
            ]

        case "blocked":
            return [
                .chatTurnFinished(threadId: threadId, taskId: nil),
                .blockerRaised(
                    threadId: threadId,
                    messageId: MulticaIdentifierNormalizer.uuid(from: "blocker-\(issueId)"),
                    senderAgentId: assigneeId,
                    senderName: nil,
                    issueId: issueId,
                    prompt: "Issue \(identifier)（\(title)）当前处于 Blocked 状态，等待你的反馈或指示。填写下方意见将发送评论并恢复执行。",
                    options: ["直接继续执行 (In Progress)", "取消任务"]
                )
            ]

        default:
            return [.syncRefreshRequested(reason: "issue:updated")]
        }
    }

    private static func decodeCommentCreated(
        payload: [String: Any],
        actorId: String?,
        actorType: String?
    ) -> [MulticaSSEEvent] {
        let commentDict = (payload["comment"] as? [String: Any]) ?? payload
        guard let issueId = stringValue(payload["issue_id"] ?? commentDict["issue_id"]) else {
            return []
        }
        let threadId = ChatThread.issueThreadId(issueId: issueId)
        let commentId = stringValue(commentDict["id"]) ?? UUID().uuidString
        let content = stringValue(commentDict["content"]) ?? ""
        let authorDict = commentDict["author"] as? [String: Any]
        let authorType = (stringValue(commentDict["author_type"] ?? authorDict?["type"] ?? payload["author_type"]) ?? actorType ?? "member").lowercased()
        let authorId = agentIdValue(
            commentDict["author_id"]
                ?? commentDict["agent_id"]
                ?? authorDict?["id"]
                ?? payload["author_id"]
                ?? payload["agent_id"]
                ?? (actorType?.lowercased() == "agent" ? actorId : nil)
        )
        let authorName = nonGenericAgentName(
            stringValue(commentDict["author_name"] ?? authorDict?["name"] ?? payload["author_name"])
        )
        let createdAt = stringValue(commentDict["created_at"]).flatMap(MulticaJSONCoding.parseISO8601) ?? Date()
        let parentCommentId = stringValue(commentDict["parent_id"] ?? commentDict["parentId"])

        let item: ChatMessageItem
        if authorType == "member" || authorType == "user" {
            item = ChatMessageItem.userPrompt(
                id: MulticaIdentifierNormalizer.uuid(from: commentId),
                createdAt: createdAt,
                text: content,
                sourceCommentId: commentId,
                parentCommentId: parentCommentId
            )
        } else {
            item = ChatMessageItem.agentText(
                id: MulticaIdentifierNormalizer.uuid(from: commentId),
                createdAt: createdAt,
                senderAgentId: authorId,
                senderName: authorName,
                markdown: content,
                isStreaming: false,
                sourceCommentId: commentId,
                parentCommentId: parentCommentId
            )
        }
        return [.messageUpserted(threadId: threadId, message: item)]
    }

    private static func decodePullRequestEvent(eventType: String, payload: [String: Any]) -> [MulticaSSEEvent] {
        var issueIds: [String] = []
        if let single = stringValue(payload["issue_id"]) {
            issueIds.append(single)
        }
        if let multi = payload["issue_ids"] as? [String] {
            for id in multi where !id.isEmpty && !issueIds.contains(id) {
                issueIds.append(id)
            }
        }
        guard !issueIds.isEmpty else {
            return [.syncRefreshRequested(reason: eventType)]
        }
        var pr: MulticaPullRequest?
        if let prObj = payload["pull_request"],
           let prData = try? JSONSerialization.data(withJSONObject: prObj),
           let dto = try? MulticaJSONCoding.makeDecoder().decode(WirePullRequestDTO.self, from: prData) {
            pr = dto.toDomain()
        }
        return issueIds.map { .pullRequestUpdated(issueId: $0, pullRequest: pr) }
    }

    private static func decodeAppRequestChanged(payload: [String: Any], actorId: String?) -> [MulticaSSEEvent] {
        let req = (payload["app_request"] as? [String: Any]) ?? payload
        guard let reqId = stringValue(req["id"] ?? payload["id"]) else {
            return [.syncRefreshRequested(reason: "app_request:changed")]
        }

        let threadId = resolveThreadId(from: req) ?? resolveThreadId(from: payload)
        let blockerIssueId = "app-request:\(reqId)"
        let status = (stringValue(req["status"]) ?? "pending").lowercased()

        guard let threadId else {
            return [.syncRefreshRequested(reason: "app_request:changed")]
        }

        if status == "pending" {
            let appName = stringValue(req["app_name"] ?? req["connector_name"]) ?? "Connected App"
            let toolName = stringValue(req["tool_name"] ?? req["action"]) ?? "tool call"
            let summary = stringValue(req["summary"] ?? req["description"])
            let prompt: String
            if let summary, !summary.isEmpty {
                prompt = "[\(appName)] 请求执行 `\(toolName)`：\(summary)"
            } else {
                prompt = "[\(appName)] 请求审批执行 `\(toolName)`。"
            }
            return [
                .blockerRaised(
                    threadId: threadId,
                    messageId: MulticaIdentifierNormalizer.uuid(from: "app-req-\(reqId)"),
                    senderAgentId: stringValue(req["agent_id"]) ?? actorId,
                    senderName: appName,
                    issueId: blockerIssueId,
                    prompt: prompt,
                    options: ["Approve", "Reject"]
                )
            ]
        }

        let selected = (status == "approved") ? "Approve" : "Reject"
        return [.blockerResolved(threadId: threadId, issueId: blockerIssueId, selectedOption: selected)]
    }

    // MARK: - Helpers

    private static func resolveThreadId(from dict: [String: Any]) -> String? {
        if let chatId = stringValue(dict["chat_session_id"] ?? dict["session_id"]), !chatId.isEmpty {
            return ChatThread.directChatThreadId(sessionId: chatId)
        }
        if let issueId = stringValue(dict["issue_id"]), !issueId.isEmpty {
            return ChatThread.issueThreadId(issueId: issueId)
        }
        return nil
    }

    private static func stringValue(_ raw: Any?) -> String? {
        if let s = raw as? String, !s.isEmpty { return s }
        return nil
    }

    private static func agentIdValue(_ raw: Any?) -> String? {
        AgentContact.normalizedAgentId(stringValue(raw))
    }

    private static func nonGenericAgentName(_ raw: String?) -> String? {
        guard let raw, !AgentContact.isGenericDisplayName(raw) else { return nil }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func elapsedSeconds(from payload: [String: Any], isCompleted: Bool) -> Int {
        let reported = intValue(payload["elapsed_seconds"] ?? payload["elapsedSeconds"])
        let started = dateValue(payload["started_at"] ?? payload["startedAt"])
        let created = dateValue(payload["created_at"] ?? payload["createdAt"])
        let finished = dateValue(payload["finished_at"])
            ?? dateValue(payload["finishedAt"])
            ?? dateValue(payload["completed_at"])
            ?? dateValue(payload["completedAt"])
            ?? dateValue(payload["ended_at"])
            ?? dateValue(payload["endedAt"])
            ?? (isCompleted ? dateValue(payload["updated_at"] ?? payload["updatedAt"]) : nil)
        return ExecutionDuration.seconds(
            reported: reported,
            startedAt: started,
            createdAt: created,
            finishedAt: finished,
            now: Date(),
            isCompleted: isCompleted
        )
    }

    private static func dateValue(_ raw: Any?) -> Date? {
        if let date = raw as? Date { return date }
        if let number = raw as? NSNumber, number.doubleValue > 10_000 {
            return Date(timeIntervalSince1970: number.doubleValue)
        }
        if let text = stringValue(raw) {
            return MulticaJSONCoding.parseISO8601(text)
        }
        return nil
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let n = raw as? Int { return n }
        if let n = raw as? NSNumber { return n.intValue }
        return nil
    }

    private static func compactJSONString(_ raw: Any?) -> String {
        guard let raw else { return "" }
        if let s = raw as? String { return String(s.prefix(120)) }
        if JSONSerialization.isValidJSONObject(raw),
           let data = try? JSONSerialization.data(withJSONObject: raw),
           let text = String(data: data, encoding: .utf8) {
            return String(text.prefix(120))
        }
        return ""
    }

    private static func truncatedLog(_ text: String, prefix: String) -> String {
        let singleLine = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = singleLine.count > 160 ? String(singleLine.prefix(160)) + "…" : singleLine
        return "\(prefix) \(clipped)"
    }
}

// MARK: - Production MulticaWebSocketStream

/// Live realtime stream aligned with official Multica `GET /ws` WebSocket protocol:
/// - Connects with `workspace_slug` or `workspace_id` query parameter (NEVER puts token in URL)
/// - Sends first-frame `{"type":"auth","payload":{"token":"..."}}` within 10s and awaits `{"type":"auth_ack"}`
/// - Maintains keepalive pings and reconnects with exponential backoff + jitter
/// - Emits `.syncRefreshRequested("websocket_reconnected")` after reconnect for REST catch-up
public final class MulticaWebSocketStream: SSEEventStreaming, Sendable {
    public typealias SleepClosure = @Sendable (UInt64) async throws -> Void
    public typealias RequestAndTokenBuilder = @Sendable (ServerProfile) async throws -> (request: URLRequest, token: String)

    public let reconnectPolicy: SSEReconnectPolicy
    public let authTimeoutSeconds: TimeInterval
    public let keepaliveIntervalSeconds: TimeInterval

    private let transport: any WebSocketTransporting
    private let requestBuilder: RequestAndTokenBuilder
    private let sleep: SleepClosure?

    public init(
        apiClient: MulticaAPIClient,
        transport: any WebSocketTransporting = URLSessionWebSocketTransport(),
        reconnectPolicy: SSEReconnectPolicy = SSEReconnectPolicy(
            initialDelay: 1.0,
            maxDelay: 30.0,
            multiplier: 2.0,
            maxRetries: nil,
            jitterFactor: 0.2
        ),
        authTimeoutSeconds: TimeInterval = 10.0,
        keepaliveIntervalSeconds: TimeInterval = 45.0,
        sleep: SleepClosure? = nil
    ) {
        self.transport = transport
        self.reconnectPolicy = reconnectPolicy
        self.authTimeoutSeconds = authTimeoutSeconds
        self.keepaliveIntervalSeconds = keepaliveIntervalSeconds
        self.sleep = sleep
        self.requestBuilder = { profile in
            try await apiClient.makeWebSocketConnectionRequest(for: profile)
        }
    }

    public init(
        authManager: any AuthManaging,
        configuration: MulticaAPIConfiguration = MulticaAPIConfiguration(),
        transport: any WebSocketTransporting = URLSessionWebSocketTransport(),
        reconnectPolicy: SSEReconnectPolicy = SSEReconnectPolicy(
            initialDelay: 1.0,
            maxDelay: 30.0,
            multiplier: 2.0,
            maxRetries: nil,
            jitterFactor: 0.2
        ),
        authTimeoutSeconds: TimeInterval = 10.0,
        keepaliveIntervalSeconds: TimeInterval = 45.0,
        sleep: SleepClosure? = nil
    ) {
        let client = MulticaAPIClient(authManager: authManager, configuration: configuration)
        self.transport = transport
        self.reconnectPolicy = reconnectPolicy
        self.authTimeoutSeconds = authTimeoutSeconds
        self.keepaliveIntervalSeconds = keepaliveIntervalSeconds
        self.sleep = sleep
        self.requestBuilder = { profile in
            try await client.makeWebSocketConnectionRequest(for: profile)
        }
    }

    public init(
        requestBuilder: @escaping RequestAndTokenBuilder,
        transport: any WebSocketTransporting = URLSessionWebSocketTransport(),
        reconnectPolicy: SSEReconnectPolicy = SSEReconnectPolicy(
            initialDelay: 1.0,
            maxDelay: 30.0,
            multiplier: 2.0,
            maxRetries: nil,
            jitterFactor: 0.2
        ),
        authTimeoutSeconds: TimeInterval = 10.0,
        keepaliveIntervalSeconds: TimeInterval = 45.0,
        sleep: SleepClosure? = nil
    ) {
        self.requestBuilder = requestBuilder
        self.transport = transport
        self.reconnectPolicy = reconnectPolicy
        self.authTimeoutSeconds = authTimeoutSeconds
        self.keepaliveIntervalSeconds = keepaliveIntervalSeconds
        self.sleep = sleep
    }

    public func events(for profile: ServerProfile) -> AsyncThrowingStream<MulticaSSEEvent, Error> {
        events(for: profile, threadId: nil)
    }

    public func events(for profile: ServerProfile, threadId: String?) -> AsyncThrowingStream<MulticaSSEEvent, Error> {
        _ = threadId
        let transport = self.transport
        let requestBuilder = self.requestBuilder
        let policy = self.reconnectPolicy
        let authTimeout = self.authTimeoutSeconds
        let keepaliveInterval = self.keepaliveIntervalSeconds
        let sleep = self.sleep

        return AsyncThrowingStream { continuation in
            let task = Task {
                var reconnectAttempt = 0
                var hasConnectedBefore = false

                while !Task.isCancelled {
                    let (request, token): (URLRequest, String)
                    do {
                        (request, token) = try await requestBuilder(profile)
                    } catch is CancellationError {
                        continuation.finish()
                        return
                    } catch {
                        continuation.finish(throwing: error)
                        return
                    }

                    var disconnectReason: String?
                    var fatalError: Error?
                    var connection: (any WebSocketConnecting)?
                    var keepaliveTask: Task<Void, Never>?

                    do {
                        let socket = try await transport.connect(to: request)
                        connection = socket

                        // Send first-frame auth payload within server's 10s deadline.
                        let authFrame = try Self.makeAuthFrame(token: token)
                        try await socket.send(.text(authFrame))

                        // Await `{"type":"auth_ack"}` or `{"error":"..."}` with timeout.
                        let firstMessage = try await Self.receiveWithTimeout(
                            from: socket,
                            timeoutSeconds: authTimeout
                        )
                        let firstText = Self.extractText(from: firstMessage)
                        switch MulticaWebSocketEventDecoder.decodeHandshake(from: firstText) {
                        case .authAck:
                            let isReconnect = hasConnectedBefore
                            hasConnectedBefore = true
                            reconnectAttempt = 0
                            continuation.yield(.connected)
                            if isReconnect {
                                continuation.yield(.syncRefreshRequested(reason: "websocket_reconnected"))
                            }

                        case .error(let serverError):
                            let lower = serverError.lowercased()
                            if lower.contains("forbidden") || lower.contains("not a member") {
                                fatalError = MulticaAPIError.forbidden(message: serverError)
                            } else {
                                fatalError = MulticaAPIError.unauthorized(message: serverError)
                            }

                        case .other:
                            // Treat unexpected non-ack non-error first frame as protocol failure.
                            disconnectReason = "Unexpected WebSocket auth response"
                        }

                        if fatalError == nil && disconnectReason == nil {
                            if keepaliveInterval > 0 {
                                keepaliveTask = Task {
                                    await Self.runKeepaliveLoop(
                                        socket: socket,
                                        intervalSeconds: keepaliveInterval,
                                        sleep: sleep
                                    )
                                }
                            }

                            var taskContextById: [String: MulticaWebSocketEventDecoder.TaskStreamContext] = [:]
                            while !Task.isCancelled {
                                let incoming = try await socket.receive()
                                let text = Self.extractText(from: incoming)
                                guard !text.isEmpty else { continue }
                                if let extracted = MulticaWebSocketEventDecoder.extractTaskContext(from: text) {
                                    let existing = taskContextById[extracted.taskId]
                                    let merged = MulticaWebSocketEventDecoder.TaskStreamContext(
                                        threadId: extracted.context.threadId,
                                        agentId: extracted.context.agentId ?? existing?.agentId
                                    )
                                    taskContextById[extracted.taskId] = merged
                                    if taskContextById.count > 256 {
                                        taskContextById.removeAll(keepingCapacity: true)
                                        taskContextById[extracted.taskId] = merged
                                    }
                                }
                                let decoded = MulticaWebSocketEventDecoder.decodeEvents(
                                    from: text,
                                    taskContext: taskContextById,
                                    baseURL: profile.baseURL
                                )
                                for event in decoded {
                                    continuation.yield(event)
                                }
                            }
                        }
                    } catch is CancellationError {
                        keepaliveTask?.cancel()
                        await connection?.close(code: .goingAway, reason: "cancelled")
                        continuation.finish()
                        return
                    } catch {
                        disconnectReason = error.localizedDescription
                    }

                    keepaliveTask?.cancel()
                    await connection?.close(code: .goingAway, reason: disconnectReason)

                    if let fatalError {
                        continuation.yield(.disconnected(reason: fatalError.localizedDescription))
                        continuation.finish(throwing: fatalError)
                        return
                    }

                    if Task.isCancelled {
                        continuation.finish()
                        return
                    }

                    reconnectAttempt += 1
                    if let maxRetries = policy.maxRetries, reconnectAttempt > maxRetries {
                        continuation.yield(.disconnected(reason: disconnectReason))
                        continuation.finish()
                        return
                    }

                    let delay = policy.delay(forAttempt: reconnectAttempt)
                    continuation.yield(
                        .reconnecting(
                            attempt: reconnectAttempt,
                            delaySeconds: delay,
                            lastEventId: nil,
                            reason: disconnectReason
                        )
                    )

                    if delay > 0 {
                        let nanos = UInt64(delay * 1_000_000_000)
                        do {
                            if let sleep {
                                try await sleep(nanos)
                            } else {
                                try await Task.sleep(nanoseconds: nanos)
                            }
                        } catch {
                            continuation.finish()
                            return
                        }
                    }
                }

                continuation.finish()
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private struct AuthFrameBody: Encodable {
        struct Payload: Encodable {
            let token: String
        }
        let type: String = "auth"
        let payload: Payload
    }

    static func makeAuthFrame(token: String) throws -> String {
        let data = try JSONEncoder().encode(AuthFrameBody(payload: .init(token: token)))
        guard let string = String(data: data, encoding: .utf8) else {
            throw MulticaAPIError.encodingFailure("Unable to encode WebSocket auth frame.")
        }
        return string
    }

    private static func extractText(from message: WebSocketMessage) -> String {
        switch message {
        case .text(let s): return s
        case .data(let d): return String(decoding: d, as: UTF8.self)
        }
    }

    private static func runKeepaliveLoop(
        socket: any WebSocketConnecting,
        intervalSeconds: TimeInterval,
        sleep: SleepClosure?
    ) async {
        let nanos = UInt64(intervalSeconds * 1_000_000_000)
        while !Task.isCancelled {
            do {
                if let sleep {
                    try await sleep(nanos)
                } else {
                    try await Task.sleep(nanoseconds: nanos)
                }
            } catch {
                return
            }
            if Task.isCancelled { return }
            do {
                try await socket.send(.text(#"{"type":"ping"}"#))
            } catch {
                return
            }
        }
    }

    private static func receiveWithTimeout(
        from socket: any WebSocketConnecting,
        timeoutSeconds: TimeInterval
    ) async throws -> WebSocketMessage {
        guard timeoutSeconds > 0 else {
            return try await socket.receive()
        }
        return try await withThrowingTaskGroup(of: WebSocketMessage.self) { group in
            group.addTask {
                try await socket.receive()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                throw URLError(.timedOut)
            }
            guard let first = try await group.next() else {
                throw URLError(.timedOut)
            }
            group.cancelAll()
            return first
        }
    }
}
