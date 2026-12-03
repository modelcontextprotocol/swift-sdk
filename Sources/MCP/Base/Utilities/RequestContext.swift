import Foundation

/// A request the client sent: its ID and the task that awaits its response.
///
/// Cancel the request with `Client.cancelRequest(_:reason:)` or by cancelling
/// the task that awaits ``value``. How the cancellation reaches the server
/// depends on the revision and transport: at 2026-07-28 over Streamable HTTP
/// the client closes the request's response stream; otherwise it sends
/// `notifications/cancelled`.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/cancellation
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/cancellation#transport-specific-cancellation
public struct RequestContext<Output: Sendable & Decodable>: Sendable {
    /// The unique identifier for this request.
    public let requestID: ID

    /// The Task representing the asynchronous work for this request.
    private let requestTask: Task<Output, Error>

    /// Convenience property to await the result.
    ///
    /// Cancelling the task that awaits it cancels the request, as
    /// `Client.cancelRequest(_:reason:)` does: it throws `CancellationError`.
    /// The request is shared, so every task that awaits `value` gets that
    /// error. To wait from a task that may be cancelled without ending the
    /// request, await `Task { try await context.value }.value` instead.
    ///
    /// Example:
    /// ```swift
    /// let context = try await client.send(request)
    /// let result = try await context.value
    /// ```
    public var value: Output {
        get async throws {
            try await withTaskCancellationHandler {
                try await requestTask.value
            } onCancel: { [requestTask] in
                requestTask.cancel()
            }
        }
    }

    /// Creates a context for a request and the task that awaits its response.
    public init(requestID: ID, requestTask: Task<Output, Error>) {
        self.requestID = requestID
        self.requestTask = requestTask
    }
}
