import Foundation

/// Deterministic mock service for SwiftUI previews, offline demos, and unit tests.
///
/// Simulates an end-to-end Multica agent workflow:
/// 1. Streaming `.agentText` reply chunks
/// 2. Live `.liveRunStatus` pill step/elapsed/log progression
/// 3. Interactive `.reviewGate` approval card insertion
/// 4. A unified diff per issue from `MockDiffLibrary`
public struct MockMulticaService: MulticaServiceProtocol, Sendable {
    public let stepDelayNanoseconds: UInt64

    /// Tracks generated run/issue IDs, issue titles, active workspace, and active simulated runs for steering.
    private let simulationState = MockSimulationState()
    private let workspaceLock = NSLock()
    private final class WorkspaceBox: @unchecked Sendable {
        var workspaceId: String = MockMulticaService.sampleServerProfile.workspaceId
    }
    private let workspaceBox = WorkspaceBox()

    public init(stepDelayNanoseconds: UInt64 = 180_000_000) {
        self.stepDelayNanoseconds = stepDelayNanoseconds
    }

    public var activeWorkspaceId: String {
        workspaceLock.withLock { workspaceBox.workspaceId }
    }

    public func setActiveWorkspaceId(_ workspaceId: String) {
        let trimmed = workspaceId.trimmingCharacters(in: .whitespacesAndNewlines)
        workspaceLock.withLock {
            workspaceBox.workspaceId = trimmed.isEmpty ? Self.sampleServerProfile.workspaceId : trimmed
        }
    }

    public static let referenceDate = Date(timeIntervalSince1970: 1_764_800_000)

    public static var sampleServerProfile: ServerProfile {
        ServerProfile(
            id: deterministicUUID("10000000-0000-0000-0000-000000000001"),
            name: "Multica Cloud (Demo)",
            baseURL: ServerProfile.defaultCloudBaseURL,
            apiToken: "",
            workspaceId: "ws-demo-multica",
            workspaceSlug: "demo-workspace"
        )
    }

    public static var sampleSelfHostedProfile: ServerProfile {
        ServerProfile(
            id: deterministicUUID("10000000-0000-0000-0000-000000000002"),
            name: "Self-hosted Lab (Demo)",
            baseURL: URL(string: "https://multica.example.internal") ?? ServerProfile.defaultCloudBaseURL,
            apiToken: "",
            workspaceId: "ws-demo-selfhosted",
            workspaceSlug: "selfhosted-lab"
        )
    }

    public static var demoServerProfiles: [ServerProfile] {
        [sampleServerProfile, sampleSelfHostedProfile]
    }

    public static let sampleRuntimes: [RuntimeNode] = [
        RuntimeNode(
            id: "rt-macbook-local",
            hostname: "macbook-pro-local",
            os: "macOS 15.2",
            status: .online,
            activeRunCount: 1,
            maxConcurrency: 4
        ),
        RuntimeNode(
            id: "rt-cloud-us",
            hostname: "multica-runner-us-01",
            os: "Ubuntu 24.04",
            status: .online,
            activeRunCount: 2,
            maxConcurrency: 8
        ),
        RuntimeNode(
            id: "rt-edge-eu",
            hostname: "multica-runner-eu-02",
            os: "Debian 12",
            status: .unstable,
            activeRunCount: 1,
            maxConcurrency: 2
        ),
    ]

    public static let sampleAgents: [AgentContact] = [
        AgentContact(
            id: "agent-lead",
            name: "Lead Bot",
            role: "claude",
            model: "claude-sonnet-4",
            runtimeId: "rt-cloud-us",
            status: .waitingReview,
            avatarSymbol: "sparkles",
            avatarEmoji: "🧠",
            descriptionText: "负责需求拆解、架构评审与多 Agent 协作调度。",
            thinkingLevel: "high",
            runtimeMode: "cloud",
            skills: ["architecture", "code-review", "swift-6"],
            ownerName: "Alex Chen",
            visibility: "workspace"
        ),
        AgentContact(
            id: "agent-codex",
            name: "Codex Worker",
            role: "codex",
            model: "gpt-5-codex",
            runtimeId: "rt-macbook-local",
            status: .running,
            avatarSymbol: "terminal",
            avatarEmoji: "🦊",
            descriptionText: "专注后端迁移、自动化测试与 CI 故障排查。",
            thinkingLevel: "medium",
            runtimeMode: "local",
            skills: ["postgres", "migrations", "testing", "ci"],
            ownerName: "Alex Chen",
            visibility: "workspace"
        ),
        AgentContact(
            id: "agent-cursor",
            name: "Cursor Reviewer",
            role: "cursor",
            model: "cursor-fast",
            runtimeId: "rt-cloud-us",
            status: .idle,
            avatarSymbol: "chevron.left.forwardslash.chevron.right",
            descriptionText: "代码风格与安全隐患静态检查助手。",
            runtimeMode: "cloud",
            skills: ["security-review", "swiftui"],
            ownerName: "Mika Team",
            visibility: "workspace"
        ),
        AgentContact(
            id: "agent-ops",
            name: "Ops Guardian",
            role: "claude",
            model: "claude-haiku-4",
            runtimeId: "rt-edge-eu",
            status: .offline,
            avatarSymbol: "shield.lefthalf.filled",
            descriptionText: "生产环境巡检与值班告警值守。",
            runtimeMode: "local",
            skills: ["observability"],
            visibility: "private"
        ),
    ]

    public static let sampleThreads: [ChatThread] = [
        ChatThread(
            id: "thread-lead",
            title: "Lead Bot",
            isGroup: false,
            participants: [sampleAgents[0]],
            activeIssueId: "ISS-1042",
            unreadCount: 1,
            lastActivityAt: referenceDate.addingTimeInterval(-90)
        ),
        ChatThread(
            id: "thread-codex",
            title: "Codex Worker",
            isGroup: false,
            participants: [sampleAgents[1]],
            activeIssueId: "ISS-1045",
            unreadCount: 0,
            lastActivityAt: referenceDate.addingTimeInterval(-300)
        ),
        ChatThread(
            id: "thread-squad",
            title: "Release Squad",
            isGroup: true,
            participants: [sampleAgents[0], sampleAgents[1], sampleAgents[2]],
            activeIssueId: "ISS-1050",
            unreadCount: 2,
            lastActivityAt: referenceDate.addingTimeInterval(-900)
        ),
        ChatThread(
            id: "issue:ISS-CONTENT",
            title: "爱买 AI 内容板块设计探讨",
            isGroup: false,
            kind: .issue,
            participants: [sampleAgents[0]],
            activeIssueId: "ISS-CONTENT",
            issueIdentifier: "ISS-CONTENT",
            unreadCount: 0,
            lastActivityAt: referenceDate.addingTimeInterval(-1200)
        ),
    ]

    private static let authDiffStats = MockDiffLibrary.stats(forIssueId: MockDiffLibrary.authIssueId)

    public static func sampleMessages(for threadId: String) -> [ChatMessageItem] {
        switch threadId {
        case "thread-lead":
            return [
                .userPrompt(
                    id: deterministicUUID("20000000-0000-0000-0000-000000000001"),
                    createdAt: referenceDate.addingTimeInterval(-240),
                    text: "Refactor the auth middleware timeout and add retry backoff tests."
                ),
                .agentText(
                    id: deterministicUUID("20000000-0000-0000-0000-000000000002"),
                    createdAt: referenceDate.addingTimeInterval(-210),
                    senderAgentId: "agent-lead",
                    senderName: "Lead Bot",
                    markdown: "I analyzed `AuthMiddleware.swift` and added bounded exponential backoff with jitter. Running verification now.",
                    isStreaming: false
                ),
                .liveRunStatus(
                    id: deterministicUUID("20000000-0000-0000-0000-000000000003"),
                    createdAt: referenceDate.addingTimeInterval(-160),
                    senderAgentId: "agent-lead",
                    senderName: "Lead Bot",
                    runId: "run-901",
                    currentStep: "All 24 unit tests passed",
                    elapsedSeconds: 38,
                    logs: [
                        "[info] Checking out branch fix/auth-timeout",
                        "[exec] swift build",
                        "Compiling Auth AuthMiddleware.swift",
                        "Compiling Auth RetryPolicy.swift",
                        "\u{1B}[33mwarning:\u{1B}[0m 'TimeInterval' timeout is deprecated, use Duration",
                        "\u{1B}[1mBuild complete!\u{1B}[0m (4.87s)",
                        "[exec] swift test --filter AuthMiddlewareTests",
                        "Test Case 'AuthMiddlewareTests.testValidTokenPassesThrough' \u{1B}[32mpassed\u{1B}[0m (0.012 seconds)",
                        "Test Case 'AuthMiddlewareTests.testStalledValidatorTimesOut' \u{1B}[32mpassed\u{1B}[0m (0.061 seconds)",
                        "Test Case 'AuthMiddlewareTests.testTransientFailureIsRetriedWithBackoff' \u{1B}[32mpassed\u{1B}[0m (0.438 seconds)",
                        "[ok] Executed 24 tests, with 0 failures in 3.412s",
                    ],
                    isCompleted: true
                ),
                .reviewGate(
                    id: deterministicUUID("20000000-0000-0000-0000-000000000004"),
                    createdAt: referenceDate.addingTimeInterval(-90),
                    senderAgentId: "agent-lead",
                    senderName: "Lead Bot",
                    issueId: MockDiffLibrary.authIssueId,
                    title: "Fix auth middleware timeout & retry backoff",
                    filesChanged: authDiffStats.filesChanged,
                    additions: authDiffStats.additions,
                    deletions: authDiffStats.deletions,
                    summary: "Adds a configurable timeout guard, exponential retry backoff with jitter, and timeout/retry test cases.",
                    status: .pending
                ),
            ]

        case "issue:ISS-CONTENT":
            return [
                .agentText(
                    id: deterministicUUID("20000000-0000-0000-0000-000000000031"),
                    createdAt: referenceDate.addingTimeInterval(-80),
                    senderAgentId: "agent-lead",
                    senderName: "Lead Bot",
                    markdown: "内容板块先分成选题、撰写和发布三段。内容板块的验收标准需要单独列出来。",
                    sourceCommentId: "c-content-root",
                    parentCommentId: nil
                ),
                .userPrompt(
                    id: deterministicUUID("20000000-0000-0000-0000-000000000032"),
                    createdAt: referenceDate.addingTimeInterval(-50),
                    text: "内容板块的发布节奏按周更，先不要改选题流程。",
                    sourceCommentId: "c-content-reply",
                    parentCommentId: "c-content-root"
                ),
            ]

        case "thread-codex":
            return [
                .userPrompt(
                    id: deterministicUUID("20000000-0000-0000-0000-000000000011"),
                    createdAt: referenceDate.addingTimeInterval(-420),
                    text: "Upgrade the database migration runner to support dry-run mode."
                ),
                .liveRunStatus(
                    id: deterministicUUID("20000000-0000-0000-0000-000000000012"),
                    createdAt: referenceDate.addingTimeInterval(-340),
                    senderAgentId: "agent-codex",
                    senderName: "Codex Worker",
                    runId: "run-904",
                    currentStep: "Running integration suite: npm run test",
                    elapsedSeconds: 22,
                    logs: [
                        "[info] Preparing ephemeral postgres container",
                        "[exec] npm run test -- --runInBand",
                        "\u{1B}[32m PASS \u{1B}[0m test/migrations/dry-run.test.ts",
                        "\u{1B}[32m PASS \u{1B}[0m test/migrations/rollback.test.ts",
                        "\u{1B}[36m RUNS \u{1B}[0m test/migrations/019-drop-legacy-index.test.ts",
                    ],
                    isCompleted: false
                ),
                .blockerQuestion(
                    id: deterministicUUID("20000000-0000-0000-0000-000000000013"),
                    createdAt: referenceDate.addingTimeInterval(-300),
                    senderAgentId: "agent-codex",
                    senderName: "Codex Worker",
                    issueId: "ISS-1045",
                    prompt: "Migration 019 drops legacy index `idx_tokens_v1`. Should I run it with `CONCURRENTLY` to avoid write locks?",
                    options: [
                        "Use CONCURRENTLY (Recommended)",
                        "Run standard DROP INDEX",
                        "Skip index drop for now",
                    ],
                    selectedOption: nil
                ),
            ]

        case "thread-squad":
            return [
                .userPrompt(
                    id: deterministicUUID("20000000-0000-0000-0000-000000000021"),
                    createdAt: referenceDate.addingTimeInterval(-960),
                    text: "@LeadBot @CodexWorker Prepare the v1.4 release checklist and verify Swift 6 strict concurrency."
                ),
                .agentText(
                    id: deterministicUUID("20000000-0000-0000-0000-000000000022"),
                    createdAt: referenceDate.addingTimeInterval(-900),
                    senderAgentId: "agent-lead",
                    senderName: "Lead Bot",
                    markdown: "Coordinating with **Codex Worker** and **Cursor Reviewer**. I will compile release notes while Codex checks the Swift 6 build matrix.",
                    isStreaming: false
                ),
            ]

        default:
            return []
        }
    }

    // MARK: - Self-Hosted Demo Workspace Dataset

    public static let selfHostedRuntimes: [RuntimeNode] = [
        RuntimeNode(
            id: "rt-homelab-studio",
            hostname: "homelab-mac-studio",
            os: "macOS 15.3",
            status: .online,
            activeRunCount: 2,
            maxConcurrency: 6
        ),
        RuntimeNode(
            id: "rt-k8s-worker-01",
            hostname: "k8s-worker-01.internal",
            os: "Ubuntu 24.04",
            status: .online,
            activeRunCount: 1,
            maxConcurrency: 4
        ),
    ]

    public static let selfHostedAgents: [AgentContact] = [
        AgentContact(
            id: "agent-infra-lead",
            name: "Infra Lead",
            role: "claude",
            model: "claude-opus-4",
            runtimeId: "rt-homelab-studio",
            status: .idle,
            avatarSymbol: "server.rack",
            avatarEmoji: "🛠️",
            descriptionText: "负责私有集群升级、部署编排与灰度发布决策。",
            thinkingLevel: "high",
            runtimeMode: "local",
            skills: ["kubernetes", "terraform", "rollout"],
            ownerName: "Platform Team",
            visibility: "workspace"
        ),
        AgentContact(
            id: "agent-k8s-op",
            name: "K8s Operator",
            role: "codex",
            model: "gpt-5-codex",
            runtimeId: "rt-k8s-worker-01",
            status: .waitingReview,
            avatarSymbol: "cube.transparent",
            avatarEmoji: "🚢",
            descriptionText: "自动化执行集群巡检、Helm Chart 升级与回滚校验。",
            thinkingLevel: "medium",
            runtimeMode: "local",
            skills: ["helm", "k8s", "prometheus"],
            ownerName: "Platform Team",
            visibility: "workspace"
        ),
    ]

    public static let selfHostedThreads: [ChatThread] = [
        ChatThread(
            id: "thread-infra-lead",
            title: "Infra Lead",
            isGroup: false,
            kind: .directChat,
            participants: [selfHostedAgents[0]],
            activeIssueId: "INFRA-209",
            unreadCount: 1,
            lastActivityAt: referenceDate.addingTimeInterval(-45),
            isPinned: true
        ),
        ChatThread(
            id: "issue:INFRA-209",
            title: "Upgrade Ingress NGINX to v1.12 with canary verification",
            isGroup: false,
            kind: .issue,
            participants: [selfHostedAgents[1]],
            activeIssueId: "INFRA-209",
            issueIdentifier: "INFRA-209",
            unreadCount: 1,
            lastActivityAt: referenceDate.addingTimeInterval(-120)
        ),
        ChatThread(
            id: "thread-platform-squad",
            title: "Platform Ops Squad",
            isGroup: true,
            kind: .squad,
            participants: selfHostedAgents,
            activeIssueId: nil,
            unreadCount: 0,
            lastActivityAt: referenceDate.addingTimeInterval(-600)
        ),
    ]

    public static func selfHostedMessages(for threadId: String) -> [ChatMessageItem] {
        switch threadId {
        case "thread-infra-lead":
            return [
                .userPrompt(
                    id: deterministicUUID("30000000-0000-0000-0000-000000000001"),
                    createdAt: referenceDate.addingTimeInterval(-320),
                    text: "帮我看下集群 Ingress 升级方案，给出灰度策略建议。"
                ),
                .agentText(
                    id: deterministicUUID("30000000-0000-0000-0000-000000000002"),
                    createdAt: referenceDate.addingTimeInterval(-180),
                    senderAgentId: "agent-infra-lead",
                    senderName: "Infra Lead",
                    markdown: """
                    已完成预检，当前 `homelab-mac-studio` 与 `k8s-worker-01` 均处于健康在线状态。

                    ```yaml
                    strategy:
                      canaryWeight: 10
                      verifyLatencyP99Ms: 120
                    ```

                    请问你希望按哪种方案推进下一步？

                    A. 10% 灰度放量并持续观测 15 分钟（推荐）
                    B. 直接全量切换并保留一键回滚快照
                    C. 仅在 staging 环境演练，暂不动生产流量
                    """,
                    isStreaming: false
                ),
            ]
        case "issue:INFRA-209":
            return [
                .agentText(
                    id: deterministicUUID("30000000-0000-0000-0000-000000000010"),
                    createdAt: referenceDate.addingTimeInterval(-200),
                    senderAgentId: "agent-k8s-op",
                    senderName: "K8s Operator",
                    markdown: "Ingress 升级方案已经整理好，内容板块包括灰度权重、回滚快照和验收检查。",
                    sourceCommentId: "c-infra-root",
                    parentCommentId: nil
                ),
                .userPrompt(
                    id: deterministicUUID("30000000-0000-0000-0000-000000000012"),
                    createdAt: referenceDate.addingTimeInterval(-160),
                    text: "先按 10% 灰度推进，内容板块里的回滚步骤请保留。",
                    sourceCommentId: "c-infra-reply",
                    parentCommentId: "c-infra-root"
                ),
                .reviewGate(
                    id: deterministicUUID("30000000-0000-0000-0000-000000000011"),
                    createdAt: referenceDate.addingTimeInterval(-120),
                    senderAgentId: "agent-k8s-op",
                    senderName: "K8s Operator",
                    issueId: "INFRA-209",
                    title: "Upgrade Ingress NGINX to v1.12 with canary verification",
                    filesChanged: 4,
                    additions: 86,
                    deletions: 21,
                    summary: "Updated Helm values, canary weight policy, and automated rollback smoke tests.",
                    status: .pending
                ),
            ]
        case "thread-platform-squad":
            return [
                .agentText(
                    id: deterministicUUID("30000000-0000-0000-0000-000000000021"),
                    createdAt: referenceDate.addingTimeInterval(-600),
                    senderAgentId: "agent-infra-lead",
                    senderName: "Infra Lead",
                    markdown: "Self-hosted Lab 集群巡检完成，所有节点运行正常。",
                    isStreaming: false
                ),
            ]
        default:
            return []
        }
    }

    public func fetchAgents() async throws -> [AgentContact] {
        activeWorkspaceId == Self.sampleSelfHostedProfile.workspaceId
            ? Self.selfHostedAgents
            : Self.sampleAgents
    }

    public func fetchRuntimes() async throws -> [RuntimeNode] {
        activeWorkspaceId == Self.sampleSelfHostedProfile.workspaceId
            ? Self.selfHostedRuntimes
            : Self.sampleRuntimes
    }

    public static let sampleProjects: [MulticaProject] = [
        MulticaProject(id: "proj-agent-atlas", name: "Agent Atlas", icon: "🧭", status: "active"),
        MulticaProject(id: "proj-product-watch", name: "独立产品观察", icon: "folder", status: "active"),
        MulticaProject(id: "proj-9router", name: "9router", icon: "folder", status: "active"),
        MulticaProject(id: "proj-multica-bot", name: "MulticaBot", icon: "sparkles", status: "active"),
    ]

    public func fetchProjects() async throws -> [MulticaProject] {
        Self.sampleProjects
    }

    public func updateChatSessionProject(sessionId: String, projectId: String?) async throws {
        await simulationState.setProjectId(projectId, forSessionId: sessionId)
    }

    public func updateChatSessionTitle(sessionId: String, title: String) async throws {
        guard let normalized = ChatSessionRenamePolicy.normalizedTitle(title) else {
            throw MulticaAPIError.httpError(statusCode: 400, code: "invalid_title", message: "标题不能为空")
        }
        await simulationState.setTitle(normalized, forSessionId: sessionId)
    }

    public func fetchThreads() async throws -> [ChatThread] {
        let workspaceId = activeWorkspaceId
        let base = workspaceId == Self.sampleSelfHostedProfile.workspaceId
            ? Self.selfHostedThreads
            : Self.sampleThreads
        let created = await simulationState.createdThreads(forWorkspaceId: workspaceId)
        let projectOverrides = await simulationState.allProjectOverrides()
        let titleOverrides = await simulationState.allTitleOverrides()
        var seen = Set<String>()
        return (created + base)
            .filter { seen.insert($0.id).inserted }
            .map { thread in
                let key = ChatThread.extractResourceId(from: thread.id)
                var copy = thread
                if let override = projectOverrides[key] {
                    copy.projectId = override
                }
                if let title = titleOverrides[key] {
                    copy.title = title
                }
                return copy
            }
            .sorted { $0.lastActivityAt > $1.lastActivityAt }
    }

    public func createChatSession(agentId: String, title: String? = nil) async throws -> ChatThread {
        let workspaceId = activeWorkspaceId
        let agents = try await fetchAgents()
        guard let agent = agents.first(where: { $0.id == agentId })
            ?? (Self.sampleAgents + Self.selfHostedAgents).first(where: { $0.id == agentId }) else {
            throw MulticaAPIError.notFound(message: "未找到指定的 Agent")
        }
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = (cleanTitle?.isEmpty == false) ? cleanTitle! : agent.name
        return await simulationState.createThread(
            workspaceId: workspaceId,
            agent: agent,
            title: resolvedTitle
        )
    }

    public func fetchMessages(for threadId: String) async throws -> [ChatMessageItem] {
        if activeWorkspaceId == Self.sampleSelfHostedProfile.workspaceId {
            return Self.selfHostedMessages(for: threadId)
        }
        return Self.sampleMessages(for: threadId)
    }

    public func fetchIssueThread(identifierOrId: String) async throws -> ChatThread? {
        let trimmed = identifierOrId.trimmingCharacters(in: .whitespacesAndNewlines)
        let pool = Self.sampleThreads + Self.selfHostedThreads
        return pool.first { thread in
            thread.kind == .issue && (
                thread.issueIdentifier?.caseInsensitiveCompare(trimmed) == .orderedSame
                    || thread.activeIssueId?.caseInsensitiveCompare(trimmed) == .orderedSame
                    || ChatThread.extractResourceId(from: thread.id).caseInsensitiveCompare(trimmed) == .orderedSame
            )
        }
    }

    public func sendMessage(
        text: String,
        attachments: [URL],
        in threadId: String
    ) async throws -> AsyncStream<ChatStreamUpdate> {
        try await sendMessage(text: text, attachments: attachments, in: threadId, parentCommentId: nil)
    }

    public func sendMessage(
        text: String,
        attachments: [URL],
        in threadId: String,
        parentCommentId: String?
    ) async throws -> AsyncStream<ChatStreamUpdate> {
        let trimmedPrompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachmentCount = attachments.count
        let delay = stepDelayNanoseconds
        let createdThread = await simulationState.createdThread(withId: threadId)
        let allMockThreads = Self.sampleThreads + Self.selfHostedThreads
        let allMockAgents = Self.sampleAgents + Self.selfHostedAgents
        let primaryAgent = createdThread?.primaryAgent
            ?? allMockThreads
                .first(where: { $0.id == threadId })?
                .primaryAgent
            ?? allMockAgents[0]

        let agentId = primaryAgent.id
        let agentName = primaryAgent.name
        let replyMessageId = UUID()
        let runMessageId = UUID()
        let reviewMessageId = UUID()
        let reviewTitle = trimmedPrompt.isEmpty ? "Proposed Changes" : trimmedPrompt
        let state = simulationState
        let (runId, issueId) = await state.allocateRun(
            threadId: threadId,
            title: reviewTitle,
            runMessageId: runMessageId
        )
        let diffStats = MockDiffLibrary.stats(forIssueId: issueId, title: reviewTitle)

        return AsyncStream { continuation in
            let task = Task {
                func pause() async {
                    guard delay > 0 else { return }
                    try? await Task.sleep(nanoseconds: delay)
                }

                continuation.yield(.agentStatusChanged(agentId: agentId, status: .running))

                let issueReplyParent = threadId.hasPrefix(ChatThread.issueIDPrefix) ? parentCommentId : nil
                let initialReply = ChatMessageItem.agentText(
                    id: replyMessageId,
                    senderAgentId: agentId,
                    senderName: agentName,
                    markdown: "On it — analyzing your request",
                    isStreaming: true,
                    sourceCommentId: threadId.hasPrefix(ChatThread.issueIDPrefix) ? "mock-\(replyMessageId.uuidString)" : nil,
                    parentCommentId: issueReplyParent
                )
                continuation.yield(.upsertMessage(initialReply))

                await pause()
                guard !Task.isCancelled else {
                    await state.cancelRun(runId: runId)
                    continuation.finish()
                    return
                }

                let attachmentNote = attachmentCount > 0 ? " (with \(attachmentCount) attachment(s))" : ""
                continuation.yield(
                    .appendAgentTextDelta(
                        messageId: replyMessageId,
                        delta: "\(attachmentNote): **\"\(trimmedPrompt)\"**.",
                        isStreaming: true
                    )
                )

                await pause()
                guard !Task.isCancelled else {
                    await state.cancelRun(runId: runId)
                    continuation.finish()
                    return
                }

                continuation.yield(
                    .appendAgentTextDelta(
                        messageId: replyMessageId,
                        delta: "\n\nDispatching a run on `\(primaryAgent.runtimeId)` and streaming progress below.",
                        isStreaming: false
                    )
                )

                await pause()
                guard !Task.isCancelled else {
                    await state.cancelRun(runId: runId)
                    continuation.finish()
                    return
                }

                let initialStep = "Inspecting workspace & git status"
                let initialRun = ChatMessageItem.liveRunStatus(
                    id: runMessageId,
                    senderAgentId: agentId,
                    senderName: agentName,
                    runId: runId,
                    currentStep: initialStep,
                    elapsedSeconds: 4,
                    logs: ["[info] Attached to runtime \(primaryAgent.runtimeId)"],
                    isCompleted: false
                )
                await state.markPillCreated(runId: runId, step: initialStep, elapsedSeconds: 4)
                continuation.yield(.upsertMessage(initialRun))

                await pause()
                guard !Task.isCancelled else {
                    await state.cancelRun(runId: runId)
                    continuation.finish()
                    return
                }

                let secondStep = "Applying patch & running swift test"
                await state.updateProgress(runId: runId, step: secondStep, elapsedSeconds: 19)
                continuation.yield(
                    .updateRunStatus(
                        messageId: runMessageId,
                        runId: runId,
                        currentStep: secondStep,
                        elapsedSeconds: 19,
                        appendLog: "[exec] swift test --parallel",
                        isCompleted: false
                    )
                )

                await pause()
                guard !Task.isCancelled else {
                    await state.cancelRun(runId: runId)
                    continuation.finish()
                    return
                }

                // If steering messages arrived before or during execution, fold them into a
                // follow-up verification step before completing the run.
                let pendingSteers = await state.drainPendingSteers(for: runId)
                var completionElapsed = 36
                if let latestSteer = pendingSteers.last {
                    let steerStep = "Applying steered guidance & re-verifying"
                    let steerElapsed = await state.advanceElapsed(for: runId, minimum: 29)
                    for steer in pendingSteers where !steer.alreadyLogged {
                        continuation.yield(
                            .updateRunStatus(
                                messageId: runMessageId,
                                runId: runId,
                                currentStep: "Steered run: \(steer.prompt)",
                                elapsedSeconds: steerElapsed,
                                appendLog: "[steer] Injected user guidance: \(steer.prompt)",
                                isCompleted: false
                            )
                        )
                    }
                    await state.updateProgress(runId: runId, step: steerStep, elapsedSeconds: steerElapsed + 2)
                    continuation.yield(
                        .updateRunStatus(
                            messageId: runMessageId,
                            runId: runId,
                            currentStep: steerStep,
                            elapsedSeconds: steerElapsed + 2,
                            appendLog: "[exec] Re-running verification with guidance: \(latestSteer.prompt)",
                            isCompleted: false
                        )
                    )
                    await pause()
                    guard !Task.isCancelled else {
                        await state.cancelRun(runId: runId)
                        continuation.finish()
                        return
                    }
                    completionElapsed = max(completionElapsed, steerElapsed + 8)
                }

                let completedStep = "All 14 verification checks passed"
                let finalElapsed = await state.markCompleted(
                    runId: runId,
                    step: completedStep,
                    elapsedSeconds: completionElapsed
                )
                continuation.yield(
                    .updateRunStatus(
                        messageId: runMessageId,
                        runId: runId,
                        currentStep: completedStep,
                        elapsedSeconds: finalElapsed,
                        appendLog: "[ok] Test Suite 'MulticaCoreTests' \u{1B}[32mpassed\u{1B}[0m (14/14).",
                        isCompleted: true
                    )
                )

                await pause()
                guard !Task.isCancelled else {
                    continuation.finish()
                    return
                }

                let reviewCard = ChatMessageItem.reviewGate(
                    id: reviewMessageId,
                    senderAgentId: agentId,
                    senderName: agentName,
                    issueId: issueId,
                    title: reviewTitle,
                    filesChanged: diffStats.filesChanged,
                    additions: diffStats.additions,
                    deletions: diffStats.deletions,
                    summary: "Completed implementation and verified automated checks. Ready for your approval.",
                    status: .pending
                )
                continuation.yield(.upsertMessage(reviewCard))
                continuation.yield(.agentStatusChanged(agentId: agentId, status: .waitingReview))
                continuation.finish()
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func steerAgent(
        text: String,
        attachments: [URL],
        in threadId: String,
        runId: String?
    ) async throws -> AsyncStream<ChatStreamUpdate> {
        let trimmedPrompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachmentCount = attachments.count
        let delay = stepDelayNanoseconds
        let createdThread = await simulationState.createdThread(withId: threadId)
        let allMockThreads = Self.sampleThreads + Self.selfHostedThreads
        let allMockAgents = Self.sampleAgents + Self.selfHostedAgents
        let primaryAgent = createdThread?.primaryAgent
            ?? allMockThreads
                .first(where: { $0.id == threadId })?
                .primaryAgent
            ?? allMockAgents[0]

        let agentId = primaryAgent.id
        let agentName = primaryAgent.name
        let state = simulationState
        let activeSimulatedRunId = await state.activeRunId(for: threadId)
        let resolvedRunId: String? = runId ?? activeSimulatedRunId ?? (threadId == "thread-codex" ? "run-904" : nil)
        let ackMessageId = UUID()
        let fallbackRunMessageId = UUID()

        let initialDisposition: MockSimulationState.SteerDisposition?
        if let resolvedRunId {
            initialDisposition = await state.registerSteer(trimmedPrompt, for: resolvedRunId)
        } else {
            initialDisposition = nil
        }

        return AsyncStream { continuation in
            let task = Task {
                func pause() async {
                    guard delay > 0 else { return }
                    try? await Task.sleep(nanoseconds: delay)
                }

                let attachmentSuffix = attachmentCount > 0 ? " (\(attachmentCount) attachment(s))" : ""
                let ackMarkdown: String
                if let resolvedRunId {
                    ackMarkdown = "Steer received for `\(resolvedRunId)`\(attachmentSuffix): applying **\"\(trimmedPrompt)\"** to the active run."
                } else {
                    ackMarkdown = "Guidance noted\(attachmentSuffix): **\"\(trimmedPrompt)\"**."
                }
                let ack = ChatMessageItem.agentText(
                    id: ackMessageId,
                    senderAgentId: agentId,
                    senderName: agentName,
                    markdown: ackMarkdown,
                    isStreaming: false
                )
                continuation.yield(.upsertMessage(ack))

                guard let resolvedRunId else {
                    continuation.finish()
                    return
                }

                await pause()
                guard !Task.isCancelled else {
                    continuation.finish()
                    return
                }

                let disposition: MockSimulationState.SteerDisposition
                if case .standalone = initialDisposition {
                    disposition = .standalone
                } else {
                    disposition = await state.postPauseSteerDisposition(for: resolvedRunId, prompt: trimmedPrompt)
                }

                switch disposition {
                case .activeWithPill(let messageId, let nextElapsed):
                    continuation.yield(
                        .updateRunStatus(
                            messageId: messageId,
                            runId: resolvedRunId,
                            currentStep: "Steered run: \(trimmedPrompt)",
                            elapsedSeconds: nextElapsed,
                            appendLog: "[steer] Injected user guidance: \(trimmedPrompt)",
                            isCompleted: false
                        )
                    )

                case .queuedBeforePill:
                    // `sendMessage` has not created the pill yet and will apply the queued
                    // steer once its pill starts; do not spawn a duplicate or orphan pill.
                    break

                case .alreadyCompleted(let messageId, let completedStep, let completedElapsed):
                    // Late steer arrived after completion: record the note without reopening the spinner.
                    continuation.yield(
                        .updateRunStatus(
                            messageId: messageId,
                            runId: resolvedRunId,
                            currentStep: completedStep,
                            elapsedSeconds: completedElapsed,
                            appendLog: "[steer] Noted late guidance after completion: \(trimmedPrompt)",
                            isCompleted: true
                        )
                    )

                case .standalone:
                    continuation.yield(
                        .updateRunStatus(
                            messageId: fallbackRunMessageId,
                            runId: resolvedRunId,
                            currentStep: "Steered run: \(trimmedPrompt)",
                            elapsedSeconds: 28,
                            appendLog: "[steer] Injected user guidance: \(trimmedPrompt)",
                            isCompleted: false
                        )
                    )

                    await pause()
                    guard !Task.isCancelled else {
                        continuation.finish()
                        return
                    }

                    continuation.yield(
                        .updateRunStatus(
                            messageId: fallbackRunMessageId,
                            runId: resolvedRunId,
                            currentStep: "Steered verification completed",
                            elapsedSeconds: 34,
                            appendLog: "[ok] Applied guidance and finished checks.",
                            isCompleted: true
                        )
                    )
                    continuation.yield(.agentStatusChanged(agentId: agentId, status: .idle))
                }

                continuation.finish()
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func submitReviewDecision(
        _ decision: ReviewDecision,
        for issueId: String,
        in threadId: String,
        comment: String?
    ) async throws {
        _ = (decision, issueId, threadId, comment)
    }

    public func answerBlocker(
        option: String,
        for issueId: String,
        in threadId: String
    ) async throws {
        _ = (option, issueId, threadId)
    }

    public func fetchDiff(forIssueId issueId: String, in threadId: String) async throws -> String {
        _ = threadId
        // Half a step, so the loading state is visible in Mock mode without dragging tests.
        if stepDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: stepDelayNanoseconds / 2)
        }
        let title = await simulationState.title(for: issueId)
        return MockDiffLibrary.unifiedDiff(forIssueId: issueId, title: title)
    }

    private static func deterministicUUID(_ raw: String) -> UUID {
        UUID(uuidString: raw) ?? UUID()
    }

    private static func safeURL(_ raw: String) -> URL {
        URL(string: raw) ?? URL(fileURLWithPath: "/")
    }
}

private actor MockSimulationState {
    struct PendingSteer: Sendable {
        let prompt: String
        var alreadyLogged: Bool
    }

    struct ActiveRun {
        let runId: String
        let threadId: String
        let runMessageId: UUID
        var pillCreated: Bool = false
        var isCompleted: Bool = false
        var currentStep: String = ""
        var elapsedSeconds: Int = 0
        var pendingSteers: [PendingSteer] = []
    }

    enum SteerDisposition: Sendable {
        case activeWithPill(messageId: UUID, nextElapsed: Int)
        case queuedBeforePill
        case alreadyCompleted(messageId: UUID, step: String, elapsedSeconds: Int)
        case standalone
    }

    private let sessionTag: String
    private var nextRunSequence: Int = 0
    private var nextSessionSequence: Int = 0
    private var nextIssueNumber: Int
    private var titles: [String: String] = [:]
    private var runsById: [String: ActiveRun] = [:]
    private var latestActiveRunIdByThread: [String: String] = [:]
    private var createdThreadsByWorkspace: [String: [ChatThread]] = [:]
    private var projectIdBySessionId: [String: String?] = [:]
    private var titleBySessionId: [String: String] = [:]

    init() {
        self.sessionTag = String(UUID().uuidString.prefix(6)).lowercased()
        self.nextIssueNumber = Int.random(in: 2000...8999)
    }

    func createThread(workspaceId: String, agent: AgentContact, title: String) -> ChatThread {
        nextSessionSequence += 1
        let sessionId = "mock-session-\(sessionTag)-\(nextSessionSequence)"
        let thread = ChatThread(
            id: ChatThread.directChatThreadId(sessionId: sessionId),
            title: title,
            isGroup: false,
            kind: .directChat,
            participants: [agent],
            activeIssueId: nil,
            issueIdentifier: nil,
            unreadCount: 0,
            lastActivityAt: Date(),
            isPinned: false
        )
        createdThreadsByWorkspace[workspaceId, default: []].insert(thread, at: 0)
        return thread
    }

    func createdThreads(forWorkspaceId workspaceId: String) -> [ChatThread] {
        createdThreadsByWorkspace[workspaceId] ?? []
    }

    func setProjectId(_ projectId: String?, forSessionId sessionId: String) {
        let key = ChatThread.extractResourceId(from: sessionId)
        projectIdBySessionId[key] = projectId
    }

    func allProjectOverrides() -> [String: String?] {
        projectIdBySessionId
    }

    func setTitle(_ title: String, forSessionId sessionId: String) {
        let key = ChatThread.extractResourceId(from: sessionId)
        titleBySessionId[key] = title
    }

    func allTitleOverrides() -> [String: String] {
        titleBySessionId
    }

    func createdThread(withId threadId: String) -> ChatThread? {
        for list in createdThreadsByWorkspace.values {
            if let match = list.first(where: { $0.id == threadId }) {
                return match
            }
        }
        return nil
    }

    func allocateRun(threadId: String, title: String, runMessageId: UUID) -> (runId: String, issueId: String) {
        nextRunSequence += 1
        nextIssueNumber += 1
        let runId = "run-sim-\(sessionTag)-\(nextRunSequence)"
        let issueId = "ISS-\(nextIssueNumber)"
        titles[issueId] = title
        runsById[runId] = ActiveRun(
            runId: runId,
            threadId: threadId,
            runMessageId: runMessageId
        )
        latestActiveRunIdByThread[threadId] = runId
        return (runId, issueId)
    }

    func title(for issueId: String) -> String? {
        titles[issueId]
    }

    func activeRunId(for threadId: String) -> String? {
        guard let runId = latestActiveRunIdByThread[threadId],
              let run = runsById[runId],
              !run.isCompleted else {
            return nil
        }
        return runId
    }

    func markPillCreated(runId: String, step: String, elapsedSeconds: Int) {
        guard var run = runsById[runId] else { return }
        run.pillCreated = true
        run.currentStep = step
        run.elapsedSeconds = max(run.elapsedSeconds, elapsedSeconds)
        runsById[runId] = run
    }

    func updateProgress(runId: String, step: String, elapsedSeconds: Int) {
        guard var run = runsById[runId] else { return }
        run.currentStep = step
        run.elapsedSeconds = max(run.elapsedSeconds, elapsedSeconds)
        runsById[runId] = run
    }

    func advanceElapsed(for runId: String, minimum: Int) -> Int {
        guard var run = runsById[runId] else { return minimum }
        let next = max(run.elapsedSeconds + 2, minimum)
        run.elapsedSeconds = next
        runsById[runId] = run
        return next
    }

    func drainPendingSteers(for runId: String) -> [PendingSteer] {
        guard var run = runsById[runId], !run.pendingSteers.isEmpty else { return [] }
        let steers = run.pendingSteers
        run.pendingSteers = []
        runsById[runId] = run
        return steers
    }

    func markCompleted(runId: String, step: String, elapsedSeconds: Int) -> Int {
        guard var run = runsById[runId] else { return elapsedSeconds }
        run.isCompleted = true
        run.currentStep = step
        run.elapsedSeconds = max(run.elapsedSeconds, elapsedSeconds)
        runsById[runId] = run
        if latestActiveRunIdByThread[run.threadId] == runId {
            latestActiveRunIdByThread.removeValue(forKey: run.threadId)
        }
        return run.elapsedSeconds
    }

    func cancelRun(runId: String) {
        if let run = runsById[runId], latestActiveRunIdByThread[run.threadId] == runId {
            latestActiveRunIdByThread.removeValue(forKey: run.threadId)
        }
        runsById.removeValue(forKey: runId)
    }

    func registerSteer(_ prompt: String, for runId: String) -> SteerDisposition {
        guard var run = runsById[runId] else {
            return .standalone
        }
        if run.isCompleted {
            return .alreadyCompleted(
                messageId: run.runMessageId,
                step: run.currentStep,
                elapsedSeconds: run.elapsedSeconds
            )
        }
        run.pendingSteers.append(PendingSteer(prompt: prompt, alreadyLogged: false))
        runsById[runId] = run
        if run.pillCreated {
            return .activeWithPill(messageId: run.runMessageId, nextElapsed: run.elapsedSeconds + 4)
        }
        return .queuedBeforePill
    }

    func postPauseSteerDisposition(for runId: String, prompt: String) -> SteerDisposition {
        guard var run = runsById[runId] else {
            return .standalone
        }
        if run.isCompleted {
            return .alreadyCompleted(
                messageId: run.runMessageId,
                step: run.currentStep,
                elapsedSeconds: run.elapsedSeconds
            )
        }
        if run.pillCreated {
            let nextElapsed = run.elapsedSeconds + 4
            run.elapsedSeconds = nextElapsed
            run.currentStep = "Steered run: \(prompt)"
            if let index = run.pendingSteers.lastIndex(where: { $0.prompt == prompt && !$0.alreadyLogged }) {
                run.pendingSteers[index].alreadyLogged = true
            }
            runsById[runId] = run
            return .activeWithPill(messageId: run.runMessageId, nextElapsed: nextElapsed)
        }
        return .queuedBeforePill
    }
}
