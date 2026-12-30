import Foundation
import XCTest
@testable import MulticaCore

actor MockSSETransport: SSEByteTransporting {
    struct ScriptedAttempt: Sendable {
        let chunks: [SSEStreamChunk]
        let trailingError: Error?
        let holdOpenUntilCancelled: Bool

        init(
            chunks: [SSEStreamChunk],
            trailingError: Error? = nil,
            holdOpenUntilCancelled: Bool = false
        ) {
            self.chunks = chunks
            self.trailingError = trailingError
            self.holdOpenUntilCancelled = holdOpenUntilCancelled
        }
    }

    private var scripts: [ScriptedAttempt]
    private(set) var recordedRequests: [URLRequest] = []

    init(scripts: [ScriptedAttempt]) {
        self.scripts = scripts
    }

    private func nextScript(for request: URLRequest) -> ScriptedAttempt {
        recordedRequests.append(request)
        if !scripts.isEmpty {
            return scripts.removeFirst()
        }
        return ScriptedAttempt(chunks: [], trailingError: nil)
    }

    nonisolated func openStream(for request: URLRequest) -> AsyncThrowingStream<SSEStreamChunk, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let script = await self.nextScript(for: request)
                for chunk in script.chunks {
                    if Task.isCancelled {
                        continuation.finish()
                        return
                    }
                    continuation.yield(chunk)
                }

                if script.holdOpenUntilCancelled {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                    continuation.finish()
                    return
                }

                if let trailingError = script.trailingError {
                    continuation.finish(throwing: trailingError)
                } else {
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}

actor SleepRecorder {
    private(set) var recordedNanoseconds: [UInt64] = []

    func record(_ nanos: UInt64) {
        recordedNanoseconds.append(nanos)
    }
}

final class SSEEventStreamTests: XCTestCase {
    func testSSEFrameParserHandlesMultilineDataCommentsRetryIdAndSplitUTF8() {
        var parser = SSEFrameParser()

        // Leading UTF-8 BOM + comment + retry + id + multi-line data + CRLF split across chunks
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        let part1 = ": keep-alive comment\r\nretry: 2500\r\nid: evt-1\r\nevent: agent.text.delta\r\ndata: line one\r"
        let part2 = "\ndata:  leading space preserved\r\n\r\n"

        var frames = parser.feed(bom + Array(part1.utf8))
        XCTAssertTrue(frames.isEmpty)

        frames = parser.feed(part2)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].id, "evt-1")
        XCTAssertEqual(frames[0].event, "agent.text.delta")
        XCTAssertEqual(frames[0].data, "line one\n leading space preserved")
        XCTAssertEqual(frames[0].retryMilliseconds, 2500)
        XCTAssertEqual(parser.lastEventId, "evt-1")
        XCTAssertEqual(parser.retryMilliseconds, 2500)

        // Multi-byte UTF-8 character ("中" = E4 B8 AD) split across chunks, plus ignored NUL id.
        let utf8Line = Array("id: bad\0id\ndata: 你好世界\n\n".utf8)
        let splitPoint = utf8Line.count - 7
        let firstHalf = Array(utf8Line[..<splitPoint])
        let secondHalf = Array(utf8Line[splitPoint...])

        XCTAssertTrue(parser.feed(firstHalf).isEmpty)
        let secondFrames = parser.feed(secondHalf)
        XCTAssertEqual(secondFrames.count, 1)
        // Previous valid id persists when NUL id is ignored.
        XCTAssertEqual(secondFrames[0].id, "evt-1")
        XCTAssertEqual(secondFrames[0].event, "message")
        XCTAssertEqual(secondFrames[0].data, "你好世界")
    }

    func testSSEFrameParserStripsSplitLeadingBOM() {
        let chunkings: [(prefix: [[UInt8]], tail: [UInt8])] = [
            ([[0xEF]], [0xBB, 0xBF]),
            ([[0xEF, 0xBB]], [0xBF]),
            ([[0xEF], [0xBB]], [0xBF]),
        ]

        for (prefix, tail) in chunkings {
            var parser = SSEFrameParser()
            for chunk in prefix {
                XCTAssertEqual(parser.feed(chunk), [])
            }
            XCTAssertEqual(
                parser.feed(tail + Array("data: first\n\n".utf8)),
                [SSEFrame(data: "first")],
                "BOM chunks: \(prefix + [tail])"
            )
        }
    }

    func testSSEFrameParserIgnoresEmptyChunksWhileCheckingForBOM() {
        var parser = SSEFrameParser()

        XCTAssertEqual(parser.feed([]), [])
        XCTAssertEqual(parser.feed([]), [])
        XCTAssertEqual(parser.feed([0xEF]), [])
        XCTAssertEqual(parser.feed([]), [])
        XCTAssertEqual(
            parser.feed([0xBB, 0xBF] + Array("data: first\n\n".utf8)),
            [SSEFrame(data: "first")]
        )
    }

    func testSSEFrameParserPreservesNonMatchingBOMPrefixes() {
        let prefixes: [[[UInt8]]] = [
            [[0xEF]],
            [[0xEF], [0xBB]],
            [[0xEF], [0xBC], [0x81]], // Fullwidth exclamation mark (！).
        ]

        for chunks in prefixes {
            var parser = SSEFrameParser()
            for chunk in chunks {
                XCTAssertEqual(parser.feed(chunk), [])
            }
            // The prefix makes the first field unrecognized. Losing it would emit an extra frame.
            XCTAssertEqual(
                parser.feed("data: ignored\n\ndata: kept\n\n"),
                [SSEFrame(data: "kept")],
                "Non-BOM chunks: \(chunks)"
            )
        }
    }

    func testSSEFrameParserProcessesLineEndingsThatDisproveBOM() {
        let endings: [[[UInt8]]] = [
            [[0xEF, 0x0D], [0x0A]],
            [[0xEF], [0x0D]],
            [[0xEF, 0xBB], [0x0A]],
        ]

        for chunks in endings {
            var parser = SSEFrameParser()
            for chunk in chunks {
                XCTAssertEqual(parser.feed(chunk), [])
            }
            XCTAssertEqual(
                parser.feed("data: first\r\ndata: second\r\r"),
                [SSEFrame(data: "first\nsecond")],
                "Line-ending chunks: \(chunks)"
            )
        }
    }

    func testSSEFrameParserRestartsBOMDetectionOnReconnect() {
        var parser = SSEFrameParser()
        XCTAssertEqual(parser.feed([0xEF, 0xBB]), [])

        parser.resetForReconnect()
        XCTAssertEqual(parser.feed("id: evt-1\nretry: 500\ndata: second\n\n"), [
            SSEFrame(id: "evt-1", data: "second", retryMilliseconds: 500),
        ])

        parser.resetForReconnect()
        XCTAssertEqual(parser.feed([0xEF, 0xBB]), [])
        XCTAssertEqual(parser.feed([0xBF] + Array("data: third\n\n".utf8)), [
            SSEFrame(id: "evt-1", data: "third", retryMilliseconds: 500),
        ])
    }

    func testSSEFrameParserPreservesMidstreamBOM() {
        var parser = SSEFrameParser()
        XCTAssertEqual(parser.feed("\u{FEFF}data: first\n\n"), [SSEFrame(data: "first")])
        XCTAssertEqual(parser.feed("\u{FEFF}data: ignored\n\ndata: a\u{FEFF}b\n\n"), [
            SSEFrame(data: "a\u{FEFF}b"),
        ])
    }

    func testSSEFrameParserPreservesEmptyDataFields() {
        var parser = SSEFrameParser()

        let singleEmptyFrames = parser.feed("data:\n\n")
        XCTAssertEqual(singleEmptyFrames.count, 1)
        XCTAssertEqual(singleEmptyFrames[0].event, "message")
        XCTAssertEqual(singleEmptyFrames[0].data, "")

        let multilineFrames = parser.feed("data: first\ndata:\ndata: third\n\n")
        XCTAssertEqual(multilineFrames.count, 1)
        XCTAssertEqual(multilineFrames[0].data, "first\n\nthird")
    }

    func testMulticaSSEEventDecoderDecodesAllCoreEvents() {
        let deltaFrame = SSEFrame(
            id: "1",
            event: "agent.text.delta",
            data: #"{"thread_id":"t1","message_id":"m1","sender_agent_id":"a1","sender_name":"Lead Bot","delta":"Hello ","is_streaming":true}"#
        )
        if case .agentTextDelta(let tid, let mid, let aid, let name, let delta, let streaming) = MulticaSSEEventDecoder.decode(deltaFrame) {
            XCTAssertEqual(tid, "t1")
            XCTAssertEqual(mid, MulticaIdentifierNormalizer.uuid(from: "m1"))
            XCTAssertEqual(aid, "a1")
            XCTAssertEqual(name, "Lead Bot")
            XCTAssertEqual(delta, "Hello ")
            XCTAssertTrue(streaming)
        } else {
            XCTFail("Expected agentTextDelta")
        }

        // Event type inferred from JSON `type` when SSE `event:` is default "message".
        let runFrame = SSEFrame(
            id: "2",
            event: "message",
            data: #"{"type":"run.status.updated","thread_id":"t1","run_id":"run-9","current_step":"Running tests","elapsed_seconds":15,"log_line":"[ok] 5 passed","is_completed":false}"#
        )
        if case .runStatusUpdated(let tid, _, _, _, let runId, let step, let elapsed, let log, let done) = MulticaSSEEventDecoder.decode(runFrame) {
            XCTAssertEqual(tid, "t1")
            XCTAssertEqual(runId, "run-9")
            XCTAssertEqual(step, "Running tests")
            XCTAssertEqual(elapsed, 15)
            XCTAssertEqual(log, "[ok] 5 passed")
            XCTAssertFalse(done)
        } else {
            XCTFail("Expected runStatusUpdated")
        }

        let reviewFrame = SSEFrame(
            id: "3",
            event: "review.gate.opened",
            data: #"{"thread_id":"t1","issue_id":"ISS-7","title":"Add SSE","files_changed":3,"additions":120,"deletions":10,"summary":"Ready","status":"in_review"}"#
        )
        if case .reviewGateOpened(let tid, _, _, _, let issueId, let title, let files, let add, let del, let summary, let status) = MulticaSSEEventDecoder.decode(reviewFrame) {
            XCTAssertEqual(tid, "t1")
            XCTAssertEqual(issueId, "ISS-7")
            XCTAssertEqual(title, "Add SSE")
            XCTAssertEqual(files, 3)
            XCTAssertEqual(add, 120)
            XCTAssertEqual(del, 10)
            XCTAssertEqual(summary, "Ready")
            XCTAssertEqual(status, .pending)
        } else {
            XCTFail("Expected reviewGateOpened")
        }

        let blockerFrame = SSEFrame(
            id: "4",
            event: "blocker.raised",
            data: #"{"thread_id":"t1","issue_id":"ISS-8","prompt":"Deploy now?","options":["Yes","Later"]}"#
        )
        if case .blockerRaised(let tid, _, _, _, let issueId, let prompt, let options) = MulticaSSEEventDecoder.decode(blockerFrame) {
            XCTAssertEqual(tid, "t1")
            XCTAssertEqual(issueId, "ISS-8")
            XCTAssertEqual(prompt, "Deploy now?")
            XCTAssertEqual(options, ["Yes", "Later"])
        } else {
            XCTFail("Expected blockerRaised")
        }

        let runtimeFrame = SSEFrame(
            id: "5",
            event: "runtime.status.updated",
            data: #"{"runtime_id":"rt-1","status":"online","active_run_count":3,"max_concurrency":8}"#
        )
        XCTAssertEqual(
            MulticaSSEEventDecoder.decode(runtimeFrame),
            .runtimeStatusUpdated(runtimeId: "rt-1", status: .online, activeRunCount: 3, maxConcurrency: 8)
        )

        let heartbeatFrame = SSEFrame(event: "heartbeat", data: "{}")
        XCTAssertEqual(MulticaSSEEventDecoder.decode(heartbeatFrame), .heartbeat)
    }

    func testSSEEventStreamReconnectsWithBackoffAndLastEventID() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-sse")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "stream-token")
        let apiClient = MulticaAPIClient(authManager: auth)

        let attempt1Payload =
            "retry: 500\n"
            + "id: evt-10\n"
            + "event: agent.text.delta\n"
            + #"data: {"thread_id":"thread-lead","message_id":"m-1","delta":"Part 1","is_streaming":true}"# + "\n\n"
        let attempt2Payload =
            "id: evt-11\n"
            + "event: agent.text.delta\n"
            + #"data: {"thread_id":"thread-lead","message_id":"m-1","delta":" Part 2","is_streaming":false}"# + "\n\n"

        let transport = MockSSETransport(scripts: [
            // Attempt 1 connects, sends evt-10 + retry: 500, then drops.
            .init(
                chunks: [
                    .connected(statusCode: 200, contentType: "text/event-stream", retryAfterSeconds: nil),
                    .bytes(Array(attempt1Payload.utf8)),
                ],
                trailingError: URLError(.networkConnectionLost)
            ),
            // Attempt 2 returns transient 503.
            .init(
                chunks: [
                    .connected(statusCode: 503, contentType: "application/json", retryAfterSeconds: nil),
                ]
            ),
            // Attempt 3 succeeds, sends evt-11, and stays open until consumer breaks.
            .init(
                chunks: [
                    .connected(statusCode: 200, contentType: "text/event-stream", retryAfterSeconds: nil),
                    .bytes(Array(attempt2Payload.utf8)),
                ],
                holdOpenUntilCancelled: true
            ),
        ])

        let sleepRecorder = SleepRecorder()
        let policy = SSEReconnectPolicy(
            initialDelay: 1.0,
            maxDelay: 10.0,
            multiplier: 2.0,
            maxRetries: 2,
            jitterFactor: 0.0
        )

        let stream = SSEEventStream(
            apiClient: apiClient,
            transport: transport,
            reconnectPolicy: policy,
            sleep: { nanos in
                await sleepRecorder.record(nanos)
            }
        )

        var received: [MulticaSSEEvent] = []
        for try await event in stream.sequence(for: profile) {
            received.append(event)
            if case .agentTextDelta(_, _, _, _, _, let isStreaming) = event, !isStreaming {
                break
            }
        }

        let requests = await transport.recordedRequests
        XCTAssertEqual(requests.count, 3)
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "Last-Event-ID"))
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Last-Event-ID"), "evt-10")
        XCTAssertEqual(requests[2].value(forHTTPHeaderField: "Last-Event-ID"), "evt-10")
        XCTAssertEqual(requests[2].value(forHTTPHeaderField: "Authorization"), "Bearer stream-token")

        // Server `retry: 500` sets base delay to 0.5s: attempt 1 -> 0.5s, attempt 2 -> 1.0s.
        let sleeps = await sleepRecorder.recordedNanoseconds
        XCTAssertEqual(sleeps, [500_000_000, 1_000_000_000])

        let deltas = received.compactMap { event -> String? in
            if case .agentTextDelta(_, _, _, _, let delta, _) = event { return delta }
            return nil
        }
        XCTAssertEqual(deltas, ["Part 1", " Part 2"])
    }

    func testSSEEventStreamHonorsRetryAfterSecondsOnTransientError() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-retry-after")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "retry-token")
        let apiClient = MulticaAPIClient(authManager: auth)

        let transport = MockSSETransport(scripts: [
            .init(
                chunks: [
                    .connected(statusCode: 429, contentType: "application/json", retryAfterSeconds: 30),
                ]
            ),
            .init(
                chunks: [
                    .connected(statusCode: 200, contentType: "text/event-stream", retryAfterSeconds: nil),
                ],
                holdOpenUntilCancelled: true
            ),
        ])

        let sleepRecorder = SleepRecorder()
        let policy = SSEReconnectPolicy(
            initialDelay: 1.0,
            maxDelay: 10.0,
            multiplier: 2.0,
            maxRetries: 2,
            jitterFactor: 0.0
        )

        let stream = SSEEventStream(
            apiClient: apiClient,
            transport: transport,
            reconnectPolicy: policy,
            sleep: { nanos in
                await sleepRecorder.record(nanos)
            }
        )

        for try await event in stream.events(for: profile) {
            if event == .connected {
                break
            }
        }

        let requests = await transport.recordedRequests
        XCTAssertEqual(requests.count, 2)
        let sleeps = await sleepRecorder.recordedNanoseconds
        XCTAssertEqual(sleeps.count, 1)
        XCTAssertGreaterThanOrEqual(sleeps[0], 30_000_000_000)
    }

    func testSSEEventStreamDoesNotRetryOnUnauthorized() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-auth")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "bad-token")
        let apiClient = MulticaAPIClient(authManager: auth)

        let transport = MockSSETransport(scripts: [
            .init(chunks: [.connected(statusCode: 401, contentType: "application/json", retryAfterSeconds: nil)]),
        ])

        let stream = SSEEventStream(
            apiClient: apiClient,
            transport: transport,
            reconnectPolicy: SSEReconnectPolicy(initialDelay: 0.01, maxRetries: 5)
        )

        do {
            for try await _ in stream.events(for: profile) {}
            XCTFail("Expected unauthorized error")
        } catch let error as MulticaAPIError {
            XCTAssertEqual(error, .unauthorized(message: nil))
        }

        let requests = await transport.recordedRequests
        XCTAssertEqual(requests.count, 1)
    }

    func testSSEEventStreamCancellationStopsImmediately() async throws {
        let profile = ServerProfile.cloud(workspaceId: "ws-cancel")
        let auth = AuthManager.inMemory()
        try await auth.upsertProfile(profile, token: "cancel-token")
        let apiClient = MulticaAPIClient(authManager: auth)

        let transport = MockSSETransport(scripts: [
            .init(
                chunks: [.connected(statusCode: 200, contentType: "text/event-stream", retryAfterSeconds: nil)],
                holdOpenUntilCancelled: true
            ),
        ])

        let stream = SSEEventStream(
            apiClient: apiClient,
            transport: transport,
            reconnectPolicy: SSEReconnectPolicy(initialDelay: 0.05, maxRetries: 5)
        )

        let consumer = Task { () -> [MulticaSSEEvent] in
            var events: [MulticaSSEEvent] = []
            do {
                for try await event in stream.events(for: profile) {
                    events.append(event)
                    if event == .connected {
                        break
                    }
                }
            } catch {}
            return events
        }

        let events = await consumer.value
        XCTAssertEqual(events, [.connected])
        let requests = await transport.recordedRequests
        XCTAssertEqual(requests.count, 1)
    }
}
