import SwiftUI
import MulticaCore

/// Circular avatar supporting remote image URL, emoji, or SF Symbol with an optional presence dot.
struct AgentAvatarView: View {
    let symbol: String
    var status: AgentStatus?
    var size: CGFloat = 28
    var tint: Color = .accentColor
    var avatarUrl: String? = nil
    var avatarEmoji: String? = nil

    @Environment(\.isOnEmphasizedSelection) private var isOnEmphasizedSelection

    var body: some View {
        avatarContent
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

    @ViewBuilder
    private var avatarContent: some View {
        if let avatarUrl,
           let url = URL(string: avatarUrl) {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFill()
                        .clipShape(Circle())
                default:
                    fallbackGlyph
                }
            }
        } else {
            fallbackGlyph
        }
    }

    @ViewBuilder
    private var fallbackGlyph: some View {
        if let avatarEmoji, !avatarEmoji.isEmpty {
            Text(avatarEmoji)
                .font(.system(size: size * 0.52))
                .minimumScaleFactor(0.5)
        } else {
            Image(systemName: symbol)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(isOnEmphasizedSelection ? Color.white : tint)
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
