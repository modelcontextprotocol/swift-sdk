import Foundation

#if canImport(FoundationModels)
    import FoundationModels

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    extension Server {
        /// Registers a `FoundationModels.Tool` directly on the server.
        ///
        /// The tool's name, description, `inputSchema`, and (when `Output` is a
        /// `Generable` object) `outputSchema` are generated via
        /// ``MCP/Tool/init(_:title:annotations:icons:execution:meta:)``.
        ///
        /// Incoming arguments are validated for representable JSON numbers and
        /// decoded into `T.Arguments` before task creation; invalid arguments
        /// return a sanitized tool error result (`isError: true`) per SEP-1303
        /// so the model can correct its call (inline at 2026-07-28 without
        /// allocating a task; wrapped in a task for 2025-11-25 task-augmented
        /// calls). Any ``MCPError`` or `CancellationError` thrown by a custom
        /// `T.Arguments.init(_:)` propagates unchanged. Non-``MCPError``,
        /// non-`CancellationError` errors thrown by `tool.call(arguments:)`
        /// become tool error results (`isError: true`) using
        /// `LocalizedError.errorDescription` when available or
        /// `"The tool failed."` otherwise in both inline and task-backed
        /// execution; ``MCPError`` and `CancellationError` are rethrown
        /// unchanged, and any error thrown while `Task.isCancelled` throws
        /// `CancellationError`. When `execution` enables tasks and the server
        /// runs with ``serveTasks(with:)``, eligible calls execute
        /// asynchronously through ``HandlerContext/runAsTask(timeToLive:pollInterval:_:)``.
        ///
        /// When the server was created without explicit `capabilities`
        /// (`capabilities: nil`), registering a tool automatically enables
        /// ``Server/Capabilities/tools`` with `listChanged: true`. When the
        /// server is running and declares `tools.listChanged == true`, adding
        /// or replacing a tool emits ``ToolListChangedNotification``.
        ///
        /// - Parameters:
        ///   - tool: The Foundation Models tool to expose over MCP.
        ///   - title: Optional human-readable display title.
        ///   - annotations: Optional behavioral hint annotations.
        ///   - icons: Optional sized icons for the tool.
        ///   - execution: Optional task execution properties.
        ///   - meta: Optional metadata fields (`_meta`).
        /// - Returns: A ``ToolRegistration`` handle that removes this tool when
        ///   ``ToolRegistration/remove()`` is called.
        /// - Throws: ``FoundationModels/GenerationSchema/JSONSchemaError`` when
        ///   the tool's parameters schema is not an object, or `EncodingError`
        ///   when a schema contains a non-finite bound.
        /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/tools
        /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/server/tools
        @discardableResult
        public func addTool<T: FoundationModels.Tool>(
            _ tool: T,
            title: String? = nil,
            annotations: MCP.Tool.Annotations = [],
            icons: [Icon]? = nil,
            execution: MCP.Tool.Execution? = nil,
            meta: Metadata? = nil
        ) throws -> ToolRegistration where T.Output: ConvertibleToGeneratedContent {
            let definition = try MCP.Tool(
                tool,
                title: title,
                annotations: annotations,
                icons: icons,
                execution: execution,
                meta: meta
            )
            let toolName = definition.name
            return registerTool(definition) { params, context, logger in
                let arguments: T.Arguments
                switch try Self.decodeFoundationModelsArguments(params, as: T.Arguments.self, toolName: toolName) {
                case .success(let decoded):
                    arguments = decoded
                case .failure(let errorResult):
                    return try await Self.deliverToolErrorResult(errorResult, context: context)
                }
                if context.taskRuntime?.accepted == true {
                    // `T.Arguments` is not required to be `Sendable`; after
                    // pre-validating above, decode again from `Sendable` `params`
                    // inside the task closure to preserve strict concurrency.
                    return try await context.runAsTask { _ in
                        switch try Self.decodeFoundationModelsArguments(
                            params, as: T.Arguments.self, toolName: toolName
                        ) {
                        case .success(let taskArguments):
                            return try await Self.executeToolHandler(toolName: toolName, logger: logger) {
                                try CallTool.Result(try await tool.call(arguments: taskArguments))
                            }
                        case .failure(let errorResult):
                            return errorResult
                        }
                    }
                }
                return try await Self.executeToolHandler(toolName: toolName, context: context, logger: logger) {
                    try CallTool.Result(try await tool.call(arguments: arguments))
                }
            }
        }

        /// Registers a tool whose input schema and arguments are derived from a
        /// Foundation Models `Generable` type.
        ///
        /// Incoming arguments are validated for representable JSON numbers and
        /// decoded into `Arguments`; invalid arguments return a sanitized tool
        /// error result (`isError: true`) per SEP-1303 so the model can correct
        /// its call (wrapped in a task only for 2025-11-25 task-augmented calls;
        /// at 2026-07-28 the error is returned inline without creating a task).
        /// Any ``MCPError`` or `CancellationError` thrown by a custom
        /// `Arguments.init(_:)` propagates unchanged. Non-``MCPError``,
        /// non-`CancellationError` errors thrown by `handler` become tool error
        /// results (`isError: true`) using `LocalizedError.errorDescription`
        /// when available or `"The tool failed."` otherwise (wrapped in a task
        /// for 2025-11-25 task-augmented calls); ``MCPError`` and
        /// `CancellationError` are rethrown unchanged, and any error thrown
        /// while `Task.isCancelled` throws `CancellationError`.
        ///
        /// When the server was created without explicit `capabilities`
        /// (`capabilities: nil`), registering a tool automatically enables
        /// ``Server/Capabilities/tools`` with `listChanged: true`. When the
        /// server is running and declares `tools.listChanged == true`, adding
        /// or replacing a tool emits ``ToolListChangedNotification``.
        ///
        /// - Parameters:
        ///   - name: The unique tool name.
        ///   - description: An optional description of what the tool does.
        ///   - arguments: The `Generable` type defining the tool's `inputSchema`
        ///     and decoded argument type.
        ///   - title: Optional human-readable display title.
        ///   - annotations: Optional behavioral hint annotations.
        ///   - icons: Optional sized icons for the tool.
        ///   - execution: Optional task execution properties.
        ///   - meta: Optional metadata fields (`_meta`).
        ///   - handler: An asynchronous closure receiving the decoded arguments
        ///     and ``HandlerContext``, returning a ``CallTool/Result``.
        /// - Returns: A ``ToolRegistration`` handle that removes this tool when
        ///   ``ToolRegistration/remove()`` is called.
        /// - Throws: ``FoundationModels/GenerationSchema/JSONSchemaError`` when
        ///   the schema of `arguments` is not an object, or `EncodingError`
        ///   when the schema contains a non-finite bound.
        /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/tools
        /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/server/tools
        @discardableResult
        public func addTool<Arguments: Generable & Sendable>(
            name: String,
            description: String?,
            arguments: Arguments.Type,
            title: String? = nil,
            annotations: MCP.Tool.Annotations = [],
            icons: [Icon]? = nil,
            execution: MCP.Tool.Execution? = nil,
            meta: Metadata? = nil,
            handler: @escaping @Sendable (Arguments, HandlerContext) async throws -> CallTool.Result
        ) throws -> ToolRegistration {
            let definition = try MCP.Tool(
                name: name,
                description: description,
                arguments: arguments,
                title: title,
                annotations: annotations,
                icons: icons,
                execution: execution,
                meta: meta
            )
            return registerTool(definition) { params, context, logger in
                let decoded: Arguments
                switch try Self.decodeFoundationModelsArguments(params, as: Arguments.self, toolName: name) {
                case .success(let value):
                    decoded = value
                case .failure(let errorResult):
                    return try await Self.deliverToolErrorResult(errorResult, context: context)
                }
                return try await Self.executeToolHandler(toolName: name, context: context, logger: logger) {
                    try await handler(decoded, context)
                }
            }
        }

        /// Registers a tool whose input schema, arguments, output schema, and
        /// structured output are derived from Foundation Models `Generable` types.
        ///
        /// Incoming arguments are validated for representable JSON numbers and
        /// decoded into `Arguments` before task creation; invalid arguments
        /// return a sanitized tool error result (`isError: true`) per SEP-1303
        /// so the model can correct its call (inline at 2026-07-28 without
        /// allocating a task; wrapped in a task for 2025-11-25 task-augmented
        /// calls). Any ``MCPError`` or `CancellationError` thrown by a custom
        /// `Arguments.init(_:)` propagates unchanged. Non-``MCPError``,
        /// non-`CancellationError` errors thrown by `handler` become tool error
        /// results (`isError: true`) using `LocalizedError.errorDescription`
        /// when available or `"The tool failed."` otherwise in both inline and
        /// task-backed execution; ``MCPError`` and `CancellationError` are
        /// rethrown unchanged, and any error thrown while `Task.isCancelled`
        /// throws `CancellationError`. The returned `Output` is encoded with
        /// ``CallTool/Result/init(_:isError:meta:)``, setting
        /// ``CallTool/Result/structuredContent`` (for object outputs) and a
        /// JSON text fallback.
        ///
        /// When `execution` permits tasks and the server runs with
        /// ``serveTasks(with:)``, eligible calls execute asynchronously through
        /// ``Server/HandlerContext/runAsTask(timeToLive:pollInterval:_:)``. In
        /// a task-backed call, the ``Server/HandlerContext`` passed to
        /// `handler` belongs to the completed task-creation request: its
        /// metadata properties (`clientInfo`, `clientCapabilities`,
        /// `httpRequest`, and `protocolVersion`) remain readable, while active
        /// request operations (`reportProgress`, `notify`, `log`,
        /// `requestInput`, `requestElicitation`, and `requestSampling`) throw
        /// ``MCPError/requestFinished``. If the handler needs task progress,
        /// status messages, or mid-task elicitation or input requests, use the
        /// ``CallTool/Result``-returning overload with
        /// ``Server/HandlerContext/runAsTask(timeToLive:pollInterval:_:)``
        /// (which provides a ``TaskContext``).
        ///
        /// When the server was created without explicit `capabilities`
        /// (`capabilities: nil`), registering a tool automatically enables
        /// ``Server/Capabilities/tools`` with `listChanged: true`. When the
        /// server is running and declares `tools.listChanged == true`, adding
        /// or replacing a tool emits ``ToolListChangedNotification``.
        ///
        /// - Parameters:
        ///   - name: The unique tool name.
        ///   - description: An optional description of what the tool does.
        ///   - arguments: The `Generable` type defining the tool's `inputSchema`
        ///     and decoded argument type.
        ///   - output: The `Generable` type defining the tool's `outputSchema`
        ///     and structured return type.
        ///   - title: Optional human-readable display title.
        ///   - annotations: Optional behavioral hint annotations.
        ///   - icons: Optional sized icons for the tool.
        ///   - execution: Optional task execution properties.
        ///   - meta: Optional metadata fields (`_meta`).
        ///   - handler: An asynchronous closure receiving the decoded arguments
        ///     and ``HandlerContext``, returning the `Output` value.
        /// - Returns: A ``ToolRegistration`` handle that removes this tool when
        ///   ``ToolRegistration/remove()`` is called.
        /// - Throws: ``FoundationModels/GenerationSchema/JSONSchemaError`` when
        ///   the schema of `arguments` or `output` is not an object, or
        ///   `EncodingError` when a schema contains a non-finite bound.
        /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/tools#structured-content
        /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/server/tools
        @discardableResult
        public func addTool<Arguments: Generable & Sendable, Output: Generable & Sendable>(
            name: String,
            description: String?,
            arguments: Arguments.Type,
            output: Output.Type,
            title: String? = nil,
            annotations: MCP.Tool.Annotations = [],
            icons: [Icon]? = nil,
            execution: MCP.Tool.Execution? = nil,
            meta: Metadata? = nil,
            handler: @escaping @Sendable (Arguments, HandlerContext) async throws -> Output
        ) throws -> ToolRegistration {
            let definition = try MCP.Tool(
                name: name,
                description: description,
                arguments: arguments,
                output: output,
                title: title,
                annotations: annotations,
                icons: icons,
                execution: execution,
                meta: meta
            )
            return registerTool(definition) { params, context, logger in
                let decoded: Arguments
                switch try Self.decodeFoundationModelsArguments(params, as: Arguments.self, toolName: name) {
                case .success(let value):
                    decoded = value
                case .failure(let errorResult):
                    return try await Self.deliverToolErrorResult(errorResult, context: context)
                }
                return try await Self.runToolWork(toolName: name, context: context, logger: logger) { callContext in
                    let result = try await handler(decoded, callContext)
                    return try CallTool.Result(result)
                }
            }
        }

        static func decodeFoundationModelsArguments<Arguments: ConvertibleFromGeneratedContent>(
            _ params: CallTool.Parameters,
            as type: Arguments.Type,
            toolName: String
        ) throws -> DecodedToolArguments<Arguments> {
            let root = Value.object(params.arguments ?? [:])
            if let failure = CallTool.Parameters.firstUnrepresentableNumber(in: root) {
                let safeName = MCPRequestHeaders.sanitized(toolName)
                switch failure {
                case .integerExceedsDoublePrecision:
                    return .failure(
                        .error("Invalid arguments for tool '\(safeName)': integer exceeds exact Double precision.")
                    )
                case .nonFiniteNumber:
                    return .failure(
                        .error("Invalid arguments for tool '\(safeName)': non-finite number is not valid JSON.")
                    )
                }
            }
            do {
                return .success(try type.init(GeneratedContent(root)))
            } catch let error as MCPError {
                throw error
            } catch let error as CancellationError {
                throw error
            } catch {
                let safeName = MCPRequestHeaders.sanitized(toolName)
                return .failure(.error("Invalid arguments for tool '\(safeName)'."))
            }
        }
    }
#endif
