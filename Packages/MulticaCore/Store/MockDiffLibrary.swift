import Foundation

/// Deterministic unified diffs for Mock mode, so the diff renderer and its hosts can be
/// exercised without a backend. Review gate stats are computed from the same text, which
/// keeps the card badges and the rendered diff in agreement.
public enum MockDiffLibrary {
    public struct Stats: Sendable, Equatable {
        public let filesChanged: Int
        public let additions: Int
        public let deletions: Int
    }

    public static let authIssueId = "ISS-1042"

    /// Diff for `issueId`. Unknown issues get a generated three-file change that quotes `title`.
    public static func unifiedDiff(forIssueId issueId: String, title: String? = nil) -> String {
        if issueId == authIssueId {
            return render(authMiddlewareFiles)
        }
        return render(generatedFiles(issueId: issueId, title: title ?? "Proposed Changes"))
    }

    public static func stats(forIssueId issueId: String, title: String? = nil) -> Stats {
        let files = DiffParser().parse(unifiedDiff(forIssueId: issueId, title: title))
        return Stats(
            filesChanged: files.count,
            additions: files.totalAdditions,
            deletions: files.totalDeletions
        )
    }

    // MARK: - Rendering

    private struct MockFile {
        enum Kind {
            case modified
            case added
        }

        let path: String
        let kind: Kind
        let hunks: [MockHunk]
    }

    /// `body` holds one diff line per line, each starting with its ` `, `+` or `-` marker.
    private struct MockHunk {
        let oldStart: Int
        let heading: String
        let body: String

        var lines: [String] {
            body.split(separator: "\n", omittingEmptySubsequences: false).map { line in
                line.isEmpty ? " " : String(line)
            }
        }
    }

    private static func render(_ files: [MockFile]) -> String {
        var output: [String] = []
        for file in files {
            output.append("diff --git a/\(file.path) b/\(file.path)")
            switch file.kind {
            case .added:
                output.append("new file mode 100644")
                output.append("--- /dev/null")
            case .modified:
                output.append("--- a/\(file.path)")
            }
            output.append("+++ b/\(file.path)")

            // Later hunks shift by the lines added or removed before them.
            var delta = 0
            for hunk in file.hunks {
                let lines = hunk.lines
                let oldCount = lines.filter { !$0.hasPrefix("+") }.count
                let newCount = lines.filter { !$0.hasPrefix("-") }.count
                let oldStart = file.kind == .added ? 0 : hunk.oldStart
                let newStart = file.kind == .added ? 1 : hunk.oldStart + delta
                let heading = hunk.heading.isEmpty ? "" : " \(hunk.heading)"
                output.append("@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@\(heading)")
                output.append(contentsOf: lines)
                delta += newCount - oldCount
            }
        }
        return output.joined(separator: "\n") + "\n"
    }

    private static func addedFile(path: String, source: String) -> MockFile {
        let body = source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { "+\($0)" }
            .joined(separator: "\n")
        return MockFile(path: path, kind: .added, hunks: [MockHunk(oldStart: 0, heading: "", body: body)])
    }

    // MARK: - ISS-1042: auth middleware timeout & retry backoff

    private static let authMiddlewareFiles: [MockFile] = [
        MockFile(
            path: "Sources/Auth/AuthMiddleware.swift",
            kind: .modified,
            hunks: [
                MockHunk(
                    oldStart: 12,
                    heading: "import Vapor",
                    body: #"""
                     struct AuthMiddleware: AsyncMiddleware {
                         let tokenValidator: TokenValidator
                    -    let timeout: TimeInterval = 5
                    +    let timeout: Duration
                    +    let retryPolicy: RetryPolicy

                    -    init(tokenValidator: TokenValidator) {
                    +    init(
                    +        tokenValidator: TokenValidator,
                    +        timeout: Duration = .seconds(5),
                    +        retryPolicy: RetryPolicy = .default
                    +    ) {
                             self.tokenValidator = tokenValidator
                    +        self.timeout = timeout
                    +        self.retryPolicy = retryPolicy
                         }
                    """#
                ),
                MockHunk(
                    oldStart: 31,
                    heading: "struct AuthMiddleware: AsyncMiddleware {",
                    body: #"""
                         func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
                             let token = try request.bearerToken()
                    -        // FIXME: validation can hang forever when the identity provider stalls.
                    -        let claims = try await tokenValidator.validate(token)
                    +        let claims = try await retryPolicy.run { attempt in
                    +            try await withTimeout(timeout) {
                    +                try await tokenValidator.validate(token, attempt: attempt)
                    +            }
                    +        }
                             request.auth.login(claims)
                             return try await next.respond(to: request)
                         }
                    """#
                ),
            ]
        ),
        addedFile(
            path: "Sources/Auth/RetryPolicy.swift",
            source: #"""
            import Foundation

            /// Bounded exponential backoff with jitter.
            struct RetryPolicy: Sendable {
                var maxAttempts = 3
                var baseDelay: Duration = .milliseconds(200)
                var maxDelay: Duration = .seconds(2)

                static let `default` = RetryPolicy()

                func delay(forAttempt attempt: Int) -> Duration {
                    let ceiling = min(maxDelay, baseDelay * (1 << min(attempt, 16)))
                    return ceiling * Double.random(in: 0.5...1)
                }

                func run<T: Sendable>(
                    _ operation: @Sendable (_ attempt: Int) async throws -> T
                ) async throws -> T {
                    var lastError: (any Error)?
                    for attempt in 0..<maxAttempts {
                        do {
                            return try await operation(attempt)
                        } catch let error as AuthError where !error.isRetryable {
                            throw error
                        } catch {
                            lastError = error
                            try await Task.sleep(for: delay(forAttempt: attempt))
                        }
                    }
                    throw lastError ?? AuthError.timeout
                }
            }
            """#
        ),
        MockFile(
            path: "Tests/AuthTests/AuthMiddlewareTests.swift",
            kind: .modified,
            hunks: [
                MockHunk(
                    oldStart: 8,
                    heading: "@testable import Auth",
                    body: #"""
                     final class AuthMiddlewareTests: XCTestCase {
                         func testValidTokenPassesThrough() async throws {
                    -        let middleware = AuthMiddleware(tokenValidator: StubValidator())
                    +        let middleware = AuthMiddleware(tokenValidator: StubValidator(), timeout: .seconds(1))
                             let response = try await middleware.respond(to: .authorized, chainingTo: OKResponder())
                             XCTAssertEqual(response.status, .ok)
                         }
                    +
                    +    func testStalledValidatorTimesOut() async {
                    +        let middleware = AuthMiddleware(
                    +            tokenValidator: StubValidator(delay: .seconds(5)),
                    +            timeout: .milliseconds(50),
                    +            retryPolicy: RetryPolicy(maxAttempts: 1)
                    +        )
                    +        await assertThrows(AuthError.timeout) {
                    +            try await middleware.respond(to: .authorized, chainingTo: OKResponder())
                    +        }
                    +    }
                    +
                    +    func testTransientFailureIsRetriedWithBackoff() async throws {
                    +        let validator = StubValidator(failuresBeforeSuccess: 2)
                    +        let middleware = AuthMiddleware(tokenValidator: validator)
                    +        _ = try await middleware.respond(to: .authorized, chainingTo: OKResponder())
                    +        XCTAssertEqual(validator.attempts, 3)
                    +    }
                     }
                    """#
                ),
            ]
        ),
    ]

    // MARK: - Generated change for simulated issues

    private static func generatedFiles(issueId: String, title: String) -> [MockFile] {
        let digits = issueId.filter(\.isNumber)
        let typeName = "Issue\(digits.isEmpty ? "0000" : digits)Change"
        let summary = title
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)

        return [
            addedFile(
                path: "Sources/Tasks/\(typeName).swift",
                source: """
                import Foundation

                /// \(issueId): \(summary)
                struct \(typeName): RegisteredTask {
                    let configuration: TaskConfiguration

                    func apply(to context: inout TaskContext) throws {
                        guard configuration.isEnabled else { return }
                        context.record(.started("\(issueId)"))
                        try context.validate()
                        context.record(.finished("\(issueId)"))
                    }
                }
                """
            ),
            MockFile(
                path: "Sources/Tasks/TaskRegistry.swift",
                kind: .modified,
                hunks: [
                    MockHunk(
                        oldStart: 4,
                        heading: "import Foundation",
                        body: """
                         enum TaskRegistry {
                             static let all: [any RegisteredTask] = [
                                 HealthCheckTask(configuration: .default),
                        -        // TODO(\(issueId)): register the new task once it lands.
                        +        \(typeName)(configuration: .default),
                             ]
                         }
                        """
                    ),
                ]
            ),
            addedFile(
                path: "Tests/TaskTests/\(typeName)Tests.swift",
                source: """
                import XCTest
                @testable import Tasks

                final class \(typeName)Tests: XCTestCase {
                    func testRecordsStartAndFinish() throws {
                        var context = TaskContext()
                        try \(typeName)(configuration: .default).apply(to: &context)
                        XCTAssertEqual(context.events.count, 2)
                    }

                    func testDisabledConfigurationIsSkipped() throws {
                        var context = TaskContext()
                        try \(typeName)(configuration: .disabled).apply(to: &context)
                        XCTAssertTrue(context.events.isEmpty)
                    }
                }
                """
            ),
        ]
    }
}
