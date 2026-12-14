import Foundation

/// A timestamped, uniquely identified deep-link request.
///
/// Using a per-request `id` ensures re-tapping the same notification/Live Activity produces
/// a distinct value that SwiftUI's `.onChange(of:)` observes reliably.
public struct PendingDeepLinkRequest<Link: Equatable & Sendable>: Equatable, Sendable {
    public let id: UUID
    public let link: Link
    public let createdAt: Date

    public init(id: UUID = UUID(), link: Link, createdAt: Date = Date()) {
        self.id = id
        self.link = link
        self.createdAt = createdAt
    }
}

/// Non-destructive pending deep-link buffer with TTL expiry.
///
/// Consumers `peek()` the pending request and only call `markConsumed(id:)` once routing
/// actually succeeds, so cold-launch links survive until threads/messages hydrate.
public struct PendingDeepLinkBuffer<Link: Equatable & Sendable>: Equatable, Sendable {
    public static var defaultTTL: TimeInterval { 30 }

    public private(set) var current: PendingDeepLinkRequest<Link>?

    public init(current: PendingDeepLinkRequest<Link>? = nil) {
        self.current = current
    }

    @discardableResult
    public mutating func enqueue(_ link: Link, now: Date = Date()) -> PendingDeepLinkRequest<Link> {
        let request = PendingDeepLinkRequest(id: UUID(), link: link, createdAt: now)
        current = request
        return request
    }

    /// Returns the pending request if present and within `ttl`; clears and returns `nil` if expired.
    public mutating func peek(now: Date = Date(), ttl: TimeInterval = Self.defaultTTL) -> PendingDeepLinkRequest<Link>? {
        guard let request = current else { return nil }
        if now.timeIntervalSince(request.createdAt) > ttl {
            current = nil
            return nil
        }
        return request
    }

    /// Marks the pending request consumed only if its `id` matches the currently stored request.
    @discardableResult
    public mutating func markConsumed(id: UUID) -> Bool {
        guard current?.id == id else { return false }
        current = nil
        return true
    }

    public mutating func clear() {
        current = nil
    }
}
