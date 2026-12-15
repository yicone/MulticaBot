import XCTest
@testable import MulticaCore

@MainActor
final class DesktopInteractionFixTests: XCTestCase {

    // MARK: - P0 #1 pin badges

    func testPinnedBadgeRefreshKeepsOtherWorkspaceSnapshot() {
        let store = PinnedSessionStore(storage: InMemoryPinnedSessionStore())
        let cloudAgent = AgentContact(
            id: "agent-cloud",
            name: "Cloud",
            role: "lead",
            model: "gpt",
            runtimeId: "rt",
            status: .running,
            avatarSymbol: "sparkles",
            avatarEmoji: "🦊"
        )
        let cloud = ChatThread(
            id: "chat:cloud",
            title: "Cloud session",
            isGroup: false,
            participants: [cloudAgent],
            unreadCount: 4,
            lastActivityAt: Date(timeIntervalSince1970: 100)
        )
        store.pin(PinnedSession.capture(
            thread: cloud,
            workspaceId: "ws-cloud",
            workspaceLabel: "Cloud",
            agent: cloudAgent,
            badge: PinnedSessionBadgeSnapshot(unreadCount: 4, signalCategory: .reviewApproval, hasPendingReview: true)
        ))
        store.pin(PinnedSession(
            sessionId: "chat:lab",
            workspaceId: "ws-lab",
            workspaceLabel: "Lab",
            title: "Lab session",
            badge: PinnedSessionBadgeSnapshot(unreadCount: 2, signalCategory: .blocked, hasOpenBlocker: true)
        ))

        let updated = ChatThread(
            id: "chat:cloud",
            title: "Cloud session renamed",
            isGroup: false,
            participants: [cloudAgent],
            unreadCount: 0
        )
        store.refreshCachedMetadata(
            threads: [updated],
            workspaceId: "ws-cloud",
            workspaceLabel: "Cloud",
            resolveAgent: { $0 == cloudAgent.id ? cloudAgent : nil },
            badgeForThread: { _ in
                PinnedSessionBadgeSnapshot(unreadCount: 0, signalCategory: .verification)
            }
        )

        let cloudPin = store.sessions.first { $0.workspaceId == "ws-cloud" }
        let labPin = store.sessions.first { $0.workspaceId == "ws-lab" }
        XCTAssertEqual(cloudPin?.badge?.unreadCount, 0)
        XCTAssertEqual(cloudPin?.badge?.signalCategory, .verification)
        XCTAssertEqual(cloudPin?.title, "Cloud session renamed")
        XCTAssertEqual(labPin?.badge?.unreadCount, 2)
        XCTAssertEqual(labPin?.badge?.signalCategory, .blocked)
        XCTAssertEqual(labPin?.title, "Lab session")

        let resolved = PinnedSessionBadgeResolver.resolve(
            pin: try! XCTUnwrap(labPin),
            activeWorkspaceId: "ws-cloud",
            liveThread: nil,
            liveBadge: nil
        )
        XCTAssertEqual(resolved.unreadCount, 2)
        XCTAssertEqual(resolved.signalCategory, .blocked)
        XCTAssertTrue(resolved.showsStatusPill)
    }

    func testActiveWorkspacePinPrefersLiveBadge() {
        let pin = PinnedSession(
            sessionId: "chat:cloud",
            workspaceId: "ws-cloud",
            workspaceLabel: "Cloud",
            title: "Cloud",
            badge: PinnedSessionBadgeSnapshot(unreadCount: 9, signalCategory: .failure)
        )
        let live = ChatThread(id: "chat:cloud", title: "Cloud", isGroup: false, participants: [])
        let resolved = PinnedSessionBadgeResolver.resolve(
            pin: pin,
            activeWorkspaceId: "ws-cloud",
            liveThread: live,
            liveBadge: PinnedSessionBadgeSnapshot(unreadCount: 1, signalCategory: .reviewApproval, hasPendingReview: true)
        )
        XCTAssertEqual(resolved.unreadCount, 1)
        XCTAssertEqual(resolved.signalCategory, .reviewApproval)
        XCTAssertTrue(SidebarRowBadgePolicy.shouldShowUnreadBadge(
            unreadCount: resolved.unreadCount,
            kind: .directChat,
            isSelected: false,
            signalCategory: resolved.signalCategory
        ))
    }

    // MARK: - P0 #2 read watermark

    func testReadWatermarkBeatsStaleServerUnreadAndClockSkew() {
        let readAt = Date(timeIntervalSince1970: 1_000)
        let local = ThreadReadWatermark(lastReadMessageId: "m1", lastReadAt: readAt)

        XCTAssertEqual(
            ReadWatermarkMerger.mergedUnreadCount(
                serverUnreadCount: 6,
                serverLastActivityAt: readAt.addingTimeInterval(-30),
                local: local,
                isViewing: false,
                leftWhileMessagesLoading: false
            ),
            0
        )
        XCTAssertEqual(
            ReadWatermarkMerger.mergedUnreadCount(
                serverUnreadCount: 6,
                serverLastActivityAt: readAt.addingTimeInterval(90),
                local: local,
                isViewing: false,
                leftWhileMessagesLoading: false
            ),
            0
        )
        XCTAssertEqual(
            ReadWatermarkMerger.mergedUnreadCount(
                serverUnreadCount: 3,
                serverLastActivityAt: readAt.addingTimeInterval(ReadWatermarkMerger.clockSkewTolerance + 30),
                local: local,
                isViewing: false,
                leftWhileMessagesLoading: false
            ),
            3
        )
        XCTAssertEqual(
            ReadWatermarkMerger.mergedUnreadCount(
                serverUnreadCount: 8,
                serverLastActivityAt: readAt.addingTimeInterval(10_000),
                local: local,
                isViewing: true,
                leftWhileMessagesLoading: false
            ),
            0
        )
        XCTAssertEqual(
            ReadWatermarkMerger.mergedUnreadCount(
                serverUnreadCount: 8,
                serverLastActivityAt: readAt.addingTimeInterval(10_000),
                local: local,
                isViewing: false,
                leftWhileMessagesLoading: true
            ),
            0
        )

        let advanced = ReadWatermarkMerger.advancedReadAt(
            local: readAt,
            messageAt: readAt.addingTimeInterval(-50),
            now: readAt.addingTimeInterval(5)
        )
        XCTAssertEqual(advanced, readAt.addingTimeInterval(5))
    }

    func testOpeningThreadClearsUnreadAndSurvivesServerReload() {
        let thread = ChatThread(
            id: "chat:a",
            title: "A",
            isGroup: false,
            participants: [],
            unreadCount: 5,
            lastActivityAt: Date().addingTimeInterval(-60)
        )
        let other = ChatThread(id: "chat:b", title: "B", isGroup: false, participants: [], unreadCount: 1)
        let store = ChatStore(initialThreads: [thread, other], initialMessagesByThread: [
            thread.id: [ChatMessageItem.userPrompt(text: "hello")]
        ])
        store.selectThread(thread.id)
        XCTAssertEqual(store.threads.first { $0.id == thread.id }?.unreadCount, 0)
        XCTAssertNotNil(store.readWatermark(for: thread.id))

        var stale = thread
        stale.unreadCount = 5
        stale.lastActivityAt = Date().addingTimeInterval(-30)
        store.replaceThreadsFromServer([stale, other])
        XCTAssertEqual(store.threads.first { $0.id == thread.id }?.unreadCount, 0)

        var fresh = thread
        fresh.unreadCount = 2
        fresh.lastActivityAt = Date().addingTimeInterval(ReadWatermarkMerger.clockSkewTolerance + 120)
        store.selectThread(other.id)
        store.replaceThreadsFromServer([fresh, other])
        XCTAssertEqual(store.threads.first { $0.id == thread.id }?.unreadCount, 2)
    }

    func testLeavingWhileMessagesLoadDoesNotRestoreUnread() {
        let thread = ChatThread(
            id: "chat:loading",
            title: "Loading",
            isGroup: false,
            participants: [],
            unreadCount: 7,
            lastActivityAt: Date()
        )
        let other = ChatThread(id: "chat:other", title: "Other", isGroup: false, participants: [])
        let store = ChatStore(initialThreads: [thread, other])
        store.setThreadHistoryLoad(thread.id, isLoading: true)
        store.selectThread(thread.id)
        XCTAssertEqual(store.threads.first { $0.id == thread.id }?.unreadCount, 0)
        store.selectThread(other.id)
        XCTAssertTrue(store.readsProtectedWhileLoading.contains(thread.id))

        var server = thread
        server.unreadCount = 7
        server.lastActivityAt = Date().addingTimeInterval(600)
        store.replaceThreadsFromServer([server, other])
        XCTAssertEqual(store.threads.first { $0.id == thread.id }?.unreadCount, 0)

        store.applyRestMessagesForTesting([
            ChatMessageItem.agentText(markdown: "done", isStreaming: false)
        ], for: thread.id)
        XCTAssertEqual(store.threads.first { $0.id == thread.id }?.unreadCount, 0)
        XCTAssertFalse(store.readsProtectedWhileLoading.contains(thread.id))
        XCTAssertNotNil(store.readWatermark(for: thread.id)?.lastReadMessageId)
    }

    func testViewingThreadAdvancesWatermarkForNewMessages() {
        let thread = ChatThread(id: "chat:live", title: "Live", isGroup: false, participants: [])
        let store = ChatStore(initialThreads: [thread])
        store.selectThread(thread.id)
        let before = store.readWatermark(for: thread.id)?.lastReadAt
        let message = ChatMessageItem.agentText(
            id: UUID(),
            createdAt: Date().addingTimeInterval(5),
            markdown: "reply",
            isStreaming: false
        )
        store.applySSEEvent(.messageUpserted(threadId: thread.id, message: message))
        XCTAssertEqual(store.threads.first { $0.id == thread.id }?.unreadCount, 0)
        let after = store.readWatermark(for: thread.id)
        XCTAssertEqual(after?.lastReadMessageId, message.id.uuidString)
        XCTAssertGreaterThanOrEqual(after?.lastReadAt ?? .distantPast, before ?? .distantPast)
    }

    // MARK: - P0 #3 snapshot + batched pending count

    func testWorkspaceSnapshotRestoresThreadsAgentsAndSettledCount() async {
        let agent = AgentContact(
            id: "agent-1",
            name: "Mika",
            role: "lead",
            model: "opus",
            runtimeId: "rt-1",
            status: .running,
            avatarSymbol: "sparkles",
            avatarEmoji: "🦊"
        )
        let thread = ChatThread(
            id: "chat:1",
            title: "Session",
            isGroup: false,
            participants: [agent],
            unreadCount: 0
        )
        let runtime = RuntimeNode(
            id: "rt-1",
            hostname: "mini",
            os: "macOS",
            status: .online,
            activeRunCount: 1,
            maxConcurrency: 4
        )
        let store = ChatStore(
            initialThreads: [thread],
            initialMessagesByThread: [thread.id: [ChatMessageItem.userPrompt(text: "hi")]]
        )
        store.selectThread(thread.id)
        let cache = WorkspaceSnapshotCache()
        let snapshot = WorkspaceDesktopSnapshot(
            workspaceId: "ws-a",
            threads: store.threads,
            messagesByThread: store.messagesForWorkspaceSnapshot(),
            selectedThreadId: store.selectedThreadId,
            agents: [agent],
            runtimes: [runtime],
            projects: [],
            settledPendingDecisionCount: 6,
            readWatermarks: store.readWatermarks,
            readsProtectedWhileLoading: []
        )
        cache.save(snapshot)

        store.setSwitchingWorkspace(true, clearCachedData: true)
        XCTAssertTrue(store.threads.isEmpty)
        let restored = cache.snapshot(for: "ws-a")
        XCTAssertNotNil(restored)
        store.restoreDesktopSnapshot(restored!)
        let agentStore = AgentStore()
        agentStore.replaceAll(restored!.agents)
        XCTAssertEqual(store.threads.map(\.id), ["chat:1"])
        XCTAssertEqual(store.messages(for: "chat:1").count, 1)
        XCTAssertEqual(agentStore.agent(withId: "agent-1")?.status, .running)
        XCTAssertEqual(agentStore.agent(withId: "agent-1")?.avatarEmoji, "🦊")
        XCTAssertFalse(WorkspaceSwitchPresentation.blocksSidebar(
            isSwitchingWorkspace: true,
            isLoadingThreads: true,
            hasThreads: !store.threads.isEmpty
        ))
        XCTAssertFalse(WorkspaceSwitchPresentation.blocksDetail(
            isSwitchingWorkspace: true,
            hasThreads: !store.threads.isEmpty,
            hasSelectedThread: store.selectedThread != nil
        ))
        XCTAssertTrue(WorkspaceSwitchPresentation.blocksSidebar(
            isSwitchingWorkspace: true,
            isLoadingThreads: true,
            hasThreads: false
        ))
    }

    func testPendingDecisionCountPublishesOncePerHydration() {
        let thread = ChatThread(
            id: "issue:1",
            title: "Issue",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "iss-1",
            issueIdentifier: "ACM-1"
        )
        let store = ChatStore(initialThreads: [thread])
        store.beginPendingDecisionPublicationHold()
        let frozen = store.pendingDecisionCount
        store.applySSEEvent(.messageUpserted(
            threadId: thread.id,
            message: ChatMessageItem.reviewGate(
                issueId: "iss-1",
                title: "Review",
                filesChanged: 1,
                additions: 2,
                deletions: 0,
                summary: "please review"
            )
        ))
        store.applySSEEvent(.messageUpserted(
            threadId: thread.id,
            message: ChatMessageItem.blockerQuestion(
                issueId: "iss-1",
                prompt: "which way?",
                options: ["A", "B"]
            )
        ))
        XCTAssertEqual(store.pendingDecisionCount, frozen)
        store.endPendingDecisionPublicationHold()
        XCTAssertGreaterThan(store.pendingDecisionCount, frozen)
        XCTAssertEqual(store.settledPendingDecisionCount, store.pendingDecisionCount)
    }

    func testPublicationGateKeepsRestoredBaselineUntilHydrationEnds() {
        var gate = PendingDecisionPublicationGate()
        gate.restoreBaseline(12)
        gate.begin(live: 0)
        XCTAssertEqual(gate.displayedCount(live: 4), 12)
        XCTAssertEqual(gate.displayedCount(live: 30), 12)
        gate.end(live: 38)
        XCTAssertEqual(gate.displayedCount(live: 38), 38)
        XCTAssertFalse(gate.isHolding)
    }

    func testMockWorkspaceSwitchRestoresPreviousAgentsInsteadOfEmptyRoster() async throws {
        let coordinator = MulticaSyncCoordinator(
            mode: .mock,
            authManager: AuthManager.inMemory(),
            mockService: MockMulticaService(stepDelayNanoseconds: 0),
            modePreferenceStore: MulticaModePreferenceStore(suiteName: "desktop.fix.\(UUID().uuidString)")
        )
        await coordinator.bootstrap()
        let cloudAgent = coordinator.agentStore.agents.first { $0.name == "Lead Bot" }
        XCTAssertNotNil(cloudAgent)
        XCTAssertNotEqual(cloudAgent?.status, .offline)

        try await coordinator.switchProfile(MockMulticaService.sampleSelfHostedProfile, switchToLive: false)
        XCTAssertTrue(coordinator.agentStore.agents.contains { $0.name == "Infra Lead" })
        XCTAssertFalse(coordinator.agentStore.agents.isEmpty)

        try await coordinator.switchProfile(MockMulticaService.sampleServerProfile, switchToLive: false)
        let restored = coordinator.agentStore.agent(withId: cloudAgent?.id ?? "")
        XCTAssertEqual(restored?.name, "Lead Bot")
        XCTAssertNotEqual(restored?.status, .offline)
        let leadThread = coordinator.chatStore.threads.first { $0.id == "thread-lead" }
        XCTAssertEqual(leadThread?.primaryAgent?.id, restored?.id)
        XCTAssertFalse(leadThread?.primaryAgent?.isUnresolvedPlaceholder ?? true)
    }

    func testPinSelectsCachedThreadWithoutWaitingForBackgroundHydration() {
        let navigator = PinnedSessionNavigator()
        let pin = PinnedSession(
            sessionId: "chat:target",
            workspaceId: "ws-lab",
            workspaceLabel: "Lab",
            title: "Target"
        )
        let cachedWhileHydrating = PinnedSessionWorkspaceSnapshot(
            activeWorkspaceId: "ws-lab",
            availableWorkspaceIds: ["ws-cloud", "ws-lab"],
            threadIds: ["chat:target"],
            isLoadingThreads: true,
            isHydratingBackgroundThreads: true
        )
        XCTAssertEqual(
            navigator.beginOpen(pin, snapshot: cachedWhileHydrating),
            .select(sessionId: "chat:target")
        )
    }

    // MARK: - P0 #4 agent rebind

    func testRebindReplacesPlaceholderWithStoreAgent() {
        let real = AgentContact(
            id: "agent-real",
            name: "Mika",
            role: "lead",
            model: "opus",
            runtimeId: "rt",
            status: .idle,
            avatarSymbol: "person",
            avatarEmoji: "🦊"
        )
        let thread = ChatThread(
            id: "chat:1",
            title: "Session",
            isGroup: false,
            participants: [AgentContact.unresolvedPlaceholder(id: real.id)]
        )
        XCTAssertEqual(thread.primaryAgent?.status, .idle)
        XCTAssertTrue(thread.primaryAgent?.isUnresolvedPlaceholder ?? false)
        let rebound = AgentParticipantRebinder.rebind(threads: [thread], agents: [real])
        XCTAssertEqual(rebound[0].primaryAgent?.name, "Mika")
        XCTAssertEqual(rebound[0].primaryAgent?.avatarEmoji, "🦊")
        XCTAssertEqual(rebound[0].primaryAgent?.status, .idle)
        XCTAssertFalse(rebound[0].primaryAgent?.isUnresolvedPlaceholder ?? true)
    }

    // MARK: - P1 #8 UUID subtitles

    func testIssueSubtitleNeverFallsBackToUUID() {
        let uuid = "6F9619FF-8B86-D011-B42D-00CF4FC964FF"
        XCTAssertTrue(IssueRowSubtitlePolicy.isUUIDString(uuid))
        XCTAssertEqual(
            IssueRowSubtitlePolicy.displayText(preview: uuid, activeIssueId: uuid, isHydrating: true),
            IssueRowSubtitlePolicy.hydratingPlaceholder
        )
        XCTAssertEqual(
            IssueRowSubtitlePolicy.displayText(preview: "", activeIssueId: uuid, isHydrating: false),
            IssueRowSubtitlePolicy.emptyPlaceholder
        )
        XCTAssertEqual(
            IssueRowSubtitlePolicy.displayText(preview: "issue:\(uuid)", activeIssueId: uuid, isHydrating: true),
            IssueRowSubtitlePolicy.hydratingPlaceholder
        )
        XCTAssertEqual(
            IssueRowSubtitlePolicy.displayText(
                preview: "修复侧栏未读",
                activeIssueId: uuid,
                isHydrating: true
            ),
            "修复侧栏未读"
        )
        XCTAssertFalse(IssueRowSubtitlePolicy.isRawIdentifier("ACM-1", activeIssueId: uuid))
    }

    // MARK: - P1 #9 markdown

    func testMarkdownNestedListsAndMarkupNextToFencesDoNotLeakTokens() {
        let sample = """
        - parent
          - - **child** uses `code`
        See **status** ```json
        {"ok":true}
        ```
        **after** the fence `id`
        """
        let blocks = MarkdownDocumentParser.parse(sample)
        let lists = blocks.compactMap { block -> [MarkdownListItem]? in
            if case .unorderedList(let items) = block { return items }
            return nil
        }
        let items = lists.flatMap { $0 }
        XCTAssertTrue(items.contains { $0.indentLevel >= 2 && $0.text.contains("**child**") && $0.text.contains("`code`") })
        XCTAssertTrue(blocks.contains { block in
            if case .codeBlock(let language, let code) = block {
                return language == "json" && code.contains("\"ok\"")
            }
            return false
        })
        for item in items {
            let plain = MarkdownInlineRepair.plainText(in: item.text)
            XCTAssertFalse(MarkdownInlineRepair.containsRawTokens(plain), plain)
        }
        let prose = blocks.compactMap { block -> String? in
            if case .paragraph(let text) = block { return text }
            return nil
        }.joined(separator: "\n")
        XCTAssertFalse(prose.contains("```"))
        let repaired = MarkdownInlineRepair.plainText(in: prose)
        XCTAssertFalse(MarkdownInlineRepair.containsRawTokens(repaired), repaired)
        XCTAssertTrue(repaired.contains("status"))
        XCTAssertTrue(repaired.contains("after"))
        let spans = MarkdownInlineRepair.spans(in: "**after** the fence `id`")
        XCTAssertTrue(spans.contains { $0.kind == .bold && $0.text == "after" })
        XCTAssertTrue(spans.contains { $0.kind == .code && $0.text == "id" })
    }

    func testOutlineOutsideClickDismissesWhenPointerIsNotOverPopover() {
        XCTAssertTrue(ConversationOutlineHoverPolicy.shouldDismissForOutsideClick(
            isHoveringMinimap: false,
            isHoveringCard: false
        ))
        XCTAssertFalse(ConversationOutlineHoverPolicy.shouldDismissForOutsideClick(
            isHoveringMinimap: true,
            isHoveringCard: false
        ))
        XCTAssertFalse(ConversationOutlineHoverPolicy.shouldDismissForOutsideClick(
            isHoveringMinimap: false,
            isHoveringCard: true
        ))
        XCTAssertGreaterThanOrEqual(ConversationOutlineHoverPolicy.openDelayMilliseconds, 100)
    }
}

extension ChatStore {
    func applyRestMessagesForTesting(_ messages: [ChatMessageItem], for threadId: String) {
        applyRestMessages(messages, for: threadId)
    }
}
