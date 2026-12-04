import Foundation

/// A request the client sent: its ID, progress stream, and the result it awaits.
///
/// Cancel the request with ``cancel(reason:)``, `Client.cancelRequest(_:reason:)`,
/// or by cancelling the task that awaits ``value``. How the cancellation reaches
/// the server depends on the revision and transport: at 2026-07-28 over Streamable
/// HTTP the client closes the request's response stream; otherwise it sends
/// `notifications/cancelled`.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/cancellation
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/cancellation#transport-specific-cancellation
public struct RequestHandle<Output: Sendable & Decodable>: Sendable {
    /// The progress notifications the server sends for a request, in order.
    ///
    /// Empty when the request has no progress token: set `meta.progressToken` to receive
    /// progress. Finishes when the response arrives, the request fails or is cancelled, or
    /// the connection closes. Keeps the newest 64 updates when not read; iterate it from one task.
    public struct Progress: AsyncSequence, Sendable {
        /// A progress update from the server.
        public typealias Element = ProgressNotification.Parameters

        /// An iterator over a request's progress notifications.
        public struct AsyncIterator: AsyncIteratorProtocol {
            private var base: AsyncStream<Element>.AsyncIterator

            init(_ base: AsyncStream<Element>.AsyncIterator) {
                self.base = base
            }

            /// Returns the next progress update, or `nil` when the request has finished.
            ///
            /// - Returns: The next progress notification parameters, or `nil` when the
            ///   sequence finishes.
            public mutating func next() async -> Element? {
                await base.next()
            }
        }

        private let stream: AsyncStream<Element>

        init(_ stream: AsyncStream<Element>) {
            self.stream = stream
        }

        /// An already-finished progress sequence, for requests without a progress token.
        static var empty: Self {
            Self(AsyncStream { $0.finish() })
        }

        /// Creates an iterator over the progress notifications.
        ///
        /// - Returns: An iterator that yields each progress update in order.
        public func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(stream.makeAsyncIterator())
        }
    }

    /// The request's JSON-RPC ID.
    public let id: ID

    /// Renamed to ``id``.
    @available(*, unavailable, renamed: "id")
    public var requestID: ID { fatalError() }

    /// The progress notifications the server sends for this request, in order.
    ///
    /// Empty when the request has no progress token: set `meta.progressToken` to receive
    /// progress. Finishes when the response arrives, the request fails or is cancelled, or
    /// the connection closes. Keeps the newest 64 updates when not read; iterate it from one task.
    public let progress: Progress

    /// The Task representing the asynchronous work for this request.
    private let task: Task<Output, Error>

    /// The client that sent this request, used by ``cancel(reason:)``.
    private let client: Client

    /// The result.
    ///
    /// Cancelling the task that awaits it cancels the request, unlike `Task.value`:
    /// every waiter of the handle then gets `CancellationError`. To wait without cancelling,
    /// await `Task { try await handle.value }.value`.
    ///
    /// Example:
    /// ```swift
    /// let handle = try await client.send(request)
    /// let result = try await handle.value
    /// ```
    ///
    /// - Throws: `CancellationError` if the request is cancelled, ``MCPError`` if the
    ///   server responds with an error or the connection closes, ``ResultDecodingError``
    ///   if the response cannot be decoded as `Output`, or a transport error.
    public var value: Output {
        get async throws {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { [task] in
                task.cancel()
            }
        }
    }

    /// Cancels the request.
    ///
    /// At 2025-11-25 the client sends `notifications/cancelled` with `reason`; at
    /// 2026-07-28 over Streamable HTTP it closes the request's response stream, and
    /// `reason` isn't sent.
    ///
    /// - Parameter reason: Optional human-readable reason for the cancellation.
    public func cancel(reason: String? = nil) async {
        try? await client.cancelRequest(id, reason: reason)
        task.cancel()
    }

    /// Creates a handle for a request sent by `client`.
    init(id: ID, task: Task<Output, Error>, progress: Progress, client: Client) {
        self.id = id
        self.task = task
        self.progress = progress
        self.client = client
    }

    /// Replaced by ``Client/send(_:)``.
    @available(*, unavailable, message: "Client.send(_:) creates request handles")
    public init(requestID: ID, requestTask: Task<Output, any Error>) {
        fatalError()
    }
}

/// Renamed to ``RequestHandle``.
@available(*, unavailable, renamed: "RequestHandle")
public typealias RequestContext<Output: Sendable & Decodable> = RequestHandle<Output>
