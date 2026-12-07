import Foundation

/// Internal registry storing prompts added through ``Server``'s high-level prompt API.
struct PromptRegistry: Sendable {
    struct Entry: Sendable {
        let id: UInt64
        let prompt: Prompt
        let handler: @Sendable ([String: String], Server.HandlerContext) async throws -> GetPrompt.Result
    }

    private var nextID: UInt64 = 0
    private var order: [ExactString] = []
    private var entries: [ExactString: Entry] = [:]

    var isEmpty: Bool { entries.isEmpty }

    var prompts: [Prompt] {
        order.compactMap { entries[$0]?.prompt }
    }

    mutating func register(
        _ prompt: Prompt,
        handler: @escaping @Sendable ([String: String], Server.HandlerContext) async throws -> GetPrompt.Result
    ) -> UInt64 {
        nextID &+= 1
        let id = nextID
        let key = ExactString(prompt.name)
        if entries[key] == nil {
            order.append(key)
        }
        entries[key] = Entry(id: id, prompt: prompt, handler: handler)
        return id
    }

    mutating func remove(named name: String, matchingID: UInt64? = nil) -> Bool {
        let key = ExactString(name)
        guard let existing = entries[key] else { return false }
        if let matchingID, existing.id != matchingID { return false }
        entries.removeValue(forKey: key)
        order.removeAll { $0 == key }
        return true
    }

    func entry(named name: String) -> Entry? {
        entries[ExactString(name)]
    }
}

extension Server {
    /// A handle for a prompt registered on a ``Server``.
    ///
    /// Call ``remove()`` to unregister the prompt. The handle holds only a weak
    /// reference to its server and never creates a retain cycle.
    public struct PromptRegistration: Sendable {
        /// The name of the registered prompt.
        public let name: String

        private weak var server: Server?
        private let id: UInt64

        init(name: String, id: UInt64, server: Server) {
            self.name = name
            self.id = id
            self.server = server
        }

        /// Removes the registered prompt from the server.
        ///
        /// Removing a prompt that was already removed, replaced by a newer
        /// registration with the same name, or whose server was deallocated
        /// has no effect.
        public func remove() async {
            await server?.removePrompt(named: name, matchingID: id)
        }
    }

    /// Registers a prompt with a handler that expands it from string arguments.
    ///
    /// Required arguments declared on `prompt` (`isRequired == true`) are
    /// validated automatically before `handler` runs; missing required
    /// arguments fail with ``MCPError/invalidParams(_:)`` (`-32602`).
    ///
    /// When the server was created without explicit `capabilities`
    /// (`capabilities: nil`), registering a prompt automatically enables
    /// ``Server/Capabilities/prompts`` with `listChanged: true`. Installs
    /// default `prompts/list` and `prompts/get` handlers unless you installed
    /// your own with ``setHandler(for:_:)``. Replacing an existing prompt with
    /// the same name updates it in place while preserving listing order.
    ///
    /// When the server is running and declares `prompts.listChanged == true`,
    /// adding or replacing a prompt emits ``PromptListChangedNotification`` to
    /// connected clients and open `subscriptions/listen` streams.
    ///
    /// - Parameters:
    ///   - prompt: The prompt definition exposed in `prompts/list`.
    ///   - handler: An asynchronous closure receiving the request's string
    ///     arguments (empty dictionary when omitted) and ``HandlerContext``,
    ///     returning a ``GetPrompt/Result``.
    /// - Returns: A ``PromptRegistration`` handle that removes this prompt when
    ///   ``PromptRegistration/remove()`` is called.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/prompts
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/server/prompts
    @discardableResult
    public func addPrompt(
        _ prompt: Prompt,
        handler: @escaping @Sendable ([String: String], HandlerContext) async throws -> GetPrompt.Result
    ) -> PromptRegistration {
        if hasApplicationHandler(for: ListPrompts.self) || hasApplicationHandler(for: GetPrompt.self) {
            logRegistryWarning(
                "addPrompt(\"\(MCPRequestHeaders.sanitized(prompt.name))\") was called while a low-level prompts/list or prompts/get handler is installed via setHandler(for:_:); the low-level handler overrides the prompt registry. Read registeredPrompts or delegate to getRegisteredPrompt(_:context:) inside your handler."
            )
        }

        let id = promptRegistry.register(prompt, handler: handler)
        if derivesCapabilities {
            capabilities.prompts = .init(listChanged: true)
        }

        registerDefault(ListPrompts.self) { [weak self] params, _ in
            guard let self else { throw MCPError.internalError("Server is gone") }
            if params.cursor != nil {
                throw MCPError.invalidParams("Invalid cursor")
            }
            return ListPrompts.Result(prompts: await self.registeredPrompts)
        }
        registerDefault(GetPrompt.self) { [weak self] params, context in
            guard let self else { throw MCPError.internalError("Server is gone") }
            return try await self.getRegisteredPrompt(params, context: context)
        }

        emitListChanged(PromptListChangedNotification.message())
        return PromptRegistration(name: prompt.name, id: id, server: self)
    }

    /// Removes the registered prompt with the given name, if present.
    ///
    /// When the server is running, declares `prompts.listChanged == true`, and
    /// a prompt was removed, this emits ``PromptListChangedNotification`` to
    /// connected clients and open `subscriptions/listen` streams. Removing a
    /// name that is not registered has no effect and emits no notification.
    ///
    /// - Parameter name: The exact name of the prompt to remove.
    public func removePrompt(named name: String) {
        removePrompt(named: name, matchingID: nil)
    }

    /// The prompts currently registered via ``addPrompt(_:handler:)``, in
    /// deterministic registration order.
    ///
    /// Use this property inside a custom ``ListPrompts`` handler installed with
    /// ``setHandler(for:_:)`` when you want to customize listing while still
    /// serving prompts registered via ``addPrompt(_:handler:)``.
    ///
    /// - Complexity: O(*n*) where *n* is the number of registered prompts.
    public var registeredPrompts: [Prompt] {
        promptRegistry.prompts
    }

    /// Expands a prompt registered via ``addPrompt(_:handler:)``.
    ///
    /// Validates required arguments declared on the prompt before invoking its
    /// handler. Use this method inside a custom ``GetPrompt`` handler installed
    /// with ``setHandler(for:_:)`` to delegate to high-level registered prompts.
    ///
    /// - Parameters:
    ///   - params: The incoming `prompts/get` request parameters.
    ///   - context: The ``HandlerContext`` for the request.
    /// - Returns: The ``GetPrompt/Result`` produced by the prompt's handler.
    /// - Throws: ``MCPError/invalidParams(_:)`` when no prompt with
    ///   `params.name` is registered or a required argument is missing, or any
    ///   error thrown by the prompt's handler.
    public func getRegisteredPrompt(
        _ params: GetPrompt.Parameters,
        context: HandlerContext
    ) async throws -> GetPrompt.Result {
        guard let entry = promptRegistry.entry(named: params.name) else {
            throw MCPError.invalidParams("Unknown prompt: \(MCPRequestHeaders.sanitized(params.name))")
        }
        let arguments = params.arguments ?? [:]
        if let declaredArguments = entry.prompt.arguments {
            for argument in declaredArguments where argument.isRequired {
                if arguments[argument.name] == nil {
                    throw MCPError.invalidParams("Missing required argument: \(argument.name)")
                }
            }
        }
        var promptContext = context
        if promptContext.inputResponses == nil {
            promptContext.inputResponses = params.inputResponses
        }
        if promptContext.requestState == nil {
            promptContext.requestState = params.requestState
        }
        return try await entry.handler(arguments, promptContext)
    }

    // MARK: - Internal helpers

    private func removePrompt(named name: String, matchingID: UInt64?) {
        guard promptRegistry.remove(named: name, matchingID: matchingID) else { return }
        emitListChanged(PromptListChangedNotification.message())
    }
}
