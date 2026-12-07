import SwiftUI

/// Compact top status pill: online runtime count and pending review count (SPEC.md §4.1).
struct StatusPillView: View {
    let onlineRuntimeCount: Int
    let totalRuntimeCount: Int
    let pendingReviewCount: Int
    var onTap: (() -> Void)?

    var body: some View {
        Button {
            onTap?()
        } label: {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(onlineRuntimeCount > 0 ? Color.green : Color.gray)
                        .frame(width: 6, height: 6)
                    Image(systemName: "server.rack")
                    Text("\(onlineRuntimeCount)/\(totalRuntimeCount)")
                        .monospacedDigit()
                }

                Divider()
                    .frame(height: 10)

                HStack(spacing: 3) {
                    Image(systemName: "checkmark.shield")
                    Text("\(pendingReviewCount)")
                        .monospacedDigit()
                }
                .foregroundStyle(pendingReviewCount > 0 ? Color.orange : Color.secondary)
            }
            .font(.caption)
            .fontWeight(.medium)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            #if os(iOS)
            .padding(.vertical, 6)
            .frame(minHeight: 36)
            #else
            .padding(.vertical, 5)
            #endif
            .background(Color.secondary.opacity(0.12), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(onlineRuntimeCount) 个 Runtime 在线，\(pendingReviewCount) 项待决策")
    }
}

#Preview("StatusPillView") {
    VStack(spacing: 12) {
        StatusPillView(onlineRuntimeCount: 2, totalRuntimeCount: 3, pendingReviewCount: 1)
        StatusPillView(onlineRuntimeCount: 0, totalRuntimeCount: 3, pendingReviewCount: 0)
    }
    .padding()
}
