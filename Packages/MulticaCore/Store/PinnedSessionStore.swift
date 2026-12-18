import Foundation
import Observation

/// Persistence for locally pinned sessions. Implementations must not store tokens or secrets.
public protocol PinnedSessionStoring: Sendable {
    func load() -> [PinnedSession]
    func save(_ sessions: [PinnedSession])
}

/// `UserDefaults` JSON store. Pass `suiteName` in tests so persistence stays isolated.
public final class UserDefaultsPinnedSessionStore: PinnedSessionStoring, Sendable {
    public static let defaultStorageKey = "multicabot.pinnedSessions.v1"

    private let suiteName: String?
    private let storageKey: String

    public init(
        suiteName: String? = nil,
        storageKey: String = UserDefaultsPinnedSessionStore.defaultStorageKey
    ) {
        self.suiteName = suiteName
        self.storageKey = storageKey
    }

    public func load() -> [PinnedSession] {
        let defaults = resolvedDefaults()
        guard let data = defaults.data(forKey: storageKey) else { return [] }
        return (try? JSONDecoder().decode([PinnedSession].self, from: data)) ?? []
    }

    public func save(_ sessions: [PinnedSession]) {
        let defaults = resolvedDefaults()
        if sessions.isEmpty {
            defaults.removeObject(forKey: storageKey)
            return
        }
        if let data = try? JSONEncoder().encode(sessions) {
            defaults.set(data, forKey: storageKey)
        }
    }

    private func resolvedDefaults() -> UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }
}

/// In-memory store for unit tests and previews.
public final class InMemoryPinnedSessionStore: PinnedSessionStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [PinnedSession]

    public init(initial: [PinnedSession] = []) {
        self.storage = initial
    }

    public func load() -> [PinnedSession] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    public func save(_ sessions: [PinnedSession]) {
        lock.lock()
        defer { lock.unlock() }
        storage = sessions
    }
}

/// Locally pinned sessions, ordered for the sidebar 「已 Pin」 section.
@MainActor
@Observable
public final class PinnedSessionStore {
    public private(set) var sessions: [PinnedSession]

    @ObservationIgnored
    private let storage: any PinnedSessionStoring

    public init(storage: any PinnedSessionStoring = UserDefaultsPinnedSessionStore()) {
        self.storage = storage
        self.sessions = storage.load()
    }

    public func isPinned(sessionId: String, workspaceId: String) -> Bool {
        sessions.contains { $0.sessionId == sessionId && $0.workspaceId == workspaceId }
    }

    /// Inserts a pin at the end. Pinning an existing session is a no-op so order and `pinnedAt` stay put.
    public func pin(_ session: PinnedSession) {
        guard !session.sessionId.isEmpty, !session.workspaceId.isEmpty else { return }
        guard !isPinned(sessionId: session.sessionId, workspaceId: session.workspaceId) else { return }
        sessions.append(session)
        persist()
    }

    /// Removes one pin. Removing a session that is not pinned does nothing.
    public func unpin(sessionId: String, workspaceId: String) {
        let original = sessions
        sessions.removeAll { $0.sessionId == sessionId && $0.workspaceId == workspaceId }
        guard sessions != original else { return }
        persist()
    }

    public func moveUp(sessionId: String, workspaceId: String) {
        guard let index = indexOf(sessionId: sessionId, workspaceId: workspaceId), index > 0 else { return }
        sessions.swapAt(index, index - 1)
        persist()
    }

    public func moveDown(sessionId: String, workspaceId: String) {
        guard let index = indexOf(sessionId: sessionId, workspaceId: workspaceId),
              index < sessions.count - 1 else { return }
        sessions.swapAt(index, index + 1)
        persist()
    }

    /// Drag / offset reorder. `toOffset` uses the same index space as `ForEach.onMove`.
    public func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !source.isEmpty else { return }
        let moving = source.sorted().compactMap { index -> PinnedSession? in
            sessions.indices.contains(index) ? sessions[index] : nil
        }
        guard moving.count == source.count else { return }
        var remaining = sessions
        for index in source.sorted(by: >) {
            remaining.remove(at: index)
        }
        let adjusted = destination - source.filter { $0 < destination }.count
        let clamped = min(max(adjusted, 0), remaining.count)
        remaining.insert(contentsOf: moving, at: clamped)
        guard remaining != sessions else { return }
        sessions = remaining
        persist()
    }

    /// Updates the cached title for matching pins. When `workspaceId` is nil, every pin
    /// with `sessionId` is updated so a rename stays consistent across surfaces.
    public func updateTitle(sessionId: String, title: String, workspaceId: String? = nil) {
        var changed = false
        for index in sessions.indices {
            guard sessions[index].sessionId == sessionId else { continue }
            if let workspaceId, sessions[index].workspaceId != workspaceId { continue }
            guard sessions[index].title != title else { continue }
            sessions[index].title = title
            changed = true
        }
        if changed {
            persist()
        }
    }

    /// Updates cached title, workspace label, and agent info for pins in `workspaceId`.
    /// Pins that belong to other workspaces are left untouched, including when their
    /// session is not in `threads`.
    public func refreshCachedMetadata(
        threads: [ChatThread],
        workspaceId: String,
        workspaceLabel: String,
        resolveAgent: (@MainActor (String) -> AgentContact?)? = nil,
        badgeForThread: (@MainActor (ChatThread) -> PinnedSessionBadgeSnapshot)? = nil
    ) {
        guard !workspaceId.isEmpty else { return }
        var changed = false
        for index in sessions.indices {
            guard sessions[index].workspaceId == workspaceId else { continue }
            guard let thread = threads.first(where: { $0.id == sessions[index].sessionId }) else { continue }
            let agentId = thread.primaryAgent?.id
            let resolved = agentId.flatMap { resolveAgent?($0) } ?? thread.primaryAgent
            let updated = sessions[index].refreshing(
                from: thread,
                workspaceLabel: workspaceLabel,
                agent: resolved,
                badge: badgeForThread?(thread)
            )
            guard updated != sessions[index] else { continue }
            sessions[index] = updated
            changed = true
        }
        if changed {
            persist()
        }
    }

    private func indexOf(sessionId: String, workspaceId: String) -> Int? {
        sessions.firstIndex { $0.sessionId == sessionId && $0.workspaceId == workspaceId }
    }

    private func persist() {
        storage.save(sessions)
    }
}
