import Foundation

// MARK: - Structured Multica SSE Events

public enum MulticaSSEEvent: Sendable, Equatable {
    case connected
    case reconnecting(attempt: Int, delaySeconds: TimeInterval, lastEventId: String?, reason: String?)
    case disconnected(reason: String?)
    case heartbeat
    case messageUpserted(threadId: String, message: ChatMessageItem)
    case agentTextDelta(
        threadId: String,
        messageId: UUID,
        senderAgentId: String?,
        senderName: String?,
        delta: String,
        isStreaming: Bool
    )
    case runStatusUpdated(
        threadId: String,
        messageId: UUID,
        senderAgentId: String?,
        senderName: String?,
        runId: String,
        currentStep: String,
        elapsedSeconds: Int,
        logLine: String?,
        isCompleted: Bool
    )
    case reviewGateOpened(
        threadId: String,
        messageId: UUID,
        senderAgentId: String?,
        senderName: String?,
        issueId: String,
        title: String,
        filesChanged: Int,
        additions: Int,
        deletions: Int,
        summary: String,
        status: ReviewDecision
    )
    case reviewGateUpdated(
        threadId: String,
        issueId: String,
        status: ReviewDecision
    )
    case blockerRaised(
        threadId: String,
        messageId: UUID,
        senderAgentId: String?,
        senderName: String?,
        issueId: String,
        prompt: String,
        options: [String]
    )
    case blockerResolved(
        threadId: String,
        issueId: String,
        selectedOption: String
    )
    case agentStatusUpdated(
        agentId: String,
        status: AgentStatus,
        threadId: String?
    )
    case agentUpserted(AgentContact)
    case runtimeUpdated(RuntimeNode)
    case runtimeStatusUpdated(
        runtimeId: String,
        status: RuntimeStatus,
        activeRunCount: Int?,
        maxConcurrency: Int?
    )
    case quickActionsUpdated(
        threadId: String,
        messageId: UUID?,
        taskId: String?,
        actions: [ChatQuickAction],
        failed: Bool
    )
    case chatWakeupChanged(
        threadId: String,
        wakeupId: String,
        status: ChatWakeupStatus?,
        taskId: String?
    )
    case pullRequestUpdated(issueId: String, pullRequest: MulticaPullRequest?)
    case chatTurnFinished(threadId: String, taskId: String?)
    case syncRefreshRequested(reason: String)
    case unknown(event: String, data: String, id: String?)
}

public typealias SSEEvent = MulticaSSEEvent
public typealias MulticaRealtimeEvent = MulticaSSEEvent
public typealias RealtimeEventStreaming = SSEEventStreaming

// MARK: - Raw SSE Frame & WHATWG-Compliant Incremental Parser

public struct SSEFrame: Sendable, Equatable {
    public let id: String?
    public let event: String
    public let data: String
    public let retryMilliseconds: Int?

    public init(
        id: String? = nil,
        event: String = "message",
        data: String,
        retryMilliseconds: Int? = nil
    ) {
        self.id = id
        self.event = event
        self.data = data
        self.retryMilliseconds = retryMilliseconds
    }
}

/// Incremental, byte-accurate WHATWG Server-Sent Events parser.
///
/// Handles `\n`, `\r\n`, and `\r` line endings (including split across chunks),
/// leading UTF-8 BOM stripping, multi-byte UTF-8 safety across chunk boundaries,
/// comment lines (`:`), multi-line `data:` joining, `event:`, `id:`, and `retry:`.
public struct SSEFrameParser: Sendable {
    private static let utf8BOM: [UInt8] = [0xEF, 0xBB, 0xBF]

    private var lineBuffer: [UInt8] = []
    private var pendingCR = false
    // A count represents a pending prefix of utf8BOM. Nil means detection is complete.
    private var matchedBOMBytes: Int? = 0

    private var currentEventType: String?
    private var dataLines: [String] = []
    private var hasDataField = false

    public private(set) var lastEventId: String?
    public private(set) var retryMilliseconds: Int?

    public init(initialLastEventId: String? = nil) {
        self.lastEventId = initialLastEventId
    }

    public mutating func feed(_ bytes: [UInt8]) -> [SSEFrame] {
        var frames: [SSEFrame] = []

        for byte in bytes {
            if let matched = matchedBOMBytes {
                if byte == Self.utf8BOM[matched] {
                    let next = matched + 1
                    matchedBOMBytes = next == Self.utf8BOM.count ? nil : next
                    continue
                }

                matchedBOMBytes = nil
                for prefixByte in Self.utf8BOM.prefix(matched) {
                    consumeLineByte(prefixByte, frames: &frames)
                }
            }
            consumeLineByte(byte, frames: &frames)
        }

        return frames
    }

    public mutating func feed(_ string: String) -> [SSEFrame] {
        feed(Array(string.utf8))
    }

    /// Resets per-connection buffers on reconnect while retaining `lastEventId` and `retryMilliseconds`.
    public mutating func resetForReconnect() {
        lineBuffer.removeAll(keepingCapacity: false)
        pendingCR = false
        matchedBOMBytes = 0
        currentEventType = nil
        dataLines.removeAll(keepingCapacity: false)
        hasDataField = false
    }

    private mutating func consumeLineByte(_ byte: UInt8, frames: inout [SSEFrame]) {
        if pendingCR {
            pendingCR = false
            if byte == 0x0A {
                // The CR already ended this line, even if the LF arrived in a later chunk.
                return
            }
        }

        if byte == 0x0A || byte == 0x0D {
            if let frame = processLineBytes(lineBuffer) {
                frames.append(frame)
            }
            lineBuffer.removeAll(keepingCapacity: true)
            pendingCR = byte == 0x0D
        } else {
            lineBuffer.append(byte)
        }
    }

    private mutating func processLineBytes(_ bytes: [UInt8]) -> SSEFrame? {
        if bytes.isEmpty {
            return dispatchPendingFrame()
        }

        let line = String(decoding: bytes, as: UTF8.self)

        // Comment line per EventSource specification.
        if line.hasPrefix(":") {
            return nil
        }

        let field: String
        let value: String
        if let colonIndex = line.firstIndex(of: ":") {
            field = String(line[..<colonIndex])
            var rawValue = line[line.index(after: colonIndex)...]
            if rawValue.first == " " {
                rawValue = rawValue.dropFirst()
            }
            value = String(rawValue)
        } else {
            field = line
            value = ""
        }

        switch field {
        case "event":
            currentEventType = value
        case "data":
            dataLines.append(value)
            hasDataField = true
        case "id":
            if !value.contains("\0") {
                lastEventId = value
            }
        case "retry":
            if !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isNumber }), let ms = Int(value), ms >= 0 {
                retryMilliseconds = ms
            }
        default:
            break
        }

        return nil
    }

    private mutating func dispatchPendingFrame() -> SSEFrame? {
        defer {
            currentEventType = nil
            dataLines.removeAll(keepingCapacity: true)
            hasDataField = false
        }

        guard hasDataField else {
            return nil
        }

        let eventName: String
        if let currentEventType, !currentEventType.isEmpty {
            eventName = currentEventType
        } else {
            eventName = "message"
        }

        return SSEFrame(
            id: lastEventId,
            event: eventName,
            data: dataLines.joined(separator: "\n"),
            retryMilliseconds: retryMilliseconds
        )
    }
}

// MARK: - Reconnect Policy & Byte Transport Abstraction

public struct SSEReconnectPolicy: Sendable, Equatable {
    public var initialDelay: TimeInterval
    public var maxDelay: TimeInterval
    public var multiplier: Double
    public var maxRetries: Int?
    public var jitterFactor: Double

    public init(
        initialDelay: TimeInterval = 1.0,
        maxDelay: TimeInterval = 30.0,
        multiplier: Double = 2.0,
        maxRetries: Int? = nil,
        jitterFactor: Double = 0.0
    ) {
        self.initialDelay = max(0, initialDelay)
        self.maxDelay = max(self.initialDelay, maxDelay)
        self.multiplier = max(1.0, multiplier)
        self.maxRetries = maxRetries
        self.jitterFactor = min(max(0, jitterFactor), 1.0)
    }

    public func delay(
        forAttempt attempt: Int,
        serverRetryMilliseconds: Int? = nil,
        retryAfterSeconds: Int? = nil
    ) -> TimeInterval {
        let baseDelay: TimeInterval
        if let serverRetryMilliseconds {
            baseDelay = TimeInterval(serverRetryMilliseconds) / 1000.0
        } else {
            baseDelay = initialDelay
        }

        let exponent = max(0, attempt - 1)
        let exponential = baseDelay * pow(multiplier, Double(exponent))
        var resolved = min(maxDelay, exponential)

        if let retryAfterSeconds {
            resolved = max(resolved, TimeInterval(retryAfterSeconds))
        }

        if jitterFactor > 0 && resolved > 0 {
            let spread = resolved * jitterFactor
            let offset = Double.random(in: -spread...spread)
            resolved = max(0, resolved + offset)
        }
        return resolved
    }
}

public enum SSEStreamChunk: Sendable, Equatable {
    case connected(statusCode: Int, contentType: String?, retryAfterSeconds: Int?)
    case bytes([UInt8])
}

/// Byte-streaming transport abstraction built on `URLSession.bytes(for:)` in production
/// and injectable in unit tests without touching the network.
public protocol SSEByteTransporting: Sendable {
    func openStream(for request: URLRequest) -> AsyncThrowingStream<SSEStreamChunk, Error>
}

public final class URLSessionSSETransport: SSEByteTransporting, Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func openStream(for request: URLRequest) -> AsyncThrowingStream<SSEStreamChunk, Error> {
        let session = self.session
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (asyncBytes, response) = try await session.bytes(for: request)
                    guard let httpResponse = response as? HTTPURLResponse else {
                        throw MulticaAPIError.invalidResponse
                    }

                    let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type")
                    let retryAfter = httpResponse.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
                    continuation.yield(
                        .connected(
                            statusCode: httpResponse.statusCode,
                            contentType: contentType,
                            retryAfterSeconds: retryAfter
                        )
                    )

                    guard (200...299).contains(httpResponse.statusCode) else {
                        continuation.finish()
                        return
                    }

                    var buffer: [UInt8] = []
                    buffer.reserveCapacity(1024)

                    for try await byte in asyncBytes {
                        if Task.isCancelled { break }
                        buffer.append(byte)
                        if byte == 0x0A || byte == 0x0D || buffer.count >= 4096 {
                            continuation.yield(.bytes(buffer))
                            buffer.removeAll(keepingCapacity: true)
                        }
                    }

                    if !buffer.isEmpty && !Task.isCancelled {
                        continuation.yield(.bytes(buffer))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}

// MARK: - Structured Multica Event Decoder

public enum MulticaSSEEventDecoder: Sendable {
    public static func decode(_ frame: SSEFrame) -> MulticaSSEEvent {
        let rawEventName = frame.event.trimmingCharacters(in: .whitespacesAndNewlines)
        let dataBytes = Data(frame.data.utf8)
        let decoder = MulticaJSONCoding.makeDecoder()

        let envelopeType: String?
        if let meta = try? decoder.decode(EventTypeProbe.self, from: dataBytes) {
            envelopeType = meta.type ?? meta.event
        } else {
            envelopeType = nil
        }

        let effectiveName: String
        if rawEventName.isEmpty || rawEventName == "message", let envelopeType, !envelopeType.isEmpty {
            effectiveName = envelopeType
        } else {
            effectiveName = rawEventName
        }

        let normalized = effectiveName
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: ".", with: "_")

        switch normalized {
        case "ping", "heartbeat", "keepalive":
            return .heartbeat

        case "agent_text_delta", "message_delta", "text_delta":
            if let payload = try? decoder.decode(AgentTextDeltaPayload.self, from: dataBytes) {
                let messageId = MulticaIdentifierNormalizer.uuid(from: payload.messageId)
                return .agentTextDelta(
                    threadId: payload.threadId,
                    messageId: messageId,
                    senderAgentId: payload.senderAgentId,
                    senderName: payload.senderName,
                    delta: payload.delta ?? payload.text ?? "",
                    isStreaming: payload.isStreaming ?? true
                )
            }

        case "message_upserted", "message_created", "chat_message":
            if let payload = try? decoder.decode(MessageUpsertPayload.self, from: dataBytes),
               let message = payload.message.toDomain() {
                return .messageUpserted(threadId: payload.threadId, message: message)
            }
            if let payload = try? decoder.decode(NativeMessageUpsertPayload.self, from: dataBytes) {
                return .messageUpserted(threadId: payload.threadId, message: payload.message)
            }

        case "run_status", "run_status_updated", "live_run_status":
            if let payload = try? decoder.decode(RunStatusPayload.self, from: dataBytes) {
                let rawMessageId = payload.messageId ?? "run-msg-\(payload.runId)"
                return .runStatusUpdated(
                    threadId: payload.threadId,
                    messageId: MulticaIdentifierNormalizer.uuid(from: rawMessageId),
                    senderAgentId: payload.senderAgentId,
                    senderName: payload.senderName,
                    runId: payload.runId,
                    currentStep: payload.currentStep,
                    elapsedSeconds: payload.elapsedSeconds ?? 0,
                    logLine: payload.logLine ?? payload.appendLog,
                    isCompleted: payload.isCompleted ?? false
                )
            }

        case "review_gate_opened", "review_opened", "review_gate":
            if let payload = try? decoder.decode(ReviewGateOpenedPayload.self, from: dataBytes) {
                let rawMessageId = payload.messageId ?? "review-\(payload.issueId)"
                return .reviewGateOpened(
                    threadId: payload.threadId,
                    messageId: MulticaIdentifierNormalizer.uuid(from: rawMessageId),
                    senderAgentId: payload.senderAgentId,
                    senderName: payload.senderName,
                    issueId: payload.issueId,
                    title: payload.title,
                    filesChanged: payload.filesChanged ?? 0,
                    additions: payload.additions ?? 0,
                    deletions: payload.deletions ?? 0,
                    summary: payload.summary ?? "",
                    status: payload.status.map(WireStatusParser.reviewDecision(from:)) ?? .pending
                )
            }

        case "review_gate_updated", "review_resolved", "review_decision":
            if let payload = try? decoder.decode(ReviewGateUpdatedPayload.self, from: dataBytes) {
                let statusRaw = payload.status ?? payload.decision ?? "pending"
                return .reviewGateUpdated(
                    threadId: payload.threadId,
                    issueId: payload.issueId,
                    status: WireStatusParser.reviewDecision(from: statusRaw)
                )
            }

        case "blocker_raised", "blocker_opened", "blocker_question":
            if let payload = try? decoder.decode(BlockerRaisedPayload.self, from: dataBytes) {
                let rawMessageId = payload.messageId ?? "blocker-\(payload.issueId)"
                return .blockerRaised(
                    threadId: payload.threadId,
                    messageId: MulticaIdentifierNormalizer.uuid(from: rawMessageId),
                    senderAgentId: payload.senderAgentId,
                    senderName: payload.senderName,
                    issueId: payload.issueId,
                    prompt: payload.prompt,
                    options: payload.options
                )
            }

        case "blocker_resolved", "blocker_answered":
            if let payload = try? decoder.decode(BlockerResolvedPayload.self, from: dataBytes) {
                return .blockerResolved(
                    threadId: payload.threadId,
                    issueId: payload.issueId,
                    selectedOption: payload.selectedOption ?? payload.option ?? ""
                )
            }

        case "agent_status", "agent_status_updated":
            if let payload = try? decoder.decode(AgentStatusPayload.self, from: dataBytes) {
                return .agentStatusUpdated(
                    agentId: payload.agentId,
                    status: WireStatusParser.agentStatus(from: payload.status),
                    threadId: payload.threadId
                )
            }

        case "agent_updated", "agent_upserted":
            if let payload = try? decoder.decode(WireAgentDTO.self, from: dataBytes) {
                return .agentUpserted(payload.toDomain())
            }
            if let wrapper = try? decoder.decode(AgentWrapperPayload.self, from: dataBytes) {
                return .agentUpserted(wrapper.agent.toDomain())
            }

        case "runtime_updated", "runtime_upserted":
            if let payload = try? decoder.decode(WireRuntimeDTO.self, from: dataBytes) {
                return .runtimeUpdated(payload.toDomain())
            }
            if let wrapper = try? decoder.decode(RuntimeWrapperPayload.self, from: dataBytes) {
                return .runtimeUpdated(wrapper.runtime.toDomain())
            }

        case "runtime_status", "runtime_status_updated":
            if let payload = try? decoder.decode(RuntimeStatusPayload.self, from: dataBytes) {
                return .runtimeStatusUpdated(
                    runtimeId: payload.runtimeId,
                    status: WireStatusParser.runtimeStatus(from: payload.status),
                    activeRunCount: payload.activeRunCount,
                    maxConcurrency: payload.maxConcurrency
                )
            }

        default:
            break
        }

        return .unknown(event: effectiveName, data: frame.data, id: frame.id)
    }

    private struct EventTypeProbe: Decodable {
        let type: String?
        let event: String?
    }

    private struct AgentTextDeltaPayload: Decodable {
        let threadId: String
        let messageId: String
        let senderAgentId: String?
        let senderName: String?
        let delta: String?
        let text: String?
        let isStreaming: Bool?
    }

    private struct MessageUpsertPayload: Decodable {
        let threadId: String
        let message: WireMessageDTO
    }

    private struct NativeMessageUpsertPayload: Decodable {
        let threadId: String
        let message: ChatMessageItem
    }

    private struct RunStatusPayload: Decodable {
        let threadId: String
        let messageId: String?
        let senderAgentId: String?
        let senderName: String?
        let runId: String
        let currentStep: String
        let elapsedSeconds: Int?
        let logLine: String?
        let appendLog: String?
        let isCompleted: Bool?
    }

    private struct ReviewGateOpenedPayload: Decodable {
        let threadId: String
        let messageId: String?
        let senderAgentId: String?
        let senderName: String?
        let issueId: String
        let title: String
        let filesChanged: Int?
        let additions: Int?
        let deletions: Int?
        let summary: String?
        let status: String?
    }

    private struct ReviewGateUpdatedPayload: Decodable {
        let threadId: String
        let issueId: String
        let status: String?
        let decision: String?
    }

    private struct BlockerRaisedPayload: Decodable {
        let threadId: String
        let messageId: String?
        let senderAgentId: String?
        let senderName: String?
        let issueId: String
        let prompt: String
        let options: [String]
    }

    private struct BlockerResolvedPayload: Decodable {
        let threadId: String
        let issueId: String
        let selectedOption: String?
        let option: String?
    }

    private struct AgentStatusPayload: Decodable {
        let agentId: String
        let status: String
        let threadId: String?
    }

    private struct AgentWrapperPayload: Decodable {
        let agent: WireAgentDTO
    }

    private struct RuntimeWrapperPayload: Decodable {
        let runtime: WireRuntimeDTO
    }

    private struct RuntimeStatusPayload: Decodable {
        let runtimeId: String
        let status: String
        let activeRunCount: Int?
        let maxConcurrency: Int?
    }
}

// MARK: - SSEEventStreaming & Production SSEEventStream

public protocol SSEEventStreaming: Sendable {
    func events(for profile: ServerProfile) -> AsyncThrowingStream<MulticaSSEEvent, Error>
    func events(for profile: ServerProfile, threadId: String?) -> AsyncThrowingStream<MulticaSSEEvent, Error>
}

public extension SSEEventStreaming {
    func events(for profile: ServerProfile, threadId: String?) -> AsyncThrowingStream<MulticaSSEEvent, Error> {
        _ = threadId
        return events(for: profile)
    }
}

/// `AsyncSequence` wrapper over `AsyncThrowingStream<MulticaSSEEvent, Error>`.
public struct MulticaSSEAsyncSequence: AsyncSequence, Sendable {
    public typealias Element = MulticaSSEEvent

    private let stream: AsyncThrowingStream<MulticaSSEEvent, Error>

    public init(stream: AsyncThrowingStream<MulticaSSEEvent, Error>) {
        self.stream = stream
    }

    public func makeAsyncIterator() -> AsyncThrowingStream<MulticaSSEEvent, Error>.AsyncIterator {
        stream.makeAsyncIterator()
    }
}

/// Live SSE event stream built on `URLSession.bytes(for:)` with incremental framing,
/// `Last-Event-ID` resumption, exponential backoff reconnection, and cancellation safety.
public final class SSEEventStream: SSEEventStreaming, Sendable {
    public typealias SleepClosure = @Sendable (UInt64) async throws -> Void
    public typealias RequestBuilder = @Sendable (ServerProfile, String?, String?) async throws -> URLRequest

    public let reconnectPolicy: SSEReconnectPolicy
    private let transport: any SSEByteTransporting
    private let requestBuilder: RequestBuilder
    private let sleep: SleepClosure

    public init(
        apiClient: MulticaAPIClient,
        transport: any SSEByteTransporting = URLSessionSSETransport(),
        reconnectPolicy: SSEReconnectPolicy = SSEReconnectPolicy(),
        sleep: @escaping SleepClosure = { try await Task.sleep(nanoseconds: $0) }
    ) {
        self.transport = transport
        self.reconnectPolicy = reconnectPolicy
        self.sleep = sleep
        self.requestBuilder = { profile, lastEventId, threadId in
            try await apiClient.makeEventStreamRequest(
                for: profile,
                lastEventId: lastEventId,
                threadId: threadId
            )
        }
    }

    public init(
        authManager: any AuthManaging,
        configuration: MulticaAPIConfiguration = MulticaAPIConfiguration(),
        transport: any SSEByteTransporting = URLSessionSSETransport(),
        reconnectPolicy: SSEReconnectPolicy = SSEReconnectPolicy(),
        sleep: @escaping SleepClosure = { try await Task.sleep(nanoseconds: $0) }
    ) {
        let client = MulticaAPIClient(authManager: authManager, configuration: configuration)
        self.transport = transport
        self.reconnectPolicy = reconnectPolicy
        self.sleep = sleep
        self.requestBuilder = { profile, lastEventId, threadId in
            try await client.makeEventStreamRequest(
                for: profile,
                lastEventId: lastEventId,
                threadId: threadId
            )
        }
    }

    public init(
        requestBuilder: @escaping RequestBuilder,
        transport: any SSEByteTransporting = URLSessionSSETransport(),
        reconnectPolicy: SSEReconnectPolicy = SSEReconnectPolicy(),
        sleep: @escaping SleepClosure = { try await Task.sleep(nanoseconds: $0) }
    ) {
        self.requestBuilder = requestBuilder
        self.transport = transport
        self.reconnectPolicy = reconnectPolicy
        self.sleep = sleep
    }

    public func sequence(
        for profile: ServerProfile,
        threadId: String? = nil,
        initialLastEventId: String? = nil
    ) -> MulticaSSEAsyncSequence {
        MulticaSSEAsyncSequence(
            stream: events(for: profile, threadId: threadId, initialLastEventId: initialLastEventId)
        )
    }

    public func events(for profile: ServerProfile) -> AsyncThrowingStream<MulticaSSEEvent, Error> {
        events(for: profile, threadId: nil, initialLastEventId: nil)
    }

    public func events(for profile: ServerProfile, threadId: String?) -> AsyncThrowingStream<MulticaSSEEvent, Error> {
        events(for: profile, threadId: threadId, initialLastEventId: nil)
    }

    public func events(
        for profile: ServerProfile,
        threadId: String?,
        initialLastEventId: String?
    ) -> AsyncThrowingStream<MulticaSSEEvent, Error> {
        let transport = self.transport
        let requestBuilder = self.requestBuilder
        let policy = self.reconnectPolicy
        let sleep = self.sleep

        return AsyncThrowingStream { continuation in
            let task = Task {
                var parser = SSEFrameParser(initialLastEventId: initialLastEventId)
                var reconnectAttempt = 0

                while !Task.isCancelled {
                    let request: URLRequest
                    do {
                        request = try await requestBuilder(profile, parser.lastEventId, threadId)
                    } catch is CancellationError {
                        continuation.finish()
                        return
                    } catch {
                        continuation.finish(throwing: error)
                        return
                    }

                    var disconnectReason: String?
                    var retryAfterSeconds: Int?
                    var fatalError: Error?

                    do {
                        let byteStream = transport.openStream(for: request)
                        for try await chunk in byteStream {
                            if Task.isCancelled {
                                continuation.finish()
                                return
                            }

                            switch chunk {
                            case .connected(let statusCode, _, let retryAfter):
                                retryAfterSeconds = retryAfter
                                if (200...299).contains(statusCode) {
                                    reconnectAttempt = 0
                                    continuation.yield(.connected)
                                } else if statusCode == 401 {
                                    fatalError = MulticaAPIError.unauthorized(message: nil)
                                } else if statusCode == 403 {
                                    fatalError = MulticaAPIError.forbidden(message: nil)
                                } else if statusCode == 404 {
                                    fatalError = MulticaAPIError.notFound(message: nil)
                                } else {
                                    disconnectReason = "HTTP \(statusCode)"
                                }

                            case .bytes(let bytes):
                                let frames = parser.feed(bytes)
                                for frame in frames {
                                    continuation.yield(MulticaSSEEventDecoder.decode(frame))
                                }
                            }

                            if fatalError != nil {
                                break
                            }
                        }

                        if fatalError == nil && disconnectReason == nil {
                            disconnectReason = "Stream closed by server"
                        }
                    } catch is CancellationError {
                        continuation.finish()
                        return
                    } catch {
                        disconnectReason = error.localizedDescription
                    }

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

                    let delay = policy.delay(
                        forAttempt: reconnectAttempt,
                        serverRetryMilliseconds: parser.retryMilliseconds,
                        retryAfterSeconds: retryAfterSeconds
                    )

                    continuation.yield(
                        .reconnecting(
                            attempt: reconnectAttempt,
                            delaySeconds: delay,
                            lastEventId: parser.lastEventId,
                            reason: disconnectReason
                        )
                    )

                    parser.resetForReconnect()

                    if delay > 0 {
                        let nanos = UInt64(delay * 1_000_000_000)
                        do {
                            try await sleep(nanos)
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
}

/// Placeholder no-op SSE event stream retained for previews and offline tests.
public struct PlaceholderSSEEventStream: SSEEventStreaming {
    public init() {}

    public func events(for profile: ServerProfile) -> AsyncThrowingStream<MulticaSSEEvent, Error> {
        _ = profile
        return AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }
}
