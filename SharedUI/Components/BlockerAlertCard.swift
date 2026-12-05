import SwiftUI
import MulticaCore

/// Human-in-the-loop blocker prompt supporting:
/// 1. `AppRequest` tool approvals (`app-request:<id>`) with crisp Approve / Reject controls.
/// 2. `Blocked` Issue / Agent prompts with a primary inline feedback field ("补充意见并继续执行")
///    plus clearly labeled secondary quick actions ("直接继续执行" / "取消任务" or suggested choices).
///
/// Controls lock once answered because the reply has already been sent to the agent.
public struct BlockerAlertCard: View {
    public let issueId: String
    public let prompt: String
    public let options: [String]
    public let selectedOption: String?
    public var onSelectOption: (String) -> Void
    public var onReplyAndResume: ((String) -> Void)?

    @State private var inlineReply: String = ""

    public init(
        issueId: String,
        prompt: String,
        options: [String],
        selectedOption: String?,
        onSelectOption: @escaping (String) -> Void = { _ in },
        onReplyAndResume: ((String) -> Void)? = nil
    ) {
        self.issueId = issueId
        self.prompt = prompt
        self.options = options
        self.selectedOption = selectedOption
        self.onSelectOption = onSelectOption
        self.onReplyAndResume = onReplyAndResume
    }

    private var isAppRequest: Bool {
        issueId.hasPrefix("app-request:")
    }

    private var isAnswered: Bool {
        selectedOption != nil
    }

    private var tint: Color {
        isAnswered ? .green : .orange
    }

    private var trimmedReply: String {
        inlineReply.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when the card only carries the generic blocked-issue status shortcuts
    /// ("继续执行 (In Progress)" / "直接继续执行 (In Progress)" / "取消任务").
    private var isGenericBlockedIssueShortcuts: Bool {
        guard !isAppRequest, !options.isEmpty else { return false }
        return options.allSatisfy { option in
            option.contains("继续执行") || option.contains("取消任务")
                || option.localizedCaseInsensitiveContains("in progress")
                || option.localizedCaseInsensitiveContains("cancel")
        }
    }

    private var headerTitle: String {
        if isAppRequest {
            let shortId = String(issueId.dropFirst("app-request:".count))
            return isAnswered ? "已处理权限审批 · \(shortId)" : "权限审批 · \(shortId)"
        }
        return isAnswered ? "已回复 · \(issueId)" : "需要你的决定 · \(issueId)"
    }

    private var headerSymbol: String {
        if isAnswered { return "checkmark.circle.fill" }
        return isAppRequest ? "lock.shield.fill" : "exclamationmark.triangle.fill"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(headerTitle, systemImage: headerSymbol)
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(tint)

            Text(InlineMarkdown.attributed(prompt))
                .font(.callout)
                .textSelection(.enabled)

            if isAnswered, let answer = selectedOption {
                answeredSummary(answer)
            } else if isAppRequest {
                appRequestActions
            } else if isGenericBlockedIssueShortcuts {
                inlineReplySection
                secondaryShortcutActions
            } else {
                multipleChoiceOptions
                Divider()
                    .opacity(0.5)
                inlineReplySection
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(tint.opacity(0.35), lineWidth: 1)
        )
    }

    // MARK: - Answered state

    private func answeredSummary(_ answer: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.callout)
            VStack(alignment: .leading, spacing: 2) {
                Text(isAppRequest ? "已提交决定" : "已发送回复并更新状态")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(answer)
                    .font(.callout)
                    .fontWeight(.medium)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.green.opacity(0.4), lineWidth: 1)
        )
    }

    // MARK: - AppRequest actions

    private var appRequestActions: some View {
        HStack(spacing: 8) {
            ForEach(options, id: \.self) { option in
                let isReject = Self.isDestructiveOption(option)
                if isReject {
                    Button(option, role: .destructive) {
                        onSelectOption(option)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button(option) {
                        onSelectOption(option)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Blocked Issue primary inline reply

    private var inlineReplySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(
                "输入你的反馈、补充意见或下一步指示…",
                text: $inlineReply,
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(.callout)
            .lineLimit(1...4)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
            )
            .onSubmit {
                submitInlineReply()
            }

            HStack(spacing: 8) {
                Button {
                    submitInlineReply()
                } label: {
                    Label("补充意见并继续执行", systemImage: "paperplane.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
                .disabled(trimmedReply.isEmpty)

                Text("发送评论并将 Issue 恢复为 In Progress")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var secondaryShortcutActions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
                .opacity(0.45)

            HStack(spacing: 8) {
                Text("快捷操作")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                ForEach(options, id: \.self) { option in
                    let isDestructive = Self.isDestructiveOption(option)
                    let displayLabel = Self.secondaryDisplayLabel(for: option)
                    Button(displayLabel, role: isDestructive ? .destructive : nil) {
                        onSelectOption(option)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private var multipleChoiceOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(options, id: \.self) { option in
                BlockerOptionButton(
                    title: option,
                    isSelected: selectedOption == option,
                    isLocked: isAnswered
                ) {
                    onSelectOption(option)
                }
            }
        }
    }

    private func submitInlineReply() {
        let reply = trimmedReply
        guard !reply.isEmpty else { return }
        inlineReply = ""
        if let onReplyAndResume {
            onReplyAndResume(reply)
        } else {
            onSelectOption(reply)
        }
    }

    private static func isDestructiveOption(_ option: String) -> Bool {
        let lower = option.lowercased()
        return lower.contains("reject") || lower.contains("deny") || lower.contains("cancel")
            || option.contains("拒绝") || option.contains("取消")
    }

    private static func secondaryDisplayLabel(for option: String) -> String {
        if option == "继续执行 (In Progress)" || option == "直接继续执行 (In Progress)" {
            return "直接继续执行"
        }
        return option
    }
}

private struct BlockerOptionButton: View {
    let title: String
    let isSelected: Bool
    let isLocked: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.green : Color.secondary)
                Text(title)
                    .font(.callout)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                isSelected ? Color.green.opacity(0.16) : Color.primary.opacity(0.05),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.green.opacity(isSelected ? 0.5 : 0), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(isLocked)
        .opacity(isLocked && !isSelected ? 0.45 : 1)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

#Preview("BlockerAlertCard") {
    let prompt = "Migration 019 drops legacy index `idx_tokens_v1`. Should I run it with `CONCURRENTLY` to avoid write locks?"
    let options = ["Use CONCURRENTLY (Recommended)", "Run standard DROP INDEX", "Skip index drop for now"]
    ScrollView {
        VStack(spacing: 12) {
            BlockerAlertCard(
                issueId: "ISS-2048",
                prompt: "Issue MUL-42（优化 Sidebar 加载体验）当前处于 Blocked 状态，等待你的反馈或指示。",
                options: ["直接继续执行 (In Progress)", "取消任务"],
                selectedOption: nil
            )
            BlockerAlertCard(issueId: "ISS-1045", prompt: prompt, options: options, selectedOption: nil)
            BlockerAlertCard(issueId: "ISS-1045", prompt: prompt, options: options, selectedOption: "请使用 CONCURRENTLY 并在低峰执行")
            BlockerAlertCard(
                issueId: "app-request:req-7",
                prompt: "[GitHub] 请求执行 `create_release`：发布 v1.2.0",
                options: ["Approve", "Reject"],
                selectedOption: nil
            )
        }
        .padding()
    }
    .frame(width: 440, height: 640)
}
