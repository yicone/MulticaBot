import SwiftUI
import MulticaCore

/// 团队与算力 tab: agent roster and runtime capacity.
struct AgentsRuntimesView: View {
    let agentStore: AgentStore
    let runtimeStore: RuntimeStore

    var body: some View {
        List {
            Section("Agents · \(agentStore.runningCount) 运行中") {
                ForEach(agentStore.agents) { agent in
                    AgentRosterRow(
                        agent: agent,
                        runtimeName: runtimeStore.runtimes.first { $0.id == agent.runtimeId }?.hostname
                    )
                }
            }

            Section("Runtimes · \(runtimeStore.totalActiveRuns)/\(runtimeStore.totalCapacity) 并发") {
                ForEach(runtimeStore.runtimes) { runtime in
                    RuntimeCapacityRow(runtime: runtime)
                }
            }
        }
        .overlay {
            if agentStore.agents.isEmpty && runtimeStore.runtimes.isEmpty {
                ContentUnavailableView("暂无 Agent 或 Runtime", systemImage: "cpu")
            }
        }
    }
}

private struct AgentRosterRow: View {
    let agent: AgentContact
    let runtimeName: String?

    @Environment(\.multicaOpenAction) private var openInMultica

    var body: some View {
        HStack(spacing: 10) {
            AgentAvatarView(
                agent: agent,
                showStatus: true,
                size: 34,
                enableHoverCard: true
            )

            VStack(alignment: .leading, spacing: 1) {
                Text(agent.name)
                    .font(.body)
                    .fontWeight(.medium)
                Text("\(agent.role) · \(agent.model)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let runtimeName {
                    // Plain HStack: a `Label` inside a List row reserves the row's icon column,
                    // which leaves a wide gap before the hostname on iOS.
                    HStack(spacing: 4) {
                        Image(systemName: "server.rack")
                        Text(runtimeName)
                            .lineLimit(1)
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 8)

            Text(agent.status.localizedLabel)
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(agent.status.tint)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(agent.status.tint.opacity(0.14), in: Capsule())

            Button {
                openInMultica(.agent(agentId: agent.id))
            } label: {
                Image(systemName: "arrow.up.forward.app")
                    .font(.caption)
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    #endif
            }
            .buttonStyle(.borderless)
            .help("在 Multica 中打开此 Agent")
            .accessibilityLabel("在 Multica 中打开 \(agent.name)")
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button {
                openInMultica(.agent(agentId: agent.id))
            } label: {
                Label("在 Multica 应用中打开", systemImage: "arrow.up.forward.app")
            }
            Button {
                openInMultica(.agent(agentId: agent.id), preferWeb: true)
            } label: {
                Label("在浏览器中打开网页版", systemImage: "safari")
            }
        }
    }
}

private struct RuntimeCapacityRow: View {
    let runtime: RuntimeNode

    @Environment(\.multicaOpenAction) private var openInMultica

    private var load: Double {
        guard runtime.maxConcurrency > 0 else { return 0 }
        return min(1, Double(runtime.activeRunCount) / Double(runtime.maxConcurrency))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(runtime.status.tint)
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 0) {
                    Text(runtime.hostname)
                        .font(.body)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Text("\(runtime.os) · \(runtime.status.localizedLabel)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                Text(runtime.loadSummary)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                Button {
                    openInMultica(.runtime(runtimeId: runtime.id))
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.caption)
                        #if os(iOS)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                        #endif
                }
                .buttonStyle(.borderless)
                .help("在 Multica 中打开此 Runtime")
                .accessibilityLabel("在 Multica 中打开 \(runtime.hostname)")
            }

            ProgressView(value: load)
                .tint(runtime.status.tint)
                .accessibilityLabel("负载 \(runtime.loadSummary)")
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button {
                openInMultica(.runtime(runtimeId: runtime.id))
            } label: {
                Label("在 Multica 应用中打开", systemImage: "arrow.up.forward.app")
            }
            Button {
                openInMultica(.runtime(runtimeId: runtime.id), preferWeb: true)
            } label: {
                Label("在浏览器中打开网页版", systemImage: "safari")
            }
        }
    }
}

#Preview("AgentsRuntimesView") {
    let stores = PreviewStores()
    AgentsRuntimesView(agentStore: stores.agentStore, runtimeStore: stores.runtimeStore)
        .frame(minWidth: 360, minHeight: 520)
}
