import Foundation

/// Internal registry storing argument completion handlers added through
/// ``Server``'s high-level completion API.
struct CompletionRegistry: Sendable {
    /// Exact-scalar, JSON-number-normalized key representation for unknown
    /// ``CompletionReference`` payloads.
    enum ExactValue: Hashable, Sendable {
        case null
        case bool(Bool)
        case int(Int)
        case double(Double)
        case string(ExactString)
        case array([ExactValue])
        case object([ExactString: ExactValue])

        init(_ value: Value) {
            switch value {
            case .null:
                self = .null
            case .bool(let flag):
                self = .bool(flag)
            case .int(let number):
                self = .int(number)
            case .double(let number):
                if let exact = Int(exactly: number) {
                    self = .int(exact)
                } else {
                    self = .double(number)
                }
            case .string(let text):
                self = .string(ExactString(text))
            case .array(let elements):
                self = .array(elements.map(ExactValue.init))
            case .object(let fields):
                var normalized: [ExactString: ExactValue] = Dictionary(minimumCapacity: fields.count)
                for (key, fieldValue) in fields {
                    normalized[ExactString(key)] = ExactValue(fieldValue)
                }
                self = .object(normalized)
            }
        }
    }

    enum ReferenceKey: Hashable, Sendable {
        case prompt(ExactString)
        case resource(ExactString)
        case unknown(ExactString, [ExactString: ExactValue])

        init(_ reference: CompletionReference) {
            switch reference {
            case .prompt(let ref):
                self = .prompt(ExactString(ref.name))
            case .resource(let ref):
                self = .resource(ExactString(ref.uri))
            case .unknown(let type, let value):
                var object: [ExactString: ExactValue] = [:]
                if case .object(let fields) = value {
                    object.reserveCapacity(fields.count + 1)
                    for (key, fieldValue) in fields {
                        object[ExactString(key)] = ExactValue(fieldValue)
                    }
                }
                object[ExactString("type")] = .string(ExactString(type))
                self = .unknown(ExactString(type), object)
            }
        }
    }

    struct Key: Hashable, Sendable {
        let reference: ReferenceKey
        let argument: ExactString?

        init(reference: ReferenceKey, argument: ExactString?) {
            self.reference = reference
            self.argument = argument
        }

        init(reference: CompletionReference, argument: String?) {
            self.reference = ReferenceKey(reference)
            self.argument = argument.map(ExactString.init)
        }
    }

    struct Entry: Sendable {
        let id: UInt64
        let handler: @Sendable (Complete.Parameters, Server.HandlerContext) async throws -> Complete.Result
    }

    private var nextID: UInt64 = 0
    private var entries: [Key: Entry] = [:]

    var isEmpty: Bool { entries.isEmpty }

    mutating func register(
        for reference: CompletionReference,
        argument: String?,
        handler: @escaping @Sendable (Complete.Parameters, Server.HandlerContext) async throws -> Complete.Result
    ) -> UInt64 {
        nextID &+= 1
        let id = nextID
        let key = Key(reference: reference, argument: argument)
        entries[key] = Entry(id: id, handler: handler)
        return id
    }

    mutating func remove(
        for reference: CompletionReference,
        argument: String?,
        matchingID: UInt64? = nil
    ) -> Bool {
        let key = Key(reference: reference, argument: argument)
        guard let existing = entries[key] else { return false }
        if let matchingID, existing.id != matchingID { return false }
        entries.removeValue(forKey: key)
        return true
    }

    func entry(for reference: CompletionReference, argumentName: String) -> Entry? {
        let referenceKey = ReferenceKey(reference)
        if let exact = entries[Key(reference: referenceKey, argument: ExactString(argumentName))] {
            return exact
        }
        return entries[Key(reference: referenceKey, argument: nil)]
    }
}

extension Server {
    /// A handle for an argument completion handler registered on a ``Server``.
    ///
    /// Call ``remove()`` to unregister the completion handler. The handle holds
    /// only a weak reference to its server and never creates a retain cycle.
    public struct CompletionRegistration: Sendable {
        /// The prompt or resource reference targeted by this registration.
        public let reference: CompletionReference
        /// The specific argument name handled, or `nil` when registered as a
        /// catch-all for any argument of ``reference``.
        public let argument: String?

        private weak var server: Server?
        private let id: UInt64

        init(reference: CompletionReference, argument: String?, id: UInt64, server: Server) {
            self.reference = reference
            self.argument = argument
            self.id = id
            self.server = server
        }

        /// Removes the registered completion handler from the server.
        ///
        /// Removing a completion handler that was already removed, replaced by
        /// a newer registration for the same reference and argument, or whose
        /// server was deallocated has no effect.
        public func remove() async {
            await server?.removeCompletion(for: reference, argument: argument, matchingID: id)
        }
    }

    /// Registers a completion handler for a prompt or resource template reference.
    ///
    /// Pass `argument` to match a single argument name, or leave it `nil` to
    /// register a catch-all handler for any argument of `reference`. When a
    /// `completion/complete` request arrives, an exact `(reference, argument)`
    /// match takes precedence over a reference-wide (`argument: nil`) handler.
    /// Prompt references match by ``Prompt/Reference/name`` only;
    /// ``Prompt/Reference/title`` is ignored.
    ///
    /// Results with more than 100 values are automatically clamped to the
    /// specification's 100-item limit with `hasMore = true` and `total`
    /// preserved (floored at the pre-clamp value count when `nil` or smaller).
    ///
    /// When the server was created without explicit `capabilities`
    /// (`capabilities: nil`), registering a completion automatically enables
    /// ``Server/Capabilities/completions``. Installs a default
    /// `completion/complete` handler unless you installed your own with
    /// ``setHandler(for:_:)``.
    ///
    /// - Parameters:
    ///   - reference: The prompt or resource template reference to complete.
    ///   - argument: Optional argument name to narrow dispatch, or `nil` to
    ///     handle any argument of `reference`. Defaults to `nil`.
    ///   - handler: An asynchronous closure receiving ``Complete/Parameters``
    ///     and ``HandlerContext``, returning a ``Complete/Result``.
    /// - Returns: A ``CompletionRegistration`` handle that removes this handler
    ///   when ``CompletionRegistration/remove()`` is called.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/utilities/completion
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/completion
    @discardableResult
    public func addCompletion(
        for reference: CompletionReference,
        argument: String? = nil,
        handler: @escaping @Sendable (Complete.Parameters, HandlerContext) async throws -> Complete.Result
    ) -> CompletionRegistration {
        if hasApplicationHandler(for: Complete.self) {
            let target = Self.sanitizedReferenceDescription(reference)
            logRegistryWarning(
                "addCompletion(for: \(target)) was called while a low-level completion/complete handler is installed via setHandler(for:_:); the low-level handler overrides the completion registry. Delegate to completeRegisteredArgument(_:context:) inside your handler."
            )
        }

        let id = completionRegistry.register(for: reference, argument: argument, handler: handler)
        if derivesCapabilities {
            capabilities.completions = capabilities.completions ?? .init()
        }

        registerDefault(Complete.self) { [weak self] params, context in
            guard let self else { throw MCPError.internalError("Server is gone") }
            return try await self.completeRegisteredArgument(params, context: context)
        }

        return CompletionRegistration(reference: reference, argument: argument, id: id, server: self)
    }

    /// Removes the completion handler registered for `reference` and `argument`,
    /// if present.
    ///
    /// Prompt references match by ``Prompt/Reference/name`` only;
    /// ``Prompt/Reference/title`` is ignored. Removing a registration that does
    /// not exist has no effect.
    ///
    /// - Parameters:
    ///   - reference: The prompt or resource template reference.
    ///   - argument: The argument name used at registration, or `nil` for the
    ///     reference-wide catch-all handler. Defaults to `nil`.
    public func removeCompletion(
        for reference: CompletionReference,
        argument: String? = nil
    ) {
        removeCompletion(for: reference, argument: argument, matchingID: nil)
    }

    /// Dispatches a `completion/complete` request to handlers registered via
    /// ``addCompletion(for:argument:handler:)``.
    ///
    /// Checks for an exact `(reference, argument.name)` match first, then falls
    /// back to a reference-wide (`argument: nil`) handler, returning an empty
    /// ``Complete/Result`` (`values: []`) when neither is registered. Results
    /// with more than 100 values are clamped to 100 items with `hasMore = true`,
    /// preserving `meta` and `total` (floored at the pre-clamp value count when
    /// `nil` or smaller).
    ///
    /// Use this method inside a custom ``Complete`` handler installed with
    /// ``setHandler(for:_:)`` to delegate to high-level registered completions.
    ///
    /// - Parameters:
    ///   - params: The incoming `completion/complete` request parameters.
    ///   - context: The ``HandlerContext`` for the request.
    /// - Returns: The ``Complete/Result`` produced by the matching handler, or
    ///   an empty result when unmatched.
    /// - Throws: Any error thrown by the matching completion handler.
    public func completeRegisteredArgument(
        _ params: Complete.Parameters,
        context: HandlerContext
    ) async throws -> Complete.Result {
        guard let entry = completionRegistry.entry(for: params.reference, argumentName: params.argument.name) else {
            return Complete.Result(values: [])
        }
        let result = try await entry.handler(params, context)
        return Self.clampedCompletionResult(result)
    }

    // MARK: - Internal helpers

    private static let maximumCompletionValues = 100

    private func removeCompletion(
        for reference: CompletionReference,
        argument: String?,
        matchingID: UInt64?
    ) {
        _ = completionRegistry.remove(for: reference, argument: argument, matchingID: matchingID)
    }

    private static func clampedCompletionResult(_ result: Complete.Result) -> Complete.Result {
        let originalCount = result.completion.values.count
        guard originalCount > maximumCompletionValues else { return result }
        let clampedValues = Array(result.completion.values.prefix(maximumCompletionValues))
        let total = max(result.completion.total ?? originalCount, originalCount)
        return Complete.Result(
            completion: Complete.Result.Completion(
                values: clampedValues,
                total: total,
                hasMore: true
            ),
            meta: result.meta
        )
    }

    private static func sanitizedReferenceDescription(_ reference: CompletionReference) -> String {
        switch reference {
        case .prompt(let ref):
            return "prompt(\"\(MCPRequestHeaders.sanitized(ref.name))\")"
        case .resource(let ref):
            return "resource(\"\(MCPRequestHeaders.sanitized(ref.uri))\")"
        case .unknown(let type, _):
            return "unknown(\"\(MCPRequestHeaders.sanitized(type))\")"
        }
    }
}
