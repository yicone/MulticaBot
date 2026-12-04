import Foundation

/// Connection configuration for a Multica Cloud or self-hosted server instance.
///
/// Security note (AGENTS.md §3.4): `apiToken` is intentionally excluded from `Codable`
/// serialization so credentials are never written to plaintext storage. Persist and
/// hydrate `apiToken` via `AuthTokenStoring` (Keychain-backed `KeychainAuthManager`)
/// using `keychainAccountKey`.
public struct ServerProfile: Identifiable, Codable, Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public var name: String
    public var baseURL: URL
    public var apiToken: String
    public var workspaceId: String

    public var keychainAccountKey: String {
        "multica.server.\(id.uuidString)"
    }

    public static let defaultCloudBaseURL = URL(string: "https://cloud.multica.dev")!

    public static func cloud(
        id: UUID = UUID(),
        name: String = "Multica Cloud",
        baseURL: URL = defaultCloudBaseURL,
        apiToken: String = "",
        workspaceId: String
    ) -> ServerProfile {
        ServerProfile(
            id: id,
            name: name,
            baseURL: baseURL,
            apiToken: apiToken,
            workspaceId: workspaceId
        )
    }

    public static func selfHosted(
        id: UUID = UUID(),
        name: String = "Self-Hosted Multica",
        baseURL: URL,
        apiToken: String = "",
        workspaceId: String
    ) -> ServerProfile {
        ServerProfile(
            id: id,
            name: name,
            baseURL: baseURL,
            apiToken: apiToken,
            workspaceId: workspaceId
        )
    }

    public init(
        id: UUID = UUID(),
        name: String,
        baseURL: URL,
        apiToken: String = "",
        workspaceId: String
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.apiToken = apiToken
        self.workspaceId = workspaceId
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case baseURL
        case workspaceId
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.baseURL = try container.decode(URL.self, forKey: .baseURL)
        self.workspaceId = try container.decode(String.self, forKey: .workspaceId)
        self.apiToken = ""
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(baseURL, forKey: .baseURL)
        try container.encode(workspaceId, forKey: .workspaceId)
    }

    public var description: String {
        let tokenState = apiToken.isEmpty ? "<empty>" : "<redacted>"
        return "ServerProfile(id: \(id.uuidString), name: \(name), baseURL: \(baseURL.absoluteString), workspaceId: \(workspaceId), apiToken: \(tokenState))"
    }

    public var debugDescription: String {
        description
    }
}
