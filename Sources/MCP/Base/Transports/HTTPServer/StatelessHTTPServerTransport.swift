import Foundation
import Logging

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
/// - At most 1,024 messages are buffered per request for a
///   slow client; older notifications are dropped first, never the response.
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

    /// A message the server sends for a request in flight.
    private enum Outgoing: Sendable {
        /// A notification or request related to the request.
        case message(Data)
        /// The response, with the client's id, and its error code if any.
        case response(Data, errorCode: Int?)
        /// The client cancelled the request; no response follows.
        case cancelled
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
        /// Messages the server sends for this request, ending with the response.
        let outgoing: AsyncStream<Outgoing>.Continuation
    }

    /// The most messages buffered for one request while its client reads
    /// slowly. The oldest are dropped first; the response is always last.
    static let maximumBufferedMessages = 1024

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
    /// - Throws: ``MCPError/notConnected`` before ``connect()``, or
    ///   ``MCPError/connectionClosed`` after ``disconnect()``.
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
                    exchange.outgoing.yield(.response(response, errorCode: scanned.errorCode))
                    exchange.outgoing.finish()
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
                exchange.outgoing.yield(.message(payload))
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
            exchange.outgoing.yield(.response(response, errorCode: rewritten.errorCode))
            exchange.outgoing.finish()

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
            exchange.outgoing.yield(.message(payload))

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
        exchange.outgoing.yield(.response(fallback, errorCode: error.code.rawValue))
        exchange.outgoing.finish()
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
            if isSubscriptionStream,
                !(request.value(forHeader: HTTPHeaderName.accept) ?? "").contains(ContentType.sse)
            {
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
    /// case-sensitive; surrounding whitespace is ignored.
    private static func standardHeaderError(
        _ request: HTTPRequest, fields: JSONRPCMessageFields.RequestFields
    ) -> MCPError? {
        guard usesStandardHeaders(request), let method = fields.method else { return nil }

        let methodHeader = request.value(forHeader: MCPRequestHeaders.method)?
            .trimmingCharacters(in: .whitespaces)
        guard let methodHeader else {
            return .headerMismatch("Missing \(MCPRequestHeaders.method) header")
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
        guard MCPRequestHeaders.decode(raw)?.isExactly(expected) == true else {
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

        let (outgoing, continuation) = AsyncStream<Outgoing>.makeStream(
            bufferingPolicy: .bufferingNewest(Self.maximumBufferedMessages))
        exchanges[internalID] = Exchange(
            clientID: clientID,
            request: request,
            isSubscriptionStream: isSubscriptionStream,
            outgoing: continuation)
        incomingContinuation.yield(rewritten)

        let acceptsSSE = (request.value(forHeader: HTTPHeaderName.accept) ?? "").contains(ContentType.sse)
        let logger = self.logger
        let keepAliveInterval = self.keepAliveInterval
        // The adapter cancels this task when the client goes away before the
        // response is decided: cancel the request, as for a closed SSE stream.
        return await withTaskCancellationHandler {
            await Self.respond(
                to: outgoing, clientID: clientID,
                isStateless: isStateless, acceptsSSE: acceptsSSE, keepAliveInterval: keepAliveInterval,
                logger: logger,
                onAbandon: { [weak self] in
                    Task { await self?.abandon(internalID) }
                })
        } onCancel: {
            Task { [weak self] in await self?.abandon(internalID) }
        }
    }

    /// Waits for the server's messages for one request and turns them into
    /// the HTTP response: JSON, or an SSE stream once a notification arrives.
    ///
    /// Runs off the transport's actor so SSE forwarding and keep-alive ticks
    /// do not contend with incoming request handling or retain the transport.
    private nonisolated static func respond(
        to outgoing: AsyncStream<Outgoing>, clientID: ID,
        isStateless: Bool, acceptsSSE: Bool, keepAliveInterval: Duration?, logger: Logger,
        onAbandon: @escaping @Sendable () -> Void
    ) async -> HTTPResponse {
        await withCheckedContinuation { (decision: CheckedContinuation<HTTPResponse, Never>) in
            Task {
                var stream: AsyncThrowingStream<Data, Swift.Error>.Continuation?
                var keepAlive: Task<Void, Never>?
                defer { keepAlive?.cancel() }
                for await message in outgoing {
                    switch message {
                    case .response(let data, let errorCode):
                        if let stream {
                            stream.yield(SSEEvent.message(data: data).formatted())
                            stream.finish()
                        } else {
                            decision.resume(
                                returning: Self.jsonResponse(data, errorCode: errorCode, isStateless: isStateless))
                        }
                        return
                    case .cancelled:
                        // No response follows a cancelled request.
                        if let stream {
                            stream.finish()
                        } else {
                            decision.resume(returning: .accepted())
                        }
                        return
                    case .message(let data):
                        guard acceptsSSE else {
                            logger.debug("Notification dropped: client does not accept SSE")
                            continue
                        }
                        if stream == nil {
                            let (sse, sseContinuation) = AsyncThrowingStream<Data, Swift.Error>
                                .makeStream(bufferingPolicy: .bufferingNewest(Self.maximumBufferedMessages))
                            let heartbeat = keepAliveInterval.map { interval in
                                let clampedInterval = AsyncSleeper.clamp(interval)
                                return Task {
                                    while (try? await Task.sleep(for: clampedInterval)) != nil {
                                        sseContinuation.yield(Self.keepAliveComment)
                                    }
                                }
                            }
                            keepAlive = heartbeat
                            // The client went away: cancel the request.
                            sseContinuation.onTermination = { termination in
                                heartbeat?.cancel()
                                if case .cancelled = termination {
                                    onAbandon()
                                }
                            }
                            stream = sseContinuation
                            decision.resume(
                                returning: .stream(
                                    sse,
                                    headers: [
                                        HTTPHeaderName.contentType: ContentType.sse,
                                        HTTPHeaderName.cacheControl: "no-cache, no-transform",
                                        HTTPHeaderName.connection: "keep-alive",
                                    ]))
                        }
                        stream?.yield(SSEEvent.message(data: data).formatted())
                    }
                }
                // The transport terminated or the request was abandoned
                // before the server answered.
                if let stream {
                    stream.finish(throwing: MCPError.connectionClosed)
                } else {
                    decision.resume(
                        returning: .error(statusCode: 503, .connectionClosed, id: clientID))
                }
            }
        }
    }

    /// Forgets a request whose client went away and cancels it in the
    /// server, so that long-lived handlers such as `subscriptions/listen` end.
    private func abandon(_ internalID: ID) {
        guard let exchange = exchanges.removeValue(forKey: internalID) else { return }
        exchange.outgoing.finish()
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
        exchange.outgoing.yield(.cancelled)
        exchange.outgoing.finish()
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
