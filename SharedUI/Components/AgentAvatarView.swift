import SwiftUI
import MulticaCore

/// Circular SF Symbol avatar with an optional presence dot.
struct AgentAvatarView: View {
    let symbol: String
    var status: AgentStatus?
    var size: CGFloat = 28
    var tint: Color = .accentColor

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.15), in: Circle())
            .overlay(alignment: .bottomTrailing) {
                if let status {
                    Circle()
                        .fill(status.tint)
                        .frame(width: size * 0.3, height: size * 0.3)
                        .overlay(Circle().stroke(.background, lineWidth: 1.5))
                        .accessibilityLabel(status.localizedLabel)
                }
            }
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
