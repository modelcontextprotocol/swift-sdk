import Foundation

/// Internal registry storing static resources and URI templates added through
/// ``Server``'s high-level resource API.
struct ResourceRegistry: Sendable {
    struct StaticEntry: Sendable {
        let id: UInt64
        let resource: Resource
        let handler: @Sendable (Server.HandlerContext) async throws -> ReadResource.Result
    }

    struct TemplateEntry: Sendable {
        let id: UInt64
        let template: Resource.Template
        let matcher: URITemplate
        let handler:
            @Sendable (_ uri: String, _ variables: [String: String], Server.HandlerContext) async throws ->
                ReadResource.Result
    }

    private var nextID: UInt64 = 0
    private var resourceOrder: [ExactString] = []
    private var staticEntries: [ExactString: StaticEntry] = [:]
    /// Keys of `staticEntries` by their RFC 6570 §3.1 literal expansion, for
    /// URIs that expansion changes. The first registered key wins.
    private var staticKeysByExpandedURI: [ExactString: ExactString] = [:]
    private var templateOrder: [ExactString] = []
    private var templateEntries: [ExactString: TemplateEntry] = [:]
    /// Template keys sorted by descending `literalPrefixLength`, breaking ties
    /// by registration order in `templateOrder`.
    private var templateMatchOrder: [ExactString] = []

    var hasResources: Bool { !staticEntries.isEmpty }
    var hasTemplates: Bool { !templateEntries.isEmpty }

    var resources: [Resource] {
        resourceOrder.compactMap { staticEntries[$0]?.resource }
    }

    var templates: [Resource.Template] {
        templateOrder.compactMap { templateEntries[$0]?.template }
    }

    mutating func registerResource(
        _ resource: Resource,
        handler: @escaping @Sendable (Server.HandlerContext) async throws -> ReadResource.Result
    ) -> UInt64 {
        nextID &+= 1
        let id = nextID
        let key = ExactString(resource.uri)
        if staticEntries[key] == nil {
            resourceOrder.append(key)
            let expanded = Self.expandedKey(key)
            if expanded != key, staticKeysByExpandedURI[expanded] == nil {
                staticKeysByExpandedURI[expanded] = key
            }
        }
        staticEntries[key] = StaticEntry(id: id, resource: resource, handler: handler)
        return id
    }

    mutating func removeResource(forURI uri: String, matchingID: UInt64? = nil) -> Bool {
        let key = ExactString(uri)
        guard let existing = staticEntries[key] else { return false }
        if let matchingID, existing.id != matchingID { return false }
        staticEntries.removeValue(forKey: key)
        resourceOrder.removeAll { $0 == key }
        let expanded = Self.expandedKey(key)
        if staticKeysByExpandedURI[expanded] == key {
            staticKeysByExpandedURI[expanded] = resourceOrder.first {
                $0 != expanded && Self.expandedKey($0) == expanded
            }
        }
        return true
    }

    mutating func registerTemplate(
        _ template: Resource.Template,
        matcher: URITemplate,
        handler: @escaping @Sendable (_ uri: String, _ variables: [String: String], Server.HandlerContext) async throws ->
            ReadResource.Result
    ) -> UInt64 {
        nextID &+= 1
        let id = nextID
        let key = ExactString(template.uriTemplate)
        if templateEntries[key] == nil {
            templateOrder.append(key)
        }
        templateEntries[key] = TemplateEntry(id: id, template: template, matcher: matcher, handler: handler)
        rebuildTemplateMatchOrder()
        return id
    }

    mutating func removeTemplate(forURITemplate uriTemplate: String, matchingID: UInt64? = nil) -> Bool {
        let key = ExactString(uriTemplate)
        guard let existing = templateEntries[key] else { return false }
        if let matchingID, existing.id != matchingID { return false }
        templateEntries.removeValue(forKey: key)
        templateOrder.removeAll { $0 == key }
        rebuildTemplateMatchOrder()
        return true
    }

    /// The static resource registered at `uri`, or else the one whose URI
    /// expands to `uri` as an RFC 6570 §3.1 literal.
    func staticEntry(forURI uri: String) -> StaticEntry? {
        let key = ExactString(uri)
        if let entry = staticEntries[key] { return entry }
        return staticKeysByExpandedURI[key].flatMap { staticEntries[$0] }
    }

    private static func expandedKey(_ key: ExactString) -> ExactString {
        ExactString(String(decoding: URITemplate.expandLiteral(Array(key.value.utf8)), as: UTF8.self))
    }

    func matchingTemplate(forURI uri: String) -> (entry: TemplateEntry, variables: [String: String])? {
        for key in templateMatchOrder {
            guard let entry = templateEntries[key], let variables = entry.matcher.match(uri) else { continue }
            return (entry, variables)
        }
        return nil
    }

    private mutating func rebuildTemplateMatchOrder() {
        // Stable sort by descending literal prefix length preserves registration
        // order for templates with equal literal prefix lengths.
        templateMatchOrder = templateOrder
            .enumerated()
            .sorted { lhs, rhs in
                let lhsPrefix = templateEntries[lhs.element]?.matcher.literalPrefixLength ?? 0
                let rhsPrefix = templateEntries[rhs.element]?.matcher.literalPrefixLength ?? 0
                if lhsPrefix != rhsPrefix {
                    return lhsPrefix > rhsPrefix
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }
}

extension Server {
    /// A handle for a static resource registered with ``Server/addResource(_:handler:)``.
    ///
    /// Call ``remove()`` to unregister the resource. The handle holds only a weak
    /// reference to its server and never creates a retain cycle.
    public struct ResourceRegistration: Sendable {
        /// The URI of the registered resource.
        public let uri: String

        private weak var server: Server?
        private let id: UInt64

        init(uri: String, id: UInt64, server: Server) {
            self.uri = uri
            self.id = id
            self.server = server
        }

        /// Removes the registered resource from the server.
        ///
        /// Removing a resource that was already removed, replaced by a newer
        /// registration for the same URI, or whose server was deallocated has
        /// no effect.
        public func remove() async {
            await server?.removeResource(forURI: uri, matchingID: id)
        }
    }

    /// A handle for a resource template registered with
    /// ``Server/addResourceTemplate(_:handler:)``.
    ///
    /// Call ``remove()`` to unregister the template. The handle holds only a weak
    /// reference to its server and never creates a retain cycle.
    public struct ResourceTemplateRegistration: Sendable {
        /// The URI template string of the registered resource template.
        public let uriTemplate: String

        private weak var server: Server?
        private let id: UInt64

        init(uriTemplate: String, id: UInt64, server: Server) {
            self.uriTemplate = uriTemplate
            self.id = id
            self.server = server
        }

        /// Removes the registered resource template from the server.
        ///
        /// Removing a template that was already removed, replaced by a newer
        /// registration for the same URI template, or whose server was
        /// deallocated has no effect.
        public func remove() async {
            await server?.removeResourceTemplate(forURITemplate: uriTemplate, matchingID: id)
        }
    }

    /// Registers a static resource at its exact URI.
    ///
    /// When the URI has characters that a URI cannot hold, such as non-ASCII
    /// text or spaces, the resource is also served at the percent-encoded form
    /// of the URI. A resource registered at that exact form takes precedence.
    ///
    /// Static resources take precedence over resource templates when serving
    /// `resources/read`. Built-in resources installed via
    /// ``serveAppResources(_:listsInResources:)`` and
    /// ``serveSkills(from:listsInResources:)`` continue to coexist cleanly in
    /// any registration order.
    ///
    /// When the server was created without explicit `capabilities`
    /// (`capabilities: nil`), registering a resource automatically enables
    /// ``Server/Capabilities/resources`` with `listChanged: true` (preserving
    /// any existing `subscribe` setting). Installs default resource handlers
    /// unless you installed your own with ``setHandler(for:_:)``. Replacing an
    /// existing resource with the same URI updates it in place while preserving
    /// listing order.
    ///
    /// When the server is running and declares `resources.listChanged == true`,
    /// adding or replacing a resource emits ``ResourceListChangedNotification``
    /// to connected clients and open `subscriptions/listen` streams.
    ///
    /// - Parameters:
    ///   - resource: The resource definition exposed in `resources/list`.
    ///   - handler: An asynchronous closure receiving ``HandlerContext`` and
    ///     returning the resource's ``ReadResource/Result``.
    /// - Returns: A ``ResourceRegistration`` handle that removes this resource
    ///   when ``ResourceRegistration/remove()`` is called.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/resources
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/server/resources
    @discardableResult
    public func addResource(
        _ resource: Resource,
        handler: @escaping @Sendable (HandlerContext) async throws -> ReadResource.Result
    ) -> ResourceRegistration {
        if hasApplicationHandler(for: ListResources.self) || hasApplicationHandler(for: ReadResource.self) {
            logRegistryWarning(
                "addResource(\"\(MCPRequestHeaders.sanitized(resource.uri))\") was called while a low-level resources/list or resources/read handler is installed via setHandler(for:_:); the low-level handler overrides the resource registry. Read registeredResources or delegate to readRegisteredResource(_:context:) inside your handler."
            )
        }

        let id = resourceRegistry.registerResource(resource, handler: handler)
        installResourceRegistryDefaults()
        emitListChanged(ResourceListChangedNotification.message())
        return ResourceRegistration(uri: resource.uri, id: id, server: self)
    }

    /// Removes the registered static resource for `uri`, if present.
    ///
    /// When the server is running, declares `resources.listChanged == true`,
    /// and a resource was removed, this emits
    /// ``ResourceListChangedNotification`` to connected clients and open
    /// `subscriptions/listen` streams. Removing a URI that is not registered
    /// has no effect and emits no notification.
    ///
    /// - Parameter uri: The exact URI of the resource to remove.
    public func removeResource(forURI uri: String) {
        removeResource(forURI: uri, matchingID: nil)
    }

    /// Registers a resource template matched against incoming `resources/read` URIs.
    ///
    /// Templates support RFC 6570 Level-1 `{variable}` expressions (matching a
    /// single non-`/` segment), reserved `{+variable}` expressions (matching
    /// across `/` segments), and path-segment `{/variable}` expressions (RFC
    /// 6570 §3.2.6, matching `/` followed by a single non-`/` segment). Matched
    /// variable values are percent-decoded before being passed to `handler`.
    ///
    /// Literal text that a URI cannot hold, such as non-ASCII characters or
    /// spaces, matches both as written and percent-encoded with uppercase hex
    /// digits, as RFC 6570 §3.1 expands it. `handler` receives the URI as the
    /// client sent it.
    ///
    /// When reading a resource, exact static resources registered via
    /// ``addResource(_:handler:)`` are checked first, followed by templates
    /// ordered by longest literal prefix (breaking ties by registration order).
    ///
    /// > Important: Percent-decoded variable values—even from single-segment
    /// > `{variable}` or `{/variable}` expressions—may contain `/`, `..`, or
    /// > NUL (`\0`) bytes supplied through percent-escapes such as `%2F`,
    /// > `%2E%2E`, or `%00`. Handlers that map template variables to filesystem
    /// > paths must canonicalize the resolved path and verify containment within
    /// > an allowed root directory before reading files.
    ///
    /// When the server was created without explicit `capabilities`
    /// (`capabilities: nil`), registering a template automatically enables
    /// ``Server/Capabilities/resources`` with `listChanged: true` (preserving
    /// any existing `subscribe` setting). Installs default resource handlers
    /// unless you installed your own with ``setHandler(for:_:)``. When the
    /// server is running and declares `resources.listChanged == true`, adding
    /// or replacing a template emits ``ResourceListChangedNotification``.
    ///
    /// - Parameters:
    ///   - template: The resource template definition exposed in
    ///     `resources/templates/list`.
    ///   - handler: An asynchronous closure receiving the requested concrete
    ///     URI, the matched template variables, and ``HandlerContext``,
    ///     returning a ``ReadResource/Result``.
    /// - Returns: A ``ResourceTemplateRegistration`` handle that removes this
    ///   template when ``ResourceTemplateRegistration/remove()`` is called.
    /// - Throws: ``MCPError/invalidParams(_:)`` when `template.uriTemplate` is
    ///   malformed, exceeds length or token limits, or uses an unsupported
    ///   RFC 6570 operator. Invalid templates are never registered, do not
    ///   modify capabilities, and emit no notification.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/resources#resource-templates
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/server/resources
    @discardableResult
    public func addResourceTemplate(
        _ template: Resource.Template,
        handler:
            @escaping @Sendable (_ uri: String, _ variables: [String: String], HandlerContext) async throws ->
                ReadResource.Result
    ) throws -> ResourceTemplateRegistration {
        let matcher = URITemplate(template.uriTemplate)
        guard matcher.isValid else {
            throw MCPError.invalidParams(
                "Invalid resource URI template \"\(MCPRequestHeaders.sanitized(template.uriTemplate))\". Templates must use valid RFC 6570 {var}, {+var}, or {/var} expressions."
            )
        }

        if hasApplicationHandler(for: ListResourceTemplates.self) || hasApplicationHandler(for: ReadResource.self) {
            logRegistryWarning(
                "addResourceTemplate(\"\(MCPRequestHeaders.sanitized(template.uriTemplate))\") was called while a low-level resources/templates/list or resources/read handler is installed via setHandler(for:_:); the low-level handler overrides the resource registry. Read registeredResourceTemplates or delegate to readRegisteredResource(_:context:) inside your handler."
            )
        }

        let id = resourceRegistry.registerTemplate(template, matcher: matcher, handler: handler)
        installResourceRegistryDefaults()
        emitListChanged(ResourceListChangedNotification.message())
        return ResourceTemplateRegistration(uriTemplate: template.uriTemplate, id: id, server: self)
    }

    /// Removes the registered resource template for `uriTemplate`, if present.
    ///
    /// When the server is running, declares `resources.listChanged == true`,
    /// and a template was removed, this emits
    /// ``ResourceListChangedNotification`` to connected clients and open
    /// `subscriptions/listen` streams. Removing a template that is not
    /// registered has no effect and emits no notification.
    ///
    /// - Parameter uriTemplate: The exact URI template string to remove.
    public func removeResourceTemplate(forURITemplate uriTemplate: String) {
        removeResourceTemplate(forURITemplate: uriTemplate, matchingID: nil)
    }

    /// The static resources currently registered via ``addResource(_:handler:)``,
    /// in deterministic registration order.
    ///
    /// Use this property inside a custom ``ListResources`` handler installed
    /// with ``setHandler(for:_:)`` when you want to customize listing while
    /// still serving registered resources.
    ///
    /// - Complexity: O(*n*) where *n* is the number of registered static resources.
    public var registeredResources: [Resource] {
        resourceRegistry.resources
    }

    /// The resource templates currently registered via
    /// ``addResourceTemplate(_:handler:)``, in deterministic registration order.
    ///
    /// Use this property inside a custom ``ListResourceTemplates`` handler
    /// installed with ``setHandler(for:_:)`` when you want to customize listing
    /// while still serving registered templates.
    ///
    /// - Complexity: O(*n*) where *n* is the number of registered templates.
    public var registeredResourceTemplates: [Resource.Template] {
        resourceRegistry.templates
    }

    /// Reads a resource registered via ``addResource(_:handler:)`` or
    /// ``addResourceTemplate(_:handler:)``.
    ///
    /// Exact static URI matches take precedence over URI templates, which are
    /// matched by longest literal prefix and then registration order. Use this
    /// method inside a custom ``ReadResource`` handler installed with
    /// ``setHandler(for:_:)`` to delegate to high-level registered resources.
    ///
    /// - Parameters:
    ///   - params: The incoming `resources/read` request parameters.
    ///   - context: The ``HandlerContext`` for the request.
    /// - Returns: The ``ReadResource/Result`` produced by the matching handler.
    /// - Throws: ``MCPError/resourceNotFound(uri:message:)`` when neither a
    ///   static resource nor a template matches `params.uri`, or any error
    ///   thrown by the matching handler.
    public func readRegisteredResource(
        _ params: ReadResource.Parameters,
        context: HandlerContext
    ) async throws -> ReadResource.Result {
        var readContext = context
        if readContext.inputResponses == nil {
            readContext.inputResponses = params.inputResponses
        }
        if readContext.requestState == nil {
            readContext.requestState = params.requestState
        }
        if let staticEntry = resourceRegistry.staticEntry(forURI: params.uri) {
            return try await staticEntry.handler(readContext)
        }
        if let match = resourceRegistry.matchingTemplate(forURI: params.uri) {
            return try await match.entry.handler(params.uri, match.variables, readContext)
        }
        throw MCPError.resourceNotFound(uri: params.uri)
    }

    // MARK: - Internal helpers

    private func installResourceRegistryDefaults() {
        if derivesCapabilities {
            capabilities.resources = .init(
                subscribe: capabilities.resources?.subscribe ?? false,
                listChanged: true
            )
        }
        registerDefault(ListResources.self) { [weak self] params, _ in
            guard let self else { throw MCPError.internalError("Server is gone") }
            if params.cursor != nil {
                throw MCPError.invalidParams("Invalid cursor")
            }
            return ListResources.Result(resources: await self.registeredResources)
        }
        registerDefault(ListResourceTemplates.self) { [weak self] params, _ in
            guard let self else { throw MCPError.internalError("Server is gone") }
            if params.cursor != nil {
                throw MCPError.invalidParams("Invalid cursor")
            }
            return ListResourceTemplates.Result(templates: await self.registeredResourceTemplates)
        }
        registerDefault(ReadResource.self) { [weak self] params, context in
            guard let self else { throw MCPError.internalError("Server is gone") }
            return try await self.readRegisteredResource(params, context: context)
        }
    }

    private func removeResource(forURI uri: String, matchingID: UInt64?) {
        guard resourceRegistry.removeResource(forURI: uri, matchingID: matchingID) else { return }
        emitListChanged(ResourceListChangedNotification.message())
    }

    private func removeResourceTemplate(forURITemplate uriTemplate: String, matchingID: UInt64?) {
        guard resourceRegistry.removeTemplate(forURITemplate: uriTemplate, matchingID: matchingID) else { return }
        emitListChanged(ResourceListChangedNotification.message())
    }
}
