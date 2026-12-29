import Foundation

// MARK: - Pinned session badges

/// Lightweight unread and status snapshot stored with a local pin.
///
/// Cross-workspace rows keep the last snapshot captured for that workspace, so badges
/// stay visible after the live thread list has been swapped out.
public struct PinnedSessionBadgeSnapshot: Codable, Sendable, Equatable, Hashable {
    public var unreadCount: Int
    public var signalCategory: MessageSignalCategory?
    public var hasPendingReview: Bool
    public var hasOpenBlocker: Bool
    /// Session-scoped running flag. Persisted so a pin keeps its spinner after a workspace switch.
    public var isRunning: Bool

    public init(
        unreadCount: Int = 0,
        signalCategory: MessageSignalCategory? = nil,
        hasPendingReview: Bool = false,
        hasOpenBlocker: Bool = false,
        isRunning: Bool = false
    ) {
        self.unreadCount = max(0, unreadCount)
        self.signalCategory = signalCategory
        self.hasPendingReview = hasPendingReview
        self.hasOpenBlocker = hasOpenBlocker
        self.isRunning = isRunning
    }

    private enum CodingKeys: String, CodingKey {
        case unreadCount
        case signalCategory
        case hasPendingReview
        case hasOpenBlocker
        case isRunning
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.unreadCount = max(0, try container.decodeIfPresent(Int.self, forKey: .unreadCount) ?? 0)
        self.signalCategory = try container.decodeIfPresent(MessageSignalCategory.self, forKey: .signalCategory)
        self.hasPendingReview = try container.decodeIfPresent(Bool.self, forKey: .hasPendingReview) ?? false
        self.hasOpenBlocker = try container.decodeIfPresent(Bool.self, forKey: .hasOpenBlocker) ?? false
        self.isRunning = try container.decodeIfPresent(Bool.self, forKey: .isRunning) ?? false
    }

    public static let empty = PinnedSessionBadgeSnapshot()

    public var showsStatusPill: Bool {
        if let signalCategory, signalCategory != .general, signalCategory != .milestone {
            return true
        }
        return hasPendingReview || hasOpenBlocker
    }
}

/// Chooses the badge a pin row should render.
///
/// The active workspace prefers the live thread. Every other workspace keeps the
/// snapshot last saved onto the pin.
public enum PinnedSessionBadgeResolver {
    public static func resolve(
        pin: PinnedSession,
        activeWorkspaceId: String?,
        liveThread: ChatThread?,
        liveBadge: PinnedSessionBadgeSnapshot?
    ) -> PinnedSessionBadgeSnapshot {
        if pin.workspaceId == activeWorkspaceId, let liveBadge, liveThread?.id == pin.sessionId {
            return liveBadge
        }
        return pin.badge ?? .empty
    }
}

// MARK: - Read watermark

/// Local proof that a thread was read, used to stop stale server unread counts from winning.
public struct ThreadReadWatermark: Codable, Sendable, Equatable, Hashable {
    public var lastReadMessageId: String?
    public var lastReadAt: Date

    public init(lastReadMessageId: String? = nil, lastReadAt: Date) {
        self.lastReadMessageId = lastReadMessageId
        self.lastReadAt = lastReadAt
    }
}

/// Monotonic merge of a local read watermark with a server thread payload.
public enum ReadWatermarkMerger {
    /// Server clocks a couple of minutes ahead of the device must not revive a thread just marked read.
    public static let clockSkewTolerance: TimeInterval = 180

    public static func advancedReadAt(local: Date?, messageAt: Date?, now: Date) -> Date {
        max(local ?? .distantPast, messageAt ?? .distantPast, now)
    }

    /// Unread count to keep after a thread-list sync.
    ///
    /// The later read timestamp wins. A thread the user left while its history was still
    /// loading stays read until that load finishes, even if the server payload is newer.
    public static func mergedUnreadCount(
        serverUnreadCount: Int,
        serverLastActivityAt: Date?,
        local: ThreadReadWatermark?,
        isViewing: Bool,
        leftWhileMessagesLoading: Bool
    ) -> Int {
        let serverUnread = max(0, serverUnreadCount)
        if isViewing || leftWhileMessagesLoading {
            return 0
        }
        guard let local else { return serverUnread }
        guard let serverLastActivityAt else { return 0 }
        if serverLastActivityAt <= local.lastReadAt { return 0 }
        if serverLastActivityAt.timeIntervalSince(local.lastReadAt) <= clockSkewTolerance {
            return 0
        }
        return serverUnread
    }
}

// MARK: - Workspace switch presentation

/// Decides when a workspace change may blank the sidebar or the conversation.
public enum WorkspaceSwitchPresentation {
    /// Full-screen loaders are only for a workspace that has nothing cached to draw.
    public static func blocksSidebar(
        isSwitchingWorkspace: Bool,
        isLoadingThreads: Bool,
        hasThreads: Bool
    ) -> Bool {
        !hasThreads && (isSwitchingWorkspace || isLoadingThreads)
    }

    public static func blocksDetail(
        isSwitchingWorkspace: Bool,
        hasThreads: Bool,
        hasSelectedThread: Bool
    ) -> Bool {
        isSwitchingWorkspace && !hasThreads && !hasSelectedThread
    }
}

/// Freezes the sidebar 「待决策」 count until a hydration pass finishes.
public struct PendingDecisionPublicationGate: Sendable, Equatable {
    public var isHolding: Bool
    public var settledCount: Int
    public var keepRestoredBaseline: Bool

    public init(isHolding: Bool = false, settledCount: Int = 0, keepRestoredBaseline: Bool = false) {
        self.isHolding = isHolding
        self.settledCount = max(0, settledCount)
        self.keepRestoredBaseline = keepRestoredBaseline
    }

    public func displayedCount(live: Int) -> Int {
        isHolding ? settledCount : max(0, live)
    }

    public mutating func begin(live: Int) {
        if !keepRestoredBaseline {
            settledCount = max(0, live)
        }
        isHolding = true
    }

    public mutating func end(live: Int) {
        guard isHolding else { return }
        isHolding = false
        keepRestoredBaseline = false
        settledCount = max(0, live)
    }

    public mutating func restoreBaseline(_ count: Int) {
        settledCount = max(0, count)
        keepRestoredBaseline = true
        isHolding = false
    }
}

// MARK: - Workspace snapshot

/// In-memory picture of one workspace, restored instantly on the next visit.
public struct WorkspaceDesktopSnapshot: Sendable {
    public var workspaceId: String
    public var threads: [ChatThread]
    public var messagesByThread: [String: [ChatMessageItem]]
    public var selectedThreadId: String?
    public var agents: [AgentContact]
    public var runtimes: [RuntimeNode]
    public var projects: [MulticaProject]
    public var settledPendingDecisionCount: Int
    public var readWatermarks: [String: ThreadReadWatermark]
    public var readsProtectedWhileLoading: Set<String>

    public init(
        workspaceId: String,
        threads: [ChatThread],
        messagesByThread: [String: [ChatMessageItem]],
        selectedThreadId: String?,
        agents: [AgentContact],
        runtimes: [RuntimeNode],
        projects: [MulticaProject],
        settledPendingDecisionCount: Int,
        readWatermarks: [String: ThreadReadWatermark],
        readsProtectedWhileLoading: Set<String>
    ) {
        self.workspaceId = workspaceId
        self.threads = threads
        self.messagesByThread = messagesByThread
        self.selectedThreadId = selectedThreadId
        self.agents = agents
        self.runtimes = runtimes
        self.projects = projects
        self.settledPendingDecisionCount = settledPendingDecisionCount
        self.readWatermarks = readWatermarks
        self.readsProtectedWhileLoading = readsProtectedWhileLoading
    }

    public var hasDisplayableContent: Bool {
        !threads.isEmpty || selectedThreadId != nil
    }
}

public final class WorkspaceSnapshotCache: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [String: WorkspaceDesktopSnapshot] = [:]

    public init() {}

    public func save(_ snapshot: WorkspaceDesktopSnapshot) {
        guard !snapshot.workspaceId.isEmpty else { return }
        lock.lock()
        snapshots[snapshot.workspaceId] = snapshot
        lock.unlock()
    }

    public func snapshot(for workspaceId: String) -> WorkspaceDesktopSnapshot? {
        guard !workspaceId.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return snapshots[workspaceId]
    }
}

// MARK: - Agent rebind

public extension AgentContact {
    /// Identity-only contact used when a thread names an agent the store has not loaded yet.
    /// Status stays idle so the row does not flash offline, and the real record replaces it on rebind.
    static func unresolvedPlaceholder(id: String) -> AgentContact {
        AgentContact(
            id: id,
            name: "",
            role: "",
            model: "",
            runtimeId: "",
            status: .idle,
            avatarSymbol: "sparkles"
        )
    }

    var isUnresolvedPlaceholder: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && avatarUrl == nil
            && avatarEmoji == nil
    }
}

public enum AgentParticipantRebinder {
    /// Replaces each participant with the store's record for the same id.
    /// Agents missing from `agents` keep the participant already on the thread.
    public static func rebind(threads: [ChatThread], agents: [AgentContact]) -> [ChatThread] {
        guard !agents.isEmpty else { return threads }
        let lookup = Dictionary(agents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return threads.map { thread in
            var copy = thread
            guard !copy.participants.isEmpty else { return copy }
            copy.participants = copy.participants.map { lookup[$0.id] ?? $0 }
            return copy
        }
    }
}

// MARK: - Issue row subtitles

public enum IssueRowSubtitlePolicy {
    public static let hydratingPlaceholder = "正在加载摘要…"
    public static let emptyPlaceholder = "暂无摘要"

    public static func displayText(
        preview: String,
        activeIssueId: String?,
        isHydrating: Bool
    ) -> String {
        let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || isRawIdentifier(trimmed, activeIssueId: activeIssueId) {
            return isHydrating ? hydratingPlaceholder : emptyPlaceholder
        }
        return trimmed
    }

    public static func isRawIdentifier(_ text: String, activeIssueId: String?) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let activeIssueId {
            let id = activeIssueId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty, trimmed == id || trimmed == "issue:\(id)" {
                return true
            }
        }
        return isUUIDString(trimmed)
    }

    public static func isUUIDString(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 36 else { return false }
        let parts = trimmed.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 5,
              parts.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return parts.allSatisfy { part in
            part.allSatisfy { ($0.isHexDigit) }
        }
    }
}

private extension Character {
    var isHexDigit: Bool {
        guard let value = unicodeScalars.first, unicodeScalars.count == 1 else { return false }
        return CharacterSet.hexadecimals.contains(value)
    }
}

private extension CharacterSet {
    static let hexadecimals = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
}

// MARK: - Linked issue pills

public enum LinkedIssuePillLayout {
    /// Widest-first candidates. The view picks the first row that fits without cutting a label.
    public static let candidateVisibleLimits: [Int] = [12, 8, 4, 2, 1]

    public static func overflowCount(total: Int, visibleLimit: Int) -> Int {
        max(0, total - max(0, visibleLimit))
    }
}

// MARK: - Outline popover

public extension ConversationOutlineHoverPolicy {
    /// Clicks outside the minimap and the card dismiss the popover.
    static func shouldDismissForOutsideClick(
        isHoveringMinimap: Bool,
        isHoveringCard: Bool
    ) -> Bool {
        !isHoveringMinimap && !isHoveringCard
    }
}

// MARK: - Inline markdown leftovers

/// Recognizes bold and inline code that sit next to list markers or fences, so raw `**` and
/// backticks are not left in the timeline when the system markdown parser bails out.
public enum MarkdownInlineRepair {
    public enum SpanKind: String, Sendable, Equatable {
        case text
        case bold
        case code
    }

    public struct Span: Sendable, Equatable {
        public var kind: SpanKind
        public var text: String

        public init(kind: SpanKind, text: String) {
            self.kind = kind
            self.text = text
        }
    }

    /// Moves a fence that shares a line with prose onto its own line so the block parser can see it.
    public static func isolateFences(_ markdown: String) -> String {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var output: [String] = []
        output.reserveCapacity(lines.count)
        for line in lines {
            output.append(contentsOf: splitFenceSharingLine(line))
        }
        return output.joined(separator: "\n")
    }

    public static func spans(in source: String) -> [Span] {
        var result: [Span] = []
        var buffer = ""
        let chars = Array(source)
        var index = 0

        func flushText() {
            guard !buffer.isEmpty else { return }
            result.append(Span(kind: .text, text: buffer))
            buffer.removeAll(keepingCapacity: true)
        }

        while index < chars.count {
            if chars[index] == "`",
               let end = closingDelimiter(chars, from: index + 1, marker: "`") {
                let inner = String(chars[(index + 1)..<end])
                if !inner.isEmpty && !inner.contains("\n") {
                    flushText()
                    result.append(Span(kind: .code, text: inner))
                    index = end + 1
                    continue
                }
            }
            if chars[index] == "*",
               index + 1 < chars.count,
               chars[index + 1] == "*",
               let end = closingPair(chars, from: index + 2, marker: "*") {
                let inner = String(chars[(index + 2)..<end])
                if !inner.isEmpty && !inner.contains("\n") {
                    flushText()
                    let nested = spans(in: inner)
                    if nested.allSatisfy({ $0.kind == .text }) {
                        result.append(Span(kind: .bold, text: inner))
                    } else {
                        for span in nested {
                            if span.kind == .text {
                                result.append(Span(kind: .bold, text: span.text))
                            } else {
                                result.append(span)
                            }
                        }
                    }
                    index = end + 2
                    continue
                }
            }
            buffer.append(chars[index])
            index += 1
        }
        flushText()
        return result
    }

    public static func plainText(in source: String) -> String {
        spans(in: source).map(\.text).joined()
    }

    /// Inline Markdown exactly as chat bubbles render it, before styling.
    public static func parsedInline(_ source: String) -> AttributedString {
        let prepared = isolateFences(source)
            .replacingOccurrences(of: "```", with: "")
            .replacingOccurrences(of: "~~~", with: "")
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if let parsed = try? AttributedString(markdown: prepared, options: options),
           !containsRawTokens(String(parsed.characters)) {
            return parsed
        }
        return attributedString(from: prepared)
    }

    public static func containsRawTokens(_ visible: String) -> Bool {
        visible.contains("**") || visible.contains("`")
    }

    public static func attributedString(from source: String) -> AttributedString {
        var result = AttributedString()
        for span in spans(in: source) where !span.text.isEmpty {
            var piece = AttributedString(span.text)
            switch span.kind {
            case .bold:
                piece.inlinePresentationIntent = .stronglyEmphasized
            case .code:
                piece.inlinePresentationIntent = .code
            case .text:
                break
            }
            result.append(piece)
        }
        return result
    }

    private static func splitFenceSharingLine(_ line: String) -> [String] {
        guard let range = fenceRange(in: line) else { return [line] }
        let before = String(line[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
        let after = String(line[range.lowerBound...]).trimmingCharacters(in: .whitespaces)
        let trimmedLine = line.trimmingCharacters(in: .whitespaces)
        if trimmedLine.hasPrefix("```") || trimmedLine.hasPrefix("~~~") {
            return [line]
        }
        var parts: [String] = []
        if !before.isEmpty { parts.append(before) }
        if !after.isEmpty { parts.append(after) }
        return parts.isEmpty ? [line] : parts
    }

    private static func fenceRange(in line: String) -> Range<String.Index>? {
        if let range = line.range(of: "```") { return range }
        return line.range(of: "~~~")
    }

    private static func closingDelimiter(
        _ chars: [Character],
        from start: Int,
        marker: Character
    ) -> Int? {
        guard start < chars.count else { return nil }
        var index = start
        while index < chars.count {
            if chars[index] == "\n" { return nil }
            if chars[index] == marker { return index }
            index += 1
        }
        return nil
    }

    private static func closingPair(_ chars: [Character], from start: Int, marker: Character) -> Int? {
        guard start < chars.count else { return nil }
        var index = start
        while index + 1 < chars.count {
            if chars[index] == "\n" { return nil }
            if chars[index] == marker && chars[index + 1] == marker { return index }
            index += 1
        }
        return nil
    }
}
