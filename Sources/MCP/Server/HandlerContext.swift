import Foundation
import Synchronization

/// The lifetime state shared by every copy of a ``Server/HandlerContext`` or running task.
///
/// Operations check this state before hopping to the server actor and again on the actor
/// before starting a transport send. Once the request finishes or is cancelled, no further
/// operation starts.
final class RequestLifetime: Sendable {
    private enum State {
        case active
        case cancelled
        case finished
    }

    private let state = Mutex(State.active)

    /// Checks that the request is still active.
    ///
    /// - Throws: ``MCPError/requestFinished`` after the request has finished, or
    ///   `CancellationError` after it was cancelled.
    func check() throws {
        switch state.withLock({ $0 }) {
        case .active:
            return
        case .cancelled:
            throw CancellationError()
        case .finished:
            throw MCPError.requestFinished
        }
    }

    /// Marks an active request finished so later operations throw ``MCPError/requestFinished``.
    func finish() {
        state.withLock { state in
            if state == .active {
                state = .finished
            }
        }
    }

    /// Marks an active request cancelled so later operations throw `CancellationError`.
    func cancel() {
        state.withLock { state in
            if state == .active {
                state = .cancelled
            }
        }
    }
}

extension Server {
    /// The request a handler serves, and the operations that belong to it.
    ///
    /// A handler context is the only way to reach the originating request and send
    /// request-scoped notifications, progress, or server-to-client requests. Pass the
    /// context to code several calls deep, as you would a `Logger`; a `Task.detached` that
    /// captures it keeps it.
    ///
    /// Its data properties stay readable after the handler returns; its operations then
    /// throw ``MCPError/requestFinished``, and after the request is cancelled,
    /// `CancellationError`. Copies share that lifetime state.
    ///
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/progress
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/progress
    public struct HandlerContext: Sendable {
        /// The JSON-RPC ID of the request.
        public let requestID: ID

        /// The method of the request, such as `tools/call`.
        public let method: String

        /// The request's `_meta`, as the client sent it.
        public let meta: Metadata?

        /// The HTTP request that carried the request; `nil` on transports that don't carry
        /// HTTP context (stdio, in-memory) or for contexts created without one.
        public let httpRequest: HTTPRequest?

        /// The protocol version of the request: from its `_meta` at 2026-07-28, otherwise the
        /// version `initialize` negotiated.
        public let protocolVersion: String?

        /// The capabilities the client declared for this request, or at `initialize` for
        /// handshake connections.
        public let clientCapabilities: Client.Capabilities?

        /// The client implementation, if it identified itself.
        public let clientInfo: Implementation?

        /// The lowest log level the client wants for this request (2026-07-28). Stateless
        /// requests that omit it receive no log notifications.
        public let logLevel: LogLevel?

        /// Whether the request is a self-contained 2026-07-28 request.
        public let isStateless: Bool

        /// The client's responses to the server's input requests on a multi
        /// round-trip retry (SEP-2322), keyed as the requests were; `nil` on
        /// the first round or for methods that do not carry input responses.
        public internal(set) var inputResponses: [String: InputResponse]?

        /// The plaintext `requestState` echoed from the previous round of a
        /// multi round-trip request (SEP-2322); `nil` on the first round or
        /// when no state was sent.
        public internal(set) var requestState: String?

        /// The feature profile of ``protocolVersion``.
        public var profile: ProtocolProfile? { protocolVersion.map(Version.profile(for:)) }

        /// Renamed to ``httpRequest``.
        @available(*, unavailable, renamed: "httpRequest")
        public var httpContext: HTTPRequest? { fatalError() }

        /// Shared lifetime state checked before each operation and finished before writing the response.
        let lifetime: RequestLifetime

        /// The server handling this request; `nil` for contexts created directly by the application.
        weak var server: Server?

        /// How the request may run as a task; set for `tools/call` on a server with tasks enabled.
        var taskRuntime: TaskRuntime?

        /// Checks a registered tool's final result against its output schema and throws
        /// -32603 when it does not match; set by `callRegisteredTool` on a server with a
        /// schema validator.
        var toolResultCheck: (@Sendable (CallTool.Result) throws(MCPError) -> CallTool.Result)?

        /// Sends input requests to the client during the request; set on connections that allow
        /// server requests.
        var inputBridge: InputBridge?

        /// Creates a context, for testing a handler without a server.
        ///
        /// Its operations throw ``MCPError/notConnected``.
        ///
        /// - Parameters:
        ///   - requestID: See ``requestID``.
        ///   - method: See ``method``.
        ///   - meta: See ``meta``.
        ///   - httpRequest: See ``httpRequest``.
        ///   - protocolVersion: See ``protocolVersion``.
        ///   - clientCapabilities: See ``clientCapabilities``.
        ///   - clientInfo: See ``clientInfo``.
        ///   - logLevel: See ``logLevel``.
        ///   - isStateless: See ``isStateless``.
        ///   - inputResponses: See ``inputResponses``.
        ///   - requestState: See ``requestState``.
        public init(
            requestID: ID,
            method: String,
            meta: Metadata? = nil,
            httpRequest: HTTPRequest? = nil,
            protocolVersion: String? = nil,
            clientCapabilities: Client.Capabilities? = nil,
            clientInfo: Implementation? = nil,
            logLevel: LogLevel? = nil,
            isStateless: Bool = false,
            inputResponses: [String: InputResponse]? = nil,
            requestState: String? = nil
        ) {
            self.requestID = requestID
            self.method = method
            self.meta = meta
            self.httpRequest = httpRequest
            self.protocolVersion = protocolVersion
            self.clientCapabilities = clientCapabilities
            self.clientInfo = clientInfo
            self.logLevel = logLevel
            self.isStateless = isStateless
            self.inputResponses = inputResponses
            self.requestState = requestState
            self.lifetime = RequestLifetime()
            self.server = nil
        }

        /// Creates a live handler context bound to `server` and `lifetime`.
        init(
            server: Server,
            lifetime: RequestLifetime,
            requestID: ID,
            method: String,
            meta: Metadata?,
            httpRequest: HTTPRequest?,
            protocolVersion: String?,
            clientCapabilities: Client.Capabilities?,
            clientInfo: Implementation?,
            logLevel: LogLevel?,
            isStateless: Bool
        ) {
            self.requestID = requestID
            self.method = method
            self.meta = meta
            self.httpRequest = httpRequest
            self.protocolVersion = protocolVersion
            self.clientCapabilities = clientCapabilities
            self.clientInfo = clientInfo
            self.logLevel = logLevel
            self.isStateless = isStateless
            self.inputResponses = nil
            self.requestState = nil
            self.lifetime = lifetime
            self.server = server
        }
    }
}

extension Server.HandlerContext {
    /// The MCP Apps settings that the client declares; `nil` when it does not
    /// declare the extension.
    ///
    /// A server can give its views only to clients that render them. At
    /// 2026-07-28 a list that varies with the declared capabilities should not
    /// be shared between clients: give it the ``CacheScope/private`` cache
    /// scope. It is simpler to give tools their ``Tool/ui`` for every client,
    /// with meaningful `content` for clients without views.
    ///
    /// - Complexity: O(*n*) in the size of the client's `io.modelcontextprotocol/ui` settings.
    public var clientUISettings: UIExtensionSettings? {
        UIExtensionSettings(extensions: clientCapabilities?.extensions)
    }

    /// Sends a notification on this request's stream.
    ///
    /// List-changed and resource-updated notifications are also broadcast to every
    /// matching `subscriptions/listen` stream with their custom `_meta` intact
    /// (client-request envelope keys are stripped and
    /// `io.modelcontextprotocol/subscriptionId` is stamped per stream). Avoid
    /// attaching caller-private metadata to broadcast notifications, or call
    /// ``Server/notify(_:where:)`` to restrict recipients.
    ///
    /// - Parameter notification: The notification message to send.
    /// - Throws: ``MCPError/requestFinished`` after the handler returned; `CancellationError`
    ///   after the request was cancelled; ``MCPError/notConnected`` when the server is not
    ///   connected or the context was created without a server; or a transport error.
    public func notify<N: Notification>(_ notification: Message<N>) async throws {
        try Task.checkCancellation()
        try lifetime.check()
        guard let server else { throw MCPError.notConnected }
        try await server.notifyFromContext(notification, context: self)
    }

    /// Reports progress for the request's progress token; does nothing when the request has none.
    ///
    /// - Parameters:
    ///   - progress: The progress so far.
    ///   - total: The total amount of work, if known.
    ///   - message: An optional human-readable status message.
    /// - Throws: ``MCPError/requestFinished`` after the handler returned; `CancellationError`
    ///   after the request was cancelled; ``MCPError/notConnected`` when the server is not
    ///   connected or the context was created without a server; or a transport error.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/progress
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/progress
    public func reportProgress(
        _ progress: Double,
        total: Double? = nil,
        message: String? = nil
    ) async throws {
        try Task.checkCancellation()
        try lifetime.check()
        guard let server else { throw MCPError.notConnected }
        guard let token = meta?.progressToken else {
            try await server.checkContextActive(self)
            return
        }
        try await server.notifyFromContext(
            ProgressNotification.message(
                .init(progressToken: token, progress: progress, total: total, message: message)),
            context: self
        )
    }

    /// Asks the client for input during the request (handshake revisions) and waits for the
    /// responses, keyed as `requests` were.
    ///
    /// At 2026-07-28, server-to-client requests are not supported; return an input-required
    /// result instead.
    ///
    /// - Parameter requests: The input requests to send, keyed by caller-chosen identifiers.
    /// - Returns: The client's responses, under the same keys.
    /// - Throws: ``MCPError/requestFinished`` after the handler returned; `CancellationError`
    ///   after the request was cancelled; ``MCPError/notConnected`` when the server is not
    ///   connected or the context was created without a server; ``MCPError/invalidRequest(_:)``
    ///   at 2026-07-28; ``MCPError/missingRequiredClientCapabilities(_:message:)`` when the
    ///   client did not declare a needed capability.
    public func requestInput(_ requests: [String: InputRequest]) async throws -> [String: InputResponse] {
        try Task.checkCancellation()
        try lifetime.check()
        guard let server else { throw MCPError.notConnected }
        return try await server.requestInputFromContext(requests, context: self)
    }

    /// Asks the user for input with a form elicitation.
    ///
    /// At 2026-07-28, server-to-client requests are not supported; return an input-required
    /// result instead.
    ///
    /// - Parameters:
    ///   - message: The message to display to the user.
    ///   - requestedSchema: The JSON schema describing the expected response.
    ///   - meta: Optional request metadata.
    /// - Returns: The elicitation result containing the user's action and optional content.
    /// - Throws: ``MCPError/requestFinished`` after the handler returned; `CancellationError`
    ///   after the request was cancelled; ``MCPError/notConnected`` when the server is not
    ///   connected or the context was created without a server; ``MCPError/invalidRequest(_:)``
    ///   at 2026-07-28; ``MCPError/methodNotFound(_:)`` in strict mode when the client did not
    ///   declare form elicitation.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation
    public func requestElicitation(
        message: String,
        requestedSchema: Elicitation.RequestedSchema = .init(),
        meta: Metadata? = nil
    ) async throws -> CreateElicitation.Result {
        try Task.checkCancellation()
        try lifetime.check()
        guard let server else { throw MCPError.notConnected }
        return try await server.requestFormElicitationFromContext(
            message: message,
            requestedSchema: requestedSchema,
            meta: meta,
            context: self
        )
    }

    /// Directs the user to `url` with a URL-mode elicitation.
    ///
    /// At 2026-07-28, server-to-client requests are not supported; return an input-required
    /// result instead.
    ///
    /// - Parameters:
    ///   - message: The message to display to the user.
    ///   - url: The URL to direct the user to.
    ///   - elicitationID: Unique identifier for this elicitation.
    ///   - meta: Optional request metadata.
    /// - Returns: The elicitation result containing the user's action.
    /// - Throws: ``MCPError/requestFinished`` after the handler returned; `CancellationError`
    ///   after the request was cancelled; ``MCPError/notConnected`` when the server is not
    ///   connected or the context was created without a server; ``MCPError/invalidRequest(_:)``
    ///   at 2026-07-28; ``MCPError/methodNotFound(_:)`` in strict mode when the client did not
    ///   declare URL elicitation.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation
    public func requestElicitation(
        message: String,
        url: URL,
        elicitationID: String,
        meta: Metadata? = nil
    ) async throws -> CreateElicitation.Result {
        try Task.checkCancellation()
        try lifetime.check()
        guard let server else { throw MCPError.notConnected }
        return try await server.requestURLElicitationFromContext(
            message: message,
            url: url,
            elicitationID: elicitationID,
            meta: meta,
            context: self
        )
    }

    /// Sends a log message notification on this request's stream.
    ///
    /// A stateless (2026-07-28) request receives messages only at or above ``logLevel`` (and
    /// none when ``logLevel`` is `nil`). On handshake connections the built-in
    /// `logging/setLevel` handler records the client's level.
    ///
    /// - Parameters:
    ///   - level: The severity level of the log message.
    ///   - logger: Optional logger name to identify the source.
    ///   - data: Arbitrary JSON-serializable data for the log message.
    /// - Throws: ``MCPError/requestFinished`` after the handler returned; `CancellationError`
    ///   after the request was cancelled; ``MCPError/notConnected`` when the server is not
    ///   connected or the context was created without a server; or a transport error.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/utilities/logging
    @available(
        *, deprecated,
        message: "Logging is deprecated by the specification (SEP-2577) and can be removed in the first revision released on or after 2027-07-28. To migrate, log to stderr (stdio) or use OpenTelemetry."
    )
    public func log(
        level: LogLevel,
        logger: String? = nil,
        data: Value
    ) async throws {
        try Task.checkCancellation()
        try lifetime.check()
        guard let server else { throw MCPError.notConnected }
        try await server.logFromContext(level: level, logger: logger, data: data, context: self)
    }

    /// Sends a log message notification with encodable data on this request's stream.
    ///
    /// - Parameters:
    ///   - level: The severity level of the log message.
    ///   - logger: Optional logger name to identify the source.
    ///   - data: Any encodable data for the log message.
    /// - Throws: ``MCPError/requestFinished`` after the handler returned; `CancellationError`
    ///   after the request was cancelled; ``MCPError/notConnected`` when the server is not
    ///   connected or the context was created without a server; or an encoding or transport error.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/utilities/logging
    @available(
        *, deprecated,
        message: "Logging is deprecated by the specification (SEP-2577) and can be removed in the first revision released on or after 2027-07-28. To migrate, log to stderr (stdio) or use OpenTelemetry."
    )
    public func log<T: Encodable>(
        level: LogLevel,
        logger: String? = nil,
        data: T
    ) async throws {
        try Task.checkCancellation()
        try lifetime.check()
        guard let server else { throw MCPError.notConnected }
        let value = try Value(encoding: data)
        try await server.logFromContext(level: level, logger: logger, data: value, context: self)
    }

    /// Requests sampling from the client for this request.
    ///
    /// At 2026-07-28, server-to-client requests are not supported; return an input-required
    /// result instead.
    ///
    /// - Parameters:
    ///   - messages: The conversation history to send to the LLM.
    ///   - modelPreferences: Model selection preferences.
    ///   - systemPrompt: Optional system prompt.
    ///   - includeContext: What MCP context to include.
    ///   - temperature: Controls randomness (0.0 to 1.0).
    ///   - maxTokens: Maximum tokens to generate.
    ///   - stopSequences: Array of sequences that stop generation.
    ///   - tools: Tools the model can use during this request.
    ///   - toolChoice: Whether the model can, must, or must not use the tools.
    ///   - meta: Optional request metadata.
    /// - Returns: The sampling result containing the model used, stop reason, role, and content.
    /// - Throws: ``MCPError/requestFinished`` after the handler returned; `CancellationError`
    ///   after the request was cancelled; ``MCPError/notConnected`` when the server is not
    ///   connected or the context was created without a server; ``MCPError/invalidRequest(_:)``
    ///   at 2026-07-28; ``MCPError/methodNotFound(_:)`` when required client capabilities were
    ///   not declared; ``MCPError/invalidParams(_:)`` when tool messages break the spec rules.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/sampling
    @available(
        *, deprecated,
        message: "Sampling is deprecated by the specification (SEP-2577) and can be removed in the first revision released on or after 2027-07-28. To migrate, call the API of an LLM provider from the server."
    )
    public func requestSampling(
        messages: [Sampling.Message],
        modelPreferences: Sampling.ModelPreferences? = nil,
        systemPrompt: String? = nil,
        includeContext: Sampling.ContextInclusion? = nil,
        temperature: Double? = nil,
        maxTokens: Int,
        stopSequences: [String]? = nil,
        tools: [Tool]? = nil,
        toolChoice: CreateSamplingMessage.ToolChoice? = nil,
        meta: Metadata? = nil
    ) async throws -> CreateSamplingMessage.Result {
        try Task.checkCancellation()
        try lifetime.check()
        guard let server else { throw MCPError.notConnected }
        return try await server.requestSamplingFromContext(
            messages: messages,
            modelPreferences: modelPreferences,
            systemPrompt: systemPrompt,
            includeContext: includeContext,
            temperature: temperature,
            maxTokens: maxTokens,
            stopSequences: stopSequences,
            tools: tools,
            toolChoice: toolChoice,
            meta: meta,
            context: self
        )
    }
}
