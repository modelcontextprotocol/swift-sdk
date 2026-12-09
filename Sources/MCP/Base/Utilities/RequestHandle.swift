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

    /// The request's JSON-RPC method name, used for timeout diagnostics.
    let method: String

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

    /// The client that sent this request, used by ``cancel(reason:)`` and timeout waits.
    private let client: Client

    /// The client registration identity `(connectionGeneration, token)` captured
    /// when the handle was created, or `nil` for handles not backed by a tracked
    /// client registration.
    let registrationIdentity: (generation: Int, token: UUID)?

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

    /// Awaits the request's result, invoking `onAttached` once the cancellation
    /// handler forwarding task cancellation to the underlying request task has
    /// been installed. Used by tests to synchronize cancellation races cleanly.
    func awaitValue(onAttached: @Sendable () -> Void) async throws -> Output {
        try await withTaskCancellationHandler {
            onAttached()
            return try await task.value
        } onCancel: { [task] in
            task.cancel()
        }
    }

    /// Awaits the request's result with a timeout.
    ///
    /// If the timeout expires before the server responds, the client cancels the
    /// in-flight request (sending `notifications/cancelled` at handshake revisions,
    /// or closing the request's response stream at `2026-07-28` over Streamable
    /// HTTP) and throws ``RequestTimeoutError``.
    ///
    /// Time ``HTTPClientTransport`` spends authorizing the request (such as an
    /// interactive OAuth sign-in) and time spent running local client input
    /// handlers during multi-round-trip exchanges (such as elicitation or
    /// sampling) do not count against the timeout. When
    /// ``RequestTimeout/resetsOnProgress`` is `true`, incoming
    /// `notifications/progress` messages for this request extend the deadline
    /// without consuming ``progress``.
    ///
    /// Cancelling the calling task cancels the request and throws
    /// `CancellationError`, never ``RequestTimeoutError``.
    ///
    /// - Parameter timeout: The timeout settings for this wait.
    /// - Returns: The decoded result of the request.
    /// - Throws: ``RequestTimeoutError`` if the timeout expires,
    ///   `CancellationError` if the calling task or request is cancelled,
    ///   ``MCPError`` if the server responds with an error or the connection
    ///   closes, ``ResultDecodingError`` if the response cannot be decoded as
    ///   `Output`, or a transport error.
    public func value(timeout: RequestTimeout) async throws -> Output {
        try await client.awaitResult(self, method: method, timeout: timeout, cancelsOnTimeout: true)
    }

    /// Awaits the request's result with a fixed timeout duration.
    ///
    /// Equivalent to calling `value(timeout: RequestTimeout(duration))`.
    ///
    /// - Parameter duration: The maximum duration to wait for the response.
    /// - Returns: The decoded result of the request.
    /// - Throws: ``RequestTimeoutError`` if `duration` expires,
    ///   `CancellationError` if the calling task or request is cancelled,
    ///   ``MCPError`` if the server responds with an error or the connection
    ///   closes, ``ResultDecodingError`` if the response cannot be decoded as
    ///   `Output`, or a transport error.
    public func value(timeout duration: Duration) async throws -> Output {
        try await value(timeout: RequestTimeout(duration))
    }

    /// Cancels the request.
    ///
    /// At 2025-11-25 the client sends `notifications/cancelled` with `reason`; at
    /// 2026-07-28 over Streamable HTTP it closes the request's response stream, and
    /// `reason` isn't sent.
    ///
    /// - Parameter reason: Optional human-readable reason for the cancellation.
    public func cancel(reason: String? = nil) async {
        if let registrationIdentity {
            await client.cancelRequest(
                id,
                reason: reason,
                expectedGeneration: registrationIdentity.generation,
                expectedToken: registrationIdentity.token
            )
        } else {
            try? await client.cancelRequest(id, reason: reason)
        }
        task.cancel()
    }

    /// Creates a handle for a request sent by `client`.
    init(
        id: ID,
        method: String,
        task: Task<Output, Error>,
        progress: Progress,
        client: Client,
        registrationIdentity: (generation: Int, token: UUID)? = nil
    ) {
        self.id = id
        self.method = method
        self.task = task
        self.progress = progress
        self.client = client
        self.registrationIdentity = registrationIdentity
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
