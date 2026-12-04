import SwiftUI
import MulticaCore

extension AgentStatus {
    var tint: Color {
        switch self {
        case .idle: return .green
        case .running: return .blue
        case .waitingReview: return .orange
        case .offline: return .gray
        }
    }

    var localizedLabel: String {
        switch self {
        case .idle: return "空闲"
        case .running: return "运行中"
        case .waitingReview: return "待审批"
        case .offline: return "离线"
        }
    }
}

extension RuntimeStatus {
    var tint: Color {
        switch self {
        case .online: return .green
        case .unstable: return .yellow
        case .offline: return .gray
        }
    }

    var localizedLabel: String {
        switch self {
        case .online: return "在线"
        case .unstable: return "不稳定"
        case .offline: return "离线"
        }
    }
}

extension ReviewDecision {
    var tint: Color {
        switch self {
        case .pending: return .orange
        case .approved: return .green
        case .changesRequested: return .blue
        case .rejected: return .red
        }
    }

    var localizedLabel: String {
        switch self {
        case .pending: return "待审批"
        case .approved: return "已批准"
        case .changesRequested: return "已请求修改"
        case .rejected: return "已拒绝"
        }
    }
}

enum MessageTimestampFormatter {
    /// Relative within a day, absolute beyond it, so old history does not read as "366d ago".
    static func string(for date: Date, relativeTo now: Date = Date()) -> String {
        let delta = now.timeIntervalSince(date)
        if delta < 86_400 {
            return RelativeTimeFormatter.string(from: date, relativeTo: now)
        }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}

enum InlineMarkdown {
    /// Inline-only Markdown (bold, code, links) that keeps the author's line breaks.
    /// Falls back to plain text for partial Markdown, which is normal mid-stream.
    static func attributed(_ source: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        return (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
    }
}
