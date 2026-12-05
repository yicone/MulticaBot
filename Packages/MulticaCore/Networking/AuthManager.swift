import Foundation
#if canImport(Security)
import Security
#endif

public enum AuthError: Error, Sendable, Equatable, LocalizedError {
    case tokenNotFound
    case profileNotFound(UUID)
    case emptyToken
    case storageFailure(String)
    case keychainError(status: Int32, operation: String)
    case notImplemented

    public var errorDescription: String? {
        switch self {
        case .tokenNotFound:
            return "API token not found for the selected server profile."
        case .profileNotFound(let id):
            return "Server profile \(id.uuidString) was not found."
        case .emptyToken:
            return "API token cannot be empty."
        case .storageFailure(let message):
            return "Credential storage failure: \(message)"
        case .keychainError(let status, let operation):
            return "Keychain \(operation) failed with OSStatus \(status)."
        case .notImplemented:
            return "Auth operation is not implemented."
        }
    }
}

public protocol AuthTokenStoring: Sendable {
    func saveToken(_ token: String, for accountKey: String) async throws
    func loadToken(for accountKey: String) async throws -> String?
    func deleteToken(for accountKey: String) async throws
}

public protocol ProfileMetadataStoring: Sendable {
    func loadProfiles() async throws -> [ServerProfile]
    func saveProfiles(_ profiles: [ServerProfile]) async throws
    func loadActiveProfileId() async throws -> UUID?
    func saveActiveProfileId(_ id: UUID?) async throws
}

public protocol AuthManaging: Sendable {
    func listProfiles() async -> [ServerProfile]
    func activeProfile() async -> ServerProfile?
    func activeProfileWithToken() async throws -> ServerProfile?
    func upsertProfile(_ profile: ServerProfile, token: String?) async throws -> ServerProfile
    func selectActiveProfile(id: UUID) async throws -> ServerProfile
    func removeProfile(id: UUID) async throws
    func token(for profileId: UUID) async throws -> String?
    func updateToken(_ token: String, for profileId: UUID) async throws
    func deleteToken(for profileId: UUID) async throws
    func githubToken() async throws -> String?
    func saveGitHubToken(_ token: String) async throws
    func deleteGitHubToken() async throws
}

public extension AuthManaging {
    func githubToken() async throws -> String? { nil }
    func saveGitHubToken(_ token: String) async throws {
        _ = token
        throw AuthError.notImplemented
    }
    func deleteGitHubToken() async throws {}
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

/// In-memory server profile metadata store for tests and previews.
public actor InMemoryProfileStore: ProfileMetadataStoring {
    private var profiles: [ServerProfile]
    private var activeProfileId: UUID?

    public init(
        initialProfiles: [ServerProfile] = [],
        activeProfileId: UUID? = nil
    ) {
        self.profiles = initialProfiles
        self.activeProfileId = activeProfileId ?? initialProfiles.first?.id
    }

    public func loadProfiles() async throws -> [ServerProfile] {
        profiles
    }

    public func saveProfiles(_ profiles: [ServerProfile]) async throws {
        self.profiles = profiles
    }

    public func loadActiveProfileId() async throws -> UUID? {
        activeProfileId
    }

    public func saveActiveProfileId(_ id: UUID?) async throws {
        self.activeProfileId = id
    }
}

/// Persists non-secret `ServerProfile` metadata in `UserDefaults`.
///
/// `ServerProfile`'s `Codable` conformance excludes `apiToken`, ensuring credentials
/// are never written to `UserDefaults`.
public actor UserDefaultsProfileStore: ProfileMetadataStoring {
    private let suiteName: String?
    private let profilesKey: String
    private let activeProfileKey: String

    public init(
        suiteName: String? = nil,
        profilesKey: String = "dev.multica.bot.serverProfiles",
        activeProfileKey: String = "dev.multica.bot.activeServerProfileId"
    ) {
        self.suiteName = suiteName
        self.profilesKey = profilesKey
        self.activeProfileKey = activeProfileKey
    }

    public func loadProfiles() async throws -> [ServerProfile] {
        let defaults = resolvedDefaults()
        guard let data = defaults.data(forKey: profilesKey) else {
            return []
        }
        do {
            return try JSONDecoder().decode([ServerProfile].self, from: data)
        } catch {
            throw AuthError.storageFailure("Failed to decode stored server profiles: \(error.localizedDescription)")
        }
    }

    public func saveProfiles(_ profiles: [ServerProfile]) async throws {
        let defaults = resolvedDefaults()
        do {
            let data = try JSONEncoder().encode(profiles)
            defaults.set(data, forKey: profilesKey)
        } catch {
            throw AuthError.storageFailure("Failed to encode server profiles: \(error.localizedDescription)")
        }
    }

    public func loadActiveProfileId() async throws -> UUID? {
        let defaults = resolvedDefaults()
        guard let raw = defaults.string(forKey: activeProfileKey) else {
            return nil
        }
        return UUID(uuidString: raw)
    }

    public func saveActiveProfileId(_ id: UUID?) async throws {
        let defaults = resolvedDefaults()
        if let id {
            defaults.set(id.uuidString, forKey: activeProfileKey)
        } else {
            defaults.removeObject(forKey: activeProfileKey)
        }
    }

    private func resolvedDefaults() -> UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }
}

/// Keychain-backed credential manager compatible with iOS 17+ and macOS 14+ under Swift 6.
public final class KeychainAuthManager: AuthTokenStoring, Sendable {
    public let service: String
    public let accessGroup: String?
    public let useDataProtectionKeychain: Bool

    public init(
        service: String = "dev.multica.bot",
        accessGroup: String? = nil,
        useDataProtectionKeychain: Bool = false
    ) {
        self.service = service
        self.accessGroup = accessGroup
        self.useDataProtectionKeychain = useDataProtectionKeychain
    }

    public func saveToken(_ token: String, for accountKey: String) async throws {
        #if canImport(Security)
        guard !token.isEmpty else {
            throw AuthError.emptyToken
        }
        guard let data = token.data(using: .utf8) else {
            throw AuthError.storageFailure("Unable to UTF-8 encode API token.")
        }

        let query = baseQuery(for: accountKey)
        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return
        }

        if addStatus == errSecDuplicateItem {
            let attributesToUpdate: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw AuthError.keychainError(status: updateStatus, operation: "update")
            }
            return
        }

        throw AuthError.keychainError(status: addStatus, operation: "add")
        #else
        _ = (token, accountKey)
        throw AuthError.storageFailure("Security framework is unavailable on this platform.")
        #endif
    }

    public func loadToken(for accountKey: String) async throws -> String? {
        #if canImport(Security)
        var query = baseQuery(for: accountKey)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw AuthError.keychainError(status: status, operation: "load")
        }
        guard let data = result as? Data, let token = String(data: data, encoding: .utf8) else {
            throw AuthError.storageFailure("Keychain returned invalid UTF-8 token data.")
        }
        return token
        #else
        _ = accountKey
        throw AuthError.storageFailure("Security framework is unavailable on this platform.")
        #endif
    }

    public func deleteToken(for accountKey: String) async throws {
        #if canImport(Security)
        let query = baseQuery(for: accountKey)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AuthError.keychainError(status: status, operation: "delete")
        }
        #else
        _ = accountKey
        throw AuthError.storageFailure("Security framework is unavailable on this platform.")
        #endif
    }

    #if canImport(Security)
    private func baseQuery(for accountKey: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountKey,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        if useDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }
    #endif
}

/// Manages `ServerProfile` entries, active Cloud/Self-hosted profile selection,
/// and Keychain-backed API token storage.
public actor AuthManager: AuthManaging {
    private let tokenStore: any AuthTokenStoring
    private let profileStore: any ProfileMetadataStoring

    private var profiles: [ServerProfile] = []
    private var activeProfileId: UUID?
    private var hasLoadedFromStore = false

    public init(
        tokenStore: any AuthTokenStoring = KeychainAuthManager(),
        profileStore: any ProfileMetadataStoring = UserDefaultsProfileStore()
    ) {
        self.tokenStore = tokenStore
        self.profileStore = profileStore
    }

    public static func live(
        service: String = "dev.multica.bot",
        accessGroup: String? = nil,
        useDataProtectionKeychain: Bool = false,
        userDefaultsSuiteName: String? = nil
    ) -> AuthManager {
        AuthManager(
            tokenStore: KeychainAuthManager(
                service: service,
                accessGroup: accessGroup,
                useDataProtectionKeychain: useDataProtectionKeychain
            ),
            profileStore: UserDefaultsProfileStore(suiteName: userDefaultsSuiteName)
        )
    }

    public static func inMemory(
        profiles: [ServerProfile] = [],
        activeProfileId: UUID? = nil,
        tokens: [String: String] = [:]
    ) -> AuthManager {
        var initialTokens = tokens
        let sanitizedProfiles = profiles.map { profile -> ServerProfile in
            if !profile.apiToken.isEmpty && initialTokens[profile.keychainAccountKey] == nil {
                initialTokens[profile.keychainAccountKey] = profile.apiToken
            }
            return Self.sanitized(profile)
        }
        return AuthManager(
            tokenStore: InMemoryAuthTokenStore(initialTokens: initialTokens),
            profileStore: InMemoryProfileStore(
                initialProfiles: sanitizedProfiles,
                activeProfileId: activeProfileId ?? sanitizedProfiles.first?.id
            )
        )
    }

    public func listProfiles() async -> [ServerProfile] {
        await loadIfNeeded()
        return profiles
    }

    public func activeProfile() async -> ServerProfile? {
        await loadIfNeeded()
        if let activeProfileId,
           let matched = profiles.first(where: { $0.id == activeProfileId }) {
            return matched
        }
        return profiles.first
    }

    public func activeProfileWithToken() async throws -> ServerProfile? {
        guard var profile = await activeProfile() else {
            return nil
        }
        if let storedToken = try await tokenStore.loadToken(for: profile.keychainAccountKey) {
            profile.apiToken = storedToken
        }
        return profile
    }

    @discardableResult
    public func upsertProfile(
        _ profile: ServerProfile,
        token: String? = nil
    ) async throws -> ServerProfile {
        await loadIfNeeded()

        let sanitizedProfile = Self.sanitized(profile)
        let candidateToken = token ?? (profile.apiToken.isEmpty ? nil : profile.apiToken)
        if let candidateToken {
            let trimmed = candidateToken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw AuthError.emptyToken
            }
            try await tokenStore.saveToken(trimmed, for: sanitizedProfile.keychainAccountKey)
        }

        if let index = profiles.firstIndex(where: { $0.id == sanitizedProfile.id }) {
            profiles[index] = sanitizedProfile
        } else {
            profiles.append(sanitizedProfile)
        }

        if activeProfileId == nil {
            activeProfileId = sanitizedProfile.id
        }

        try await persistState()
        return sanitizedProfile
    }

    @discardableResult
    public func selectActiveProfile(id: UUID) async throws -> ServerProfile {
        await loadIfNeeded()
        guard let matched = profiles.first(where: { $0.id == id }) else {
            throw AuthError.profileNotFound(id)
        }
        activeProfileId = matched.id
        try await profileStore.saveActiveProfileId(matched.id)
        return matched
    }

    public func removeProfile(id: UUID) async throws {
        await loadIfNeeded()
        guard let index = profiles.firstIndex(where: { $0.id == id }) else {
            throw AuthError.profileNotFound(id)
        }
        let removed = profiles.remove(at: index)
        try await tokenStore.deleteToken(for: removed.keychainAccountKey)

        if activeProfileId == id {
            activeProfileId = profiles.first?.id
        }
        try await persistState()
    }

    public func token(for profileId: UUID) async throws -> String? {
        await loadIfNeeded()
        guard let profile = profiles.first(where: { $0.id == profileId }) else {
            throw AuthError.profileNotFound(profileId)
        }
        return try await tokenStore.loadToken(for: profile.keychainAccountKey)
    }

    public func updateToken(_ token: String, for profileId: UUID) async throws {
        await loadIfNeeded()
        guard let profile = profiles.first(where: { $0.id == profileId }) else {
            throw AuthError.profileNotFound(profileId)
        }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AuthError.emptyToken
        }
        try await tokenStore.saveToken(trimmed, for: profile.keychainAccountKey)
    }

    public func deleteToken(for profileId: UUID) async throws {
        await loadIfNeeded()
        guard let profile = profiles.first(where: { $0.id == profileId }) else {
            throw AuthError.profileNotFound(profileId)
        }
        try await tokenStore.deleteToken(for: profile.keychainAccountKey)
    }

    public static let githubTokenAccountKey = "multica.github.pat"

    public func githubToken() async throws -> String? {
        try await tokenStore.loadToken(for: Self.githubTokenAccountKey)
    }

    public func saveGitHubToken(_ token: String) async throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AuthError.emptyToken
        }
        try await tokenStore.saveToken(trimmed, for: Self.githubTokenAccountKey)
    }

    public func deleteGitHubToken() async throws {
        try await tokenStore.deleteToken(for: Self.githubTokenAccountKey)
    }

    private func loadIfNeeded() async {
        guard !hasLoadedFromStore else { return }
        hasLoadedFromStore = true
        if let loaded = try? await profileStore.loadProfiles() {
            profiles = loaded.map(Self.sanitized)
        }
        if let storedActiveId = try? await profileStore.loadActiveProfileId(),
           profiles.contains(where: { $0.id == storedActiveId }) {
            activeProfileId = storedActiveId
        } else {
            activeProfileId = profiles.first?.id
        }
    }

    private func persistState() async throws {
        try await profileStore.saveProfiles(profiles)
        try await profileStore.saveActiveProfileId(activeProfileId)
    }

    private static func sanitized(_ profile: ServerProfile) -> ServerProfile {
        ServerProfile(
            id: profile.id,
            name: profile.name,
            baseURL: profile.baseURL,
            apiToken: "",
            workspaceId: profile.workspaceId,
            workspaceSlug: profile.workspaceSlug
        )
    }
}

/// Persists the user's preferred data source mode (`mock` vs `live`) in `UserDefaults`.
public struct MulticaModePreferenceStore: Sendable {
    private let suiteName: String?
    private let modeKey: String

    public init(
        suiteName: String? = nil,
        modeKey: String = "dev.multica.bot.preferredMode"
    ) {
        self.suiteName = suiteName
        self.modeKey = modeKey
    }

    public func loadPreferredMode() -> MulticaDataSourceMode {
        let defaults = resolvedDefaults()
        guard let raw = defaults.string(forKey: modeKey),
              let parsed = MulticaDataSourceMode(rawValue: raw) else {
            return .mock
        }
        return parsed
    }

    public func savePreferredMode(_ mode: MulticaDataSourceMode) {
        resolvedDefaults().set(mode.rawValue, forKey: modeKey)
    }

    private func resolvedDefaults() -> UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }
}
