#if os(macOS)
import Foundation

public protocol LocalDaemonControlling: Sendable {
    /// Whether `run` changes real daemon state. The UI labels dry-run control as such.
    var isDryRun: Bool { get }
    func run(_ command: LocalDaemonCommand) async throws -> LocalDaemonCommandResult
}

public enum LocalDaemonControlError: LocalizedError, Equatable {
    case cliNotFound
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .cliNotFound:
            return "未找到 multica 命令行工具"
        case .launchFailed(let reason):
            return "无法执行 multica: \(reason)"
        }
    }
}

/// Runs the real `multica daemon …` command. Needs an unsandboxed app: the App Sandbox
/// blocks both launching the CLI and its access to `~/.multica`.
public struct MulticaCLIDaemonController: LocalDaemonControlling {
    public let timeout: TimeInterval

    public init(timeout: TimeInterval = 20) {
        self.timeout = timeout
    }

    public var isDryRun: Bool { false }

    public func run(_ command: LocalDaemonCommand) async throws -> LocalDaemonCommandResult {
        guard FileManager.default.isExecutableFile(atPath: command.executablePath) else {
            throw LocalDaemonControlError.cliNotFound
        }

        let timeout = timeout
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try Self.runBlocking(command, timeout: timeout)
                })
            }
        }
    }

    private static func runBlocking(_ command: LocalDaemonCommand, timeout: TimeInterval) throws -> LocalDaemonCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executablePath)
        process.arguments = command.arguments
        process.standardInput = FileHandle.nullDevice

        // A file rather than a pipe: `daemon start` leaves a background child holding the
        // output descriptors, which would keep a pipe read from ever reaching end of file.
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("multicabot-daemon-\(UUID().uuidString).log")
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil),
              let outputHandle = try? FileHandle(forWritingTo: outputURL) else {
            throw LocalDaemonControlError.launchFailed("无法创建临时输出文件")
        }
        defer {
            try? outputHandle.close()
            try? FileManager.default.removeItem(at: outputURL)
        }
        process.standardOutput = outputHandle
        process.standardError = outputHandle

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }

        do {
            try process.run()
        } catch {
            throw LocalDaemonControlError.launchFailed(error.localizedDescription)
        }

        var timedOut = false
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            _ = finished.wait(timeout: .now() + 2)
        }

        let data = (try? Data(contentsOf: outputURL)) ?? Data()
        let output = String(decoding: data.suffix(4096), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return LocalDaemonCommandResult(
            exitCode: process.isRunning ? -1 : process.terminationStatus,
            output: output,
            timedOut: timedOut
        )
    }
}

/// Reports the command it would have run without touching any daemon. Used in Mock mode.
public struct DryRunDaemonController: LocalDaemonControlling {
    public init() {}

    public var isDryRun: Bool { true }

    public func run(_ command: LocalDaemonCommand) async throws -> LocalDaemonCommandResult {
        try? await Task.sleep(for: .milliseconds(400))
        return LocalDaemonCommandResult(
            exitCode: 0,
            output: "演练模式，未执行: \(command.displayString)",
            timedOut: false
        )
    }
}
#endif
