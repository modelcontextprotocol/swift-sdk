#if HTTPClient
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
    /// Whether the session has ``defaultRequestIdleTimeout``, so that notification
    /// and response POSTs get ``notificationIdleTimeout``.
    private let limitsNotificationIdleTime: Bool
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

    /// Maximum wait for session initialization (`notifications/initialized` after `initialize`,
    /// or a session ID when `initialize` is not sent) once a handshake revision is known.
    /// With a positive timeout, a `POST notifications/initialized` already in flight completes
    /// through its response status before the standalone stream opens, and completing an
    /// `initialize` handshake waits up to this duration for the initial standalone GET request
    /// to be dispatched on the shared `URLSession` before `send` (and ``Client/connect(transport:)``)
    /// returns.
    /// Negative values clamp to zero; zero opens the standalone stream immediately without waiting.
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

    private enum HandshakeState {
        /// No `initialize` exchange has completed on this session.
        case none
        /// `initialize` succeeded; waiting for `notifications/initialized` to complete
        /// before opening the standalone GET stream.
        case awaitingInitialized
        /// `notifications/initialized` succeeded; the standalone GET stream may open.
        case initialized
    }

    private var handshakeState: HandshakeState = .none
    /// Monotonic counter incremented on each successful 2xx `initialize` result and handshake reset,
    /// ensuring a stale `notifications/initialized` reply cannot affect a newer handshake.
    private var handshakeGeneration: UInt64 = 0

    /// Ends the GET stream's wait for session initialization; replaced by each ``connect()``.
    private var sessionIDSignal = SessionIDSignal()
    /// Signal created when `handshakeState` enters `.awaitingInitialized` so an
    /// already-running GET loop waits for `notifications/initialized` before sending
    /// a newly assigned session ID.
    private var awaitingInitializedSignal: SessionIDSignal?
    /// Whether the current `awaitingInitializedSignal` already reached `sessionIDWaitTimeout`.
    private var awaitingInitializedTimedOut = false
    /// Tokens of `POST notifications/initialized` calls whose response status is still pending.
    private var nextInitializedInFlightToken: UInt64 = 0
    private var activeInitializedInFlightTokens: Set<UInt64> = []
    /// Signal active while `activeInitializedInFlightTokens` is non-empty.
    private var initializedInFlightSignal: SessionIDSignal?

    private struct PendingInitializeServerRequest: Sendable {
        let streamToken: UInt64
        let sessionID: String
    }

    /// Maximum number of mid-initialize server request IDs tracked simultaneously.
    private static let maxPendingInitializeServerRequests = 64

    /// Monotonic counter identifying each candidate `POST initialize` SSE stream
    /// so cleanup only removes server request mappings recorded by that stream.
    private var nextInitializeSSEStreamToken: UInt64 = 0
    /// Maps server-to-client request IDs yielded on an in-flight `POST initialize`
    /// SSE stream to its pending `Mcp-Session-Id` so client reply POSTs carry that
    /// session ID before `InitializeResult` commits `sessionID`.
    private var pendingInitializeServerRequests: [ID: PendingInitializeServerRequest] = [:]
    private var pendingInitializeServerRequestOrder: [ID] = []

    /// Generation of the current `streamingTask`, whether it exited on its own, whether
    /// it has dispatched a standalone GET, whether an accepted 200 stream is currently open,
    /// and the `(handshakeGeneration, sessionID)` accepted by its active same-origin 200 stream.
    private(set) var standaloneStreamGeneration: UInt64 = 0
    private var standaloneStreamExited = false
    private var standaloneStreamHasDispatchedGET = false
    private var standaloneStreamOpen = false
    private var acceptedStandaloneStreamBinding: (handshakeGeneration: UInt64, sessionID: String?)?
    /// Signalled once the current `standaloneStreamGeneration`'s initial GET request
    /// has been dispatched (`URLSessionDataTask.resume()`), or fails/exits before
    /// dispatching, so `POST notifications/initialized` can wait for the standalone
    /// GET task to schedule, run `requestModifier`/authorization, and submit its
    /// request to the shared `URLSession` before returning. Waiting for dispatch
    /// rather than response headers avoids stalling on Darwin `CFNetwork`, which
    /// buffers `didReceive response:` until the first body byte arrives for
    /// unprimed `text/event-stream` responses.
    private var standaloneStreamDispatchedSignal: SessionIDSignal?
    /// The JSON-RPC request ID of the active `initialize` handshake so initial
    /// standalone GET `authorizer` and `requestModifier` intervals awaited during
    /// `POST notifications/initialized` are excluded from `Client.connectTimeout`.
    private var handshakeAuthRequestID: ID?

    /// Internal sleep seam for deterministic timeout and reconnect-backoff tests.
    var sleeper: AsyncSleeper = .live

    func setSleeper(_ sleeper: AsyncSleeper) {
        self.sleeper = sleeper
    }

    /// Internal hook invoked right after a request POST finishes and before
    /// `send(_:options:)` runs its `inFlightPosts` cleanup `defer`, for
    /// deterministically testing actor interleavings.
    private var beforeInFlightPostCleanup: (@Sendable (ID) async -> Void)?

    func setBeforeInFlightPostCleanup(_ hook: (@Sendable (ID) async -> Void)?) {
        beforeInFlightPostCleanup = hook
    }

    /// Whether `id` still has an active entry in `inFlightPosts` (for tests).
    func hasInFlightPost(for id: ID) -> Bool {
        inFlightPosts[id] != nil
    }

    /// Number of standalone-stream waiters currently suspended on `initializedInFlightSignal`.
    var initializedInFlightWaitingCount: Int {
        initializedInFlightSignal?.waitingCount ?? 0
    }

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
    /// ``defaultMaximumConnectionsPerHost``, `timeoutIntervalForRequest` raised
    /// to 3600 seconds, and with the URL cache turned off (`urlCache` is `nil`
    /// and `requestCachePolicy` is `reloadIgnoringLocalCacheData`).
    ///
    /// A server may send nothing until a tool finishes. With the system's
    /// 60-second idle timeout, a slower call fails whatever
    /// ``Client/Configuration/requestTimeout`` allows. Notifications and
    /// responses still time out after 60 seconds while the value is 3600; any
    /// other value you set applies to them too.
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
        configuration.timeoutIntervalForRequest = defaultRequestIdleTimeout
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
    ///     Its `timeoutIntervalForRequest` (60 seconds unless set) is kept: a request
    ///     whose server is silent for longer fails, whatever
    ///     ``Client/Configuration/requestTimeout`` allows. Whenever the value is 3600,
    ///     notifications and responses time out after 60 seconds.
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
    ///   - sessionIDWaitTimeout: Maximum wait for session initialization
    ///     (`notifications/initialized` after `initialize`, or a session ID when `initialize`
    ///     is not sent) once a handshake revision is known. With a positive timeout, an already
    ///     in-flight `POST notifications/initialized` completes through its response status before
    ///     the standalone stream opens, and completing an `initialize` handshake waits up to this
    ///     duration for the initial standalone GET request to be dispatched before returning.
    ///     Defaults to 10 seconds; negative values clamp to zero, and zero opens the standalone
    ///     stream immediately without waiting.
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
        self.limitsNotificationIdleTime = configuredRequestTimeout == Self.defaultRequestIdleTimeout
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

    /// A one-shot broadcast signal coordinating the GET stream's wait for session
    /// readiness (`sessionIDSignal`, `awaitingInitializedSignal`,
    /// `initializedInFlightSignal`, and `standaloneStreamDispatchedSignal`). Calling
    /// `signal()` permanently ends all current and future waits (on readiness,
    /// ``disconnect()``, `useStatelessProtocol(_:)`, `sessionExpired(_:)`, or
    /// release of the transport); a waiter's timeout or task cancellation ends only
    /// that waiter without signalling others.
    /// The transport owns it; waiting tasks hold it, not the transport.
    final class SessionIDSignal: Sendable {
        enum Outcome { case signalled, timedOut, cancelled }

        private enum WaiterSlot {
            case pending
            case waiting(CheckedContinuation<Outcome, Never>)
            case finished(Outcome)
        }

        private struct State {
            var signalled = false
            var nextWaiterID: UInt64 = 0
            var waiters: [UInt64: WaiterSlot] = [:]
        }

        private let state = Mutex(State())

        /// Whether `signal()` has already been called.
        var isSignalled: Bool {
            state.withLock { $0.signalled }
        }

        /// Number of waiters currently suspended in `withCheckedContinuation`.
        var waitingCount: Int {
            state.withLock { state in
                state.waiters.values.reduce(into: 0) { count, slot in
                    if case .waiting = slot { count += 1 }
                }
            }
        }

        /// Ends all current and future waits on this signal.
        func signal() {
            let continuations = state.withLock { state -> [CheckedContinuation<Outcome, Never>] in
                guard !state.signalled else { return [] }
                state.signalled = true
                var toResume: [CheckedContinuation<Outcome, Never>] = []
                for (id, slot) in state.waiters {
                    switch slot {
                    case .waiting(let continuation):
                        toResume.append(continuation)
                        state.waiters.removeValue(forKey: id)
                    case .pending:
                        state.waiters[id] = .finished(.signalled)
                    case .finished:
                        break
                    }
                }
                return toResume
            }
            for continuation in continuations {
                continuation.resume(returning: .signalled)
            }
        }

        /// Waits for ``signal()``, optionally bounded by `timeout`.
        /// Waiter cancellation or timeout ends only that waiter without signalling others.
        func wait(timeout: Duration? = nil, sleeper: AsyncSleeper = .live) async -> Outcome {
            enum Entry {
                case immediate(Outcome)
                case registered(UInt64)
            }
            let entry: Entry = state.withLock { state in
                if state.signalled { return .immediate(.signalled) }
                if Task.isCancelled { return .immediate(.cancelled) }
                if let timeout, timeout <= .zero { return .immediate(.timedOut) }
                let id = state.nextWaiterID
                state.nextWaiterID &+= 1
                state.waiters[id] = .pending
                return .registered(id)
            }
            guard case .registered(let waiterID) = entry else {
                if case .immediate(let outcome) = entry { return outcome }
                return .signalled
            }

            let timer: Task<Void, any Error>? = timeout.map { timeout in
                Task { [self] in
                    // Clamped so a huge timeout, such as `.seconds(.max)`, can't overflow the clock.
                    try await sleeper.sleepFor(AsyncSleeper.clamp(timeout))
                    try Task.checkCancellation()
                    finishWaiter(waiterID, outcome: .timedOut)
                }
            }
            defer { timer?.cancel() }

            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let immediate: Outcome? = state.withLock { state in
                        switch state.waiters[waiterID] {
                        case .pending:
                            if state.signalled {
                                state.waiters.removeValue(forKey: waiterID)
                                return .signalled
                            }
                            state.waiters[waiterID] = .waiting(continuation)
                            return nil
                        case .finished(let outcome):
                            state.waiters.removeValue(forKey: waiterID)
                            return outcome
                        case nil:
                            return .signalled
                        case .waiting:
                            preconditionFailure("SessionIDSignal waiter registered twice")
                        }
                    }
                    if let immediate {
                        continuation.resume(returning: immediate)
                    }
                }
            } onCancel: {
                finishWaiter(waiterID, outcome: .cancelled)
            }
        }

        private func finishWaiter(_ id: UInt64, outcome: Outcome) {
            let continuation = state.withLock { state -> CheckedContinuation<Outcome, Never>? in
                switch state.waiters[id] {
                case .waiting(let continuation):
                    state.waiters.removeValue(forKey: id)
                    return continuation
                case .pending:
                    state.waiters[id] = .finished(outcome)
                    return nil
                case .finished, nil:
                    return nil
                }
            }
            continuation?.resume(returning: outcome)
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

    // Wake the standalone GET stream task once session initialization is ready
    private func triggerSessionReadySignal() {
        sessionIDSignal.signal()
        logger.debug("✓ Session readiness signal triggered for SSE task")
    }

    /// Establishes connection with the transport.
    ///
    /// With `opensStandaloneStream` and an explicit handshake revision, this starts
    /// the standalone GET task. Otherwise it waits for `didNegotiate(protocolVersion:)`
    /// to report a handshake revision. It opens once the session is ready
    /// (`notifications/initialized` has been accepted after `initialize`, or a session ID
    /// has been assigned when `initialize` is not sent). Otherwise ``sessionIDWaitTimeout``
    /// bounds the initial wait from that task's start and, once an `initialize` reply arrives,
    /// bounds the subsequent wait for `notifications/initialized` (while letting an already
    /// in-flight `POST notifications/initialized` complete through its response status when
    /// the timeout is positive; zero opens immediately). With a positive timeout, completing
    /// an `initialize` handshake also waits up to ``sessionIDWaitTimeout`` for the initial
    /// standalone GET request to be dispatched before `POST notifications/initialized` returns
    /// (zero skips this wait).
    /// Call ``disconnect()`` to end the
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

    /// Whether the standalone GET stream may open without waiting further.
    /// After a handshake `initialize` reply, the stream waits for
    /// `notifications/initialized` to complete so it cannot race ahead of
    /// initialization on strict servers; direct callers that never send
    /// `initialize` wake as soon as a session ID arrives.
    private var isReadyForStandaloneStream: Bool {
        switch handshakeState {
        case .none:
            sessionID != nil
        case .awaitingInitialized:
            false
        case .initialized:
            true
        }
    }

    /// Starts the standalone GET stream task when `opensStandaloneStream` is enabled and the
    /// current protocol revision is known and uses sessions.
    private func startStreamingIfNeeded() {
        guard opensStandaloneStream, isConnected, protocolVersion != nil, usesSessions, streamingTask == nil else { return }
        // A stateless switch or an expired session ended the previous signal. When the
        // session is not ready yet, wait on a fresh one so sessionIDWaitTimeout applies
        // again. No listener waits on the old signal: streamingTask is nil.
        if !isReadyForStandaloneStream {
            sessionIDSignal = SessionIDSignal()
        }
        standaloneStreamGeneration &+= 1
        let generation = standaloneStreamGeneration
        standaloneStreamExited = false
        standaloneStreamHasDispatchedGET = false
        standaloneStreamOpen = false
        acceptedStandaloneStreamBinding = nil
        standaloneStreamDispatchedSignal?.signal()
        standaloneStreamDispatchedSignal = SessionIDSignal()
        let reference = WeakReference(self)
        let signal = sessionIDSignal
        let timeout = sessionIDWaitTimeout
        let sleeper = sleeper
        let maximumMessageLength = maximumMessageLength
        let logger = logger
        streamingTask = Task {
            await HTTPClientTransport.listenForServerEvents(
                reference, generation: generation, sessionIDSignal: signal, timeout: timeout,
                sleeper: sleeper, maximumMessageLength: maximumMessageLength, logger: logger)
        }
    }

    deinit {
        // A send() in flight holds the transport, so only the GET stream
        // task can be running; a GET it is creating keeps the sessions
        // valid until the task exists.
        streamingTask?.cancel()
        sessionIDSignal.signal()
        awaitingInitializedSignal?.signal()
        initializedInFlightSignal?.signal()
        standaloneStreamDispatchedSignal?.signal()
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
        // Publish invalidation before cancelling off-actor POST tasks so any task
        // woken by cancellation observes `isInvalidated` and throws `connectionClosed`
        // rather than `CancellationError`.
        streamingSession.lifetime.markInvalidated()

        resetHandshakeState()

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

    /// Resets handshake and standalone-stream state on lifecycle transitions
    /// (``disconnect()``, `useStatelessProtocol(_:)`, and `sessionExpired(_:)`).
    private func resetHandshakeState() {
        standaloneStreamGeneration &+= 1
        handshakeGeneration &+= 1
        handshakeState = .none
        awaitingInitializedTimedOut = false
        sessionIDSignal.signal()
        awaitingInitializedSignal?.signal()
        awaitingInitializedSignal = nil
        clearInitializedInFlight()
        clearAllPendingInitializeServerRequests()
        standaloneStreamExited = false
        standaloneStreamHasDispatchedGET = false
        standaloneStreamOpen = false
        acceptedStandaloneStreamBinding = nil
        standaloneStreamDispatchedSignal?.signal()
        standaloneStreamDispatchedSignal = nil
        handshakeAuthRequestID = nil
        lastEventID = nil
        streamingTask?.cancel()
        streamingTask = nil
    }

    /// Switches the transport to a stateless revision (2026-07-28 and later):
    /// no session ID and no standalone GET stream.
    func useStatelessProtocol(_ version: String) {
        protocolVersion = version
        isStateless = true
        sessionID = nil
        resetHandshakeState()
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
            guard isConnected else {
                throw notConnectedError
            }
            try Task.checkCancellation()
            // A second send with an id still in flight replaces the first, which
            // is cancelled so that its POST is not orphaned beyond the reach of
            // cancelRequest(_:) and disconnect().
            inFlightPostGeneration &+= 1
            let generation = inFlightPostGeneration
            if let superseded = inFlightPosts[id] {
                logger.warning(
                    "Cancelling superseded in-flight POST for duplicate request ID",
                    metadata: ["requestID": "\(LogRedaction.peerID(id))"])
                superseded.task.cancel()
                var supersededAuth = authorizations.removeValue(forKey: id)
                supersededAuth?.resumeWaiters()
            }
            // The id starts a new exchange: the record of an earlier POST that used it
            // must not answer authorizationEnd(of:) while this one has none of its own.
            if completedAuthorizations.removeValue(forKey: id) != nil {
                completedAuthorizationOrder.removeAll { $0 == id }
            }
            let task = makePostTask(message, headers: headers, snapshot: postSnapshot)
            inFlightPosts[id] = InFlightPost(generation: generation, task: task)
            defer {
                // The first send's cleanup must not drop a superseding send's entry
                // or an active standalone GET authorization attributed to this ID.
                if inFlightPosts[id]?.generation == generation {
                    inFlightPosts[id] = nil
                    if authorizations[id]?.active ?? 0 == 0 {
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
            }
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            if let hook = beforeInFlightPostCleanup {
                await hook(id)
            }
            return
        }
        // The client ignores a cancelled request's response: stop reading
        // and resuming its stream.
        if let cancelled = message.cancelledRequestID {
            inFlightPosts[cancelled]?.task.cancel()
        }
        guard isConnected else {
            throw notConnectedError
        }
        try Task.checkCancellation()
        let isInitializedNotification =
            message.method == InitializedNotification.name && message.requestID == nil
        let sentHandshakeGeneration: UInt64? = isInitializedNotification ? handshakeGeneration : nil
        let initializedInFlightToken: UInt64? = isInitializedNotification ? beginInitializedInFlight() : nil
        let pendingInitializeServerRequest = message.responseID.flatMap { pendingInitializeServerRequests[$0] }
        defer {
            if let initializedInFlightToken {
                endInitializedInFlight(initializedInFlightToken)
            }
            if let responseID = message.responseID, let pendingInitializeServerRequest {
                removePendingInitializeServerRequest(
                    responseID, matchingStreamToken: pendingInitializeServerRequest.streamToken)
            }
        }
        // In a task of its own, so that disconnect() can end it.
        let key = UUID()
        let task = makePostTask(
            message, headers: headers, snapshot: postSnapshot,
            sentHandshakeGeneration: sentHandshakeGeneration,
            initializedInFlightToken: initializedInFlightToken,
            pendingInitializeServerRequest: pendingInitializeServerRequest)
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

    /// The `timeoutIntervalForRequest` of ``defaultConfiguration``. A server
    /// may send nothing until a tool finishes.
    static let defaultRequestIdleTimeout: TimeInterval = 3600

    /// The idle timeout of a notification or response POST when the session has
    /// ``defaultRequestIdleTimeout``. A server accepts these at once, and once
    /// connected no ``Client`` timeout covers them. `@TaskLocal` for tests.
    @TaskLocal static var notificationIdleTimeout: TimeInterval = 60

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
        let generation = inFlightPosts[id]?.generation ?? authorizations[id]?.generation ?? 0
        var state: Authorization
        if let existing = authorizations[id] {
            state = existing
            if state.generation != generation {
                state.resumeWaiters()
                state = Authorization(generation: generation)
            }
        } else if inFlightPosts[id] == nil, let completed = completedAuthorizations[id] {
            state = Authorization(generation: generation)
            state.lastEnded = completed.lastEnded
            state.intervals = completed.intervals
        } else {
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
                            "requestID": "\(LogRedaction.peerID(id))",
                            "limit": "\(Self.maxAuthorizationIntervalsPerRequest)",
                        ]
                    )
                }
            }
            if state.active == 0 {
                state.resumeWaiters()
                if inFlightPosts[id] == nil {
                    authorizations.removeValue(forKey: id)
                    if let lastEnded = state.lastEnded {
                        recordCompletedAuthorization(
                            CompletedAuthorization(lastEnded: lastEnded, intervals: state.intervals),
                            for: id
                        )
                    }
                    return
                }
            }
            authorizations[id] = state
        }
    }

    /// Immutable snapshot of actor state captured when starting or refreshing a POST,
    /// allowing the happy path to execute off-actor without actor-mailbox contention.
    private struct PostSnapshot: Sendable {
        let isStateless: Bool
        let protocolVersion: String?
        let sessionID: String?
        let sseEOFGraceTimeout: Duration
        let sseEOFDrainHooks: SSEEOFDrainHooks?
    }

    private var postSnapshot: PostSnapshot {
        PostSnapshot(
            isStateless: isStateless,
            protocolVersion: protocolVersion,
            sessionID: sessionID,
            sseEOFGraceTimeout: sseEOFGraceTimeoutOverride ?? Self.sseEOFGraceTimeout,
            sseEOFDrainHooks: sseEOFDrainHooks
        )
    }

    /// Spawns the POST task from a `nonisolated` context so it inherits caller
    /// priority and task-locals without inheriting `HTTPClientTransport` isolation.
    private nonisolated func makePostTask(
        _ message: OutgoingMessage,
        headers: [String: String],
        snapshot: PostSnapshot,
        sentHandshakeGeneration: UInt64? = nil,
        initializedInFlightToken: UInt64? = nil,
        pendingInitializeServerRequest: PendingInitializeServerRequest? = nil
    ) -> Task<Void, Swift.Error> {
        Task {
            try await self.performPost(
                message, headers: headers, snapshot: snapshot,
                sentHandshakeGeneration: sentHandshakeGeneration,
                initializedInFlightToken: initializedInFlightToken,
                pendingInitializeServerRequest: pendingInitializeServerRequest)
        }
    }

    private func beginAuthorizationChecked(
        for id: ID?
    ) throws -> (started: ContinuousClock.Instant, generation: UInt64)? {
        guard isConnected else {
            throw notConnectedError
        }
        try Task.checkCancellation()
        guard let id else { return nil }
        return beginAuthorization(for: id)
    }

    /// Runs an authorizer or `requestModifier` call for the POST of `message`,
    /// recording its end timestamp and `[start, end]` interval for
    /// ``authorizationEnd(of:)`` and ``authorizationDuration(of:since:)``.
    /// Errors thrown by `body` are wrapped with ``authorizerError(_:)``;
    /// connection-state and cancellation errors from the pre-checks propagate unwrapped.
    private nonisolated func runAuthorizing<T: Sendable>(
        _ message: OutgoingMessage,
        _ body: () async throws -> T
    ) async throws -> T {
        guard !streamingSession.lifetime.isInvalidated else {
            throw MCPError.connectionClosed
        }
        let token = try await beginAuthorizationChecked(for: message.requestID)
        do {
            let result = try await body()
            if let id = message.requestID, let token {
                await endAuthorization(for: id, started: token.started, generation: token.generation)
            }
            return result
        } catch {
            if let id = message.requestID, let token {
                await endAuthorization(for: id, started: token.started, generation: token.generation)
            }
            throw Self.authorizerError(error)
        }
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
    private nonisolated var notConnectedError: MCPError {
        streamingSession.lifetime.isInvalidated ? .connectionClosed : .notConnected
    }

    private nonisolated func performPost(
        _ message: OutgoingMessage,
        headers: [String: String],
        snapshot initialSnapshot: PostSnapshot,
        sentHandshakeGeneration: UInt64? = nil,
        initializedInFlightToken: UInt64? = nil,
        pendingInitializeServerRequest: PendingInitializeServerRequest? = nil
    ) async throws {
        guard !streamingSession.lifetime.isInvalidated else {
            throw MCPError.connectionClosed
        }
        try Task.checkCancellation()

        var snapshot = initialSnapshot
        if let authorizer {
            try Self.requireAuthorizableEndpoint(endpoint)
            try await runAuthorizing(message) {
                try await authorizer.prepare(for: endpoint, session: session)
            }
            snapshot = await postSnapshot
        }

        var attempts = 0
        var retriedNonce = false
        let operationKey = message.operationKey
        // A stateless request names its version in `_meta`; the header must match.
        let version: String? = message.protocolVersion ?? snapshot.protocolVersion ?? Version.latestHandshake

        while true {
            guard !streamingSession.lifetime.isInvalidated else {
                throw MCPError.connectionClosed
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
            } else if limitsNotificationIdleTime, message.isNotificationOrResponse {
                request.timeoutInterval = Self.notificationIdleTimeout
            }
            // Other POSTs leave it unset, because a value set on the request
            // overrides the session's.

            if let version {
                request.addValue(version, forHTTPHeaderField: HTTPHeaderName.protocolVersion)
            }
            for (name, value) in headers {
                request.setValue(value, forHTTPHeaderField: name)
            }

            // The modifier sees the send-time snapshot's session ID ...
            Self.setSessionHeader(
                on: &request,
                isStateless: snapshot.isStateless,
                sessionID: pendingInitializeServerRequest?.sessionID ?? snapshot.sessionID)
            // Its time, such as a Keychain read that waits for the user, is
            // authorization time, as the authorizer's is.
            if let requestModifier {
                try await runAuthorizing(message) { try await requestModifier(&request) }
            }
            if authorizer != nil {
                // The token goes where the request goes: the modifier may
                // have pointed it at another URL.
                try Self.requireAuthorizableEndpoint(request.url ?? endpoint)
                try await runAuthorizing(message) { try await applyAuthorization(to: &request) }
            }

            // ... if we awaited modifier or authorizer, the actor may have run other
            // requests while this one waited: disconnect() may have run, and a response
            // or a 404 may have replaced or dropped the session ID, or the connection may
            // have switched to a stateless revision. Read the state again now.
            if requestModifier != nil || authorizer != nil {
                snapshot = await postSnapshot
                guard !streamingSession.lifetime.isInvalidated else {
                    throw MCPError.connectionClosed
                }
                try Task.checkCancellation()
                Self.setSessionHeader(
                    on: &request,
                    isStateless: snapshot.isStateless,
                    sessionID: pendingInitializeServerRequest?.sessionID ?? snapshot.sessionID)
            }
            HTTPRedirect.addingCredentials(configurationCredentials, to: &request)
            // What the server answers about.
            let sentSessionID = request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)
            // The URL that answered, after the redirects, and what they did
            // with the credentials.
            var respondedURL: URL?
            var redirectChain = HTTPRedirectChain()
            let maxMessageBytes = maximumMessageLength
            do {
                let (body, response) = try await session.responseBody(
                    for: request,
                    streaming: streamingSession,
                    maximumBytesForResponse: { response in
                        Self.postResponseByteLimit(for: response, maximumMessageLength: maxMessageBytes)
                    }
                )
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
                if authorizer != nil {
                    await noteResponse(response, to: request)
                }
                let effectiveSessionID = redirectChain.sentSessionID ?? sentSessionID
                try await processResponse(
                    response: response, body: body, request: message, sentSessionID: effectiveSessionID,
                    acceptSessionID: redirectChain.leftOrigin == nil, snapshot: snapshot,
                    initializedInFlightToken: initializedInFlightToken,
                    sentHandshakeGeneration: sentHandshakeGeneration,
                    isPendingInitializeServerReply: pendingInitializeServerRequest != nil)
                return
            } catch let authError as HTTPAuthenticationChallengeError {
                guard let authorizer else {
                    throw Self.mapAuthenticationChallengeError(authError)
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
                guard !streamingSession.lifetime.isInvalidated else {
                    throw MCPError.connectionClosed
                }
                try Task.checkCancellation()
                let handled = try await runAuthorizing(message) {
                    try await authorizer.handleChallenge(challenge, session: session)
                }

                guard handled.shouldRetry else {
                    throw Self.mapAuthenticationChallengeError(authError)
                }

                // RFC 9449 §9: the authorizer says whether the retry only
                // answers a DPoP nonce challenge, retried once per request.
                if handled.isDPoPNonceRetry {
                    if retriedNonce {
                        throw Self.mapAuthenticationChallengeError(authError)
                    }
                    retriedNonce = true
                } else {
                    attempts += 1
                }

                if attempts < authorizer.maximumAuthorizationAttempts {
                    snapshot = await postSnapshot
                    continue
                }

                throw Self.mapAuthenticationChallengeError(authError)
            }
        }
    }

    private func beginInitializedInFlight() -> UInt64 {
        nextInitializedInFlightToken &+= 1
        let token = nextInitializedInFlightToken
        activeInitializedInFlightTokens.insert(token)
        if initializedInFlightSignal == nil {
            initializedInFlightSignal = SessionIDSignal()
        }
        return token
    }

    private func endInitializedInFlight(_ token: UInt64) {
        guard activeInitializedInFlightTokens.remove(token) != nil else { return }
        if activeInitializedInFlightTokens.isEmpty {
            initializedInFlightSignal?.signal()
            initializedInFlightSignal = nil
        }
    }

    private func clearInitializedInFlight() {
        activeInitializedInFlightTokens.removeAll()
        initializedInFlightSignal?.signal()
        initializedInFlightSignal = nil
    }

    private func recordPendingInitializeServerRequest(_ requestID: ID, sessionID: String, streamToken: UInt64) {
        if pendingInitializeServerRequests[requestID] != nil {
            pendingInitializeServerRequestOrder.removeAll { $0 == requestID }
        } else if pendingInitializeServerRequests.count >= Self.maxPendingInitializeServerRequests,
            let oldest = pendingInitializeServerRequestOrder.first
        {
            pendingInitializeServerRequestOrder.removeFirst()
            pendingInitializeServerRequests.removeValue(forKey: oldest)
        }
        pendingInitializeServerRequests[requestID] = PendingInitializeServerRequest(
            streamToken: streamToken, sessionID: sessionID)
        pendingInitializeServerRequestOrder.append(requestID)
    }

    private func clearPendingInitializeServerRequests(forStreamToken streamToken: UInt64) {
        guard !pendingInitializeServerRequests.isEmpty else { return }
        pendingInitializeServerRequests = pendingInitializeServerRequests.filter { $0.value.streamToken != streamToken }
        pendingInitializeServerRequestOrder.removeAll { pendingInitializeServerRequests[$0] == nil }
    }

    private func removePendingInitializeServerRequest(_ responseID: ID, matchingStreamToken streamToken: UInt64) {
        guard pendingInitializeServerRequests[responseID]?.streamToken == streamToken else { return }
        pendingInitializeServerRequests.removeValue(forKey: responseID)
        pendingInitializeServerRequestOrder.removeAll { $0 == responseID }
    }

    private func clearAllPendingInitializeServerRequests() {
        pendingInitializeServerRequests.removeAll()
        pendingInitializeServerRequestOrder.removeAll()
    }

    /// Linux delegate-queue byte cap derived from response headers for MCP POST requests:
    /// `nil` for 2xx (other than 202) `text/event-stream` responses, `streamByteCap` for
    /// 2xx (other than 202) `application/json` (up to `maximumMessageLength`) or peer-error
    /// `application/json` bodies (`mayCarryPeerError`, i.e. 4xx other than 401/403/408/429,
    /// capped at `min(maximumMessageLength, 1 MiB)`), and `0` (headers only) for non-HTTP
    /// responses, missing `Content-Type`, 202, 3xx redirects, unknown-type 2xx,
    /// 401/403/408/429/5xx responses (even JSON), and non-JSON error responses.
    nonisolated static func postResponseByteLimit(
        for response: URLResponse,
        maximumMessageLength: Int
    ) -> Int? {
        guard let httpResponse = response as? HTTPURLResponse,
            let rawContentType = httpResponse.value(forHTTPHeaderField: HTTPHeaderName.contentType)
        else { return 0 }
        if Self.mayCarryPeerError(httpResponse.statusCode),
            HTTPMediaType.matchesResponseContentType(ContentType.json, value: rawContentType)
        {
            return ResponseBody.streamByteCap(forLimit: min(maximumMessageLength, 1 << 20))
        }
        if case 200..<300 = httpResponse.statusCode, httpResponse.statusCode != 202 {
            if HTTPMediaType.matchesResponseContentType(ContentType.sse, value: rawContentType) {
                return nil
            }
            if HTTPMediaType.matchesResponseContentType(ContentType.json, value: rawContentType) {
                return ResponseBody.streamByteCap(forLimit: maximumMessageLength)
            }
        }
        return 0
    }

    /// Whether `rawContentType` is accepted on an HTTP 200 SSE GET response:
    /// absent/OWS-only (for lenient servers that omit `Content-Type` on SSE GET) or
    /// `text/event-stream` (case-insensitive media type with optional RFC 9110 parameters).
    nonisolated static func acceptsEventStreamContentType(_ rawContentType: String?) -> Bool {
        guard let rawContentType,
            !rawContentType.utf8.allSatisfy({ $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t") })
        else { return true }
        return HTTPMediaType.matchesResponseContentType(ContentType.sse, value: rawContentType)
    }

    /// Linux delegate-queue byte cap derived from response headers for SSE GET requests:
    /// `nil` for HTTP 200 responses accepted by ``acceptsEventStreamContentType(_:)``
    /// (matching ``acceptStandaloneStream(_:generation:)`` and ``resumeResponseStream``),
    /// and `0` (headers only) for everything else.
    nonisolated static func eventStreamResponseByteLimit(for response: URLResponse) -> Int? {
        guard let httpResponse = response as? HTTPURLResponse,
            httpResponse.statusCode == 200,
            Self.acceptsEventStreamContentType(httpResponse.value(forHTTPHeaderField: HTTPHeaderName.contentType))
        else { return 0 }
        return nil
    }

    private enum ResponseSessionIDDecision {
        case accept
        case ignoreCrossOriginRedirect
        case ignoreStaleInitialized
        case deferPendingInitializeServerReply
        case ignoreStatelessRevision
    }

    private static func responseSessionIDDecision(
        inReplyTo message: OutgoingMessage,
        acceptSessionID: Bool,
        isStaleInitialized: Bool,
        isPendingInitializeServerReply: Bool,
        isStateless: Bool,
        protocolVersion: String?,
        isAwaitingInitialized: Bool = false
    ) -> ResponseSessionIDDecision {
        if !acceptSessionID {
            return .ignoreCrossOriginRedirect
        }
        if isStaleInitialized {
            return .ignoreStaleInitialized
        }
        if isPendingInitializeServerReply {
            return .deferPendingInitializeServerReply
        }
        guard
            acceptsSessionID(
                inReplyTo: message,
                isStateless: isStateless,
                protocolVersion: protocolVersion,
                isAwaitingInitialized: isAwaitingInitialized)
        else {
            return .ignoreStatelessRevision
        }
        return .accept
    }

    private func handleResponseSessionID(
        _ newSessionID: String,
        inReplyTo message: OutgoingMessage,
        acceptSessionID: Bool,
        sentHandshakeGeneration: UInt64? = nil,
        isPendingInitializeServerReply: Bool = false
    ) {
        guard isConnected, !Task.isCancelled else { return }
        let isStaleInitialized =
            message.method == InitializedNotification.name
            && message.requestID == nil
            && sentHandshakeGeneration != handshakeGeneration
        switch Self.responseSessionIDDecision(
            inReplyTo: message,
            acceptSessionID: acceptSessionID,
            isStaleInitialized: isStaleInitialized,
            isPendingInitializeServerReply: isPendingInitializeServerReply,
            isStateless: isStateless,
            protocolVersion: protocolVersion,
            isAwaitingInitialized: handshakeState == .awaitingInitialized)
        {
        case .accept:
            let wasReady = isReadyForStandaloneStream
            self.sessionID = newSessionID
            if !wasReady, isReadyForStandaloneStream {
                triggerSessionReadySignal()
            }
            logger.debug("Session ID received")
        case .ignoreCrossOriginRedirect:
            logger.warning("Ignoring Mcp-Session-Id on a response redirected across origins")
        case .ignoreStaleInitialized:
            logger.warning("Ignoring Mcp-Session-Id on a stale notifications/initialized reply")
        case .deferPendingInitializeServerReply:
            logger.debug("Deferring Mcp-Session-Id on a mid-initialize server request reply")
        case .ignoreStatelessRevision:
            logger.warning("Ignoring Mcp-Session-Id on a reply at a revision without sessions")
        }
    }

    private func evaluateInitializeReplyHeader(
        statusCode: Int,
        sessionIDHeader: String?,
        inReplyTo message: OutgoingMessage,
        acceptSessionID: Bool
    ) -> (isCandidateInitializeReply: Bool, pendingInitializeSessionID: String?) {
        let isCandidate =
            acceptSessionID
            && (200..<300).contains(statusCode)
            && acceptsSessionID(inReplyTo: message)
        if isCandidate {
            return (true, sessionIDHeader)
        }
        if sessionIDHeader != nil {
            if !acceptSessionID {
                logger.warning("Ignoring Mcp-Session-Id on a response redirected across origins")
            } else if !acceptsSessionID(inReplyTo: message) {
                logger.warning("Ignoring Mcp-Session-Id on a reply at a revision without sessions")
            }
        }
        return (false, nil)
    }

    private func nextInitializeStreamToken() -> UInt64 {
        nextInitializeSSEStreamToken &+= 1
        return nextInitializeSSEStreamToken
    }

    private func completeInitializedNotification(
        sessionIDHeader: String?,
        inReplyTo message: OutgoingMessage,
        acceptSessionID: Bool,
        sentHandshakeGeneration: UInt64?,
        isPendingInitializeServerReply: Bool,
        initializedInFlightToken: UInt64?
    ) throws -> (signal: SessionIDSignal, clearHandshakeAuthGeneration: UInt64)? {
        defer {
            // Release in-flight tracking once the 2xx response status has been processed (or on
            // disconnect/cancellation) so an SSE response body or aborted send cannot keep the
            // standalone GET stalled.
            if let initializedInFlightToken {
                endInitializedInFlight(initializedInFlightToken)
            }
        }
        guard isConnected else {
            throw notConnectedError
        }
        try Task.checkCancellation()
        var standaloneStreamDispatchWait: (signal: SessionIDSignal, clearHandshakeAuthGeneration: UInt64)?
        let isInitializedNotification =
            message.method == InitializedNotification.name && message.requestID == nil
        let isStaleInitialized =
            isInitializedNotification && sentHandshakeGeneration != handshakeGeneration
        if let sessionIDHeader {
            handleResponseSessionID(
                sessionIDHeader, inReplyTo: message, acceptSessionID: acceptSessionID,
                sentHandshakeGeneration: sentHandshakeGeneration,
                isPendingInitializeServerReply: isPendingInitializeServerReply)
        }
        if isInitializedNotification,
            acceptSessionID,
            !isStateless,
            usesSessions || handshakeState == .awaitingInitialized,
            !isStaleInitialized
        {
            let priorHandshakeState = handshakeState
            let wasReady = isReadyForStandaloneStream
            handshakeState = .initialized
            awaitingInitializedTimedOut = false
            awaitingInitializedSignal?.signal()
            awaitingInitializedSignal = nil
            clearInitializedInFlight()
            if !wasReady {
                triggerSessionReadySignal()
            }
            let streamMatchesCurrentSession =
                acceptedStandaloneStreamBinding.map {
                    $0.handshakeGeneration == handshakeGeneration && $0.sessionID == self.sessionID
                } == true
            if streamingTask == nil || streamingTask?.isCancelled == true || standaloneStreamExited
                || ((standaloneStreamHasDispatchedGET || standaloneStreamDispatchedSignal?.isSignalled == true)
                    && !streamMatchesCurrentSession)
            {
                streamingTask?.cancel()
                streamingTask = nil
                standaloneStreamExited = false
                standaloneStreamHasDispatchedGET = false
                standaloneStreamOpen = false
                acceptedStandaloneStreamBinding = nil
                lastEventID = nil
                startStreamingIfNeeded()
            }
            if priorHandshakeState == .awaitingInitialized,
                opensStandaloneStream, isConnected, usesSessions, sessionIDWaitTimeout > .zero,
                streamingTask != nil, !streamMatchesCurrentSession,
                let signal = standaloneStreamDispatchedSignal
            {
                standaloneStreamDispatchWait = (signal, handshakeGeneration)
            } else {
                handshakeAuthRequestID = nil
            }
        } else if isInitializedNotification,
            !acceptSessionID,
            !isStateless,
            usesSessions || handshakeState == .awaitingInitialized
        {
            logger.warning("Ignoring notifications/initialized on a response redirected across origins")
        } else if isStaleInitialized, !isStateless {
            logger.debug("Ignoring stale notifications/initialized reply from an earlier handshake")
        }
        return standaloneStreamDispatchWait
    }

    private func awaitStandaloneStreamDispatch(
        _ signal: SessionIDSignal,
        clearHandshakeAuthGeneration: UInt64
    ) async throws {
        defer {
            if handshakeGeneration == clearHandshakeAuthGeneration {
                handshakeAuthRequestID = nil
            }
        }
        let outcome = await signal.wait(timeout: sessionIDWaitTimeout, sleeper: sleeper)
        guard isConnected else { throw notConnectedError }
        switch outcome {
        case .signalled:
            try Task.checkCancellation()
        case .timedOut:
            try Task.checkCancellation()
            logger.debug(
                "⏱️ Timeout waiting for initial standalone GET dispatch (\(sessionIDWaitTimeout)); proceeding anyway"
            )
        case .cancelled:
            throw CancellationError()
        }
    }

    private nonisolated func processResponse(
        response: URLResponse, body: ResponseBody, request message: OutgoingMessage, sentSessionID: String?,
        acceptSessionID: Bool, snapshot: PostSnapshot,
        initializedInFlightToken: UInt64? = nil,
        sentHandshakeGeneration: UInt64? = nil,
        isPendingInitializeServerReply: Bool = false
    ) async throws {
        defer { body.cancel() }
        guard !streamingSession.lifetime.isInvalidated else {
            throw MCPError.connectionClosed
        }
        try Task.checkCancellation()
        guard let httpResponse = response as? HTTPURLResponse else {
            throw MCPError.internalError("Invalid HTTP response")
        }

        let rawContentType = httpResponse.value(forHTTPHeaderField: HTTPHeaderName.contentType)
        let contentType = rawContentType ?? ""

        let isInitializeRequest = message.method == Initialize.name && message.requestID != nil
        let isInitializedNotification =
            message.method == InitializedNotification.name && message.requestID == nil
        let isCandidateInitializeReply: Bool
        let pendingInitializeSessionID: String?
        if isInitializeRequest {
            let evaluated = await evaluateInitializeReplyHeader(
                statusCode: httpResponse.statusCode,
                sessionIDHeader: httpResponse.value(forHTTPHeaderField: HTTPHeaderName.sessionID),
                inReplyTo: message,
                acceptSessionID: acceptSessionID)
            isCandidateInitializeReply = evaluated.isCandidateInitializeReply
            pendingInitializeSessionID = evaluated.pendingInitializeSessionID
        } else {
            isCandidateInitializeReply = false
            pendingInitializeSessionID = nil
        }

        let is2xx = (200..<300).contains(httpResponse.statusCode)
        let responseSessionID = httpResponse.value(forHTTPHeaderField: HTTPHeaderName.sessionID)
        // A 2xx notifications/initialized reply handles both Mcp-Session-Id and handshake completion
        // atomically in completeInitializedNotification so handshakeGeneration cannot change in between.
        let handlesInitializedAtomically = is2xx && (isInitializedNotification || initializedInFlightToken != nil)

        if !isInitializeRequest, !handlesInitializedAtomically, let newSessionID = responseSessionID {
            let canSkipActorHop =
                newSessionID == snapshot.sessionID
                && !isInitializedNotification
                && Self.responseSessionIDDecision(
                    inReplyTo: message,
                    acceptSessionID: acceptSessionID,
                    isStaleInitialized: false,
                    isPendingInitializeServerReply: isPendingInitializeServerReply,
                    isStateless: snapshot.isStateless,
                    protocolVersion: snapshot.protocolVersion) == .accept
            if !canSkipActorHop {
                await handleResponseSessionID(
                    newSessionID, inReplyTo: message, acceptSessionID: acceptSessionID,
                    sentHandshakeGeneration: sentHandshakeGeneration,
                    isPendingInitializeServerReply: isPendingInitializeServerReply)
            }
        }

        guard !streamingSession.lifetime.isInvalidated else {
            throw MCPError.connectionClosed
        }
        try Task.checkCancellation()

        if !is2xx {
            if message.requestID != nil, Self.mayCarryPeerError(httpResponse.statusCode),
                HTTPMediaType.matchesResponseContentType(ContentType.json, value: contentType)
            {
                let errorLimit = min(maximumMessageLength, 1 << 20)
                // errorLimit is at most 1 MiB, so the sentinel byte cannot overflow.
                if httpResponse.expectedContentLength <= Int64(errorLimit) {
                    let errorBody = try await body.collect(limit: errorLimit + 1)
                    guard !streamingSession.lifetime.isInvalidated else {
                        throw MCPError.connectionClosed
                    }
                    try Task.checkCancellation()
                    if errorBody.count <= errorLimit,
                        await deliverErrorResponse(
                            errorBody, contentType: contentType, status: httpResponse.statusCode, request: message,
                            sentSessionID: sentSessionID)
                    {
                        return
                    }
                }
                body.cancel()
            }
            guard !streamingSession.lifetime.isInvalidated else {
                throw MCPError.connectionClosed
            }
            try Task.checkCancellation()
            try await processHTTPResponse(httpResponse, sentSessionID: sentSessionID)
            return
        }

        let standaloneStreamDispatchWait: (signal: SessionIDSignal, clearHandshakeAuthGeneration: UInt64)?
        if handlesInitializedAtomically {
            standaloneStreamDispatchWait = try await completeInitializedNotification(
                sessionIDHeader: responseSessionID,
                inReplyTo: message,
                acceptSessionID: acceptSessionID,
                sentHandshakeGeneration: sentHandshakeGeneration,
                isPendingInitializeServerReply: isPendingInitializeServerReply,
                initializedInFlightToken: initializedInFlightToken)
        } else {
            standaloneStreamDispatchWait = nil
        }

        if httpResponse.statusCode != 202, HTTPMediaType.matchesResponseContentType(ContentType.sse, value: contentType) {
            logger.trace("Received SSE response, processing in streaming task")
            // The response this stream owes, if the POST carried a request.
            let awaited = message.requestID
            var lastEventID: String?
            var retry: Int?
            var responded = false
            var initializeSucceeded = false
            let initializeStreamToken: UInt64? =
                if isCandidateInitializeReply {
                    await nextInitializeStreamToken()
                } else {
                    nil
                }
            do {
                try await processSSE(
                    body, until: awaited,
                    eofGraceTimeout: snapshot.sseEOFGraceTimeout,
                    eofDrainHooks: snapshot.sseEOFDrainHooks,
                    onEventID: { lastEventID = $0.isEmpty ? nil : $0 },
                    onRetry: { retry = Self.clampedRetryInterval($0) },
                    onBeforeYieldMessage: initializeStreamToken == nil
                        ? nil
                        : { data in
                            guard let initializeStreamToken,
                                let pendingInitializeSessionID,
                                let serverRequestID = Self.incomingRequestID(in: data)
                            else { return }
                            await self.recordPendingInitializeServerRequest(
                                serverRequestID, sessionID: pendingInitializeSessionID,
                                streamToken: initializeStreamToken)
                        },
                    onResponse: { id, data in
                        guard id == awaited else { return false }
                        if isCandidateInitializeReply,
                            Self.isSuccessfulInitializeResponse(data, for: id)
                        {
                            try await self.beginAwaitingInitialized(
                                newSessionID: pendingInitializeSessionID, for: message, delivering: data)
                            initializeSucceeded = true
                            responded = true
                            return true
                        }
                        responded = true
                        return false
                    })
            } catch where awaited != nil && lastEventID != nil && !Task.isCancelled
                && !streamingSession.lifetime.isInvalidated && !Self.isOversizedEvent(error)
            {
                logger.debug(
                    "POST SSE stream failed before its response",
                    metadata: ["error": "\(LogRedaction.error(error))"])
            } catch {
                if let initializeStreamToken {
                    await clearPendingInitializeServerRequests(forStreamToken: initializeStreamToken)
                }
                throw error
            }
            if let awaited, !responded {
                do {
                    try checkActiveConnection()
                    try await resumeResponseStream(
                        after: lastEventID, retry: retry, awaiting: awaited, request: message,
                        sessionIDOverride: pendingInitializeSessionID,
                        latchResumedSessionID: isCandidateInitializeReply,
                        onBeforeYieldMessage: initializeStreamToken == nil
                            ? nil
                            : { data, replySessionID in
                                guard let initializeStreamToken,
                                    let effectiveSessionID = pendingInitializeSessionID ?? replySessionID,
                                    let serverRequestID = Self.incomingRequestID(in: data)
                                else { return }
                                await self.recordPendingInitializeServerRequest(
                                    serverRequestID, sessionID: effectiveSessionID,
                                    streamToken: initializeStreamToken)
                            },
                        onMatchingResponse: !isCandidateInitializeReply
                            ? nil
                            : { data, replySessionID in
                                guard Self.isSuccessfulInitializeResponse(data, for: awaited) else { return false }
                                try await self.beginAwaitingInitialized(
                                    newSessionID: pendingInitializeSessionID ?? replySessionID, for: message,
                                    delivering: data)
                                initializeSucceeded = true
                                return true
                            })
                } catch {
                    if let initializeStreamToken {
                        await clearPendingInitializeServerRequests(forStreamToken: initializeStreamToken)
                    }
                    throw error
                }
            }
            if let initializeStreamToken {
                await clearPendingInitializeServerRequests(forStreamToken: initializeStreamToken)
            }
            if isCandidateInitializeReply, !initializeSucceeded, pendingInitializeSessionID != nil {
                logger.debug("Ignoring Mcp-Session-Id on an initialize reply without a result")
            }
        } else if httpResponse.statusCode != 202, HTTPMediaType.matchesResponseContentType(ContentType.json, value: contentType) {
            // As on the SSE path, a body over the limit is not read whole:
            // the read stops past the limit, the request fails, and its
            // download is cancelled.
            guard httpResponse.expectedContentLength <= Int64(maximumMessageLength) else {
                body.cancel()
                throw MCPError.internalError(Self.sizeError(.jsonResponseBody, limit: maximumMessageLength))
            }
            let buffer = try await body.collect(limit: maximumMessageLength == .max ? .max : maximumMessageLength + 1)
            guard !streamingSession.lifetime.isInvalidated else {
                throw MCPError.connectionClosed
            }
            try Task.checkCancellation()
            guard buffer.count <= maximumMessageLength else {
                body.cancel()
                throw MCPError.internalError(Self.sizeError(.jsonResponseBody, limit: maximumMessageLength))
            }
            logger.trace("Received JSON response", metadata: ["size": "\(buffer.count)"])
            var deliveredInitializeResult = false
            if isCandidateInitializeReply, let requestID = message.requestID {
                if Self.isSuccessfulInitializeResponse(buffer, for: requestID) {
                    try await beginAwaitingInitialized(
                        newSessionID: pendingInitializeSessionID, for: message, delivering: buffer)
                    deliveredInitializeResult = true
                } else if pendingInitializeSessionID != nil {
                    logger.debug("Ignoring Mcp-Session-Id on an initialize reply without a result")
                }
            }
            if !deliveredInitializeResult {
                messageContinuation.yield(buffer)
            }
        } else if httpResponse.statusCode != 202 || message.requestID != nil {
            // 202 Accepted has no body: how a server accepts a notification or a response.
            // A request is owed JSON or SSE.
            if isCandidateInitializeReply, pendingInitializeSessionID != nil {
                logger.debug("Ignoring Mcp-Session-Id on an initialize reply without a result")
            }
            if httpResponse.statusCode == 202 {
                let metadata: Logger.Metadata? =
                    if let rawContentType, !rawContentType.isEmpty {
                        ["contentType": "\(LogRedaction.peerText(rawContentType))"]
                    } else {
                        nil
                    }
                logger.warning("Unexpected HTTP 202 Accepted for JSON-RPC request", metadata: metadata)
            } else {
                logger.warning("Unexpected content type: \(LogRedaction.peerText(rawContentType ?? ""))")
            }
            if let requestID = message.requestID {
                deliverStreamLoss(
                    for: requestID,
                    reason: httpResponse.statusCode == 202
                        ? "The server replied 202 Accepted to a request instead of a response"
                        : "The server replied to a request with an unexpected content type",
                    logWarning: false
                )
            }
        }

        if let standaloneStreamDispatchWait {
            try await awaitStandaloneStreamDispatch(
                standaloneStreamDispatchWait.signal,
                clearHandshakeAuthGeneration: standaloneStreamDispatchWait.clearHandshakeAuthGeneration)
        }
    }

    /// Transitions handshake state to `.awaitingInitialized`, records any session ID
    /// assigned by the `initialize` reply, replaces an already-open standalone GET
    /// stream from a superseded session, and yields the verified `InitializeResult`
    /// payload in the same actor turn so cancellation cannot commit handshake state
    /// without delivering the response.
    private func beginAwaitingInitialized(
        newSessionID: String?,
        for message: OutgoingMessage,
        delivering data: Data
    ) throws {
        guard isConnected else {
            throw MCPError.connectionClosed
        }
        try Task.checkCancellation()
        if acceptsSessionID(inReplyTo: message) {
            let replaceOpenStreamAfterInitialize =
                standaloneStreamOpen && streamingTask != nil && streamingTask?.isCancelled == false
            handshakeGeneration &+= 1
            handshakeState = .awaitingInitialized
            handshakeAuthRequestID = message.requestID
            awaitingInitializedTimedOut = false
            awaitingInitializedSignal?.signal()
            awaitingInitializedSignal = SessionIDSignal()
            clearInitializedInFlight()
            acceptedStandaloneStreamBinding = nil
            lastEventID = nil
            if let newSessionID {
                self.sessionID = newSessionID
                logger.debug("Session ID received")
            }
            if replaceOpenStreamAfterInitialize {
                // Stop an open standalone stream from a superseded session immediately so it
                // cannot deliver events for the old session while awaiting notifications/initialized.
                streamingTask?.cancel()
                streamingTask = nil
                standaloneStreamExited = false
                standaloneStreamHasDispatchedGET = false
                standaloneStreamOpen = false
                acceptedStandaloneStreamBinding = nil
                startStreamingIfNeeded()
            } else {
                // Wake any pre-initialize wait on sessionIDSignal so the loop transitions
                // directly to awaitingInitializedSignal with a single timeout.
                sessionIDSignal.signal()
            }
        }
        messageContinuation.yield(data)
    }

    /// Whether `data` is a JSON-RPC 2.0 `result` response (with an object `result`
    /// and no `error`) answering `requestID`.
    static func isSuccessfulInitializeResponse(_ data: Data, for requestID: ID) -> Bool {
        if let scanned = TopLevelJSONScanner.scan(data) {
            guard scanned.jsonrpcIs2_0,
                scanned.id == requestID,
                scanned.hasResult,
                !scanned.hasError,
                let resultRange = scanned.resultValueRange,
                resultRange.lowerBound < resultRange.upperBound,
                data[data.startIndex + resultRange.lowerBound] == 0x7B  // '{'
            else {
                return false
            }
            return true
        }
        guard let json = MCPJSON.jsonObject(with: data),
            json["jsonrpc"] as? String == "2.0",
            JSONRPCMessageKind.extractID(from: json) == requestID,
            json["result"] is [String: Any],
            json["error"] == nil
        else {
            return false
        }
        return true
    }

    /// The ID of an incoming server-to-client JSON-RPC 2.0 request (a message with
    /// `"jsonrpc": "2.0"`, a string `method`, a non-null `id`, and neither `result`
    /// nor `error`), or `nil`.
    static func incomingRequestID(in data: Data) -> ID? {
        if let scanned = TopLevelJSONScanner.scan(data) {
            guard scanned.jsonrpcIs2_0,
                scanned.method != nil,
                !scanned.hasResult,
                !scanned.hasError,
                let id = scanned.id
            else {
                return nil
            }
            return id
        }
        guard let json = MCPJSON.jsonObject(with: data),
            json["jsonrpc"] as? String == "2.0",
            json["method"] is String,
            json["result"] == nil,
            json["error"] == nil
        else {
            return nil
        }
        return JSONRPCMessageKind.extractID(from: json)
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
        Self.acceptsSessionID(
            inReplyTo: message,
            isStateless: isStateless,
            protocolVersion: protocolVersion,
            isAwaitingInitialized: handshakeState == .awaitingInitialized)
    }

    private static func acceptsSessionID(
        inReplyTo message: OutgoingMessage,
        isStateless: Bool,
        protocolVersion: String?,
        isAwaitingInitialized: Bool = false
    ) -> Bool {
        guard !isStateless else { return false }
        if message.method == Initialize.name, message.protocolVersion == nil { return true }
        if message.method == InitializedNotification.name, message.requestID == nil,
            message.protocolVersion == nil, isAwaitingInitialized
        {
            return true
        }
        return (message.protocolVersion ?? protocolVersion).map { Version.profile(for: $0).usesSessions } ?? true
    }

    /// Throws the error of a non-2xx reply to a POST that carried
    /// `sentSessionID` as its `Mcp-Session-Id`.
    private nonisolated func processHTTPResponse(_ response: HTTPURLResponse, sentSessionID: String?) async throws {
        switch response.statusCode {
        case 200..<300:
            return

        case 401:
            throw HTTPAuthenticationChallengeError(
                statusCode: response.statusCode,
                headers: Self.headers(of: response)
            )

        case 403:
            throw HTTPAuthenticationChallengeError(
                statusCode: response.statusCode,
                headers: Self.headers(of: response)
            )

        case 404 where sentSessionID != nil:
            await sessionExpired(sentSessionID)
            guard !streamingSession.lifetime.isInvalidated else {
                throw MCPError.connectionClosed
            }
            try Task.checkCancellation()
            throw Self.statusError(response, isSessionExpired: true)

        default:
            throw Self.statusError(response)
        }
    }

    /// The ``HTTPStatusError`` of `response`, as the transport throws it.
    private static func statusError(_ response: HTTPURLResponse, isSessionExpired: Bool = false) -> MCPError {
        .transportError(
            HTTPStatusError(
                statusCode: response.statusCode, headers: Self.headers(of: response),
                isSessionExpired: isSessionExpired))
    }

    /// Sets the authorizer's headers for the final URL and method of `request`.
    private nonisolated func applyAuthorization(to request: inout URLRequest) async throws {
        guard let authorizer else { return }
        let headers = try await authorizer.authorizationHeaders(
            for: request.url ?? endpoint, method: request.httpMethod ?? "POST")
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
    }

    /// Sets `Mcp-Session-Id` to `override` (if provided) or the current session ID,
    /// or removes it on a connection without one.
    private func setSessionHeader(on request: inout URLRequest, override: String? = nil) {
        Self.setSessionHeader(on: &request, isStateless: isStateless, sessionID: override ?? sessionID)
    }

    private static func setSessionHeader(on request: inout URLRequest, isStateless: Bool, sessionID: String?) {
        request.setValue(isStateless ? nil : sessionID, forHTTPHeaderField: HTTPHeaderName.sessionID)
    }

    /// Shows the authorizer the headers of a response to `request`, for the
    /// URL that answered (a DPoP nonce belongs to its origin).
    private nonisolated func noteResponse(_ response: URLResponse, to request: URLRequest) async {
        guard let authorizer, let response = response as? HTTPURLResponse else { return }
        await authorizer.didReceiveResponse(
            headers: Self.headers(of: response), for: response.url ?? request.url ?? endpoint)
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

    private static func mapAuthenticationChallengeError(_ error: HTTPAuthenticationChallengeError) -> MCPError {
        .transportError(HTTPStatusError(statusCode: error.statusCode, headers: error.headers))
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
    private nonisolated func deliverErrorResponse(
        _ body: Data, contentType: String, status: Int, request message: OutgoingMessage, sentSessionID: String?
    ) async -> Bool {
        guard HTTPMediaType.matchesResponseContentType(ContentType.json, value: contentType),
            let requestID = message.requestID,
            let json = MCPJSON.jsonObject(with: body),
            json["error"] is [String: Any], json["result"] == nil,
            JSONRPCMessageKind.extractID(from: json) == requestID
        else { return false }
        if status == 404 {
            await sessionExpired(sentSessionID)
        }
        guard !streamingSession.lifetime.isInvalidated, !Task.isCancelled else { return false }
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
        guard isConnected, let sentSessionID else { return }
        logger.warning("Session has expired")
        guard sessionID == sentSessionID else { return }
        sessionID = nil
        resetHandshakeState()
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

    /// Thrown by `finishEventStreamRequest` when a standalone GET finished
    /// authorization/modification while handshake initialization was still pending.
    private struct DeferredForInitialization: Error {}

    /// What the GET stream loop reads from the transport before each step:
    /// `nil` once the transport is disconnected, serves a revision without
    /// sessions, or has replaced this stream generation.
    private func listenState(generation: UInt64) -> (isReady: Bool, retryInterval: Int, awaitingSignal: SessionIDSignal?)? {
        guard isConnected && usesSessions && standaloneStreamGeneration == generation else { return nil }
        let awaiting = (sessionIDWaitTimeout > .zero && handshakeState == .awaitingInitialized && !awaitingInitializedTimedOut)
            ? awaitingInitializedSignal : nil
        return (isReadyForStandaloneStream, retryInterval, awaiting)
    }

    private func initializedInFlightWaiter(generation: UInt64) -> SessionIDSignal? {
        guard isConnected, usesSessions, standaloneStreamGeneration == generation,
            sessionIDWaitTimeout > .zero,
            handshakeState != .initialized,
            !activeInitializedInFlightTokens.isEmpty
        else { return nil }
        return initializedInFlightSignal
    }

    private func markAwaitingInitializedTimedOut(matching signal: SessionIDSignal?, generation: UInt64) -> Bool {
        guard standaloneStreamGeneration == generation, let signal, awaitingInitializedSignal === signal else {
            return false
        }
        awaitingInitializedTimedOut = true
        return handshakeState != .initialized && !activeInitializedInFlightTokens.isEmpty
    }

    private func markStandaloneStreamClosed(generation: UInt64) {
        guard standaloneStreamGeneration == generation else { return }
        standaloneStreamOpen = false
    }

    private func markStandaloneStreamExited(generation: UInt64) {
        guard standaloneStreamGeneration == generation else { return }
        standaloneStreamOpen = false
        standaloneStreamExited = true
        standaloneStreamDispatchedSignal?.signal()
    }

    private func signalStandaloneStreamDispatched(generation: UInt64?) {
        guard generation == nil || standaloneStreamGeneration == generation else { return }
        standaloneStreamDispatchedSignal?.signal()
    }

    /// Waits while handshake initialization is pending (`awaitingInitialized` or an in-flight
    /// `POST notifications/initialized`). Returns the current `listenState`, or `nil` when
    /// cancelled, disconnected, switched to stateless, or superseded by a newer generation.
    private static func waitForPendingInitialization(
        _ reference: WeakReference, generation: UInt64, timeout: Duration, sleeper: AsyncSleeper, logger: Logger
    ) async -> (isReady: Bool, retryInterval: Int, awaitingSignal: SessionIDSignal?)? {
        while !Task.isCancelled {
            guard let state = await reference.transport?.listenState(generation: generation) else {
                return nil
            }
            if timeout > .zero {
                if let awaiting = state.awaitingSignal {
                    if await awaiting.wait(timeout: timeout, sleeper: sleeper) == .timedOut {
                        let hasInFlight =
                            await reference.transport?.markAwaitingInitializedTimedOut(
                                matching: awaiting, generation: generation) ?? false
                        if hasInFlight {
                            logger.debug(
                                "⏱️ Timeout waiting for notifications/initialized (\(timeout)); waiting for in-flight notifications/initialized to complete"
                            )
                        } else {
                            logger.warning(
                                "⏱️ Timeout waiting for notifications/initialized (\(timeout)). SSE stream will proceed anyway."
                            )
                        }
                    }
                    continue
                }
                if let inFlight = await reference.transport?.initializedInFlightWaiter(generation: generation) {
                    logger.debug("⏳ Waiting for in-flight notifications/initialized response before opening standalone GET")
                    _ = await inFlight.wait(timeout: nil, sleeper: sleeper)
                    continue
                }
            }
            return state
        }
        return nil
    }

    /// The standalone GET stream loop. It holds `reference`'s transport only
    /// for one step (building the GET, reading its response's status, one
    /// event), never while it waits for session initialization, for the
    /// authorizer or the response headers, sleeps before reconnecting or waits
    /// for the next event, so a transport dropped without ``disconnect()`` is
    /// released; the loop then ends.
    private static func listenForServerEvents(
        _ reference: WeakReference, generation: UInt64, sessionIDSignal: SessionIDSignal, timeout: Duration,
        sleeper: AsyncSleeper, maximumMessageLength: Int, logger: Logger
    ) async {
        guard let initial = await reference.transport?.listenState(generation: generation) else {
            await reference.transport?.markStandaloneStreamExited(generation: generation)
            return
        }

        if !initial.isReady, initial.awaitingSignal == nil, timeout > .zero {
            logger.debug("⏳ Waiting for session initialization (timeout: \(timeout))...")

            let startTime = Date()
            if await sessionIDSignal.wait(timeout: timeout, sleeper: sleeper) == .timedOut {
                logger.warning("⏱️ Timeout waiting for session initialization (\(timeout)). SSE stream will proceed anyway.")
            } else if await reference.transport?.listenState(generation: generation)?.isReady == true {
                let elapsed = Date().timeIntervalSince(startTime)
                logger.debug("✓ Session ready after \(Int(elapsed * 1000))ms, proceeding with SSE connection")
            }
        } else if initial.isReady {
            logger.debug("✓ Session already ready, proceeding with SSE connection immediately")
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

        while !Task.isCancelled,
            let currentState = await waitForPendingInitialization(
                reference, generation: generation, timeout: timeout, sleeper: sleeper, logger: logger)
        {
            attemptCount += 1
            logger.debug("🔄 SSE retry loop iteration", metadata: [
                "attempt": "\(attemptCount)",
                "isFirstAttempt": "\(isFirstAttempt)"
            ])

            do {
                if !isFirstAttempt {
                    let delayMs = jitteredReconnectDelay(
                        retryInterval: currentState.retryInterval, consecutiveFailures: consecutiveFailures)
                    logger.debug("⏳ Waiting before SSE reconnection", metadata: ["retryMs": "\(delayMs)"])
                    try await sleeper.sleepFor(.milliseconds(delayMs))
                    logger.debug("✓ Wait complete, reconnecting now")
                    // Re-check after backoff sleep in case `initialize` completed during the wait.
                    guard await waitForPendingInitialization(
                        reference, generation: generation, timeout: timeout, sleeper: sleeper, logger: logger) != nil
                    else {
                        break
                    }
                }
                isFirstAttempt = false

                logger.debug("📡 Calling connectToEventStream (attempt #\(attemptCount))")

                let receivedEvents = try await connectToEventStream(
                    reference, generation: generation, maximumMessageLength: maximumMessageLength, logger: logger)
                consecutiveFailures = receivedEvents ? 0 : consecutiveFailures + 1

                // `nil` once the transport is released, disconnected, or superseded.
                // From the second consecutive failure the sleep is jittered: report the
                // upper bound, which is what `reconnectDelay` returns.
                let willRetryAfter = await reference.transport?.listenState(generation: generation).map {
                    let delay = reconnectDelay(
                        retryInterval: $0.retryInterval, consecutiveFailures: consecutiveFailures)
                    return consecutiveFailures > 1 ? "up to \(delay)ms" : "\(delay)ms"
                }
                logger.info("🔌 SSE stream closed gracefully, will reconnect", metadata: [
                    "attempt": "\(attemptCount)",
                    "willRetryAfter": "\(willRetryAfter ?? "none")"
                ])
            } catch is DeferredForInitialization {
                // `initialize` completed while this GET was awaiting authorization/modification;
                // loop immediately to wait for `notifications/initialized` without backoff.
                isFirstAttempt = true
                logger.debug("⏳ Deferring standalone GET until notifications/initialized completes")
                continue
            } catch {
                await reference.transport?.signalStandaloneStreamDispatched(generation: generation)
                consecutiveFailures += 1
                if !Task.isCancelled {
                    logger.error("❌ SSE connection error (attempt #\(attemptCount)): \(LogRedaction.error(error))")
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

        await reference.transport?.markStandaloneStreamExited(generation: generation)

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
        _ reference: WeakReference, generation: UInt64, maximumMessageLength: Int, logger: Logger
    ) async throws -> Bool {
        guard let stream = try await openStandaloneStream(reference, generation: generation, logger: logger) else {
            await reference.transport?.signalStandaloneStreamDispatched(generation: generation)
            return false
        }

        logger.debug("📥 Starting SSE event processing")
        var eventCount = 0
        do {
            for try await event in ChunkedServerSentEvents(body: stream, maximumMessageLength: maximumMessageLength) {
                eventCount += 1

                if Task.isCancelled {
                    logger.debug("⏹️ SSE processing cancelled", metadata: ["eventsProcessed": "\(eventCount)"])
                    break
                }

                guard await reference.transport?.receiveStandaloneEvent(event, generation: generation) == true else {
                    if reference.transport == nil {
                        logger.debug("⏹️ Transport released, closing the SSE stream")
                    } else {
                        logger.debug("⏹️ Standalone SSE stream no longer active, closing the SSE stream")
                    }
                    stream.cancel()
                    break
                }
            }
        } catch is ServerSentEventParser.LineTooLong {
            // A resumption would replay the same event: the next connection
            // opens a fresh stream instead, and the event is lost.
            await reference.transport?.markStandaloneStreamClosed(generation: generation)
            await reference.transport?.dropStandaloneResumePoint(generation: generation)
            throw MCPError.internalError(Self.sizeError(.sseLine, limit: maximumMessageLength))
        } catch is ServerSentEventParser.EventTooLong {
            await reference.transport?.markStandaloneStreamClosed(generation: generation)
            await reference.transport?.dropStandaloneResumePoint(generation: generation)
            throw MCPError.internalError(Self.sizeError(.sseEventData, limit: maximumMessageLength))
        } catch {
            await reference.transport?.markStandaloneStreamClosed(generation: generation)
            throw error
        }

        await reference.transport?.markStandaloneStreamClosed(generation: generation)
        logger.debug("✓ SSE event stream completed", metadata: ["eventsProcessed": "\(eventCount)"])
        return eventCount > 0
    }

    /// Opens the standalone GET stream: its body once the server accepted
    /// it, `nil` when the transport is not connected, serves a revision
    /// without sessions, has superseded `generation`, or was released.
    /// It holds `reference`'s transport only while it reads or records state,
    /// not while it waits for the authorizer or the response headers.
    private static func openStandaloneStream(
        _ reference: WeakReference, generation: UInt64, logger: Logger
    ) async throws -> ResponseBody? {
        guard let resumeFrom = await reference.transport?.standaloneStreamStart(generation: generation) else {
            if reference.transport == nil {
                logger.debug("⚠️ Skipping connectToEventStream - transport released")
            } else {
                logger.debug("⚠️ Skipping connectToEventStream - standalone stream no longer active")
            }
            return nil
        }
        let onRequestResumed: (@Sendable () -> Void)?
        if let signal = resumeFrom.dispatchedSignal {
            onRequestResumed = { signal.signal() }
        } else {
            onRequestResumed = nil
        }
        guard
            let reply = try await openEventStream(
                reference, lastEventID: resumeFrom.lastEventID, protocolVersion: resumeFrom.protocolVersion,
                generation: generation,
                initialAuthRequestID: resumeFrom.handshakeAuthRequestID,
                onRequestResumed: onRequestResumed)
        else { return nil }
        guard try await reference.transport?.acceptStandaloneStream(reply, generation: generation) != nil else {
            logger.debug("⏹️ Transport released, closing the SSE stream")
            reply.stream.cancel()
            return nil
        }
        return reply.stream
    }

    /// Reads what the standalone GET stream resumes from: `nil` when the
    /// transport is not connected, serves a revision without sessions, or
    /// has replaced this stream generation.
    private func standaloneStreamStart(generation: UInt64) -> (
        lastEventID: String?, protocolVersion: String?, dispatchedSignal: SessionIDSignal?,
        handshakeAuthRequestID: ID?
    )? {
        guard isConnected && usesSessions && standaloneStreamGeneration == generation else { return nil }

        if lastEventID != nil {
            logger.debug("→ Resuming SSE stream with Last-Event-ID")
        } else {
            logger.info("→ Connecting to SSE stream (no last event ID to resume from)")
        }
        let authID: ID? =
            (handshakeState == .initialized && standaloneStreamDispatchedSignal?.isSignalled == false)
            ? handshakeAuthRequestID
            : nil
        return (lastEventID, protocolVersion, standaloneStreamDispatchedSignal, authID)
    }

    /// Records the reply to the standalone GET: its session ID, or why the
    /// server refused the stream, which it throws. Cancels `reply.stream` and
    /// throws `CancellationError` if the transport disconnected, serves a
    /// revision without sessions, was superseded by a newer stream generation,
    /// or the calling stream task was cancelled. Throws `DeferredForInitialization`
    /// if a newer handshake began while this GET was in flight.
    func acceptStandaloneStream(_ reply: EventStreamReply, generation: UInt64? = nil) throws {
        // A cancelled or superseded stream task must not touch the state of a newer stream.
        guard isConnected, usesSessions, !Task.isCancelled,
            generation == nil || standaloneStreamGeneration == generation
        else {
            reply.stream.cancel()
            throw CancellationError()
        }
        // A pre-initialize GET whose reply arrived after a newer initialize began must not
        // clobber the new session ID or suppress stream replacement.
        if let sentHandshakeGeneration = reply.sentHandshakeGeneration,
            sentHandshakeGeneration != handshakeGeneration
        {
            reply.stream.cancel()
            throw DeferredForInitialization()
        }
        guard reply.statusCode == 200 else {
            reply.stream.cancel()
            if reply.statusCode == 405 {
                self.standaloneStreamExited = true
                self.streamingTask?.cancel()
            }
            // The session ID stays: the next request carries it, gets the
            // 404 the server must send for it, and reports the expiry to
            // its caller.
            if reply.statusCode == 404, reply.sentSessionID != nil {
                self.standaloneStreamExited = true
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
        guard Self.acceptsEventStreamContentType(reply.contentType) else {
            reply.stream.cancel()
            let sanitized = MCPRequestHeaders.sanitized(reply.contentType ?? "")
            throw MCPError.internalError("Unexpected content type on SSE stream: \(sanitized)")
        }

        if let newSessionID = reply.sessionID {
            if reply.acceptSessionID {
                let wasReady = isReadyForStandaloneStream
                self.sessionID = newSessionID
                if !wasReady, isReadyForStandaloneStream {
                    triggerSessionReadySignal()
                }
                logger.debug("Session ID received")
            } else {
                logger.warning("Ignoring Mcp-Session-Id on a GET stream redirected across origins")
            }
        }

        standaloneStreamOpen = true
        if reply.acceptSessionID {
            acceptedStandaloneStreamBinding = (handshakeGeneration, reply.sessionID ?? reply.sentSessionID)
        } else {
            acceptedStandaloneStreamBinding = nil
        }
    }

    /// Forgets the standalone stream's last event ID after an event too
    /// large to read, so that the next GET does not replay it.
    private func dropStandaloneResumePoint(generation: UInt64) {
        guard standaloneStreamGeneration == generation else { return }
        lastEventID = nil
    }

    /// Handles one event of the standalone GET stream, as ``processSSE(_:until:eofGraceTimeout:eofDrainHooks:onEventID:onRetry:onMessage:onBeforeYieldMessage:onResponse:)``
    /// does: records its ID and retry interval and yields its message.
    private func receiveStandaloneEvent(_ event: ServerSentEvent, generation: UInt64) -> Bool {
        guard isConnected && usesSessions && standaloneStreamGeneration == generation else { return false }
        logger.trace(
            "SSE event received",
            metadata: [
                "type": "\(LogRedaction.peerText(event.event ?? "message"))",
                "hasID": "\(event.id.map { !$0.isEmpty } ?? false)",
            ]
        )

        // An empty `id` resets the last event ID.
        if let eventID = event.id {
            lastEventID = eventID.isEmpty ? nil : eventID
            logger.debug(
                eventID.isEmpty ? "Cleared event ID for resumability" : "Stored event ID for resumability"
            )
        }

        if let retry = event.retry {
            retryInterval = Self.clampedRetryInterval(retry)
            logger.debug("SSE retry interval updated", metadata: ["retryMs": "\(retry)"])
        }

        if !event.dataBytes.isEmpty {
            messageContinuation.yield(event.dataBytes)
        }
        return true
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
        /// The `handshakeGeneration` captured when a standalone GET was dispatched, or `nil` for non-standalone streams.
        let sentHandshakeGeneration: UInt64?

        init(
            stream: ResponseBody,
            statusCode: Int,
            headers: [String: String],
            sessionID: String?,
            sentSessionID: String?,
            acceptSessionID: Bool = true,
            sentHandshakeGeneration: UInt64? = nil
        ) {
            self.stream = stream
            self.statusCode = statusCode
            self.headers = headers
            self.sessionID = sessionID
            self.sentSessionID = sentSessionID
            self.acceptSessionID = acceptSessionID
            self.sentHandshakeGeneration = sentHandshakeGeneration
        }

        /// The raw `Content-Type` header value, if present.
        var contentType: String? {
            headers.first { $0.key.caseInsensitiveCompare(HTTPHeaderName.contentType) == .orderedSame }?.value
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
    private func eventStreamBaseRequest(
        lastEventID: String?, protocolVersion: String?, sessionIDOverride: String? = nil
    ) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = effectiveListenIdleTimeout
        request.addValue(ContentType.sse, forHTTPHeaderField: HTTPHeaderName.accept)
        request.addValue("no-cache", forHTTPHeaderField: HTTPHeaderName.cacheControl)
        if let protocolVersion {
            request.addValue(protocolVersion, forHTTPHeaderField: HTTPHeaderName.protocolVersion)
        }
        setSessionHeader(on: &request, override: sessionIDOverride)
        if let lastEventID {
            request.addValue(lastEventID, forHTTPHeaderField: HTTPHeaderName.lastEventID)
        }
        return request
    }

    /// `request` once the `requestModifier` and the authorizer are done with
    /// it: with the session ID current now.
    private func finishEventStreamRequest(
        _ request: URLRequest, isStandalone: Bool, generation: UInt64?, sessionIDOverride: String? = nil
    ) throws -> (request: URLRequest, handshakeGeneration: UInt64) {
        // disconnect() may have run, and the session ID may have changed,
        // while the modifier and the authorizer were awaited.
        guard isConnected else {
            throw notConnectedError
        }
        if isStandalone {
            guard usesSessions, !Task.isCancelled else {
                throw CancellationError()
            }
            if let generation, standaloneStreamGeneration != generation {
                throw CancellationError()
            }
            if sessionIDWaitTimeout > .zero,
                (handshakeState == .awaitingInitialized && !awaitingInitializedTimedOut)
                    || (handshakeState != .initialized && !activeInitializedInFlightTokens.isEmpty)
            {
                throw DeferredForInitialization()
            }
            standaloneStreamHasDispatchedGET = true
        }
        var request = request
        setSessionHeader(on: &request, override: sessionIDOverride)
        HTTPRedirect.addingCredentials(configurationCredentials, to: &request)
        return (request, handshakeGeneration)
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
        requestID: ID? = nil,
        generation: UInt64? = nil,
        sessionIDOverride: String? = nil,
        initialAuthRequestID: ID? = nil,
        onRequestResumed: (@Sendable () -> Void)? = nil
    ) async throws -> EventStreamReply? {
        guard let inputs = await reference.transport?.eventStreamInputs else { return nil }
        if let authorizer = inputs.authorizer {
            try Self.requireAuthorizableEndpoint(inputs.endpoint)
            do {
                try await Self.authorizingEventStream(
                    reference, requestID: requestID ?? initialAuthRequestID
                ) {
                    try await authorizer.prepare(for: inputs.endpoint, session: inputs.session)
                }
            } catch {
                throw Self.authorizerError(error)
            }
        }
        var attempts = 0
        var retriedNonce = false
        while true {
            let attemptAuthRequestID = requestID ?? (attempts == 0 && !retriedNonce ? initialAuthRequestID : nil)
            guard
                var request = await reference.transport?.eventStreamBaseRequest(
                    lastEventID: lastEventID, protocolVersion: protocolVersion,
                    sessionIDOverride: sessionIDOverride)
            else { return nil }
            if let requestModifier = inputs.requestModifier {
                do {
                    let unmodified = request
                    request = try await Self.authorizingEventStream(
                        reference, requestID: attemptAuthRequestID
                    ) {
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
                    let headers = try await Self.authorizingEventStream(
                        reference, requestID: attemptAuthRequestID
                    ) {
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
            guard
                let finished = try await reference.transport?.finishEventStreamRequest(
                    request, isStandalone: requestID == nil, generation: generation,
                    sessionIDOverride: sessionIDOverride)
            else {
                return nil
            }
            request = finished.request
            let sentHandshakeGeneration: UInt64? = requestID == nil ? finished.handshakeGeneration : nil
            let (stream, response) = try await inputs.session.responseBody(
                for: request,
                streaming: inputs.streamingSession,
                maximumBytesForResponse: Self.eventStreamResponseByteLimit(for:),
                onResumed: onRequestResumed)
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
                    acceptSessionID: stream.redirectChain.leftOrigin == nil,
                    sentHandshakeGeneration: sentHandshakeGeneration)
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

    /// Bounded grace window to let a POST SSE response reach HTTP EOF cleanly
    /// after delivering its awaited JSON-RPC response, preserving HTTP/1.1
    /// keep-alive connection pooling before falling back to cancelling the task.
    static let sseEOFGraceTimeout: Duration = .milliseconds(100)

    /// Test hooks around the post-response SSE EOF drain in `processSSE`.
    struct SSEEOFDrainHooks: Sendable {
        /// Runs after yielding the awaited response and before the pre-drain cancellation/invalidation check.
        var onBeforeDrain: (@Sendable () async -> Void)?
        /// Runs only once the pre-drain check passes and the EOF drain actually starts.
        var onEnterDrain: (@Sendable () -> Void)?
    }

    /// Test override for ``sseEOFGraceTimeout``.
    private var sseEOFGraceTimeoutOverride: Duration?

    /// Test hooks for deterministic EOF-drain coverage.
    private var sseEOFDrainHooks: SSEEOFDrainHooks?

    /// Overrides the POST SSE EOF grace timeout in tests.
    func setSSEEOFGraceTimeout(_ timeout: Duration?) {
        self.sseEOFGraceTimeoutOverride = timeout
    }

    /// Sets test hooks around the POST SSE EOF drain.
    func setSSEEOFDrainHooks(_ hooks: SSEEOFDrainHooks?) {
        self.sseEOFDrainHooks = hooks
    }

    private struct ResumptionConfig: Sendable {
        let isStateless: Bool
        let protocolVersion: String?
        let maxTotalResumptions: Int
        let seenEventIDLimit: Int
        let sseEOFGraceTimeout: Duration
        let sseEOFDrainHooks: SSEEOFDrainHooks?
    }

    private var resumptionConfig: ResumptionConfig {
        ResumptionConfig(
            isStateless: isStateless,
            protocolVersion: protocolVersion,
            maxTotalResumptions: max(0, maxTotalStreamResumptionsOverride ?? Self.maxTotalStreamResumptions),
            seenEventIDLimit: max(1, maxSeenEventIDsOverride ?? Self.maxSeenEventIDs),
            sseEOFGraceTimeout: sseEOFGraceTimeoutOverride ?? Self.sseEOFGraceTimeout,
            sseEOFDrainHooks: sseEOFDrainHooks
        )
    }

    /// Throws `MCPError.connectionClosed` if `disconnect()` invalidated the
    /// session, or `CancellationError` if the current task was cancelled.
    /// Checking invalidation before cancellation ensures disconnect wakes
    /// report `connectionClosed` rather than `CancellationError`.
    private nonisolated func checkActiveConnection() throws {
        guard !streamingSession.lifetime.isInvalidated else {
            throw MCPError.connectionClosed
        }
        try Task.checkCancellation()
    }

    /// Resumes a POST stream that ended before its response (2025-11-25
    /// resumability, SEP-1699): a GET with the stream's own last event ID,
    /// repeated while the server closes the stream again. Without an event
    /// ID, when the server refuses the GET, or once the consecutive or total
    /// resumption cap is reached, the request fails with an error instead of
    /// waiting forever. Revisions without sessions (2026-07-28) have no
    /// resumability: the request fails at once.
    private nonisolated func resumeResponseStream(
        after eventID: String?, retry: Int?, awaiting id: ID, request message: OutgoingMessage,
        sessionIDOverride: String? = nil,
        latchResumedSessionID: Bool = false,
        onBeforeYieldMessage: ((Data, String?) async -> Void)? = nil,
        onMatchingResponse: ((Data, String?) async throws -> Bool)? = nil
    ) async throws {
        let config = await resumptionConfig
        try checkActiveConnection()
        let version: String? = message.protocolVersion ?? config.protocolVersion ?? Version.latestHandshake
        guard !config.isStateless, version.map({ Version.profile(for: $0).usesSessions }) ?? true else {
            deliverStreamLoss(for: id, reason: "The server closed the response stream without a response")
            return
        }
        var activeSessionIDOverride = sessionIDOverride
        var lastEventID = eventID
        var lastEventIDDigest: SHA256Digest?
        var retry = retry
        var attempts = 0
        var totalAttempts = 0
        var refused = false
        let maxTotalResumptions = config.maxTotalResumptions
        // The event IDs the client has seen: the points it resumed from and
        // those of the messages the resumed streams delivered. Bounded in
        // size so a misbehaving server cannot grow memory unboundedly.
        var seenEventIDs = BoundedEventIDSet(capacity: config.seenEventIDLimit)
        while let resumeFrom = lastEventID,
            attempts < Self.maxStreamResumptions,
            totalAttempts < maxTotalResumptions
        {
            try checkActiveConnection()
            attempts += 1
            totalAttempts += 1
            let resumeDigest = lastEventIDDigest ?? BoundedEventIDSet.digest(for: resumeFrom)
            lastEventIDDigest = resumeDigest
            seenEventIDs.insert(digest: resumeDigest)
            let sleepMs: Int = if let retry { retry } else { await retryInterval }
            do {
                try await Task.sleep(for: .milliseconds(sleepMs))
            } catch {
                try checkActiveConnection()
                throw error
            }
            try checkActiveConnection()
            logger.debug(
                "Resuming a response stream",
                metadata: [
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
                        requestID: id,
                        sessionIDOverride: activeSessionIDOverride
                    )
                else { return }
                reply = opened
            } catch {
                try checkActiveConnection()
                if error is MCPError || error is CancellationError {
                    throw error
                }
                // A dropped connection is when resuming matters. Refusals,
                // authorization failures and a closed transport are MCPErrors
                // and still fail the request.
                logger.debug("Resuming a response stream failed", metadata: ["error": "\(LogRedaction.error(error))"])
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
            guard Self.acceptsEventStreamContentType(reply.contentType) else {
                reply.stream.cancel()
                refused = true
                logger.warning(
                    "The server answered a response stream resumption with an unexpected content type",
                    metadata: ["contentType": "\(MCPRequestHeaders.sanitized(reply.contentType ?? ""))"])
                break
            }
            defer { reply.stream.cancel() }
            if latchResumedSessionID, activeSessionIDOverride == nil,
                reply.acceptSessionID, let replySessionID = reply.sessionID
            {
                activeSessionIDOverride = replySessionID
            }
            var responded = false
            var progressed = false
            do {
                try await processSSE(
                    reply.stream, until: id,
                    eofGraceTimeout: config.sseEOFGraceTimeout,
                    eofDrainHooks: config.sseEOFDrainHooks,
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
                    onBeforeYieldMessage: onBeforeYieldMessage.map { callback in
                        { data in await callback(data, activeSessionIDOverride) }
                    },
                    onResponse: { responseID, data in
                        guard responseID == id else { return false }
                        let delivered = try await onMatchingResponse?(data, activeSessionIDOverride) ?? false
                        responded = true
                        return delivered
                    })
            } catch {
                try checkActiveConnection()
                // The replay would fail the same way.
                if Self.isOversizedEvent(error) { throw error }
                logger.debug("Resumed response stream failed", metadata: ["error": "\(LogRedaction.error(error))"])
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
        // A cancelled read or closed transport does not deliver a stream-loss error.
        try checkActiveConnection()
        if !refused, lastEventID != nil, totalAttempts >= maxTotalResumptions {
            logger.warning(
                "Response stream total resumption limit reached",
                metadata: [
                    "requestID": "\(LogRedaction.peerID(id))",
                    "totalAttempts": "\(totalAttempts)",
                    "maxTotalResumptions": "\(maxTotalResumptions)",
                ])
        }
        deliverStreamLoss(
            for: id,
            reason: eventID != nil
                ? "The response stream could not be resumed"
                : "The server closed the response stream without a response or an event ID to resume from")
    }

    /// Fails the request of a response stream that cannot be resumed.
    private nonisolated func deliverStreamLoss(for requestID: ID, reason: String, logWarning: Bool = true) {
        let jsonID: Any =
            switch requestID {
            case .string(let s): s
            case .number(let n): n
            }
        let error: [String: Any] = [
            "jsonrpc": "2.0", "id": jsonID,
            "error": ["code": MCPError.internalError(nil).code.rawValue, "message": reason],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: error) else { return }
        if logWarning {
            logger.warning("\(reason)")
        }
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
    /// `retry`, `onMessage` each message, `onBeforeYieldMessage` each payload
    /// before yielding, and `onResponse` the ID and raw payload of each
    /// response when `until` is set (returning `true` when `onResponse`
    /// already delivered the payload to `messageContinuation`). With `until`,
    /// once that response is delivered reading drains to EOF for up to
    /// `eofGraceTimeout` (cancelling immediately on any trailing event) so
    /// HTTP/1.1 keep-alive connections are reused cleanly. Messages are only
    /// parsed for their ID when `until` is set. Returns whether any event
    /// arrived. A line or event over the configured limit throws
    /// `MCPError.internalError` with a limit-specific diagnostic.
    @discardableResult
    private nonisolated func processSSE(
        _ stream: ResponseBody,
        until responseID: ID? = nil,
        eofGraceTimeout: Duration = HTTPClientTransport.sseEOFGraceTimeout,
        eofDrainHooks: SSEEOFDrainHooks? = nil,
        onEventID: (String) -> Void = { _ in },
        onRetry: (Int) -> Void = { _ in },
        onMessage: () -> Void = {},
        onBeforeYieldMessage: ((Data) async -> Void)? = nil,
        onResponse: (ID, Data) async throws -> Bool = { _, _ in false }
    ) async throws -> Bool {
        logger.debug("📥 Starting SSE event processing")
        var eventCount = 0
        var hadDataEvent = false

        do {
            var events = ChunkedServerSentEvents(
                body: stream, maximumMessageLength: maximumMessageLength
            ).makeAsyncIterator()
            while let event = try await events.next() {
                eventCount += 1

                guard !streamingSession.lifetime.isInvalidated else {
                    throw MCPError.connectionClosed
                }
                if Task.isCancelled {
                    logger.debug("⏹️ SSE processing cancelled", metadata: ["eventsProcessed": "\(eventCount)"])
                    throw CancellationError()
                }

                logger.trace(
                    "SSE event received",
                    metadata: [
                        "type": "\(LogRedaction.peerText(event.event ?? "message"))",
                        "hasID": "\(event.id.map { !$0.isEmpty } ?? false)",
                    ]
                )

                // An empty `id` resets the last event ID.
                if let eventID = event.id {
                    onEventID(eventID)
                    logger.debug(
                        eventID.isEmpty ? "Cleared event ID for resumability" : "Stored event ID for resumability"
                    )
                }

                if let retry = event.retry {
                    onRetry(retry)
                    logger.debug("SSE retry interval updated", metadata: ["retryMs": "\(retry)"])
                }

                if !event.dataBytes.isEmpty {
                    let data = event.dataBytes
                    hadDataEvent = true
                    onMessage()
                    if let onBeforeYieldMessage {
                        await onBeforeYieldMessage(data)
                    }
                    var alreadyDelivered = false
                    var delivered: ID?
                    if responseID != nil,
                        let id = Self.answeredRequestID(in: data)
                    {
                        alreadyDelivered = try await onResponse(id, data)
                        delivered = id
                    }
                    if !alreadyDelivered {
                        guard !streamingSession.lifetime.isInvalidated else {
                            throw MCPError.connectionClosed
                        }
                        try Task.checkCancellation()
                        messageContinuation.yield(data)
                    }
                    if let responseID, delivered == responseID {
                        if !stream.isCompleted {
                            if let onBeforeDrain = eofDrainHooks?.onBeforeDrain {
                                await onBeforeDrain()
                            }
                            // `disconnect()` cancels the POST task too; checking `isInvalidated`
                            // covers the window between `markInvalidated()` and `post.task.cancel()`.
                            if Task.isCancelled || streamingSession.lifetime.isInvalidated {
                                stream.cancel()
                            } else {
                                eofDrainHooks?.onEnterDrain?()
                                // Let a normal server close the HTTP chunked response cleanly so
                                // URLSession can return the TCP socket to its HTTP/1.1 keep-alive
                                // pool; cancel promptly on a trailing event or grace timeout.
                                let drainTimer = Task {
                                    try await Task.sleep(for: eofGraceTimeout)
                                    stream.cancel()
                                }
                                defer { drainTimer.cancel() }
                                if (try? await events.next()) != nil {
                                    stream.cancel()
                                }
                            }
                        }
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
    /// A response's ID, read like ``JSONRPCMessageKind`` IDs; `nil` for
    /// requests, notifications, and batches.
    let responseID: ID?
    /// The method name, as sent.
    let method: String?
    /// The `Mcp-Name` value: `params.name`, `params.uri` or `params.taskId`
    /// by method.
    let nameValue: String?
    /// `params._meta["io.modelcontextprotocol/protocolVersion"]`.
    let protocolVersion: String?
    /// The `requestId` of a `notifications/cancelled` message.
    let cancelledRequestID: ID?

    /// Whether the message is a single notification or response; `false` for
    /// requests and batches.
    var isNotificationOrResponse: Bool {
        responseID != nil || (method != nil && requestID == nil)
    }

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

    private init(
        data: Data,
        requestID: ID?,
        responseID: ID?,
        method: String?,
        nameValue: String?,
        protocolVersion: String?,
        cancelledRequestID: ID?
    ) {
        self.data = data
        self.requestID = requestID
        self.responseID = responseID
        self.method = method
        self.nameValue = nameValue
        self.protocolVersion = protocolVersion
        self.cancelledRequestID = cancelledRequestID
    }

    init(_ data: Data) {
        if let scanned = TopLevelJSONScanner.scan(data, inspectParams: true),
            scanned.method != CancelledNotification.name
        {
            self.init(
                data: data,
                requestID: scanned.method != nil ? scanned.id : nil,
                responseID: !scanned.hasMethod && (scanned.hasResult || scanned.hasError) ? scanned.id : nil,
                method: scanned.method,
                nameValue: scanned.method.flatMap {
                    MCPRequestHeaders.nameValue(
                        method: $0, name: scanned.paramsName, uri: scanned.paramsURI,
                        taskID: scanned.paramsTaskID)
                },
                protocolVersion: scanned.hasEmptyMetaProtocolVersion ? "" : scanned.metaProtocolVersion,
                cancelledRequestID: nil)
            return
        }
        self = Self.decodeFallback(data)
    }

    /// `JSONDecoder` fallback used when ``TopLevelJSONScanner`` skips an input
    /// (such as `notifications/cancelled`, escaped keys, or duplicate keys).
    static func decodeFallback(_ data: Data) -> OutgoingMessage {
        struct EnvelopeProbe: Decodable {
            let method: String?
            let requestID: ID?
            let responseID: ID?
            let nameValue: String?
            let protocolVersion: String?
            let cancelledRequestID: ID?

            private enum CodingKeys: String, CodingKey {
                case id, method, params, result, error
            }

            private enum ParamsKeys: String, CodingKey {
                case name, uri, taskId, requestId
                case meta = "_meta"
            }

            private enum MetaKeys: String, CodingKey {
                case protocolVersion = "io.modelcontextprotocol/protocolVersion"
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                let hasID = container.contains(.id)
                let isNullID = (try? container.decodeNil(forKey: .id)) == true
                let decodedID = isNullID ? nil : (try? container.decode(ID.self, forKey: .id))
                let hasMethod = container.contains(.method)
                let method = try? container.decode(String.self, forKey: .method)
                self.method = method
                self.requestID = method != nil ? decodedID : nil
                self.responseID =
                    !hasMethod && (container.contains(.result) || container.contains(.error)) ? decodedID : nil

                if let params = try? container.nestedContainer(keyedBy: ParamsKeys.self, forKey: .params) {
                    let name = try? params.decode(String.self, forKey: .name)
                    let uri = try? params.decode(String.self, forKey: .uri)
                    let taskID = try? params.decode(String.self, forKey: .taskId)
                    self.nameValue = method.flatMap {
                        MCPRequestHeaders.nameValue(method: $0, name: name, uri: uri, taskID: taskID)
                    }
                    if let meta = try? params.nestedContainer(keyedBy: MetaKeys.self, forKey: .meta) {
                        self.protocolVersion = try? meta.decode(String.self, forKey: .protocolVersion)
                    } else {
                        self.protocolVersion = nil
                    }
                    if method == CancelledNotification.name && !hasID {
                        let isNullReqID = (try? params.decodeNil(forKey: .requestId)) == true
                        self.cancelledRequestID =
                            isNullReqID ? nil : (try? params.decode(ID.self, forKey: .requestId))
                    } else {
                        self.cancelledRequestID = nil
                    }
                } else {
                    self.nameValue = method.flatMap {
                        MCPRequestHeaders.nameValue(method: $0, name: nil, uri: nil, taskID: nil)
                    }
                    self.protocolVersion = nil
                    self.cancelledRequestID = nil
                }
            }
        }

        if data.firstByteIndex(of: 0) == nil,
            let probe = try? JSONDecoder().decode(EnvelopeProbe.self, from: data)
        {
            return OutgoingMessage(
                data: data,
                requestID: probe.requestID,
                responseID: probe.responseID,
                method: probe.method,
                nameValue: probe.nameValue,
                protocolVersion: probe.protocolVersion,
                cancelledRequestID: probe.cancelledRequestID)
        }
        return OutgoingMessage(
            data: data,
            requestID: nil,
            responseID: nil,
            method: nil,
            nameValue: nil,
            protocolVersion: nil,
            cancelledRequestID: nil)
    }
}
#endif
