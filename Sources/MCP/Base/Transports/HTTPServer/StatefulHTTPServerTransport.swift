import Foundation
import Logging
import Synchronization

/// A stateful HTTP server transport for one session, using SSE for streaming responses.
///
/// This transport implements the MCP Streamable HTTP specification for one session:
/// - Assigns a session ID during initialization (via `Mcp-Session-Id` header)
/// - POST requests receive SSE-streamed responses
/// - GET requests establish a standalone SSE stream for server-initiated messages
///   that are not related to an in-flight request
/// - DELETE requests terminate the session
/// - Built-in event store for resumability (reconnection with `Last-Event-ID`)
/// - Buffers at most 1,024 outbound SSE events and 16 MiB of formatted bytes per
///   live stream (always accepting the first data event even behind an unconsumed
///   priming event) for a slow consumer; if either bound is reached, the transport
///   detaches and finishes the stalled stream after delivering its contiguous
///   buffered prefix so the client can reconnect with `Last-Event-ID` to replay
///   remaining stored events
///
/// ## Usage
///
/// ```swift
/// // Your HTTP router creates one transport and Server per session.
/// let transport = StatefulHTTPServerTransport()
/// try await server.start(transport: transport)
/// let response = await transport.handleRequest(httpRequest)
/// ```
/// The router routes later requests by `Mcp-Session-Id` and removes the session after DELETE.
/// See `docs/protocol.md` and `Examples/http-server` for a complete router.
///
/// ## Framework Integration
///
/// This transport is framework-agnostic. You provide incoming requests as `HTTPRequest`
/// and receive `HTTPResponse` values to convert to your framework's native types.
/// For SSE responses, the `.stream` case provides an `AsyncThrowingStream<Data, Error>`
/// to pipe to the client.
public actor StatefulHTTPServerTransport: HTTPServerTransport {
    /// The logger of the transport; a no-op logger unless one was passed to `init`.
    public nonisolated let logger: Logger

    // MARK: - Dependencies

    private let sessionIDGenerator: any SessionIDGenerator
    private let validation: StandardValidationPipeline
    private let retryInterval: Duration?

    /// The interval between SSE keep-alive comments on open GET and POST streams.
    /// Defaults to 15 seconds; `nil` and non-positive values disable comments.
    public let keepAliveInterval: Duration?
    private var servedVersions = Version.handshake

    /// Sets the served revisions, keeping the revisions that use sessions, in order and
    /// without duplicates. `Server.start(transport:)` calls this before connecting.
    /// Until then, all `Version.handshake` revisions are served.
    ///
    /// SSE priming follows the served revisions: an `initialize` negotiates among them,
    /// as `Server` does, and a request without `MCP-Protocol-Version` uses the newest. With
    /// no handshake revision served, -32022 lists none and `Server` refuses `initialize`.
    ///
    /// - Parameter versions: The server's protocol revisions, newest first.
    public func prepare(servingProtocolVersions versions: [String]) async {
        var seen = Set<String>()
        servedVersions = versions.filter { Version.handshake.contains($0) && seen.insert($0).inserted }
    }

    /// The revision a session negotiates for `requested`: the requested one when served,
    /// else the newest served one, as `Server` negotiates `initialize`.
    private func negotiatedVersion(for requested: String) -> String {
        servedVersions.contains(requested) ? requested : defaultVersion
    }

    /// The revision for a request without `MCP-Protocol-Version`: the newest served one.
    private var defaultVersion: String {
        servedVersions.first ?? Version.latestHandshake
    }
    private let sessionPrincipal: SessionPrincipal?

    // MARK: - State

    private var sessionID: String?
    /// The JSON-RPC id of the `initialize` request that created the session,
    /// until it is answered.
    private var initializeRequestID: ID?
    private var terminated = false
    private var started = false
    /// Changes whenever the session ID that validators see changes: the
    /// session is created, or a refused `initialize` drops it. A request
    /// whose validators ran across a change is validated again. Termination
    /// leaves the session ID as it was, so it does not count: every handler
    /// checks `terminated` after its validators ran instead, and running
    /// them again would repeat their work, such as a token introspection.
    private var stateGeneration = 0
    /// The principal that created the session, when `sessionPrincipal` binds
    /// sessions; `nil` while there is no bound session. Set and cleared with
    /// `sessionID`, so it changes only with `stateGeneration`.
    private var owner: SessionOwner?

    /// The caller that created a bound session.
    private struct SessionOwner {
        /// What `sessionPrincipal` returned for the `initialize` request.
        let principal: String?

        /// Whether a request whose `sessionPrincipal` is `principal` may use
        /// the session: the same principal byte for byte, or `nil` for both.
        func admits(_ principal: String?) -> Bool {
            switch (self.principal, principal) {
            case (nil, nil): true
            case (let owner?, let caller?): owner.isExactly(caller)
            default: false
            }
        }
    }

    // MARK: - Incoming message stream (client → server)

    private let incomingStream: AsyncThrowingStream<Data, Swift.Error>
    private let incomingContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation

    // MARK: - SSE streams for POST request responses

    /// The most SSE events buffered on a live outbound SSE stream while its
    /// client reads slowly. When full, the transport detaches and finishes the
    /// stalled stream so the client receives a contiguous prefix and can
    /// reconnect with `Last-Event-ID` to replay remaining stored events.
    static let maximumBufferedSSEEvents = 1024

    /// The most formatted bytes buffered on a live outbound SSE stream while its
    /// client reads slowly (matching the default replay store byte cap). An empty
    /// buffer always accepts at least one event so a single large payload can still
    /// be delivered.
    static let maximumBufferedSSEBytes = 16 << 20

    /// Active per-stream live SSE byte cap; defaults to ``maximumBufferedSSEBytes``
    /// and can be lowered via ``setMaximumBufferedSSEBytes(_:)`` in tests.
    private var liveSSEByteCapacity = StatefulHTTPServerTransport.maximumBufferedSSEBytes

    func setMaximumBufferedSSEBytes(_ limit: Int) {
        liveSSEByteCapacity = max(1, limit)
    }

    /// An SSE comment line: ignored by clients, keeps the connection busy.
    static let keepAliveComment = Data(": keep-alive\n\n".utf8)

    /// Maps request ID → SSE stream channel for active POST request streams.
    private var requestSSEContinuations: [ID: LiveSSEChannel] = [:]

    /// Maps request ID → originating HTTP request, surfaced to handlers via
    /// `context.httpRequest`. Cleared when the response is routed,
    /// the stream is closed, or the session terminates.
    private var httpRequestContexts: [ID: HTTPRequest] = [:]

    /// IDs of client requests that have not been answered yet. Messages
    /// related to one of these are stored on its stream even while the
    /// stream is disconnected, so a resuming client receives them.
    private var openRequestIDs: Set<ID> = []

    /// Request IDs whose SSE stream has emitted at least one event ID,
    /// enabling `Last-Event-ID` resumption if the server closes the stream.
    private var requestStreamsWithEventID: Set<ID> = []

    // MARK: - Standalone GET SSE stream

    /// The standalone SSE stream channel for server-initiated messages.
    /// Only one GET stream is allowed per session.
    private var standaloneSSEContinuation: LiveSSEChannel?

    /// A stream of the session: the standalone GET stream, or the stream of
    /// one request. No request ID names the standalone stream.
    private enum StreamKey: Hashable, CustomStringConvertible {
        case standalone
        case request(ID)

        var description: String {
            switch self {
            case .standalone: "standalone"
            case .request(let id): "request(\(LogRedaction.peerID(id)))"
            }
        }

        /// The stream's part of an SSE event ID, `<prefix>_<counter>`: `g`
        /// for the standalone stream, `n` and the number for a number ID,
        /// and `s` and the percent-encoded string for a string ID. It holds
        /// only ASCII letters, digits, `-` and `%`: no `_`, and no CR or LF
        /// for an `id:` line. The counter is decimal, without a sign or
        /// leading zeros.
        ///
        /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#resumability-and-redelivery
        var eventIDPrefix: String {
            switch self {
            case .standalone:
                return "g"
            case .request(.number(let number)):
                return "n\(number)"
            case .request(.string(let string)):
                var prefix = "s"
                for byte in string.utf8 {
                    switch byte {
                    case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                        UInt8(ascii: "a")...UInt8(ascii: "z"):
                        prefix.append(Character(Unicode.Scalar(byte)))
                    default:
                        prefix += "%" + (byte < 0x10 ? "0" : "") + String(byte, radix: 16, uppercase: true)
                    }
                }
                return prefix
            }
        }

        /// Reads the prefix of an event ID this transport made; `nil` for any
        /// other text, including another spelling of the same stream.
        init?(eventIDPrefix prefix: Substring) {
            let rest = prefix.dropFirst()
            let key: StreamKey
            switch prefix.first {
            case "g":
                key = .standalone
            case "n":
                guard let number = Int(rest) else { return nil }
                key = .request(.number(number))
            case "s":
                // `""` is a valid id; it is not left to how each platform
                // percent-decodes an empty string.
                guard let string = rest.isEmpty ? "" : String(rest).removingPercentEncoding else { return nil }
                key = .request(.string(string))
            default:
                return nil
            }
            // Byte for byte: `String` equality would also accept a
            // canonically equivalent spelling, such as U+212A for `K`.
            guard key.eventIDPrefix.utf8.elementsEqual(prefix.utf8) else { return nil }
            self = key
        }

        /// The SSE event ID of event `counter` on this stream.
        func eventID(counter: Int) -> String {
            "\(eventIDPrefix)_\(counter)"
        }

        /// Sanitized, length-bounded description safe for structured log metadata.
        var logDescription: String {
            switch self {
            case .standalone:
                return "standalone"
            case .request(let id):
                return "request(\(MCPRequestHeaders.sanitized("\(id)")))"
            }
        }
    }

    /// The generation of each registered SSE stream. A stream the client
    /// disconnects unregisters itself only while it is still the current
    /// one for its key, so it never removes a stream that replaced it.
    private var streamGenerations: [StreamKey: Int] = [:]
    private var streamGenerationCounter = 0

    // MARK: - Event Store (Resumability)

    /// A message kept for `Last-Event-ID` replay. Its event ID is
    /// `<prefix>_<counter>` (see `StreamKey.eventIDPrefix`); priming events
    /// get an ID but are not stored.
    private struct StoredEvent {
        let stream: StreamKey
        let counter: Int
        let message: Data

        var eventID: String { stream.eventID(counter: counter) }
    }

    /// Stored events, oldest first, from `storedEventsHead`. Evicted slots below
    /// `storedEventsHead` are cleared to `nil` immediately so their `Data` payloads
    /// are released without waiting for array compaction.
    private var storedEvents: [StoredEvent?] = []
    private var storedEventsHead = 0
    private var storedBytes = 0
    /// Stored events per stream.
    private var storedEventCounts: [StreamKey: Int] = [:]
    /// The newest event dropped from each stream that still has events or
    /// is open. A resumption from before it cannot be served.
    private var evictedThrough: [StreamKey: Int] = [:]
    private var eventCounter: Int = 0
    /// The most events kept for replay; older events are dropped first.
    private let eventStoreCapacity: Int
    /// The most bytes of messages kept for replay.
    private let eventStoreByteCapacity: Int

    // MARK: - Init

    /// Returns who sent a request, such as the subject of the token a
    /// validator verified, or `nil` for a request without a principal.
    ///
    /// See the `sessionPrincipal` parameter of
    /// ``init(sessionIDGenerator:validators:keepAliveInterval:retryInterval:eventStoreCapacity:eventStoreByteCapacity:sessionPrincipal:logger:)``.
    public typealias SessionPrincipal = @Sendable (_ request: HTTPRequest) async -> String?

    /// The validators the transport runs when `init` is called without
    /// `validators:`, in order: `OriginValidator.localhost()`,
    /// `AcceptHeaderValidator(mode: .requiresEventStream)`, `ContentTypeValidator()`,
    /// `ProtocolVersionValidator()` and `SessionValidator()`.
    ///
    /// They check `Host` and `Origin` for a localhost server, the `Accept` header
    /// (both JSON and SSE for a POST), `Content-Type`, `MCP-Protocol-Version`, and
    /// the session.
    public static var defaultValidators: [any HTTPRequestValidator] {
        [
            OriginValidator.localhost(),
            AcceptHeaderValidator(mode: .requiresEventStream),
            ContentTypeValidator(),
            ProtocolVersionValidator(),
            SessionValidator(),
        ]
    }

    /// Creates a new stateful HTTP server transport.
    ///
    /// - Parameters:
    ///   - sessionIDGenerator: Generator for session IDs. The IDs MUST contain
    ///     only visible ASCII characters (0x21-0x7E) per the MCP specification.
    ///     Defaults to ``UUIDSessionIDGenerator``.
    ///   - validators: The validators every request passes, in order; the
    ///     first that returns a response ends the request. Defaults to
    ///     ``defaultValidators``. Put an authentication validator such as
    ///     ``BearerTokenValidator`` before ``SessionValidator``. The built-in
    ///     validators other than ``BearerTokenValidator`` run without
    ///     suspending, so with them each request is handled without other
    ///     requests in between. While a validator suspends, the transport
    ///     handles other requests: a request whose session is created, or
    ///     dropped by a refused `initialize`, meanwhile is validated again
    ///     against the new state, and one whose session ended meanwhile gets
    ///     the answer of a terminated session. A `notifications/cancelled`
    ///     whose validators finish before those of the request it cancels
    ///     is ignored.
    ///   - keepAliveInterval: Interval between `: keep-alive` comments on open GET
    ///     and POST SSE streams. Defaults to 15 seconds; `nil` or values at or below
    ///     zero disable comments. Comments have no event IDs and are not stored for replay.
    ///   - retryInterval: Retry interval for SSE priming events, sent as whole milliseconds.
    ///     Controls how long clients wait before attempting to reconnect. Negative values
    ///     omit the retry field, as does `nil`; zero requests immediate reconnection.
    ///   - eventStoreCapacity: The most SSE events kept for `Last-Event-ID`
    ///     replay in this session. When it, or `eventStoreByteCapacity`, is
    ///     reached, the oldest event is dropped; a client that resumes a
    ///     stream from before one of its dropped events gets HTTP 400.
    ///     Defaults to 1000; values below 1 are treated as 1.
    ///   - eventStoreByteCapacity: The most bytes of messages kept for
    ///     replay in this session. Defaults to 16 MiB. The newest event is
    ///     always kept.
    ///   - sessionPrincipal: Binds the session to the caller that creates it.
    ///     Return who sent a request, such as the subject of its verified
    ///     token, or `nil` for a request without one. Derive it only from
    ///     credentials a validator in `validators` verified, such as the token
    ///     that ``BearerTokenValidator`` accepted: a header the client sets
    ///     freely would let any caller claim the session. The transport calls it
    ///     once the validators accept an `initialize`, or a POST, GET or
    ///     DELETE on the session. It records the answer for the `initialize`
    ///     that creates the session and refuses every later request whose
    ///     answer differs, byte for byte, with the 404 of an unknown session,
    ///     including a stream resumption with `Last-Event-ID`. A second
    ///     `initialize` on the session gets that 404 without a call, and once
    ///     the session has ended, every caller gets it. A session
    ///     created with `nil` admits only requests whose answer is `nil` too.
    ///     A response to a request not yet checked this way, such as a
    ///     validator's rejection, does not carry the bound session's ID. The
    ///     closure may suspend, as a validator may. Without it (the default),
    ///     any request that passes the validators may use the session.
    ///   - logger: Optional logger. If `nil`, a no-op logger is used.
    public init(
        sessionIDGenerator: any SessionIDGenerator = UUIDSessionIDGenerator(),
        validators: [any HTTPRequestValidator] = defaultValidators,
        keepAliveInterval: Duration? = .seconds(15),
        retryInterval: Duration? = nil,
        eventStoreCapacity: Int = 1000,
        eventStoreByteCapacity: Int = 16 << 20,
        sessionPrincipal: SessionPrincipal? = nil,
        logger: Logger? = nil
    ) {
        self.eventStoreCapacity = max(1, eventStoreCapacity)
        self.eventStoreByteCapacity = max(1, eventStoreByteCapacity)
        self.sessionIDGenerator = sessionIDGenerator
        self.validation = StandardValidationPipeline(validators: validators)
        self.retryInterval = retryInterval.flatMap { $0 >= .zero ? $0 : nil }
        self.keepAliveInterval = keepAliveInterval.flatMap { $0 > .zero ? $0 : nil }
        self.sessionPrincipal = sessionPrincipal
        self.logger = logger ?? Logger(
            label: "mcp.transport.http.server.stateful",
            factory: { _ in SwiftLogNoOpLogHandler() }
        )

        let (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        self.incomingStream = stream
        self.incomingContinuation = continuation
    }

    deinit {
        for continuation in requestSSEContinuations.values {
            continuation.finish()
        }
        standaloneSSEContinuation?.finish()
        incomingContinuation.finish()
    }

    /// Replaced by ``init(sessionIDGenerator:validators:keepAliveInterval:retryInterval:eventStoreCapacity:eventStoreByteCapacity:sessionPrincipal:logger:)``.
    @available(*, unavailable, message: "Pass retryInterval as a Duration, for example .milliseconds(3000)")
    public init(
        sessionIDGenerator: any SessionIDGenerator = UUIDSessionIDGenerator(),
        validators: [any HTTPRequestValidator] = defaultValidators,
        retryInterval: Int?,
        eventStoreCapacity: Int = 1000,
        eventStoreByteCapacity: Int = 16 << 20,
        logger: Logger? = nil
    ) {
        fatalError()
    }

    /// Replaced by ``init(sessionIDGenerator:validators:keepAliveInterval:retryInterval:eventStoreCapacity:eventStoreByteCapacity:sessionPrincipal:logger:)``.
    @available(
        *, unavailable,
        message: "Use init(sessionIDGenerator:validators:keepAliveInterval:retryInterval:eventStoreCapacity:eventStoreByteCapacity:sessionPrincipal:logger:); pass validators directly or omit validators: for defaults; retryInterval is a Duration"
    )
    public init(
        sessionIDGenerator: any SessionIDGenerator = UUIDSessionIDGenerator(),
        validationPipeline: (any HTTPRequestValidationPipeline)?,
        retryInterval: Int? = nil,
        logger: Logger? = nil
    ) {
        fatalError()
    }

    // MARK: - Transport Conformance

    /// Marks the transport started; it opens no socket, since the framework
    /// adapter delivers requests through ``handleRequest(_:)``.
    ///
    /// - Throws: ``MCPError/alreadyConnected`` when already connected, or
    ///   ``MCPError/connectionClosed`` after ``disconnect()``: a transport serves one session.
    public func connect() async throws {
        guard !terminated else {
            throw MCPError.connectionClosed
        }
        guard !started else {
            throw MCPError.alreadyConnected
        }
        started = true
        logger.debug("Stateful HTTP server transport started")
    }

    /// Terminates the session: closes every SSE stream and the incoming
    /// stream, and drops stored events. After validation, later requests
    /// without a session ID get 400; if a session existed, requests with any
    /// session ID get 404. Calling it again, or before ``connect()``, leaves
    /// the transport terminated.
    public func disconnect() async {
        terminate()
    }

    /// Routes outgoing server messages to the appropriate client connection.
    ///
    /// - Responses go to the SSE stream of the request with the response's
    ///   JSON-RPC ID.
    /// - Notifications and server-initiated requests related to a request
    ///   that has not been answered yet (`options.relatedRequestID`) go to
    ///   that request's SSE stream; others go to the standalone GET stream.
    ///
    /// - Parameters:
    ///   - data: The encoded message.
    ///   - options: The request the message belongs to. Headers are ignored:
    ///     a message on an SSE stream has none of its own.
    /// - Throws: ``MCPError/notConnected`` before ``connect()``, or
    ///   ``MCPError/connectionClosed`` once the session has terminated, by
    ///   ``disconnect()`` or by the client's DELETE.
    public func send(_ data: Data, options: TransportSendOptions) async throws {
        guard !terminated else {
            throw MCPError.connectionClosed
        }
        guard started else {
            throw MCPError.notConnected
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
            routeResponse(data, requestID: id)
            if id == initializeRequestID {
                initializeRequestID = nil
                // A refused `initialize` (for example by the server's
                // initialize hook) leaves no session behind.
                if JSONRPCMessageFields.errorCode(in: data) != nil {
                    logger.info("Initialization failed; session dropped")
                    sessionID = nil
                    owner = nil
                    dropSessionStreams()
                    stateGeneration += 1
                }
            }
        case .notification, .request:
            if let related = options.relatedRequestID, openRequestIDs.contains(related) {
                routeToRequestStream(data, requestID: related)
            } else {
                routeServerInitiatedMessage(data)
            }
        case .invalid(let method, _, _):
            logger.warning("Invalid outgoing message dropped", metadata: ["method": "\(LogRedaction.peerText(method))"])
        case .invalidResponse:
            logger.warning("Invalid outgoing response dropped")
        }
    }

    /// Returns the stream of JSON-RPC messages that clients POST to the session.
    ///
    /// Every call returns the same stream; iterate it from one task only. It
    /// finishes when the session terminates.
    ///
    /// - Returns: A stream yielding incoming JSON-RPC message payloads.
    public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        incomingStream
    }

    // MARK: - HTTP Request Handler

    /// Handles an incoming HTTP request from the framework adapter.
    ///
    /// Routes by HTTP method:
    /// - **POST**: JSON-RPC messages (requests, notifications)
    /// - **GET**: Establish standalone SSE stream for server-initiated messages
    /// - **DELETE**: Terminate the session
    /// - Others: a successful validator response, 304, 400 with an authentication
    ///   challenge, 401, 403, 405, 421, 500 or 503; otherwise 405
    ///
    /// The transport handles other requests while this one's validators
    /// suspend. A request whose session ends while its validators run gets
    /// the answer of a terminated session. A POST, GET or DELETE that passes
    /// validation before ``connect()`` gets 503; another method gets 405.
    ///
    /// - Parameter request: The incoming HTTP request from the framework adapter.
    /// - Returns: The HTTP response to write back to the client.
    public func handleRequest(_ request: HTTPRequest) async -> HTTPResponse {
        if terminated {
            // A terminated session serves no request: its principal is not checked. Its
            // validators still run first, so an unauthenticated or cross-origin caller
            // learns no more about it than about a live session.
            let validated = await validate(request, resolvingPrincipal: false) {
                HTTPValidationContext(
                    method: request.method.uppercased(), sessionID: sessionID,
                    supportedProtocolVersions: Set(servedVersions))
            }
            // POST answers echo the JSON-RPC id, as on a live session.
            let requestID = request.method.uppercased() == "POST" ? Self.requestID(in: request.body) : nil
            return terminatedResponse(to: request, validated: validated.response, requestID: requestID)
        }

        switch request.method.uppercased() {
        case "POST":
            return await handlePost(request)
        case "GET":
            return await handleGet(request)
        case "DELETE":
            return await handleDelete(request)
        default:
            // Validators that answer a request themselves, such as
            // ServerCardResponder for a CORS preflight or a HEAD (200 or
            // 304), run for every method.
            // These methods do not use the session: its principal is not checked.
            let response = await validate(request, resolvingPrincipal: false) {
                HTTPValidationContext(
                    method: request.method.uppercased(), sessionID: sessionID,
                    supportedProtocolVersions: Set(servedVersions))
            }.response
            guard !terminated else { return terminatedResponse(to: request, validated: response) }
            if let response, response.answersUnsupportedMethod {
                return response
            }
            return .error(
                statusCode: 405,
                .invalidRequest("Method Not Allowed"),
                sessionID: unverifiedEchoedSessionID(for: request),
                headers: [HTTPHeaderName.allow: "GET, POST, DELETE"]
            )
        }
    }

    // MARK: - Validation

    /// How many times a request's validators run when the session state
    /// changes each time they run.
    private static let maxValidationRuns = 3

    /// What ``validate(_:resolvingPrincipal:makeContext:)`` decided for a request.
    private struct Validation {
        /// The validators' response, the 404 of a session the request's
        /// principal did not create, or `nil` to let the request through.
        var response: HTTPResponse?
        /// What `sessionPrincipal` returned for the request; `nil` when it
        /// returned `nil` or was not called.
        var principal: String?
    }

    /// The answer to a request on a session its principal did not create:
    /// the 404 that ``SessionValidator`` gives an unknown session (same
    /// status, headers and JSON body), so it does not confirm the ID. A test
    /// keeps the two equal.
    private static var unknownSessionResponse: HTTPResponse {
        .error(statusCode: 404, .invalidRequest("Not Found: Invalid or expired session ID"))
    }

    /// Runs the validators against the current session state. Synchronous
    /// validators run on the actor without suspending; only the others are
    /// awaited. When the validators let the request through and
    /// `sessionPrincipal` binds sessions, resolves the request's principal for
    /// an `initialize` or for a request on a bound session, and refuses a
    /// request on a session that another principal created. When the session
    /// state changes while they run, runs them again against the new state,
    /// up to `maxValidationRuns` times; the caller re-checks `terminated`
    /// before it acts on the request.
    ///
    /// - Parameter resolvingPrincipal: `false` for a request the transport
    ///   answers without using the session.
    /// - Returns: The validators' response, the 404 of a session another
    ///   principal created, `nil` to let the request through, or 503 when the
    ///   state changed during every run: a response from a state that is no
    ///   longer current could let a request into a session it was not
    ///   validated against.
    private func validate(
        _ request: HTTPRequest, resolvingPrincipal: Bool = true, makeContext: () -> HTTPValidationContext
    ) async -> Validation {
        for _ in 0..<Self.maxValidationRuns {
            let generation = stateGeneration
            let context = makeContext()
            let response = await validation.validateInline(request, context: context)
            guard generation == stateGeneration else { continue }
            if let response {
                return Validation(response: withoutSessionHeader(response))
            }
            // The caller answers a pre-connect or terminated session without the principal.
            guard resolvingPrincipal, started, !terminated, let sessionPrincipal else { return Validation() }
            if context.isInitializeRequest, context.sessionID != nil {
                // A second `initialize` is always refused. On a bound session
                // the refusal is the 404 of an unknown session, so it does not
                // confirm the ID, and the principal is not needed for it.
                guard owner != nil else { return Validation() }
                logger.debug("Second initialize on a bound session refused")
                return Validation(response: Self.unknownSessionResponse)
            }
            guard context.isInitializeRequest || owner != nil else { return Validation() }
            let principal = await sessionPrincipal(request)
            guard generation == stateGeneration else { continue }
            if let owner, context.sessionID != nil, !owner.admits(principal) {
                logger.debug("Request refused: another principal created the session")
                return Validation(response: Self.unknownSessionResponse, principal: principal)
            }
            return Validation(principal: principal)
        }
        logger.warning("Session state changed during every validation of a request")
        return Validation(
            response: .error(
                statusCode: 503,
                .internalError("Service Unavailable: the session changed while the request was validated")))
    }

    /// The answer to a request on a terminated session, after its validators
    /// ran: their response without the session header, else 404 for a
    /// request that names a session that existed and 400 otherwise. A bound
    /// session's principal is not checked here, so its 404 is that of an
    /// unknown session: it neither echoes the ID nor says the session ended.
    ///
    /// Every answer echoes `requestID`, so a POST gets the same JSON-RPC `id` before
    /// and after the session ends.
    private func terminatedResponse(
        to request: HTTPRequest, validated response: HTTPResponse?, requestID: ID? = nil
    ) -> HTTPResponse {
        if let response {
            return withoutSessionHeader(response).withRequestID(requestID)
        }
        let requestedSessionID = request.value(forHeader: HTTPHeaderName.sessionID)
        let hasEndedSession = sessionID != nil && requestedSessionID != nil
        if owner != nil, hasEndedSession {
            return Self.unknownSessionResponse.withRequestID(requestID)
        }
        return HTTPResponse.error(
            statusCode: hasEndedSession ? 404 : 400,
            .invalidRequest(hasEndedSession
                ? "Not Found: Session has been terminated"
                : "Bad Request: No active session"),
            sessionID: echoedSessionID(for: request)
        ).withRequestID(requestID)
    }

    /// The JSON-RPC id of a POST body, for echoing in error responses.
    private static func requestID(in body: Data?) -> ID? {
        requestID(of: body.flatMap(JSONRPCMessageKind.classifyWithMetaProtocolVersion)?.kind)
    }

    private static func requestID(of kind: JSONRPCMessageKind?) -> ID? {
        switch kind {
        case .request(let id, _): id
        case .invalid(_, let id, _): id
        default: nil
        }
    }

    // MARK: - POST Handler

    private func handlePost(_ request: HTTPRequest) async -> HTTPResponse {
        // Classify the body to tell validators whether this is initialize,
        // but let them reject the headers before returning a parse error.
        let body = request.body
        let classified = body.flatMap(JSONRPCMessageKind.classifyWithMetaProtocolVersion)
        let messageKind = classified?.kind
        let requestID = Self.requestID(of: messageKind)

        // Requests at 2026-07-28 and later carry no session; this transport
        // serves handshake revisions only, whether the stateless version is
        // in the header or only in `_meta`. They pass the validators that do
        // not depend on a session (origin, media types, authentication), then
        // get -32022, whose data lets the client fall back to `initialize`.
        // Validators see the handshake revisions, the ones this transport
        // serves, so the context does not change with `Version.supported`.
        if let messageKind, case .request(let id, _) = messageKind,
            !messageKind.isInitializeRequest,
            let version = request.statelessProtocolVersion
                ?? classified?.metaProtocolVersion.flatMap({
                    Version.handshake.contains($0) ? nil : $0
                })
        {
            let errorResponse = await validate(request, resolvingPrincipal: false) {
                HTTPValidationContext(
                    method: "POST", sessionID: nil, isInitializeRequest: true,
                    supportedProtocolVersions: Set(servedVersions))
            }.response
            guard !terminated else {
                return terminatedResponse(to: request, validated: errorResponse, requestID: requestID)
            }
            if let errorResponse {
                return errorResponse.withRequestID(requestID)
            }
            guard started else {
                return .error(statusCode: 503, .notConnected, id: id)
            }
            // Echo the session ID only to a client that already holds it.
            return .error(
                statusCode: 400,
                .unsupportedProtocolVersion(supported: servedVersions, requested: version),
                id: id,
                sessionID: unverifiedEchoedSessionID(for: request)
            )
        }

        let validated = await validate(request) {
            HTTPValidationContext(
                method: "POST",
                sessionID: sessionID,
                isInitializeRequest: messageKind?.isInitializeRequest ?? false,
                supportedProtocolVersions: Set(servedVersions)
            )
        }
        let errorResponse = validated.response
        // The session may have ended while the validators ran; nothing below
        // may open a stream or reach the server then.
        guard !terminated else {
            return terminatedResponse(to: request, validated: errorResponse, requestID: requestID)
        }
        if let errorResponse {
            return errorResponse.withRequestID(requestID)
        }
        guard started else {
            return .error(statusCode: 503, .notConnected, id: requestID)
        }

        guard let body, !body.isEmpty else {
            return .error(
                statusCode: 400, .parseError("Empty request body"),
                sessionID: echoedSessionID(for: request))
        }
        guard let messageKind else {
            return .error(
                statusCode: 400, JSONRPCMessageKind.classificationError(for: body),
                sessionID: echoedSessionID(for: request))
        }

        // Handle initialization request specially. A second `initialize`
        // validated while the first created the session gets 400 here.
        if messageKind.isInitializeRequest, case .request(let initRequestID, _) = messageKind {
            return handleInitializationRequest(
                body, requestID: initRequestID, request: request, principal: validated.principal)
        }

        // Handle by message type
        switch messageKind {
        case .notification(let method):
            if method == CancelledNotification.name,
                let cancelled = JSONRPCMessageKind.cancelledRequestID(in: body)
            {
                releaseCancelledRequest(cancelled)
            }
            incomingContinuation.yield(body)
            return .accepted(headers: sessionHeaders())

        case .response:
            // Yield to server and return 202 Accepted
            incomingContinuation.yield(body)
            return .accepted(headers: sessionHeaders())

        case .invalidResponse:
            // Validated like any POST, then given to the server so that the
            // request it names fails instead of waiting.
            incomingContinuation.yield(body)
            return .error(
                statusCode: 400, .invalidRequest(InvalidRequestReason.jsonrpc),
                sessionID: echoedSessionID(for: request))

        case .request(let id, _):
            return handleJSONRPCRequest(body, requestID: id, request: request, isInitialize: false)

        case .invalid(_, let id, let reason):
            // JSON-RPC 2.0 §5: a request whose `id` cannot be read is
            // answered with -32600 and `"id": null`, not treated as a
            // notification.
            //
            // A request that also has a `result` or an `error` that do not
            // read as a response gets -32600 with its `id`, and no stream is
            // opened for it. One that reads as a response is a `.response`.
            return .error(
                statusCode: 400, .invalidRequest(reason), id: id,
                sessionID: echoedSessionID(for: request))
        }
    }

    private func handleInitializationRequest(
        _ body: Data, requestID: ID, request: HTTPRequest, principal: String?
    ) -> HTTPResponse {
        // Reject re-initialization at the transport level
        if sessionID != nil {
            return .error(
                statusCode: 400,
                .invalidRequest("Bad Request: Session already initialized"),
                sessionID: unverifiedEchoedSessionID(for: request)
            )
        }

        // Generate session ID
        let newSessionID = sessionIDGenerator.makeSessionID()

        // Validate session ID contains only visible ASCII (0x21-0x7E)
        guard isValidSessionID(newSessionID) else {
            logger.error("Generated session ID contains invalid characters")
            return .error(
                statusCode: 500,
                .internalError("Internal error: Invalid session ID generated")
            )
        }

        self.sessionID = newSessionID
        owner = sessionPrincipal == nil ? nil : SessionOwner(principal: principal)
        stateGeneration += 1
        logger.info("Session initialized")

        // For the initialize request, use SSE streaming like any other request
        initializeRequestID = requestID
        return handleJSONRPCRequest(body, requestID: requestID, request: request, isInitialize: true)
    }

    private func handleJSONRPCRequest(
        _ body: Data, requestID: ID, request: HTTPRequest, isInitialize: Bool
    ) -> HTTPResponse {
        // Create bounded SSE stream for this request
        let (sseStream, sseContinuation) = makeSSEStream()
        register(sseContinuation, for: .request(requestID))
        httpRequestContexts[requestID] = request
        openRequestIDs.insert(requestID)

        // Extract protocol version for priming event decision
        let protocolVersion = extractProtocolVersion(from: body, request: request, isInitialize: isInitialize)

        // Send priming event for resumability
        sendPrimingEvent(
            on: .request(requestID),
            continuation: sseContinuation,
            protocolVersion: protocolVersion
        )

        // Yield the incoming message to the server
        incomingContinuation.yield(body)

        // Build response headers
        var headers = sessionHeaders()
        headers[HTTPHeaderName.contentType] = ContentType.sse
        headers[HTTPHeaderName.cacheControl] = "no-cache, no-transform"
        headers[HTTPHeaderName.connection] = "keep-alive"

        return .stream(sseStream, headers: headers)
    }

    // MARK: - GET Handler

    private func handleGet(_ request: HTTPRequest) async -> HTTPResponse {
        // GET is never an initialization request.
        let errorResponse = await validate(request) {
            HTTPValidationContext(
                method: "GET",
                sessionID: sessionID,
                isInitializeRequest: false,
                supportedProtocolVersions: Set(servedVersions)
            )
        }.response
        // A stream registered on a terminated session would never finish.
        guard !terminated else { return terminatedResponse(to: request, validated: errorResponse) }
        if let errorResponse {
            return errorResponse
        }
        guard started else {
            return .error(statusCode: 503, .notConnected)
        }

        // Handle resumability: check for Last-Event-ID header
        if let lastEventID = request.value(forHeader: HTTPHeaderName.lastEventID) {
            return handleResumeRequest(lastEventID: lastEventID, request: request)
        }

        // Only one standalone GET stream per session
        guard standaloneSSEContinuation == nil else {
            return .error(
                statusCode: 409,
                .invalidRequest("Conflict: Only one SSE stream is allowed per session"),
                sessionID: echoedSessionID(for: request)
            )
        }

        // Create bounded standalone SSE stream
        let (sseStream, sseContinuation) = makeSSEStream()
        register(sseContinuation, for: .standalone)

        // Extract protocol version for priming event
        let protocolVersion = request.value(forHeader: HTTPHeaderName.protocolVersion) ?? defaultVersion

        // Send priming event
        sendPrimingEvent(
            on: .standalone,
            continuation: sseContinuation,
            protocolVersion: protocolVersion
        )

        // Build response headers
        var headers = sessionHeaders()
        headers[HTTPHeaderName.contentType] = ContentType.sse
        headers[HTTPHeaderName.cacheControl] = "no-cache, no-transform"
        headers[HTTPHeaderName.connection] = "keep-alive"

        return .stream(sseStream, headers: headers)
    }

    // MARK: - DELETE Handler

    private func handleDelete(_ request: HTTPRequest) async -> HTTPResponse {
        let errorResponse = await validate(request) {
            HTTPValidationContext(
                method: "DELETE",
                sessionID: sessionID,
                isInitializeRequest: false,
                supportedProtocolVersions: Set(servedVersions)
            )
        }.response
        // A DELETE validated while another one ended the session gets 404.
        guard !terminated else { return terminatedResponse(to: request, validated: errorResponse) }
        if let errorResponse {
            return errorResponse
        }
        guard started else {
            return .error(statusCode: 503, .notConnected)
        }

        terminate()

        return .ok(headers: sessionHeaders())
    }

    // MARK: - Stream Registration

    /// Registers `continuation` as the current stream for `stream` and
    /// unregisters it when the client disconnects. A stream it replaces is
    /// finished: nothing is sent on it any more.
    @discardableResult
    private func register(
        _ continuation: LiveSSEChannel, for stream: StreamKey
    ) -> Int {
        streamGenerationCounter += 1
        let generation = streamGenerationCounter
        streamGenerations[stream] = generation
        let replaced: LiveSSEChannel?
        switch stream {
        case .standalone:
            replaced = standaloneSSEContinuation
            standaloneSSEContinuation = continuation
        case .request(let requestID):
            replaced = requestSSEContinuations.updateValue(continuation, forKey: requestID)
        }
        replaced?.finish()
        continuation.setOnCancel { [weak self] in
            Task { await self?.streamDisconnected(stream, generation: generation) }
        }
        return generation
    }

    /// Total invocations of `streamDisconnected(_:generation:)` (including superseded generations), for tests.
    private(set) var streamDisconnectedCallCount = 0

    /// Forgets a stream the client disconnected. Messages for it are still
    /// stored, so a client that resumes receives them.
    private func streamDisconnected(_ stream: StreamKey, generation: Int) {
        streamDisconnectedCallCount += 1
        guard streamGenerations[stream] == generation else { return }
        streamGenerations[stream] = nil
        switch stream {
        case .standalone:
            standaloneSSEContinuation = nil
        case .request(let requestID):
            requestSSEContinuations[requestID] = nil
        }
        logger.debug("SSE stream disconnected", metadata: ["stream": "\(stream)"])
    }

    /// Releases a request the client cancelled (`notifications/cancelled`).
    /// The server sends no response for it, so nothing else would.
    private func releaseCancelledRequest(_ requestID: ID) {
        guard openRequestIDs.remove(requestID) != nil else { return }
        requestStreamsWithEventID.remove(requestID)
        httpRequestContexts.removeValue(forKey: requestID)
        streamGenerations[.request(requestID)] = nil
        requestSSEContinuations.removeValue(forKey: requestID)?.finish()
        if storedEventCounts[.request(requestID)] == nil { evictedThrough[.request(requestID)] = nil }
        logger.debug("Released a cancelled request", metadata: ["requestID": "\(LogRedaction.peerID(requestID))"])
    }

    // MARK: - Message Routing

    /// Routes a message to a specific request's SSE stream without closing it.
    /// Used for server-initiated messages during request handling.
    private func routeToRequestStream(_ data: Data, requestID: ID) {
        let eventID = storeEvent(on: .request(requestID), message: data)

        guard let continuation = requestSSEContinuations[requestID] else {
            logger.debug(
                "No active stream for request, message stored for replay",
                metadata: ["requestID": "\(LogRedaction.peerID(requestID))"]
            )
            return
        }

        requestStreamsWithEventID.insert(requestID)

        // Format as SSE and yield (but don't close the stream)
        let sseEvent = SSEEvent.message(data: data, id: eventID)
        yieldSSE(sseEvent.formatted(), to: continuation, stream: .request(requestID))
    }

    /// Routes a response to a specific request's SSE stream and closes it.
    /// Used for final responses to client requests.
    private func routeResponse(_ data: Data, requestID: ID) {
        routeToRequestStream(data, requestID: requestID)
        openRequestIDs.remove(requestID)
        requestStreamsWithEventID.remove(requestID)

        // Response means the request is complete — close the stream
        streamGenerations[.request(requestID)] = nil
        if storedEventCounts[.request(requestID)] == nil { evictedThrough[.request(requestID)] = nil }
        if let continuation = requestSSEContinuations[requestID] {
            continuation.finish()
            requestSSEContinuations.removeValue(forKey: requestID)
        }
        httpRequestContexts.removeValue(forKey: requestID)
    }

    private func routeServerInitiatedMessage(_ data: Data) {
        let eventID = storeEvent(on: .standalone, message: data)

        guard let continuation = standaloneSSEContinuation else {
            logger.debug("No standalone GET stream connected, message stored for replay")
            return
        }

        let sseEvent = SSEEvent.message(data: data, id: eventID)
        yieldSSE(sseEvent.formatted(), to: continuation, stream: .standalone)
    }

    // MARK: - Resumability

    private func handleResumeRequest(lastEventID: String, request: HTTPRequest) -> HTTPResponse {
        guard let replay = replayEventsAfter(lastEventID) else {
            return .error(
                statusCode: 400,
                .invalidRequest("Invalid Last-Event-ID"),
                sessionID: echoedSessionID(for: request)
            )
        }

        let isOpen = isOpenStream(replay.stream)

        // A request stream whose request is answered or cancelled has
        // nothing more to send: replay all stored events lazily and close it.
        if !isOpen {
            let sseStream = Self.makeReplayStream(replayingReversed: replay.reversedEvents)
            var headers = sessionHeaders()
            headers[HTTPHeaderName.contentType] = ContentType.sse
            headers[HTTPHeaderName.cacheControl] = "no-cache, no-transform"
            return .stream(sseStream, headers: headers)
        }

        // Create and register the live stream with the fixed per-stream cap,
        // decoupled from the number of replayed events. Only the live stream
        // carries keep-alive comments; synchronous in-memory replay never idles.
        let (liveStream, liveContinuation) = makeSSEStream()
        let generation = register(liveContinuation, for: replay.stream)

        // Send a new priming event so the client can resume again if disconnected
        let protocolVersion = request.value(forHeader: HTTPHeaderName.protocolVersion) ?? defaultVersion
        sendPrimingEvent(
            on: replay.stream,
            continuation: liveContinuation,
            protocolVersion: protocolVersion
        )

        let sseStream: AsyncThrowingStream<Data, Swift.Error>
        if replay.reversedEvents.isEmpty {
            sseStream = liveStream
        } else {
            let streamKey = replay.stream
            sseStream = Self.makeReplayStream(
                replayingReversed: replay.reversedEvents,
                then: liveStream,
                onCancel: { [weak self] in
                    liveContinuation.finish()
                    Task { await self?.streamDisconnected(streamKey, generation: generation) }
                }
            )
        }

        var headers = sessionHeaders()
        headers[HTTPHeaderName.contentType] = ContentType.sse
        headers[HTTPHeaderName.cacheControl] = "no-cache, no-transform"
        headers[HTTPHeaderName.connection] = "keep-alive"

        return .stream(sseStream, headers: headers)
    }

    // MARK: - Internal Event Store

    /// The IDs of the events kept for replay, oldest first (for tests).
    var storedEventIDs: [String] {
        storedEvents[storedEventsHead...].compactMap { $0?.eventID }
    }

    /// Total bytes retained across all slots of `storedEvents`, including any
    /// prefix below `storedEventsHead` (for eviction regression tests).
    var retainedStoredEventBytes: Int {
        storedEvents.reduce(0) { $0 + ($1?.message.count ?? 0) }
    }

    /// Stores `message` for replay on `stream` and returns its event ID.
    private func storeEvent(on stream: StreamKey, message: Data) -> String {
        eventCounter += 1
        storedEvents.append(StoredEvent(stream: stream, counter: eventCounter, message: message))
        storedBytes += message.count
        storedEventCounts[stream, default: 0] += 1
        while storedEvents.count - storedEventsHead > 1,
            storedEvents.count - storedEventsHead > eventStoreCapacity || storedBytes > eventStoreByteCapacity
        {
            evictOldestEvent()
        }
        return stream.eventID(counter: eventCounter)
    }

    /// A new event ID on `stream` for an event that is not stored.
    private func unstoredEventID(on stream: StreamKey) -> String {
        eventCounter += 1
        return stream.eventID(counter: eventCounter)
    }

    private func evictOldestEvent() {
        guard let event = storedEvents[storedEventsHead] else {
            storedEventsHead += 1
            return
        }
        storedEvents[storedEventsHead] = nil
        storedEventsHead += 1
        storedBytes -= event.message.count
        let remaining = (storedEventCounts[event.stream] ?? 1) - 1
        if remaining > 0 || isOpenStream(event.stream) {
            storedEventCounts[event.stream] = remaining > 0 ? remaining : nil
            evictedThrough[event.stream] = event.counter
        } else {
            // Nothing of this stream is left to replay.
            storedEventCounts[event.stream] = nil
            evictedThrough[event.stream] = nil
        }
        // Compact once the dropped prefix is large.
        if storedEventsHead > 256, storedEventsHead * 2 > storedEvents.count {
            storedEvents.removeFirst(storedEventsHead)
            storedEventsHead = 0
        }
    }

    private func isOpenStream(_ stream: StreamKey) -> Bool {
        switch stream {
        case .standalone: true
        case .request(let requestID): openRequestIDs.contains(requestID)
        }
    }

    /// The stream of `lastEventID` and its stored events after it in newest-first
    /// order (ready for O(1) `popLast()` delivery in oldest-to-newest wire order),
    /// or `nil` when the event ID is not one the transport made, the stream is
    /// unknown, or an event after it was dropped.
    private func replayEventsAfter(
        _ lastEventID: String
    ) -> (stream: StreamKey, reversedEvents: [(eventID: String, message: Data)])? {
        guard let separator = lastEventID.lastIndex(of: "_") else { return nil }
        let counterText = lastEventID[lastEventID.index(after: separator)...]
        // Only the counter's own spelling: positive, no sign, no leading zero.
        guard let counter = Int(counterText), counter >= 1, String(counter) == counterText,
            counter <= eventCounter,
            let stream = StreamKey(eventIDPrefix: lastEventID[..<separator])
        else { return nil }
        guard isOpenStream(stream) || storedEventCounts[stream] != nil else { return nil }
        if let evicted = evictedThrough[stream], evicted > counter { return nil }
        var reversedEvents: [(eventID: String, message: Data)] = []
        for case let event? in storedEvents[storedEventsHead...].reversed() {
            if event.counter <= counter { break }
            guard event.stream == stream else { continue }
            reversedEvents.append((eventID: event.eventID, message: event.message))
        }
        return (stream, reversedEvents)
    }

    // MARK: - SSE Helpers

    /// Bounded `.bufferingOldest` SSE channel with consumer-side keep-alive comments.
    ///
    /// Buffered events and clean EOF are popped synchronously under a `Mutex` with
    /// zero task or timer allocations. A keep-alive timer task is only created when
    /// the consumer goes idle on an empty, open buffer and `keepAliveInterval` is set.
    /// Keep-alive comments never enter the bounded event buffer, so a slow or paused
    /// consumer cannot lose real events or be detached by heartbeats.
    private final class LiveSSEChannel: CancellableSSEChannel {
        enum YieldResult {
            case enqueued
            case dropped
            case terminated
        }

        private enum WaitOutcome: Sendable {
            case element(Data)
            case keepAlive
            case finished
        }

        private struct BufferedEntry: SSEBufferedEntry {
            var data: Data
            var isPriming: Bool
            var byteCount: Int { data.count }
        }

        private struct State: Sendable {
            var buffer = SSEByteRingBuffer<BufferedEntry>()
            /// Number of non-priming data events currently buffered.
            var bufferedDataEvents = 0
            var finished = false
            var cancelled = false
            var keepAliveWaiter = KeepAliveWaiterState<WaitOutcome>()
            var onCancel: (@Sendable () -> Void)?

            var count: Int { buffer.count }
            var bufferedBytes: Int { buffer.bufferedBytes }

            mutating func popFirst() -> Data? {
                guard let entry = buffer.popFirst() else { return nil }
                if !entry.isPriming {
                    bufferedDataEvents -= 1
                }
                return entry.data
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
            let fireNow: Bool = state.withLock { state in
                if state.cancelled, !state.finished {
                    return true
                }
                if !state.finished {
                    state.onCancel = handler
                }
                return false
            }
            if fireNow {
                handler()
            }
        }

        @discardableResult
        func yield(_ data: Data, isPriming: Bool = false) -> YieldResult {
            enum Action {
                case result(YieldResult)
                case resume(CheckedContinuation<WaitOutcome, Never>, Data)
            }
            let action: Action = state.withLock { state in
                if state.finished || state.cancelled {
                    return .result(.terminated)
                }
                if let waiter = state.keepAliveWaiter.takeWaiter() {
                    return .resume(waiter, data)
                }
                guard state.count < capacity else {
                    return .result(.dropped)
                }
                // Always accept a priming event on an empty buffer, and always accept the
                // first real data event even when an unconsumed priming event sits in slot 0
                // so a valid ~16 MiB response is never detached by priming/SSE framing overhead.
                let exemptFirstData = !isPriming && state.bufferedDataEvents == 0
                guard state.count == 0 || exemptFirstData || data.count <= byteCapacity - state.bufferedBytes else {
                    return .result(.dropped)
                }
                state.buffer.append(BufferedEntry(data: data, isPriming: isPriming))
                if !isPriming {
                    state.bufferedDataEvents += 1
                }
                return .result(.enqueued)
            }
            switch action {
            case .result(let result):
                return result
            case .resume(let waiter, let data):
                waiter.resume(returning: .element(data))
                return .enqueued
            }
        }

        func finish() {
            let waiter: CheckedContinuation<WaitOutcome, Never>? = state.withLock { state in
                guard !state.finished else { return nil }
                state.finished = true
                // Normal server-side close is not a consumer disconnect.
                state.onCancel = nil
                return state.keepAliveWaiter.takeWaiter()
            }
            waiter?.resume(returning: .finished)
        }

        func cancel() {
            let (waiter, onCancel, droppedBuffer): (
                CheckedContinuation<WaitOutcome, Never>?, (@Sendable () -> Void)?, [BufferedEntry?]
            ) =
                state.withLock { state in
                    guard !state.cancelled else { return (nil, nil, []) }
                    state.cancelled = true
                    let dropped = state.buffer.clear()
                    state.bufferedDataEvents = 0
                    let existing = state.keepAliveWaiter.takeWaiter()
                    let callback = state.finished ? nil : state.onCancel
                    state.onCancel = nil
                    return (existing, callback, dropped)
                }
            _ = droppedBuffer
            waiter?.resume(returning: .finished)
            onCancel?()
        }

        private func fireKeepAlive(generation: UInt64) {
            let waiter: CheckedContinuation<WaitOutcome, Never>? = state.withLock { state in
                guard !state.finished, !state.cancelled else { return nil }
                return state.keepAliveWaiter.fireKeepAlive(generation: generation)
            }
            waiter?.resume(returning: .keepAlive)
        }

        func next() async -> Data? {
            if Task.isCancelled {
                cancel()
                return nil
            }
            enum FastPath {
                case element(Data)
                case finished
                case wait(UInt64)
            }
            let fast: FastPath = state.withLock { state in
                if let first = state.popFirst() {
                    return .element(first)
                }
                if state.finished || state.cancelled {
                    return .finished
                }
                return .wait(state.keepAliveWaiter.beginWait())
            }
            let generation: UInt64
            switch fast {
            case .element(let data):
                return data
            case .finished:
                return nil
            case .wait(let gen):
                generation = gen
            }

            // Truly idle (buffer empty and open): arm a keep-alive timer only if configured.
            let outcome = await KeepAliveWaiterState<WaitOutcome>.awaitOutcome(
                channel: self,
                interval: keepAliveInterval,
                generation: generation,
                onFire: { channel, gen in
                    channel.fireKeepAlive(generation: gen)
                },
                installOrImmediate: { continuation in
                    state.withLock { state in
                        if let first = state.popFirst() {
                            state.keepAliveWaiter.cancelPendingWait()
                            return .element(first)
                        }
                        if state.finished || state.cancelled || Task.isCancelled {
                            state.keepAliveWaiter.cancelPendingWait()
                            return .finished
                        }
                        if !state.keepAliveWaiter.installWaiter(continuation, for: generation) {
                            return .keepAlive
                        }
                        return nil
                    }
                }
            )

            switch outcome {
            case .element(let data):
                return data
            case .keepAlive:
                return StatefulHTTPServerTransport.keepAliveComment
            case .finished:
                if Task.isCancelled {
                    cancel()
                }
                return nil
            }
        }
    }

    private func makeSSEStream(
        capacity: Int = StatefulHTTPServerTransport.maximumBufferedSSEEvents,
        byteCapacity: Int? = nil
    ) -> (
        stream: AsyncThrowingStream<Data, Swift.Error>,
        continuation: LiveSSEChannel
    ) {
        let channel = LiveSSEChannel(
            capacity: capacity,
            byteCapacity: byteCapacity ?? liveSSEByteCapacity,
            keepAliveInterval: keepAliveInterval
        )
        let consumer = SSEConsumerGuard(channel)
        let stream = AsyncThrowingStream<Data, Swift.Error> {
            await consumer.channel.next()
        }
        return (stream, channel)
    }

    private final class ReplayCancellationGuard: Sendable {
        private let onCancel: @Sendable () -> Void
        private let finished = Mutex(false)

        init(_ onCancel: @escaping @Sendable () -> Void) {
            self.onCancel = onCancel
        }

        func cancel() {
            let shouldRun = finished.withLock { already in
                if already { return false }
                already = true
                return true
            }
            if shouldRun {
                onCancel()
            }
        }

        func disarm() {
            finished.withLock { $0 = true }
        }

        deinit {
            cancel()
        }
    }

    private actor ReplayStreamPump {
        /// Wraps `AsyncThrowingStream.AsyncIterator` for transfer into
        /// `iterator.next()`. Access is strictly serialized: `ReplayStreamPump`
        /// moves the box out of `liveIterator` before `await` and restores it
        /// afterward, and `AsyncThrowingStream(unfolding:)` never invokes
        /// `next()` concurrently.
        private struct LiveIteratorBox: @unchecked Sendable {
            var iterator: AsyncThrowingStream<Data, Swift.Error>.AsyncIterator
        }

        private var remaining: [(eventID: String, message: Data)]
        private var liveStream: AsyncThrowingStream<Data, Swift.Error>?
        private var liveIterator: LiveIteratorBox?
        private let guardToken: ReplayCancellationGuard?

        /// - Parameters:
        ///   - reversedEvents: Stored events ordered **newest-first** so `popLast()`
        ///     delivers them in chronological (oldest-first) wire order in O(1) per step.
        ///   - liveStream: Optional live stream to drain after `reversedEvents`.
        ///   - guardToken: Cancellation guard for unregistering `liveStream`.
        init(
            reversedEvents: [(eventID: String, message: Data)],
            liveStream: AsyncThrowingStream<Data, Swift.Error>?,
            guardToken: ReplayCancellationGuard?
        ) {
            self.remaining = reversedEvents
            self.liveStream = liveStream
            self.guardToken = guardToken
        }

        func next() async throws -> Data? {
            if Task.isCancelled {
                guardToken?.cancel()
                remaining.removeAll(keepingCapacity: false)
                liveIterator = nil
                liveStream = nil
                return nil
            }
            if let (eventID, message) = remaining.popLast() {
                if remaining.isEmpty {
                    remaining.removeAll(keepingCapacity: false)
                }
                return SSEEvent.message(data: message, id: eventID).formatted()
            }
            guard let stream = liveStream else {
                guardToken?.disarm()
                return nil
            }
            let box = liveIterator ?? LiveIteratorBox(iterator: stream.makeAsyncIterator())
            liveIterator = nil
            let guardToken = self.guardToken
            do {
                let (next, updatedBox) = try await withTaskCancellationHandler {
                    var localBox = box
                    let element = try await localBox.iterator.next()
                    return (element, localBox)
                } onCancel: {
                    guardToken?.cancel()
                }
                if next == nil {
                    liveStream = nil
                    guardToken?.disarm()
                } else {
                    liveIterator = updatedBox
                }
                return next
            } catch {
                liveStream = nil
                guardToken?.cancel()
                throw error
            }
        }
    }

    /// - Parameter reversedEvents: Stored events in newest-first order
    ///   (see ``ReplayStreamPump``).
    private static func makeReplayStream(
        replayingReversed reversedEvents: [(eventID: String, message: Data)],
        then liveStream: AsyncThrowingStream<Data, Swift.Error>? = nil,
        onCancel: (@Sendable () -> Void)? = nil
    ) -> AsyncThrowingStream<Data, Swift.Error> {
        let pump = ReplayStreamPump(
            reversedEvents: reversedEvents,
            liveStream: liveStream,
            guardToken: onCancel.map(ReplayCancellationGuard.init)
        )
        // Unlike `AsyncStream`, `AsyncThrowingStream.init(unfolding:)` does not accept
        // an `onCancel:` callback; `ReplayCancellationGuard` handles in-flight live
        // cancellation via `withTaskCancellationHandler` and stream drop via `deinit`.
        return AsyncThrowingStream {
            try await pump.next()
        }
    }

    private func yieldSSE(
        _ data: Data,
        to continuation: LiveSSEChannel,
        stream: StreamKey,
        isPriming: Bool = false
    ) {
        if case .dropped = continuation.yield(data, isPriming: isPriming) {
            logger.warning(
                "SSE stream buffer full; closing stream for Last-Event-ID resumption",
                metadata: [
                    "stream": "\(stream.logDescription)",
                    "capacity": "\(continuation.capacity)",
                    "byteCapacity": "\(continuation.byteCapacity)",
                ]
            )
            detachSSEStream(for: stream, continuation: continuation)
        }
    }

    /// Detaches and finishes a live SSE stream without closing the logical
    /// stream or discarding `openRequestIDs` / `storedEvents`, so the client
    /// receives its contiguous buffered prefix and clean EOF and can reconnect
    /// with `Last-Event-ID`.
    private func detachSSEStream(
        for stream: StreamKey,
        continuation: LiveSSEChannel
    ) {
        streamGenerations[stream] = nil
        switch stream {
        case .standalone:
            standaloneSSEContinuation = nil
        case .request(let requestID):
            requestSSEContinuations.removeValue(forKey: requestID)
            httpRequestContexts.removeValue(forKey: requestID)
        }
        continuation.finish()
    }

    private func sendPrimingEvent(
        on stream: StreamKey,
        continuation: LiveSSEChannel,
        protocolVersion: String
    ) {
        guard Version.profile(for: protocolVersion).allowsPrimingEvents else { return }

        if case .request(let requestID) = stream {
            requestStreamsWithEventID.insert(requestID)
        }
        let primingEventID = unstoredEventID(on: stream)
        let primingEvent = SSEEvent.priming(id: primingEventID, retry: retryInterval?.wholeMilliseconds)
        yieldSSE(primingEvent.formatted(), to: continuation, stream: stream, isPriming: true)
    }

    private func extractProtocolVersion(from body: Data, request: HTTPRequest, isInitialize: Bool) -> String {
        // Only initialize requests carry protocolVersion in params; skip JSON parsing on all other requests.
        struct Probe: Decodable {
            struct Params: Decodable {
                let protocolVersion: String?
            }
            let params: Params?
        }
        if isInitialize,
            let version = (try? JSONDecoder().decode(Probe.self, from: body))?.params?.protocolVersion
        {
            // The revision the session is negotiated to, but a client asking
            // for an older one than any served keeps its own.
            return min(version, negotiatedVersion(for: version))
        }
        // For other requests, use the header
        return request.value(forHeader: HTTPHeaderName.protocolVersion) ?? defaultVersion
    }

    // MARK: - Session Helpers

    private func echoedSessionID(for request: HTTPRequest) -> String? {
        guard let sessionID,
            request.value(forHeader: HTTPHeaderName.sessionID)?.isExactly(sessionID) == true
        else { return nil }
        return sessionID
    }

    /// The session ID for a response to a request that has not been checked
    /// against the session's principal: as ``echoedSessionID(for:)`` while
    /// the session is not bound, and `nil` for a bound one, so a caller that
    /// learned the ID cannot confirm it.
    private func unverifiedEchoedSessionID(for request: HTTPRequest) -> String? {
        owner == nil ? echoedSessionID(for: request) : nil
    }

    private func sessionHeaders() -> [String: String] {
        var headers: [String: String] = [:]
        if let sessionID {
            headers[HTTPHeaderName.sessionID] = sessionID
        }
        return headers
    }

    private func withoutSessionHeader(_ response: HTTPResponse) -> HTTPResponse {
        var copy = response
        copy.headers = copy.headers.filter {
            $0.key.caseInsensitiveCompare(HTTPHeaderName.sessionID) != .orderedSame
        }
        return copy
    }

    private func isValidSessionID(_ id: String) -> Bool {
        guard !id.isEmpty else { return false }
        return id.utf8.allSatisfy { $0 >= 0x21 && $0 <= 0x7E }
    }

    // MARK: - Stream Control

    /// Closes the live SSE stream for `requestID` without sending a response,
    /// prompting client reconnection mid-call (SEP-1699).
    ///
    /// Does nothing if `requestID` has no open SSE stream or has not yet
    /// emitted an SSE event ID (for example on `2024-11-05`, which has no
    /// priming events, before any notification is sent). Subsequent
    /// notifications and the eventual response are stored in the transport's
    /// event store and replayed when the client reconnects with
    /// `Last-Event-ID`, bounded by `eventStoreCapacity` and
    /// `eventStoreByteCapacity` (resuming an evicted stream fails with HTTP
    /// 400). Detaching the stream immediately clears ``httpRequest(for:)`` so
    /// it returns `nil`.
    ///
    /// - Parameter requestID: The JSON-RPC ID of the in-flight request whose
    ///   SSE stream should be closed.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#resumability-and-redelivery
    public func closeSSEStream(for requestID: ID) {
        guard requestStreamsWithEventID.contains(requestID),
            let continuation = requestSSEContinuations[requestID]
        else { return }
        logger.debug("Closing SSE stream for request", metadata: ["requestID": "\(LogRedaction.peerID(requestID))"])
        detachSSEStream(for: .request(requestID), continuation: continuation)
    }

    // MARK: - HTTP Context

    /// Returns the HTTP request that carried the JSON-RPC request `id`, until
    /// its response is routed, its stream closes or the session terminates.
    ///
    /// ``Server`` puts it in ``Server/HandlerContext/httpRequest``.
    ///
    /// - Parameter id: The JSON-RPC ID of a request the client POSTed.
    /// - Returns: The HTTP request, or `nil` when the request is no longer in flight.
    public func httpRequest(for id: ID) async -> HTTPRequest? {
        httpRequestContexts[id]
    }

    /// Renamed to ``httpRequest(for:)``.
    @available(*, unavailable, renamed: "httpRequest(for:)")
    public func httpRequestContext(for id: ID) -> HTTPRequest? {
        fatalError()
    }

    // MARK: - Termination

    /// Closes the streams of a session a refused `initialize` dropped and
    /// forgets its stored events, so a session created next on this transport,
    /// possibly by another principal, gets none of them. `eventCounter` and
    /// `streamGenerationCounter` keep counting, so a stale stream's
    /// termination cannot touch the next session's streams.
    private func dropSessionStreams() {
        for (_, continuation) in requestSSEContinuations {
            continuation.finish()
        }
        requestSSEContinuations.removeAll()
        httpRequestContexts.removeAll()
        openRequestIDs.removeAll()
        requestStreamsWithEventID.removeAll()
        streamGenerations.removeAll()
        standaloneSSEContinuation?.finish()
        standaloneSSEContinuation = nil
        storedEvents.removeAll()
        storedEventsHead = 0
        storedBytes = 0
        storedEventCounts.removeAll()
        evictedThrough.removeAll()
    }

    /// Terminates the session, closing all active streams.
    /// After validation, requests without a session ID get 400; if a session
    /// existed, requests with any session ID get 404.
    private func terminate() {
        guard !terminated else { return }
        terminated = true

        logger.info("Terminating session")

        // Close all request SSE streams
        for (_, continuation) in requestSSEContinuations {
            continuation.finish()
        }
        requestSSEContinuations.removeAll()
        httpRequestContexts.removeAll()
        openRequestIDs.removeAll()
        requestStreamsWithEventID.removeAll()
        streamGenerations.removeAll()

        // Close standalone GET stream
        standaloneSSEContinuation?.finish()
        standaloneSSEContinuation = nil

        // Clear stored events
        storedEvents.removeAll()
        storedEventsHead = 0
        storedBytes = 0
        storedEventCounts.removeAll()
        evictedThrough.removeAll()

        // Close incoming stream
        incomingContinuation.finish()
    }
}
