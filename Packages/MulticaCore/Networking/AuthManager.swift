import Foundation

public enum AuthError: Error, Sendable, Equatable {
    case tokenNotFound
    case storageFailure(String)
    case notImplemented
}

public protocol AuthTokenStoring: Sendable {
    func saveToken(_ token: String, for accountKey: String) async throws
    func loadToken(for accountKey: String) async throws -> String?
    func deleteToken(for accountKey: String) async throws
}

/// In-memory token store for SwiftUI previews, local mock runs, and unit tests.
public actor InMemoryAuthTokenStore: AuthTokenStoring {
    private var tokens: [String: String] = [:]

    public init(initialTokens: [String: String] = [:]) {
        self.tokens = initialTokens
    }

    public func saveToken(_ token: String, for accountKey: String) async throws {
        tokens[accountKey] = token
    }

    public func loadToken(for accountKey: String) async throws -> String? {
        tokens[accountKey]
    }

    public func deleteToken(for accountKey: String) async throws {
        tokens.removeValue(forKey: accountKey)
    }
}

/// Keychain-backed credential manager placeholder (AGENTS.md §3.4).
///
/// TODO: Step 2 - Implement `SecItemAdd` / `SecItemCopyMatching` / `SecItemDelete`
/// under `#if canImport(Security)` with shared App Group Keychain access for iOS
/// widgets, Live Activities, and macOS MenuBarExtra.
public final class KeychainAuthManager: AuthTokenStoring, Sendable {
    public let service: String

    public init(service: String = "dev.multica.bot") {
        self.service = service
    }

    public func saveToken(_ token: String, for accountKey: String) async throws {
        _ = (token, accountKey)
        throw AuthError.notImplemented
    }

    public func loadToken(for accountKey: String) async throws -> String? {
        _ = accountKey
        throw AuthError.notImplemented
    }

    public func deleteToken(for accountKey: String) async throws {
        _ = accountKey
        throw AuthError.notImplemented
    }
}
