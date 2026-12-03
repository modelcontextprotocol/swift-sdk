import Logging

import struct Foundation.Data

/// A transport that wraps another one and forwards every requirement to it.
///
/// Adopt it in a logging or metrics wrapper, and implement only what the wrapper changes:
///
/// ```swift
/// actor CountingTransport: TransportWrapper {
///     nonisolated let wrapped: any Transport
///     private(set) var sent = 0
///
///     init(_ wrapped: any Transport) { self.wrapped = wrapped }
///
///     func send(_ data: Data, options: TransportSendOptions) async throws {
///         sent += 1
///         try await wrapped.send(data, options: options)
///     }
/// }
/// ```
///
/// Everything else, including ``Transport/logger`` and every hook, forwards to ``wrapped``,
/// so the wrapped transport keeps its behavior: an ``HTTPClientTransport`` still learns the
/// negotiated version and closes the POST of a cancelled request, and a
/// ``StatelessHTTPServerTransport`` still serves each request on its own. Hooks added in
/// later 1.x releases forward too.
///
/// - Important: A method whose signature only nearly matches a requirement, such as
///   `didNegotiate(version:)` for ``Transport/didNegotiate(protocolVersion:)``, compiles
///   without a warning and is never called: the forwarding implementation stays in use.
///   Copy each signature from ``Transport``, `async` included: an override of
///   ``Transport/connect()``, ``Transport/disconnect()``, ``Transport/receive()`` or a hook
///   must be `async`, or a call with `await` on the concrete wrapper type reaches the
///   forwarding implementation and skips the override.
public protocol TransportWrapper: Transport {
    /// The transport this one forwards to.
    nonisolated var wrapped: any Transport { get }
}

extension TransportWrapper {
    /// The logger of ``wrapped``.
    public nonisolated var logger: Logger { wrapped.logger }

    /// Forwards to ``wrapped``.
    public func connect() async throws {
        try await wrapped.connect()
    }

    /// Forwards to ``wrapped``.
    public func disconnect() async {
        await wrapped.disconnect()
    }

    /// Forwards to ``wrapped``.
    public func send(_ data: Data, options: TransportSendOptions) async throws {
        try await wrapped.send(data, options: options)
    }

    /// Forwards to ``wrapped``.
    public func receive() async -> AsyncThrowingStream<Data, Swift.Error> {
        await wrapped.receive()
    }

    /// Forwards to ``wrapped``.
    public func didNegotiate(protocolVersion version: String) async {
        await wrapped.didNegotiate(protocolVersion: version)
    }

    /// Forwards to ``wrapped``.
    @discardableResult
    public func abandonRequest(_ id: ID) async -> Bool {
        await wrapped.abandonRequest(id)
    }

    /// Forwards to ``wrapped``.
    public func authorizationEnd(of id: ID) async -> ContinuousClock.Instant? {
        await wrapped.authorizationEnd(of: id)
    }

    /// Forwards to ``wrapped``.
    public func prepare(servingProtocolVersions versions: [String]) async {
        await wrapped.prepare(servingProtocolVersions: versions)
    }

    /// Whether ``wrapped`` is sessionless.
    public nonisolated var isSessionless: Bool { wrapped.isSessionless }

    /// Forwards to ``wrapped``.
    public func httpRequest(for id: ID) async -> HTTPRequest? {
        await wrapped.httpRequest(for: id)
    }
}
