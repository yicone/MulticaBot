#if os(macOS)
import Foundation
import MulticaCore

public enum LocalDaemonStatus: String, Sendable, Equatable {
    case running
    case stopped
    /// Neither a `multica` CLI nor any daemon state was found on this Mac.
    case notInstalled
    /// Not probed yet.
    case unknown
}

/// One `multica` daemon profile found on this Mac. Each profile keeps its own state
/// directory, pid/port files and daemon process.
public struct LocalDaemonInstance: Identifiable, Sendable, Equatable {
    /// What the daemon reports on its local `/health` endpoint.
    public struct Health: Sendable, Equatable, Decodable {
        public var status: String?
        public var pid: Int32?
        public var profile: String?
        public var deviceName: String?
        public var serverUrl: String?
        public var cliVersion: String?
        public var uptime: String?
        public var activeTaskCount: Int?
        public var runningTaskCount: Int?
        public var agents: [String]?
    }

    /// Empty for the default profile.
    public var profile: String
    public var stateDirectory: String
    public var pid: Int32?
    public var port: Int?
    /// The pid from the state files belongs to a live `multica` process.
    public var isProcessAlive: Bool
    /// Path of the running daemon's executable, when it could be read.
    public var executablePath: String?
    public var health: Health?
    public var lastActivity: Date?

    public var id: String { profile }

    public var isRunning: Bool {
        isProcessAlive || health?.status == "running"
    }

    public var displayName: String {
        profile.isEmpty ? "default" : profile
    }
}

public struct LocalDaemonSnapshot: Sendable, Equatable {
    /// Running profiles first, then the most recently active.
    public var instances: [LocalDaemonInstance]
    /// A `multica` CLI found on this Mac, used for control when no daemon is running.
    public var cliPath: String?
    /// Diagnostics for CLI availability and `~/.multica` config directory state.
    public var diagnostics: LocalDaemonDiagnostics
    public var checkedAt: Date

    public init(
        instances: [LocalDaemonInstance],
        cliPath: String?,
        diagnostics: LocalDaemonDiagnostics? = nil,
        checkedAt: Date
    ) {
        self.instances = instances
        self.cliPath = cliPath
        self.diagnostics = diagnostics ?? LocalDaemonDiagnostics(
            configDirectoryPath: LocalDaemonEnvironment.system().homeDirectory.path,
            configDirectoryExists: !instances.isEmpty,
            cliPath: cliPath
        )
        self.checkedAt = checkedAt
    }

    public var status: LocalDaemonStatus {
        if instances.contains(where: \.isRunning) {
            return .running
        }
        return cliPath == nil && instances.isEmpty ? .notInstalled : .stopped
    }

    /// The profile that status and control refer to.
    public var primary: LocalDaemonInstance? {
        instances.first
    }

    public var setupIssue: LocalDaemonSetupIssue? {
        diagnostics.setupIssue
    }

    public var guidance: LocalDaemonGuidance? {
        diagnostics.guidance
    }
}

public enum LocalDaemonAction: String, Sendable, CaseIterable {
    case start
    case restart
    case stop
}

/// A `multica daemon <action> [--profile <name>]` invocation.
public struct LocalDaemonCommand: Sendable, Equatable {
    public var action: LocalDaemonAction
    public var profile: String
    public var executablePath: String

    public init(action: LocalDaemonAction, profile: String, executablePath: String) {
        self.action = action
        self.profile = profile
        self.executablePath = executablePath
    }

    public var arguments: [String] {
        ["daemon", action.rawValue] + (profile.isEmpty ? [] : ["--profile", profile])
    }

    /// The command as it would be typed, for dry-run reports and error messages.
    public var displayString: String {
        (["multica"] + arguments).joined(separator: " ")
    }
}

public struct LocalDaemonCommandResult: Sendable, Equatable {
    public var exitCode: Int32
    /// Combined stdout and stderr, trimmed.
    public var output: String
    public var timedOut: Bool

    public var succeeded: Bool {
        exitCode == 0 && !timedOut
    }
}

/// Where daemon state and the CLI are looked up. The environment overrides exist so the
/// probe and control path can be pointed at a stub instead of the real daemon.
public struct LocalDaemonEnvironment: Sendable, Equatable {
    public static let homeOverrideKey = LocalDaemonEnvironmentPaths.homeOverrideKey
    public static let cliOverrideKey = LocalDaemonEnvironmentPaths.cliOverrideKey
    public static let controlOverrideKey = LocalDaemonEnvironmentPaths.controlOverrideKey

    /// `~/.multica`: the default profile's state, with other profiles under `profiles/`.
    public var homeDirectory: URL
    public var cliCandidates: [String]

    public init(homeDirectory: URL, cliCandidates: [String]) {
        self.homeDirectory = homeDirectory
        self.cliCandidates = cliCandidates
    }

    public var paths: LocalDaemonEnvironmentPaths {
        LocalDaemonEnvironmentPaths(homeDirectory: homeDirectory, cliCandidates: cliCandidates)
    }

    public static func system(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> LocalDaemonEnvironment {
        let resolved = LocalDaemonEnvironmentPaths.resolve(environment: environment, userHome: userHome)
        return LocalDaemonEnvironment(
            homeDirectory: resolved.homeDirectory,
            cliCandidates: resolved.cliCandidates
        )
    }

    /// Whether the environment asks Mock mode to run commands for real. Only honoured
    /// together with a CLI override, so it can exercise a stub but never the installed CLI.
    public static func forcesExecution(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        LocalDaemonEnvironmentPaths.forcesExecution(environment: environment)
    }
}
#endif
