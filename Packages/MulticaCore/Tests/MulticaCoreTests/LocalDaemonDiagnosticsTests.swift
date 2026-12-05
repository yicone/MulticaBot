import Foundation
import XCTest
@testable import MulticaCore

final class LocalDaemonDiagnosticsTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("multicabot-daemon-diag-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testProbeReportsMissingCLIAndMissingConfigDirectory() {
        let missingHome = tempRoot.appendingPathComponent("missing-home")
        let missingCLI = tempRoot.appendingPathComponent("missing-multica").path
        let paths = LocalDaemonEnvironmentPaths.resolve(
            environment: [
                LocalDaemonEnvironmentPaths.homeOverrideKey: missingHome.path,
                LocalDaemonEnvironmentPaths.cliOverrideKey: missingCLI,
            ],
            userHome: tempRoot
        )

        let diagnostics = LocalDaemonDiagnostics.probe(paths: paths)
        XCTAssertFalse(diagnostics.configDirectoryExists)
        XCTAssertFalse(diagnostics.isCLIInstalled)
        XCTAssertNil(diagnostics.cliPath)
        XCTAssertEqual(diagnostics.setupIssue, .missingCLIAndConfig)

        let guidance = diagnostics.guidance
        XCTAssertNotNil(guidance)
        XCTAssertEqual(guidance?.issue, .missingCLIAndConfig)
        XCTAssertFalse(guidance?.footerSummary.isEmpty ?? true)
        XCTAssertFalse(guidance?.steps.isEmpty ?? true)
        XCTAssertTrue(guidance?.explanation.contains(missingHome.path) ?? false)
    }

    func testProbeReportsMissingCLIWhenConfigDirectoryExists() throws {
        let existingHome = tempRoot.appendingPathComponent(".multica")
        try FileManager.default.createDirectory(at: existingHome, withIntermediateDirectories: true)
        let missingCLI = tempRoot.appendingPathComponent("missing-multica").path

        let paths = LocalDaemonEnvironmentPaths.resolve(
            environment: [
                LocalDaemonEnvironmentPaths.homeOverrideKey: existingHome.path,
                LocalDaemonEnvironmentPaths.cliOverrideKey: missingCLI,
            ],
            userHome: tempRoot
        )

        let diagnostics = LocalDaemonDiagnostics.probe(paths: paths)
        XCTAssertTrue(diagnostics.configDirectoryExists)
        XCTAssertFalse(diagnostics.isCLIInstalled)
        XCTAssertEqual(diagnostics.setupIssue, .missingCLI)
        XCTAssertEqual(diagnostics.guidance?.issue, .missingCLI)
        XCTAssertTrue(diagnostics.guidance?.title.contains("multica") ?? false)
    }

    func testProbeReportsMissingConfigDirectoryWhenCLIExists() throws {
        let missingHome = tempRoot.appendingPathComponent("no-multica-dir")
        let cliURL = try makeStubCLI(named: "multica", executable: true)

        let paths = LocalDaemonEnvironmentPaths.resolve(
            environment: [
                LocalDaemonEnvironmentPaths.homeOverrideKey: missingHome.path,
                LocalDaemonEnvironmentPaths.cliOverrideKey: cliURL.path,
            ],
            userHome: tempRoot
        )

        let diagnostics = LocalDaemonDiagnostics.probe(paths: paths)
        XCTAssertFalse(diagnostics.configDirectoryExists)
        XCTAssertTrue(diagnostics.isCLIInstalled)
        XCTAssertEqual(diagnostics.cliPath, cliURL.path)
        XCTAssertEqual(diagnostics.setupIssue, .missingConfigDirectory)
        XCTAssertEqual(diagnostics.guidance?.issue, .missingConfigDirectory)
        XCTAssertTrue(diagnostics.guidance?.suggestedCommand.contains("multica login") ?? false)
    }

    func testProbeReportsReadyWhenBothCLIAndConfigDirectoryExist() throws {
        let existingHome = tempRoot.appendingPathComponent(".multica")
        try FileManager.default.createDirectory(at: existingHome, withIntermediateDirectories: true)
        let cliURL = try makeStubCLI(named: "multica", executable: true)

        let paths = LocalDaemonEnvironmentPaths.resolve(
            environment: [
                LocalDaemonEnvironmentPaths.homeOverrideKey: existingHome.path,
                LocalDaemonEnvironmentPaths.cliOverrideKey: cliURL.path,
            ],
            userHome: tempRoot
        )

        let diagnostics = LocalDaemonDiagnostics.probe(paths: paths)
        XCTAssertTrue(diagnostics.configDirectoryExists)
        XCTAssertTrue(diagnostics.isCLIInstalled)
        XCTAssertEqual(diagnostics.cliPath, cliURL.path)
        XCTAssertNil(diagnostics.setupIssue)
        XCTAssertNil(diagnostics.guidance)
    }

    func testNonExecutableCLIAndRegularFileHomeAreTreatedAsMissing() throws {
        let fileHome = tempRoot.appendingPathComponent("not-a-directory")
        try Data("plain-file".utf8).write(to: fileHome)
        let nonExecCLI = try makeStubCLI(named: "multica-noexec", executable: false)

        let paths = LocalDaemonEnvironmentPaths(
            homeDirectory: fileHome,
            cliCandidates: [nonExecCLI.path]
        )

        let diagnostics = LocalDaemonDiagnostics.probe(paths: paths)
        XCTAssertFalse(diagnostics.configDirectoryExists)
        XCTAssertFalse(diagnostics.isCLIInstalled)
        XCTAssertEqual(diagnostics.setupIssue, .missingCLIAndConfig)
    }

    func testEnvironmentResolutionDefaultsAndExecutionGuard() {
        let fakeUserHome = tempRoot.appendingPathComponent("fake-user")
        let resolved = LocalDaemonEnvironmentPaths.resolve(
            environment: ["PATH": "/custom/bin:/usr/bin"],
            userHome: fakeUserHome
        )
        XCTAssertEqual(resolved.homeDirectory.path, fakeUserHome.appendingPathComponent(".multica").path)
        XCTAssertFalse(resolved.usesHomeOverride)
        XCTAssertFalse(resolved.usesCLIOverride)
        XCTAssertTrue(resolved.cliCandidates.contains(fakeUserHome.appendingPathComponent(".local/bin/multica").path))
        XCTAssertTrue(resolved.cliCandidates.contains("/opt/homebrew/bin/multica"))
        XCTAssertTrue(resolved.cliCandidates.contains("/custom/bin/multica"))

        // forcesExecution requires BOTH control=execute AND a CLI override so real CLI is never invoked in Mock mode.
        XCTAssertFalse(LocalDaemonEnvironmentPaths.forcesExecution(environment: [
            LocalDaemonEnvironmentPaths.controlOverrideKey: "execute",
        ]))
        XCTAssertTrue(LocalDaemonEnvironmentPaths.forcesExecution(environment: [
            LocalDaemonEnvironmentPaths.controlOverrideKey: "execute",
            LocalDaemonEnvironmentPaths.cliOverrideKey: "/tmp/stub-multica",
        ]))

        let diagnostics = LocalDaemonDiagnostics(
            configDirectoryPath: fakeUserHome.appendingPathComponent(".multica").path,
            configDirectoryExists: false,
            cliPath: nil
        )
        XCTAssertEqual(diagnostics.displayConfigDirectoryPath(userHome: fakeUserHome), "~/.multica")
    }

    private func makeStubCLI(named name: String, executable: Bool) throws -> URL {
        let url = tempRoot.appendingPathComponent(name)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: executable ? 0o755 : 0o644],
            ofItemAtPath: url.path
        )
        return url
    }
}
