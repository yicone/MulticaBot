import XCTest
@testable import MulticaCore

final class RunActivityStageTests: XCTestCase {
    // MARK: - Copy

    func testEveryStageHasItsOwnLabelSymbolAndDetail() {
        let stages = RunActivityStage.allCases
        XCTAssertEqual(Set(stages.map(\.label)).count, stages.count)
        XCTAssertEqual(Set(stages.map(\.symbolName)).count, stages.count)

        // The ended stages must also differ in the line under the title.
        let ended = stages.filter(\.isEnded)
        let details = ended.map { $0.detail(currentStep: "All checks passed", issueId: "ISS-7") }
        XCTAssertEqual(Set(details).count, ended.count)
    }

    func testStageCopy() {
        let expected: [RunActivityStage: (label: String, symbol: String, tone: RunActivityStage.Tone, detail: String)] = [
            .running: ("执行中", "terminal", .progress, "swift test"),
            .waitingReview: ("待审批", "exclamationmark.bubble.fill", .attention, "ISS-7 等待审批，轻点查看 Diff"),
            .completed: ("已完成", "checkmark.circle.fill", .success, "swift test"),
            .approved: ("已批准", "checkmark.seal.fill", .success, "ISS-7 已批准并合并"),
            .changesRequested: ("已请求修改", "arrow.uturn.backward.circle.fill", .progress, "ISS-7 已退回修改"),
            .rejected: ("已拒绝", "xmark.circle.fill", .failure, "ISS-7 已拒绝，未合并"),
        ]
        XCTAssertEqual(Set(expected.keys), Set(RunActivityStage.allCases))

        for (stage, copy) in expected {
            XCTAssertEqual(stage.label, copy.label, "\(stage)")
            XCTAssertEqual(stage.symbolName, copy.symbol, "\(stage)")
            XCTAssertEqual(stage.tone, copy.tone, "\(stage)")
            XCTAssertEqual(stage.detail(currentStep: "swift test", issueId: "ISS-7"), copy.detail, "\(stage)")
        }
    }

    func testDetailWithoutAnIssueIdHasNoLeadingGap() {
        XCTAssertEqual(RunActivityStage.waitingReview.detail(currentStep: "x", issueId: nil), "等待审批")
        XCTAssertEqual(RunActivityStage.approved.detail(currentStep: "x", issueId: nil), "已批准并合并")
        XCTAssertEqual(RunActivityStage.changesRequested.detail(currentStep: "x", issueId: nil), "已退回修改")
        XCTAssertEqual(RunActivityStage.rejected.detail(currentStep: "x", issueId: nil), "已拒绝，未合并")
    }

    func testOnlyARejectionUsesTheFailureTone() {
        let failures = RunActivityStage.allCases.filter { $0.tone == .failure }
        XCTAssertEqual(failures, [.rejected])
    }

    func testIsEnded() {
        XCTAssertEqual(
            RunActivityStage.allCases.filter(\.isEnded),
            [.completed, .approved, .changesRequested, .rejected]
        )
    }

    // MARK: - Outcome mapping

    func testOutcomeFromReviewDecision() {
        XCTAssertNil(RunActivityOutcome(reviewDecision: .pending))
        XCTAssertEqual(RunActivityOutcome(reviewDecision: .approved), .approved)
        XCTAssertEqual(RunActivityOutcome(reviewDecision: .changesRequested), .changesRequested)
        XCTAssertEqual(RunActivityOutcome(reviewDecision: .rejected), .rejected)

        // Every decision other than pending ends the run with an outcome of its own.
        let outcomes = ReviewDecision.allCases.compactMap(RunActivityOutcome.init(reviewDecision:))
        XCTAssertEqual(Set(outcomes).count, ReviewDecision.allCases.count - 1)
        XCTAssertFalse(outcomes.contains(.completed))
    }

    func testStageFromOutcome() {
        XCTAssertEqual(RunActivityStage(outcome: .completed), .completed)
        XCTAssertEqual(RunActivityStage(outcome: .approved), .approved)
        XCTAssertEqual(RunActivityStage(outcome: .changesRequested), .changesRequested)
        XCTAssertEqual(RunActivityStage(outcome: .rejected), .rejected)
    }

    func testOutcomeSurvivesCoding() throws {
        for outcome in RunActivityOutcome.allCases {
            let data = try JSONEncoder().encode([outcome])
            XCTAssertEqual(try JSONDecoder().decode([RunActivityOutcome].self, from: data), [outcome])
        }
    }

    // MARK: - Snapshots from the store

    @MainActor
    func testRejectedReviewEndsItsRunAsRejectedNotCompleted() async throws {
        let (chatStore, run) = try await storeWithRunWaitingForReview(title: "Index search tokens")
        XCTAssertNil(run.outcome)
        XCTAssertEqual(run.stage, .waitingReview)

        let issueId = try XCTUnwrap(run.issueId)
        let accepted = await chatStore.resolveReview(issueId: issueId, decision: .rejected)
        XCTAssertTrue(accepted)

        let ended = try XCTUnwrap(chatStore.runActivitySnapshots.first { $0.runId == run.runId })
        XCTAssertEqual(ended.phase, .finished)
        XCTAssertEqual(ended.reviewDecision, .rejected)
        XCTAssertEqual(ended.outcome, .rejected)
        XCTAssertEqual(ended.stage, .rejected)
        XCTAssertEqual(ended.stage.label, "已拒绝")
        XCTAssertNotEqual(ended.stage.label, RunActivityStage.completed.label)
        XCTAssertEqual(
            ended.stage.detail(currentStep: ended.currentStep, issueId: ended.issueId),
            "\(issueId) 已拒绝，未合并"
        )
    }

    @MainActor
    func testApprovedReviewEndsItsRunAsApproved() async throws {
        let (chatStore, run) = try await storeWithRunWaitingForReview(title: "Batch webhook retries")
        let issueId = try XCTUnwrap(run.issueId)
        let accepted = await chatStore.resolveReview(issueId: issueId, decision: .approved)
        XCTAssertTrue(accepted)

        let ended = try XCTUnwrap(chatStore.runActivitySnapshots.first { $0.runId == run.runId })
        XCTAssertEqual(ended.outcome, .approved)
        XCTAssertEqual(ended.stage, .approved)
    }

    @MainActor
    func testRequestingChangesEndsItsRunAsChangesRequested() async throws {
        let (chatStore, run) = try await storeWithRunWaitingForReview(title: "Trim log buffer")
        let reviewMessageId = try XCTUnwrap(run.reviewMessageId)
        await chatStore.requestChanges(messageId: reviewMessageId, in: run.threadId)

        let ended = try XCTUnwrap(chatStore.runActivitySnapshots.first { $0.runId == run.runId })
        XCTAssertEqual(ended.phase, .finished)
        XCTAssertEqual(ended.outcome, .changesRequested)
        XCTAssertEqual(ended.stage, .changesRequested)
    }

    @MainActor
    func testRunWithoutAReviewEndsAsCompleted() async throws {
        let chatStore = ChatStore(service: MockMulticaService(stepDelayNanoseconds: 0))
        await chatStore.loadInitialData()

        let messageId = UUID()
        func report(step: String, isCompleted: Bool) {
            chatStore.applySSEEvent(
                .runStatusUpdated(
                    threadId: "thread-lead",
                    messageId: messageId,
                    senderAgentId: nil,
                    senderName: "Lead Bot",
                    runId: "run-no-review",
                    currentStep: step,
                    elapsedSeconds: 12,
                    logLine: nil,
                    isCompleted: isCompleted
                )
            )
        }

        report(step: "swift build", isCompleted: false)
        let running = try XCTUnwrap(chatStore.runActivitySnapshots.first { $0.runId == "run-no-review" })
        XCTAssertEqual(running.stage, .running)
        XCTAssertNil(running.outcome)

        report(step: "Build succeeded", isCompleted: true)
        let ended = try XCTUnwrap(chatStore.runActivitySnapshots.first { $0.runId == "run-no-review" })
        XCTAssertEqual(ended.phase, .finished)
        XCTAssertNil(ended.reviewDecision)
        XCTAssertEqual(ended.outcome, .completed)
        XCTAssertEqual(ended.stage, .completed)
        XCTAssertEqual(ended.stage.detail(currentStep: ended.currentStep, issueId: ended.issueId), "Build succeeded")
    }

    // MARK: - Repeated runs

    @MainActor
    func testRepeatedRunOfTheSamePromptCompletesItsOwnPill() async throws {
        // The mock derives the run id from the prompt, so the second run reuses the first
        // one's id. Its updates must still land on its own pill.
        let chatStore = ChatStore(service: MockMulticaService(stepDelayNanoseconds: 0))
        await chatStore.loadInitialData()
        await chatStore.sendPrompt("Tidy the changelog", in: "thread-lead")
        await chatStore.sendPrompt("Tidy the changelog", in: "thread-lead")

        let pills: [(runId: String, isCompleted: Bool)] = chatStore.messages(for: "thread-lead").compactMap { item in
            guard case .liveRunStatus(let runId, _, _, _, let isCompleted) = item.content else { return nil }
            return (runId, isCompleted)
        }
        let repeated = pills.filter { $0.runId == pills.last?.runId }
        XCTAssertEqual(repeated.count, 2)
        XCTAssertTrue(repeated.allSatisfy(\.isCompleted), "No pill of a finished run may be left running")
    }

    func testRunStatusIndexPrefersTheNamedMessageThenTheLatestPillOfTheRun() {
        func pill(_ runId: String) -> ChatMessageItem {
            .liveRunStatus(runId: runId, currentStep: "step", elapsedSeconds: 1, logs: [], isCompleted: false)
        }
        let first = pill("run-1")
        let other = pill("run-2")
        let second = pill("run-1")
        let list = [first, .userPrompt(text: "hi", attachments: []), other, second]

        XCTAssertEqual(ChatStore.runStatusIndex(in: list, messageId: first.id, runId: "run-1"), 0)
        XCTAssertEqual(ChatStore.runStatusIndex(in: list, messageId: second.id, runId: "run-1"), 3)
        XCTAssertEqual(ChatStore.runStatusIndex(in: list, messageId: UUID(), runId: "run-1"), 3)
        XCTAssertEqual(ChatStore.runStatusIndex(in: list, messageId: UUID(), runId: "run-2"), 2)
        XCTAssertNil(ChatStore.runStatusIndex(in: list, messageId: UUID(), runId: "run-9"))
    }

    // MARK: - Helpers

    @MainActor
    private func storeWithRunWaitingForReview(title: String) async throws -> (ChatStore, RunActivitySnapshot) {
        let chatStore = ChatStore(service: MockMulticaService(stepDelayNanoseconds: 0))
        await chatStore.loadInitialData()
        await chatStore.sendPrompt(title, in: "thread-lead")

        let run = try XCTUnwrap(chatStore.runActivitySnapshots.first { $0.taskTitle == title })
        XCTAssertEqual(run.phase, .waitingReview)
        XCTAssertEqual(run.reviewDecision, .pending)
        return (chatStore, run)
    }
}
