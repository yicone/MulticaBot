import Foundation

public enum RuntimeStatus: String, Codable, Sendable, Hashable, CaseIterable {
    case online
    case unstable
    case offline

    public var displayLabel: String {
        switch self {
        case .online:
            return "Online"
        case .unstable:
            return "Unstable"
        case .offline:
            return "Offline"
        }
    }
}

public struct RuntimeNode: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public var hostname: String
    public var os: String
    public var status: RuntimeStatus
    public var activeRunCount: Int
    public var maxConcurrency: Int

    public var hasAvailableCapacity: Bool {
        status == .online && activeRunCount < maxConcurrency
    }

    public var loadSummary: String {
        "\(activeRunCount)/\(maxConcurrency)"
    }

    public init(
        id: String,
        hostname: String,
        os: String,
        status: RuntimeStatus,
        activeRunCount: Int,
        maxConcurrency: Int
    ) {
        self.id = id
        self.hostname = hostname
        self.os = os
        self.status = status
        self.activeRunCount = activeRunCount
        self.maxConcurrency = maxConcurrency
    }
}
