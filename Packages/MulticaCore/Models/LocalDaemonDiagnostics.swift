import Foundation

/// Actionable setup issue detected for the local `multica` CLI and `~/.multica` config directory.
public enum LocalDaemonSetupIssue: String, Sendable, Equatable, CaseIterable {
    /// Neither an executable `multica` CLI nor the `~/.multica` directory exists.
    case missingCLIAndConfig
    /// The config directory exists, but no executable `multica` CLI was found.
    case missingCLI
    /// An executable `multica` CLI was found, but the `~/.multica` directory does not exist yet.
    case missingConfigDirectory
}

/// User-facing, actionable guidance for resolving a local daemon setup issue.
public struct LocalDaemonGuidance: Sendable, Equatable {
    public let issue: LocalDaemonSetupIssue
    /// Compact one-line summary suitable for the macOS sidebar footer.
    public let footerSummary: String
    /// Title shown in Settings and popover callouts.
    public let title: String
    /// Friendly explanation of what is missing and why it matters.
    public let explanation: String
    /// Ordered, concrete steps the user can follow.
    public let steps: [String]
    /// Recommended terminal command to copy/run, when applicable.
    public let suggestedCommand: String

    public init(
        issue: LocalDaemonSetupIssue,
        footerSummary: String,
        title: String,
        explanation: String,
        steps: [String],
        suggestedCommand: String
    ) {
        self.issue = issue
        self.footerSummary = footerSummary
        self.title = title
        self.explanation = explanation
        self.steps = steps
        self.suggestedCommand = suggestedCommand
    }

    public static func forIssue(
        _ issue: LocalDaemonSetupIssue,
        configDirectoryPath: String
    ) -> LocalDaemonGuidance {
        switch issue {
        case .missingCLIAndConfig:
            return LocalDaemonGuidance(
                issue: issue,
                footerSummary: "缺少 multica CLI 与配置目录",
                title: "尚未配置本机 Multica 环境",
                explanation: "未检测到可执行的 multica CLI，且配置目录 \(configDirectoryPath) 尚未创建。Live 模式与本机 Daemon 控制需要先完成安装和初始化。",
                steps: [
                    "安装 Multica 桌面端或 multica CLI（常见路径：~/.local/bin/multica、/opt/homebrew/bin/multica、/usr/local/bin/multica 或 /Applications/Multica.app 内置 CLI）。",
                    "在终端运行 multica login（或登录 Multica 桌面端）以创建 \(configDirectoryPath)。",
                    "运行 multica daemon start 启动本机 Daemon，然后点击「刷新状态」。",
                ],
                suggestedCommand: "multica login && multica daemon start"
            )
        case .missingCLI:
            return LocalDaemonGuidance(
                issue: issue,
                footerSummary: "未找到 multica CLI",
                title: "未找到 multica 命令行工具",
                explanation: "已检测到配置目录 \(configDirectoryPath)，但在 PATH 及常见安装目录中未找到可执行的 multica CLI，暂时无法启动或重启本机 Daemon。",
                steps: [
                    "确认 multica CLI 已安装并具有可执行权限，且位于 ~/.local/bin/multica、/opt/homebrew/bin/multica、/usr/local/bin/multica 或系统 PATH 中。",
                    "如安装在自定义位置，可通过环境变量 MULTICABOT_MULTICA_CLI 指定路径（或将其软链到 /usr/local/bin/multica）。",
                    "完成后点击「刷新状态」。",
                ],
                suggestedCommand: "which multica || ls -la ~/.local/bin/multica /opt/homebrew/bin/multica"
            )
        case .missingConfigDirectory:
            return LocalDaemonGuidance(
                issue: issue,
                footerSummary: "缺少配置目录 ~/.multica",
                title: "配置目录尚未初始化",
                explanation: "已检测到 multica CLI，但配置目录 \(configDirectoryPath) 尚不存在。初始化配置目录后才能读取本机 Daemon 状态并使用 Live 模式。",
                steps: [
                    "在终端运行 multica login（或打开 Multica 桌面端完成登录）以生成配置目录 \(configDirectoryPath)。",
                    "随后运行 multica daemon start 启动本机 Daemon。",
                    "完成后点击「刷新状态」。",
                ],
                suggestedCommand: "multica login && multica daemon start"
            )
        }
    }
}

/// Resolved filesystem paths used to probe local `multica` installation and config state.
/// Supports `MULTICABOT_DAEMON_HOME` and `MULTICABOT_MULTICA_CLI` overrides for safe testing.
public struct LocalDaemonEnvironmentPaths: Sendable, Equatable {
    public static let homeOverrideKey = "MULTICABOT_DAEMON_HOME"
    public static let cliOverrideKey = "MULTICABOT_MULTICA_CLI"
    public static let controlOverrideKey = "MULTICABOT_DAEMON_CONTROL"

    /// `~/.multica` (or `MULTICABOT_DAEMON_HOME` when overridden).
    public let homeDirectory: URL
    /// Ordered list of candidate paths checked for an executable `multica` CLI.
    public let cliCandidates: [String]
    public let usesHomeOverride: Bool
    public let usesCLIOverride: Bool

    public init(
        homeDirectory: URL,
        cliCandidates: [String],
        usesHomeOverride: Bool = false,
        usesCLIOverride: Bool = false
    ) {
        self.homeDirectory = homeDirectory
        self.cliCandidates = cliCandidates
        self.usesHomeOverride = usesHomeOverride
        self.usesCLIOverride = usesCLIOverride
    }

    public static func defaultUserHomeDirectory() -> URL {
        #if os(macOS)
        return FileManager.default.homeDirectoryForCurrentUser
        #else
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        #endif
    }

    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: URL = LocalDaemonEnvironmentPaths.defaultUserHomeDirectory()
    ) -> LocalDaemonEnvironmentPaths {
        let homeOverride = environment[homeOverrideKey].flatMap { $0.isEmpty ? nil : $0 }
        let home = homeOverride.map { URL(fileURLWithPath: $0) }
            ?? userHome.appendingPathComponent(".multica")

        if let cliOverride = environment[cliOverrideKey], !cliOverride.isEmpty {
            return LocalDaemonEnvironmentPaths(
                homeDirectory: home,
                cliCandidates: [cliOverride],
                usesHomeOverride: homeOverride != nil,
                usesCLIOverride: true
            )
        }

        var candidates = [
            userHome.appendingPathComponent(".local/bin/multica").path,
            "/opt/homebrew/bin/multica",
            "/usr/local/bin/multica",
            "/Applications/Multica.app/Contents/Resources/app.asar.unpacked/resources/bin/multica",
        ]
        for directory in (environment["PATH"] ?? "").split(separator: ":") {
            let trimmed = directory.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let candidate = "\(trimmed)/multica"
            if !candidates.contains(candidate) {
                candidates.append(candidate)
            }
        }
        return LocalDaemonEnvironmentPaths(
            homeDirectory: home,
            cliCandidates: candidates,
            usesHomeOverride: homeOverride != nil,
            usesCLIOverride: false
        )
    }

    /// Whether the environment asks Mock mode to run commands for real. Only honoured
    /// together with a CLI override, so it can exercise a stub but never the installed CLI.
    public static func forcesExecution(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[controlOverrideKey] == "execute" && environment[cliOverrideKey]?.isEmpty == false
    }
}

/// Read-only diagnostics for the local `multica` CLI and config directory (`~/.multica`).
public struct LocalDaemonDiagnostics: Sendable, Equatable {
    public let configDirectoryPath: String
    public let configDirectoryExists: Bool
    public let cliPath: String?
    public let searchedCLICandidates: [String]

    public init(
        configDirectoryPath: String,
        configDirectoryExists: Bool,
        cliPath: String?,
        searchedCLICandidates: [String] = []
    ) {
        self.configDirectoryPath = configDirectoryPath
        self.configDirectoryExists = configDirectoryExists
        self.cliPath = cliPath
        self.searchedCLICandidates = searchedCLICandidates
    }

    /// Inspects the filesystem (read-only) to determine whether the CLI and config directory exist.
    public static func probe(
        paths: LocalDaemonEnvironmentPaths = .resolve(),
        fileManager: FileManager = .default
    ) -> LocalDaemonDiagnostics {
        var isDirectory: ObjCBool = false
        let exists = fileManager.fileExists(atPath: paths.homeDirectory.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
        let detectedCLI = paths.cliCandidates.first { fileManager.isExecutableFile(atPath: $0) }
        return LocalDaemonDiagnostics(
            configDirectoryPath: paths.homeDirectory.path,
            configDirectoryExists: exists,
            cliPath: detectedCLI,
            searchedCLICandidates: paths.cliCandidates
        )
    }

    public var isCLIInstalled: Bool {
        cliPath != nil
    }

    public var setupIssue: LocalDaemonSetupIssue? {
        switch (isCLIInstalled, configDirectoryExists) {
        case (false, false):
            return .missingCLIAndConfig
        case (false, true):
            return .missingCLI
        case (true, false):
            return .missingConfigDirectory
        case (true, true):
            return nil
        }
    }

    public var guidance: LocalDaemonGuidance? {
        setupIssue.map { LocalDaemonGuidance.forIssue($0, configDirectoryPath: configDirectoryPath) }
    }

    /// Abbreviated path replacing the current user's home prefix with `~` for compact UI display.
    public func displayConfigDirectoryPath(
        userHome: URL = LocalDaemonEnvironmentPaths.defaultUserHomeDirectory()
    ) -> String {
        let homePrefix = userHome.path
        if configDirectoryPath == homePrefix {
            return "~"
        }
        if configDirectoryPath.hasPrefix(homePrefix + "/") {
            return "~" + String(configDirectoryPath.dropFirst(homePrefix.count))
        }
        return configDirectoryPath
    }
}
