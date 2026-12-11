import Foundation

/// A Multica workspace project that can be bound as Project Context on a Direct Chat session.
public struct MulticaProject: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public var name: String
    public var icon: String?
    public var status: String?
    public var description: String?

    public init(
        id: String,
        name: String,
        icon: String? = nil,
        status: String? = nil,
        description: String? = nil
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.status = status
        self.description = description
    }
}
