#if os(iOS)
#if canImport(AppIntents)
import AppIntents
import Foundation

/// App Intent for iOS Action Button / Siri quick task dispatch (SPEC.md §5.1).
///
/// TODO: Step 4 - Wire speech capture and silent issue creation against `MulticaAPIClient`
/// using the active `ServerProfile` from the shared App Group store.
public struct DispatchMulticaTaskIntent: AppIntent {
    public static let title: LocalizedStringResource = "Dispatch Multica Task"
    public static let description = IntentDescription(
        "Create a new Multica issue and assign it to your default Lead Agent."
    )

    @Parameter(title: "Task Prompt")
    public var prompt: String

    public init() {}

    public init(prompt: String) {
        self.prompt = prompt
    }

    public func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .result(dialog: "Please provide a task description to dispatch to Multica.")
        }
        return .result(dialog: "Queued Multica task (placeholder): \(trimmed)")
    }
}
#endif
#endif
