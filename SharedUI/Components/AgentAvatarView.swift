import SwiftUI
import MulticaCore

/// Circular SF Symbol avatar with an optional presence dot.
struct AgentAvatarView: View {
    let symbol: String
    var status: AgentStatus?
    var size: CGFloat = 28
    var tint: Color = .accentColor

    @Environment(\.isOnEmphasizedSelection) private var isOnEmphasizedSelection

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(isOnEmphasizedSelection ? Color.white : tint)
            .frame(width: size, height: size)
            .background(
                isOnEmphasizedSelection ? Color.white.opacity(0.25) : tint.opacity(0.15),
                in: Circle()
            )
            .overlay(alignment: .bottomTrailing) {
                if let status {
                    Circle()
                        .fill(isOnEmphasizedSelection ? Color.white : status.tint)
                        .frame(width: size * 0.3, height: size * 0.3)
                        .overlay {
                            if !isOnEmphasizedSelection {
                                Circle().stroke(.background, lineWidth: 1.5)
                            }
                        }
                        .accessibilityLabel(status.localizedLabel)
                }
            }
    }
}

extension EnvironmentValues {
    /// True inside a focused, accent-filled selected row on macOS, where tinted glyphs
    /// would be blue-on-blue. iOS selection styles keep tinted content, so it stays false.
    var isOnEmphasizedSelection: Bool {
        #if os(macOS)
        backgroundProminence == .increased
        #else
        false
        #endif
    }
}

#Preview("AgentAvatarView") {
    HStack(spacing: 16) {
        ForEach(MockMulticaService.sampleAgents) { agent in
            VStack(spacing: 6) {
                AgentAvatarView(symbol: agent.avatarSymbol, status: agent.status, size: 40)
                Text(agent.name)
                    .font(.caption2)
            }
        }
    }
    .padding()
}
