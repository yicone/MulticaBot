import Foundation
import Security

/// Global configuration for the local loopback HTTP Webhook receiver (macOS).
public struct WebhookReceiverSettings: Codable, Sendable, Equatable, Hashable {
    public static let defaultHost = "127.0.0.1"
    public static let defaultPort: UInt16 = 18765
    public static let minPort: UInt16 = 1024
    public static let maxPort: UInt16 = 65535

    public var isEnabled: Bool
    public var port: UInt16

    public init(
        isEnabled: Bool = true,
        port: UInt16 = WebhookReceiverSettings.defaultPort
    ) {
        self.isEnabled = isEnabled
        self.port = Self.clampedPort(port)
    }

    public var baseURLString: String {
        "http://\(Self.defaultHost):\(port)"
    }

    public var endpointTemplateURLString: String {
        "\(baseURLString)/webhooks/chat/{session_id}"
    }

    public static func clampedPort(_ port: UInt16) -> UInt16 {
        max(minPort, min(maxPort, port))
    }

    public static func validatedPort(from raw: String) -> UInt16? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), value >= Int(minPort), value <= Int(maxPort) else {
            return nil
        }
        return UInt16(value)
    }
}

/// Live runtime status of the local HTTP Webhook receiver.
public enum WebhookServerStatus: Sendable, Equatable, Hashable {
    case stopped
    case starting
    case running(port: UInt16)
    case failed(String)

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    public var runningPort: UInt16? {
        if case .running(let port) = self { return port }
        return nil
    }

    public var errorMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }

    public var localizedLabel: String {
        switch self {
        case .stopped:
            return "已停止"
        case .starting:
            return "启动中"
        case .running(let port):
            return "监听中 (:\(port))"
        case .failed:
            return "异常"
        }
    }
}

/// One recorded webhook trigger attempt (bounded per session).
public struct WebhookTriggerRecord: Identifiable, Codable, Sendable, Hashable {
    public let id: UUID
    public let timestamp: Date
    public let source: String
    public let eventType: String?
    public let statusCode: Int
    public let succeeded: Bool
    public let summary: String
    public let errorMessage: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        source: String,
        eventType: String? = nil,
        statusCode: Int,
        succeeded: Bool,
        summary: String,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.source = source
        self.eventType = eventType
        self.statusCode = statusCode
        self.succeeded = succeeded
        self.summary = summary
        self.errorMessage = errorMessage
    }

    public var isRejected: Bool {
        !succeeded && (statusCode == 403 || statusCode == 503)
    }

    public var outcomeLabel: String {
        if succeeded {
            return "已成功"
        }
        switch statusCode {
        case 401:
            return "鉴权失败"
        case 403, 503:
            return "已拒绝"
        default:
            return "失败"
        }
    }
}

/// Persistent per-Direct-Chat-session webhook configuration.
public struct SessionWebhookConfig: Identifiable, Codable, Sendable, Hashable {
    public static let maxRecentTriggers = 20

    public var id: String { sessionId }
    public let sessionId: String
    public let threadId: String
    public var enabled: Bool
    public var token: String
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var recentTriggers: [WebhookTriggerRecord]

    public init(
        sessionId: String,
        threadId: String? = nil,
        enabled: Bool = false,
        token: String = WebhookTokenGenerator.generateToken(),
        title: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        recentTriggers: [WebhookTriggerRecord] = []
    ) {
        let normalizedSessionId = ChatThread.extractResourceId(from: sessionId)
        self.sessionId = normalizedSessionId
        self.threadId = threadId ?? ChatThread.directChatThreadId(sessionId: normalizedSessionId)
        self.enabled = enabled
        self.token = token
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.recentTriggers = Array(recentTriggers.prefix(Self.maxRecentTriggers))
    }

    public var endpointPath: String {
        let encoded = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        return "/webhooks/chat/\(encoded)"
    }

    public func endpointURL(port: UInt16, host: String = WebhookReceiverSettings.defaultHost) -> String {
        "http://\(host):\(port)\(endpointPath)"
    }

    public func endpointURLWithQueryToken(
        port: UInt16,
        host: String = WebhookReceiverSettings.defaultHost
    ) -> String {
        let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        return "\(endpointURL(port: port, host: host))?token=\(encodedToken)"
    }

    public func curlSnippet(
        port: UInt16,
        host: String = WebhookReceiverSettings.defaultHost,
        useQueryToken: Bool = false
    ) -> String {
        if useQueryToken {
            let url = endpointURLWithQueryToken(port: port, host: host)
            return """
            curl -X POST "\(url)" \\
              -H "Content-Type: application/json" \\
              -d '{"source":"Custom","event":"ping","message":"请检查最新构建状态"}'
            """
        } else {
            let url = endpointURL(port: port, host: host)
            return """
            curl -X POST "\(url)" \\
              -H "Authorization: Bearer \(token)" \\
              -H "Content-Type: application/json" \\
              -d '{"source":"Custom","event":"ping","message":"请检查最新构建状态"}'
            """
        }
    }

    public var maskedToken: String {
        guard token.count > 12 else { return String(repeating: "•", count: max(6, token.count)) }
        let prefix = token.prefix(8)
        let suffix = token.suffix(4)
        return "\(prefix)••••••••\(suffix)"
    }

    public mutating func appendTrigger(_ record: WebhookTriggerRecord) {
        recentTriggers.insert(record, at: 0)
        if recentTriggers.count > Self.maxRecentTriggers {
            recentTriggers.removeSubrange(Self.maxRecentTriggers...)
        }
        updatedAt = Date()
    }
}

/// Outcome of triggering a sample test payload from the UI.
public struct WebhookTestTriggerResult: Sendable, Equatable {
    public let succeeded: Bool
    public let statusCode: Int
    public let message: String
    public let deliveredViaHTTP: Bool

    public init(
        succeeded: Bool,
        statusCode: Int,
        message: String,
        deliveredViaHTTP: Bool
    ) {
        self.succeeded = succeeded
        self.statusCode = statusCode
        self.message = message
        self.deliveredViaHTTP = deliveredViaHTTP
    }
}

/// Cryptographically random token generator and constant-time verifier.
public enum WebhookTokenGenerator: Sendable {
    public static let tokenPrefix = "whk_"

    public static func generateToken(byteCount: Int = 24) -> String {
        let count = max(16, byteCount)
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status == errSecSuccess {
            let hex = bytes.map { String(format: "%02x", $0) }.joined()
            return tokenPrefix + hex
        }
        let fallback = (UUID().uuidString + UUID().uuidString)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        return tokenPrefix + fallback
    }

    /// Compares two secret tokens in constant time over UTF-8 bytes when lengths match.
    public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard !left.isEmpty, left.count == right.count else { return false }
        var diff: UInt8 = 0
        for index in left.indices {
            diff |= left[index] ^ right[index]
        }
        return diff == 0
    }
}
