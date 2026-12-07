import Foundation

public enum WebhookPayloadError: Error, Sendable, Equatable, LocalizedError {
    case emptyBody
    case invalidUTF8
    case invalidJSON

    public var errorDescription: String? {
        switch self {
        case .emptyBody:
            return "Webhook 请求体为空"
        case .invalidUTF8:
            return "Webhook 请求体不是有效的 UTF-8 编码"
        case .invalidJSON:
            return "Webhook 请求体必须是有效的 JSON 格式"
        }
    }
}

/// Structured result of parsing an incoming webhook JSON payload and HTTP headers.
public struct ParsedWebhookPayload: Sendable, Equatable, Hashable {
    public let source: String
    public let eventType: String?
    public let summary: String
    public let explicitMessage: String?
    public let prettyJSON: String
    public let wasTruncated: Bool

    public init(
        source: String,
        eventType: String? = nil,
        summary: String,
        explicitMessage: String? = nil,
        prettyJSON: String,
        wasTruncated: Bool = false
    ) {
        self.source = source
        self.eventType = eventType
        self.summary = summary
        self.explicitMessage = explicitMessage
        self.prettyJSON = prettyJSON
        self.wasTruncated = wasTruncated
    }
}

/// Deterministic prompt envelope injected into a Direct Chat session when a webhook fires.
///
/// Both optimistic local `.userPrompt` messages and REST-reloaded history messages round-trip
/// through `WebhookEnvelope.parse(from:)` so the chat timeline renders a compact expandable
/// divider bar instead of an oversized raw-JSON blue chat bubble.
public struct WebhookEnvelope: Sendable, Equatable, Hashable {
    public static let markerLine = "[MulticaBot Webhook]"
    public static let separatorLine = "---"

    public let source: String
    public let eventType: String?
    public let summary: String
    public let explicitMessage: String?
    public let rawPayloadJSON: String

    public init(
        source: String,
        eventType: String? = nil,
        summary: String,
        explicitMessage: String? = nil,
        rawPayloadJSON: String
    ) {
        self.source = source
        self.eventType = eventType
        self.summary = summary
        self.explicitMessage = explicitMessage
        self.rawPayloadJSON = rawPayloadJSON
    }

    public var headerBadgeText: String {
        if let eventType, !eventType.isEmpty {
            return "\(source) · \(eventType)"
        }
        return source
    }

    public static func formatPrompt(from parsed: ParsedWebhookPayload) -> String {
        var lines: [String] = [
            markerLine,
            "source: \(sanitizeMetadataLine(parsed.source, fallback: "Webhook"))",
        ]
        if let eventType = parsed.eventType?.trimmingCharacters(in: .whitespacesAndNewlines),
           !eventType.isEmpty {
            lines.append("event: \(sanitizeMetadataLine(eventType, fallback: "event"))")
        }
        lines.append("summary: \(sanitizeMetadataLine(parsed.summary, fallback: "收到 Webhook 触发事件"))")
        lines.append(separatorLine)

        if let explicitMessage = parsed.explicitMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitMessage.isEmpty {
            lines.append(explicitMessage)
            lines.append("")
        } else {
            lines.append("收到外部 Webhook 事件，请结合以下负载进行分析并采取必要的下一步行动。")
            lines.append("")
        }

        lines.append("```json")
        lines.append(parsed.prettyJSON)
        lines.append("```")
        return lines.joined(separator: "\n")
    }

    /// Deterministically recognizes and decodes a webhook-injected prompt message.
    public static func parse(from text: String) -> WebhookEnvelope? {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard normalized.hasPrefix(markerLine) else { return nil }
        let lines = normalized.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == markerLine else { return nil }

        var source: String?
        var eventType: String?
        var summary: String?
        var separatorIndex: Int?

        for idx in 1..<lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed == separatorLine {
                separatorIndex = idx
                break
            }
            if let value = extractField("source:", from: trimmed) {
                source = value
            } else if let value = extractField("event:", from: trimmed) {
                eventType = value
            } else if let value = extractField("summary:", from: trimmed) {
                summary = value
            }
        }

        guard let resolvedSource = source, !resolvedSource.isEmpty,
              let resolvedSummary = summary, !resolvedSummary.isEmpty,
              let separatorIndex else {
            return nil
        }

        let bodySlice = lines.dropFirst(separatorIndex + 1)
        let bodyText = bodySlice.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)

        let rawJSON: String
        var explicitMessage: String?

        if let fenceStart = bodyText.range(of: "```json\n"),
           let fenceEnd = bodyText.range(of: "\n```", range: fenceStart.upperBound..<bodyText.endIndex) {
            rawJSON = String(bodyText[fenceStart.upperBound..<fenceEnd.lowerBound])
            let leading = String(bodyText[..<fenceStart.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !leading.isEmpty && !leading.hasPrefix("收到外部 Webhook 事件") {
                explicitMessage = leading
            }
        } else if let fenceStart = bodyText.range(of: "```\n"),
                  let fenceEnd = bodyText.range(of: "\n```", range: fenceStart.upperBound..<bodyText.endIndex) {
            rawJSON = String(bodyText[fenceStart.upperBound..<fenceEnd.lowerBound])
            let leading = String(bodyText[..<fenceStart.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !leading.isEmpty && !leading.hasPrefix("收到外部 Webhook 事件") {
                explicitMessage = leading
            }
        } else {
            rawJSON = bodyText
        }

        return WebhookEnvelope(
            source: resolvedSource,
            eventType: eventType,
            summary: resolvedSummary,
            explicitMessage: explicitMessage,
            rawPayloadJSON: rawJSON
        )
    }

    private static func extractField(_ prefix: String, from line: String) -> String? {
        guard line.lowercased().hasPrefix(prefix) else { return nil }
        let value = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func sanitizeMetadataLine(_ raw: String, fallback: String) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return singleLine.isEmpty ? fallback : singleLine
    }
}

/// Pure, zero-dependency parser & formatter for incoming webhook JSON payloads.
public enum WebhookPayloadParser: Sendable {
    public static let maxFormattedJSONCharacters = 16_384

    public static func parse(
        body: Data,
        headers: [String: String] = [:]
    ) throws -> ParsedWebhookPayload {
        guard !body.isEmpty else {
            throw WebhookPayloadError.emptyBody
        }
        guard String(data: body, encoding: .utf8) != nil else {
            throw WebhookPayloadError.invalidUTF8
        }

        let normalizedHeaders = Dictionary(
            uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) }
        )

        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed])
        } catch {
            throw WebhookPayloadError.invalidJSON
        }

        guard JSONSerialization.isValidJSONObject(jsonObject) else {
            throw WebhookPayloadError.invalidJSON
        }

        let (prettyJSON, wasTruncated) = formatPrettyJSON(jsonObject)

        guard let dict = jsonObject as? [String: Any] else {
            if let array = jsonObject as? [Any] {
                return ParsedWebhookPayload(
                    source: detectHeaderSource(normalizedHeaders) ?? "Webhook",
                    eventType: normalizedHeaders["x-github-event"] ?? normalizedHeaders["sentry-hook-resource"],
                    summary: "收到 JSON 数组事件（共 \(array.count) 项）",
                    explicitMessage: nil,
                    prettyJSON: prettyJSON,
                    wasTruncated: wasTruncated
                )
            }
            throw WebhookPayloadError.invalidJSON
        }

        let explicitMessage = nonEmptyString(dict["message"]) ?? nonEmptyString(dict["prompt"])

        // 1. Detect provider first for clean source & event metadata
        if isGitHub(dict: dict, headers: normalizedHeaders) {
            return formatGitHub(
                dict: dict,
                headers: normalizedHeaders,
                explicitMessage: explicitMessage,
                prettyJSON: prettyJSON,
                wasTruncated: wasTruncated
            )
        }

        if isSentry(dict: dict, headers: normalizedHeaders) {
            return formatSentry(
                dict: dict,
                headers: normalizedHeaders,
                explicitMessage: explicitMessage,
                prettyJSON: prettyJSON,
                wasTruncated: wasTruncated
            )
        }

        if isVercel(dict: dict, headers: normalizedHeaders) {
            return formatVercel(
                dict: dict,
                headers: normalizedHeaders,
                explicitMessage: explicitMessage,
                prettyJSON: prettyJSON,
                wasTruncated: wasTruncated
            )
        }

        // 2. Explicit `message` / `prompt` or generic JSON fallback
        let source = nonEmptyString(dict["source"])
            ?? nonEmptyString(dict["provider"])
            ?? nonEmptyString(dict["service"])
            ?? detectHeaderSource(normalizedHeaders)
            ?? "Webhook"

        let eventType = nonEmptyString(dict["event"])
            ?? nonEmptyString(dict["event_type"])
            ?? nonEmptyString(dict["type"])
            ?? nonEmptyString(dict["action"])

        if let explicitMessage {
            let titlePrefix = nonEmptyString(dict["title"])
            let rawSummary: String
            if let titlePrefix, !explicitMessage.contains(titlePrefix) {
                rawSummary = "\(titlePrefix)：\(explicitMessage)"
            } else {
                rawSummary = explicitMessage
            }
            return ParsedWebhookPayload(
                source: source,
                eventType: eventType,
                summary: MessageSignalClassifier.compactSnippet(rawSummary, maxLength: 140, fallback: "收到 Webhook 消息"),
                explicitMessage: explicitMessage,
                prettyJSON: prettyJSON,
                wasTruncated: wasTruncated
            )
        }

        let candidateSummary = nonEmptyString(dict["summary"])
            ?? nonEmptyString(dict["title"])
            ?? nonEmptyString(dict["subject"])
            ?? nonEmptyString(dict["description"])
            ?? nonEmptyString(dict["text"])
            ?? nonEmptyString(dict["body"])
            ?? nonEmptyString(dict["status"])
            ?? fallbackKeySummary(dict)

        return ParsedWebhookPayload(
            source: source,
            eventType: eventType,
            summary: MessageSignalClassifier.compactSnippet(candidateSummary, maxLength: 140, fallback: "收到 JSON Webhook 事件"),
            explicitMessage: nil,
            prettyJSON: prettyJSON,
            wasTruncated: wasTruncated
        )
    }

    // MARK: - Provider Detection

    private static func isGitHub(dict: [String: Any], headers: [String: String]) -> Bool {
        if nonEmptyString(headers["x-github-event"]) != nil {
            return true
        }
        if let repo = dict["repository"] as? [String: Any],
           nonEmptyString(repo["full_name"]) != nil {
            return dict["pull_request"] != nil
                || dict["issue"] != nil
                || dict["workflow_run"] != nil
                || dict["commits"] != nil
                || dict["ref"] != nil
                || dict["release"] != nil
        }
        return false
    }

    private static func isSentry(dict: [String: Any], headers: [String: String]) -> Bool {
        if nonEmptyString(headers["sentry-hook-resource"]) != nil
            || nonEmptyString(headers["x-sentry-hook-resource"]) != nil {
            return true
        }
        if let data = dict["data"] as? [String: Any], data["issue"] is [String: Any] || data["event"] is [String: Any] {
            return true
        }
        let hasProject = nonEmptyString(dict["project"]) != nil
            || nonEmptyString(dict["project_name"]) != nil
            || nonEmptyString(dict["project_slug"]) != nil
        let hasSentrySignal = nonEmptyString(dict["culprit"]) != nil
            || (dict["event"] as? [String: Any])?["event_id"] != nil
            || (nonEmptyString(dict["level"]) != nil && (nonEmptyString(dict["url"])?.contains("sentry") == true || nonEmptyString(dict["web_url"])?.contains("sentry") == true || nonEmptyString(dict["culprit"]) != nil))
        return hasProject && hasSentrySignal
    }

    private static func isVercel(dict: [String: Any], headers: [String: String]) -> Bool {
        if nonEmptyString(headers["x-vercel-signature"]) != nil {
            return true
        }
        if let type = nonEmptyString(dict["type"])?.lowercased(),
           type.hasPrefix("deployment.") || type.hasPrefix("project.") || type.hasPrefix("domain.") {
            return true
        }
        if let payload = dict["payload"] as? [String: Any], payload["deployment"] is [String: Any] {
            return true
        }
        if let deployment = dict["deployment"] as? [String: Any],
           nonEmptyString(deployment["url"]) != nil || nonEmptyString(deployment["name"]) != nil {
            return true
        }
        return false
    }

    private static func detectHeaderSource(_ headers: [String: String]) -> String? {
        if nonEmptyString(headers["x-github-event"]) != nil { return "GitHub" }
        if nonEmptyString(headers["sentry-hook-resource"]) != nil || nonEmptyString(headers["x-sentry-hook-resource"]) != nil {
            return "Sentry"
        }
        if nonEmptyString(headers["x-vercel-signature"]) != nil { return "Vercel" }
        return nil
    }

    // MARK: - Provider Formatters

    private static func formatGitHub(
        dict: [String: Any],
        headers: [String: String],
        explicitMessage: String?,
        prettyJSON: String,
        wasTruncated: Bool
    ) -> ParsedWebhookPayload {
        let baseEvent = nonEmptyString(headers["x-github-event"]) ?? inferGitHubEvent(from: dict)
        let action = nonEmptyString(dict["action"])
        let eventType = [baseEvent, action].compactMap { $0 }.joined(separator: ".")
        let repoName = nonEmptyString((dict["repository"] as? [String: Any])?["full_name"])
            ?? nonEmptyString((dict["repository"] as? [String: Any])?["name"])
        let sender = nonEmptyString((dict["sender"] as? [String: Any])?["login"])

        var summary: String
        if let explicitMessage {
            summary = explicitMessage
        } else if let pr = dict["pull_request"] as? [String: Any] {
            let number = intValue(pr["number"]).map { "#\($0)" } ?? ""
            let title = nonEmptyString(pr["title"]) ?? "Pull Request"
            let actor = sender.map { " (\($0))" } ?? ""
            let prefix = repoName.map { "\($0) " } ?? ""
            let act = action.map { "[\($0)] " } ?? ""
            summary = "\(prefix)\(number) \(act)\(title)\(actor)".trimmingCharacters(in: .whitespaces)
        } else if let issue = dict["issue"] as? [String: Any] {
            let number = intValue(issue["number"]).map { "#\($0)" } ?? ""
            let title = nonEmptyString(issue["title"]) ?? "Issue"
            let actor = sender.map { " (\($0))" } ?? ""
            let prefix = repoName.map { "\($0) " } ?? ""
            let act = action.map { "[\($0)] " } ?? ""
            summary = "\(prefix)\(number) \(act)\(title)\(actor)".trimmingCharacters(in: .whitespaces)
        } else if let run = dict["workflow_run"] as? [String: Any] {
            let name = nonEmptyString(run["name"]) ?? "Workflow"
            let status = nonEmptyString(run["conclusion"]) ?? nonEmptyString(run["status"]) ?? action ?? "updated"
            let branch = nonEmptyString(run["head_branch"]).map { " on \($0)" } ?? ""
            let prefix = repoName.map { "\($0) · " } ?? ""
            summary = "\(prefix)\(name): \(status)\(branch)"
        } else if let ref = nonEmptyString(dict["ref"]) {
            let branch = ref.replacingOccurrences(of: "refs/heads/", with: "")
            let commits = dict["commits"] as? [[String: Any]] ?? []
            let headMessage = nonEmptyString((dict["head_commit"] as? [String: Any])?["message"])
                ?? nonEmptyString(commits.first?["message"])
            let firstLine = headMessage?.components(separatedBy: .newlines).first ?? ""
            let countLabel = commits.isEmpty ? "push" : "\(commits.count) commit\(commits.count == 1 ? "" : "s")"
            let prefix = repoName.map { "\($0)@" } ?? ""
            summary = firstLine.isEmpty
                ? "\(prefix)\(branch) (\(countLabel))"
                : "\(prefix)\(branch) (\(countLabel)): \(firstLine)"
        } else {
            let parts = [repoName, eventType.isEmpty ? nil : eventType, sender.map { "by \($0)" }].compactMap { $0 }
            summary = parts.isEmpty ? "收到 GitHub 事件" : parts.joined(separator: " · ")
        }

        return ParsedWebhookPayload(
            source: "GitHub",
            eventType: eventType.isEmpty ? "event" : eventType,
            summary: MessageSignalClassifier.compactSnippet(summary, maxLength: 140, fallback: "GitHub 事件"),
            explicitMessage: explicitMessage,
            prettyJSON: prettyJSON,
            wasTruncated: wasTruncated
        )
    }

    private static func inferGitHubEvent(from dict: [String: Any]) -> String? {
        if dict["pull_request"] != nil { return "pull_request" }
        if dict["issue"] != nil { return "issues" }
        if dict["workflow_run"] != nil { return "workflow_run" }
        if dict["commits"] != nil || dict["ref"] != nil { return "push" }
        if dict["release"] != nil { return "release" }
        return nil
    }

    private static func formatSentry(
        dict: [String: Any],
        headers: [String: String],
        explicitMessage: String?,
        prettyJSON: String,
        wasTruncated: Bool
    ) -> ParsedWebhookPayload {
        let data = dict["data"] as? [String: Any]
        let issue = data?["issue"] as? [String: Any]
        let event = (data?["event"] as? [String: Any]) ?? (dict["event"] as? [String: Any])

        let resource = nonEmptyString(headers["sentry-hook-resource"])
            ?? nonEmptyString(headers["x-sentry-hook-resource"])
            ?? (issue != nil ? "issue" : "alert")
        let action = nonEmptyString(dict["action"])
        let eventType = [resource, action].compactMap { $0 }.joined(separator: ".")

        let project = nonEmptyString((issue?["project"] as? [String: Any])?["slug"])
            ?? nonEmptyString((issue?["project"] as? [String: Any])?["name"])
            ?? nonEmptyString(dict["project_name"])
            ?? nonEmptyString(dict["project_slug"])
            ?? nonEmptyString(dict["project"])
        let level = (nonEmptyString(issue?["level"])
            ?? nonEmptyString(event?["level"])
            ?? nonEmptyString(dict["level"]))?.uppercased()
        let title = nonEmptyString(issue?["title"])
            ?? nonEmptyString(event?["title"])
            ?? nonEmptyString(dict["title"])
            ?? explicitMessage
            ?? "Sentry Alert"
        let culprit = nonEmptyString(issue?["culprit"])
            ?? nonEmptyString(event?["culprit"])
            ?? nonEmptyString(dict["culprit"])

        var parts: [String] = []
        if let level { parts.append("[\(level)]") }
        if let project { parts.append("\(project):") }
        parts.append(title)
        if let culprit, !title.contains(culprit) {
            parts.append("(\(culprit))")
        }

        let summary = explicitMessage ?? parts.joined(separator: " ")
        return ParsedWebhookPayload(
            source: "Sentry",
            eventType: eventType.isEmpty ? "alert" : eventType,
            summary: MessageSignalClassifier.compactSnippet(summary, maxLength: 140, fallback: "Sentry 告警"),
            explicitMessage: explicitMessage,
            prettyJSON: prettyJSON,
            wasTruncated: wasTruncated
        )
    }

    private static func formatVercel(
        dict: [String: Any],
        headers: [String: String],
        explicitMessage: String?,
        prettyJSON: String,
        wasTruncated: Bool
    ) -> ParsedWebhookPayload {
        _ = headers
        let payload = dict["payload"] as? [String: Any]
        let deployment = (payload?["deployment"] as? [String: Any]) ?? (dict["deployment"] as? [String: Any])
        let project = payload?["project"] as? [String: Any]

        let eventType = nonEmptyString(dict["type"]) ?? "deployment"
        let projectName = nonEmptyString(project?["name"])
            ?? nonEmptyString(payload?["name"])
            ?? nonEmptyString(deployment?["name"])
            ?? nonEmptyString(dict["name"])
        let target = nonEmptyString(payload?["target"])
            ?? nonEmptyString(deployment?["target"])
            ?? nonEmptyString(dict["target"])
        let state = nonEmptyString(deployment?["state"]) ?? nonEmptyString(dict["state"])
        let url = nonEmptyString(deployment?["url"])
            ?? nonEmptyString(payload?["url"])
            ?? nonEmptyString(dict["url"])

        var headlineParts: [String] = []
        if let projectName { headlineParts.append(projectName) }
        if let target { headlineParts.append("(\(target))") }
        if let state, !eventType.lowercased().contains(state.lowercased()) {
            headlineParts.append("[\(state)]")
        }
        if let url { headlineParts.append("— \(url)") }

        let generated = headlineParts.isEmpty ? eventType : "\(eventType) · \(headlineParts.joined(separator: " "))"
        let summary = explicitMessage ?? generated

        return ParsedWebhookPayload(
            source: "Vercel",
            eventType: eventType,
            summary: MessageSignalClassifier.compactSnippet(summary, maxLength: 140, fallback: "Vercel 部署事件"),
            explicitMessage: explicitMessage,
            prettyJSON: prettyJSON,
            wasTruncated: wasTruncated
        )
    }

    // MARK: - Helpers

    private static func formatPrettyJSON(_ object: Any) -> (String, Bool) {
        let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: options),
              let str = String(data: data, encoding: .utf8) else {
            return ("{}", false)
        }
        if str.count <= maxFormattedJSONCharacters {
            return (str, false)
        }
        let prefix = String(str.prefix(maxFormattedJSONCharacters))
        return ("\(prefix)\n…（已截断，原始长度 \(str.count) 字符）", true)
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let str = value as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let intVal = value as? Int { return intVal }
        if let num = value as? NSNumber { return num.intValue }
        return nil
    }

    private static func fallbackKeySummary(_ dict: [String: Any]) -> String {
        let keys = dict.keys.sorted().prefix(4)
        guard !keys.isEmpty else { return "空 JSON 对象" }
        return "JSON 字段: \(keys.joined(separator: ", "))"
    }
}
