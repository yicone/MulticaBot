import Foundation

/// One precomputed row in the conversation table of contents.
///
/// Summaries are truncated when the outline is built, so popover scrolling never
/// runs Markdown cleaning or live regex work.
public struct TOCItem: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let messageId: UUID
    public let summary: String
    public let isParent: Bool
    public let indentLevel: Int
    public let relativeTimeText: String
    public let kind: ConversationOutlineNodeKind
    public let avatar: ConversationOutlineAvatar?
    public let participantAvatars: [ConversationOutlineAvatar]

    public init(
        messageId: UUID,
        summary: String,
        isParent: Bool,
        indentLevel: Int,
        relativeTimeText: String,
        kind: ConversationOutlineNodeKind,
        avatar: ConversationOutlineAvatar? = nil,
        participantAvatars: [ConversationOutlineAvatar] = []
    ) {
        self.id = messageId
        self.messageId = messageId
        self.summary = summary
        self.isParent = isParent
        self.indentLevel = indentLevel
        self.relativeTimeText = relativeTimeText
        self.kind = kind
        self.avatar = avatar
        self.participantAvatars = participantAvatars
    }
}

/// Builds immutable TOC rows from a cached conversation outline.
public enum TOCItemBuilder: Sendable {
    public static let maxSummaryLength = 88

    public static func items(from outline: ConversationOutline) -> [TOCItem] {
        var rows: [TOCItem] = []
        rows.reserveCapacity(outline.totalNodeCount)
        for parent in outline.parents {
            rows.append(
                TOCItem(
                    messageId: parent.messageId,
                    summary: truncatedSummary(parent.title),
                    isParent: true,
                    indentLevel: 0,
                    relativeTimeText: parent.relativeTimeText,
                    kind: parent.kind,
                    avatar: parent.participantAvatars.first,
                    participantAvatars: parent.participantAvatars
                )
            )
            for child in parent.children {
                rows.append(
                    TOCItem(
                        messageId: child.messageId,
                        summary: truncatedSummary(child.summary),
                        isParent: false,
                        indentLevel: 1,
                        relativeTimeText: child.relativeTimeText,
                        kind: child.kind,
                        avatar: child.avatar,
                        participantAvatars: []
                    )
                )
            }
        }
        return rows
    }

    public static func truncatedSummary(_ raw: String) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "" }
        if collapsed.count <= maxSummaryLength {
            return collapsed
        }
        let end = collapsed.index(collapsed.startIndex, offsetBy: maxSummaryLength - 1)
        return String(collapsed[..<end]).trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// The TOC popover refreshes only when the thread or turn count changes.
/// Streaming characters and main-timeline scroll progress must not rebuild it.
public enum TOCPopoverIsolation: Sendable {
    public static func shouldRefresh(
        previousThreadId: String?,
        threadId: String,
        previousTurnCount: Int,
        turnCount: Int
    ) -> Bool {
        previousThreadId != threadId || previousTurnCount != turnCount
    }

    public static func turnCount(messageCount: Int, streamingTail: Bool) -> Int {
        _ = streamingTail
        return max(0, messageCount)
    }
}
