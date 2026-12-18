import Logging

import struct Foundation.Data

/// A connection that carries JSON-RPC messages between a client and a server.
///
/// ``Client`` and ``Server`` hold their transport as `any Transport`. Each `Data` value a
/// transport sends or yields is one complete JSON-RPC message or batch, without framing.
///
/// ## Contract
///
/// - ``connect()`` throws ``MCPError/alreadyConnected`` when the transport is already connected,
///   and ``MCPError/connectionClosed`` after ``disconnect()``: a transport serves one connection.
///   Create a new one to connect again.
/// - ``disconnect()`` can be called any number of times, also before ``connect()``. It
///   finishes the stream that ``receive()`` returns.
/// - ``send(_:options:)`` throws ``MCPError/notConnected`` before ``connect()``, and
///   ``MCPError/connectionClosed`` after ``disconnect()`` or once the transport knows the peer
///   can no longer read.
/// - ``receive()`` returns the same stream on every call. Iterate it from one task only: two
///   concurrent iterators of an `AsyncThrowingStream` trap. ``Client`` and ``Server`` iterate
///   it themselves, so a wrapper that taps the stream iterates the wrapped transport's stream
///   and returns one of its own.
/// - The end of the stream, normally or with an error, means the peer sends nothing more:
///   ``Client`` stops reading and calls ``disconnect()``, and ``Server`` stops reading. A
///   transport may still send, as ``StdioTransport`` does after the end of its input.
///
/// ## Hooks
///
/// ``didNegotiate(protocolVersion:)``, ``abandonRequest(_:)``, ``authorizationEnd(of:)``,
/// ``authorizationDuration(of:since:)``, ``prepare(servingProtocolVersions:)``,
/// ``isSessionless`` and ``httpRequest(for:)`` have default implementations that do nothing.
/// ``Client`` and ``Server`` call them on every transport; implement the ones that apply to yours.
///
/// Implement a hook with the requirement's exact signature, `async` included. A synchronous
/// method also satisfies the requirement, but a call to it on the concrete type with `await`
/// resolves to the `async` default implementation instead, which does nothing.
///
/// A transport that wraps another one adopts ``TransportWrapper``, which forwards every
/// requirement and hook. A hook added in a later 1.x release is added to this protocol, to
/// its default implementations and to ``TransportWrapper``'s forwarding in the same release.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/transports
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/transports
public protocol Transport: Actor {
    /// The logger the transport, and the client or server using it, write to.
    nonisolated var logger: Logger { get }

    /// Opens the connection.
    ///
    /// - Throws: ``MCPError/alreadyConnected`` when the transport is already connected,
    ///   ``MCPError/connectionClosed`` after ``disconnect()``, or another error when the
    ///   connection cannot be opened.
    func connect() async throws

    /// Closes the connection and finishes the stream that ``receive()`` returns.
    ///
    /// It can be called any number of times, also before ``connect()``. Once it has run,
    /// the transport stays closed: ``connect()`` throws.
    func disconnect() async

    /// Sends one JSON-RPC message or batch.
    ///
    /// - Parameters:
    ///   - data: The encoded message, without framing.
    ///   - options: What the transport needs besides the bytes: the request the message
    ///     belongs to, and HTTP headers.
    /// - Throws: ``MCPError/notConnected`` before ``connect()``, ``MCPError/connectionClosed``
    ///   after ``disconnect()`` or once the transport knows the peer can no longer read, or
    ///   another error that stopped the send.
    func send(_ data: Data, options: TransportSendOptions) async throws

    /// Returns the stream of messages from the peer.
    ///
    /// Every call returns the same stream. Iterate it from one task only: two concurrent
    /// iterators of an `AsyncThrowingStream` trap. Each element is one JSON-RPC message or
    /// batch. The stream finishes when the peer sends nothing more: at ``disconnect()``, and,
    /// normally or with an error, when the peer closes its side or the connection fails.
    ///
    /// - Returns: The stream of raw JSON-RPC message payloads received from the peer.
    func receive() async -> AsyncThrowingStream<Data, Swift.Error>

    /// Tells the transport the protocol version of the connection.
    ///
    /// ``Client`` calls it once the version is known: after `initialize` at a handshake
    /// revision, and after `server/discover` at 2026-07-28. Read the version's
    /// ``Version/profile(for:)``, for example ``ProtocolProfile/usesSessions``, instead of
    /// comparing version strings. The default implementation does nothing.
    ///
    /// - Parameter version: The negotiated protocol version, such as `"2025-11-25"`.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle#version-negotiation
    func didNegotiate(protocolVersion version: String) async

    /// Stops the transport's work for request `id` without a message to the peer.
    ///
    /// ``Client`` calls it when a request is cancelled on a 2026-07-28 connection, and
    /// when `server/discover` times out. The default implementation does nothing and
    /// returns `false`.
    ///
    /// - Parameter id: The JSON-RPC ID of a request the client sent.
    /// - Returns: `true` when ending the request's exchange is how the peer learns of the
    ///   cancellation, as when Streamable HTTP closes the request's POST at 2026-07-28;
    ///   ``Client`` then sends no `notifications/cancelled`.
    @discardableResult
    func abandonRequest(_ id: ID) async -> Bool

    /// Returns when the transport's authorization work for request `id` last ended,
    /// waiting while it runs.
    ///
    /// ``Client`` doesn't count that time, for example an interactive sign-in, against
    /// ``Client/Configuration/discoveryTimeout``, ``Client/Configuration/connectTimeout``,
    /// ``Client/Configuration/requestTimeout``, or `RequestHandle.value(timeout:)`.
    /// The default implementation returns `nil`.
    ///
    /// - Parameter id: The JSON-RPC ID of a request the client sent.
    /// - Returns: The end of the last authorization step for the request, or `nil` when
    ///   there was none.
    func authorizationEnd(of id: ID) async -> ContinuousClock.Instant?

    /// Waits for any authorization in progress for request `id` to finish and
    /// returns the total elapsed duration spent authorizing `id` at or after
    /// `start`, or `nil` when the transport does not track authorization durations.
    ///
    /// ``Client`` prefers this hook over ``authorizationEnd(of:)`` when computing
    /// ``Client/Configuration/connectTimeout``, ``Client/Configuration/requestTimeout``,
    /// and `RequestHandle.value(timeout:)` deadlines so authorization time is excluded
    /// accurately across multi-step connections, multi-round-trip exchanges, and
    /// progress resets. (``Client/Configuration/discoveryTimeout`` uses
    /// ``authorizationEnd(of:)`` so the full discovery window restarts when
    /// authorization ends.) The default implementation returns `nil`.
    ///
    /// - Parameters:
    ///   - id: The JSON-RPC ID of a request the client sent.
    ///   - start: Only authorization time at or after this instant is counted.
    /// - Returns: The total duration spent authorizing `id` at or after `start`,
    ///   `.zero` when none ran, or `nil` when the transport does not track
    ///   authorization durations.
    func authorizationDuration(of id: ID, since start: ContinuousClock.Instant) async -> Duration?

    /// Tells the transport which protocol versions its server serves, newest first.
    ///
    /// ``Server`` calls it in ``Server/start(transport:)``,
    /// before ``connect()``. The default implementation does nothing.
    ///
    /// - Parameter versions: The server's `Server.Configuration.protocolVersions`.
    func prepare(servingProtocolVersions versions: [String]) async

    /// Whether messages share no connection or session, so that each handshake request
    /// stands alone, as behind ``StatelessHTTPServerTransport``.
    ///
    /// ``Server`` reads it without `await`, so it must not change during the transport's
    /// lifetime. The default implementation is `false`.
    nonisolated var isSessionless: Bool { get }

    /// Returns the HTTP request that carried request `id`, while that request is in flight.
    ///
    /// ``Server`` puts it in ``Server/HandlerContext/httpRequest`` for the request's
    /// handler. The default implementation returns `nil`.
    ///
    /// - Parameter id: The JSON-RPC ID of a request the transport received.
    /// - Returns: The HTTP request, or `nil` when the transport carries no HTTP or the
    ///   response has been sent.
    func httpRequest(for id: ID) async -> HTTPRequest?
}

extension Transport {
    /// Sends one JSON-RPC message or batch with no options.
    ///
    /// - Parameter data: The encoded message, without framing.
    /// - Throws: What ``send(_:options:)`` throws.
    public func send(_ data: Data) async throws {
        try await send(data, options: TransportSendOptions())
    }

    /// Does nothing.
    ///
    /// - Parameter version: The negotiated protocol version, ignored by this default implementation.
    public func didNegotiate(protocolVersion version: String) async {}

    /// Does nothing and returns `false`.
    ///
    /// - Parameter id: The JSON-RPC ID of the request, ignored by this default implementation.
    /// - Returns: Always `false`.
    @discardableResult
    public func abandonRequest(_ id: ID) async -> Bool { false }

    /// Returns `nil`.
    ///
    /// - Parameter id: The JSON-RPC ID of the request, ignored by this default implementation.
    /// - Returns: Always `nil`.
    public func authorizationEnd(of id: ID) async -> ContinuousClock.Instant? { nil }

    /// Returns `nil`.
    ///
    /// - Parameters:
    ///   - id: The JSON-RPC ID of the request, ignored by this default implementation.
    ///   - start: The lower bound instant, ignored by this default implementation.
    /// - Returns: Always `nil`.
    public func authorizationDuration(of id: ID, since start: ContinuousClock.Instant) async -> Duration? { nil }

    /// Does nothing.
    ///
    /// - Parameter versions: The server's supported protocol versions, ignored by this default
    ///   implementation.
    public func prepare(servingProtocolVersions versions: [String]) async {}

    /// Whether messages share no connection or session; `false` unless a transport says
    /// otherwise.
    public nonisolated var isSessionless: Bool { false }

    /// Returns `nil`.
    ///
    /// - Parameter id: The JSON-RPC ID of the request, ignored by this default implementation.
    /// - Returns: Always `nil`.
    public func httpRequest(for id: ID) async -> HTTPRequest? { nil }
}

// MARK: -

/// What a transport needs to know about a message besides its bytes.
public struct TransportSendOptions: Hashable, Sendable {
    /// The incoming request whose handler produced the message, such as a progress
    /// notification or a server-to-client request.
    ///
    /// Transports with a stream per request, such as the HTTP server transports, deliver the
    /// message on that request's stream. Other transports ignore it.
    public var relatedRequestID: ID?

    /// HTTP headers that belong to the message.
    ///
    /// At 2026-07-28 ``Client`` puts the `Mcp-Param-*` headers of a `tools/call` here
    /// (SEP-2243). A Streamable HTTP transport sends them on the message's POST, as
    /// ``HTTPClientTransport`` does; other transports ignore them. A server that serves
    /// 2026-07-28 answers a call without its headers with -32020
    /// (``MCPError/headerMismatch(_:)``).
    ///
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#custom-headers-from-tool-parameters
    public var headers: [String: String]

    /// Creates send options.
    ///
    /// - Parameters:
    ///   - relatedRequestID: The incoming request whose handler produced the message.
    ///   - headers: HTTP headers that belong to the message.
    public init(relatedRequestID: ID? = nil, headers: [String: String] = [:]) {
        self.relatedRequestID = relatedRequestID
        self.headers = headers
    }
}

/// Marker for built-in non-HTTP transports (`InMemoryTransport`, `StdioTransport`,
/// `NetworkTransport`) that ignore `TransportSendOptions.headers`.
///
/// Third-party transports and `TransportWrapper` adapters do not adopt this protocol,
/// so they continue receiving SEP-2243 request headers unchanged.
protocol HeaderlessTransport: Transport {}

extension Transport {
    /// Whether `Client` should populate SEP-2243 HTTP headers in `TransportSendOptions.headers`.
    nonisolated var consumesHTTPHeaders: Bool {
        !(self is any HeaderlessTransport)
    }
}
