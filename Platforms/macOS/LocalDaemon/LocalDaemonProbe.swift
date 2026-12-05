#if os(macOS)
import Darwin
import Foundation
import MulticaCore

public protocol LocalDaemonProbing: Sendable {
    /// Reads the current daemon state. Never changes anything on the machine.
    func probe() async -> LocalDaemonSnapshot
}

/// Read-only detection of local `multica` daemons (SPEC.md §5.2), by process state and
/// local port: each profile's `daemon.pid` / `daemon.port` files name a pid and a loopback
/// port; the pid is checked against the process table and the port's `/health` endpoint
/// is queried for details.
public struct SystemLocalDaemonProbe: LocalDaemonProbing {
    public let environment: LocalDaemonEnvironment
    public let healthTimeout: TimeInterval

    public init(environment: LocalDaemonEnvironment = .system(), healthTimeout: TimeInterval = 1.5) {
        self.environment = environment
        self.healthTimeout = healthTimeout
    }

    public func probe() async -> LocalDaemonSnapshot {
        let diagnostics = LocalDaemonDiagnostics.probe(paths: environment.paths)
        var instances: [LocalDaemonInstance] = []
        if diagnostics.configDirectoryExists {
            for (profile, directory) in stateDirectories() {
                instances.append(await instance(profile: profile, directory: directory))
            }
        }

        instances.sort { lhs, rhs in
            if lhs.isRunning != rhs.isRunning {
                return lhs.isRunning
            }
            return (lhs.lastActivity ?? .distantPast) > (rhs.lastActivity ?? .distantPast)
        }

        return LocalDaemonSnapshot(
            instances: instances,
            cliPath: diagnostics.cliPath,
            diagnostics: diagnostics,
            checkedAt: Date()
        )
    }

    // MARK: - State files

    /// The default profile lives at the home directory root, named profiles under `profiles/`.
    private func stateDirectories() -> [(profile: String, directory: URL)] {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: environment.homeDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return []
        }

        // The root always exists once any profile does, so it only counts as the default
        // profile when it holds profile files of its own. Only existence is checked:
        // `config.json` carries credentials and is never read.
        var result: [(String, URL)] = []
        let hasDefaultProfile = ["config.json", "daemon.pid", "daemon.port", "daemon.log"].contains { name in
            fileManager.fileExists(atPath: environment.homeDirectory.appendingPathComponent(name).path)
        }
        if hasDefaultProfile {
            result.append(("", environment.homeDirectory))
        }

        let profilesRoot = environment.homeDirectory.appendingPathComponent("profiles")
        let names = (try? fileManager.contentsOfDirectory(atPath: profilesRoot.path)) ?? []
        for name in names.sorted() where !name.hasPrefix(".") {
            let directory = profilesRoot.appendingPathComponent(name)
            if fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue {
                result.append((name, directory))
            }
        }
        return result
    }

    private func instance(profile: String, directory: URL) async -> LocalDaemonInstance {
        let record = Self.readStateFiles(in: directory)
        var instance = LocalDaemonInstance(
            profile: profile,
            stateDirectory: directory.path,
            pid: record.pid,
            port: record.port,
            isProcessAlive: false,
            lastActivity: Self.lastActivity(in: directory)
        )

        if let pid = record.pid, let path = Self.executablePath(ofLiveProcess: pid) {
            // A recycled pid would point at some unrelated program.
            if URL(fileURLWithPath: path).lastPathComponent.lowercased().contains("multica") {
                instance.isProcessAlive = true
                instance.executablePath = path
            }
        }

        // Only ask a port whose owning process is alive, or one with no recorded pid.
        if let port = record.port, instance.isProcessAlive || record.pid == nil {
            instance.health = await fetchHealth(port: port)
        }
        return instance
    }

    /// `daemon.pid` holds a bare pid; `daemon.port` holds `{"port":19681,"pid":40259}`.
    static func readStateFiles(in directory: URL) -> (pid: Int32?, port: Int?) {
        struct PortFile: Decodable {
            let port: Int?
            let pid: Int32?
        }

        var pid: Int32?
        var port: Int?

        if let data = try? Data(contentsOf: directory.appendingPathComponent("daemon.port")) {
            if let file = try? JSONDecoder().decode(PortFile.self, from: data) {
                port = file.port
                pid = file.pid
            } else if let text = String(data: data, encoding: .utf8) {
                port = Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        if let text = try? String(contentsOf: directory.appendingPathComponent("daemon.pid"), encoding: .utf8),
           let value = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            pid = value
        }
        if let port, !(1...65535).contains(port) {
            return (pid, nil)
        }
        return (pid, port)
    }

    private static func lastActivity(in directory: URL) -> Date? {
        ["daemon.log", "daemon.pid", "daemon.port"]
            .compactMap { name -> Date? in
                let attributes = try? FileManager.default.attributesOfItem(
                    atPath: directory.appendingPathComponent(name).path
                )
                return attributes?[.modificationDate] as? Date
            }
            .max()
    }

    // MARK: - Process state

    /// Executable path of `pid` when it is a live process this user can see.
    static func executablePath(ofLiveProcess pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        guard kill(pid, 0) == 0 || errno == EPERM else { return nil }

        var buffer = [UInt8](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }

    // MARK: - Local port

    private func fetchHealth(port: Int) async -> LocalDaemonInstance.Health? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/health") else { return nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = healthTimeout
        configuration.timeoutIntervalForResource = healthTimeout
        configuration.waitsForConnectivity = false
        // Loopback only: never send this through a system proxy.
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        guard let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(LocalDaemonInstance.Health.self, from: data)
    }
}
#endif
