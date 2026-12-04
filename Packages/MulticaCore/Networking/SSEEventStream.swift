import Foundation

public enum SSEEvent: Sendable, Equatable {
    case connected
    case agentTextDelta(threadId: String, messageId: UUID, delta: String, isStreaming: Bool)
    case runStatusUpdated(
        threadId: String,
        messageId: UUID,
        runId: String,
        currentStep: String,
        elapsedSeconds: Int,
        logLine: String?,
        isCompleted: Bool
    )
    case reviewGateOpened(
        threadId: String,
        issueId: String,
        title: String,
        filesChanged: Int,
        additions: Int,
        deletions: Int,
        summary: String
    )
    case blockerRaised(
        threadId: String,
        issueId: String,
        prompt: String,
        options: [String]
    )
    case disconnected(reason: String?)
}

public protocol SSEEventStreaming: Sendable {
    func events(for profile: ServerProfile) -> AsyncThrowingStream<SSEEvent, Error>
}

/// Placeholder SSE event stream for Step 1 scaffolding.
///
/// TODO: Step 2 - Implement `URLSession.bytes(for:)` SSE parser with automatic
/// exponential-backoff reconnection and Last-Event-ID resumption.
public struct PlaceholderSSEEventStream: SSEEventStreaming {
    public init() {}

    public func events(for profile: ServerProfile) -> AsyncThrowingStream<SSEEvent, Error> {
        _ = profile
        return AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }
}
