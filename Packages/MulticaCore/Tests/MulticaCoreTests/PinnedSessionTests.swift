import XCTest
@testable import MulticaCore

@MainActor
final class PinnedSessionTests: XCTestCase {

    private func makePin(
        sessionId: String,
        workspaceId: String,
        title: String,
        workspaceLabel: String? = nil,
        agentName: String = "Lead Bot",
        pinnedAt: Date
    ) -> PinnedSession {
        PinnedSession(
            sessionId: sessionId,
            workspaceId: workspaceId,
            workspaceLabel: workspaceLabel ?? workspaceId,
            title: title,
            agent: PinnedSessionAgent(
                id: "agent-\(sessionId)",
                name: agentName,
                role: "claude",
                avatarSymbol: "sparkles",
                avatarEmoji: "🧠",
                status: .idle
            ),
            pinnedAt: pinnedAt
        )
    }

    // MARK: - Persistence and reorder

    func testPinUnpinPersistsAcrossReloadAndReorderIsIdempotent() {
        let suiteName = "pinned.sessions.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let t3 = Date(timeIntervalSince1970: 1_700_000_200)
        let cloud = makePin(sessionId: "thread-lead", workspaceId: "ws-cloud", title: "Lead", pinnedAt: t1)
        let lab = makePin(sessionId: "thread-infra-lead", workspaceId: "ws-lab", title: "Infra", workspaceLabel: "Self-hosted Lab", pinnedAt: t2)
        let squad = makePin(sessionId: "thread-platform-squad", workspaceId: "ws-lab", title: "Squad", pinnedAt: t3)

        let store = PinnedSessionStore(storage: UserDefaultsPinnedSessionStore(suiteName: suiteName))
        store.pin(cloud)
        store.pin(lab)
        store.pin(squad)
        store.pin(cloud)

        XCTAssertEqual(store.sessions.map(\.sessionId), ["thread-lead", "thread-infra-lead", "thread-platform-squad"])
        XCTAssertEqual(store.sessions[0].pinnedAt, t1)
        XCTAssertEqual(store.sessions[0].agent?.avatarEmoji, "🧠")

        store.unpin(sessionId: "missing", workspaceId: "ws-cloud")
        XCTAssertEqual(store.sessions.count, 3)

        store.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        XCTAssertEqual(store.sessions.map(\.sessionId), ["thread-infra-lead", "thread-platform-squad", "thread-lead"])

        store.moveUp(sessionId: "thread-lead", workspaceId: "ws-cloud")
        XCTAssertEqual(store.sessions.map(\.sessionId), ["thread-infra-lead", "thread-lead", "thread-platform-squad"])

        store.moveDown(sessionId: "thread-infra-lead", workspaceId: "ws-lab")
        XCTAssertEqual(store.sessions.map(\.sessionId), ["thread-lead", "thread-infra-lead", "thread-platform-squad"])

        store.moveUp(sessionId: "thread-lead", workspaceId: "ws-cloud")
        store.moveDown(sessionId: "thread-platform-squad", workspaceId: "ws-lab")
        XCTAssertEqual(store.sessions.map(\.sessionId), ["thread-lead", "thread-infra-lead", "thread-platform-squad"])

        store.unpin(sessionId: "thread-infra-lead", workspaceId: "ws-lab")
        store.unpin(sessionId: "thread-infra-lead", workspaceId: "ws-lab")

        let reloaded = PinnedSessionStore(storage: UserDefaultsPinnedSessionStore(suiteName: suiteName))
        XCTAssertEqual(reloaded.sessions.map(\.sessionId), ["thread-lead", "thread-platform-squad"])
        XCTAssertEqual(reloaded.sessions.map(\.workspaceId), ["ws-cloud", "ws-lab"])
        XCTAssertEqual(reloaded.sessions[0].pinnedAt, t1)
        XCTAssertEqual(reloaded.sessions[0].agent?.name, "Lead Bot")
        XCTAssertEqual(reloaded.sessions[1].title, "Squad")
        XCTAssertFalse(reloaded.isPinned(sessionId: "thread-infra-lead", workspaceId: "ws-lab"))
    }

    func testRefreshUpdatesActiveWorkspaceCacheWithoutDroppingOtherWorkspaces() {
        let store = PinnedSessionStore(storage: InMemoryPinnedSessionStore())
        let pinnedAt = Date(timeIntervalSince1970: 1_700_000_300)
        let cloud = makePin(sessionId: "thread-lead", workspaceId: "ws-cloud", title: "Stale title", workspaceLabel: "Old Cloud", pinnedAt: pinnedAt)
        let lab = makePin(sessionId: "thread-infra-lead", workspaceId: "ws-lab", title: "Keep me", workspaceLabel: "Self-hosted Lab", pinnedAt: pinnedAt)
        store.pin(cloud)
        store.pin(lab)

        let agent = AgentContact(
            id: "agent-lead",
            name: "Lead Bot",
            role: "claude",
            model: "claude",
            runtimeId: "rt-1",
            status: .running,
            avatarSymbol: "sparkles",
            avatarEmoji: "🧠"
        )
        let thread = ChatThread(
            id: "thread-lead",
            title: "Lead Bot",
            isGroup: false,
            participants: [agent],
            lastActivityAt: pinnedAt
        )

        store.refreshCachedMetadata(
            threads: [thread],
            workspaceId: "ws-cloud",
            workspaceLabel: "Multica Cloud",
            resolveAgent: { id in id == agent.id ? agent : nil }
        )

        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertEqual(store.sessions[0].title, "Lead Bot")
        XCTAssertEqual(store.sessions[0].workspaceLabel, "Multica Cloud")
        XCTAssertEqual(store.sessions[0].agent?.id, "agent-lead")
        XCTAssertEqual(store.sessions[0].agent?.status, .running)
        XCTAssertEqual(store.sessions[0].pinnedAt, pinnedAt)
        XCTAssertEqual(store.sessions[1].sessionId, "thread-infra-lead")
        XCTAssertEqual(store.sessions[1].title, "Keep me")
        XCTAssertEqual(store.sessions[1].workspaceLabel, "Self-hosted Lab")
    }

    // MARK: - Deferred cross-workspace selection

    func testDeferredSelectionWaitsForHydrationThenSelectsOnce() {
        let navigator = PinnedSessionNavigator()
        let pin = makePin(
            sessionId: "thread-platform-squad",
            workspaceId: "ws-lab",
            title: "Squad",
            pinnedAt: Date(timeIntervalSince1970: 1_700_000_400)
        )
        let switching = PinnedSessionWorkspaceSnapshot(
            activeWorkspaceId: "ws-cloud",
            availableWorkspaceIds: ["ws-cloud", "ws-lab"],
            threadIds: ["thread-lead"],
            isSwitchingWorkspace: false
        )
        XCTAssertEqual(
            navigator.beginOpen(pin, snapshot: switching),
            .switchWorkspace(workspaceId: "ws-lab")
        )
        XCTAssertEqual(navigator.pendingTarget?.sessionId, "thread-platform-squad")

        let hydrating = PinnedSessionWorkspaceSnapshot(
            activeWorkspaceId: "ws-lab",
            availableWorkspaceIds: ["ws-cloud", "ws-lab"],
            threadIds: [],
            isSwitchingWorkspace: true,
            isLoadingThreads: true,
            isLoading: true,
            isHydratingBackgroundThreads: true
        )
        XCTAssertEqual(navigator.reconcile(snapshot: hydrating), .wait)
        XCTAssertNil(navigator.stalePin)
        XCTAssertNotNil(navigator.pendingTarget)

        let settled = PinnedSessionWorkspaceSnapshot(
            activeWorkspaceId: "ws-lab",
            availableWorkspaceIds: ["ws-cloud", "ws-lab"],
            threadIds: ["thread-infra-lead", "thread-platform-squad"]
        )
        XCTAssertEqual(
            navigator.reconcile(snapshot: settled),
            .select(sessionId: "thread-platform-squad")
        )
        XCTAssertNil(navigator.pendingTarget)
        XCTAssertNil(navigator.stalePin)
        XCTAssertNil(navigator.activePin)
    }

    func testCrossWorkspaceOpenSwitchesSelectsTargetAndKeepsOtherPins() async throws {
        let storage = InMemoryPinnedSessionStore()
        let coordinator = makeCoordinator(storage: storage)
        await coordinator.bootstrap()

        let cloud = MockMulticaService.sampleServerProfile
        let lab = MockMulticaService.sampleSelfHostedProfile
        let cloudThread = try XCTUnwrap(coordinator.chatStore.threads.first { $0.id == "thread-lead" })
        coordinator.togglePinnedSession(for: cloudThread)
        coordinator.pinnedSessionStore.pin(
            PinnedSession(
                sessionId: "thread-platform-squad",
                workspaceId: lab.workspaceId,
                workspaceLabel: PinnedSession.workspaceLabel(for: lab),
                title: "Platform Ops Squad",
                agent: PinnedSessionAgent(id: "agent-infra-lead", name: "Infra Lead", avatarSymbol: "server.rack"),
                pinnedAt: Date(timeIntervalSince1970: 1_700_000_500)
            )
        )

        let squadPin = try XCTUnwrap(
            coordinator.pinnedSessionStore.sessions.first { $0.sessionId == "thread-platform-squad" }
        )
        await coordinator.openPinnedSession(squadPin)

        XCTAssertFalse(coordinator.isSwitchingWorkspace)
        XCTAssertFalse(coordinator.chatStore.isSwitchingWorkspace)
        XCTAssertNil(coordinator.workspaceSwitchError)
        XCTAssertEqual(coordinator.activeWorkspaceProfile?.workspaceId, lab.workspaceId)
        XCTAssertEqual(coordinator.chatStore.selectedThreadId, "thread-platform-squad")
        XCTAssertNil(coordinator.pinnedSessionNavigator.pendingTarget)
        XCTAssertNil(coordinator.pinnedSessionNavigator.stalePin)
        XCTAssertEqual(coordinator.pinnedSessionNavigator.lastResolution?.sessionId, "thread-platform-squad")
        XCTAssertTrue(coordinator.pinnedSessionStore.isPinned(sessionId: "thread-lead", workspaceId: cloud.workspaceId))
        XCTAssertTrue(coordinator.pinnedSessionStore.isPinned(sessionId: "thread-platform-squad", workspaceId: lab.workspaceId))
        XCTAssertEqual(
            coordinator.pinnedSessionStore.sessions.first { $0.sessionId == "thread-lead" }?.workspaceLabel,
            PinnedSession.workspaceLabel(for: cloud)
        )
    }

    // MARK: - Missing / expired fallback

    func testMissingSessionAfterHydrationOffersUnpinThatClearsNavigation() {
        let store = PinnedSessionStore(storage: InMemoryPinnedSessionStore())
        let navigator = PinnedSessionNavigator()
        let pinnedAt = Date(timeIntervalSince1970: 1_700_000_600)
        let keep = makePin(sessionId: "thread-lead", workspaceId: "ws-cloud", title: "Lead", pinnedAt: pinnedAt)
        let missing = makePin(sessionId: "chat:expired", workspaceId: "ws-cloud", title: "Expired", pinnedAt: pinnedAt)
        store.pin(keep)
        store.pin(missing)

        let settled = PinnedSessionWorkspaceSnapshot(
            activeWorkspaceId: "ws-cloud",
            availableWorkspaceIds: ["ws-cloud", "ws-lab"],
            threadIds: ["thread-lead"]
        )
        XCTAssertEqual(navigator.beginOpen(missing, snapshot: settled), .stale(.sessionMissing))
        XCTAssertEqual(navigator.stalePin?.sessionId, "chat:expired")
        XCTAssertNil(navigator.pendingTarget)

        let removed = navigator.takeStalePinForRemoval()
        XCTAssertEqual(removed?.sessionId, "chat:expired")
        if let removed {
            store.unpin(sessionId: removed.sessionId, workspaceId: removed.workspaceId)
        }

        XCTAssertNil(navigator.stalePin)
        XCTAssertNil(navigator.staleReason)
        XCTAssertNil(navigator.pendingTarget)
        XCTAssertNil(navigator.activePin)
        XCTAssertFalse(store.isPinned(sessionId: "chat:expired", workspaceId: "ws-cloud"))
        XCTAssertTrue(store.isPinned(sessionId: "thread-lead", workspaceId: "ws-cloud"))
    }

    func testExpiredPendingNavigationAndUnavailableWorkspaceUnpinCleansState() {
        let navigator = PinnedSessionNavigator()
        let pin = makePin(
            sessionId: "thread-codex",
            workspaceId: "ws-cloud",
            title: "Codex",
            pinnedAt: Date(timeIntervalSince1970: 1_700_000_700)
        )
        let started = Date(timeIntervalSince1970: 1_700_000_700)
        let loading = PinnedSessionWorkspaceSnapshot(
            activeWorkspaceId: "ws-cloud",
            availableWorkspaceIds: ["ws-cloud"],
            threadIds: [],
            isLoadingThreads: true,
            isLoading: true
        )
        XCTAssertEqual(navigator.beginOpen(pin, snapshot: loading, now: started), .wait)
        XCTAssertNotNil(navigator.pendingTarget)

        let expiredAt = started.addingTimeInterval(PendingDeepLinkBuffer<PinnedSessionNavigationTarget>.defaultTTL + 1)
        XCTAssertEqual(
            navigator.reconcile(snapshot: loading, now: expiredAt),
            .stale(.navigationExpired)
        )
        XCTAssertNil(navigator.pendingTarget)
        XCTAssertEqual(navigator.staleReason, .navigationExpired)

        XCTAssertEqual(navigator.takeStalePinForRemoval()?.sessionId, "thread-codex")
        XCTAssertNil(navigator.stalePin)
        XCTAssertNil(navigator.pendingTarget)

        let unavailable = makePin(
            sessionId: "thread-ghost",
            workspaceId: "ws-gone",
            title: "Ghost",
            pinnedAt: started
        )
        let snapshot = PinnedSessionWorkspaceSnapshot(
            activeWorkspaceId: "ws-cloud",
            availableWorkspaceIds: ["ws-cloud", "ws-lab"],
            threadIds: ["thread-lead"]
        )
        XCTAssertEqual(navigator.beginOpen(unavailable, snapshot: snapshot), .stale(.workspaceUnavailable))
        XCTAssertNil(navigator.pendingTarget)
        XCTAssertEqual(navigator.stalePin?.workspaceId, "ws-gone")
        navigator.dismissStalePrompt()
        XCTAssertNil(navigator.stalePin)
        XCTAssertNil(navigator.pendingTarget)
    }

    func testMissingSessionAfterWorkspaceSwitchCleansSelectionAndUnpinState() async throws {
        let storage = InMemoryPinnedSessionStore()
        let coordinator = makeCoordinator(storage: storage)
        await coordinator.bootstrap()

        let cloud = MockMulticaService.sampleServerProfile
        let lab = MockMulticaService.sampleSelfHostedProfile
        let cloudThread = try XCTUnwrap(coordinator.chatStore.threads.first { $0.id == "thread-lead" })
        coordinator.togglePinnedSession(for: cloudThread)

        let expired = PinnedSession(
            sessionId: "chat:expired",
            workspaceId: lab.workspaceId,
            workspaceLabel: PinnedSession.workspaceLabel(for: lab),
            title: "Expired session",
            agent: PinnedSessionAgent(id: "agent-infra-lead", name: "Infra Lead"),
            pinnedAt: Date(timeIntervalSince1970: 1_700_000_800)
        )
        coordinator.pinnedSessionStore.pin(expired)

        await coordinator.openPinnedSession(expired)

        XCTAssertFalse(coordinator.chatStore.isSwitchingWorkspace)
        XCTAssertFalse(coordinator.isSwitchingWorkspace)
        XCTAssertEqual(coordinator.activeWorkspaceProfile?.workspaceId, lab.workspaceId)
        XCTAssertNil(coordinator.chatStore.selectedThreadId)
        XCTAssertNil(coordinator.chatStore.preferredSelectionThreadId)
        XCTAssertEqual(coordinator.pinnedSessionNavigator.staleReason, .sessionMissing)
        XCTAssertEqual(coordinator.pinnedSessionNavigator.stalePin?.sessionId, "chat:expired")
        XCTAssertNil(coordinator.pinnedSessionNavigator.pendingTarget)
        XCTAssertTrue(coordinator.pinnedSessionStore.isPinned(sessionId: "thread-lead", workspaceId: cloud.workspaceId))

        coordinator.unpinStalePinnedSession()

        XCTAssertNil(coordinator.pinnedSessionNavigator.stalePin)
        XCTAssertNil(coordinator.pinnedSessionNavigator.pendingTarget)
        XCTAssertNil(coordinator.pinnedSessionNavigator.activePin)
        XCTAssertNil(coordinator.chatStore.preferredSelectionThreadId)
        XCTAssertFalse(coordinator.chatStore.isSwitchingWorkspace)
        XCTAssertFalse(coordinator.pinnedSessionStore.isPinned(sessionId: "chat:expired", workspaceId: lab.workspaceId))
        XCTAssertTrue(coordinator.pinnedSessionStore.isPinned(sessionId: "thread-lead", workspaceId: cloud.workspaceId))
        XCTAssertEqual(
            coordinator.pinnedSessionStore.sessions.first { $0.sessionId == "thread-lead" }?.title,
            "Lead Bot"
        )
    }

    private func makeCoordinator(storage: InMemoryPinnedSessionStore) -> MulticaSyncCoordinator {
        let suiteName = "pinned.coord.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        return MulticaSyncCoordinator(
            mode: .mock,
            authManager: AuthManager.inMemory(),
            mockService: MockMulticaService(stepDelayNanoseconds: 0),
            modePreferenceStore: MulticaModePreferenceStore(suiteName: suiteName),
            pinnedSessionStore: PinnedSessionStore(storage: storage)
        )
    }
}
