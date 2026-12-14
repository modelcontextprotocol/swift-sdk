import Crypto
import Foundation
import Logging
import Synchronization

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// MARK: - Timeout Helpers

/// An implementation of the MCP Streamable HTTP transport protocol for clients.
///
/// This transport implements the [Streamable HTTP transport](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#streamable-http)
/// of the Model Context Protocol. On every POST it forwards caller-supplied
/// request headers from ``TransportSendOptions/headers``, such as the `Mcp-Method`,
/// `Mcp-Name`, and `Mcp-Param-*` headers that ``Client`` sets on stateless (2026-07-28) connections.
///
/// It supports:
/// - Sending JSON-RPC messages via HTTP POST requests
/// - Receiving responses via both direct JSON responses and SSE streams
/// - Session management using the `MCP-Session-Id` header
/// - Protocol version negotiation via `MCP-Protocol-Version` header
/// - Automatic reconnection for dropped SSE streams with resumability support
///
/// The transport supports two modes:
/// - Regular HTTP (`opensStandaloneStream: false`): Simple request/response pattern
/// - Streaming HTTP with SSE (`opensStandaloneStream: true`): Enables server-to-client
///   push after a handshake revision is known; no standalone GET is opened for stateless revisions.
///
/// ``disconnect()`` ends the connection at once. A transport dropped without
/// it is still released, and then stops its GET stream and invalidates its
/// URL sessions; a ``send(_:options:)`` still running keeps the transport
/// alive until it finishes or its task is cancelled.
///
/// It behaves the same on Apple platforms and Linux. Response bodies are read
/// in `Data` chunks as they arrive through a `URLSessionDataDelegate` (per-task
/// on Apple platforms, session-level on swift-corelibs-foundation).
///
/// The transport follows HTTP redirects of its POST and GET requests, the
/// same way on every platform, to `http` and `https` URLs. It doesn't follow
/// one to another scheme, to a loopback host from a remote host, from `https`
/// to `http`, or from a loopback host to `http` on a host that is not a
/// loopback host: the 3xx is then the response, and the request fails with
/// its ``HTTPStatusError``. A redirect to the same origin (scheme, host and
/// port) keeps the request's `Proxy-Authorization`, `Cookie` and
/// `Mcp-Session-Id`. With an authorizer, it gets the authorizer's headers for
/// its new URL, with a DPoP proof made for that URL (RFC 9449 §4.2), and no
/// `Authorization` when the authorizer has none for it, so a 401 there is a
/// challenge for the endpoint; without one, it keeps its `Authorization`. A
/// redirect to another origin carries none of these headers, and neither does
/// any later redirect of the request, one back to the first origin included;
/// no redirect carries the first request's `DPoP` (RFC 9110 §15.4). This
/// holds for those headers in the configuration's `httpAdditionalHeaders`
/// too. Cookies from the configuration's cookie storage are added by
/// URLSession for each URL. Other headers are kept. A 307 or 308 keeps the
/// method and body; a 303, and a 301 or 302 of a POST, make the request a
/// `GET` without a body. When the authorizer throws for a redirect, the
/// request fails with its error. With an authorizer, a 401 or 403 reached
/// through another origin isn't passed to it: the request fails with
/// ``OAuthAuthorizationError/protectedResourceMismatch``,
/// which names the URL the server redirected to. Configure that URL as the
/// endpoint.
///
/// An SSE line, or the data of one event, longer than `maximumMessageLength`
/// (16 MiB by default) ends its
/// stream with `internalError`. On a POST's stream the request fails and the
/// stream is not resumed; the GET stream reconnects after its backoff,
/// without `Last-Event-ID`, since a replay would repeat the event, which is
/// lost. A successful `application/json` response body over the same limit fails its
/// request with `internalError`, and is not read further. Peer-error bodies on
/// eligible 4xx responses must fit both this limit and a 1 MiB ceiling; larger
/// bodies fall back to the HTTP status error.
///
/// HTTP status, authorizer, and request-modifier failures are wrapped in
/// ``MCPError/transportError(_:)`` (cancellation passes through). `URLSession`
/// network failures remain unwrapped `URLError` values for caller retry policies.
///
/// ## Example Usage
///
/// ```swift
/// import MCP
///
/// // Create a streaming HTTP transport with bearer token authentication
/// let transport = HTTPClientTransport(
///     endpoint: URL(string: "https://api.example.com/mcp")!,
///     requestModifier: { request in
///         request.setValue("Bearer your-token-here", forHTTPHeaderField: "Authorization")
///     }
/// )
///
/// // Initialize the client with streaming transport
/// let client = Client(name: "MyApp", version: "1.0.0")
/// try await client.connect(transport: transport)
///
/// // The transport will automatically handle SSE events
/// // and deliver them through the client's notification handlers
/// ```
public actor HTTPClientTransport: Transport {
    /// The server endpoint URL to connect to
    public let endpoint: URL
    private let session: URLSession
    /// Idle timeout applied to long-lived streams (`subscriptions/listen` POSTs
    /// and SSE GETs): at least ``listenIdleTimeout``, while preserving any
    /// larger finite `timeoutIntervalForRequest` from the session configuration.
    private let effectiveListenIdleTimeout: TimeInterval
    /// The `Authorization`, `Proxy-Authorization`, `Cookie`, `Mcp-Session-Id`
    /// and `DPoP` headers of the configuration's `httpAdditionalHeaders`, which
    /// the transport sets on each request instead of the session, so that a
    /// redirect keeps them on the same origin only.
    private let configurationCredentials: [String: String]

    /// The session ID assigned by the server, used for maintaining state across requests
    public private(set) var sessionID: String?

    /// The explicitly configured or negotiated revision; `nil` until negotiation
    /// when no initial revision was passed. POST headers prefer the message's
    /// `_meta` version, then this value, then the latest handshake revision.
    public private(set) var protocolVersion: String?

    private let opensStandaloneStream: Bool
    private var streamingTask: Task<Void, Never>?
    /// Streams response bodies on swift-corelibs-foundation.
    let streamingSession: StreamingSession

    let maximumMessageLength: Int

    /// Logger instance for transport-related events
    public nonisolated let logger: Logger

    /// Maximum wait for a session ID after a handshake revision is known.
    /// Negative values clamp to zero; zero opens the standalone stream immediately.
    public let sessionIDWaitTimeout: Duration

    /// Replaced by ``sessionIDWaitTimeout``.
    @available(*, unavailable, message: "Use sessionIDWaitTimeout, a Duration")
    public var sseInitializationTimeout: TimeInterval { fatalError() }

    /// Optional closure that changes each request before it is sent.
    private let requestModifier: (@Sendable (inout URLRequest) async throws -> Void)?

    /// Optional OAuth 2.1 authorizer.
    private let authorizer: (any HTTPClientAuthorizer)?

    private var isConnected = false
    /// Whether the connection uses a stateless revision.
    private var isStateless = false
    private let messageStream: AsyncThrowingStream<Data, Swift.Error>
    private let messageContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation

    /// Ends the GET stream's wait for a session ID; replaced by each ``connect()``.
    private var sessionIDSignal = SessionIDSignal()

    /// The last event ID received from the server for SSE stream resumability
    private var lastEventID: String?

    /// The retry interval (in milliseconds) from the server's SSE `retry:` field,
    /// clamped to ``retryIntervalBounds``.
    private var retryInterval: Int = 3000  // Default 3000ms per SSE spec

    private struct InFlightPost {
        let generation: UInt64
        let task: Task<Void, Swift.Error>
    }

    /// Monotonic counter distinguishing successive POSTs that reuse the same JSON-RPC ID.
    private var inFlightPostGeneration: UInt64 = 0

    /// The POSTs of requests in flight, by JSON-RPC ID. Cancelled by
    /// ``disconnect()`` and by an outgoing `notifications/cancelled`.
    private var inFlightPosts: [ID: InFlightPost] = [:]
    /// The other POSTs in flight: notifications, and responses to server
    /// requests. Cancelled by ``disconnect()``.
    private var otherPosts: [UUID: Task<Void, Swift.Error>] = [:]

    /// The authorizer calls of requests in flight, by JSON-RPC ID. See
    /// ``authorizationEnd(of:)`` and ``authorizationDuration(of:since:)``.
    private var authorizations: [ID: Authorization] = [:]

    /// Clock source for timestamping authorization intervals (injectable in tests).
    private var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }

    private struct AuthorizationInterval {
        let start: ContinuousClock.Instant
        let end: ContinuousClock.Instant
    }

    private struct CompletedAuthorization {
        let lastEnded: ContinuousClock.Instant
        let intervals: [AuthorizationInterval]
    }

    /// Recently completed authorization records, retained after a POST finishes
    /// so ``authorizationEnd(of:)`` and ``authorizationDuration(of:since:)`` still
    /// report them (for example across `server/discover` fallback or
    /// multi-round-trip exchanges). Evicted oldest-first once
    /// ``maxCompletedAuthorizations`` entries are stored.
    private var completedAuthorizations: [ID: CompletedAuthorization] = [:]
    private var completedAuthorizationOrder: [ID] = []
    static let maxCompletedAuthorizations = 64

    private struct Authorization {
        /// Generation of the ``InFlightPost`` this record belongs to.
        var generation: UInt64
        /// Authorizer or `requestModifier` calls in progress for the request's POST.
        var active = 0
        /// When the last one ended.
        var lastEnded: ContinuousClock.Instant?
        /// Measured `[start, end]` intervals spent in authorization or `requestModifier` calls.
        var intervals: [AuthorizationInterval] = []
        /// Whether reaching ``HTTPClientTransport/maxAuthorizationIntervalsPerRequest``
        /// has already been logged for this request.
        var didLogIntervalCap = false
        /// Callers of ``HTTPClientTransport/authorizationEnd(of:)`` or
        /// ``HTTPClientTransport/authorizationDuration(of:since:)`` waiting for `active` to reach 0.
        var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []

        mutating func resumeWaiters() {
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.continuation.resume() }
        }
    }

    /// Requests passed to `cancelRequest(_:)` before their POST started,
    /// oldest first, at most ``maxCancelledBeforeSend``.
    private var cancelledBeforeSend: [ID] = []
    static let maxCancelledBeforeSend = 64

    /// The bounds applied to a server's SSE `retry:` value, in milliseconds.
    static let retryIntervalBounds = 10...60_000

    /// The longest wait before reconnecting the GET stream after repeated failures,
    /// in milliseconds.
    static let maxReconnectDelay = 60_000

    /// A server's SSE `retry:` value, clamped to ``retryIntervalBounds``.
    static func clampedRetryInterval(_ milliseconds: Int) -> Int {
        min(max(milliseconds, retryIntervalBounds.lowerBound), retryIntervalBounds.upperBound)
    }

    /// The wait before the next GET stream connection: the retry interval,
    /// doubled for each consecutive failure after the first, up to
    /// ``maxReconnectDelay``.
    static func reconnectDelay(retryInterval: Int, consecutiveFailures: Int) -> Int {
        guard consecutiveFailures > 1 else { return retryInterval }
        let doublings = min(consecutiveFailures - 1, 16)
        // Saturates: 60 s doubled 16 times is past a 32-bit `Int`.
        let (delay, overflow) = retryInterval.multipliedReportingOverflow(by: 1 << doublings)
        return overflow ? maxReconnectDelay : min(delay, maxReconnectDelay)
    }

    /// ``reconnectDelay(retryInterval:consecutiveFailures:)`` with equal
    /// jitter: from half the delay up to all of it, so that clients that lost
    /// a server together do not reconnect in lockstep. The first reconnect
    /// waits exactly the server's `retry:` interval.
    ///
    /// - Parameter randomUnit: A value in `0...1`; injected by tests.
    static func jitteredReconnectDelay(
        retryInterval: Int, consecutiveFailures: Int,
        randomUnit: () -> Double = { Double.random(in: 0.0...1.0) }
    ) -> Int {
        let delay = reconnectDelay(retryInterval: retryInterval, consecutiveFailures: consecutiveFailures)
        guard consecutiveFailures > 1 else { return delay }
        let rawUnit = randomUnit()
        let unit = rawUnit.isFinite ? min(max(rawUnit, 0.0), 1.0) : 1.0
        return Int(Double(delay) * (0.5 + 0.5 * unit))
    }

    /// The per-host connection limit of ``defaultConfiguration``.
    public static let defaultMaximumConnectionsPerHost = 64

    /// `URLSessionConfiguration.default`'s per-host limit on Apple platforms.
    static let platformDefaultMaximumConnectionsPerHost = 6

    /// The default URLSession configuration: `URLSessionConfiguration.default`
    /// with `httpMaximumConnectionsPerHost` raised to
    /// ``defaultMaximumConnectionsPerHost``, and with the URL cache turned off
    /// (`urlCache` is `nil` and `requestCachePolicy` is
    /// `reloadIgnoringLocalCacheData`).
    ///
    /// JSON-RPC responses are never cacheable, so the cache only costs the
    /// host app disk reads and writes in the shared on-disk cache. Cookies
    /// are left at the system defaults.
    ///
    /// Over HTTP/1.1 every request in flight holds a connection until its
    /// response ends, and the GET stream holds one more. A server-to-client
    /// request (sampling, elicitation, roots) arrives on such a stream, and
    /// the reply needs a connection of its own: with
    /// `URLSessionConfiguration.default` (6 per host on Apple platforms), five
    /// concurrent calls that each wait for a reply deadlock.
    public static var defaultConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = defaultMaximumConnectionsPerHost
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    /// Creates an HTTP client transport with an optional request modifier.
    ///
    /// Without `Client`, pass a handshake `protocolVersion` to open the standalone
    /// stream at `connect()`, or call `didNegotiate(protocolVersion:)` after reading
    /// the initialize response. Sending raw `initialize` does not negotiate the
    /// transport automatically.
    ///
    /// - Parameters:
    ///   - endpoint: The server URL to connect to
    ///   - configuration: URLSession configuration to use for HTTP requests. Defaults to
    ///     ``defaultConfiguration``. A custom configuration needs an
    ///     `httpMaximumConnectionsPerHost` above the number of concurrent requests plus one;
    ///     the transport logs a warning when it is at the platform default of 6 or lower.
    ///     The transport sets an `Authorization`, `Proxy-Authorization`, `Cookie`,
    ///     `Mcp-Session-Id` or `DPoP` of its `httpAdditionalHeaders` on each of its
    ///     requests that doesn't set that header itself, so a redirect treats them
    ///     as the request's own; `configuration` is not changed. The requests of
    ///     the authorizer, such as token requests, don't get them.
    ///     Long-lived streams (`subscriptions/listen` POSTs and SSE GET streams) use an
    ///     idle timeout of at least 3600 seconds—preserving larger finite
    ///     `timeoutIntervalForRequest` values, and falling back to 3600 seconds for
    ///     non-finite values—and can be overridden per request via `requestModifier`.
    ///   - maximumMessageLength: The most bytes an application/json response body, one SSE
    ///     line, or the data of one SSE event may hold. Defaults to 16 MiB. Pass `Int.max`
    ///     for no limit. Must be positive. About 12 MiB of binary content reaches 16 MiB
    ///     on the wire after base64 encoding. An oversized body or event fails with `internalError`.
    ///   - opensStandaloneStream: Whether to open a standalone SSE GET stream for server-initiated messages (default: true)
    ///   - sessionIDWaitTimeout: Maximum wait for a session ID once a handshake
    ///     revision is known. Defaults to 10 seconds; negative values clamp to zero.
    ///   - protocolVersion: Initial revision, or `nil` (the default) to wait for
    ///     negotiation before starting a standalone GET. An explicit handshake
    ///     revision starts the GET task in `connect()`; a stateless revision never does.
    ///   - authorizer: Optional ``HTTPClientAuthorizer`` for automatic token acquisition and retries.
    ///     With one, the transport requires `endpoint` to be `https`, or `http` on a
    ///     loopback host, without a fragment, and fails each request to another one with
    ///     ``MCPError/transportError(_:)`` wrapping
    ///     ``OAuthAuthorizationError/insecureEndpoint`` (or
    ///     ``OAuthAuthorizationError/invalidResourceURI`` for a fragment) before it
    ///     calls the authorizer. It checks the URL of each request again after the
    ///     `requestModifier`, before it asks the authorizer for headers. It asks again
    ///     for each redirect to the same origin, during the request: unlike the first
    ///     call, that time counts against ``Client/Configuration/discoveryTimeout``,
    ///     ``Client/Configuration/connectTimeout``, ``Client/Configuration/requestTimeout``,
    ///     and `RequestHandle.value(timeout:)`.
    ///   - requestModifier: Optional modifier (default `nil`), for example to add a
    ///     header or override `URLRequest.timeoutInterval` (including the 3600-second
    ///     minimum idle timeout applied to long-lived `subscriptions/listen` POSTs and
    ///     SSE GET streams). It runs after the transport's headers and before the authorizer's,
    ///     which it can't replace; the transport sets `Mcp-Session-Id` after it. An error
    ///     fails the request with ``MCPError/transportError(_:)``. Like the authorizer's
    ///     time, its time doesn't count against ``Client/Configuration/discoveryTimeout``,
    ///     ``Client/Configuration/connectTimeout``, ``Client/Configuration/requestTimeout``,
    ///     or `RequestHandle.value(timeout:)`, so it can wait for the user, for example to
    ///     unlock a Keychain item. A redirect
    ///     keeps the headers it adds, except `DPoP`, and `Authorization`,
    ///     `Proxy-Authorization`, `Cookie` and `Mcp-Session-Id` once it has gone to
    ///     another origin. With an authorizer, a redirect to the same origin has the
    ///     authorizer's `Authorization` for its URL, or none, instead of one the modifier
    ///     set.
    ///   - logger: Optional logger instance for transport events
    public init(
        endpoint: URL,
        configuration: URLSessionConfiguration = HTTPClientTransport.defaultConfiguration,
        maximumMessageLength: Int = 16 << 20,
        opensStandaloneStream: Bool = true,
        sessionIDWaitTimeout: Duration = .seconds(10),
        protocolVersion: String? = nil,
        authorizer: (any HTTPClientAuthorizer)? = nil,
        requestModifier: (@Sendable (inout URLRequest) async throws -> Void)? = nil,
        logger: Logger? = nil
    ) {
        if configuration.httpMaximumConnectionsPerHost <= Self.platformDefaultMaximumConnectionsPerHost {
            logger?.warning(
                "URLSessionConfiguration allows \(configuration.httpMaximumConnectionsPerHost) connections per host; concurrent requests that wait for a server-to-client reply can deadlock. Raise httpMaximumConnectionsPerHost, or use HTTPClientTransport.defaultConfiguration."
            )
        }
        let (configuration, credentials) = HTTPRedirect.separatingCredentials(of: configuration)
        self.init(
            endpoint: endpoint,
            session: URLSession(configuration: configuration),
            configurationCredentials: credentials,
            opensStandaloneStream: opensStandaloneStream,
            sessionIDWaitTimeout: sessionIDWaitTimeout,
            protocolVersion: protocolVersion,
            authorizer: authorizer,
            requestModifier: requestModifier,
            maximumMessageLength: maximumMessageLength,
            logger: logger
        )
    }

    /// Replaced by ``init(endpoint:configuration:maximumMessageLength:opensStandaloneStream:sessionIDWaitTimeout:protocolVersion:authorizer:requestModifier:logger:)``.
    @available(
        *, unavailable,
        message: "Use init(endpoint:configuration:maximumMessageLength:opensStandaloneStream:sessionIDWaitTimeout:protocolVersion:authorizer:requestModifier:logger:); sessionIDWaitTimeout is a Duration, and requestModifier changes an inout URLRequest"
    )
    public init(
        endpoint: URL,
        configuration: URLSessionConfiguration = HTTPClientTransport.defaultConfiguration,
        streaming: Bool = true,
        sseInitializationTimeout: TimeInterval = 10,
        protocolVersion: String = Version.latestHandshake,
        authorizer: (any HTTPClientAuthorizer)? = nil,
        requestModifier: (@Sendable (URLRequest) -> URLRequest)? = nil,
        logger: Logger? = nil
    ) {
        fatalError()
    }

    /// A transport on `session`. Its configuration's `httpAdditionalHeaders`
    /// are not separated: URLSession adds them to every request and redirect.
    /// The public initializer takes the credentials out first and passes them
    /// as `configurationCredentials`.
    internal init(
        endpoint: URL,
        session: URLSession,
        configurationCredentials: [String: String] = [:],
        opensStandaloneStream: Bool = false,
        sessionIDWaitTimeout: Duration = .seconds(10),
        protocolVersion: String? = nil,
        authorizer: (any HTTPClientAuthorizer)? = nil,
        requestModifier: (@Sendable (inout URLRequest) async throws -> Void)? = nil,
        maximumMessageLength: Int = 16 << 20,
        logger: Logger? = nil
    ) {
        precondition(maximumMessageLength > 0, "maximumMessageLength must be positive")
        self.maximumMessageLength = maximumMessageLength
        let logger =
            logger
            ?? Logger(
                label: "mcp.transport.http.client",
                factory: { _ in SwiftLogNoOpLogHandler() }
            )
        self.endpoint = endpoint
        self.session = session
        let configuredRequestTimeout = session.configuration.timeoutIntervalForRequest
        self.effectiveListenIdleTimeout =
            configuredRequestTimeout.isFinite
            ? max(Self.listenIdleTimeout, configuredRequestTimeout)
            : Self.listenIdleTimeout
        self.configurationCredentials = configurationCredentials
        self.streamingSession = StreamingSession(
            configuration: session.configuration,
            redirects: HTTPClientRedirects(authorize: Self.redirectAuthorization(authorizer), logger: logger))
        self.opensStandaloneStream = opensStandaloneStream
        self.sessionIDWaitTimeout = max(.zero, sessionIDWaitTimeout)
        self.protocolVersion = protocolVersion
        self.requestModifier = requestModifier
        self.authorizer = authorizer

        // Create message stream
        var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation!
        self.messageStream = AsyncThrowingStream { continuation = $0 }
        self.messageContinuation = continuation

        self.logger = logger
    }

    /// The wait of the GET stream for a session ID. It ends once: on a
    /// session ID, the timeout, ``disconnect()``, `useStatelessProtocol(_:)`,
    /// the cancellation of the waiting task, or the release of the transport.
    /// The transport owns it; the waiting task holds it, not the transport.
    private final class SessionIDSignal: Sendable {
        enum Outcome { case signalled, timedOut }

        private struct State {
            var ended = false
            var timedOut = false
            var waiter: CheckedContinuation<Void, Never>?
        }

        private let state = Mutex(State())

        /// Ends the wait, or a later one at once.
        func signal() { end(timedOut: false) }

        /// Waits for ``signal()`` for at most `timeout`.
        func wait(timeout: Duration) async -> Outcome {
            let timer = Task { [self] in
                // Clamped so a huge timeout, such as `.seconds(.max)`, can't overflow the clock.
                try await Task.sleep(for: AsyncSleeper.clamp(timeout))
                end(timedOut: true)
            }
            defer { timer.cancel() }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let waiting = state.withLock { state -> Bool in
                        guard !state.ended else { return false }
                        state.waiter = continuation
                        return true
                    }
                    if !waiting { continuation.resume() }
                }
            } onCancel: {
                signal()
            }
            return state.withLock { $0.timedOut ? .timedOut : .signalled }
        }

        private func end(timedOut: Bool) {
            let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
                guard !state.ended else { return nil }
                state.ended = true
                state.timedOut = timedOut
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume()
        }
    }

    /// A weak reference to the transport: the GET stream task holds the
    /// transport only while it uses it, so a transport dropped without
    /// ``disconnect()`` is released.
    ///
    /// `@unchecked Sendable`: a `weak` stored property must be `var` before
    /// Swift 6.2 (`weak let`, SE-0481), and this package supports Swift 6.1.
    /// `transport` is set once in `init`, and reading a weak reference is
    /// thread-safe.
    private final class WeakReference: @unchecked Sendable {
        weak var transport: HTTPClientTransport?
        init(_ transport: HTTPClientTransport) { self.transport = transport }
    }

    // Trigger the initial session ID signal when a session ID is established
    private func triggerInitialSessionIDSignal() {
        sessionIDSignal.signal()
        logger.debug("✓ Initial session ID signal triggered for SSE task")
    }

    /// Establishes connection with the transport.
    ///
    /// With `opensStandaloneStream` and an explicit handshake revision, this starts
    /// the standalone GET task. Otherwise it waits for `didNegotiate(protocolVersion:)`
    /// to report a handshake revision. It opens once the server has assigned a
    /// session ID, or after ``sessionIDWaitTimeout`` from that task's start. Call ``disconnect()`` to end the
    /// connection. A transport dropped without it is still released, and its
    /// GET stream stops then.
    ///
    /// - Throws: ``MCPError/alreadyConnected`` when the transport is already
    ///   connected, or ``MCPError/connectionClosed`` after ``disconnect()``:
    ///   the transport serves one connection; use a new one to reconnect.
    public func connect() async throws {
        guard !isConnected else {
            throw MCPError.alreadyConnected
        }
        // disconnect() finished the stream receive() returns.
        guard !streamingSession.lifetime.isInvalidated else {
            throw MCPError.connectionClosed
        }
        isConnected = true

        sessionIDSignal = SessionIDSignal()
        startStreamingIfNeeded()

        logger.debug("HTTP transport connected")
    }

    /// Whether session semantics remain possible. An unknown revision retains
    /// handshake POST/session behavior; standalone startup separately requires
    /// a known revision.
    private var usesSessions: Bool {
        !isStateless && (protocolVersion.map { Version.profile(for: $0).usesSessions } ?? true)
    }

    /// Starts the standalone GET stream task when `opensStandaloneStream` is enabled and the
    /// current protocol revision is known and uses sessions.
    private func startStreamingIfNeeded() {
        guard opensStandaloneStream, isConnected, protocolVersion != nil, usesSessions, streamingTask == nil else { return }
        // A stateless switch or an expired session ended the previous signal. With no
        // session ID yet, wait on a fresh one so sessionIDWaitTimeout applies again. No
        // listener waits on the old signal: streamingTask is nil.
        if sessionID == nil {
            sessionIDSignal = SessionIDSignal()
        }
        let reference = WeakReference(self)
        let signal = sessionIDSignal
        let timeout = sessionIDWaitTimeout
        let maximumMessageLength = maximumMessageLength
        let logger = logger
        streamingTask = Task {
            await HTTPClientTransport.listenForServerEvents(
                reference, sessionIDSignal: signal, timeout: timeout,
                maximumMessageLength: maximumMessageLength, logger: logger)
        }
    }

    deinit {
        // A send() in flight holds the transport, so only the GET stream
        // task can be running; a GET it is creating keeps the sessions
        // valid until the task exists.
        streamingTask?.cancel()
        sessionIDSignal.signal()
        messageContinuation.finish()
        if !streamingSession.lifetime.isInvalidated {
            streamingSession.invalidate(along: session)
        }
    }

    /// Disconnects from the transport.
    ///
    /// This ends the connection at once: it stops the GET stream, cancels
    /// the POSTs in flight, invalidates the URL sessions and finishes the
    /// stream ``receive()`` returns. The transport cannot connect again; use
    /// a new one to reconnect. Calling it again, or before ``connect()``,
    /// leaves the transport closed.
    public func disconnect() async {
        guard !streamingSession.lifetime.isInvalidated else { return }
        isConnected = false

        streamingTask?.cancel()
        streamingTask = nil

        // POSTs still in flight, including response streams waiting to
        // resume, end now instead of sleeping on a server-chosen delay.
        for post in inFlightPosts.values { post.task.cancel() }
        inFlightPosts.removeAll()
        // On Apple platforms a request keeps the sessions valid until its
        // response headers arrive, so end the other POSTs too.
        for task in otherPosts.values { task.cancel() }
        otherPosts.removeAll()
        cancelledBeforeSend.removeAll()
        for var auth in authorizations.values {
            auth.resumeWaiters()
        }
        authorizations.removeAll()
        completedAuthorizations.removeAll()
        completedAuthorizationOrder.removeAll()

        // A request that is creating its task keeps the sessions valid
        // until it has; later ones fail instead of trapping.
        streamingSession.invalidate(along: session)
        messageContinuation.finish()
        sessionIDSignal.signal()

        logger.debug("HTTP clienttransport disconnected")
    }

    /// Sends `version` in `MCP-Protocol-Version` from now on.
    ///
    /// At a revision without sessions (2026-07-28) the transport also drops
    /// its session ID and its GET stream, and stops resuming response
    /// streams. ``Client`` calls it after `initialize` and after
    /// `server/discover`. A handshake revision starts the standalone GET task
    /// when enabled and connected. Direct callers invoke this themselves unless
    /// they passed an explicit initial revision.
    ///
    /// - Parameter version: The negotiated protocol version.
    public func didNegotiate(protocolVersion version: String) async {
        if Version.profile(for: version).usesSessions {
            isStateless = false
            protocolVersion = version
            startStreamingIfNeeded()
        } else {
            useStatelessProtocol(version)
        }
    }

    /// Renamed to ``didNegotiate(protocolVersion:)``.
    @available(*, unavailable, renamed: "didNegotiate(protocolVersion:)")
    public func updateNegotiatedProtocolVersion(_ version: String) {
        fatalError()
    }

    /// Switches the transport to a stateless revision (2026-07-28 and later):
    /// no session ID and no standalone GET stream.
    func useStatelessProtocol(_ version: String) {
        protocolVersion = version
        isStateless = true
        sessionID = nil
        streamingTask?.cancel()
        streamingTask = nil
        sessionIDSignal.signal()
    }

    /// Sends data through an HTTP POST request.
    ///
    /// A request's POST, including the resumption of its response stream,
    /// runs until its response arrives, ``disconnect()`` is called, the
    /// client sends `notifications/cancelled` for it, or
    /// ``abandonRequest(_:)`` aborts it. Any other POST, such as a
    /// notification's, ends when its response arrives or at ``disconnect()``.
    ///
    /// `options.headers` are sent on the POST, such as the `Mcp-Method`,
    /// `Mcp-Name`, and `Mcp-Param-*` headers of a 2026-07-28 request
    /// (SEP-2243). A header named there replaces one the transport sets
    /// before it, such as `MCP-Protocol-Version`. Applied after
    /// it are the `requestModifier`, the authorizer's headers, and last
    /// `Mcp-Session-Id`, which the transport sets on a connection with a
    /// session. `options.relatedRequestID` is ignored: a client's messages
    /// need no stream of their own.
    ///
    /// - Parameters:
    ///   - data: The encoded message.
    ///   - options: The headers to send with the message.
    /// - Throws: ``MCPError/connectionClosed`` after ``disconnect()``;
    ///   ``MCPError/notConnected`` before ``connect()``; `CancellationError`
    ///   for a request abandoned before its POST started; otherwise the error
    ///   of the POST, such as ``MCPError/transportError(_:)`` with an
    ///   ``HTTPStatusError``.
    public func send(_ data: Data, options: TransportSendOptions) async throws {
        let headers = options.headers
        let message = OutgoingMessage(data)
        if let id = message.requestID {
            if let cancelled = cancelledBeforeSend.firstIndex(of: id) {
                cancelledBeforeSend.remove(at: cancelled)
                throw CancellationError()
            }
            // A second send with an id still in flight replaces the first, which
            // is cancelled so that its POST is not orphaned beyond the reach of
            // cancelRequest(_:) and disconnect().
            inFlightPostGeneration &+= 1
            let generation = inFlightPostGeneration
            if let superseded = inFlightPosts[id] {
                logger.warning(
                    "Cancelling superseded in-flight POST for duplicate request ID",
                    metadata: ["requestID": "\(id)"])
                superseded.task.cancel()
                var supersededAuth = authorizations.removeValue(forKey: id)
                supersededAuth?.resumeWaiters()
            }
            // The id starts a new exchange: the record of an earlier POST that used it
            // must not answer authorizationEnd(of:) while this one has none of its own.
            if completedAuthorizations.removeValue(forKey: id) != nil {
                completedAuthorizationOrder.removeAll { $0 == id }
            }
            let task = Task { try await self.post(message, headers: headers) }
            inFlightPosts[id] = InFlightPost(generation: generation, task: task)
            defer {
                // The first send's cleanup must not drop a superseding send's entry.
                if inFlightPosts[id]?.generation == generation {
                    inFlightPosts[id] = nil
                    var ended = authorizations.removeValue(forKey: id)
                    if let ended, let lastEnded = ended.lastEnded {
                        recordCompletedAuthorization(
                            CompletedAuthorization(lastEnded: lastEnded, intervals: ended.intervals),
                            for: id
                        )
                    }
                    ended?.resumeWaiters()
                }
            }
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            return
        }
        // The client ignores a cancelled request's response: stop reading
        // and resuming its stream.
        if let cancelled = message.cancelledRequestID {
            inFlightPosts[cancelled]?.task.cancel()
        }
        // In a task of its own, so that disconnect() can end it.
        let key = UUID()
        let task = Task { try await self.post(message, headers: headers) }
        otherPosts[key] = task
        defer { otherPosts[key] = nil }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// The idle timeout of long-lived server streams (`subscriptions/listen`
    /// POSTs and SSE GET streams). A server may send nothing for a long time
    /// on such a stream.
    static let listenIdleTimeout: TimeInterval = 3600

    /// Aborts the POST that carries request `id`, closing its response stream.
    ///
    /// When the request's POST has not started yet, the next
    /// ``send(_:options:)`` of that request throws `CancellationError`
    /// instead of posting it; the transport remembers the most recent such
    /// ids only.
    func cancelRequest(_ id: ID) {
        if let post = inFlightPosts[id] {
            post.task.cancel()
            return
        }
        guard !cancelledBeforeSend.contains(id) else { return }
        cancelledBeforeSend.append(id)
        if cancelledBeforeSend.count > Self.maxCancelledBeforeSend {
            cancelledBeforeSend.removeFirst()
        }
    }

    /// Aborts the POST that carries request `id`, closing its response stream.
    ///
    /// When the request's POST has not started yet, the next
    /// ``send(_:options:)`` of that request throws `CancellationError`
    /// instead of posting it; the transport remembers the most recent such
    /// ids only.
    ///
    /// - Parameter id: The JSON-RPC ID of the request.
    /// - Returns: `true` on a connection at a revision without sessions
    ///   (2026-07-28), where the server learns of the cancellation when the
    ///   client closes the request's POST. At a handshake revision a closed
    ///   POST cancels nothing, so it returns `false`, and ``Client`` sends
    ///   `notifications/cancelled`.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#cancellation
    @discardableResult
    public func abandonRequest(_ id: ID) async -> Bool {
        cancelRequest(id)
        return !usesSessions
    }

    /// Overrides the monotonic clock used to timestamp authorization intervals in tests.
    func setClock(_ clock: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.now = clock
    }

    /// Returns when the POST of request `id` last finished waiting on the
    /// authorizer or `requestModifier`, waiting while it does, for example for
    /// a user who signs in.
    ///
    /// ``Client`` does not count that time against
    /// ``Client/Configuration/discoveryTimeout``,
    /// ``Client/Configuration/connectTimeout``,
    /// ``Client/Configuration/requestTimeout``, or `RequestHandle.value(timeout:)`.
    ///
    /// - Parameter id: The JSON-RPC ID of the request.
    /// - Returns: When the last authorizer or `requestModifier` call for the
    ///   request's POST ended (retained for recently finished POSTs until
    ///   evicted or ``disconnect()`` is called), or `nil` when there was none.
    public func authorizationEnd(of id: ID) async -> ContinuousClock.Instant? {
        await waitForActiveAuthorization(of: id)
        return authorizations[id]?.lastEnded ?? completedAuthorizations[id]?.lastEnded
    }

    /// Waits for any in-flight authorization or `requestModifier` call on `id`
    /// and returns the total elapsed duration spent in authorization work for
    /// `id` at or after `start`.
    ///
    /// - Parameters:
    ///   - id: The JSON-RPC ID of the request.
    ///   - start: Only authorization time at or after this instant is counted.
    /// - Returns: The total authorization duration for `id` at or after `start`,
    ///   or `.zero` when none ran.
    public func authorizationDuration(of id: ID, since start: ContinuousClock.Instant) async -> Duration? {
        await waitForActiveAuthorization(of: id)
        let intervals = authorizations[id]?.intervals ?? completedAuthorizations[id]?.intervals ?? []
        var total = Duration.zero
        for interval in intervals where interval.end > start {
            let clampedStart = max(interval.start, start)
            if interval.end > clampedStart {
                total += interval.end - clampedStart
            }
        }
        return total
    }

    private func waitForActiveAuthorization(of id: ID) async {
        while !Task.isCancelled, authorizations[id]?.active ?? 0 > 0 {
            let waiter = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    guard !Task.isCancelled, authorizations[id]?.active ?? 0 > 0 else {
                        continuation.resume()
                        return
                    }
                    authorizations[id]?.waiters.append((waiter, continuation))
                }
            } onCancel: {
                Task { await self.stopWaitingForAuthorization(waiter, of: id) }
            }
        }
    }

    private func recordCompletedAuthorization(_ record: CompletedAuthorization, for id: ID) {
        guard !streamingSession.lifetime.isInvalidated else { return }
        if completedAuthorizations[id] != nil {
            completedAuthorizationOrder.removeAll { $0 == id }
        }
        completedAuthorizations[id] = record
        completedAuthorizationOrder.append(id)
        while completedAuthorizationOrder.count > Self.maxCompletedAuthorizations {
            let oldest = completedAuthorizationOrder.removeFirst()
            completedAuthorizations.removeValue(forKey: oldest)
        }
    }

    private func stopWaitingForAuthorization(_ waiter: UUID, of id: ID) {
        guard let index = authorizations[id]?.waiters.firstIndex(where: { $0.id == waiter }) else { return }
        authorizations[id]?.waiters.remove(at: index).continuation.resume()
    }

    /// The callers of ``authorizationEnd(of:)`` or ``authorizationDuration(of:since:)``
    /// waiting, for every request.
    var authorizationWaiterCount: Int {
        authorizations.values.reduce(0) { $0 + $1.waiters.count }
    }

    /// Maximum number of distinct non-zero authorization/modifier intervals
    /// stored per request so an untrusted server cannot grow
    /// `Authorization.intervals` unboundedly across repeated POST SSE resumptions.
    static let maxAuthorizationIntervalsPerRequest = 32

    /// Number of stored authorization intervals for `id` (for tests).
    func authorizationIntervalCount(for id: ID) -> Int {
        authorizations[id]?.intervals.count ?? completedAuthorizations[id]?.intervals.count ?? 0
    }

    private func beginAuthorization(for id: ID) -> (started: ContinuousClock.Instant, generation: UInt64)? {
        guard isConnected, !Task.isCancelled, authorizer != nil || requestModifier != nil else { return nil }
        let generation = inFlightPosts[id]?.generation ?? 0
        var state = authorizations[id] ?? Authorization(generation: generation)
        if state.generation != generation {
            state.resumeWaiters()
            state = Authorization(generation: generation)
        }
        state.active += 1
        authorizations[id] = state
        return (now(), generation)
    }

    private func endAuthorization(for id: ID, started: ContinuousClock.Instant, generation: UInt64) {
        let ended = max(started, now())
        if var state = authorizations[id], state.generation == generation {
            state.active -= 1
            state.lastEnded = ended
            if ended > started {
                if let last = state.intervals.last, started <= last.end {
                    state.intervals[state.intervals.count - 1] = AuthorizationInterval(
                        start: last.start, end: max(last.end, ended)
                    )
                } else if state.intervals.count < Self.maxAuthorizationIntervalsPerRequest {
                    state.intervals.append(AuthorizationInterval(start: started, end: ended))
                } else if !state.didLogIntervalCap {
                    state.didLogIntervalCap = true
                    logger.debug(
                        "Authorization interval cap reached for request",
                        metadata: [
                            "requestID": "\(id)",
                            "limit": "\(Self.maxAuthorizationIntervalsPerRequest)",
                        ]
                    )
                }
            }
            if state.active == 0 {
                state.resumeWaiters()
            }
            authorizations[id] = state
        }
    }

    /// Runs an authorizer or `requestModifier` call for the POST of `message`,
    /// recording its end timestamp and `[start, end]` interval for
    /// ``authorizationEnd(of:)`` and ``authorizationDuration(of:since:)``.
    private func authorizing<T: Sendable>(_ message: OutgoingMessage, _ body: () async throws -> T) async throws -> T {
        guard isConnected else {
            throw notConnectedError
        }
        try Task.checkCancellation()
        guard let id = message.requestID, let token = beginAuthorization(for: id) else {
            return try await body()
        }
        defer {
            endAuthorization(for: id, started: token.started, generation: token.generation)
        }
        return try await body()
    }

    /// Runs an authorizer or `requestModifier` call during a POST SSE resumption
    /// GET without holding a strong reference to the transport across the await.
    private static func authorizingEventStream<T: Sendable>(
        _ reference: WeakReference,
        requestID: ID?,
        _ body: () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        guard let requestID,
            let token = await reference.transport?.beginAuthorization(for: requestID)
        else {
            return try await body()
        }
        do {
            let result = try await body()
            await reference.transport?.endAuthorization(
                for: requestID, started: token.started, generation: token.generation)
            return result
        } catch {
            await reference.transport?.endAuthorization(
                for: requestID, started: token.started, generation: token.generation)
            throw error
        }
    }

    /// The error of a send while the transport is not connected:
    /// ``MCPError/connectionClosed`` after ``disconnect()``, ``MCPError/notConnected``
    /// before ``connect()``.
    private var notConnectedError: MCPError {
        streamingSession.lifetime.isInvalidated ? .connectionClosed : .notConnected
    }

    private func post(_ message: OutgoingMessage, headers: [String: String]) async throws {
        guard isConnected else {
            throw notConnectedError
        }
        try Task.checkCancellation()

        if let authorizer {
            try Self.requireAuthorizableEndpoint(endpoint)
            do {
                try await authorizing(message) {
                    try await authorizer.prepare(for: endpoint, session: session)
                }
            } catch {
                throw Self.authorizerError(error)
            }
        }

        var attempts = 0
        var retriedNonce = false
        let operationKey = message.operationKey
        // A stateless request names its version in `_meta`; the header must match.
        let version: String? = message.protocolVersion ?? protocolVersion ?? Version.latestHandshake

        while true {
            guard isConnected else {
                throw notConnectedError
            }
            try Task.checkCancellation()
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.addValue(
                "\(ContentType.json), \(ContentType.sse)",
                forHTTPHeaderField: HTTPHeaderName.accept
            )
            request.addValue(ContentType.json, forHTTPHeaderField: HTTPHeaderName.contentType)
            request.httpBody = message.data
            if message.method == OpenSubscriptionStream.name {
                request.timeoutInterval = effectiveListenIdleTimeout
            }

            if let version {
                request.addValue(version, forHTTPHeaderField: HTTPHeaderName.protocolVersion)
            }
            for (name, value) in headers {
                request.setValue(value, forHTTPHeaderField: name)
            }

            // The modifier sees the session ID current now ...
            setSessionHeader(on: &request)
            // Its time, such as a Keychain read that waits for the user, is
            // authorization time, as the authorizer's is.
            if let requestModifier {
                do {
                    try await authorizing(message) { try await requestModifier(&request) }
                } catch {
                    throw Self.authorizerError(error)
                }
            }
            if authorizer != nil {
                // The token goes where the request goes: the modifier may
                // have pointed it at another URL.
                try Self.requireAuthorizableEndpoint(request.url ?? endpoint)
                try await authorizing(message) { try await applyAuthorization(to: &request) }
            }

            // ... but the actor may have run other requests while this one
            // waited: disconnect() may have run, and a response or a 404 may
            // have replaced or dropped the session ID, or the connection may
            // have switched to a stateless revision. Read the state again now.
            guard isConnected else {
                throw notConnectedError
            }
            try Task.checkCancellation()
            setSessionHeader(on: &request)
            HTTPRedirect.addingCredentials(configurationCredentials, to: &request)
            // What the server answers about.
            let sentSessionID = request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)
            // The URL that answered, after the redirects, and what they did
            // with the credentials.
            var respondedURL: URL?
            var redirectChain = HTTPRedirectChain()
            do {
                let (body, response) = try await session.responseBody(for: request, streaming: streamingSession)
                if Task.isCancelled {
                    body.cancel()
                    throw CancellationError()
                }
                respondedURL = response.url
                redirectChain = body.redirectChain
                if let failure = redirectChain.failure {
                    // The authorizer's error stopped a redirect; the 3xx is not the answer.
                    body.cancel()
                    throw Self.authorizerError(failure)
                }
                await noteResponse(response, to: request)
                let effectiveSessionID = redirectChain.sentSessionID ?? sentSessionID
                try await processResponse(
                    response: response, body: body, request: message, sentSessionID: effectiveSessionID,
                    acceptSessionID: redirectChain.leftOrigin == nil)
                return
            } catch let authError as HTTPAuthenticationChallengeError {
                guard let authorizer else {
                    throw mapAuthenticationChallengeError(authError)
                }
                if let respondedURL, let error = Self.redirectedChallengeError(
                    sentTo: request.url ?? endpoint, answeredBy: respondedURL, chain: redirectChain)
                {
                    throw error
                }

                let challenge = HTTPAuthorizationChallenge(
                    statusCode: authError.statusCode, headers: authError.headers, endpoint: endpoint,
                    operationKey: operationKey,
                    sentAuthorization: redirectChain.sentAuthorization
                        ?? request.value(forHTTPHeaderField: HTTPHeaderName.authorization))
                guard isConnected else {
                    throw notConnectedError
                }
                try Task.checkCancellation()
                let handled: HTTPChallengeResult
                do {
                    handled = try await authorizing(message) {
                        try await authorizer.handleChallenge(challenge, session: session)
                    }
                } catch {
                    throw Self.authorizerError(error)
                }

                guard handled.shouldRetry else {
                    throw mapAuthenticationChallengeError(authError)
                }

                // RFC 9449 §9: the authorizer says whether the retry only
                // answers a DPoP nonce challenge, retried once per request.
                if handled.isDPoPNonceRetry {
                    if retriedNonce {
                        throw mapAuthenticationChallengeError(authError)
                    }
                    retriedNonce = true
                } else {
                    attempts += 1
                }

                if attempts < authorizer.maximumAuthorizationAttempts {
                    continue
                }

                throw mapAuthenticationChallengeError(authError)
            }
        }
    }

    private func processResponse(
        response: URLResponse, body: ResponseBody, request message: OutgoingMessage, sentSessionID: String?,
        acceptSessionID: Bool
    ) async throws {
        defer { body.cancel() }
        guard isConnected else {
            throw notConnectedError
        }
        try Task.checkCancellation()
        guard let httpResponse = response as? HTTPURLResponse else {
            throw MCPError.internalError("Invalid HTTP response")
        }

        let contentType = httpResponse.value(forHTTPHeaderField: HTTPHeaderName.contentType) ?? ""

        if let newSessionID = httpResponse.value(forHTTPHeaderField: HTTPHeaderName.sessionID) {
            if acceptSessionID, acceptsSessionID(inReplyTo: message) {
                let wasSessionIDNil = (self.sessionID == nil)
                self.sessionID = newSessionID
                if wasSessionIDNil {
                    triggerInitialSessionIDSignal()
                }
                logger.debug("Session ID received", metadata: ["sessionID": "\(newSessionID)"])
            } else if !acceptSessionID {
                logger.warning("Ignoring Mcp-Session-Id on a response redirected across origins")
            } else {
                logger.warning("Ignoring Mcp-Session-Id on a reply at a revision without sessions")
            }
        }

        if Self.mayCarryPeerError(httpResponse.statusCode), contentType.contains(ContentType.json) {
            let errorLimit = min(maximumMessageLength, 1 << 20)
            // errorLimit is at most 1 MiB, so the sentinel byte cannot overflow.
            if httpResponse.expectedContentLength <= Int64(errorLimit) {
                let errorBody = try await body.collect(limit: errorLimit + 1)
                try Task.checkCancellation()
                if errorBody.count <= errorLimit,
                    deliverErrorResponse(
                        errorBody, contentType: contentType, status: httpResponse.statusCode, request: message,
                        sentSessionID: sentSessionID)
                {
                    return
                }
            }
            body.cancel()
        }
        try Task.checkCancellation()
        try processHTTPResponse(httpResponse, sentSessionID: sentSessionID)
        guard case 200..<300 = httpResponse.statusCode else { return }

        if contentType.contains(ContentType.sse) {
            logger.trace("Received SSE response, processing in streaming task")
            // The response this stream owes, if the POST carried a request.
            let awaited = message.requestID
            var lastEventID: String?
            var retry: Int?
            var responded = false
            do {
                try await processSSE(
                    body, until: awaited,
                    onEventID: { lastEventID = $0.isEmpty ? nil : $0 },
                    onRetry: { retry = Self.clampedRetryInterval($0) },
                    onResponse: { if $0 == awaited { responded = true } })
            } catch where awaited != nil && lastEventID != nil && !Task.isCancelled && !Self.isOversizedEvent(error) {
                logger.debug("POST SSE stream failed before its response", metadata: ["error": "\(error)"])
            }
            if let awaited, !responded, !Task.isCancelled {
                try await resumeResponseStream(
                    after: lastEventID, retry: retry, awaiting: awaited, request: message)
            }
        } else if contentType.contains(ContentType.json) {
            // As on the SSE path, a body over the limit is not read whole:
            // the read stops past the limit, the request fails, and its
            // download is cancelled.
            guard httpResponse.expectedContentLength <= Int64(maximumMessageLength) else {
                body.cancel()
                throw MCPError.internalError(Self.sizeError(.jsonResponseBody, limit: maximumMessageLength))
            }
            let buffer = try await body.collect(limit: maximumMessageLength == .max ? .max : maximumMessageLength + 1)
            try Task.checkCancellation()
            guard buffer.count <= maximumMessageLength else {
                body.cancel()
                throw MCPError.internalError(Self.sizeError(.jsonResponseBody, limit: maximumMessageLength))
            }
            logger.trace("Received JSON response", metadata: ["size": "\(buffer.count)"])
            messageContinuation.yield(buffer)
        } else if httpResponse.statusCode != 202 || message.requestID != nil {
            // 202 Accepted has no body: how a server accepts a notification or a response.
            // A request is owed JSON or SSE.
            logger.warning("Unexpected content type: \(contentType)")
        }
    }

    /// Whether a reply to `message` may set the session ID. Revisions without
    /// sessions (2026-07-28) have no `Mcp-Session-Id`, so neither a
    /// connection switched to one nor a request whose effective revision has
    /// no sessions takes it. The reply to `server/discover` arrives before
    /// ``Client`` calls ``didNegotiate(protocolVersion:)``; discovery does not
    /// establish a session. `initialize` without a stateless
    /// `_meta` version is always a handshake request, so fallback from a
    /// transport configured with `2026-07-28` still records its session ID.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#backward-compatibility
    private func acceptsSessionID(inReplyTo message: OutgoingMessage) -> Bool {
        guard !isStateless else { return false }
        if message.method == Initialize.name, message.protocolVersion == nil { return true }
        return (message.protocolVersion ?? protocolVersion).map { Version.profile(for: $0).usesSessions } ?? true
    }

    /// Throws the error of a non-2xx reply to a POST that carried
    /// `sentSessionID` as its `Mcp-Session-Id`.
    private func processHTTPResponse(_ response: HTTPURLResponse, sentSessionID: String?) throws {
        switch response.statusCode {
        case 200..<300:
            return

        case 401:
            throw HTTPAuthenticationChallengeError(
                statusCode: response.statusCode,
                headers: responseHeaders(from: response)
            )

        case 403:
            throw HTTPAuthenticationChallengeError(
                statusCode: response.statusCode,
                headers: responseHeaders(from: response)
            )

        case 404 where sentSessionID != nil:
            sessionExpired(sentSessionID)
            throw statusError(response, isSessionExpired: true)

        default:
            throw statusError(response)
        }
    }

    /// The ``HTTPStatusError`` of `response`, as the transport throws it.
    private func statusError(_ response: HTTPURLResponse, isSessionExpired: Bool = false) -> MCPError {
        .transportError(
            HTTPStatusError(
                statusCode: response.statusCode, headers: responseHeaders(from: response),
                isSessionExpired: isSessionExpired))
    }

    /// Sets the authorizer's headers for the final URL and method of `request`.
    private func applyAuthorization(to request: inout URLRequest) async throws {
        guard let authorizer else { return }
        let headers: [String: String]
        do {
            headers = try await authorizer.authorizationHeaders(
                for: request.url ?? endpoint, method: request.httpMethod ?? "POST")
        } catch {
            throw Self.authorizerError(error)
        }
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
    }

    /// Sets `Mcp-Session-Id` to the current session ID, or removes it on a
    /// connection without one.
    private func setSessionHeader(on request: inout URLRequest) {
        request.setValue(isStateless ? nil : sessionID, forHTTPHeaderField: HTTPHeaderName.sessionID)
    }

    /// Shows the authorizer the headers of a response to `request`, for the
    /// URL that answered (a DPoP nonce belongs to its origin).
    private func noteResponse(_ response: URLResponse, to request: URLRequest) async {
        guard let authorizer, let response = response as? HTTPURLResponse else { return }
        await authorizer.didReceiveResponse(
            headers: responseHeaders(from: response), for: response.url ?? request.url ?? endpoint)
    }

    /// The error of a 401 or 403 from `answeredBy`, after redirects of the
    /// request to `sentTo` that `chain` describes, when the request reached
    /// it without credentials: on another origin, or after a hop through
    /// one. `nil` when every hop stayed on the origin. The authorizer is not
    /// asked: a token for the endpoint wouldn't reach that URL either.
    static func redirectedChallengeError(
        sentTo: URL, answeredBy: URL, chain: HTTPRedirectChain
    ) -> MCPError? {
        let leftOrigin = chain.leftOrigin
            ?? (DefaultOAuthMetadataDiscovery.haveSameOrigin(sentTo, answeredBy) ? nil : answeredBy)
        guard let leftOrigin else { return nil }
        let target = OAuthURLPolicy.redacted(leftOrigin)
        let detail =
            DefaultOAuthMetadataDiscovery.haveSameOrigin(leftOrigin, answeredBy)
            ? "The server redirected the request to \(target), on another origin, which gets no credentials; configure \(target) as the endpoint"
            : "The server redirected the request to \(target), on another origin, and from there to \(OAuthURLPolicy.redacted(answeredBy)), which it reached without credentials; configure the URL that answers without a redirect as the endpoint"
        return .transportError(
            OAuthAuthorizationError(
                code: .protectedResourceMismatch, detail: detail,
                expected: [OAuthURLPolicy.redacted(sentTo)], actual: [target]))
    }

    /// An error of the authorizer or the `requestModifier`, as the transport
    /// throws it: wrapped in ``MCPError/transportError(_:)``, except
    /// `CancellationError`, which is thrown as is.
    private static func authorizerError(_ error: Swift.Error) -> Swift.Error {
        error is CancellationError ? error : MCPError.transportError(error)
    }

    /// The headers of a redirect to the same origin: those a request to its
    /// target gets, after the same check of its URL.
    private static func redirectAuthorization(
        _ authorizer: (any HTTPClientAuthorizer)?
    ) -> HTTPClientRedirects.Authorize? {
        guard let authorizer else { return nil }
        return { @Sendable (url: URL, method: String) async throws -> [String: String] in
            try OAuthURLPolicy().validateHTTPSOrLoopback(url, context: "MCP endpoint")
            return try await authorizer.authorizationHeaders(for: url, method: method)
        }
    }

    /// Requires a URL whose requests an authorizer authorizes to be `https`,
    /// or `http` on a loopback host, without a fragment. The transport checks
    /// the endpoint before it calls the authorizer, and the final URL of each
    /// request after the `requestModifier`, before it asks for the token's
    /// headers, on the POST and the GET paths, so that neither an authorizer
    /// nor a modifier can send a token in the clear.
    ///
    /// - Throws: ``MCPError/transportError(_:)`` with
    ///   ``OAuthAuthorizationError/insecureEndpoint``, or with
    ///   ``OAuthAuthorizationError/invalidResourceURI`` for a fragment.
    private static func requireAuthorizableEndpoint(_ endpoint: URL) throws {
        do {
            try OAuthURLPolicy().validateHTTPSOrLoopback(endpoint, context: "MCP endpoint")
        } catch {
            throw authorizerError(error)
        }
    }

    private func mapAuthenticationChallengeError(_ error: HTTPAuthenticationChallengeError) -> MCPError {
        .transportError(HTTPStatusError(statusCode: error.statusCode, headers: error.headers))
    }

    private func responseHeaders(from response: HTTPURLResponse) -> [String: String] {
        Self.headers(of: response)
    }

    /// The headers of `response` whose names and values are strings.
    private static func headers(of response: HTTPURLResponse) -> [String: String] {
        var headers: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            guard let key = key as? String, let value = value as? String else { continue }
            headers[key] = value
        }
        return headers
    }

    /// Delivers the JSON-RPC error a non-2xx reply carries for the POSTed request.
    ///
    /// Servers at 2026-07-28 answer protocol errors with HTTP 4xx and a
    /// JSON-RPC body. Only an `error` whose ID is the request's ID is
    /// delivered: any other body (a `result`, a placeholder or foreign ID, a
    /// batch) leaves the request to fail with the status error. Returns
    /// `true` when the error was delivered. Callers check
    /// `mayCarryPeerError(_:)` first.
    private func deliverErrorResponse(
        _ body: Data, contentType: String, status: Int, request message: OutgoingMessage, sentSessionID: String?
    ) -> Bool {
        guard contentType.contains(ContentType.json),
            let requestID = message.requestID,
            let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            json["error"] is [String: Any], json["result"] == nil,
            JSONRPCMessageKind.extractID(from: json) == requestID
        else { return false }
        if status == 404 {
            sessionExpired(sentSessionID)
        }
        messageContinuation.yield(body)
        return true
    }

    /// Whether a JSON-RPC error on a reply with `status` is the peer's
    /// answer to the request: a 4xx other than 401 and 403 (authorization),
    /// 408 and 429. Those, and 5xx, report that the server could not answer
    /// (a server shutting down answers 503 with `connectionClosed`), so they
    /// fail the request with the status error even when the body has a
    /// JSON-RPC error for it.
    private static func mayCarryPeerError(_ status: Int) -> Bool {
        (400..<500).contains(status) && ![401, 403, 408, 429].contains(status)
    }

    /// Ends the session after a 404 to a POST that carried `sentSessionID`
    /// (2025-11-25 transports, session management): drops the session ID and
    /// stops the GET stream, which belonged to the session. Does nothing for
    /// a request without a session ID, or when another reply already dropped
    /// the session ID or a new session replaced it.
    private func sessionExpired(_ sentSessionID: String?) {
        guard let sentSessionID else { return }
        logger.warning("Session has expired")
        guard sessionID == sentSessionID else { return }
        sessionID = nil
        streamingTask?.cancel()
        streamingTask = nil
    }

    /// Returns the messages the server sends: responses and the messages of
    /// the POST and GET streams.
    ///
    /// Every call returns the same stream; iterate it from one task only. It
    /// finishes at ``disconnect()``.
    ///
    /// - Returns: A stream yielding incoming JSON-RPC message payloads from the server.
    public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        return messageStream
    }

    // MARK: - SSE

    /// What the GET stream loop reads from the transport before each step:
    /// `nil` once the transport is disconnected or serves a revision without
    /// sessions.
    private func listenState() -> (hasSessionID: Bool, retryInterval: Int)? {
        isConnected && usesSessions ? (sessionID != nil, retryInterval) : nil
    }

    /// The standalone GET stream loop. It holds `reference`'s transport only
    /// for one step (building the GET, reading its response's status, one
    /// event), never while it waits for a session ID, for the authorizer or
    /// the response headers, sleeps before reconnecting or waits for the
    /// next event, so a transport dropped without ``disconnect()`` is
    /// released; the loop then ends.
    private static func listenForServerEvents(
        _ reference: WeakReference, sessionIDSignal: SessionIDSignal, timeout: Duration,
        maximumMessageLength: Int, logger: Logger
    ) async {
        guard let initial = await reference.transport?.listenState() else { return }

        if !initial.hasSessionID {
            logger.debug("⏳ Waiting for session ID to be set (timeout: \(timeout))...")

            let startTime = Date()
            if await sessionIDSignal.wait(timeout: timeout) == .timedOut {
                logger.warning("⏱️ Timeout waiting for session ID (\(timeout)). SSE stream will proceed anyway.")
            } else if await reference.transport?.sessionID != nil {
                let elapsed = Date().timeIntervalSince(startTime)
                logger.debug("✓ Session ID received after \(Int(elapsed * 1000))ms, proceeding with SSE connection")
            }
        } else {
            logger.debug("✓ Session ID already available, proceeding with SSE connection immediately")
        }

        var isFirstAttempt = true
        var attemptCount = 0
        // Failed connections and streams that close without an event in a
        // row; each one after the first doubles the wait.
        var consecutiveFailures = 0
        var sessionExpired = false

        logger.debug("🔄 Starting SSE retry loop", metadata: [
            "isCancelled": "\(Task.isCancelled)"
        ])

        while !Task.isCancelled, let state = await reference.transport?.listenState() {
            attemptCount += 1
            logger.debug("🔄 SSE retry loop iteration", metadata: [
                "attempt": "\(attemptCount)",
                "isFirstAttempt": "\(isFirstAttempt)"
            ])

            do {
                if !isFirstAttempt {
                    let delayMs = jitteredReconnectDelay(
                        retryInterval: state.retryInterval, consecutiveFailures: consecutiveFailures)
                    logger.debug("⏳ Waiting before SSE reconnection", metadata: ["retryMs": "\(delayMs)"])
                    try await Task.sleep(for: .milliseconds(delayMs))
                    logger.debug("✓ Wait complete, reconnecting now")
                }
                isFirstAttempt = false

                logger.debug("📡 Calling connectToEventStream (attempt #\(attemptCount))")

                let receivedEvents = try await connectToEventStream(
                    reference, maximumMessageLength: maximumMessageLength, logger: logger)
                consecutiveFailures = receivedEvents ? 0 : consecutiveFailures + 1

                // `nil` once the transport is released or disconnected.
                // From the second consecutive failure the sleep is jittered: report the
                // upper bound, which is what `reconnectDelay` returns.
                let willRetryAfter = await reference.transport?.listenState().map {
                    let delay = reconnectDelay(
                        retryInterval: $0.retryInterval, consecutiveFailures: consecutiveFailures)
                    return consecutiveFailures > 1 ? "up to \(delay)ms" : "\(delay)ms"
                }
                logger.info("🔌 SSE stream closed gracefully, will reconnect", metadata: [
                    "attempt": "\(attemptCount)",
                    "willRetryAfter": "\(willRetryAfter ?? "none")"
                ])
            } catch {
                consecutiveFailures += 1
                if !Task.isCancelled {
                    logger.error("❌ SSE connection error (attempt #\(attemptCount)): \(error)")
                } else {
                    logger.debug("⏹️ SSE task cancelled")
                }
                // The stream belonged to the session the server ended.
                if case .transportError(let status as HTTPStatusError) = error as? MCPError, status.isSessionExpired {
                    sessionExpired = true
                    break
                }
            }

            logger.debug("🔄 End of retry loop iteration", metadata: [
                "isCancelled": "\(Task.isCancelled)"
            ])
        }

        // Why the loop ended. disconnect(), a 405 and the switch to a
        // stateless revision cancel it; so does the release of the transport.
        let reason =
            reference.transport == nil
            ? "released" : sessionExpired ? "sessionExpired" : Task.isCancelled ? "cancelled" : "disconnected"
        logger.debug("⏹️ SSE retry loop exited", metadata: [
            "reason": "\(reason)",
            "totalAttempts": "\(attemptCount)"
        ])
    }

    /// Opens the standalone GET stream and reads it until it ends, or until
    /// `reference`'s transport is released. Returns whether any event arrived.
    private static func connectToEventStream(
        _ reference: WeakReference, maximumMessageLength: Int, logger: Logger
    ) async throws -> Bool {
        guard let stream = try await openStandaloneStream(reference, logger: logger) else { return false }

        logger.debug("📥 Starting SSE event processing")
        var eventCount = 0
        do {
            for try await event in ChunkedServerSentEvents(body: stream, maximumMessageLength: maximumMessageLength) {
                eventCount += 1

                if Task.isCancelled {
                    logger.debug("⏹️ SSE processing cancelled", metadata: ["eventsProcessed": "\(eventCount)"])
                    break
                }

                guard await reference.transport?.receiveStandaloneEvent(event) != nil else {
                    logger.debug("⏹️ Transport released, closing the SSE stream")
                    stream.cancel()
                    break
                }
            }
        } catch is ServerSentEventParser.LineTooLong {
            // A resumption would replay the same event: the next connection
            // opens a fresh stream instead, and the event is lost.
            await reference.transport?.dropStandaloneResumePoint()
            throw MCPError.internalError(Self.sizeError(.sseLine, limit: maximumMessageLength))
        } catch is ServerSentEventParser.EventTooLong {
            await reference.transport?.dropStandaloneResumePoint()
            throw MCPError.internalError(Self.sizeError(.sseEventData, limit: maximumMessageLength))
        }

        logger.debug("✓ SSE event stream completed", metadata: ["eventsProcessed": "\(eventCount)"])
        return eventCount > 0
    }

    /// Opens the standalone GET stream: its body once the server accepted
    /// it, `nil` when the transport is not connected, serves a revision
    /// without sessions, or was released. It holds `reference`'s transport
    /// only while it reads or records state, not while it waits for the
    /// authorizer or the response headers.
    private static func openStandaloneStream(_ reference: WeakReference, logger: Logger) async throws -> ResponseBody? {
        guard let resumeFrom = await reference.transport?.standaloneStreamStart() else {
            logger.debug("⚠️ Skipping connectToEventStream - transport not connected")
            return nil
        }
        guard
            let reply = try await openEventStream(
                reference, lastEventID: resumeFrom.lastEventID, protocolVersion: resumeFrom.protocolVersion)
        else { return nil }
        guard try await reference.transport?.acceptStandaloneStream(reply) != nil else {
            logger.debug("⏹️ Transport released, closing the SSE stream")
            reply.stream.cancel()
            return nil
        }
        return reply.stream
    }

    /// Reads what the standalone GET stream resumes from: `nil` when the
    /// transport is not connected or serves a revision without sessions.
    private func standaloneStreamStart() -> (lastEventID: String?, protocolVersion: String?)? {
        guard isConnected && usesSessions else { return nil }

        if let lastEventID = lastEventID {
            logger.info("→ Resuming SSE stream with Last-Event-ID", metadata: ["lastEventID": "\(lastEventID)"])
        } else {
            logger.info("→ Connecting to SSE stream (no last event ID to resume from)")
        }
        return (lastEventID, protocolVersion)
    }

    /// Records the reply to the standalone GET: its session ID, or why the
    /// server refused the stream, which it throws. Cancels `reply.stream` and
    /// throws `CancellationError` if the transport disconnected, serves a
    /// revision without sessions, or the calling stream task was cancelled.
    func acceptStandaloneStream(_ reply: EventStreamReply) throws {
        // A cancelled stream task (replaced after a stateless round trip, or stopped)
        // must not touch the state of a newer stream.
        guard isConnected && usesSessions && !Task.isCancelled else {
            reply.stream.cancel()
            throw CancellationError()
        }
        guard reply.statusCode == 200 else {
            reply.stream.cancel()
            if reply.statusCode == 405 {
                self.streamingTask?.cancel()
            }
            // The session ID stays: the next request carries it, gets the
            // 404 the server must send for it, and reports the expiry to
            // its caller.
            if reply.statusCode == 404, reply.sentSessionID != nil {
                logger.warning("Session has expired")
                throw reply.statusError(isSessionExpired: true)
            }
            // The server no longer has the event to resume from: the next
            // connection opens a fresh stream instead of repeating the ID.
            if reply.statusCode == 400, lastEventID != nil {
                lastEventID = nil
            }
            throw reply.statusError()
        }

        if let newSessionID = reply.sessionID {
            if reply.acceptSessionID {
                let wasSessionIDNil = (self.sessionID == nil)
                self.sessionID = newSessionID
                if wasSessionIDNil {
                    triggerInitialSessionIDSignal()
                }
                logger.debug("Session ID received", metadata: ["sessionID": "\(newSessionID)"])
            } else {
                logger.warning("Ignoring Mcp-Session-Id on a GET stream redirected across origins")
            }
        }
    }

    /// Forgets the standalone stream's last event ID after an event too
    /// large to read, so that the next GET does not replay it.
    private func dropStandaloneResumePoint() {
        lastEventID = nil
    }

    /// Handles one event of the standalone GET stream, as ``processSSE(_:until:onEventID:onRetry:onResponse:)``
    /// does: records its ID and retry interval and yields its message.
    private func receiveStandaloneEvent(_ event: ServerSentEvent) {
        logger.trace(
            "SSE event received",
            metadata: [
                "type": "\(event.event ?? "message")",
                "id": "\(event.id ?? "none")",
            ]
        )

        // An empty `id` resets the last event ID.
        if let eventID = event.id {
            lastEventID = eventID.isEmpty ? nil : eventID
            logger.debug("Stored event ID for resumability", metadata: ["eventID": "\(eventID)"])
        }

        if let retry = event.retry {
            retryInterval = Self.clampedRetryInterval(retry)
            logger.debug("SSE retry interval updated", metadata: ["retryMs": "\(retry)"])
        }

        if !event.dataBytes.isEmpty {
            messageContinuation.yield(event.dataBytes)
        }
    }

    /// The reply to a GET for an SSE stream.
    struct EventStreamReply: Sendable {
        let stream: ResponseBody
        let statusCode: Int
        let headers: [String: String]
        /// The `Mcp-Session-Id` header.
        let sessionID: String?
        /// The `Mcp-Session-Id` the answered GET carried.
        let sentSessionID: String?
        /// Whether `sessionID` may update the transport's session (false after a cross-origin redirect).
        let acceptSessionID: Bool

        init(
            stream: ResponseBody,
            statusCode: Int,
            headers: [String: String],
            sessionID: String?,
            sentSessionID: String?,
            acceptSessionID: Bool = true
        ) {
            self.stream = stream
            self.statusCode = statusCode
            self.headers = headers
            self.sessionID = sessionID
            self.sentSessionID = sentSessionID
            self.acceptSessionID = acceptSessionID
        }

        /// The ``HTTPStatusError`` of the reply, as the transport throws it.
        func statusError(isSessionExpired: Bool = false) -> MCPError {
            .transportError(HTTPStatusError(statusCode: statusCode, headers: headers, isSessionExpired: isSessionExpired))
        }
    }

    /// What a GET for an SSE stream uses of the transport while it waits.
    private var eventStreamInputs: (
        endpoint: URL, session: URLSession, streamingSession: StreamingSession,
        authorizer: (any HTTPClientAuthorizer)?,
        requestModifier: (@Sendable (inout URLRequest) async throws -> Void)?
    ) {
        (endpoint, session, streamingSession, authorizer, requestModifier)
    }

    /// A GET for an SSE stream with the transport's current headers, before
    /// the `requestModifier` and the authorizer's headers.
    private func eventStreamBaseRequest(lastEventID: String?, protocolVersion: String?) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = effectiveListenIdleTimeout
        request.addValue(ContentType.sse, forHTTPHeaderField: HTTPHeaderName.accept)
        request.addValue("no-cache", forHTTPHeaderField: HTTPHeaderName.cacheControl)
        if let protocolVersion {
            request.addValue(protocolVersion, forHTTPHeaderField: HTTPHeaderName.protocolVersion)
        }
        setSessionHeader(on: &request)
        if let lastEventID {
            request.addValue(lastEventID, forHTTPHeaderField: HTTPHeaderName.lastEventID)
        }
        return request
    }

    /// `request` once the `requestModifier` and the authorizer are done with
    /// it: with the session ID current now.
    private func finishEventStreamRequest(_ request: URLRequest) throws -> URLRequest {
        // disconnect() may have run, and the session ID may have changed,
        // while the modifier and the authorizer were awaited.
        guard isConnected else {
            throw notConnectedError
        }
        var request = request
        setSessionHeader(on: &request)
        HTTPRedirect.addingCredentials(configurationCredentials, to: &request)
        return request
    }

    /// Sends a GET for an SSE stream, resuming after `lastEventID` when
    /// given. A 401 or 403 goes to the authorizer, as for a POST, and the
    /// GET is retried while it handles the challenge.
    ///
    /// It holds `reference`'s transport only while it builds each GET, not
    /// while it waits for the authorizer or the response headers, and
    /// returns `nil` when the transport was released.
    private static func openEventStream(
        _ reference: WeakReference,
        lastEventID: String?,
        protocolVersion: String?,
        requestID: ID? = nil
    ) async throws -> EventStreamReply? {
        guard let inputs = await reference.transport?.eventStreamInputs else { return nil }
        if let authorizer = inputs.authorizer {
            try Self.requireAuthorizableEndpoint(inputs.endpoint)
            do {
                try await Self.authorizingEventStream(reference, requestID: requestID) {
                    try await authorizer.prepare(for: inputs.endpoint, session: inputs.session)
                }
            } catch {
                throw Self.authorizerError(error)
            }
        }
        var attempts = 0
        var retriedNonce = false
        while true {
            guard
                var request = await reference.transport?.eventStreamBaseRequest(
                    lastEventID: lastEventID, protocolVersion: protocolVersion)
            else { return nil }
            if let requestModifier = inputs.requestModifier {
                do {
                    let unmodified = request
                    request = try await Self.authorizingEventStream(reference, requestID: requestID) {
                        var copy = unmodified
                        try await requestModifier(&copy)
                        return copy
                    }
                } catch {
                    throw Self.authorizerError(error)
                }
            }
            if let authorizer = inputs.authorizer {
                // The token goes where the request goes: the modifier may
                // have pointed it at another URL.
                let url = request.url ?? inputs.endpoint
                let method = request.httpMethod ?? "GET"
                try Self.requireAuthorizableEndpoint(url)
                do {
                    let headers = try await Self.authorizingEventStream(reference, requestID: requestID) {
                        try await authorizer.authorizationHeaders(for: url, method: method)
                    }
                    for (name, value) in headers {
                        request.setValue(value, forHTTPHeaderField: name)
                    }
                } catch {
                    throw Self.authorizerError(error)
                }
            }
            // Back on the transport: still connected, with which session ID?
            guard let request = try await reference.transport?.finishEventStreamRequest(request) else {
                return nil
            }
            let (stream, response) = try await inputs.session.responseBody(
                for: request, streaming: inputs.streamingSession)
            if let failure = stream.redirectChain.failure {
                // The authorizer's error stopped a redirect; the 3xx is not the answer.
                stream.cancel()
                throw Self.authorizerError(failure)
            }
            guard let httpResponse = response as? HTTPURLResponse else {
                stream.cancel()
                throw MCPError.internalError("Invalid HTTP response")
            }
            let headers = Self.headers(of: httpResponse)
            await inputs.authorizer?.didReceiveResponse(
                headers: headers, for: httpResponse.url ?? request.url ?? inputs.endpoint)
            guard let authorizer = inputs.authorizer, httpResponse.statusCode == 401 || httpResponse.statusCode == 403
            else {
                return EventStreamReply(
                    stream: stream, statusCode: httpResponse.statusCode, headers: headers,
                    sessionID: httpResponse.value(forHTTPHeaderField: HTTPHeaderName.sessionID),
                    sentSessionID: stream.redirectChain.sentSessionID
                        ?? request.value(forHTTPHeaderField: HTTPHeaderName.sessionID),
                    acceptSessionID: stream.redirectChain.leftOrigin == nil)
            }
            stream.cancel()
            if let respondedURL = httpResponse.url, let error = Self.redirectedChallengeError(
                sentTo: request.url ?? inputs.endpoint, answeredBy: respondedURL, chain: stream.redirectChain)
            {
                throw error
            }
            let failure = MCPError.transportError(
                HTTPStatusError(statusCode: httpResponse.statusCode, headers: headers))
            let challenge = HTTPAuthorizationChallenge(
                statusCode: httpResponse.statusCode, headers: headers, endpoint: inputs.endpoint,
                sentAuthorization: stream.redirectChain.sentAuthorization
                    ?? request.value(forHTTPHeaderField: HTTPHeaderName.authorization))
            let handled: HTTPChallengeResult
            do {
                handled = try await Self.authorizingEventStream(reference, requestID: requestID) {
                    try await authorizer.handleChallenge(challenge, session: inputs.session)
                }
            } catch {
                throw Self.authorizerError(error)
            }
            guard handled.shouldRetry else {
                throw failure
            }
            // RFC 9449 §9: a DPoP nonce retry is allowed once per GET, as for a POST.
            if handled.isDPoPNonceRetry {
                if retriedNonce {
                    throw failure
                }
                retriedNonce = true
            } else {
                attempts += 1
            }
            guard attempts < authorizer.maximumAuthorizationAttempts else {
                throw failure
            }
        }
    }

    /// The most GET resumptions of one POST stream in a row without a new
    /// message before its request fails.
    static let maxStreamResumptions = 10

    /// The most GET resumptions of one POST stream in total across a single
    /// request's lifetime, even when each resumption delivers new messages.
    static let maxTotalStreamResumptions = 1000

    /// The most distinct SSE event IDs retained for replay detection while
    /// resuming a POST response stream.
    static let maxSeenEventIDs = 2048

    /// Test override for ``maxTotalStreamResumptions``.
    private var maxTotalStreamResumptionsOverride: Int?

    /// Test override for ``maxSeenEventIDs``.
    private var maxSeenEventIDsOverride: Int?

    /// Overrides the total resumption cap and seen-event-ID bound in tests.
    func setResumptionLimits(maxTotal: Int? = nil, maxSeenEventIDs: Int? = nil) {
        self.maxTotalStreamResumptionsOverride = maxTotal
        self.maxSeenEventIDsOverride = maxSeenEventIDs
    }

    /// A bounded FIFO set of seen SSE event IDs.
    ///
    /// Event IDs are stored as fixed-size 32-byte SHA-256 digests so retained
    /// memory stays bounded regardless of event ID length. Lookup and insertion
    /// are O(1) amortized. When inserting a new element at capacity, the oldest
    /// retained element is evicted.
    struct BoundedEventIDSet: Sendable {
        let capacity: Int
        private var elements: Set<SHA256Digest> = []
        private var ring: [SHA256Digest] = []
        private var head = 0

        init(capacity: Int) {
            self.capacity = max(0, capacity)
        }

        var count: Int { elements.count }

        func contains(_ id: String) -> Bool {
            contains(digest: Self.digest(for: id))
        }

        func contains(digest: SHA256Digest) -> Bool {
            elements.contains(digest)
        }

        /// Inserts `id`, returning `true` if it was not already retained.
        @discardableResult
        mutating func insert(_ id: String) -> Bool {
            guard capacity > 0 else { return true }
            return insert(digest: Self.digest(for: id))
        }

        /// Inserts a precomputed `digest`, returning `true` if it was not already retained.
        @discardableResult
        mutating func insert(digest: SHA256Digest) -> Bool {
            guard capacity > 0 else { return true }
            guard elements.insert(digest).inserted else { return false }
            if ring.count < capacity {
                ring.append(digest)
            } else {
                let evicted = ring[head]
                elements.remove(evicted)
                ring[head] = digest
                head = (head + 1) % capacity
            }
            return true
        }

        static func digest(for id: String) -> SHA256Digest {
            if let digest = id.utf8.withContiguousStorageIfAvailable({ buffer in
                var hasher = SHA256()
                if !buffer.isEmpty {
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(buffer))
                }
                return hasher.finalize()
            }) {
                return digest
            }
            return SHA256.hash(data: Array(id.utf8))
        }
    }

    /// Resumes a POST stream that ended before its response (2025-11-25
    /// resumability, SEP-1699): a GET with the stream's own last event ID,
    /// repeated while the server closes the stream again. Without an event
    /// ID, when the server refuses the GET, or once the consecutive or total
    /// resumption cap is reached, the request fails with an error instead of
    /// waiting forever. Revisions without sessions (2026-07-28) have no
    /// resumability: the request fails at once.
    private func resumeResponseStream(
        after eventID: String?, retry: Int?, awaiting id: ID, request message: OutgoingMessage
    ) async throws {
        let requestData = message.data
        let version: String? = message.protocolVersion ?? protocolVersion ?? Version.latestHandshake
        guard !isStateless, version.map({ Version.profile(for: $0).usesSessions }) ?? true else {
            deliverStreamLoss(for: requestData, reason: "The server closed the response stream without a response")
            return
        }
        var lastEventID = eventID
        var lastEventIDDigest: SHA256Digest?
        var retry = retry
        var attempts = 0
        var totalAttempts = 0
        var refused = false
        let maxTotalResumptions = max(0, maxTotalStreamResumptionsOverride ?? Self.maxTotalStreamResumptions)
        let seenEventIDLimit = max(1, maxSeenEventIDsOverride ?? Self.maxSeenEventIDs)
        // The event IDs the client has seen: the points it resumed from and
        // those of the messages the resumed streams delivered. Bounded in
        // size so a misbehaving server cannot grow memory unboundedly.
        var seenEventIDs = BoundedEventIDSet(capacity: seenEventIDLimit)
        while let resumeFrom = lastEventID,
            attempts < Self.maxStreamResumptions,
            totalAttempts < maxTotalResumptions
        {
            guard isConnected, !Task.isCancelled else { return }
            attempts += 1
            totalAttempts += 1
            let resumeDigest = lastEventIDDigest ?? BoundedEventIDSet.digest(for: resumeFrom)
            lastEventIDDigest = resumeDigest
            seenEventIDs.insert(digest: resumeDigest)
            try await Task.sleep(for: .milliseconds(retry ?? retryInterval))
            guard isConnected, !Task.isCancelled else { return }
            logger.debug(
                "Resuming a response stream",
                metadata: [
                    "lastEventID": "\(resumeFrom)",
                    "attempt": "\(attempts)",
                    "totalAttempt": "\(totalAttempts)",
                ])

            let reply: EventStreamReply
            do {
                // Never `nil`: this call holds the transport.
                guard
                    let opened = try await Self.openEventStream(
                        WeakReference(self),
                        lastEventID: resumeFrom,
                        protocolVersion: version,
                        requestID: id
                    )
                else { return }
                reply = opened
            } catch where !Task.isCancelled && !(error is MCPError) && !(error is CancellationError) {
                // A dropped connection is when resuming matters. Refusals,
                // authorization failures and a closed transport are MCPErrors
                // and still fail the request.
                logger.debug("Resuming a response stream failed", metadata: ["error": "\(error)"])
                continue
            }
            guard reply.statusCode == 200 else {
                reply.stream.cancel()
                refused = true
                logger.warning(
                    "The server refused to resume a response stream",
                    metadata: ["status": "\(reply.statusCode)"])
                break
            }
            var responded = false
            var progressed = false
            do {
                try await processSSE(
                    reply.stream, until: id,
                    onEventID: {
                        let next = $0.isEmpty ? nil : $0
                        let sameAsPrevious: Bool =
                            switch (lastEventID, next) {
                            case (nil, nil): true
                            case (let a?, let b?): a.utf8.elementsEqual(b.utf8)
                            default: false
                            }
                        if !sameAsPrevious {
                            lastEventID = next
                            lastEventIDDigest = nil
                        }
                    },
                    onRetry: { retry = Self.clampedRetryInterval($0) },
                    onMessage: {
                        guard let current = lastEventID else { return }
                        let digest = lastEventIDDigest ?? BoundedEventIDSet.digest(for: current)
                        lastEventIDDigest = digest
                        if seenEventIDs.insert(digest: digest) { progressed = true }
                    },
                    onResponse: { if $0 == id { responded = true } })
            } catch {
                if Task.isCancelled { return }
                // The replay would fail the same way.
                if Self.isOversizedEvent(error) { throw error }
                logger.debug("Resumed response stream failed", metadata: ["error": "\(error)"])
            }
            if responded { return }
            // A server that polls (SEP-1699) closes streams that delivered
            // messages: only resumptions in a row without a new one count
            // against `maxStreamResumptions`, while `maxTotalStreamResumptions`
            // bounds the request's lifetime even under continuous progress.
            // A new event ID alone is no progress, as each resumption is
            // primed, and neither is a message under an event ID seen
            // before, which a server that ignores Last-Event-ID replays.
            if progressed { attempts = 0 }
        }
        // A cancelled read can end the last attempt's stream without an
        // error: a cancelled request or a closed transport is no loss.
        guard isConnected, !Task.isCancelled else { return }
        if !refused, lastEventID != nil, totalAttempts >= maxTotalResumptions {
            logger.warning(
                "Response stream total resumption limit reached",
                metadata: [
                    "requestID": "\(id)",
                    "totalAttempts": "\(totalAttempts)",
                    "maxTotalResumptions": "\(maxTotalResumptions)",
                ])
        }
        deliverStreamLoss(
            for: requestData,
            reason: eventID != nil
                ? "The response stream could not be resumed"
                : "The server closed the response stream without a response or an event ID to resume from")
    }

    /// Fails the request of a response stream that cannot be resumed.
    private func deliverStreamLoss(for requestData: Data, reason: String) {
        guard let request = try? JSONSerialization.jsonObject(with: requestData) as? [String: Any],
            let id = request["id"]
        else { return }
        let error: [String: Any] = [
            "jsonrpc": "2.0", "id": id,
            "error": ["code": MCPError.internalError(nil).code.rawValue, "message": reason],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: error) else { return }
        logger.warning("\(reason)")
        messageContinuation.yield(data)
    }

    private enum SizeLimitSubject: String {
        case sseLine = "SSE line"
        case sseEventData = "SSE event data"
        case jsonResponseBody = "JSON response body"

        var prefix: String { rawValue + " longer than " }
    }

    /// Formats a receive-limit error, preserving the default diagnostic.
    private static func sizeError(_ subject: SizeLimitSubject, limit: Int) -> String {
        subject.prefix + (limit == ServerSentEventParser.maxEventLength ? "16 MiB" : "\(limit) bytes")
    }

    /// A replay would repeat an oversized SSE event and fail again.
    static func isOversizedEvent(_ error: Swift.Error) -> Bool {
        guard case .internalError(let detail?) = error as? MCPError else { return false }
        return [SizeLimitSubject.sseLine, .sseEventData].contains { detail.hasPrefix($0.prefix) }
    }

    /// The ID of the request a server message answers: a response, or one
    /// whose `jsonrpc` is not `"2.0"`. `Client` fails the request an answer
    /// it cannot read names, so the stream that carried it is done either way.
    static func answeredRequestID(in data: Data) -> ID? {
        if let scanned = TopLevelJSONScanner.scan(data) {
            // Fast path for standard JSON-RPC responses without `method`.
            if !scanned.hasMethod {
                if let id = scanned.id, scanned.hasResult || scanned.hasError {
                    return id
                }
                return nil
            }
            // A clean request or notification with no `result` or `error` never answers a request.
            if scanned.method != nil && !scanned.hasResult && !scanned.hasError {
                return nil
            }
        }
        return switch JSONRPCMessageKind(data: data) {
        case .response(let id?), .invalidResponse(let id): id
        default: nil
        }
    }

    /// Reads SSE events and yields their messages. `onEventID` and
    /// `onRetry` see each event's `id` (empty when the event resets it) and
    /// `retry`, `onMessage` each message, `onResponse` the ID of each
    /// response. With `until`, reading
    /// stops once that response is delivered. Messages are only parsed for
    /// their ID when `until` or `onResponse` needs it. Returns whether any
    /// event arrived. A line or event over the configured limit throws
    /// `MCPError.internalError` with a limit-specific diagnostic.
    @discardableResult
    private func processSSE(
        _ stream: ResponseBody,
        until responseID: ID? = nil,
        onEventID: (String) -> Void = { _ in },
        onRetry: (Int) -> Void = { _ in },
        onMessage: () -> Void = {},
        onResponse: ((ID) -> Void)? = nil
    ) async throws -> Bool {
        logger.debug("📥 Starting SSE event processing")
        var eventCount = 0
        var hadDataEvent = false

        do {
            for try await event in ChunkedServerSentEvents(body: stream, maximumMessageLength: maximumMessageLength) {
                eventCount += 1

                if Task.isCancelled {
                    logger.debug("⏹️ SSE processing cancelled", metadata: ["eventsProcessed": "\(eventCount)"])
                    break
                }

                logger.trace(
                    "SSE event received",
                    metadata: [
                        "type": "\(event.event ?? "message")",
                        "id": "\(event.id ?? "none")",
                    ]
                )

                // An empty `id` resets the last event ID.
                if let eventID = event.id {
                    onEventID(eventID)
                    logger.debug("Stored event ID for resumability", metadata: ["eventID": "\(eventID)"])
                }

                if let retry = event.retry {
                    onRetry(retry)
                    logger.debug("SSE retry interval updated", metadata: ["retryMs": "\(retry)"])
                }

                if !event.dataBytes.isEmpty {
                    let data = event.dataBytes
                    hadDataEvent = true
                    onMessage()
                    var delivered: ID?
                    if responseID != nil || onResponse != nil,
                        let id = Self.answeredRequestID(in: data)
                    {
                        onResponse?(id)
                        delivered = id
                    }
                    messageContinuation.yield(data)
                    if let responseID, delivered == responseID {
                        stream.cancel()
                        break
                    }
                }
            }
        } catch is ServerSentEventParser.LineTooLong {
            throw MCPError.internalError(Self.sizeError(.sseLine, limit: maximumMessageLength))
        } catch is ServerSentEventParser.EventTooLong {
            throw MCPError.internalError(Self.sizeError(.sseEventData, limit: maximumMessageLength))
        }

        logger.debug("✓ SSE event stream completed", metadata: ["eventsProcessed": "\(eventCount)", "hadData": "\(hadDataEvent)"])
        return eventCount > 0
    }
}

/// The parts of an outgoing JSON-RPC message the transport reads, parsed
/// once per send.
struct OutgoingMessage: Sendable {
    let data: Data
    /// A request's ID, read like ``JSONRPCMessageKind`` IDs; `nil` for
    /// notifications, responses and batches.
    let requestID: ID?
    /// The method name, as sent.
    let method: String?
    /// The `Mcp-Name` value: `params.name`, `params.uri` or `params.taskId`
    /// by method.
    let nameValue: String?
    /// `params._meta["io.modelcontextprotocol/protocolVersion"]`.
    let protocolVersion: String?
    /// The `requestId` of a `notifications/cancelled` message.
    let cancelledRequestID: ID?

    /// The operation key for authorization step-up tracking: the trimmed method name,
    /// followed for `tools/call` by a space and the tool name.
    var operationKey: String? {
        guard let trimmed = method?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        else { return nil }
        if trimmed == CallTool.name,
            let toolName = nameValue?.trimmingCharacters(in: .whitespacesAndNewlines),
            !toolName.isEmpty
        {
            return "\(trimmed) \(toolName)"
        }
        return trimmed
    }

    init(_ data: Data) {
        self.data = data
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let method = json?["method"] as? String
        let params = json?["params"] as? [String: Any]
        self.method = method
        self.nameValue = method.flatMap {
            MCPRequestHeaders.nameValue(
                method: $0, name: params?["name"] as? String, uri: params?["uri"] as? String,
                taskID: params?["taskId"] as? String)
        }
        self.requestID = json.flatMap { json in
            json["method"] is String ? JSONRPCMessageKind.extractID(from: json) : nil
        }
        self.protocolVersion = (params?["_meta"] as? [String: Any])?[MetaKey.protocolVersion] as? String
        self.cancelledRequestID =
            method == CancelledNotification.name && json?["id"] == nil
            ? JSONRPCMessageKind.extractID(from: ["id": params?["requestId"] as Any]) : nil
    }
}
