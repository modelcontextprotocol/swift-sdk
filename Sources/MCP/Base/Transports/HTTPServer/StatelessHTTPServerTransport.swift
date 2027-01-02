import Foundation
import Logging
import Synchronization

/// A stateless HTTP server transport: one HTTP exchange per JSON-RPC request.
///
/// This transport serves requests that do not belong to a session:
/// - Protocol 2026-07-28 and later, where every request carries its protocol
///   version and client capabilities in `_meta` (SEP-2575).
/// - Earlier revisions used without session management.
///
/// Behavior:
/// - POST only; other methods get 405 unless a validator answers with 2xx,
///   304, 400 with an authentication challenge, 401, 403, 405, 421, 500 or 503.
/// - No `Mcp-Session-Id` header is read or set.
/// - The response is a single JSON body. When the handler sends notifications
///   for the request (progress, logging) and the client accepts
///   `text/event-stream`, the response is an SSE stream that carries those
///   notifications and ends with the response.
/// - On 2026-07-28 requests, `Mcp-Method` and `Mcp-Name` must match the body
///   (SEP-2243); a mismatch is answered with 400 and -32020.
/// - On 2026-07-28 requests, JSON-RPC errors use HTTP status codes:
///   404 for -32601; 400 for -32600, -32602 and -32020 to -32022.
/// - Validators check `MCP-Protocol-Version` against the versions of the
///   server started on the transport (`Server.Configuration.protocolVersions`),
///   so -32022 lists those. When they include no handshake revision, every
///   error gets its 2026-07-28 HTTP status.
/// - Each request is given a unique internal JSON-RPC id while in flight, so
///   concurrent clients may reuse ids.
/// - A client cancels a request by closing its HTTP request; the adapter
///   must then cancel the task that awaits ``handleRequest(_:)``.
///   `notifications/cancelled` is honored only when it carries the same
///   `Authorization` header as exactly one request in flight with that id;
///   the cancelled request's HTTP response then ends without a JSON-RPC
///   response: 202 Accepted, or the end of its SSE stream.
/// - At most 1,024 messages and 16 MiB of formatted bytes are buffered per
///   request for a slow client; older notifications are dropped first, never
///   pending server-to-client requests or the final response. If buffered
///   server-to-client requests leave no room for another notification, the
///   incoming notification is dropped; if they leave no room for another
///   server-to-client request, ``send(_:options:)`` throws
///   ``MCPError/internalError(_:)``.
/// - An open SSE stream carries a `: keep-alive` comment every
///   `keepAliveInterval` (15 seconds by default), so that idle streams such
///   as `subscriptions/listen` are not closed by client or proxy timeouts.
/// - `subscriptions/listen` without `text/event-stream` in `Accept` is
///   answered with 406: its notifications need an SSE stream.
///
/// ## Usage
///
/// ```swift
/// let transport = StatelessHTTPServerTransport()
///
/// // Start the MCP server with this transport
/// try await server.start(transport: transport)
///
/// // In your HTTP framework handler:
/// let response = await transport.handleRequest(httpRequest)
/// // Convert response to your framework's response type and return it
/// ```
///
/// To serve both session-based and stateless clients on one endpoint, route
/// requests whose ``HTTPRequest/statelessProtocolVersion`` is non-`nil` to
/// this transport and the rest to a ``StatefulHTTPServerTransport``.
public actor StatelessHTTPServerTransport: HTTPServerTransport {
    /// The logger of the transport; a no-op logger unless one was passed to `init`.
    public nonisolated let logger: Logger

    // MARK: - Dependencies

    private let validation: StandardValidationPipeline

    // MARK: - State

    private var terminated = false
    private var started = false

    // MARK: - Incoming message stream (client → server)

    private let incomingStream: AsyncThrowingStream<Data, Swift.Error>
    private let incomingContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation

    // MARK: - In-flight requests

    /// A bounded, single-stage channel carrying a stateless exchange's server-to-client
    /// messages and terminal outcome.
    ///
    /// Buffered messages (notifications and server-to-client requests) are bounded by
    /// both `capacity` (count) and `byteCapacity` (formatted SSE bytes), allowing a
    /// single oversized message only when the buffer is empty. Oldest droppable
    /// notifications are evicted first while never evicting server-to-client requests
    /// or the terminal response/cancellation. When buffered server-to-client requests
    /// alone leave no room for an incoming message, droppable notifications are dropped
    /// immediately without evicting already-buffered notifications, and incoming
    /// server-to-client requests are rejected (`rejectedBufferFull`) rather than
    /// growing the buffer past its bounds. Keep-alive comments are synthesized on the
    /// consumer side only while the SSE stream is open and idle, so they never
    /// accumulate or evict real messages.
    private final class OutgoingChannel: CancellableSSEChannel {
        enum YieldResult: Sendable {
            /// The message was delivered, buffered, or ignored on a closed channel.
            /// `firstDrop` is `true` on the first notification drop of this exchange.
            case accepted(firstDrop: Bool)
            /// A non-droppable server-to-client request could not be buffered because
            /// pending non-droppable requests already fill `capacity` or `byteCapacity`.
            case rejectedBufferFull
        }

        enum Decision: Sendable {
            case sse
            case response(Data, errorCode: Int?)
            case cancelled
            case closed
        }

        private enum Terminal: Sendable {
            case response(Data, errorCode: Int?)
            case cancelled
            case delivered
        }

        private enum PoppedSSE: Sendable {
            case chunk(Data)
            case response(Data)
            case finished
            case closedError
        }

        private enum SSEWaitOutcome: Sendable {
            case chunk(Data)
            case response(Data)
            case keepAlive
            case finished
            case closedError
        }

        private struct BufferedMessage: SSEBufferedEntry {
            var data: Data
            /// `true` for notifications (may be evicted under backpressure); `false`
            /// for server-to-client requests that expect a client answer.
            var isDroppable: Bool
            var byteCount: Int { data.count }
        }

        private struct State: Sendable {
            var messages = SSEByteRingBuffer<BufferedMessage>()
            var nonDroppableCount = 0
            var nonDroppableBytes = 0
            var terminal: Terminal?
            var finished = false
            var cancelled = false
            var droppedCount = 0
            var decisionWaiter: CheckedContinuation<Decision, Never>?
            var sseWaiter = KeepAliveWaiterState<SSEWaitOutcome>()
            var onCancel: (@Sendable () -> Void)?

            var count: Int { messages.count }
            var bufferedBytes: Int { messages.bufferedBytes }

            mutating func appendMessage(_ message: BufferedMessage) {
                messages.append(message)
                if !message.isDroppable {
                    nonDroppableCount += 1
                    nonDroppableBytes += message.byteCount
                }
            }

            mutating func popFirstMessage() -> BufferedMessage? {
                guard let entry = messages.popFirst() else { return nil }
                if !entry.isDroppable {
                    nonDroppableCount -= 1
                    nonDroppableBytes -= entry.byteCount
                }
                return entry
            }

            mutating func clearMessages() -> [BufferedMessage?] {
                nonDroppableCount = 0
                nonDroppableBytes = 0
                return messages.clear()
            }

            mutating func popNextSSE() -> PoppedSSE? {
                if let entry = popFirstMessage() {
                    return .chunk(entry.data)
                }
                if let terminal {
                    switch terminal {
                    case .response(let data, _):
                        self.terminal = .delivered
                        return .response(data)
                    case .cancelled:
                        self.terminal = .delivered
                        return .finished
                    case .delivered:
                        return .finished
                    }
                }
                if cancelled {
                    return .finished
                }
                if finished {
                    return .closedError
                }
                return nil
            }

            mutating func immediateDecision() -> Decision? {
                if count > 0 {
                    return .sse
                }
                if let terminal {
                    switch terminal {
                    case .response(let data, let errorCode):
                        self.terminal = .delivered
                        return .response(data, errorCode: errorCode)
                    case .cancelled, .delivered:
                        self.terminal = .delivered
                        return .cancelled
                    }
                }
                if finished || cancelled {
                    return .closed
                }
                return nil
            }
        }

        let capacity: Int
        let byteCapacity: Int
        private let keepAliveInterval: Duration?
        private let state = Mutex(State())

        init(capacity: Int, byteCapacity: Int, keepAliveInterval: Duration?) {
            self.capacity = capacity
            self.byteCapacity = max(1, byteCapacity)
            self.keepAliveInterval = keepAliveInterval.map(AsyncSleeper.clamp)
        }

        func setOnCancel(_ handler: @escaping @Sendable () -> Void) {
            let callImmediately = state.withLock { state -> Bool in
                if state.cancelled {
                    return !state.finished
                }
                if state.finished {
                    return false
                }
                state.onCancel = handler
                return false
            }
            if callImmediately {
                handler()
            }
        }

        /// Takes and clears the cumulative dropped notification count for end-of-exchange summary logging.
        func takeDroppedCount() -> Int {
            state.withLock { state in
                let count = state.droppedCount
                state.droppedCount = 0
                return count
            }
        }

        /// Whether a consumer is currently suspended awaiting the next SSE chunk (for tests).
        var hasSuspendedSSEWaiter: Bool {
            state.withLock { $0.sseWaiter.hasWaiter }
        }

        /// Enqueues a notification or server-to-client request formatted as an SSE event.
        ///
        /// Non-droppable server-to-client requests are never evicted. If buffered
        /// non-droppable requests alone leave no room for `data`, a droppable notification
        /// is dropped without evicting existing buffered notifications, and a non-droppable
        /// request returns ``YieldResult/rejectedBufferFull``.
        func yieldMessage(_ data: Data, isDroppable: Bool = true) -> YieldResult {
            let chunk = SSEEvent.message(data: data).formatted()
            enum Action {
                case none
                case resumeSSE(CheckedContinuation<SSEWaitOutcome, Never>, Data)
                case resumeDecision(CheckedContinuation<Decision, Never>, [Data], Bool)
                case enqueued([Data], Bool)
                case rejectedBufferFull
            }
            let action: Action = state.withLock { state in
                guard !state.finished, !state.cancelled, state.terminal == nil else {
                    return .none
                }
                if let waiter = state.sseWaiter.takeWaiter() {
                    return .resumeSSE(waiter, chunk)
                }
                // Check before evicting any droppable notifications whether pending
                // non-droppable requests alone leave no room for `chunk`. This avoids
                // wasting already-buffered notifications when eviction could never free
                // enough capacity, and keeps non-droppable requests bounded as well.
                let blockedByNonDroppable =
                    state.nonDroppableCount >= capacity
                    || (state.nonDroppableCount > 0
                        && (state.nonDroppableBytes > byteCapacity
                            || chunk.count > byteCapacity - state.nonDroppableBytes))
                if blockedByNonDroppable {
                    if isDroppable {
                        let firstDrop = state.droppedCount == 0
                        state.droppedCount += 1
                        return .enqueued([], firstDrop)
                    } else {
                        return .rejectedBufferFull
                    }
                }
                var evicted: [Data] = []
                while state.count >= capacity
                    || (state.count > 0
                        && (state.bufferedBytes > byteCapacity || chunk.count > byteCapacity - state.bufferedBytes))
                {
                    if let oldest = state.messages.popFirst(where: \.isDroppable) {
                        evicted.append(oldest.data)
                    } else {
                        break
                    }
                }
                let firstDrop = !evicted.isEmpty && state.droppedCount == 0
                state.droppedCount += evicted.count
                state.appendMessage(BufferedMessage(data: chunk, isDroppable: isDroppable))
                if let decisionWaiter = state.decisionWaiter {
                    state.decisionWaiter = nil
                    return .resumeDecision(decisionWaiter, evicted, firstDrop)
                }
                return .enqueued(evicted, firstDrop)
            }
            switch action {
            case .none:
                return .accepted(firstDrop: false)
            case .resumeSSE(let waiter, let chunk):
                waiter.resume(returning: .chunk(chunk))
                return .accepted(firstDrop: false)
            case .resumeDecision(let waiter, let evicted, let firstDrop):
                _ = evicted
                waiter.resume(returning: .sse)
                return .accepted(firstDrop: firstDrop)
            case .enqueued(let evicted, let firstDrop):
                _ = evicted
                return .accepted(firstDrop: firstDrop)
            case .rejectedBufferFull:
                return .rejectedBufferFull
            }
        }

        /// Delivers the terminal JSON-RPC response and closes the channel.
        ///
        /// Buffered notifications are already bounded to `capacity` and `byteCapacity`
        /// by ``yieldMessage(_:isDroppable:)`` and are preserved ahead of the single
        /// terminal response.
        func yieldResponse(_ data: Data, errorCode: Int?) {
            enum Action {
                case none
                case resumeDecision(CheckedContinuation<Decision, Never>, Data, Int?)
                case resumeSSE(CheckedContinuation<SSEWaitOutcome, Never>, Data)
            }
            let action: Action = state.withLock { state in
                guard !state.finished, !state.cancelled, state.terminal == nil else {
                    return .none
                }
                state.finished = true
                state.onCancel = nil
                if let decisionWaiter = state.decisionWaiter {
                    state.decisionWaiter = nil
                    state.terminal = .delivered
                    return .resumeDecision(decisionWaiter, data, errorCode)
                }
                if let waiter = state.sseWaiter.takeWaiter() {
                    state.terminal = .delivered
                    return .resumeSSE(waiter, data)
                }
                state.terminal = .response(data, errorCode: errorCode)
                return .none
            }
            switch action {
            case .none:
                break
            case .resumeDecision(let waiter, let data, let errorCode):
                waiter.resume(returning: .response(data, errorCode: errorCode))
            case .resumeSSE(let waiter, let data):
                waiter.resume(returning: .response(data))
            }
        }

        /// Delivers a client-requested cancellation and closes the channel cleanly.
        func yieldCancelled() {
            enum Action {
                case none
                case resumeDecision(CheckedContinuation<Decision, Never>)
                case resumeSSE(CheckedContinuation<SSEWaitOutcome, Never>)
            }
            let action: Action = state.withLock { state in
                guard !state.finished, !state.cancelled, state.terminal == nil else {
                    return .none
                }
                state.terminal = .cancelled
                state.finished = true
                state.onCancel = nil
                if let decisionWaiter = state.decisionWaiter {
                    state.decisionWaiter = nil
                    state.terminal = .delivered
                    return .resumeDecision(decisionWaiter)
                }
                if let waiter = state.sseWaiter.takeWaiter() {
                    state.terminal = .delivered
                    return .resumeSSE(waiter)
                }
                return .none
            }
            switch action {
            case .none:
                break
            case .resumeDecision(let waiter):
                waiter.resume(returning: .cancelled)
            case .resumeSSE(let waiter):
                waiter.resume(returning: .finished)
            }
        }

        /// Ends the channel abnormally (transport disconnect, deinit, or abandoned request).
        func finish() {
            enum Action {
                case none
                case resumeDecision(CheckedContinuation<Decision, Never>)
                case resumeSSE(CheckedContinuation<SSEWaitOutcome, Never>, SSEWaitOutcome)
            }
            let action: Action = state.withLock { state in
                guard !state.finished else { return .none }
                state.finished = true
                state.onCancel = nil
                if let decisionWaiter = state.decisionWaiter {
                    state.decisionWaiter = nil
                    return .resumeDecision(decisionWaiter)
                }
                if let waiter = state.sseWaiter.takeWaiter() {
                    return .resumeSSE(waiter, state.terminal == nil ? .closedError : .finished)
                }
                return .none
            }
            switch action {
            case .none:
                break
            case .resumeDecision(let waiter):
                waiter.resume(returning: .closed)
            case .resumeSSE(let waiter, let outcome):
                waiter.resume(returning: outcome)
            }
        }

        /// Cancels the channel from the consumer side and invokes `onCancel` if still open.
        func cancel() {
            let (decisionWaiter, sseWaiter, onCancel, droppedMessages, droppedTerminal): (
                CheckedContinuation<Decision, Never>?,
                CheckedContinuation<SSEWaitOutcome, Never>?,
                (@Sendable () -> Void)?,
                [BufferedMessage?],
                Terminal?
            ) = state.withLock { state in
                guard !state.cancelled else { return (nil, nil, nil, [], nil) }
                state.cancelled = true
                let dropped = state.clearMessages()
                let droppedTerm = state.terminal
                state.terminal = .delivered
                let existingDecision = state.decisionWaiter
                state.decisionWaiter = nil
                let existingSSE = state.sseWaiter.takeWaiter()
                let callback = state.finished ? nil : state.onCancel
                state.onCancel = nil
                return (existingDecision, existingSSE, callback, dropped, droppedTerm)
            }
            _ = (droppedMessages, droppedTerminal)
            decisionWaiter?.resume(returning: .closed)
            sseWaiter?.resume(returning: .finished)
            onCancel?()
        }

        func waitForDecision() async -> Decision {
            if Task.isCancelled {
                finish()
                return .closed
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let immediate: Decision? = state.withLock { state in
                        if let decision = state.immediateDecision() {
                            return decision
                        }
                        if Task.isCancelled {
                            state.finished = true
                            state.onCancel = nil
                            return .closed
                        }
                        state.decisionWaiter = continuation
                        return nil
                    }
                    if let immediate {
                        continuation.resume(returning: immediate)
                    }
                }
            } onCancel: {
                self.finish()
            }
        }

        private func fireKeepAlive(generation: UInt64) {
            let waiter: CheckedContinuation<SSEWaitOutcome, Never>? = state.withLock { state in
                guard !state.finished, !state.cancelled else { return nil }
                return state.sseWaiter.fireKeepAlive(generation: generation)
            }
            waiter?.resume(returning: .keepAlive)
        }

        func nextSSEChunk() async throws -> Data? {
            if Task.isCancelled {
                cancel()
                return nil
            }
            enum FastPath {
                case popped(PoppedSSE)
                case wait(UInt64)
            }
            let fast: FastPath = state.withLock { state in
                if let popped = state.popNextSSE() {
                    return .popped(popped)
                }
                return .wait(state.sseWaiter.beginWait())
            }
            let generation: UInt64
            switch fast {
            case .popped(.chunk(let data)):
                return data
            case .popped(.response(let data)):
                return SSEEvent.message(data: data).formatted()
            case .popped(.finished):
                return nil
            case .popped(.closedError):
                throw MCPError.connectionClosed
            case .wait(let gen):
                generation = gen
            }

            let outcome = await KeepAliveWaiterState<SSEWaitOutcome>.awaitOutcome(
                channel: self,
                interval: keepAliveInterval,
                generation: generation,
                onFire: { channel, gen in
                    channel.fireKeepAlive(generation: gen)
                },
                installOrImmediate: { continuation in
                    state.withLock { state in
                        if let popped = state.popNextSSE() {
                            state.sseWaiter.cancelPendingWait()
                            switch popped {
                            case .chunk(let data): return .chunk(data)
                            case .response(let data): return .response(data)
                            case .finished: return .finished
                            case .closedError: return .closedError
                            }
                        }
                        if Task.isCancelled {
                            state.sseWaiter.cancelPendingWait()
                            return .finished
                        }
                        if !state.sseWaiter.installWaiter(continuation, for: generation) {
                            return .keepAlive
                        }
                        return nil
                    }
                }
            )

            switch outcome {
            case .chunk(let data):
                return data
            case .response(let data):
                return SSEEvent.message(data: data).formatted()
            case .keepAlive:
                return StatelessHTTPServerTransport.keepAliveComment
            case .finished:
                if Task.isCancelled {
                    cancel()
                }
                return nil
            case .closedError:
                throw MCPError.connectionClosed
            }
        }
    }

    /// A request handed to the server and not yet answered.
    private struct Exchange {
        /// The JSON-RPC id the client sent.
        let clientID: ID
        /// The originating HTTP request, surfaced via ``Server/HandlerContext/httpRequest``.
        let request: HTTPRequest
        /// Whether this exchange is a `subscriptions/listen` stream, whose messages may
        /// carry `_meta["io.modelcontextprotocol/subscriptionId"]` set to the internal id.
        let isSubscriptionStream: Bool
        /// Whether the client accepts `text/event-stream` responses.
        let acceptsSSE: Bool
        /// Messages the server sends for this request, ending with the response.
        let outgoing: OutgoingChannel
    }

    /// The most messages buffered for one request while its client reads
    /// slowly. The oldest are dropped first; the response is always last.
    static let maximumBufferedMessages = 1024

    /// The most formatted SSE bytes buffered for one request while its client
    /// reads slowly. Older notifications are dropped first; the response is
    /// never dropped.
    static let maximumBufferedBytes = 16 << 20

    /// Per-request byte cap for outgoing SSE notifications; tests may override
    /// this via ``setOutgoingByteCapacity(_:)`` to exercise byte-cap eviction
    /// without allocating 16 MiB.
    private var outgoingByteCapacity: Int = StatelessHTTPServerTransport.maximumBufferedBytes

    /// Overrides the per-request outgoing byte cap (for tests).
    func setOutgoingByteCapacity(_ limit: Int) {
        outgoingByteCapacity = max(1, limit)
    }

    /// Whether any in-flight exchange has a consumer suspended awaiting the next SSE chunk (for tests).
    var hasSuspendedSSEWaiter: Bool {
        exchanges.values.contains { $0.outgoing.hasSuspendedSSEWaiter }
    }

    /// In-flight requests keyed by the internal id given to the server,
    /// always a `.string` ID.
    private var exchanges: [ID: Exchange] = [:]

    /// The interval of `: keep-alive` comments on open SSE streams; `nil`
    /// sends none. Non-positive intervals passed to
    /// ``init(validators:keepAliveInterval:logger:)`` are normalized to `nil`.
    public let keepAliveInterval: Duration?

    /// An SSE comment line: ignored by clients, keeps the connection busy.
    static let keepAliveComment = Data(": keep-alive\n\n".utf8)

    /// The protocol versions the server on this transport serves, newest
    /// first; set by ``prepare(servingProtocolVersions:)``. Until then, every
    /// version the SDK implements.
    private var servedVersions = Version.stateless + Version.handshake

    /// Sets the protocol versions the server on this transport serves, which
    /// validators check `MCP-Protocol-Version` against and -32022 lists.
    ///
    /// ``Server/start(transport:)`` calls
    /// it with `Server.Configuration.protocolVersions` before ``connect()``.
    ///
    /// - Parameter versions: The versions, newest first.
    public func prepare(servingProtocolVersions versions: [String]) async {
        servedVersions = versions
    }

    /// `true`: requests share no session, so ``Server`` serves each
    /// handshake request on its own, without `initialize`.
    public nonisolated var isSessionless: Bool { true }

    /// Whether the server serves a handshake revision. A server that serves
    /// none answers every request by the 2026-07-28 rules, including the
    /// HTTP status of its errors.
    private var servesHandshake: Bool {
        servedVersions.contains { Version.handshake.contains($0) }
    }

    // MARK: - Init

    /// The validators the transport runs when `init` is called without
    /// `validators:`, in order: `OriginValidator.localhost()`,
    /// `AcceptHeaderValidator(mode: .requiresJSON)`, `ContentTypeValidator()` and
    /// `ProtocolVersionValidator()`.
    ///
    /// They check `Host` and `Origin` for a localhost server, the `Accept` header
    /// (JSON for a POST), `Content-Type` and `MCP-Protocol-Version`.
    public static var defaultValidators: [any HTTPRequestValidator] {
        [
            OriginValidator.localhost(),
            AcceptHeaderValidator(mode: .requiresJSON),
            ContentTypeValidator(),
            ProtocolVersionValidator(),
        ]
    }

    /// Creates a new stateless HTTP server transport.
    ///
    /// - Parameters:
    ///   - validators: The validators every request passes, in order; the
    ///     first that returns a response ends the request. Defaults to
    ///     ``defaultValidators``. Put an authentication validator such as
    ///     ``BearerTokenValidator`` early, after
    ///     ``ProtectedResourceMetadataResponder``. The built-in validators
    ///     other than ``BearerTokenValidator`` run without suspending. While
    ///     a validator suspends, the transport handles other requests; a
    ///     `notifications/cancelled` whose validators finish before those of
    ///     the request it cancels is ignored.
    ///   - keepAliveInterval: The interval of `: keep-alive` comments on
    ///     open SSE streams; `nil` or a non-positive duration sends none.
    ///   - logger: Optional logger. If `nil`, a no-op logger is used.
    public init(
        validators: [any HTTPRequestValidator] = defaultValidators,
        keepAliveInterval: Duration? = .seconds(15),
        logger: Logger? = nil
    ) {
        if let interval = keepAliveInterval, interval > .zero {
            self.keepAliveInterval = interval
        } else {
            self.keepAliveInterval = nil
        }
        self.validation = StandardValidationPipeline(validators: validators)
        self.logger = logger ?? Logger(
            label: "mcp.transport.http.server.stateless",
            factory: { _ in SwiftLogNoOpLogHandler() }
        )

        let (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        self.incomingStream = stream
        self.incomingContinuation = continuation
    }

    deinit {
        for exchange in exchanges.values {
            exchange.outgoing.finish()
        }
        incomingContinuation.finish()
    }

    /// Replaced by ``init(validators:keepAliveInterval:logger:)``.
    @available(
        *, unavailable,
        message: "Use init(validators:keepAliveInterval:logger:); pass validators directly or omit validators: for defaults"
    )
    public init(
        validationPipeline: (any HTTPRequestValidationPipeline)?,
        logger: Logger? = nil
    ) {
        fatalError()
    }

    // MARK: - Transport Conformance

    /// Marks the transport started; it opens no socket, since the framework
    /// adapter delivers requests through ``handleRequest(_:)``.
    ///
    /// - Throws: ``MCPError/alreadyConnected`` when already connected, or
    ///   ``MCPError/connectionClosed`` after ``disconnect()``.
    public func connect() async throws {
        guard !terminated else {
            throw MCPError.connectionClosed
        }
        guard !started else {
            throw MCPError.alreadyConnected
        }
        started = true
        logger.debug("Stateless HTTP server transport started")
    }

    /// Stops the transport: ends every in-flight exchange and the incoming
    /// stream. Later requests still run validators and responders first; a
    /// rejection wins, and a request they let through gets 404. Calling it
    /// again, or before ``connect()``, leaves the transport stopped.
    public func disconnect() async {
        terminate()
    }

    /// Routes outgoing server messages to the HTTP exchange they belong to.
    ///
    /// Responses are matched by JSON-RPC ID. Notifications and requests
    /// related to an in-flight request (`options.relatedRequestID`) are
    /// delivered on that request's response stream; unrelated ones are
    /// dropped: there is no stream outside a request.
    ///
    /// - Parameters:
    ///   - data: The encoded message.
    ///   - options: The request the message belongs to. Headers are ignored.
    /// - Throws: ``MCPError/notConnected`` before ``connect()``,
    ///   ``MCPError/connectionClosed`` after ``disconnect()``, or
    ///   ``MCPError/internalError(_:)`` when sending a server-to-client request
    ///   whose client did not accept `text/event-stream` or when pending
    ///   server-to-client requests saturate the exchange's SSE output buffer.
    public func send(_ data: Data, options: TransportSendOptions) async throws {
        guard !terminated else {
            throw MCPError.connectionClosed
        }
        guard started else {
            throw MCPError.notConnected
        }

        // Fast path: single-pass top-level scan without DOM materialization or full JSONDecoder.
        if let scanned = TopLevelJSONScanner.scan(data) {
            if scanned.jsonrpcIs2_0 && !scanned.hasMethod && (scanned.hasResult || scanned.hasError) {
                if let id = scanned.id, let idRange = scanned.idValueRange {
                    guard let exchange = exchanges.removeValue(forKey: id) else {
                        logger.debug("No waiter for response", metadata: ["requestID": "\(LogRedaction.peerID(id))"])
                        return
                    }
                    let spliced = TopLevelJSONScanner.splice(
                        data, range: idRange, with: MCPJSON.encodeID(exchange.clientID))
                    let response: Data
                    if exchange.isSubscriptionStream {
                        guard let rewrittenSub = JSONRPCMessageFields.replacingSubscriptionID(
                            in: spliced, internalID: id, with: exchange.clientID)
                        else {
                            failUnrewritableResponse(exchange: exchange, internalID: id)
                            return
                        }
                        response = rewrittenSub
                    } else {
                        response = spliced
                    }
                    deliverResponse(response, errorCode: scanned.errorCode, to: exchange)
                    return
                } else if scanned.idIsNull && scanned.hasError && !scanned.hasResult {
                    logger.debug("Outgoing response without an id dropped")
                    return
                }
            } else if scanned.jsonrpcIs2_0, let method = scanned.method,
                !scanned.hasResult && !scanned.hasError && (!scanned.hasID || scanned.id != nil)
            {
                guard let related = options.relatedRequestID, let exchange = exchanges[related]
                else {
                    logger.debug(
                        "Message without an in-flight request dropped in stateless mode",
                        metadata: ["method": "\(LogRedaction.peerText(method))"]
                    )
                    return
                }
                let payload: Data
                if exchange.isSubscriptionStream {
                    guard let rewrittenSub = JSONRPCMessageFields.replacingSubscriptionID(
                        in: data, internalID: related, with: exchange.clientID)
                    else {
                        logger.error(
                            "Failed to rewrite outgoing subscription ID",
                            metadata: ["requestID": "\(LogRedaction.peerID(related))", "method": "\(LogRedaction.peerText(method))"])
                        return
                    }
                    payload = rewrittenSub
                } else {
                    payload = data
                }
                try deliverMessage(payload, isDroppable: !scanned.hasID, to: exchange)
                return
            }
        }

        guard let kind = JSONRPCMessageKind(data: data) else {
            logger.warning("Could not classify outgoing message for routing")
            return
        }

        switch kind {
        case .response(nil):
            // The server's -32600 for an answer it could not read, whose POST
            // was already answered.
            logger.debug("Outgoing response without an id dropped")
        case .response(let id?):
            // The server answers with the internal id the transport gave
            // the request.
            guard let exchange = exchanges.removeValue(forKey: id) else {
                logger.debug("No waiter for response", metadata: ["requestID": "\(LogRedaction.peerID(id))"])
                return
            }
            guard let rewritten = JSONRPCMessageFields.replacingIDReadingErrorCode(in: data, with: exchange.clientID)
            else {
                failUnrewritableResponse(exchange: exchange, internalID: id)
                return
            }
            let response: Data
            if exchange.isSubscriptionStream {
                guard let rewrittenSub = JSONRPCMessageFields.replacingSubscriptionID(
                    in: rewritten.data, internalID: id, with: exchange.clientID)
                else {
                    failUnrewritableResponse(exchange: exchange, internalID: id)
                    return
                }
                response = rewrittenSub
            } else {
                response = rewritten.data
            }
            deliverResponse(response, errorCode: rewritten.errorCode, to: exchange)

        case .notification(let method), .request(_, let method):
            guard let related = options.relatedRequestID, let exchange = exchanges[related]
            else {
                logger.debug(
                    "Message without an in-flight request dropped in stateless mode",
                    metadata: ["method": "\(LogRedaction.peerText(method))"]
                )
                return
            }
            // A subscriptions/listen stream is identified by the client's id.
            let payload: Data
            if exchange.isSubscriptionStream {
                guard let rewrittenSub = JSONRPCMessageFields.replacingSubscriptionID(
                    in: data, internalID: related, with: exchange.clientID)
                else {
                    logger.error(
                        "Failed to rewrite outgoing subscription ID",
                        metadata: ["requestID": "\(LogRedaction.peerID(related))", "method": "\(LogRedaction.peerText(method))"])
                    return
                }
                payload = rewrittenSub
            } else {
                payload = data
            }
            let isDroppable: Bool
            if case .request = kind {
                isDroppable = false
            } else {
                isDroppable = true
            }
            try deliverMessage(payload, isDroppable: isDroppable, to: exchange)

        case .invalid(let method, _, _):
            logger.warning("Invalid outgoing message dropped", metadata: ["method": "\(LogRedaction.peerText(method))"])
        case .invalidResponse:
            logger.warning("Invalid outgoing response dropped")
        }
    }

    private func failUnrewritableResponse(exchange: Exchange, internalID: ID) {
        logger.error("Failed to rewrite outgoing response ID", metadata: ["requestID": "\(LogRedaction.peerID(internalID))"])
        let error = MCPError.internalError("Response could not be rewritten for client ID")
        let fallback =
            (try? MCPJSON.makeEncoder().encode(AnyMethod.response(id: exchange.clientID, error: error)))
            ?? Data()
        deliverResponse(fallback, errorCode: error.code.rawValue, to: exchange)
    }

    /// Returns the stream of JSON-RPC messages that clients POST, each request
    /// carrying an internal id in place of the client's.
    ///
    /// Every call returns the same stream; iterate it from one task only. It
    /// finishes at ``disconnect()``.
    ///
    /// - Returns: A stream yielding incoming JSON-RPC message payloads.
    public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        incomingStream
    }

    // MARK: - HTTP Request Handler

    /// Handles an incoming HTTP request from the framework adapter.
    ///
    /// Only POST is supported:
    /// - **POST**: JSON-RPC messages (requests, notifications)
    /// - Other methods: a successful validator response, 304, 400 with an authentication
    ///   challenge, 401, 403, 405, 421, 500 or 503; otherwise 405
    ///
    /// The transport handles other requests while this one's validators
    /// suspend. After ``disconnect()``, validators and responders still run
    /// first, as on ``StatefulHTTPServerTransport``, so a rejected caller can't
    /// tell a stopped transport from a live one; a request they let through gets
    /// 404, also when the transport stops while they run. A POST that passes
    /// validation before ``connect()`` gets 503.
    ///
    /// - Parameter request: The incoming HTTP request from the framework adapter.
    /// - Returns: The HTTP response to write back to the client.
    public func handleRequest(_ request: HTTPRequest) async -> HTTPResponse {
        switch request.method.uppercased() {
        case "POST":
            return await handlePost(request)
        default:
            // Validators that answer a request themselves, such as
            // ProtectedResourceMetadataResponder for the resource metadata
            // document or ServerCardResponder (which also answers 304), run
            // for every method. Anything else is 405.
            let context = HTTPValidationContext(
                method: request.method.uppercased(), sessionID: nil,
                supportedProtocolVersions: Set(servedVersions))
            let response = await validation.validateInline(request, context: context)
            if let response, response.answersUnsupportedMethod {
                return response
            }
            guard !terminated else { return Self.terminatedResponse }
            return .error(
                statusCode: 405,
                .invalidRequest("Method Not Allowed"),
                headers: [HTTPHeaderName.allow: "POST"]
            )
        }
    }

    /// The answer to a request after ``disconnect()``.
    private static var terminatedResponse: HTTPResponse {
        .error(statusCode: 404, .invalidRequest("Not Found: Transport has been terminated"))
    }

    // MARK: - POST Handler

    private func handlePost(_ request: HTTPRequest) async -> HTTPResponse {
        // Parsers resolve duplicate member names differently (JSONSerialization
        // on Linux keeps the last, JSONDecoder the first). On clean JSON objects
        // with unique keys at the inspected levels, scan once directly without
        // JSONSerialization; otherwise normalize through JSONSerialization so
        // headers are checked against the exact values the server reads.
        let body = request.body
        var normalized: Data?
        var messageKind: JSONRPCMessageKind?
        var requestID: ID?
        var rejectedResponseID: ID?
        var scannedFields: JSONRPCMessageFields.RequestFields?
        var scannedIDRange: Range<Int>?

        if let body {
            let scanned = TopLevelJSONScanner.scan(body, inspectParams: true)
            if let scanned {
                if scanned.jsonrpcIs2_0, let method = scanned.method,
                    !scanned.hasResult && !scanned.hasError
                {
                    if let id = scanned.id, let idRange = scanned.idValueRange {
                        normalized = body
                        messageKind = .request(id: id, method: method)
                        scannedIDRange = idRange
                        scannedFields = JSONRPCMessageFields.RequestFields(
                            id: id,
                            method: method,
                            nameValue: MCPRequestHeaders.nameValue(
                                method: method,
                                name: scanned.paramsName,
                                uri: scanned.paramsURI,
                                taskID: scanned.paramsTaskID),
                            metaProtocolVersion: scanned.metaProtocolVersion)
                    } else if !scanned.hasID {
                        normalized = body
                        messageKind = .notification(method: method)
                        scannedFields = JSONRPCMessageFields.RequestFields(
                            id: nil,
                            method: method,
                            nameValue: MCPRequestHeaders.nameValue(
                                method: method,
                                name: scanned.paramsName,
                                uri: scanned.paramsURI,
                                taskID: scanned.paramsTaskID),
                            metaProtocolVersion: scanned.metaProtocolVersion)
                    }
                } else if scanned.jsonrpcIs2_0 && !scanned.hasMethod && (scanned.hasResult || scanned.hasError)
                    && (scanned.id != nil || (scanned.idIsNull && scanned.hasError && !scanned.hasResult))
                {
                    normalized = body
                    messageKind = .response(id: scanned.id)
                    scannedFields = JSONRPCMessageFields.RequestFields(
                        id: scanned.id,
                        method: nil,
                        nameValue: nil,
                        metaProtocolVersion: scanned.metaProtocolVersion)
                }
            }
            if messageKind == nil {
                if scanned != nil {
                    // `TopLevelJSONScanner.scan` already verified strict UTF-8, depth <= 512,
                    // and unique unescaped keys at the inspected levels, so classify directly
                    // without passing through `MCPJSON.jsonObject`.
                    normalized = body
                    messageKind = JSONRPCMessageKind(data: body)
                } else if let json = MCPJSON.jsonObject(with: body) {
                    normalized = try? JSONSerialization.data(
                        withJSONObject: json, options: [.withoutEscapingSlashes])
                    messageKind = normalized.flatMap(JSONRPCMessageKind.init(data:))
                } else if let probed = JSONRPCMessageKind(data: body) {
                    // Preserve `.invalid` diagnostics and `.invalidResponse` server hand-off
                    // above `MCPJSON.jsonObject`'s depth cap while still rejecting
                    // un-normalized `.request`, `.notification`, and `.response` bodies.
                    switch probed {
                    case .invalid, .invalidResponse:
                        normalized = body
                        messageKind = probed
                    case .request(let id, _):
                        // Echo a readable request id on error responses (JSON-RPC 2.0 §5)
                        // while leaving `normalized` and `messageKind` nil so the request
                        // is still rejected.
                        requestID = id
                    case .response(let id?):
                        // Record the answered id so any pending server-to-client request
                        // fails after validation instead of stalling, without forwarding
                        // raw un-normalized bytes that `Server` could resolve as `.success`.
                        rejectedResponseID = id
                    case .notification, .response(nil):
                        break
                    }
                }
            }
        }

        if let messageKind {
            switch messageKind {
            case .request(let id, _): requestID = id
            case .invalid(_, let id, _): requestID = id
            case .notification, .response, .invalidResponse: break
            }
        }

        // Validators see the versions the server serves, so a version it
        // does not serve gets -32022 listing those, here or in the server.
        let context = HTTPValidationContext(
            method: "POST",
            sessionID: nil,
            isInitializeRequest: messageKind?.isInitializeRequest ?? false,
            supportedProtocolVersions: Set(servedVersions)
        )

        let errorResponse = await validation.validateInline(request, context: context)
        // A validator's rejection wins, also after disconnect(): a rejected caller
        // learns nothing about the transport's state.
        if let errorResponse {
            return errorResponse.withRequestID(requestID)
        }
        // The transport may have stopped while the validators ran; nothing
        // below may reach the server then. The 404 echoes the id, as every
        // POST error does.
        guard !terminated else { return Self.terminatedResponse.withRequestID(requestID) }
        guard started else {
            return .error(statusCode: 503, .notConnected, id: requestID)
        }

        guard let body, !body.isEmpty else {
            return .error(statusCode: 400, .parseError("Empty request body"))
        }
        guard let normalized, let messageKind else {
            if let rejectedResponseID {
                // Notify the server with a minimal invalid-response envelope so any
                // pending server-to-client request fails immediately rather than stalling
                // or resolving as `.success` alongside a 400 refusal.
                let syntheticInvalid =
                    Data(#"{"id":"#.utf8) + MCPJSON.encodeID(rejectedResponseID) + Data(#","result":null}"#.utf8)
                incomingContinuation.yield(syntheticInvalid)
            }
            return .error(statusCode: 400, JSONRPCMessageKind.classificationError(for: body), id: requestID)
        }
        // Decode the request headers only when needed (`.invalid` and `.invalidResponse`
        // return before inspecting headers).
        func requestFields() -> JSONRPCMessageFields.RequestFields {
            scannedFields ?? JSONRPCMessageFields.requestFields(in: normalized)
        }

        switch messageKind {
        case .invalid(_, _, let reason):
            // JSON-RPC 2.0 §5: a request whose `id` or `jsonrpc` is invalid is
            // answered with -32600 before the headers are checked, not 202.
            //
            // A request that also has a `result` or an `error` that do not
            // read as a response gets -32600 too, instead of an exchange that
            // `Server` never answers. One that reads as a response is a
            // `.response`.
            return .error(statusCode: 400, .invalidRequest(reason), id: requestID)

        case .invalidResponse:
            // Validated like any POST, then given to the server so that the
            // request it names fails instead of waiting.
            incomingContinuation.yield(body)
            return .error(statusCode: 400, .invalidRequest(InvalidRequestReason.jsonrpc))

        case .notification(let method) where method == CancelledNotification.name:
            let fields = requestFields()
            if let mismatch = Self.standardHeaderError(request, fields: fields) {
                return .error(statusCode: 400, mismatch)
            }
            if let cancellation = cancellation(normalized, request: request) {
                incomingContinuation.yield(cancellation)
            } else {
                logger.debug("notifications/cancelled matches no request in flight; ignored")
            }
            return .accepted()

        case .notification, .response:
            let fields = requestFields()
            if let mismatch = Self.standardHeaderError(request, fields: fields) {
                return .error(statusCode: 400, mismatch)
            }
            // Forwarded as received unless the headers were checked against it.
            incomingContinuation.yield(Self.usesStandardHeaders(request) ? normalized : body)
            return .accepted()

        case .request(_, let method):
            guard let requestID else {
                return .error(statusCode: 400, .invalidRequest("Invalid JSON-RPC id"))
            }
            let fields = requestFields()
            if let mismatch = Self.standardHeaderError(request, fields: fields) {
                return .error(statusCode: 400, mismatch, id: requestID)
            }
            if let mismatch = Self.versionHeaderError(request, metaVersion: fields.metaProtocolVersion) {
                return .error(statusCode: 400, mismatch, id: requestID)
            }
            let isSubscriptionStream = method == OpenSubscriptionStream.name
            let acceptsSSE = HTTPMediaType.accepts(ContentType.sse, in: request)
            if isSubscriptionStream, !acceptsSSE {
                return .error(
                    statusCode: 406,
                    .invalidRequest("\(OpenSubscriptionStream.name) requires Accept: \(ContentType.sse)"),
                    id: requestID)
            }
            return await handleJSONRPCRequest(
                normalized,
                clientID: requestID,
                idValueRange: scannedIDRange,
                isSubscriptionStream: isSubscriptionStream,
                isStateless: request.statelessProtocolVersion != nil || !servesHandshake,
                acceptsSSE: acceptsSSE,
                request: request
            )
        }
    }

    /// Checks the `MCP-Protocol-Version` header against `params._meta` (SEP-2575).
    private static func versionHeaderError(_ request: HTTPRequest, metaVersion: String?) -> MCPError? {
        if let headerVersion = request.statelessProtocolVersion {
            guard let metaVersion else {
                return .invalidParams("Missing _meta field \"\(MetaKey.protocolVersion)\"")
            }
            guard metaVersion == headerVersion else {
                return .headerMismatch(
                    "\(HTTPHeaderName.protocolVersion) header \(headerVersion) does not match _meta version \(metaVersion)"
                )
            }
        } else if let metaVersion, !Version.handshake.contains(metaVersion) {
            let header = request.value(forHeader: HTTPHeaderName.protocolVersion) ?? "missing"
            return .headerMismatch(
                "\(HTTPHeaderName.protocolVersion) header (\(header)) does not match _meta version \(metaVersion)"
            )
        }
        return nil
    }

    /// Whether the request's protocol revision defines `Mcp-Method` and
    /// `Mcp-Name` (SEP-2243).
    private static func usesStandardHeaders(_ request: HTTPRequest) -> Bool {
        request.statelessProtocolVersion.map { Version.profile(for: $0).usesStandardHeaders } ?? false
    }

    /// Checks `Mcp-Method` and `Mcp-Name` against the body (SEP-2243).
    ///
    /// Applies to protocol revisions that define the headers. Values are
    /// case-sensitive; surrounding HTTP spaces and tabs are ignored.
    private static func standardHeaderError(
        _ request: HTTPRequest, fields: JSONRPCMessageFields.RequestFields
    ) -> MCPError? {
        guard usesStandardHeaders(request), let method = fields.method else { return nil }

        guard let rawMethod = request.value(forHeader: MCPRequestHeaders.method) else {
            return .headerMismatch("Missing \(MCPRequestHeaders.method) header")
        }
        guard let methodHeader = MCPRequestHeaders.literalValue(rawMethod) else {
            return .headerMismatch("\(MCPRequestHeaders.method) header has invalid characters")
        }
        // Single-valued: repeated on several field lines, or joined with
        // commas, which method names never contain (RFC 9110 §5.3).
        guard !request.isRepeated(MCPRequestHeaders.method) else {
            return .headerMismatch("\(MCPRequestHeaders.method) header appears more than once")
        }
        guard methodHeader.isExactly(method) else {
            return .headerMismatch(
                "\(MCPRequestHeaders.method) header \(methodHeader) does not match method \(method)")
        }

        guard let expected = fields.nameValue else { return nil }
        guard let raw = request.value(forHeader: MCPRequestHeaders.name) else {
            return .headerMismatch("Missing \(MCPRequestHeaders.name) header")
        }
        // A resource URI may contain commas: only separate lines count.
        guard !request.isRepeated(MCPRequestHeaders.name, valuesMayContainCommas: true) else {
            return .headerMismatch("\(MCPRequestHeaders.name) header appears more than once")
        }
        guard let decoded = MCPRequestHeaders.decode(raw) else {
            return .headerMismatch("\(MCPRequestHeaders.name) header has invalid characters or Base64")
        }
        guard decoded.isExactly(expected) else {
            return .headerMismatch("\(MCPRequestHeaders.name) header does not match the request")
        }
        return nil
    }

    private func handleJSONRPCRequest(
        _ body: Data,
        clientID: ID,
        idValueRange: Range<Int>?,
        isSubscriptionStream: Bool,
        isStateless: Bool,
        acceptsSSE: Bool,
        request: HTTPRequest
    ) async -> HTTPResponse {
        let internalID = ID.string("mcp-http-\(UUID().uuidString)")
        let rewritten: Data
        if let idValueRange {
            rewritten = TopLevelJSONScanner.splice(
                body, range: idValueRange, with: MCPJSON.encodeID(internalID))
        } else {
            guard let fallback = JSONRPCMessageFields.replacingID(in: body, with: internalID)
            else {
                return .error(statusCode: 400, .parseError("Invalid JSON-RPC message"), id: clientID)
            }
            rewritten = fallback
        }

        let channel = OutgoingChannel(
            capacity: Self.maximumBufferedMessages,
            byteCapacity: outgoingByteCapacity,
            keepAliveInterval: keepAliveInterval
        )
        exchanges[internalID] = Exchange(
            clientID: clientID,
            request: request,
            isSubscriptionStream: isSubscriptionStream,
            acceptsSSE: acceptsSSE,
            outgoing: channel)
        incomingContinuation.yield(rewritten)

        // The adapter cancels this task when the client goes away before the
        // response is decided: cancel the request, as for a closed SSE stream.
        return await withTaskCancellationHandler {
            await Self.respond(
                using: channel, clientID: clientID,
                isStateless: isStateless,
                onAbandon: { [weak self] in
                    Task { await self?.abandon(internalID) }
                })
        } onCancel: {
            Task { [weak self] in await self?.abandon(internalID) }
        }
    }

    private func logInitialDropIfNeeded(_ firstDrop: Bool, for exchange: Exchange) {
        guard firstDrop else { return }
        logger.warning(
            "Dropping buffered SSE notifications for slow stateless client",
            metadata: [
                "requestID": "\(MCPRequestHeaders.sanitized("\(exchange.clientID)"))",
                "capacity": "\(exchange.outgoing.capacity)",
                "byteCapacity": "\(exchange.outgoing.byteCapacity)",
            ]
        )
    }

    private func flushDropSummary(for exchange: Exchange) {
        let dropped = exchange.outgoing.takeDroppedCount()
        guard dropped > 1 else { return }
        logger.warning(
            "Dropped buffered SSE notifications for slow stateless client",
            metadata: [
                "requestID": "\(MCPRequestHeaders.sanitized("\(exchange.clientID)"))",
                "droppedCount": "\(dropped)",
                "capacity": "\(exchange.outgoing.capacity)",
                "byteCapacity": "\(exchange.outgoing.byteCapacity)",
            ]
        )
    }

    private func deliverMessage(_ payload: Data, isDroppable: Bool, to exchange: Exchange) throws {
        guard exchange.acceptsSSE else {
            if !isDroppable {
                logger.warning(
                    "Rejected outgoing server-to-client request: client does not accept SSE",
                    metadata: [
                        "requestID": "\(MCPRequestHeaders.sanitized("\(exchange.clientID)"))"
                    ]
                )
                throw MCPError.internalError(
                    "Cannot send server-to-client request: client does not accept text/event-stream")
            }
            logger.debug("Notification dropped: client does not accept SSE")
            return
        }
        switch exchange.outgoing.yieldMessage(payload, isDroppable: isDroppable) {
        case .accepted(let firstDrop):
            logInitialDropIfNeeded(firstDrop, for: exchange)
        case .rejectedBufferFull:
            logger.warning(
                "Rejected outgoing server-to-client request because stateless SSE buffer is full of pending requests",
                metadata: [
                    "requestID": "\(MCPRequestHeaders.sanitized("\(exchange.clientID)"))",
                    "capacity": "\(exchange.outgoing.capacity)",
                    "byteCapacity": "\(exchange.outgoing.byteCapacity)",
                ]
            )
            throw MCPError.internalError(
                "Stateless SSE output buffer is full of pending server-to-client requests")
        }
    }

    private func deliverResponse(_ response: Data, errorCode: Int?, to exchange: Exchange) {
        exchange.outgoing.yieldResponse(response, errorCode: errorCode)
        flushDropSummary(for: exchange)
    }

    /// Waits for the server's first message for one request and turns the
    /// channel into the HTTP response: JSON, 202 Accepted, 503, or an SSE
    /// stream once a notification arrives.
    ///
    /// Runs off the transport's actor so waiting and SSE draining do not
    /// contend with incoming request handling or retain the transport.
    private nonisolated static func respond(
        using channel: OutgoingChannel, clientID: ID,
        isStateless: Bool,
        onAbandon: @escaping @Sendable () -> Void
    ) async -> HTTPResponse {
        switch await channel.waitForDecision() {
        case .response(let data, let errorCode):
            return Self.jsonResponse(data, errorCode: errorCode, isStateless: isStateless)
        case .cancelled:
            return .accepted()
        case .closed:
            return .error(statusCode: 503, .connectionClosed, id: clientID)
        case .sse:
            channel.setOnCancel(onAbandon)
            let consumer = SSEConsumerGuard(channel)
            let sse = AsyncThrowingStream<Data, Swift.Error> {
                try await consumer.channel.nextSSEChunk()
            }
            return .stream(
                sse,
                headers: [
                    HTTPHeaderName.contentType: ContentType.sse,
                    HTTPHeaderName.cacheControl: "no-cache, no-transform",
                    HTTPHeaderName.connection: "keep-alive",
                ])
        }
    }

    /// Forgets a request whose client went away and cancels it in the
    /// server, so that long-lived handlers such as `subscriptions/listen` end.
    private func abandon(_ internalID: ID) {
        guard let exchange = exchanges.removeValue(forKey: internalID) else { return }
        exchange.outgoing.finish()
        flushDropSummary(for: exchange)
        let cancelled = CancelledNotification.message(
            .init(requestID: internalID, reason: "Client disconnected"))
        if let data = try? MCPJSON.makeEncoder().encode(cancelled) {
            incomingContinuation.yield(data)
        }
    }

    /// A client's `notifications/cancelled`, rewritten to the internal id of
    /// the request it cancels. The request ids of different clients overlap,
    /// so it must match exactly one request in flight with that id and the
    /// same `Authorization` header; without one there is no way to tell
    /// clients apart, and the notification is not honored. A request that
    /// is cancelled is forgotten and its HTTP response ends.
    private func cancellation(_ body: Data, request: HTTPRequest) -> Data? {
        guard let authorization = request.value(forHeader: HTTPHeaderName.authorization),
            let requestID = JSONRPCMessageKind.cancelledRequestID(in: body)
        else { return nil }
        let matches = exchanges.filter {
            $0.value.clientID == requestID
                && $0.value.request.value(forHeader: HTTPHeaderName.authorization) == authorization
        }
        guard matches.count == 1, let internalID = matches.first?.key,
            let exchange = exchanges.removeValue(forKey: internalID)
        else { return nil }
        exchange.outgoing.yieldCancelled()
        flushDropSummary(for: exchange)
        let cancelled = CancelledNotification.message(
            .init(requestID: internalID, reason: "Cancelled by the client"))
        return try? MCPJSON.makeEncoder().encode(cancelled)
    }

    /// A JSON response; errors on 2026-07-28 requests get their HTTP status.
    private static func jsonResponse(_ data: Data, errorCode: Int?, isStateless: Bool) -> HTTPResponse {
        var status = 200
        if let code = errorCode {
            if isStateless {
                status = JSONRPCErrorStatus.statusCode(for: code)
            } else if code == MCPError.unsupportedProtocolVersion(supported: []).code.rawValue {
                status = 400
            }
        }
        return .data(
            data, statusCode: status, headers: [HTTPHeaderName.contentType: ContentType.json])
    }

    // MARK: - HTTP Context

    /// Returns the HTTP request of the in-flight exchange with internal id `id`.
    ///
    /// ``Server`` puts it in ``Server/HandlerContext/httpRequest``.
    ///
    /// - Parameter id: The internal JSON-RPC ID the transport gave the request.
    /// - Returns: The HTTP request, or `nil` once the response is sent.
    public func httpRequest(for id: ID) async -> HTTPRequest? {
        exchanges[id]?.request
    }

    /// Renamed to ``httpRequest(for:)``.
    @available(*, unavailable, renamed: "httpRequest(for:)")
    public func httpRequestContext(for id: ID) -> HTTPRequest? {
        fatalError()
    }

    // MARK: - Termination

    private func terminate() {
        guard !terminated else { return }
        terminated = true

        logger.debug("Stateless HTTP server transport terminated")

        for exchange in exchanges.values {
            exchange.outgoing.finish()
            flushDropSummary(for: exchange)
        }
        exchanges.removeAll()

        incomingContinuation.finish()
    }
}

/// Reads and rewrites members of a single JSON-RPC message.
enum JSONRPCMessageFields {
    /// Decodes each member independently, so one malformed member does not
    /// hide the others.
    private struct Probe: Decodable {
        let id: ID?
        let method: String?
        let name: String?
        let uri: String?
        let taskId: String?
        let protocolVersion: String?
        let errorCode: Int?

        private enum Keys: String, CodingKey {
            case id, method, params, error, _meta, code, name, uri, taskId
            case protocolVersion = "io.modelcontextprotocol/protocolVersion"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            id = try? container.decodeIfPresent(ID.self, forKey: .id)
            method = try? container.decodeIfPresent(String.self, forKey: .method)
            let params = try? container.nestedContainer(keyedBy: Keys.self, forKey: .params)
            name = try? params?.decodeIfPresent(String.self, forKey: .name)
            uri = try? params?.decodeIfPresent(String.self, forKey: .uri)
            taskId = try? params?.decodeIfPresent(String.self, forKey: .taskId)
            let meta = try? params?.nestedContainer(keyedBy: Keys.self, forKey: ._meta)
            // An empty version is malformed, like one that is not a string:
            // read it as absent, so `Server` answers -32602 for both.
            let version = try? meta?.decodeIfPresent(String.self, forKey: .protocolVersion)
            protocolVersion = version?.isEmpty == true ? nil : version
            errorCode = try? container.nestedContainer(keyedBy: Keys.self, forKey: .error)
                .decodeIfPresent(Int.self, forKey: .code)
        }
    }

    private static func probe(_ data: Data) -> Probe? {
        try? JSONDecoder().decode(Probe.self, from: data)
    }

    /// The members of a request the transport reads, from one decode.
    struct RequestFields {
        var id: ID?
        var method: String?
        /// The `Mcp-Name` value: `params.name`, `params.uri` or
        /// `params.taskId` by method.
        var nameValue: String?
        var metaProtocolVersion: String?
    }

    /// The `id`, method, `Mcp-Name` value and `params._meta` protocol
    /// version of a message, from one decode.
    static func requestFields(in data: Data) -> RequestFields {
        let probe = probe(data)
        return RequestFields(
            id: probe?.id,
            method: probe?.method,
            nameValue: probe?.method.flatMap {
                MCPRequestHeaders.nameValue(
                    method: $0, name: probe?.name, uri: probe?.uri, taskID: probe?.taskId)
            },
            metaProtocolVersion: probe?.protocolVersion)
    }

    /// The message with its `id` replaced, and its `error.code` if it is an
    /// error response, from one parse.
    static func replacingIDReadingErrorCode(in data: Data, with id: ID) -> (data: Data, errorCode: Int?)? {
        guard var json = MCPJSON.jsonObject(with: data) else {
            return nil
        }
        let errorCode = (json["error"] as? [String: Any])?["code"] as? Int
        switch id {
        case .string(let string): json["id"] = string
        case .number(let number): json["id"] = number
        }
        guard let rewritten = try? JSONSerialization.data(withJSONObject: json, options: [.withoutEscapingSlashes])
        else { return nil }
        return (rewritten, errorCode)
    }

    /// The message with its `id` replaced.
    static func replacingID(in data: Data, with id: ID) -> Data? {
        guard var json = MCPJSON.jsonObject(with: data) else {
            return nil
        }
        switch id {
        case .string(let string): json["id"] = string
        case .number(let number): json["id"] = number
        }
        return try? JSONSerialization.data(withJSONObject: json, options: [.withoutEscapingSlashes])
    }

    /// The message with `_meta["io.modelcontextprotocol/subscriptionId"]` of
    /// its `params` or `result` replaced when it equals `internalID`.
    /// Returns `data` unchanged when `internalID` does not appear in `data` or
    /// does not match a subscription ID, or `nil` when `internalID` appears in
    /// `data` and the payload cannot be safely parsed or re-encoded.
    static func replacingSubscriptionID(in data: Data, internalID: ID, with id: ID) -> Data? {
        guard case .string(let internalString) = internalID,
            data.range(of: Data(internalString.utf8)) != nil
        else { return data }
        guard var json = MCPJSON.jsonObject(with: data) else { return nil }
        var changed = false
        for member in ["params", "result"] {
            guard var object = json[member] as? [String: Any],
                var meta = object["_meta"] as? [String: Any],
                (meta[MetaKey.subscriptionID] as? String).map(ID.string) == internalID
            else { continue }
            switch id {
            case .string(let string): meta[MetaKey.subscriptionID] = string
            case .number(let number): meta[MetaKey.subscriptionID] = number
            }
            object["_meta"] = meta
            json[member] = object
            changed = true
        }
        guard changed else { return data }
        return try? JSONSerialization.data(withJSONObject: json, options: [.withoutEscapingSlashes])
    }

    /// `error.code` of a response, if it is an error response.
    static func errorCode(in data: Data) -> Int? {
        probe(data)?.errorCode
    }
}
