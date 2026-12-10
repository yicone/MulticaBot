import Foundation
import Observation

// MARK: - Persistent Storage Abstraction

public protocol WebhookConfigStoring: Sendable {
    func loadSettings() -> WebhookReceiverSettings
    func saveSettings(_ settings: WebhookReceiverSettings)
    func loadSessionConfigs() -> [String: SessionWebhookConfig]
    func saveSessionConfigs(_ configs: [String: SessionWebhookConfig])
}

/// In-memory persistence for unit tests and previews.
public final class InMemoryWebhookConfigStore: WebhookConfigStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var settings: WebhookReceiverSettings
    private var configs: [String: SessionWebhookConfig]

    public init(
        settings: WebhookReceiverSettings = WebhookReceiverSettings(),
        configs: [String: SessionWebhookConfig] = [:]
    ) {
        self.settings = settings
        self.configs = configs
    }

    public func loadSettings() -> WebhookReceiverSettings {
        lock.withLock { settings }
    }

    public func saveSettings(_ settings: WebhookReceiverSettings) {
        lock.withLock { self.settings = settings }
    }

    public func loadSessionConfigs() -> [String: SessionWebhookConfig] {
        lock.withLock { configs }
    }

    public func saveSessionConfigs(_ configs: [String: SessionWebhookConfig]) {
        lock.withLock { self.configs = configs }
    }
}

/// Persists receiver settings in `UserDefaults` and per-session webhook configs (including tokens
/// and bounded recent trigger history) as an owner-only (`0600`) JSON file in Application Support
/// (or custom directory for testing).
public final class PersistentWebhookConfigStore: WebhookConfigStoring, @unchecked Sendable {
    private let suiteName: String?
    private let settingsKey: String
    private let configFileURL: URL
    private let lock = NSLock()

    public init(
        suiteName: String? = nil,
        settingsKey: String = "multicabot.webhook.receiverSettings.v1",
        directoryURL: URL? = nil,
        fileName: String = "session-webhooks.json"
    ) {
        self.suiteName = suiteName
        self.settingsKey = settingsKey
        let baseDir: URL
        if let directoryURL {
            baseDir = directoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            baseDir = appSupport.appendingPathComponent("MulticaBot", isDirectory: true)
        }
        self.configFileURL = baseDir.appendingPathComponent(fileName, isDirectory: false)
    }

    private func defaults() -> UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }

    public func loadSettings() -> WebhookReceiverSettings {
        lock.withLock {
            guard let data = defaults().data(forKey: settingsKey),
                  let decoded = try? JSONDecoder().decode(WebhookReceiverSettings.self, from: data) else {
                return WebhookReceiverSettings()
            }
            return decoded
        }
    }

    public func saveSettings(_ settings: WebhookReceiverSettings) {
        lock.withLock {
            guard let data = try? JSONEncoder().encode(settings) else { return }
            defaults().set(data, forKey: settingsKey)
        }
    }

    public func loadSessionConfigs() -> [String: SessionWebhookConfig] {
        lock.withLock {
            guard let data = try? Data(contentsOf: configFileURL),
                  let decoded = try? JSONDecoder().decode([String: SessionWebhookConfig].self, from: data) else {
                return [:]
            }
            return decoded
        }
    }

    public func saveSessionConfigs(_ configs: [String: SessionWebhookConfig]) {
        lock.withLock {
            let directory = configFileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(configs) else { return }
            try? data.write(to: configFileURL, options: [.atomic])
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: configFileURL.path
            )
        }
    }
}

// MARK: - Observable Webhook Store & Dispatcher

/// Manages per-session webhook configs, receiver settings, trigger history,
/// HTTP request verification/dispatch, and (on macOS) the local `NWListener` HTTP server.
@MainActor
@Observable
public final class WebhookStore {
    public private(set) var receiverSettings: WebhookReceiverSettings
    public private(set) var configsBySessionId: [String: SessionWebhookConfig]
    public private(set) var serverStatus: WebhookServerStatus = .stopped
    public private(set) var lastServerError: String?

    /// Invoked on `@MainActor` when a verified webhook payload should wake a Direct Chat Agent.
    /// Parameters: `(threadId, formattedPrompt)`.
    public var onWakeupAgent: (@MainActor (String, String) async -> Void)?

    @ObservationIgnored
    private let persistence: any WebhookConfigStoring
    @ObservationIgnored
    private let allowsLocalServer: Bool
    #if os(macOS) && canImport(Network)
    @ObservationIgnored
    private var server: LocalWebhookServer?
    @ObservationIgnored
    private var activeServerID: UUID?
    @ObservationIgnored
    private var serverLifecycleTask: Task<Void, Never>?
    #endif

    public init(
        persistence: any WebhookConfigStoring = PersistentWebhookConfigStore(),
        allowsLocalServer: Bool? = nil
    ) {
        self.persistence = persistence
        #if os(macOS)
        self.allowsLocalServer = allowsLocalServer ?? true
        #else
        self.allowsLocalServer = allowsLocalServer ?? false
        #endif
        self.receiverSettings = persistence.loadSettings()
        self.configsBySessionId = persistence.loadSessionConfigs()
    }

    // MARK: - Per-Session Config CRUD

    public func sessionId(for thread: ChatThread) -> String {
        ChatThread.extractResourceId(from: thread.id)
    }

    public func config(forSessionId rawSessionId: String) -> SessionWebhookConfig? {
        let key = ChatThread.extractResourceId(from: rawSessionId)
        return configsBySessionId[key]
    }

    public func config(for thread: ChatThread) -> SessionWebhookConfig? {
        config(forSessionId: thread.id)
    }

    /// Returns existing webhook config for `thread` or creates and persists a disabled default
    /// config with a fresh cryptographically random token.
    @discardableResult
    public func ensureConfig(for thread: ChatThread) -> SessionWebhookConfig {
        let key = sessionId(for: thread)
        if var existing = configsBySessionId[key] {
            if !thread.title.isEmpty && existing.title != thread.title {
                existing.title = thread.title
                configsBySessionId[key] = existing
                persistence.saveSessionConfigs(configsBySessionId)
            }
            return existing
        }
        let created = SessionWebhookConfig(
            sessionId: key,
            threadId: thread.id,
            enabled: false,
            token: WebhookTokenGenerator.generateToken(),
            title: thread.title
        )
        configsBySessionId[key] = created
        persistence.saveSessionConfigs(configsBySessionId)
        return created
    }

    public func isSessionEnabled(_ thread: ChatThread) -> Bool {
        config(for: thread)?.enabled == true
    }

    public var enabledSessionCount: Int {
        configsBySessionId.values.filter(\.enabled).count
    }

    @discardableResult
    public func setSessionEnabled(_ enabled: Bool, for thread: ChatThread) -> SessionWebhookConfig {
        var cfg = ensureConfig(for: thread)
        cfg.enabled = enabled
        cfg.updatedAt = Date()
        configsBySessionId[cfg.sessionId] = cfg
        persistence.saveSessionConfigs(configsBySessionId)
        return cfg
    }

    @discardableResult
    public func resetToken(for thread: ChatThread) -> SessionWebhookConfig {
        var cfg = ensureConfig(for: thread)
        cfg.token = WebhookTokenGenerator.generateToken()
        cfg.updatedAt = Date()
        configsBySessionId[cfg.sessionId] = cfg
        persistence.saveSessionConfigs(configsBySessionId)
        return cfg
    }

    public func clearTriggerHistory(for thread: ChatThread) {
        let key = sessionId(for: thread)
        guard var cfg = configsBySessionId[key] else { return }
        cfg.recentTriggers = []
        cfg.updatedAt = Date()
        configsBySessionId[key] = cfg
        persistence.saveSessionConfigs(configsBySessionId)
    }

    public func recordTrigger(_ record: WebhookTriggerRecord, forSessionId rawSessionId: String) {
        let key = ChatThread.extractResourceId(from: rawSessionId)
        guard var cfg = configsBySessionId[key] else { return }
        cfg.appendTrigger(record)
        configsBySessionId[key] = cfg
        persistence.saveSessionConfigs(configsBySessionId)
    }

    // MARK: - Receiver Settings & Local Server Lifecycle

    public var activePort: UInt16 {
        serverStatus.runningPort ?? receiverSettings.port
    }

    public var isLocalServerSupported: Bool {
        allowsLocalServer
    }

    public func setReceiverEnabled(_ enabled: Bool) {
        receiverSettings.isEnabled = enabled
        persistence.saveSettings(receiverSettings)
        if enabled {
            startServerIfEnabled()
        } else {
            stopServer()
        }
    }

    public func setReceiverPort(_ port: UInt16) {
        let clamped = WebhookReceiverSettings.clampedPort(port)
        guard clamped != receiverSettings.port else { return }
        receiverSettings.port = clamped
        persistence.saveSettings(receiverSettings)
        if receiverSettings.isEnabled {
            restartServer()
        }
    }

    public func startServerIfEnabled() {
        guard allowsLocalServer else {
            serverStatus = .stopped
            return
        }
        guard receiverSettings.isEnabled else {
            stopServer()
            return
        }
        #if os(macOS) && canImport(Network)
        if case .running(let runningPort) = serverStatus, runningPort == receiverSettings.port, server != nil {
            return
        }
        if case .starting = serverStatus, serverLifecycleTask != nil {
            return
        }
        #endif
        startServer(on: receiverSettings.port)
    }

    public func restartServer() {
        guard allowsLocalServer, receiverSettings.isEnabled else {
            stopServer()
            return
        }
        startServer(on: receiverSettings.port)
    }

    public func stopServer() {
        #if os(macOS) && canImport(Network)
        serverLifecycleTask?.cancel()
        serverLifecycleTask = nil
        activeServerID = nil
        server?.stop()
        server = nil
        #endif
        serverStatus = .stopped
        lastServerError = nil
    }

    /// Starts the local loopback server on `port` (pass `0` in tests for an OS-assigned ephemeral port)
    /// and awaits bind readiness. Waits for any previous `NWListener` to finish releasing the socket
    /// before binding, avoiding spurious `EADDRINUSE` errors on restart.
    @discardableResult
    public func startServerAndWait(port: UInt16? = nil) async throws -> UInt16 {
        #if os(macOS) && canImport(Network)
        let targetPort = port ?? receiverSettings.port
        return try await performStartServerAndWait(port: targetPort, cancelExistingLifecycleTask: true)
        #else
        _ = port
        throw NSError(domain: "MulticaBot.Webhook", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "本机 HTTP Webhook 监听仅在 macOS 桌面端运行"
        ])
        #endif
    }

    #if os(macOS) && canImport(Network)
    private func performStartServerAndWait(
        port targetPort: UInt16,
        cancelExistingLifecycleTask: Bool
    ) async throws -> UInt16 {
        if cancelExistingLifecycleTask {
            serverLifecycleTask?.cancel()
            serverLifecycleTask = nil
        }

        let previousServer = server
        server = nil
        activeServerID = nil
        serverStatus = .starting
        lastServerError = nil

        if let previousServer {
            await previousServer.stopAndWait(emitStopped: false)
        }

        try Task.checkCancellation()

        let maxAttempts = 2
        var lastError: Error?

        for attempt in 0..<maxAttempts {
            let serverID = UUID()
            let newServer = makeLocalWebhookServer(id: serverID)
            self.activeServerID = serverID
            self.server = newServer
            do {
                let bound = try await newServer.start(port: targetPort)
                guard self.activeServerID == serverID else {
                    await newServer.stopAndWait(emitStopped: false)
                    throw LocalWebhookServerError.cancelled
                }
                serverStatus = .running(port: bound)
                lastServerError = nil
                return bound
            } catch {
                await newServer.stopAndWait(emitStopped: false)
                if self.activeServerID == serverID {
                    self.activeServerID = nil
                    self.server = nil
                }
                lastError = error
                let shouldRetry = attempt + 1 < maxAttempts
                    && (error as? LocalWebhookServerError)?.isAddressInUse == true
                    && !Task.isCancelled
                if shouldRetry {
                    try? await Task.sleep(for: .milliseconds(120))
                    try Task.checkCancellation()
                    serverStatus = .starting
                    lastServerError = nil
                    continue
                }
                if !Task.isCancelled {
                    serverStatus = .failed(error.localizedDescription)
                    lastServerError = error.localizedDescription
                }
                throw error
            }
        }

        let fallback = lastError ?? LocalWebhookServerError.cancelled
        serverStatus = .failed(fallback.localizedDescription)
        lastServerError = fallback.localizedDescription
        throw fallback
    }

    private func makeLocalWebhookServer(id serverID: UUID) -> LocalWebhookServer {
        LocalWebhookServer(
            onStatusChange: { [weak self] status in
                Task { @MainActor [weak self] in
                    guard let self, self.activeServerID == serverID else { return }
                    self.serverStatus = status
                    if case .failed(let message) = status {
                        self.lastServerError = message
                    } else if case .running = status {
                        self.lastServerError = nil
                    }
                }
            },
            requestHandler: { [weak self] request in
                guard let self else {
                    return WebhookHTTPResponse.json(
                        statusCode: 500,
                        object: ["ok": false, "error": "server_unavailable"]
                    )
                }
                return await self.handleIncomingHTTPRequest(request)
            }
        )
    }
    #endif

    private func startServer(on port: UInt16) {
        #if os(macOS) && canImport(Network)
        serverLifecycleTask?.cancel()
        serverStatus = .starting
        lastServerError = nil
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.performStartServerAndWait(port: port, cancelExistingLifecycleTask: false)
        }
        serverLifecycleTask = task
        #else
        _ = port
        #endif
    }

    // MARK: - HTTP Request Verification & Dispatch

    /// Handles a parsed HTTP/1.1 request against the per-session webhook registry.
    public func handleIncomingHTTPRequest(_ request: WebhookHTTPRequest) async -> WebhookHTTPResponse {
        if request.path == "/health" {
            guard request.method == "GET" else {
                return WebhookHTTPResponse.json(
                    statusCode: 405,
                    extraHeaders: ["Allow": "GET"],
                    object: ["ok": false, "error": "method_not_allowed"]
                )
            }
            return WebhookHTTPResponse.json(
                statusCode: 200,
                object: [
                    "ok": true,
                    "service": "multicabot-webhook",
                    "enabled_sessions": enabledSessionCount,
                ]
            )
        }

        guard let sessionId = WebhookRouteMatcher.matchChatSessionId(path: request.path) else {
            return WebhookHTTPResponse.json(
                statusCode: 404,
                object: ["ok": false, "error": "not_found", "message": "Endpoint must be POST /webhooks/chat/{session_id}"]
            )
        }

        guard request.method == "POST" else {
            return WebhookHTTPResponse.json(
                statusCode: 405,
                extraHeaders: ["Allow": "POST"],
                object: ["ok": false, "error": "method_not_allowed", "message": "Only POST is supported"]
            )
        }

        guard receiverSettings.isEnabled else {
            if configsBySessionId[sessionId] != nil {
                recordTrigger(
                    WebhookTriggerRecord(
                        source: "Webhook",
                        eventType: nil,
                        statusCode: 503,
                        succeeded: false,
                        summary: "本机 Webhook 接收器已关闭，已拒绝请求",
                        errorMessage: "Receiver disabled"
                    ),
                    forSessionId: sessionId
                )
            }
            return WebhookHTTPResponse.json(
                statusCode: 503,
                object: ["ok": false, "error": "receiver_disabled", "message": "Webhook receiver is disabled"]
            )
        }

        guard let config = configsBySessionId[sessionId] else {
            return WebhookHTTPResponse.json(
                statusCode: 404,
                object: ["ok": false, "error": "session_not_found", "message": "No webhook configured for session"]
            )
        }

        guard config.enabled else {
            recordTrigger(
                WebhookTriggerRecord(
                    source: "Webhook",
                    eventType: nil,
                    statusCode: 403,
                    succeeded: false,
                    summary: "会话 Webhook 未启用，已拒绝请求",
                    errorMessage: "Webhook disabled"
                ),
                forSessionId: sessionId
            )
            return WebhookHTTPResponse.json(
                statusCode: 403,
                object: ["ok": false, "error": "webhook_disabled", "message": "Webhook is disabled for this session"]
            )
        }

        guard let providedToken = request.bearerOrQueryToken,
              WebhookTokenGenerator.constantTimeEqual(providedToken, config.token) else {
            recordTrigger(
                WebhookTriggerRecord(
                    source: "Auth",
                    eventType: nil,
                    statusCode: 401,
                    succeeded: false,
                    summary: "鉴权失败（Bearer Token 或 ?token= 无效）",
                    errorMessage: "Unauthorized"
                ),
                forSessionId: sessionId
            )
            return WebhookHTTPResponse.json(
                statusCode: 401,
                extraHeaders: ["WWW-Authenticate": "Bearer realm=\"MulticaBot\""],
                object: ["ok": false, "error": "unauthorized", "message": "Invalid or missing webhook token"]
            )
        }

        let parsed: ParsedWebhookPayload
        do {
            parsed = try WebhookPayloadParser.parse(body: request.body, headers: request.headers)
        } catch {
            recordTrigger(
                WebhookTriggerRecord(
                    source: "Webhook",
                    eventType: nil,
                    statusCode: 400,
                    succeeded: false,
                    summary: error.localizedDescription,
                    errorMessage: error.localizedDescription
                ),
                forSessionId: sessionId
            )
            return WebhookHTTPResponse.json(
                statusCode: 400,
                object: ["ok": false, "error": "invalid_payload", "message": error.localizedDescription]
            )
        }

        let formattedPrompt = WebhookEnvelope.formatPrompt(from: parsed)
        let targetThreadId = config.threadId

        recordTrigger(
            WebhookTriggerRecord(
                source: parsed.source,
                eventType: parsed.eventType,
                statusCode: 202,
                succeeded: true,
                summary: parsed.summary
            ),
            forSessionId: sessionId
        )

        if let wakeupHandler = onWakeupAgent {
            Task { @MainActor in
                await wakeupHandler(targetThreadId, formattedPrompt)
            }
        }

        return WebhookHTTPResponse.json(
            statusCode: 202,
            object: [
                "ok": true,
                "status": "accepted",
                "session_id": sessionId,
                "source": parsed.source,
                "summary": parsed.summary,
            ]
        )
    }

    // MARK: - Sample Test Dispatch

    /// Sends a realistic sample webhook payload for `thread`.
    /// Requires the session's webhook toggle to be enabled (`cfg.enabled == true`).
    /// When the local HTTP loopback server is running, performs a real
    /// `POST http://127.0.0.1:<port>/webhooks/chat/<sessionId>` request end-to-end;
    /// otherwise (e.g. iOS or receiver stopped) exercises the identical parser + prompt envelope + wakeup pipeline.
    @discardableResult
    public func sendTestSamplePayload(for thread: ChatThread) async -> WebhookTestTriggerResult {
        let cfg = ensureConfig(for: thread)
        guard cfg.enabled else {
            return WebhookTestTriggerResult(
                succeeded: false,
                statusCode: 403,
                message: "当前会话 Webhook 触发器已关闭，请先开启 Webhook 触发器开关后再测试。",
                deliveredViaHTTP: false
            )
        }

        let sampleObject: [String: Any] = [
            "source": "MulticaBot Test",
            "event": "webhook.test",
            "title": "Webhook 连通性测试",
            "message": "这是一条测试 Webhook 负载，用于验证「\(thread.title)」会话的接收与唤醒链路。",
            "session_id": cfg.sessionId,
            "timestamp": ISO8601DateFormatter().string(from: Date()),
        ]
        let bodyData = (try? JSONSerialization.data(
            withJSONObject: sampleObject,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )) ?? Data("{\"message\":\"Webhook test\"}".utf8)

        if allowsLocalServer, let runningPort = serverStatus.runningPort,
           let url = URL(string: cfg.endpointURL(port: runningPort)) {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 5
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(cfg.token)", forHTTPHeaderField: "Authorization")
            request.httpBody = bodyData

            do {
                let (_, response) = try await URLSession.shared.data(for: request)
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 500
                let ok = (200...299).contains(statusCode)
                return WebhookTestTriggerResult(
                    succeeded: ok,
                    statusCode: statusCode,
                    message: ok
                        ? "已通过本机 HTTP (127.0.0.1:\(runningPort)) 触发并唤醒 Agent（HTTP \(statusCode)）"
                        : "本机 HTTP 返回状态码 \(statusCode)",
                    deliveredViaHTTP: true
                )
            } catch {
                return WebhookTestTriggerResult(
                    succeeded: false,
                    statusCode: 0,
                    message: "本机 HTTP 测试请求失败：\(error.localizedDescription)",
                    deliveredViaHTTP: true
                )
            }
        }

        // Fallback direct pipeline simulation (used on iOS or when local receiver is stopped while session toggle is enabled)
        do {
            let parsed = try WebhookPayloadParser.parse(body: bodyData, headers: ["content-type": "application/json"])
            let formattedPrompt = WebhookEnvelope.formatPrompt(from: parsed)
            recordTrigger(
                WebhookTriggerRecord(
                    source: parsed.source,
                    eventType: parsed.eventType,
                    statusCode: 202,
                    succeeded: true,
                    summary: "[模拟触发] \(parsed.summary)"
                ),
                forSessionId: cfg.sessionId
            )
            if let wakeupHandler = onWakeupAgent {
                Task { @MainActor in
                    await wakeupHandler(cfg.threadId, formattedPrompt)
                }
            }
            return WebhookTestTriggerResult(
                succeeded: true,
                statusCode: 202,
                message: allowsLocalServer
                    ? "已通过模拟管线注入测试负载（开启本机接收器后可走真实 HTTP 链路）"
                    : "已通过模拟管线注入测试负载（真实 HTTP 监听仅在 macOS 本机运行）",
                deliveredViaHTTP: false
            )
        } catch {
            return WebhookTestTriggerResult(
                succeeded: false,
                statusCode: 400,
                message: error.localizedDescription,
                deliveredViaHTTP: false
            )
        }
    }
}
