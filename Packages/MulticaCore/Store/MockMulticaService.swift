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

    /// Titles of issues created by simulated runs, so their diffs can quote the request.
    private let issueTitles = MockIssueTitleRegistry()

    public init(stepDelayNanoseconds: UInt64 = 180_000_000) {
        self.stepDelayNanoseconds = stepDelayNanoseconds
    }

    public static let referenceDate = Date(timeIntervalSince1970: 1_764_800_000)

    public static var sampleServerProfile: ServerProfile {
        ServerProfile(
            id: deterministicUUID("10000000-0000-0000-0000-000000000001"),
            name: "Multica Cloud (Demo)",
            baseURL: safeURL("https://cloud.multica.dev"),
            apiToken: "",
            workspaceId: "ws-demo-multica"
        )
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
            avatarSymbol: "sparkles"
        ),
        AgentContact(
            id: "agent-codex",
            name: "Codex Worker",
            role: "codex",
            model: "gpt-5-codex",
            runtimeId: "rt-macbook-local",
            status: .running,
            avatarSymbol: "terminal"
        ),
        AgentContact(
            id: "agent-cursor",
            name: "Cursor Reviewer",
            role: "cursor",
            model: "cursor-fast",
            runtimeId: "rt-cloud-us",
            status: .idle,
            avatarSymbol: "chevron.left.forwardslash.chevron.right"
        ),
        AgentContact(
            id: "agent-ops",
            name: "Ops Guardian",
            role: "claude",
            model: "claude-haiku-4",
            runtimeId: "rt-edge-eu",
            status: .offline,
            avatarSymbol: "shield.lefthalf.filled"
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

    public func fetchAgents() async throws -> [AgentContact] {
        Self.sampleAgents
    }

    public func fetchRuntimes() async throws -> [RuntimeNode] {
        Self.sampleRuntimes
    }

    public func fetchThreads() async throws -> [ChatThread] {
        Self.sampleThreads
    }

    public func fetchMessages(for threadId: String) async throws -> [ChatMessageItem] {
        Self.sampleMessages(for: threadId)
    }

    public func sendMessage(
        text: String,
        attachments: [URL],
        in threadId: String
    ) async throws -> AsyncStream<ChatStreamUpdate> {
        let trimmedPrompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachmentCount = attachments.count
        let delay = stepDelayNanoseconds
        let primaryAgent = Self.sampleThreads
            .first(where: { $0.id == threadId })?
            .primaryAgent ?? Self.sampleAgents[0]

        let agentId = primaryAgent.id
        let agentName = primaryAgent.name
        let replyMessageId = UUID()
        let runMessageId = UUID()
        let reviewMessageId = UUID()
        let deterministicSeed = trimmedPrompt.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) & 0x7FFF }
        let runId = "run-sim-\((deterministicSeed % 900) + 100)"
        let issueId = "ISS-\((deterministicSeed % 8000) + 1100)"
        let reviewTitle = trimmedPrompt.isEmpty ? "Proposed Changes" : trimmedPrompt
        let diffStats = MockDiffLibrary.stats(forIssueId: issueId, title: reviewTitle)
        await issueTitles.register(title: reviewTitle, for: issueId)

        return AsyncStream { continuation in
            let task = Task {
                func pause() async {
                    guard delay > 0 else { return }
                    try? await Task.sleep(nanoseconds: delay)
                }

                continuation.yield(.agentStatusChanged(agentId: agentId, status: .running))

                let initialReply = ChatMessageItem.agentText(
                    id: replyMessageId,
                    senderAgentId: agentId,
                    senderName: agentName,
                    markdown: "On it — analyzing your request",
                    isStreaming: true
                )
                continuation.yield(.upsertMessage(initialReply))

                await pause()
                guard !Task.isCancelled else {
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
                    continuation.finish()
                    return
                }

                let initialRun = ChatMessageItem.liveRunStatus(
                    id: runMessageId,
                    senderAgentId: agentId,
                    senderName: agentName,
                    runId: runId,
                    currentStep: "Inspecting workspace & git status",
                    elapsedSeconds: 4,
                    logs: ["[info] Attached to runtime \(primaryAgent.runtimeId)"],
                    isCompleted: false
                )
                continuation.yield(.upsertMessage(initialRun))

                await pause()
                guard !Task.isCancelled else {
                    continuation.finish()
                    return
                }

                continuation.yield(
                    .updateRunStatus(
                        messageId: runMessageId,
                        runId: runId,
                        currentStep: "Applying patch & running swift test",
                        elapsedSeconds: 19,
                        appendLog: "[exec] swift test --parallel",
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
                        messageId: runMessageId,
                        runId: runId,
                        currentStep: "All 14 verification checks passed",
                        elapsedSeconds: 36,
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
        let primaryAgent = Self.sampleThreads
            .first(where: { $0.id == threadId })?
            .primaryAgent ?? Self.sampleAgents[0]

        let agentId = primaryAgent.id
        let agentName = primaryAgent.name
        let resolvedRunId = runId ?? "run-904"
        let ackMessageId = UUID()
        let runMessageId = UUID()

        return AsyncStream { continuation in
            let task = Task {
                func pause() async {
                    guard delay > 0 else { return }
                    try? await Task.sleep(nanoseconds: delay)
                }

                let attachmentSuffix = attachmentCount > 0 ? " (\(attachmentCount) attachment(s))" : ""
                let ack = ChatMessageItem.agentText(
                    id: ackMessageId,
                    senderAgentId: agentId,
                    senderName: agentName,
                    markdown: "Steer received for `\(resolvedRunId)`\(attachmentSuffix): applying **\"\(trimmedPrompt)\"** to the active run.",
                    isStreaming: false
                )
                continuation.yield(.upsertMessage(ack))

                await pause()
                guard !Task.isCancelled else {
                    continuation.finish()
                    return
                }

                continuation.yield(
                    .updateRunStatus(
                        messageId: runMessageId,
                        runId: resolvedRunId,
                        currentStep: "Steered run: \(trimmedPrompt)",
                        elapsedSeconds: 28,
                        appendLog: "[steer] Injected user guidance: \(trimmedPrompt)",
                        isCompleted: false
                    )
                )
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
        let title = await issueTitles.title(for: issueId)
        return MockDiffLibrary.unifiedDiff(forIssueId: issueId, title: title)
    }

    private static func deterministicUUID(_ raw: String) -> UUID {
        UUID(uuidString: raw) ?? UUID()
    }

    private static func safeURL(_ raw: String) -> URL {
        URL(string: raw) ?? URL(fileURLWithPath: "/")
    }
}

private actor MockIssueTitleRegistry {
    private var titles: [String: String] = [:]

    func register(title: String, for issueId: String) {
        titles[issueId] = title
    }

    func title(for issueId: String) -> String? {
        titles[issueId]
    }
}
