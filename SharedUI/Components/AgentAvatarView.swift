import SwiftUI
import MulticaCore
#if os(macOS)
import AppKit
typealias PlatformAvatarImage = NSImage
#elseif os(iOS)
import UIKit
typealias PlatformAvatarImage = UIImage
#endif

// MARK: - In-Memory Avatar Image Cache

@MainActor
final class AgentAvatarImageCache {
    static let shared = AgentAvatarImageCache()

    private let cache: NSCache<NSString, PlatformAvatarImage> = {
        let store = NSCache<NSString, PlatformAvatarImage>()
        #if os(iOS)
        store.countLimit = 100
        store.totalCostLimit = 12 * 1024 * 1024
        #else
        store.countLimit = 200
        store.totalCostLimit = 32 * 1024 * 1024
        #endif
        return store
    }()

    private var inFlight: [String: Task<PlatformAvatarImage?, Never>] = [:]
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func clearAll() {
        cache.removeAllObjects()
    }

    func cachedImage(for key: String) -> PlatformAvatarImage? {
        cache.object(forKey: key as NSString)
    }

    func loadImage(from rawURL: String) async -> PlatformAvatarImage? {
        if let cached = cachedImage(for: rawURL) {
            return cached
        }

        if let existingTask = inFlight[rawURL] {
            return await existingTask.value
        }

        let isDataURI = rawURL.lowercased().hasPrefix("data:image/")
        if isDataURI {
            let task = Task.detached(priority: .utility) { () -> PlatformAvatarImage? in
                Self.decodeDataURIImageOffMain(rawURL)
            }
            inFlight[rawURL] = task
            let image = await task.value
            inFlight.removeValue(forKey: rawURL)
            if let image {
                cache.setObject(image, forKey: rawURL as NSString, cost: Self.estimatedByteCost(of: image))
            }
            return image
        }

        guard let url = URL(string: rawURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }

        let sessionRef = session
        let task = Task.detached(priority: .utility) { () -> PlatformAvatarImage? in
            var request = URLRequest(url: url)
            request.cachePolicy = .returnCacheDataElseLoad
            request.timeoutInterval = 15
            do {
                let (data, response) = try await sessionRef.data(for: request)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    return nil
                }
                return Self.decodeImageOffMain(from: data)
            } catch {
                return nil
            }
        }
        inFlight[rawURL] = task

        let image = await task.value
        inFlight.removeValue(forKey: rawURL)
        if let image {
            cache.setObject(image, forKey: rawURL as NSString, cost: Self.estimatedByteCost(of: image))
        }
        return image
    }

    private nonisolated static func estimatedByteCost(of image: PlatformAvatarImage) -> Int {
        #if os(iOS)
        let width = Int(image.size.width * image.scale)
        let height = Int(image.size.height * image.scale)
        return max(1, width * height * 4)
        #else
        let width = Int(image.size.width)
        let height = Int(image.size.height)
        return max(1, width * height * 4)
        #endif
    }

    private nonisolated static func decodeDataURIImageOffMain(_ raw: String) -> PlatformAvatarImage? {
        guard let range = raw.range(of: ";base64,", options: [.caseInsensitive]) else {
            return nil
        }
        let base64String = String(raw[range.upperBound...])
        guard let data = Data(base64Encoded: base64String, options: .ignoreUnknownCharacters) else {
            return nil
        }
        return decodeImageOffMain(from: data)
    }

    private nonisolated static func decodeImageOffMain(from data: Data) -> PlatformAvatarImage? {
        #if os(iOS)
        guard let image = UIImage(data: data) else { return nil }
        // Avatars render at <= 44pt; cap decoded bitmap to 160x160px to avoid multi-MB textures.
        let maxDimension: CGFloat = 160
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        if pixelWidth > maxDimension || pixelHeight > maxDimension {
            let ratio = min(maxDimension / max(pixelWidth, 1), maxDimension / max(pixelHeight, 1))
            let targetSize = CGSize(
                width: max(1, floor(pixelWidth * ratio)),
                height: max(1, floor(pixelHeight * ratio))
            )
            if let thumbnail = image.preparingThumbnail(of: targetSize) {
                return thumbnail
            }
        }
        return image.preparingForDisplay() ?? image
        #else
        return NSImage(data: data)
        #endif
    }
}

// MARK: - Hover Card Environment Context

struct AgentHoverCardContext {
    let runtimeName: @MainActor (AgentContact) -> String?
    let runtimeStatus: @MainActor (AgentContact) -> RuntimeStatus?
    let directThreadId: @MainActor (AgentContact) -> String?
    let openAgentChat: @MainActor (AgentContact) -> Void

    static let empty = AgentHoverCardContext(
        runtimeName: { _ in nil },
        runtimeStatus: { _ in nil },
        directThreadId: { _ in nil },
        openAgentChat: { _ in }
    )
}

private struct AgentHoverCardContextKey: EnvironmentKey {
    static let defaultValue: AgentHoverCardContext = .empty
}

extension EnvironmentValues {
    var agentHoverCardContext: AgentHoverCardContext {
        get { self[AgentHoverCardContextKey.self] }
        set { self[AgentHoverCardContextKey.self] = newValue }
    }
}

// MARK: - AgentAvatarView

/// Circular avatar supporting remote image URL (with in-memory cache + data URI support),
/// emoji, or SF Symbol fallback, with an optional presence dot and macOS hover profile card.
struct AgentAvatarView: View {
    let symbol: String
    var status: AgentStatus?
    var size: CGFloat = 28
    var tint: Color = .accentColor
    var avatarUrl: String? = nil
    var avatarEmoji: String? = nil
    var agent: AgentContact? = nil
    var enableHoverCard: Bool = false

    @Environment(\.isOnEmphasizedSelection) private var isOnEmphasizedSelection
    @State private var loadedImage: PlatformAvatarImage?
    @State private var loadedKey: String?

    init(
        symbol: String,
        status: AgentStatus? = nil,
        size: CGFloat = 28,
        tint: Color = .accentColor,
        avatarUrl: String? = nil,
        avatarEmoji: String? = nil,
        agent: AgentContact? = nil,
        enableHoverCard: Bool = false
    ) {
        self.symbol = symbol
        self.status = status
        self.size = size
        self.tint = tint
        self.avatarUrl = avatarUrl
        self.avatarEmoji = avatarEmoji
        self.agent = agent
        self.enableHoverCard = enableHoverCard
    }

    init(
        agent: AgentContact?,
        fallbackSymbol: String = "sparkles",
        showStatus: Bool = true,
        size: CGFloat = 28,
        tint: Color = .accentColor,
        enableHoverCard: Bool = true
    ) {
        self.symbol = agent?.avatarSymbol ?? fallbackSymbol
        self.status = showStatus ? agent?.status : nil
        self.size = size
        self.tint = tint
        self.avatarUrl = agent?.avatarUrl
        self.avatarEmoji = agent?.avatarEmoji
        self.agent = agent
        self.enableHoverCard = enableHoverCard && agent != nil
    }

    private var effectiveImage: PlatformAvatarImage? {
        guard let avatarUrl, !avatarUrl.isEmpty else { return nil }
        if loadedKey == avatarUrl, let loadedImage {
            return loadedImage
        }
        return AgentAvatarImageCache.shared.cachedImage(for: avatarUrl)
    }

    var body: some View {
        avatarBadge
            .task(id: avatarUrl) {
                guard let avatarUrl, !avatarUrl.isEmpty else {
                    loadedImage = nil
                    loadedKey = nil
                    return
                }
                if let cached = AgentAvatarImageCache.shared.cachedImage(for: avatarUrl) {
                    loadedImage = cached
                    loadedKey = avatarUrl
                    return
                }
                let fetched = await AgentAvatarImageCache.shared.loadImage(from: avatarUrl)
                guard !Task.isCancelled else { return }
                loadedImage = fetched
                loadedKey = avatarUrl
            }
            .modifier(AgentHoverPopoverAttachment(agent: enableHoverCard ? agent : nil))
    }

    private var avatarBadge: some View {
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
                        .frame(width: max(6, size * 0.3), height: max(6, size * 0.3))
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
        if let image = effectiveImage {
            platformSwiftUIImage(image)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
        } else {
            fallbackGlyph
        }
    }

    private func platformSwiftUIImage(_ image: PlatformAvatarImage) -> Image {
        #if os(macOS)
        Image(nsImage: image)
        #else
        Image(uiImage: image)
        #endif
    }

    @ViewBuilder
    private var fallbackGlyph: some View {
        if let avatarEmoji, !avatarEmoji.isEmpty {
            Text(avatarEmoji)
                .font(.system(size: size * 0.56))
                .minimumScaleFactor(0.5)
        } else {
            Image(systemName: symbol)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(isOnEmphasizedSelection ? Color.white : tint)
        }
    }
}

// MARK: - macOS Hover Profile Popover

private struct AgentHoverPopoverAttachment: ViewModifier {
    let agent: AgentContact?

    #if os(macOS)
    @State private var isPresented = false
    @State private var isHoveringTrigger = false
    @State private var isHoveringPopover = false
    @State private var openTask: Task<Void, Never>?
    @State private var closeTask: Task<Void, Never>?
    #endif

    func body(content: Content) -> some View {
        #if os(macOS)
        if let agent {
            content
                .contentShape(Circle())
                .onHover { hovering in
                    handleTriggerHover(hovering)
                }
                .popover(isPresented: $isPresented, arrowEdge: .trailing) {
                    AgentHoverCardView(agent: agent) {
                        dismissImmediately()
                    }
                    .onHover { hovering in
                        handlePopoverHover(hovering)
                    }
                }
                .onDisappear {
                    dismissImmediately()
                }
                .onChange(of: agent.id) { _, _ in
                    dismissImmediately()
                }
                .onChange(of: isPresented) { _, presented in
                    if !presented {
                        isHoveringPopover = false
                        closeTask?.cancel()
                        closeTask = nil
                    }
                }
        } else {
            content
        }
        #else
        content
        #endif
    }

    #if os(macOS)
    private func handleTriggerHover(_ hovering: Bool) {
        isHoveringTrigger = hovering
        if hovering {
            closeTask?.cancel()
            closeTask = nil
            guard !isPresented else { return }
            openTask?.cancel()
            openTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled, isHoveringTrigger else { return }
                isPresented = true
            }
        } else {
            openTask?.cancel()
            openTask = nil
            scheduleClose(delayMilliseconds: 240)
        }
    }

    private func handlePopoverHover(_ hovering: Bool) {
        isHoveringPopover = hovering
        if hovering {
            closeTask?.cancel()
            closeTask = nil
        } else {
            scheduleClose(delayMilliseconds: 180)
        }
    }

    private func scheduleClose(delayMilliseconds: Int) {
        closeTask?.cancel()
        closeTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard !Task.isCancelled, !isHoveringTrigger, !isHoveringPopover else { return }
            isPresented = false
        }
    }

    private func dismissImmediately() {
        cancelTasks()
        isHoveringTrigger = false
        isHoveringPopover = false
        isPresented = false
    }

    private func cancelTasks() {
        openTask?.cancel()
        openTask = nil
        closeTask?.cancel()
        closeTask = nil
    }
    #endif
}

#if os(macOS)
private struct AgentHoverCardView: View {
    let agent: AgentContact
    let onDismiss: () -> Void

    @Environment(\.agentHoverCardContext) private var context
    @Environment(\.multicaOpenAction) private var openInMultica

    private var resolvedDescription: String? {
        if let desc = agent.descriptionText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !desc.isEmpty {
            return desc
        }
        let role = agent.role.trimmingCharacters(in: .whitespacesAndNewlines)
        if !role.isEmpty && role.lowercased() != "agent" {
            return role
        }
        return nil
    }

    private var resolvedRuntimeLabel: String? {
        if let name = context.runtimeName(agent)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        if agent.runtimeMode?.lowercased() == "cloud" {
            return "Multica Cloud"
        }
        return nil
    }

    private var resolvedRuntimeStatus: RuntimeStatus? {
        if let status = context.runtimeStatus(agent) {
            return status
        }
        if agent.runtimeMode?.lowercased() == "cloud" {
            return .online
        }
        switch agent.runtimeAvailability?.lowercased() {
        case "online": return .online
        case "unstable": return .unstable
        case "offline": return .offline
        default: return nil
        }
    }

    private var resolvedModel: String? {
        let trimmed = agent.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "Multica Agent" else { return nil }
        return trimmed
    }

    private var resolvedThinkingLevel: String? {
        guard let trimmed = agent.thinkingLevel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private var resolvedOwnerName: String? {
        guard let trimmed = agent.ownerName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private var hasMetadataRows: Bool {
        resolvedRuntimeLabel != nil
            || resolvedModel != nil
            || resolvedThinkingLevel != nil
            || !agent.skills.isEmpty
            || resolvedOwnerName != nil
    }

    private var canOpenChat: Bool {
        context.directThreadId(agent) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection

            if let description = resolvedDescription {
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if hasMetadataRows {
                VStack(alignment: .leading, spacing: 7) {
                    if let runtimeLabel = resolvedRuntimeLabel {
                        metadataRow(label: "Runtime") {
                            HStack(spacing: 5) {
                                if let runtimeStatus = resolvedRuntimeStatus {
                                    Image(systemName: runtimeStatus == .offline ? "wifi.slash" : "wifi")
                                        .font(.caption2)
                                        .foregroundStyle(runtimeStatus.tint)
                                }
                                Text(runtimeLabel)
                                    .font(.caption)
                                    .lineLimit(1)
                            }
                        }
                    }

                    if resolvedModel != nil || resolvedThinkingLevel != nil {
                        metadataRow(label: "Model") {
                            HStack(spacing: 5) {
                                if let model = resolvedModel {
                                    Text(model)
                                        .font(.system(.caption, design: .monospaced))
                                        .lineLimit(1)
                                }
                                if let effort = resolvedThinkingLevel {
                                    Text(effort)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.primary.opacity(0.08), in: Capsule())
                                }
                            }
                        }
                    }

                    if !agent.skills.isEmpty {
                        metadataRow(label: "Skills", alignment: .top) {
                            let visible = Array(agent.skills.prefix(4))
                            let overflow = max(0, agent.skills.count - visible.count)
                            SkillTagWrapLayout(spacing: 4) {
                                ForEach(visible, id: \.self) { skill in
                                    Text(skill)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.primary.opacity(0.08), in: Capsule())
                                }
                                if overflow > 0 {
                                    Text("+\(overflow)")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.primary.opacity(0.08), in: Capsule())
                                }
                            }
                        }
                    }

                    if let ownerName = resolvedOwnerName {
                        metadataRow(label: "Owner") {
                            Text(ownerName)
                                .font(.caption)
                                .lineLimit(1)
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                if canOpenChat {
                    Button {
                        context.openAgentChat(agent)
                        onDismiss()
                    } label: {
                        Label("打开会话", systemImage: "bubble.left.and.bubble.right")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Button {
                    if let threadId = context.directThreadId(agent) {
                        openInMultica(.chatSession(sessionId: ChatThread.extractResourceId(from: threadId)))
                    } else {
                        openInMultica(.agent(agentId: agent.id))
                    }
                    onDismiss()
                } label: {
                    Label(
                        openInMultica.isDesktopAppInstalled ? "在 Multica 中查看" : "在网页中查看",
                        systemImage: "arrow.up.forward.app"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer(minLength: 0)
            }
        }
        .padding(14)
        .frame(width: 292, alignment: .leading)
    }

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 10) {
            AgentAvatarView(
                agent: agent,
                showStatus: false,
                size: 42,
                enableHoverCard: false
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(agent.name)
                        .font(.headline)
                        .lineLimit(1)

                    if agent.visibility?.lowercased() == "private" {
                        Label("私有", systemImage: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                }

                HStack(spacing: 5) {
                    Circle()
                        .fill(agent.status.tint)
                        .frame(width: 7, height: 7)
                    Text(agent.status.localizedLabel)
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(agent.status.tint)
                }
            }

            Spacer(minLength: 0)
        }
    }

    private func metadataRow<Content: View>(
        label: String,
        alignment: VerticalAlignment = .center,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: alignment, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .leading)

            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Native SwiftUI `Layout` that wraps skill pill badges onto multiple lines cleanly.
private struct SkillTagWrapLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxLineWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentY += lineHeight + spacing
                currentX = 0
                lineHeight = 0
            }
            maxLineWidth = max(maxLineWidth, currentX + size.width)
            currentX += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }

        return CGSize(width: maxLineWidth, height: currentY + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentY += lineHeight + spacing
                currentX = bounds.minX
                lineHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height)
            )
            currentX += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
#endif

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
                AgentAvatarView(agent: agent, size: 40)
                Text(agent.name)
                    .font(.caption2)
            }
        }
    }
    .padding()
}
