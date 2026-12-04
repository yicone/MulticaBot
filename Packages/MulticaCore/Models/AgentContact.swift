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

    public init(
        id: String,
        name: String,
        role: String,
        model: String,
        runtimeId: String,
        status: AgentStatus,
        avatarSymbol: String
    ) {
        self.id = id
        self.name = name
        self.role = role
        self.model = model
        self.runtimeId = runtimeId
        self.status = status
        self.avatarSymbol = avatarSymbol
    }
}
