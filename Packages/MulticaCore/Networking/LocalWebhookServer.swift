import Foundation
#if canImport(Network)
import Network
#endif

// MARK: - HTTP/1.1 Request / Response Primitives

/// Parsed incoming HTTP/1.1 request handled by `LocalWebhookServer`.
public struct WebhookHTTPRequest: Sendable, Equatable {
    public let method: String
    public let rawTarget: String
    public let path: String
    public let queryItems: [String: String]
    /// Lowercased HTTP header map.
    public let headers: [String: String]
    public let body: Data

    public init(
        method: String,
        rawTarget: String,
        path: String,
        queryItems: [String: String] = [:],
        headers: [String: String] = [:],
        body: Data = Data()
    ) {
        self.method = method.uppercased()
        self.rawTarget = rawTarget
        self.path = path
        self.queryItems = queryItems
        self.headers = Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
        self.body = body
    }

    /// Extracts Bearer token from `Authorization` header (case-insensitive scheme),
    /// falling back to `?token=` query parameter.
    public var bearerOrQueryToken: String? {
        if let auth = headers["authorization"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           auth.count > 7 {
            let prefix = auth.prefix(7).lowercased()
            if prefix == "bearer " {
                let token = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !token.isEmpty {
                    return token
                }
            }
        }
        if let queryToken = queryItems["token"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !queryToken.isEmpty {
            return queryToken
        }
        return nil
    }
}

/// Outgoing HTTP/1.1 JSON response serialized by `LocalWebhookServer`.
public struct WebhookHTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let reasonPhrase: String
    public let extraHeaders: [String: String]
    public let body: Data

    public init(
        statusCode: Int,
        reasonPhrase: String? = nil,
        extraHeaders: [String: String] = [:],
        body: Data
    ) {
        self.statusCode = statusCode
        self.reasonPhrase = reasonPhrase ?? Self.defaultReasonPhrase(for: statusCode)
        self.extraHeaders = extraHeaders
        self.body = body
    }

    public static func json(
        statusCode: Int,
        extraHeaders: [String: String] = [:],
        object: [String: Any]
    ) -> WebhookHTTPResponse {
        let data = (try? JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )) ?? Data("{\"ok\":false}".utf8)
        return WebhookHTTPResponse(
            statusCode: statusCode,
            extraHeaders: extraHeaders,
            body: data
        )
    }

    public func serialize() -> Data {
        var headerLines = [
            "HTTP/1.1 \(statusCode) \(reasonPhrase)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(body.count)",
            "Connection: close",
            "Cache-Control: no-store",
        ]
        for (key, value) in extraHeaders.sorted(by: { $0.key < $1.key }) {
            headerLines.append("\(key): \(value)")
        }
        let headerString = headerLines.joined(separator: "\r\n") + "\r\n\r\n"
        var data = Data(headerString.utf8)
        data.append(body)
        return data
    }

    public static func defaultReasonPhrase(for statusCode: Int) -> String {
        switch statusCode {
        case 200: return "OK"
        case 202: return "Accepted"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "HTTP \(statusCode)"
        }
    }
}

// MARK: - Incremental HTTP/1.1 Frame Parser

public enum WebhookHTTPParseResult: Sendable, Equatable {
    case incomplete
    case complete(WebhookHTTPRequest)
    case error(statusCode: Int, message: String)
}

/// Incremental TCP-chunk-safe HTTP/1.1 request parser with strict header and body limits.
public struct WebhookHTTPRequestParser: Sendable {
    public static let defaultMaxHeaderBytes = 64 * 1024
    public static let defaultMaxBodyBytes = 1_048_576 // 1 MB

    public let maxHeaderBytes: Int
    public let maxBodyBytes: Int

    private var buffer = Data()

    public init(
        maxHeaderBytes: Int = WebhookHTTPRequestParser.defaultMaxHeaderBytes,
        maxBodyBytes: Int = WebhookHTTPRequestParser.defaultMaxBodyBytes
    ) {
        self.maxHeaderBytes = maxHeaderBytes
        self.maxBodyBytes = maxBodyBytes
    }

    public mutating func append(_ chunk: Data) -> WebhookHTTPParseResult {
        buffer.append(chunk)
        return parse()
    }

    public func parse() -> WebhookHTTPParseResult {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        guard let headerEndRange = buffer.range(of: separator) else {
            if buffer.count > maxHeaderBytes {
                return .error(statusCode: 413, message: "Request headers exceed maximum size")
            }
            return .incomplete
        }

        let headerByteCount = headerEndRange.lowerBound - buffer.startIndex
        if headerByteCount > maxHeaderBytes {
            return .error(statusCode: 413, message: "Request headers exceed maximum size")
        }

        let headerData = buffer[buffer.startIndex..<headerEndRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8)
                ?? String(data: headerData, encoding: .isoLatin1) else {
            return .error(statusCode: 400, message: "Malformed HTTP header encoding")
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .error(statusCode: 400, message: "Empty HTTP request line")
        }

        let requestParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard requestParts.count >= 2 else {
            return .error(statusCode: 400, message: "Malformed HTTP request line")
        }

        let method = String(requestParts[0]).uppercased()
        let rawTarget = String(requestParts[1])

        guard let components = URLComponents(string: "http://127.0.0.1" + (rawTarget.hasPrefix("/") ? rawTarget : "/\(rawTarget)")) else {
            return .error(statusCode: 400, message: "Invalid request target URI")
        }

        let path = components.path
        var queryItems: [String: String] = [:]
        for item in components.queryItems ?? [] {
            queryItems[item.name] = item.value ?? ""
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard !line.isEmpty else { continue }
            guard let colonIndex = line.firstIndex(of: ":") else {
                return .error(statusCode: 400, message: "Malformed HTTP header line")
            }
            let key = String(line[..<colonIndex]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                headers[key] = value
            }
        }

        let bodySlice = buffer[headerEndRange.upperBound...]

        if let transferEncoding = headers["transfer-encoding"]?.lowercased(),
           transferEncoding.contains("chunked") {
            return parseChunkedBody(
                from: Data(bodySlice),
                method: method,
                rawTarget: rawTarget,
                path: path,
                queryItems: queryItems,
                headers: headers
            )
        }

        let expectedBodyLength: Int
        if let rawContentLength = headers["content-length"] {
            guard let parsedLength = Int(rawContentLength), parsedLength >= 0 else {
                return .error(statusCode: 400, message: "Invalid Content-Length header")
            }
            if parsedLength > maxBodyBytes {
                return .error(statusCode: 413, message: "Payload exceeds \(maxBodyBytes) byte limit")
            }
            expectedBodyLength = parsedLength
        } else {
            if bodySlice.count > maxBodyBytes {
                return .error(statusCode: 413, message: "Payload exceeds \(maxBodyBytes) byte limit")
            }
            expectedBodyLength = 0
        }

        if bodySlice.count < expectedBodyLength {
            return .incomplete
        }

        let bodyEnd = bodySlice.index(bodySlice.startIndex, offsetBy: expectedBodyLength)
        let body = Data(bodySlice[bodySlice.startIndex..<bodyEnd])

        return .complete(
            WebhookHTTPRequest(
                method: method,
                rawTarget: rawTarget,
                path: path,
                queryItems: queryItems,
                headers: headers,
                body: body
            )
        )
    }

    private func parseChunkedBody(
        from data: Data,
        method: String,
        rawTarget: String,
        path: String,
        queryItems: [String: String],
        headers: [String: String]
    ) -> WebhookHTTPParseResult {
        let crlf = Data([0x0D, 0x0A])
        var cursor = data.startIndex
        var decoded = Data()

        while true {
            guard let lineEnd = data.range(of: crlf, in: cursor..<data.endIndex) else {
                return .incomplete
            }
            let sizeLineData = data[cursor..<lineEnd.lowerBound]
            guard let sizeLine = String(data: sizeLineData, encoding: .ascii) else {
                return .error(statusCode: 400, message: "Invalid chunk size encoding")
            }
            let hexPart = sizeLine.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                return .error(statusCode: 400, message: "Malformed chunk size")
            }
            cursor = lineEnd.upperBound

            if chunkSize == 0 {
                // Consume trailing CRLF after terminating 0-length chunk
                if data.distance(from: cursor, to: data.endIndex) < 2 {
                    return .incomplete
                }
                return .complete(
                    WebhookHTTPRequest(
                        method: method,
                        rawTarget: rawTarget,
                        path: path,
                        queryItems: queryItems,
                        headers: headers,
                        body: decoded
                    )
                )
            }

            if decoded.count + chunkSize > maxBodyBytes {
                return .error(statusCode: 413, message: "Chunked payload exceeds \(maxBodyBytes) byte limit")
            }

            if data.distance(from: cursor, to: data.endIndex) < chunkSize + 2 {
                return .incomplete
            }

            let chunkEnd = data.index(cursor, offsetBy: chunkSize)
            decoded.append(data[cursor..<chunkEnd])
            let trailerEnd = data.index(chunkEnd, offsetBy: 2)
            guard data[chunkEnd..<trailerEnd] == crlf else {
                return .error(statusCode: 400, message: "Missing CRLF after chunk body")
            }
            cursor = trailerEnd
        }
    }
}

// MARK: - Route Matching & Request Dispatcher

public enum WebhookRouteMatcher: Sendable {
    public static let webhookChatPrefix = "/webhooks/chat/"

    /// Extracts the URL-decoded `sessionId` from `/webhooks/chat/{sessionId}`.
    public static func matchChatSessionId(path: String) -> String? {
        guard path.hasPrefix(webhookChatPrefix) else { return nil }
        let remainder = String(path.dropFirst(webhookChatPrefix.count))
        let trimmed = remainder.hasSuffix("/") ? String(remainder.dropLast()) : remainder
        guard !trimmed.isEmpty, !trimmed.contains("/") else { return nil }
        let decoded = trimmed.removingPercentEncoding ?? trimmed
        return decoded.isEmpty ? nil : ChatThread.extractResourceId(from: decoded)
    }
}

// MARK: - Local Loopback NWListener Server

#if os(macOS) && canImport(Network)
/// Zero-dependency, Swift 6 concurrency-safe local HTTP/1.1 Webhook server backed by `NWListener`.
///
/// Binds strictly to loopback (`127.0.0.1`) so external network hosts cannot reach it directly
/// unless the user explicitly fronts it with a tunnel.
public final class LocalWebhookServer: @unchecked Sendable {
    public typealias RequestHandler = @Sendable (WebhookHTTPRequest) async -> WebhookHTTPResponse
    public typealias StatusHandler = @Sendable (WebhookServerStatus) -> Void

    private let queue = DispatchQueue(label: "ai.multicabot.local-webhook-server", qos: .userInitiated)
    private let maxBodyBytes: Int
    private let connectionTimeoutSeconds: TimeInterval
    private let requestHandler: RequestHandler
    private let onStatusChange: StatusHandler?

    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var boundPort: UInt16?

    public init(
        maxBodyBytes: Int = WebhookHTTPRequestParser.defaultMaxBodyBytes,
        connectionTimeoutSeconds: TimeInterval = 10,
        onStatusChange: StatusHandler? = nil,
        requestHandler: @escaping RequestHandler
    ) {
        self.maxBodyBytes = maxBodyBytes
        self.connectionTimeoutSeconds = connectionTimeoutSeconds
        self.onStatusChange = onStatusChange
        self.requestHandler = requestHandler
    }

    deinit {
        stop()
    }

    /// Starts listening on `127.0.0.1:<port>` (pass `0` to let the OS choose an ephemeral port).
    /// Suspends until the listener reaches `.ready` (returning the actual bound port) or fails.
    @discardableResult
    public func start(port: UInt16) async throws -> UInt16 {
        await stopAndWait(emitStopped: false)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: LocalWebhookServerError.deallocated)
                    return
                }
                self.onStatusChange?(.starting)

                let parameters = NWParameters.tcp
                parameters.allowLocalEndpointReuse = true
                let nwPort: NWEndpoint.Port
                if port == 0 {
                    nwPort = .any
                } else if let explicit = NWEndpoint.Port(rawValue: port) {
                    nwPort = explicit
                } else {
                    let err = LocalWebhookServerError.invalidPort(port)
                    self.onStatusChange?(.failed(err.localizedDescription))
                    continuation.resume(throwing: err)
                    return
                }
                parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)

                let newListener: NWListener
                do {
                    newListener = try NWListener(using: parameters)
                } catch {
                    let wrapped = LocalWebhookServerError.bindFailed(
                        port: port,
                        detail: Self.describeListenerError(error)
                    )
                    self.onStatusChange?(.failed(wrapped.localizedDescription))
                    continuation.resume(throwing: wrapped)
                    return
                }

                let resumeBox = StartContinuationBox(continuation)

                newListener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        let actualPort = newListener.port?.rawValue ?? port
                        self.boundPort = actualPort
                        self.onStatusChange?(.running(port: actualPort))
                        resumeBox.resume(.success(actualPort))
                    case .failed(let error):
                        let wrapped = LocalWebhookServerError.bindFailed(
                            port: port,
                            detail: Self.describeListenerError(error)
                        )
                        self.boundPort = nil
                        self.onStatusChange?(.failed(wrapped.localizedDescription))
                        if self.listener === newListener {
                            self.listener = nil
                        }
                        newListener.cancel()
                        resumeBox.resume(.failure(wrapped))
                    case .cancelled:
                        if self.listener === newListener {
                            self.listener = nil
                            self.boundPort = nil
                        }
                        resumeBox.resume(.failure(LocalWebhookServerError.cancelled))
                    case .waiting(let error):
                        let wrapped = LocalWebhookServerError.bindFailed(
                            port: port,
                            detail: Self.describeListenerError(error)
                        )
                        self.onStatusChange?(.failed(wrapped.localizedDescription))
                        if !resumeBox.isCompleted {
                            newListener.cancel()
                            resumeBox.resume(.failure(wrapped))
                        }
                    case .setup:
                        break
                    @unknown default:
                        break
                    }
                }

                newListener.newConnectionHandler = { [weak self] connection in
                    self?.handleNewConnection(connection)
                }

                self.listener = newListener
                newListener.start(queue: self.queue)
            }
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.stopLocked(emitStopped: true)
        }
    }

    /// Cancels the active `NWListener` and suspends until the OS finishes releasing the socket
    /// (`.cancelled` callback or a short safety timeout), preventing `EADDRINUSE` on immediate restart.
    public func stopAndWait(emitStopped: Bool = true) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                guard let existingListener = self.listener else {
                    self.stopLocked(emitStopped: emitStopped)
                    continuation.resume()
                    return
                }

                let once = VoidContinuationBox(continuation)
                self.listener = nil
                self.boundPort = nil
                for connection in self.activeConnections.values {
                    connection.cancel()
                }
                self.activeConnections.removeAll()

                existingListener.newConnectionHandler = nil
                existingListener.stateUpdateHandler = { [weak self] state in
                    if case .cancelled = state {
                        existingListener.stateUpdateHandler = nil
                        if emitStopped {
                            self?.onStatusChange?(.stopped)
                        }
                        once.resume()
                    }
                }
                existingListener.cancel()

                // Safety timeout so callers never deadlock if Network.framework already cancelled it.
                self.queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    existingListener.stateUpdateHandler = nil
                    if emitStopped, !once.isCompleted {
                        self?.onStatusChange?(.stopped)
                    }
                    once.resume()
                }
            }
        }
    }

    private static func describeListenerError(_ error: Error) -> String {
        if let nwError = error as? NWError {
            switch nwError {
            case .posix(let code):
                if code == .EADDRINUSE {
                    return "端口已被占用（POSIX \(code.rawValue): \(nwError.localizedDescription)）"
                }
                return "POSIX \(code.rawValue): \(nwError.localizedDescription)"
            default:
                return nwError.localizedDescription
            }
        }
        return error.localizedDescription
    }

    public func currentPort() -> UInt16? {
        queue.sync { boundPort }
    }

    private func stopLocked(emitStopped: Bool) {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        boundPort = nil

        for connection in activeConnections.values {
            connection.cancel()
        }
        activeConnections.removeAll()

        if emitStopped {
            onStatusChange?(.stopped)
        }
    }

    private func handleNewConnection(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        activeConnections[key] = connection

        let parserBox = ConnectionSession(
            connection: connection,
            maxBodyBytes: maxBodyBytes
        )

        let timeoutItem = DispatchWorkItem { [weak self] in
            guard let self, self.activeConnections[key] != nil else { return }
            self.sendAndClose(
                WebhookHTTPResponse.json(
                    statusCode: 400,
                    object: ["ok": false, "error": "request_timeout", "message": "Request timed out"]
                ),
                on: connection,
                key: key
            )
        }
        parserBox.timeoutItem = timeoutItem
        queue.asyncAfter(deadline: .now() + connectionTimeoutSeconds, execute: timeoutItem)

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.receiveNextChunk(session: parserBox, key: key)
            case .failed, .cancelled:
                parserBox.timeoutItem?.cancel()
                self.activeConnections.removeValue(forKey: key)
            default:
                break
            }
        }

        connection.start(queue: queue)
    }

    private func receiveNextChunk(session: ConnectionSession, key: ObjectIdentifier) {
        session.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            guard !session.finished else { return }

            if error != nil {
                session.finish()
                self.activeConnections.removeValue(forKey: key)
                session.connection.cancel()
                return
            }

            if let data, !data.isEmpty {
                switch session.parser.append(data) {
                case .complete(let request):
                    session.finish()
                    let handler = self.requestHandler
                    let serverRef = self
                    Task {
                        let response = await handler(request)
                        serverRef.queue.async {
                            serverRef.sendAndClose(response, on: session.connection, key: key)
                        }
                    }
                    return

                case .error(let statusCode, let message):
                    session.finish()
                    self.sendAndClose(
                        WebhookHTTPResponse.json(
                            statusCode: statusCode,
                            object: ["ok": false, "error": "http_parse_error", "message": message]
                        ),
                        on: session.connection,
                        key: key
                    )
                    return

                case .incomplete:
                    break
                }
            }

            if isComplete {
                session.finish()
                self.sendAndClose(
                    WebhookHTTPResponse.json(
                        statusCode: 400,
                        object: ["ok": false, "error": "incomplete_request", "message": "Incomplete HTTP request"]
                    ),
                    on: session.connection,
                    key: key
                )
                return
            }

            self.receiveNextChunk(session: session, key: key)
        }
    }

    private func sendAndClose(
        _ response: WebhookHTTPResponse,
        on connection: NWConnection,
        key: ObjectIdentifier
    ) {
        let payload = response.serialize()
        connection.send(content: payload, isComplete: true, completion: .contentProcessed { [weak self] _ in
            guard let serverRef = self else {
                connection.cancel()
                return
            }
            serverRef.queue.async {
                serverRef.activeConnections.removeValue(forKey: key)
                connection.cancel()
            }
        })
    }

    private final class StartContinuationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<UInt16, Error>?

        init(_ continuation: CheckedContinuation<UInt16, Error>) {
            self.continuation = continuation
        }

        var isCompleted: Bool {
            lock.withLock { continuation == nil }
        }

        func resume(_ result: Result<UInt16, Error>) {
            let pending: CheckedContinuation<UInt16, Error>? = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            pending?.resume(with: result)
        }
    }

    private final class VoidContinuationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?

        init(_ continuation: CheckedContinuation<Void, Never>) {
            self.continuation = continuation
        }

        var isCompleted: Bool {
            lock.withLock { continuation == nil }
        }

        func resume() {
            let pending: CheckedContinuation<Void, Never>? = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            pending?.resume()
        }
    }

    private final class ConnectionSession: @unchecked Sendable {
        let connection: NWConnection
        var parser: WebhookHTTPRequestParser
        var timeoutItem: DispatchWorkItem?
        var finished = false

        init(connection: NWConnection, maxBodyBytes: Int) {
            self.connection = connection
            self.parser = WebhookHTTPRequestParser(maxBodyBytes: maxBodyBytes)
        }

        func finish() {
            finished = true
            timeoutItem?.cancel()
            timeoutItem = nil
        }
    }
}

public enum LocalWebhookServerError: Error, Sendable, LocalizedError, Equatable {
    case invalidPort(UInt16)
    case bindFailed(port: UInt16, detail: String)
    case cancelled
    case deallocated

    public var isAddressInUse: Bool {
        if case .bindFailed(_, let detail) = self {
            return detail.contains("POSIX 48")
                || detail.localizedCaseInsensitiveContains("Address already in use")
                || detail.contains("端口已被占用")
        }
        return false
    }

    public var errorDescription: String? {
        switch self {
        case .invalidPort(let port):
            return "无效端口：\(port)"
        case .bindFailed(let port, let detail):
            let endpoint = port == 0 ? "127.0.0.1" : "127.0.0.1:\(port)"
            return "无法监听 \(endpoint)：\(detail)"
        case .cancelled:
            return "Webhook 服务已停止"
        case .deallocated:
            return "Webhook 服务已释放"
        }
    }
}
#endif
