import Foundation
import Logging

/// Internal registry storing tools added through ``Server``'s high-level tool API.
struct ToolRegistry: Sendable {
    struct Entry: Sendable {
        let id: UInt64
        var tool: Tool
        let toolInfo: Server.ToolInfo
        let hasHeaderAnnotation: Bool
        /// The tool's compiled schemas; `nil` when the server has no schema engine.
        let schemaChecks: ToolSchemaChecks?
        let handler: @Sendable (CallTool.Parameters, Server.HandlerContext, Logger?) async throws -> CallTool.Result
    }

    struct ListCacheKey: Hashable, Sendable {
        let isStateless: Bool
        let stripExecution: Bool
    }

    private var nextID: UInt64 = 0
    private(set) var generation: UInt64 = 0
    private var order: [ExactString] = []
    private var entries: [ExactString: Entry] = [:]
    private var toolsWithHeaderAnnotations = 0
    private var cachedListResults: [ListCacheKey: Data] = [:]

    var isEmpty: Bool { entries.isEmpty }

    /// Whether any registered tool has `x-mcp-header` parameters or an invalid header annotation.
    var hasAnyHeaderAnnotations: Bool { toolsWithHeaderAnnotations > 0 }

    var tools: [Tool] {
        order.compactMap { entries[$0]?.tool }
    }

    var orderedEntries: [Entry] {
        order.compactMap { entries[$0] }
    }

    func cachedListResult(for key: ListCacheKey) -> Data? {
        cachedListResults[key]
    }

    mutating func storeCachedListResult(_ data: Data, for key: ListCacheKey) {
        cachedListResults[key] = data
    }

    mutating func clearListCache() {
        cachedListResults.removeAll(keepingCapacity: true)
    }

    mutating func register(
        _ tool: Tool,
        schemaChecks: ToolSchemaChecks? = nil,
        handler: @escaping @Sendable (CallTool.Parameters, Server.HandlerContext, Logger?) async throws -> CallTool.Result
    ) -> UInt64 {
        nextID &+= 1
        generation &+= 1
        cachedListResults.removeAll(keepingCapacity: true)
        let id = nextID
        let key = ExactString(tool.name)
        if let existing = entries[key] {
            if existing.hasHeaderAnnotation {
                toolsWithHeaderAnnotations -= 1
            }
        } else {
            order.append(key)
        }
        let parameters = try? MCPRequestHeaders.parameters(in: tool.inputSchema)
        let headers: Server.ToolHeaders = parameters.map(Server.ToolHeaders.valid) ?? .invalid
        let hasHeaderAnnotation: Bool = switch headers {
        case .valid(let params): !params.isEmpty
        case .invalid: true
        }
        let toolInfo = Server.ToolInfo(
            headers: headers,
            taskSupport: tool.execution?.taskSupport?.known ?? .forbidden)
        if hasHeaderAnnotation {
            toolsWithHeaderAnnotations += 1
        }
        entries[key] = Entry(
            id: id, tool: tool, toolInfo: toolInfo,
            hasHeaderAnnotation: hasHeaderAnnotation, schemaChecks: schemaChecks, handler: handler)
        return id
    }

    mutating func remove(named name: String, matchingID: UInt64? = nil) -> Bool {
        let key = ExactString(name)
        guard let existing = entries[key] else { return false }
        if let matchingID, existing.id != matchingID { return false }
        generation &+= 1
        cachedListResults.removeAll(keepingCapacity: true)
        if existing.hasHeaderAnnotation {
            toolsWithHeaderAnnotations -= 1
        }
        entries.removeValue(forKey: key)
        order.removeAll { $0 == key }
        return true
    }

    func entry(named name: String) -> Entry? {
        entries[ExactString(name)]
    }

    func toolInfo(named name: String) -> Server.ToolInfo? {
        entries[ExactString(name)]?.toolInfo
    }
}

extension Server {
    /// A handle for a tool registered on a ``Server``.
    ///
    /// Call ``remove()`` to unregister the tool. The handle holds only a weak
    /// reference to its server and never creates a retain cycle.
    public struct ToolRegistration: Sendable {
        /// The name of the registered tool.
        public let name: String

        private weak var server: Server?
        private let id: UInt64

        init(name: String, id: UInt64, server: Server) {
            self.name = name
            self.id = id
            self.server = server
        }

        /// Removes the registered tool from the server.
        ///
        /// Removing a tool that was already removed, replaced by a newer
        /// registration with the same name, or whose server was deallocated
        /// has no effect.
        public func remove() async {
            await server?.removeTool(named: name, matchingID: id)
        }
    }

    /// Registers a tool with a handler that receives raw JSON arguments.
    ///
    /// Non-``MCPError``, non-`CancellationError` errors thrown by `handler`
    /// become tool error results (`isError: true`) using
    /// `LocalizedError.errorDescription` when available or `"The tool failed."`
    /// otherwise (wrapped in a task for 2025-11-25 task-augmented calls);
    /// ``MCPError`` and `CancellationError` are rethrown unchanged,
    /// and any error thrown while `Task.isCancelled` throws `CancellationError`.
    ///
    /// When the server was created without explicit `capabilities`
    /// (`capabilities: nil`), registering a tool automatically enables
    /// ``Server/Capabilities/tools`` with `listChanged: true`. Installs default
    /// `tools/list` and `tools/call` handlers unless you installed your own
    /// with ``setHandler(for:_:)``. Replacing an existing tool with the same
    /// name updates it in place while preserving listing order.
    ///
    /// When the server is running and declares `tools.listChanged == true`,
    /// adding or replacing a tool emits ``ToolListChangedNotification`` to
    /// connected clients and open `subscriptions/listen` streams.
    ///
    /// - Parameters:
    ///   - tool: The tool definition exposed in `tools/list`.
    ///   - handler: An asynchronous closure receiving the call's arguments
    ///     (empty dictionary when omitted) and ``HandlerContext``, returning a
    ///     ``CallTool/Result``.
    /// - Returns: A ``ToolRegistration`` handle that removes this tool when
    ///   ``ToolRegistration/remove()`` is called.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/tools
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/server/tools
    @discardableResult
    public func addTool(
        _ tool: Tool,
        handler: @escaping @Sendable ([String: Value], HandlerContext) async throws -> CallTool.Result
    ) -> ToolRegistration {
        let toolName = tool.name
        return registerTool(tool) { params, context, logger in
            try await Self.executeToolHandler(toolName: toolName, context: context, logger: logger) {
                try await handler(params.arguments ?? [:], context)
            }
        }
    }

    /// Registers a tool whose arguments decode into a strongly typed `Decodable` value.
    ///
    /// Omitted `arguments` are decoded as an empty JSON object (`{}`). When
    /// argument decoding fails, the server returns a sanitized tool error
    /// result (`isError: true`) per SEP-1303 so the model can correct its call
    /// (wrapped in a task only for 2025-11-25 task-augmented calls; at
    /// 2026-07-28 the error is returned inline without creating a task).
    /// Non-``MCPError``, non-`CancellationError` errors thrown by `handler`
    /// become tool error results (`isError: true`) using
    /// `LocalizedError.errorDescription` when available or `"The tool failed."`
    /// otherwise (wrapped in a task for 2025-11-25 task-augmented calls);
    /// ``MCPError`` and `CancellationError` are rethrown unchanged,
    /// and any error thrown while `Task.isCancelled` throws `CancellationError`.
    ///
    /// When the server was created without explicit `capabilities`
    /// (`capabilities: nil`), registering a tool automatically enables
    /// ``Server/Capabilities/tools`` with `listChanged: true`. Installs default
    /// `tools/list` and `tools/call` handlers unless you installed your own
    /// with ``setHandler(for:_:)``. When the server is running and declares
    /// `tools.listChanged == true`, adding or replacing a tool emits
    /// ``ToolListChangedNotification``.
    ///
    /// - Parameters:
    ///   - tool: The tool definition exposed in `tools/list`.
    ///   - arguments: The `Decodable` type to decode `tools/call` arguments into.
    ///   - handler: An asynchronous closure receiving the decoded arguments and
    ///     ``HandlerContext``, returning a ``CallTool/Result``.
    /// - Returns: A ``ToolRegistration`` handle that removes this tool when
    ///   ``ToolRegistration/remove()`` is called.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/tools
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/server/tools
    @discardableResult
    public func addTool<Arguments: Decodable & Sendable>(
        _ tool: Tool,
        arguments: Arguments.Type,
        handler: @escaping @Sendable (Arguments, HandlerContext) async throws -> CallTool.Result
    ) -> ToolRegistration {
        let toolName = tool.name
        return registerTool(tool) { params, context, logger in
            let decoded: Arguments
            switch try Self.decodeToolArguments(params.arguments, as: arguments, toolName: toolName) {
            case .success(let value):
                decoded = value
            case .failure(let errorResult):
                return try await Self.deliverToolErrorResult(errorResult, context: context)
            }
            return try await Self.executeToolHandler(toolName: toolName, context: context, logger: logger) {
                try await handler(decoded, context)
            }
        }
    }

    /// Registers a tool with strongly typed `Decodable` arguments and `Encodable` structured output.
    ///
    /// Omitted `arguments` are decoded as an empty JSON object (`{}`). Argument
    /// decoding runs before task creation: when decoding fails, the server
    /// returns a sanitized tool error result (`isError: true`) per SEP-1303
    /// (inline at 2026-07-28 without allocating a task; wrapped in a task for
    /// 2025-11-25 task-augmented calls). Non-``MCPError``,
    /// non-`CancellationError` errors thrown by `handler` become tool error
    /// results (`isError: true`) using `LocalizedError.errorDescription` when
    /// available or `"The tool failed."` otherwise in both inline and
    /// task-backed execution; ``MCPError`` and `CancellationError` are rethrown
    /// unchanged, and any error thrown while `Task.isCancelled` throws
    /// `CancellationError`.
    ///
    /// When the server was created without explicit `capabilities`
    /// (`capabilities: nil`), registering a tool automatically enables
    /// ``Server/Capabilities/tools`` with `listChanged: true`. When the server
    /// is running and declares `tools.listChanged == true`, adding or replacing
    /// a tool emits ``ToolListChangedNotification``.
    ///
    /// When the handler returns an `Output` that encodes as a JSON object, the
    /// result sets ``CallTool/Result/structuredContent`` and also includes the
    /// serialized JSON as a text ``ContentBlock`` for backwards-compatible
    /// clients per the MCP specification. If `Output` encodes as a JSON string,
    /// the result contains that string as a single text block; any other JSON
    /// value is returned as a single text block containing its JSON encoding.
    ///
    /// When `tool.execution` permits tasks and the server runs with
    /// ``serveTasks(with:)``, eligible calls execute asynchronously through
    /// ``Server/HandlerContext/runAsTask(timeToLive:pollInterval:_:)``. In a
    /// task-backed call, the ``Server/HandlerContext`` passed to `handler`
    /// belongs to the completed task-creation request: its metadata properties
    /// (`clientInfo`, `clientCapabilities`, `httpRequest`, and
    /// `protocolVersion`) remain readable, while active request operations
    /// (`reportProgress`, `notify`, `log`, `requestInput`, `requestElicitation`,
    /// and `requestSampling`) throw ``MCPError/requestFinished``. If the
    /// handler needs task progress, status messages, or mid-task elicitation or
    /// input requests, use the ``CallTool/Result``-returning overload with
    /// ``Server/HandlerContext/runAsTask(timeToLive:pollInterval:_:)`` (which
    /// provides a ``TaskContext``).
    ///
    /// - Parameters:
    ///   - tool: The tool definition exposed in `tools/list`.
    ///   - arguments: The `Decodable` type to decode `tools/call` arguments into.
    ///   - output: The `Encodable` type returned by `handler`.
    ///   - handler: An asynchronous closure receiving the decoded arguments and
    ///     ``HandlerContext``, returning the structured output value.
    /// - Returns: A ``ToolRegistration`` handle that removes this tool when
    ///   ``ToolRegistration/remove()`` is called.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/tools#structured-content
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/server/tools
    @discardableResult
    public func addTool<Arguments: Decodable & Sendable, Output: Encodable & Sendable>(
        _ tool: Tool,
        arguments: Arguments.Type,
        output: Output.Type,
        handler: @escaping @Sendable (Arguments, HandlerContext) async throws -> Output
    ) -> ToolRegistration {
        let toolName = tool.name
        return registerTool(tool) { params, context, logger in
            let decoded: Arguments
            switch try Self.decodeToolArguments(params.arguments, as: arguments, toolName: toolName) {
            case .success(let value):
                decoded = value
            case .failure(let errorResult):
                return try await Self.deliverToolErrorResult(errorResult, context: context)
            }
            return try await Self.runToolWork(toolName: toolName, context: context, logger: logger) { callContext in
                let result = try await handler(decoded, callContext)
                return try Self.encodeStructuredToolOutput(result)
            }
        }
    }

    /// Removes the registered tool with the given name, if present.
    ///
    /// When the server is running, declares `tools.listChanged == true`, and a
    /// tool was removed, this emits ``ToolListChangedNotification`` to
    /// connected clients and open `subscriptions/listen` streams. Removing a
    /// name that is not registered has no effect and emits no notification.
    ///
    /// - Parameter name: The exact name of the tool to remove.
    public func removeTool(named name: String) {
        removeTool(named: name, matchingID: nil)
    }

    /// The tools currently registered via `addTool`, in deterministic registration order.
    ///
    /// Use this property inside a custom ``ListTools`` handler installed with
    /// ``setHandler(for:_:)`` when you want to customize listing while still
    /// serving tools registered via `addTool`.
    ///
    /// - Complexity: O(*n*) where *n* is the number of registered tools.
    public var registeredTools: [Tool] {
        toolRegistry.tools
    }

    /// Invokes a tool registered via `addTool`.
    ///
    /// Use this method inside a custom ``CallTool`` handler installed with
    /// ``setHandler(for:_:)`` to delegate calls to high-level registered tools.
    /// On a server with a schema engine, the call is checked against the tool's
    /// schemas as if it came through the registry (see ``JSONSchemaEngine``).
    ///
    /// - Parameters:
    ///   - params: The incoming `tools/call` request parameters.
    ///   - context: The ``HandlerContext`` for the call.
    /// - Returns: The ``CallTool/Result`` produced by the registered tool.
    /// - Throws: ``MCPError/invalidParams(_:)`` when no tool with `params.name`
    ///   is registered, ``MCPError/internalError(_:)`` when a schema check finds a
    ///   server fault, or any error thrown by the tool's handler.
    public func callRegisteredTool(
        _ params: CallTool.Parameters,
        context: HandlerContext
    ) async throws -> CallTool.Result {
        guard let entry = toolRegistry.entry(named: params.name) else {
            throw MCPError.invalidParams("Unknown tool: \(MCPRequestHeaders.sanitized(params.name))")
        }
        var callContext = context
        if callContext.inputResponses == nil {
            callContext.inputResponses = params.inputResponses
        }
        if callContext.requestState == nil {
            callContext.requestState = params.requestState
        }
        guard let checks = entry.schemaChecks else {
            return try await entry.handler(params, callContext, logger)
        }
        return try await Self.callValidated(entry, checks: checks, params: params, context: callContext, logger: logger)
    }

    /// Runs a registered tool between its schema checks, off the server's actor.
    @concurrent
    private static func callValidated(
        _ entry: ToolRegistry.Entry,
        checks: ToolSchemaChecks,
        params: CallTool.Parameters,
        context: HandlerContext,
        logger: Logger?
    ) async throws -> CallTool.Result {
        var callContext = context
        let toolName = params.name
        // An unusable schema is the server's fault and a retry cannot fix it: -32603.
        // The reason was logged at registration; per call it is debug detail only,
        // so that a client calling in a loop cannot flood the log.
        if let (kind, error) = checks.unusable {
            logger?.debug(
                "A tool schema cannot be used",
                metadata: ["tool": "\(MCPRequestHeaders.sanitized(toolName))", "schema": "\(kind)", "error": "\(error.logText)"])
            throw MCPError.internalError("Tool schema cannot be used")
        }
        switch checks.checkArguments(params.arguments, tool: toolName) {
        case .valid:
            break
        case .invalid(let message):
            return try await deliverToolErrorResult(.error(message), context: callContext)
        case .schemaFault(let error):
            // Not the arguments' fault, so not a tool error the model would retry.
            logger?.error(
                "Tool arguments could not be validated",
                metadata: ["tool": "\(MCPRequestHeaders.sanitized(toolName))", "reason": "\(error.reason.logText)"])
            throw MCPError.internalError("Tool schema cannot be used")
        }
        let objectOnly = !(context.profile?.allowsNonObjectStructuredContent ?? false)
        // A task-backed call is checked in runAsTask, when its work finishes.
        // A result that breaks the tool's own output schema is a server fault, not a tool
        // error the model could retry: -32603 with a generic message. The log names where
        // in the output schema it failed, never what the result holds.
        callContext.toolResultCheck = { result throws(MCPError) in
            guard let fault = checks.checkResult(result, objectOnly: objectOnly) else { return result }
            var metadata = fault.metadata
            metadata["tool"] = "\(MCPRequestHeaders.sanitized(toolName))"
            logger?.error("Tool result does not match its output schema", metadata: metadata)
            throw MCPError.internalError("Tool result does not match its output schema")
        }
        let result = try await entry.handler(params, callContext, logger)
        guard let check = callContext.toolResultCheck else { return result }
        return try check(result)
    }

    // MARK: - Internal helpers

    func registerTool(
        _ tool: Tool,
        handler: @escaping @Sendable (CallTool.Parameters, HandlerContext, Logger?) async throws -> CallTool.Result
    ) -> ToolRegistration {
        if hasApplicationHandler(for: ListTools.self) || hasApplicationHandler(for: CallTool.self) {
            logRegistryWarning(
                "addTool(\"\(MCPRequestHeaders.sanitized(tool.name))\") was called while a low-level tools/list or tools/call handler is installed via setHandler(for:_:); the low-level handler overrides the tool registry. Read registeredTools or delegate to callRegisteredTool(_:context:) inside your handler."
            )
        }

        let checks = schemaEngine.map { ToolSchemaChecks(tool: tool, engine: $0) }
        if let (kind, error) = checks?.unusable {
            // Tools are usually added before start(), when there is no logger yet;
            // logRegistryWarning keeps the message until there is one.
            logRegistryWarning(
                "The \(kind) schema of tool \"\(MCPRequestHeaders.sanitized(tool.name))\" cannot be used (\(error.logText)); calls to the tool will fail with -32603."
            )
        }
        let id = toolRegistry.register(tool, schemaChecks: checks, handler: handler)
        if derivesCapabilities {
            capabilities.tools = .init(listChanged: true)
        }

        registerDefault(ListTools.self) { [weak self] params, _ in
            guard let self else { throw MCPError.internalError("Server is gone") }
            if params.cursor != nil {
                throw MCPError.invalidParams("Invalid cursor")
            }
            return ListTools.Result(tools: await self.registeredTools)
        }
        registerDefault(CallTool.self) { [weak self] params, context in
            guard let self else { throw MCPError.internalError("Server is gone") }
            return try await self.callRegisteredTool(params, context: context)
        }

        emitListChanged(ToolListChangedNotification.message())
        return ToolRegistration(name: tool.name, id: id, server: self)
    }

    private func removeTool(named name: String, matchingID: UInt64?) {
        guard toolRegistry.remove(named: name, matchingID: matchingID) else { return }
        emitListChanged(ToolListChangedNotification.message())
    }

    enum DecodedToolArguments<Arguments> {
        case success(Arguments)
        case failure(CallTool.Result)
    }

    static func deliverToolErrorResult(
        _ errorResult: CallTool.Result,
        context: HandlerContext
    ) async throws -> CallTool.Result {
        if context.taskRuntime?.generation == .v1, context.taskRuntime?.accepted == true {
            return try await context.runAsTask { _ in errorResult }
        }
        return errorResult
    }

    static func executeToolHandler(
        toolName: String? = nil,
        context: HandlerContext? = nil,
        logger: Logger? = nil,
        _ body: () async throws -> CallTool.Result
    ) async throws -> CallTool.Result {
        do {
            return try await body()
        } catch let error as MCPError {
            throw error
        } catch let error as CancellationError {
            throw error
        } catch where Task.isCancelled {
            throw CancellationError()
        } catch {
            if let logger {
                var metadata: Logger.Metadata = ["error": "\(LogRedaction.error(error))"]
                if let toolName {
                    metadata["tool"] = "\(LogRedaction.peerText(toolName))"
                }
                logger.warning("Tool handler failed", metadata: metadata)
            }
            let message = (error as? LocalizedError)?.errorDescription ?? "The tool failed."
            let errorResult = CallTool.Result(content: [.text(message)], isError: true)
            if let context {
                return try await Self.deliverToolErrorResult(errorResult, context: context)
            }
            return errorResult
        }
    }

    static func runToolWork(
        toolName: String,
        context: HandlerContext,
        logger: Logger?,
        body: @escaping @Sendable (HandlerContext) async throws -> CallTool.Result
    ) async throws -> CallTool.Result {
        if context.taskRuntime?.accepted == true {
            return try await context.runAsTask { taskContext in
                try await Self.executeToolHandler(toolName: toolName, logger: logger) {
                    try await body(taskContext.handlerContext)
                }
            }
        }
        return try await Self.executeToolHandler(toolName: toolName, context: context, logger: logger) {
            try await body(context)
        }
    }

    private static func decodeToolArguments<Arguments: Decodable>(
        _ arguments: [String: Value]?,
        as type: Arguments.Type,
        toolName: String
    ) throws -> DecodedToolArguments<Arguments> {
        let safeName = MCPRequestHeaders.sanitized(toolName)
        let payload = Value.object(arguments ?? [:])
        let data: Data
        do {
            data = try MCPJSON.makeEncoder().encode(payload)
        } catch {
            return .failure(.error("Invalid arguments for tool '\(safeName)': arguments could not be encoded as JSON."))
        }
        do {
            return .success(try MCPJSON.makeDecoder().decode(type, from: data))
        } catch let error as MCPError {
            throw error
        } catch let error as CancellationError {
            throw error
        } catch let error as DecodingError {
            return .failure(.error("Invalid arguments for tool '\(safeName)': \(describeDecodingError(error))"))
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "Invalid arguments."
            return .failure(.error("Invalid arguments for tool '\(safeName)': \(message)"))
        }
    }

    private static func describeDecodingError(_ error: DecodingError) -> String {
        switch error {
        case .keyNotFound(let key, let context):
            let path = LogRedaction.peerText(LogRedaction.formatCodingPath(context.codingPath + [key]))
            return "Missing required argument '\(path)'."
        case .typeMismatch(_, let context):
            let path = LogRedaction.peerText(LogRedaction.formatCodingPath(context.codingPath))
            return path.isEmpty
                ? "Invalid argument types."
                : "Invalid type for argument '\(path)'."
        case .valueNotFound(_, let context):
            let path = LogRedaction.peerText(LogRedaction.formatCodingPath(context.codingPath))
            return path.isEmpty
                ? "Missing required argument value."
                : "Missing value for argument '\(path)'."
        case .dataCorrupted(let context):
            let path = LogRedaction.peerText(LogRedaction.formatCodingPath(context.codingPath))
            return path.isEmpty
                ? "Invalid arguments."
                : "Invalid value for argument '\(path)'."
        @unknown default:
            return "Invalid arguments."
        }
    }

    private static func encodeStructuredToolOutput<Output: Encodable>(
        _ output: Output
    ) throws -> CallTool.Result {
        let encoder = MCPJSON.makeSortedEncoder()
        let data = try encoder.encode(output)
        let value = try MCPJSON.parseValue(data) ?? MCPJSON.makeDecoder().decode(Value.self, from: data)
        switch value {
        case .object:
            let jsonText = String(decoding: try encoder.encode(value), as: UTF8.self)
            return CallTool.Result(content: [.text(jsonText)], structuredContent: value)
        case .string(let text):
            return CallTool.Result(content: [.text(text)])
        default:
            let jsonText = String(decoding: data, as: UTF8.self)
            return CallTool.Result(content: [.text(jsonText)])
        }
    }
}
