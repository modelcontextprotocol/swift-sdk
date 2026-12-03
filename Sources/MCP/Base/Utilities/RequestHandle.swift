import Foundation

/// A request the client sent: its ID and the result it awaits.
///
/// Cancel the request with `Client.cancelRequest(_:reason:)` or by cancelling
/// the task that awaits ``value``. How the cancellation reaches the server
/// depends on the revision and transport: at 2026-07-28 over Streamable HTTP
/// the client closes the request's response stream; otherwise it sends
/// `notifications/cancelled`.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/cancellation
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/cancellation#transport-specific-cancellation
public struct RequestHandle<Output: Sendable & Decodable>: Sendable {
    /// The request's JSON-RPC ID.
    public let id: ID

    /// Renamed to ``id``.
    @available(*, unavailable, renamed: "id")
    public var requestID: ID { fatalError() }

    /// The Task representing the asynchronous work for this request.
    private let task: Task<Output, Error>

    /// Convenience property to await the result.
    ///
    /// Cancelling the task that awaits it cancels the request, as
    /// `Client.cancelRequest(_:reason:)` does: it throws `CancellationError`.
    /// The request is shared, so every task that awaits `value` gets that
    /// error. To wait from a task that may be cancelled without ending the
    /// request, await `Task { try await handle.value }.value` instead.
    ///
    /// Example:
    /// ```swift
    /// let handle = try await client.send(request)
    /// let result = try await handle.value
    /// ```
    public var value: Output {
        get async throws {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { [task] in
                task.cancel()
            }
        }
    }

    /// Creates a handle for a request and the task that awaits its response.
    public init(id: ID, task: Task<Output, Error>) {
        self.id = id
        self.task = task
    }
}

/// Renamed to ``RequestHandle``.
@available(*, unavailable, renamed: "RequestHandle")
public typealias RequestContext<Output: Sendable & Decodable> = RequestHandle<Output>
