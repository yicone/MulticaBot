#if os(macOS)
import SwiftUI
import MulticaCore

/// macOS `MenuBarExtra` popover placeholder (`400x520` per SPEC.md §5.2).
///
/// TODO: Step 4 - Wire global hotkey (`⌘⇧M`), one-click Review Gate approval,
/// active run monitoring, and quick task dispatch.
public struct MulticaMenuBarView: View {
    public let chatStore: ChatStore
    public let runtimeStore: RuntimeStore

    @State private var quickPrompt = ""

    public init(chatStore: ChatStore, runtimeStore: RuntimeStore) {
        self.chatStore = chatStore
        self.runtimeStore = runtimeStore
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Multica Bot", systemImage: "sparkles")
                    .font(.headline)
                Spacer()
                Text("\(chatStore.pendingReviewCount) Pending Reviews")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Divider()

            HStack {
                Label("\(runtimeStore.onlineRuntimeCount) runtimes online", systemImage: "server.rack")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(runtimeStore.totalActiveRuns) active runs")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 8) {
                TextField("Quick dispatch task...", text: $quickPrompt)
                    .textFieldStyle(.roundedBorder)

                Button("Send") {
                    let prompt = quickPrompt
                    quickPrompt = ""
                    Task {
                        await chatStore.runDemoSimulation(prompt: prompt)
                    }
                }
                .disabled(quickPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding()
        .frame(width: 400, height: 520)
    }
}
#endif
