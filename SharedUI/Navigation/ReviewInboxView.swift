import SwiftUI
import MulticaCore

/// Workspace-level 「待决策」 panel aggregating all pending decisions across the workspace:
/// `in_review` review gates, `blocked` issues, `app-request` approvals, run failures, and
/// high-signal semantic decisions — completely decoupled from any single Agent session.
struct ReviewInboxView: View {
    let chatStore: ChatStore
    let agentStore: AgentStore
    let router: MainShellRouter

    @State private var actionNotice: String?

    private var allItems: [LeadDispatchItem] {
        chatStore.leadDispatchItems
    }

    private var visibleItems: [LeadDispatchItem] {
        chatStore.filteredLeadDispatchItems
    }

    private var pendingCount: Int {
        chatStore.pendingDecisionCount
    }

    var body: some View {
        VStack(spacing: 0) {
            panelHeader
            Divider()

            if visibleItems.isEmpty {
                emptyState
            } else {
                ScrollView {
                    #if os(iOS)
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(visibleItems) { item in
                            WorkspaceDecisionCard(
                                item: item,
                                hasReviewDiff: reviewDiffContext(for: item) != nil,
                                onViewDiff: {
                                    if let context = reviewDiffContext(for: item) {
                                        router.presentDiff(context)
                                    }
                                },
                                onExecuteAction: executeAction
                            )
                        }
                    }
                    .padding(16)
                    #else
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(visibleItems) { item in
                            WorkspaceDecisionCard(
                                item: item,
                                hasReviewDiff: reviewDiffContext(for: item) != nil,
                                onViewDiff: {
                                    if let context = reviewDiffContext(for: item) {
                                        router.presentDiff(context)
                                    }
                                },
                                onExecuteAction: executeAction
                            )
                        }
                    }
                    .padding(16)
                    #endif
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("待决策")
    }

    // MARK: - Header & Filters

    private var panelHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("工作区待决策", systemImage: "scope")
                    .font(.headline)

                if pendingCount > 0 {
                    Text("\(pendingCount)")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                } else {
                    Text("已清空")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if allItems.count > pendingCount || chatStore.isLeadSessionDecisionsOnly {
                    Button {
                        withAnimation(.snappy(duration: 0.18)) {
                            chatStore.isLeadSessionDecisionsOnly.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(
                                systemName: chatStore.isLeadSessionDecisionsOnly
                                    ? "line.3.horizontal.decrease.circle.fill"
                                    : "line.3.horizontal.decrease.circle"
                            )
                            Text(chatStore.isLeadSessionDecisionsOnly ? "仅看待决策" : "包含全部信号")
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(chatStore.isLeadSessionDecisionsOnly ? Color.white : Color.primary)
                        .padding(.horizontal, 10)
                        #if os(iOS)
                        .padding(.vertical, 7)
                        .frame(minHeight: 34)
                        #else
                        .padding(.vertical, 4)
                        #endif
                        .background(
                            chatStore.isLeadSessionDecisionsOnly ? Color.orange : Color.primary.opacity(0.07),
                            in: Capsule()
                        )
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if chatStore.shouldShowLeadCategoryFilterBar {
                categoryFilterBar
            }

            if let actionNotice, !actionNotice.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(actionNotice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        self.actionNotice = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            #if os(iOS)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                            #endif
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        #if os(iOS)
        .background(Color(.systemGroupedBackground))
        #else
        .background(.bar)
        #endif
    }

    private var categoryFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                categoryPill(
                    title: "全部",
                    count: allItems.count,
                    tint: .accentColor,
                    isSelected: chatStore.selectedLeadSignalCategory == nil
                ) {
                    chatStore.selectedLeadSignalCategory = nil
                }

                ForEach(chatStore.populatedLeadCategories, id: \.category) { entry in
                    categoryPill(
                        title: entry.category.displayLabel,
                        count: entry.count,
                        tint: entry.category.tint,
                        isSelected: chatStore.selectedLeadSignalCategory == entry.category
                    ) {
                        if chatStore.selectedLeadSignalCategory == entry.category {
                            chatStore.selectedLeadSignalCategory = nil
                        } else {
                            chatStore.selectedLeadSignalCategory = entry.category
                        }
                    }
                }
            }
        }
    }

    private func categoryPill(
        title: String,
        count: Int,
        tint: Color,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.16)) {
                action()
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                Text("\(count)")
                    .monospacedDigit()
                    .opacity(isSelected ? 0.9 : 0.75)
            }
            .font(.caption2.weight(isSelected ? .semibold : .medium))
            .foregroundStyle(isSelected ? Color.white : tint)
            .padding(.horizontal, 10)
            #if os(iOS)
            .padding(.vertical, 6)
            .frame(minHeight: 34)
            #else
            .padding(.vertical, 3)
            #endif
            .background(
                isSelected ? tint : tint.opacity(0.12),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            ContentUnavailableView(
                allItems.isEmpty ? "暂无待决策事项" : "当前筛选条件下无匹配事项",
                systemImage: allItems.isEmpty ? "checkmark.seal" : "line.3.horizontal.decrease.circle",
                description: Text(
                    allItems.isEmpty
                        ? "工作区内所有待审查 Issue、阻塞任务、权限审批与失败告警都会统一汇总在这里。"
                        : "清除筛选条件即可查看全部 \(allItems.count) 条高价值信号。"
                )
            )
            if !allItems.isEmpty && (chatStore.isLeadSessionDecisionsOnly || chatStore.selectedLeadSignalCategory != nil) {
                Button("显示全部") {
                    chatStore.resetLeadSessionFilters()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            Spacer()
        }
        .padding(20)
    }

    // MARK: - Actions

    private func reviewDiffContext(for item: LeadDispatchItem) -> ReviewDiffContext? {
        guard item.sourceKind == .reviewGate, let messageId = item.sourceMessageId else {
            return nil
        }
        guard let message = chatStore.messages(for: item.sourceThreadId).first(where: { $0.id == messageId }) else {
            return nil
        }
        return ReviewDiffContext(item: message, threadId: item.sourceThreadId)
    }

    private func executeAction(_ action: LeadDispatchAction) {
        Task {
            let outcome = await chatStore.executeLeadDispatchAction(action)
            if let notice = outcome.statusNotice {
                actionNotice = notice
            }
            if let targetThreadId = outcome.navigateToThreadId {
                router.openThread(targetThreadId, in: chatStore, focusComposer: outcome.focusComposer)
            }
        }
    }
}

// MARK: - Decision Card

private struct WorkspaceDecisionCard: View {
    let item: LeadDispatchItem
    let hasReviewDiff: Bool
    let onViewDiff: () -> Void
    let onExecuteAction: (LeadDispatchAction) -> Void

    private var jumpAction: LeadDispatchAction? {
        item.actions.first {
            if case .jumpToSourceThread = $0.kind { return true }
            return false
        }
    }

    private var primaryFlowActions: [LeadDispatchAction] {
        item.actions.filter {
            if case .jumpToSourceThread = $0.kind { return false }
            return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                ForEach(item.primaryDisplayTags) { tag in
                    MessageSignalTagPill(category: tag, compact: true)
                }

                if item.showsSeparateDecisionHint {
                    Text("待决策")
                        .font(.caption2.weight(.semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                }

                Spacer(minLength: 6)

                Text(MessageTimestampFormatter.string(for: item.createdAt))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: true, vertical: false)

                if let jumpAction {
                    Button {
                        onExecuteAction(jumpAction)
                    } label: {
                        HStack(spacing: 3) {
                            Text(jumpAction.label)
                            Image(systemName: "arrow.up.forward")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .font(.caption2.weight(.medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help("跳转到源会话查看完整上下文")
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(item.sourceLabel)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)

                Text(item.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !item.recommendedNextStep.isEmpty {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "lightbulb.min.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                        .padding(.top, 2)
                    Text(item.recommendedNextStep)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !primaryFlowActions.isEmpty || hasReviewDiff {
                WrappingDecisionActionLayout(horizontalSpacing: 8, verticalSpacing: 6) {
                    ForEach(primaryFlowActions) { action in
                        actionButton(action)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if hasReviewDiff {
                        Button(action: onViewDiff) {
                            Label("查看 Diff", systemImage: "doc.text.magnifyingglass")
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(iOS)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        #else
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        #endif
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(item.category.tint.opacity(0.32), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func actionButton(_ action: LeadDispatchAction) -> some View {
        switch action.style {
        case .primary:
            Button {
                onExecuteAction(action)
            } label: {
                Label(action.label, systemImage: action.systemImage)
                    .lineLimit(1)
            }
            .buttonStyle(.borderedProminent)
            .tint(item.category.tint)
            .controlSize(.small)

        case .destructive:
            Button(role: .destructive) {
                onExecuteAction(action)
            } label: {
                Label(action.label, systemImage: action.systemImage)
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

        case .secondary:
            Button {
                onExecuteAction(action)
            } label: {
                Label(action.label, systemImage: action.systemImage)
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

        case .subtle:
            Button {
                onExecuteAction(action)
            } label: {
                Label(action.label, systemImage: action.systemImage)
                    .lineLimit(1)
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .foregroundStyle(.secondary)
            .controlSize(.small)
        }
    }
}

private struct WrappingDecisionActionLayout: Layout {
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += lineHeight + verticalSpacing
                lineHeight = 0
            }
            usedWidth = max(usedWidth, currentX + size.width)
            currentX += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }

        return CGSize(
            width: proposal.width ?? usedWidth,
            height: currentY + lineHeight
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += lineHeight + verticalSpacing
                lineHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            currentX += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

#Preview("ReviewInboxView") {
    let stores = PreviewStores()
    ReviewInboxView(
        chatStore: stores.chatStore,
        agentStore: stores.agentStore,
        router: MainShellRouter()
    )
    .frame(minWidth: 460, minHeight: 540)
}
