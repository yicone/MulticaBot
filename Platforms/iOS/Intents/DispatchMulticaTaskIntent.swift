#if os(iOS)
import AppIntents
import Foundation

/// App Intent for dispatching a task from the Action Button, Siri, Spotlight or the
/// Shortcuts app (SPEC.md §5.1).
///
/// Run without a prompt, as the Action Button does, the system asks for one with
/// `requestValueDialog`; through Siri that is a spoken question answered by dictation.
/// After an optional confirmation the task goes to the default Lead Agent without opening
/// the app.
///
/// `LiveActivityIntent` is what allows the run's Live Activity to start while the app is in
/// the background; `perform()` therefore waits briefly for the run to begin.
struct DispatchMulticaTaskIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "派发 Multica 任务"
    static let description = IntentDescription(
        "用一句话描述需求，交给默认的 Lead Agent 处理。",
        categoryName: "任务"
    )
    static let openAppWhenRun = false

    @Parameter(
        title: "任务描述",
        description: "要交给 Lead Agent 的需求。",
        inputOptions: String.IntentInputOptions(multiline: true),
        requestValueDialog: IntentDialog("要让 Lead Agent 做什么？")
    )
    var prompt: String

    @Parameter(
        title: "派发前确认",
        description: "派发前复述任务并等待确认。",
        default: true
    )
    var confirmBeforeDispatch: Bool

    @Dependency
    private var dispatcher: MulticaTaskDispatcher

    static var parameterSummary: some ParameterSummary {
        Summary("派发任务 \(\.$prompt)") {
            \.$confirmBeforeDispatch
        }
    }

    init() {}

    init(prompt: String, confirmBeforeDispatch: Bool = true) {
        self.prompt = prompt
        self.confirmBeforeDispatch = confirmBeforeDispatch
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw $prompt.needsValueError(IntentDialog("任务描述不能为空，要让 Lead Agent 做什么？"))
        }

        if confirmBeforeDispatch {
            let confirmed = try await $prompt.requestConfirmation(
                for: trimmed,
                // The system's confirmation shows only this text, so it restates the task.
                dialog: IntentDialog("把「\(trimmed)」派发给 Lead Agent？")
            )
            guard confirmed else {
                return .result(value: "", dialog: IntentDialog("已取消，没有派发任务。"))
            }
        }

        let receipt = try await dispatcher.dispatch(trimmed)
        await dispatcher.waitForRunStart(after: receipt)
        return .result(
            value: receipt.threadId,
            dialog: IntentDialog("已派发给 \(receipt.threadTitle)：\(trimmed)")
        )
    }
}

/// Makes the intent available to Siri, Spotlight and the Action Button picker without any
/// setup in the Shortcuts app.
struct MulticaAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: DispatchMulticaTaskIntent(),
            phrases: [
                "用 \(.applicationName) 派发任务",
                "让 \(.applicationName) 派个任务",
                "Dispatch a task with \(.applicationName)",
                "New \(.applicationName) task",
            ],
            shortTitle: "派发任务",
            systemImageName: "paperplane.fill"
        )
    }

    static let shortcutTileColor: ShortcutTileColor = .purple
}
#endif
