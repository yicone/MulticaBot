import Foundation

public enum AgentStatus: String, Codable, Sendable, Hashable, CaseIterable {
    case idle
    case running
    case waitingReview
    case offline

    public var displayLabel: String {
        switch self {
        case .idle:
            return "Idle"
        case .running:
            return "Running"
        case .waitingReview:
            return "Waiting Review"
        case .offline:
            return "Offline"
        }
    }
}

public struct AgentContact: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public var name: String
    public var role: String
    public var model: String
    public var runtimeId: String
    public var status: AgentStatus
    public var avatarSymbol: String
    public var avatarUrl: String?
    public var avatarEmoji: String?
    public var descriptionText: String?
    public var thinkingLevel: String?
    public var runtimeMode: String?
    public var runtimeAvailability: String?
    public var skills: [String]
    public var ownerId: String?
    public var ownerName: String?
    public var visibility: String?
    public var systemKey: String?

    public init(
        id: String,
        name: String,
        role: String,
        model: String,
        runtimeId: String,
        status: AgentStatus,
        avatarSymbol: String,
        avatarUrl: String? = nil,
        avatarEmoji: String? = nil,
        descriptionText: String? = nil,
        thinkingLevel: String? = nil,
        runtimeMode: String? = nil,
        runtimeAvailability: String? = nil,
        skills: [String] = [],
        ownerId: String? = nil,
        ownerName: String? = nil,
        visibility: String? = nil,
        systemKey: String? = nil
    ) {
        self.id = id
        self.name = name
        self.role = role
        self.model = model
        self.runtimeId = runtimeId
        self.status = status
        self.avatarSymbol = avatarSymbol
        self.avatarUrl = avatarUrl
        self.avatarEmoji = avatarEmoji
        self.descriptionText = descriptionText
        self.thinkingLevel = thinkingLevel
        self.runtimeMode = runtimeMode
        self.runtimeAvailability = runtimeAvailability
        self.skills = skills
        self.ownerId = ownerId
        self.ownerName = ownerName
        self.visibility = visibility
        self.systemKey = systemKey
    }

    /// Returns `true` when this contact represents a workspace lead/coordinator agent
    /// (such as Multica's product-defined `mika` agent or an explicitly named Lead agent).
    public var isLeadAgent: Bool {
        if let key = systemKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           key == "mika" || key.contains("lead") {
            return true
        }
        return id.localizedCaseInsensitiveContains("lead")
            || name.localizedCaseInsensitiveContains("lead")
            || name.localizedCaseInsensitiveContains("mika")
            || role.localizedCaseInsensitiveContains("mika")
            || role.localizedCaseInsensitiveContains("lead")
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case role
        case model
        case runtimeId
        case status
        case avatarSymbol
        case avatarUrl
        case avatarEmoji
        case descriptionText
        case thinkingLevel
        case runtimeMode
        case runtimeAvailability
        case skills
        case ownerId
        case ownerName
        case visibility
        case systemKey
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.role = try container.decode(String.self, forKey: .role)
        self.model = try container.decode(String.self, forKey: .model)
        self.runtimeId = try container.decode(String.self, forKey: .runtimeId)
        self.status = try container.decode(AgentStatus.self, forKey: .status)
        self.avatarSymbol = try container.decode(String.self, forKey: .avatarSymbol)
        self.avatarUrl = try container.decodeIfPresent(String.self, forKey: .avatarUrl)
        self.avatarEmoji = try container.decodeIfPresent(String.self, forKey: .avatarEmoji)
        self.descriptionText = try container.decodeIfPresent(String.self, forKey: .descriptionText)
        self.thinkingLevel = try container.decodeIfPresent(String.self, forKey: .thinkingLevel)
        self.runtimeMode = try container.decodeIfPresent(String.self, forKey: .runtimeMode)
        self.runtimeAvailability = try container.decodeIfPresent(String.self, forKey: .runtimeAvailability)
        self.skills = try container.decodeIfPresent([String].self, forKey: .skills) ?? []
        self.ownerId = try container.decodeIfPresent(String.self, forKey: .ownerId)
        self.ownerName = try container.decodeIfPresent(String.self, forKey: .ownerName)
        self.visibility = try container.decodeIfPresent(String.self, forKey: .visibility)
        self.systemKey = try container.decodeIfPresent(String.self, forKey: .systemKey)
    }

    /// Parses an avatar string using Multica's contract:
    /// - `emoji:<glyph>` markers (e.g. `"emoji:🦊"`) -> `avatarEmoji`
    /// - Absolute `http://` / `https://` URLs and `data:image/...` URIs -> `avatarUrl`
    /// - Protocol-relative `//host/path` -> resolved with `baseURL?.scheme ?? "https"`
    /// - Site-relative `/api/avatars/...` or `/uploads/...` -> resolved against `baseURL`
    public static func resolveAvatar(
        urlCandidates: [String?],
        explicitEmoji: String? = nil,
        explicitSymbol: String? = nil,
        baseURL: URL? = nil
    ) -> (avatarUrl: String?, avatarEmoji: String?, explicitSymbol: String?) {
        var resolvedUrl: String?
        var resolvedEmoji: String? = nonEmptyTrimmed(explicitEmoji)
        var resolvedSymbol: String? = nonEmptyTrimmed(explicitSymbol)

        for raw in urlCandidates {
            guard let trimmed = nonEmptyTrimmed(raw) else { continue }
            if let prefixedEmoji = parseEmojiMarker(trimmed) {
                if resolvedEmoji == nil { resolvedEmoji = prefixedEmoji }
                continue
            }
            if let imageURL = resolveImageURL(trimmed, baseURL: baseURL) {
                if resolvedUrl == nil { resolvedUrl = imageURL }
                continue
            }
            if trimmed.unicodeScalars.contains(where: { !$0.isASCII }) {
                if resolvedEmoji == nil { resolvedEmoji = trimmed }
                continue
            }
            if resolvedSymbol == nil,
               trimmed.unicodeScalars.allSatisfy({ $0.isASCII }),
               !trimmed.contains(" "),
               !trimmed.contains("/") {
                resolvedSymbol = trimmed
            }
        }

        return (resolvedUrl, resolvedEmoji, resolvedSymbol)
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func parseEmojiMarker(_ value: String) -> String? {
        let lower = value.lowercased()
        guard lower.hasPrefix("emoji:") else { return nil }
        let suffix = String(value.dropFirst("emoji:".count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return suffix.isEmpty ? nil : suffix
    }

    private static func resolveImageURL(_ value: String, baseURL: URL?) -> String? {
        let lower = value.lowercased()
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
            return value
        }
        if lower.hasPrefix("data:image/") {
            return value
        }
        if value.hasPrefix("//") {
            let scheme = baseURL?.scheme ?? "https"
            return "\(scheme):\(value)"
        }
        if value.hasPrefix("/") {
            guard let baseURL else { return nil }
            return resolveSiteRelativePath(value, against: baseURL)
        }
        return nil
    }

    private static func resolveSiteRelativePath(_ relativePath: String, against baseURL: URL) -> String? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let basePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // Avoid doubling `/api/api/...` if the user configured baseURL with a trailing `/api`.
        if basePath.lowercased() == "api" && relativePath.lowercased().hasPrefix("/api/") {
            components.path = relativePath
        } else if basePath.isEmpty {
            components.path = relativePath
        } else {
            components.path = "/\(basePath)\(relativePath)"
        }
        components.query = nil
        components.fragment = nil
        return components.url?.absoluteString
    }

    /// Returns `true` when `name` is empty or a generic placeholder like `"Agent"` / `"assistant"`.
    public static func isGenericDisplayName(_ name: String?) -> Bool {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return true
        }
        switch trimmed.lowercased() {
        case "agent", "assistant", "bot", "ai":
            return true
        default:
            return false
        }
    }

    /// Returns a normalized non-generic agent identifier, or `nil` when absent or placeholder-like.
    public static func normalizedAgentId(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        switch trimmed.lowercased() {
        case "agent", "assistant", "system", "bot", "ai":
            return nil
        default:
            return trimmed
        }
    }

    /// Resolves the `AgentContact` responsible for a message using `senderAgentId`, falling back
    /// to `thread.primaryAgent` only when `senderAgentId` is absent on a non-group thread.
    public static func resolveAgent(
        senderAgentId: String?,
        in thread: ChatThread?,
        lookup: (String) -> AgentContact?
    ) -> AgentContact? {
        if let normalizedId = normalizedAgentId(senderAgentId) {
            return lookup(normalizedId) ?? thread?.participants.first(where: { $0.id == normalizedId })
        }
        if let thread, !thread.isGroup {
            return thread.primaryAgent
        }
        return nil
    }

    /// Resolves the best human-readable Agent author name for a message:
    /// 1. Lookup by `senderAgentId` in `AgentStore` / thread participants
    /// 2. Explicit non-generic `senderName` from the wire payload
    /// 3. Thread's `primaryAgent?.name` when `senderAgentId` was omitted on a non-group thread
    /// Returns `nil` when unknown so the UI falls back to `"Agent"`.
    public static func resolveDisplayName(
        senderAgentId: String?,
        explicitSenderName: String?,
        in thread: ChatThread?,
        lookup: (String) -> AgentContact?
    ) -> String? {
        if let normalizedId = normalizedAgentId(senderAgentId) {
            if let agent = lookup(normalizedId) ?? thread?.participants.first(where: { $0.id == normalizedId }) {
                let candidate = agent.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    return candidate
                }
            }
            if !isGenericDisplayName(explicitSenderName) {
                return explicitSenderName?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return nil
        }

        if !isGenericDisplayName(explicitSenderName) {
            return explicitSenderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let thread, !thread.isGroup,
           let primaryName = thread.primaryAgent?.name.trimmingCharacters(in: .whitespacesAndNewlines),
           !primaryName.isEmpty {
            return primaryName
        }

        return nil
    }
}
