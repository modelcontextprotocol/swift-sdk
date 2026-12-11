import Foundation

/// The Model Context Protocol (MCP) provides a standardized way
/// for servers to expose resources to clients.
/// Resources allow servers to share data that provides context to language models,
/// such as files, database schemas, or application-specific information.
/// Each resource is uniquely identified by a URI.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/resources
public struct Resource: Hashable, Codable, Sendable {
    /// The resource name
    public var name: String
    /// A human-readable resource title
    public var title: String?
    /// The resource URI
    public var uri: String
    /// The resource description
    public var description: String?
    /// The resource MIME type
    public var mimeType: String?
    /// Raw content size in bytes
    public var size: Int?
    /// Annotations for this resource
    public var annotations: MCP.Annotations?
    /// Optional set of sized icons that the client can display in a user interface
    public var icons: [Icon]?
    /// Metadata fields for the resource (see spec for _meta usage)
    public var meta: Metadata?

    /// Renamed to ``meta``.
    @available(*, unavailable, renamed: "meta")
    public var _meta: Metadata? {
        get { fatalError() }
        set { fatalError() }
    }

    /// Creates a resource.
    ///
    /// - Parameters:
    ///   - name: See ``name``.
    ///   - uri: See ``uri``.
    ///   - title: See ``title``.
    ///   - description: See ``description``.
    ///   - mimeType: See ``mimeType``.
    ///   - size: See ``size``.
    ///   - annotations: See ``annotations``.
    ///   - icons: See ``icons``.
    ///   - meta: See ``meta``.
    public init(
        name: String,
        uri: String,
        title: String? = nil,
        description: String? = nil,
        mimeType: String? = nil,
        size: Int? = nil,
        annotations: MCP.Annotations? = nil,
        icons: [Icon]? = nil,
        meta: Metadata? = nil
    ) {
        self.name = name
        self.title = title
        self.uri = uri
        self.description = description
        self.mimeType = mimeType
        self.size = size
        self.annotations = annotations
        self.icons = icons
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case uri
        case title
        case description
        case mimeType
        case size
        case annotations
        case icons
        case meta = "_meta"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        uri = try container.decode(String.self, forKey: .uri)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType)
        size = try container.decodeIfPresent(Int.self, forKey: .size)
        annotations = try container.decodeIfPresent(MCP.Annotations.self, forKey: .annotations)
        icons = try container.decodeIfPresent([Icon].self, forKey: .icons)
        meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(uri, forKey: .uri)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encodeIfPresent(mimeType, forKey: .mimeType)
        try container.encodeIfPresent(size, forKey: .size)
        try container.encodeIfPresent(annotations, forKey: .annotations)
        try container.encodeIfPresent(icons, forKey: .icons)
        try container.encodeIfPresent(meta, forKey: .meta)
    }

    /// The contents of a resource: its text or its bytes, with the URI it was read from.
    ///
    /// On the wire it is `TextResourceContents` (`text`) or `BlobResourceContents` (`blob`,
    /// standard RFC 4648 §4 base64). Per the MCP specification, decoding throws
    /// `DecodingError.dataCorrupted` when an item has neither `text` nor `blob`, has both, or
    /// has a `blob` that is not standard base64 (including non-standard URL-safe base64 using
    /// `-` and `_`); ASCII whitespace and omitted trailing `=` padding in `blob` are accepted.
    /// An embedded resource in a tool result, a prompt message, or a sampling tool result
    /// decodes the same way, so a malformed item fails decoding of the containing result.
    ///
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/resources#resource-contents
    public struct Content: Hashable, Codable, Sendable {
        /// The URI of the resource.
        public var uri: String
        /// The MIME type of the resource, if known.
        public var mimeType: String?
        /// The text or the bytes of the resource.
        public var body: Body
        /// Metadata (`_meta`).
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// Replaced by ``body`` (``Body/text(_:)``).
        @available(*, unavailable, message: "Switch on body (.text(String) or .blob(Data)) instead")
        public var text: String? { fatalError() }

        /// Replaced by ``body`` (``Body/blob(_:)``).
        @available(*, unavailable, message: "Switch on body (.text(String) or .blob(Data)) instead")
        public var blob: String? { fatalError() }

        /// The text or the bytes of a resource contents item.
        ///
        /// Frozen: no case is added in 1.x (every revision defines `TextResourceContents` and
        /// `BlobResourceContents` only).
        public enum Body: Hashable, Sendable {
            /// The contents as text, sent in `text`.
            case text(String)
            /// The contents as bytes, sent base64-encoded in `blob`.
            case blob(Data)
        }

        /// Creates the contents of the resource at `uri`.
        ///
        /// - Parameters:
        ///   - uri: See ``uri``.
        ///   - body: See ``body``.
        ///   - mimeType: See ``mimeType``.
        ///   - meta: See ``meta``.
        public init(uri: String, body: Body, mimeType: String? = nil, meta: Metadata? = nil) {
            self.uri = uri
            self.body = body
            self.mimeType = mimeType
            self.meta = meta
        }

        /// Creates the text contents of the resource at `uri`.
        ///
        /// - Parameters:
        ///   - content: The UTF-8 text content of the resource.
        ///   - uri: See ``uri``.
        ///   - mimeType: See ``mimeType``.
        ///   - meta: See ``meta``.
        /// - Returns: A resource content item with a ``Body/text(_:)`` body.
        public static func text(
            _ content: String,
            uri: String,
            mimeType: String? = nil,
            meta: Metadata? = nil
        ) -> Self {
            .init(uri: uri, body: .text(content), mimeType: mimeType, meta: meta)
        }

        /// Creates the binary contents of the resource at `uri`, sent base64-encoded in `blob`.
        ///
        /// - Parameters:
        ///   - data: The raw binary bytes of the resource.
        ///   - uri: See ``uri``.
        ///   - mimeType: See ``mimeType``.
        ///   - meta: See ``meta``.
        /// - Returns: A resource content item with a ``Body/blob(_:)`` body.
        public static func binary(
            _ data: Data,
            uri: String,
            mimeType: String? = nil,
            meta: Metadata? = nil
        ) -> Self {
            .init(uri: uri, body: .blob(data), mimeType: mimeType, meta: meta)
        }

        private enum CodingKeys: String, CodingKey {
            case uri
            case mimeType
            case text
            case blob
            case meta = "_meta"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            uri = try container.decode(String.self, forKey: .uri)
            mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            let text = try container.decodeIfPresent(String.self, forKey: .text)
            let blob = try container.decodeBase64IfPresent(forKey: .blob)
            switch (text, blob) {
            case (let text?, nil):
                body = .text(text)
            case (nil, let data?):
                body = .blob(data)
            case (nil, nil):
                throw DecodingError.dataCorruptedError(
                    forKey: .text, in: container,
                    debugDescription: "Resource contents have neither text nor blob")
            case (.some, .some):
                throw DecodingError.dataCorruptedError(
                    forKey: .blob, in: container,
                    debugDescription: "Resource contents have both text and blob")
            }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(uri, forKey: .uri)
            try container.encodeIfPresent(mimeType, forKey: .mimeType)
            switch body {
            case .text(let text):
                try container.encode(text, forKey: .text)
            case .blob(let data):
                try container.encodeBase64(data, forKey: .blob)
            }
            try container.encodeIfPresent(meta, forKey: .meta)
        }
    }

    /// A resource template.
    public struct Template: Hashable, Codable, Sendable {
        /// The URI template pattern
        public var uriTemplate: String
        /// The template name
        public var name: String
        /// A human-readable template title
        public var title: String?
        /// The template description
        public var description: String?
        /// The resource MIME type
        public var mimeType: String?
        /// Annotations for this template
        public var annotations: MCP.Annotations?
        /// Optional set of sized icons that the client can display in a user interface
        public var icons: [Icon]?
        /// Metadata fields for the template (see spec for _meta usage)
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// Creates a resource template.
        ///
        /// - Parameters:
        ///   - uriTemplate: See ``uriTemplate``.
        ///   - name: See ``name``.
        ///   - title: See ``title``.
        ///   - description: See ``description``.
        ///   - mimeType: See ``mimeType``.
        ///   - annotations: See ``annotations``.
        ///   - icons: See ``icons``.
        ///   - meta: See ``meta``.
        public init(
            uriTemplate: String,
            name: String,
            title: String? = nil,
            description: String? = nil,
            mimeType: String? = nil,
            annotations: MCP.Annotations? = nil,
            icons: [Icon]? = nil,
            meta: Metadata? = nil
        ) {
            self.uriTemplate = uriTemplate
            self.name = name
            self.title = title
            self.description = description
            self.mimeType = mimeType
            self.annotations = annotations
            self.icons = icons
            self.meta = meta
        }

        private enum CodingKeys: String, CodingKey {
            case uriTemplate
            case name
            case title
            case description
            case mimeType
            case annotations
            case icons
            case meta = "_meta"
        }
    }

    /// Renamed to ``MCP/Annotations``.
    @available(*, unavailable, renamed: "MCP.Annotations")
    public typealias Annotations = MCP.Annotations
    /// Reference type for resources.
    public typealias Reference = ResourceReference
}

// MARK: -

/// To discover available resources, clients send a `resources/list` request.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/resources#listing-resources
public enum ListResources: Method {
    public static let name: String = "resources/list"

    /// The parameters of `resources/list`.
    public struct Parameters: NotRequired, Hashable, Codable, Sendable {
        /// The cursor from the `nextCursor` of a previous result, or `nil` for the first page.
        public var cursor: String?

        /// Creates the parameters of a request for the first page.
        public init() {
            self.cursor = nil
        }

        /// Creates the parameters of a request for the page at `cursor`.
        ///
        /// - Parameter cursor: See ``cursor``.
        public init(cursor: String?) {
            self.cursor = cursor
        }
    }

    /// The result of `resources/list`.
    public struct Result: Hashable, Codable, Sendable, CacheableResult {
        /// The resources on this page.
        public var resources: [Resource]
        /// The cursor of the next page, or `nil` on the last page.
        public var nextCursor: String?
        /// Optional metadata about this result
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// How long the result may be reused (SEP-2549).
        public var timeToLive: Duration?
        /// Who may reuse the result (SEP-2549).
        public var cacheScope: CacheScope?

        /// Creates the result of a `resources/list` request.
        ///
        /// - Parameters:
        ///   - resources: See ``resources``.
        ///   - nextCursor: See ``nextCursor``.
        ///   - meta: See ``meta``.
        ///   - timeToLive: See ``timeToLive``.
        ///   - cacheScope: See ``cacheScope``.
        public init(
            resources: [Resource],
            nextCursor: String? = nil,
            meta: Metadata? = nil,
            timeToLive: Duration? = nil,
            cacheScope: CacheScope? = nil
        ) {
            self.resources = resources
            self.nextCursor = nextCursor
            self.meta = meta
            self.timeToLive = timeToLive
            self.cacheScope = cacheScope
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case resources, nextCursor
            case meta = "_meta"
            case timeToLive = "ttlMs"
            case cacheScope
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(resources, forKey: .resources)
            try container.encodeIfPresent(nextCursor, forKey: .nextCursor)
            try container.encodeIfPresent(meta, forKey: .meta)
            try container.encodeMilliseconds(timeToLive, forKey: .timeToLive)
            try container.encodeIfPresent(cacheScope, forKey: .cacheScope)
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            resources = try container.decode([Resource].self, forKey: .resources)
            nextCursor = try container.decodeIfPresent(String.self, forKey: .nextCursor)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            timeToLive = container.decodeDuration(forKey: .timeToLive)
            cacheScope = container.decodeCacheScope(forKey: .cacheScope)
        }
    }
}

/// To retrieve resource contents, clients send a `resources/read` request:
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/resources#reading-resources
public enum ReadResource: Method {
    public static let name: String = "resources/read"

    /// The parameters of `resources/read`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The URI of the resource to read.
        public var uri: String

        /// The client's responses to the server's input requests, keyed as
        /// the requests were (2026-07-28, SEP-2322).
        public var inputResponses: [String: InputResponse]?

        /// The `requestState` of the previous round, echoed unchanged.
        public var requestState: String?

        /// Creates the parameters of a `resources/read` request.
        ///
        /// - Parameters:
        ///   - uri: See ``uri``.
        ///   - inputResponses: See ``inputResponses``.
        ///   - requestState: See ``requestState``.
        public init(
            uri: String,
            inputResponses: [String: InputResponse]? = nil,
            requestState: String? = nil
        ) {
            self.uri = uri
            self.inputResponses = inputResponses
            self.requestState = requestState
        }

        private enum CodingKeys: String, CodingKey {
            case uri, inputResponses, requestState
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            uri = try container.decode(String.self, forKey: .uri)
            inputResponses = try MRTR.decodeInputResponses(container, forKey: .inputResponses)
            requestState = try container.decodeIfPresent(String.self, forKey: .requestState)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(uri, forKey: .uri)
            try container.encodeIfPresent(inputResponses, forKey: .inputResponses)
            try container.encodeIfPresent(requestState, forKey: .requestState)
        }
    }
}

extension ReadResource.Parameters: MetaMergingParameters {
    private enum MergedCodingKeys: String, CodingKey {
        case uri, inputResponses, requestState
        case meta = "_meta"
    }

    func encode(to encoder: any Encoder, mergingMeta meta: Metadata) throws {
        var container = encoder.container(keyedBy: MergedCodingKeys.self)
        try container.encode(uri, forKey: .uri)
        try container.encodeIfPresent(inputResponses, forKey: .inputResponses)
        try container.encodeIfPresent(requestState, forKey: .requestState)
        try container.encode(meta, forKey: .meta)
    }
}

extension ReadResource.Result: StatelessDirectEncodable {
    private enum StatelessAnnotationKeys: String, CodingKey {
        case resultType
    }

    func encodeWithStatelessAnnotation(
        to encoder: any Encoder,
        serverInfoValue: Value?,
        cacheHint: CacheHint?
    ) throws {
        var copy = self
        if let serverInfoValue {
            var fields = copy.meta?.fields ?? [:]
            if fields[MetaKey.serverInfo] == nil {
                fields[MetaKey.serverInfo] = serverInfoValue
                copy.meta = Metadata(fields: fields)
            }
        }
        let isComplete = copy.resultType != .inputRequired
        if isComplete, let cacheHint {
            if copy.timeToLive == nil {
                copy.timeToLive = cacheHint.timeToLive
            }
            if copy.cacheScope == nil {
                copy.cacheScope = cacheHint.scope
            }
        }
        try copy.encode(to: encoder)
        if isComplete {
            var extra = encoder.container(keyedBy: StatelessAnnotationKeys.self)
            try extra.encode(ResultType.complete, forKey: .resultType)
        }
    }
}

extension ReadResource {

    /// The resource contents, or, at 2026-07-28, a request for more input
    /// (see ``inputRequired(_:meta:)``).
    public struct Result: Hashable, Codable, Sendable, CacheableResult {
        /// The contents of the resource, empty when the result asks for input.
        public var contents: [Resource.Content]
        /// Optional metadata about this result
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// How long the result may be reused (SEP-2549).
        public var timeToLive: Duration?
        /// Who may reuse the result (SEP-2549).
        public var cacheScope: CacheScope?

        /// What the server asks the client for before the resource can be read (SEP-2322).
        public var inputRequirement: InputRequirement? {
            didSet {
                if inputRequirement != nil { declaredResultType = nil }
            }
        }

        private var declaredResultType: ResultType?

        /// Creates a result with the resource contents.
        ///
        /// - Parameters:
        ///   - contents: See ``contents``.
        ///   - meta: See ``meta``.
        ///   - timeToLive: See ``timeToLive``.
        ///   - cacheScope: See ``cacheScope``.
        public init(
            contents: [Resource.Content],
            meta: Metadata? = nil,
            timeToLive: Duration? = nil,
            cacheScope: CacheScope? = nil
        ) {
            self.contents = contents
            self.meta = meta
            self.timeToLive = timeToLive
            self.cacheScope = cacheScope
        }

        /// Creates a result that asks the client for input and a retry (SEP-2322).
        ///
        /// For clients before 2026-07-28 the server sends the requests itself
        /// and calls the handler again with the responses.
        ///
        /// - Parameters:
        ///   - requirement: The input requests and optional state for the next round.
        ///   - meta: See ``meta``.
        /// - Returns: A `resources/read` result whose ``resultType`` is
        ///   ``ResultType/inputRequired``.
        public static func inputRequired(
            _ requirement: InputRequirement,
            meta: Metadata? = nil
        ) -> Result {
            var result = Result(contents: [], meta: meta)
            result.inputRequirement = requirement
            return result
        }

        /// ``ResultType/inputRequired`` when the server asks for input.
        public var resultType: ResultType {
            MRTR.resultType(
                declared: declaredResultType, inputRequirement: inputRequirement)
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case contents
            case meta = "_meta"
            case timeToLive = "ttlMs"
            case cacheScope
            case resultType, inputRequests, requestState
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            if resultType == .inputRequired {
                try container.encode(resultType, forKey: .resultType)
                try container.encodeIfPresent(inputRequirement?.inputRequests, forKey: .inputRequests)
                try container.encodeIfPresent(inputRequirement?.requestState, forKey: .requestState)
                try container.encodeIfPresent(meta, forKey: .meta)
                return
            }
            try container.encode(contents, forKey: .contents)
            try container.encodeIfPresent(meta, forKey: .meta)
            try container.encodeMilliseconds(timeToLive, forKey: .timeToLive)
            try container.encodeIfPresent(cacheScope, forKey: .cacheScope)
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let rawResultType = try container.decodeIfPresent(ResultType.self, forKey: .resultType)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            if rawResultType == .inputRequired {
                inputRequirement = try MRTR.decodeInputRequirement(
                    from: container,
                    requestsKey: .inputRequests,
                    stateKey: .requestState,
                    resultTypeKey: .resultType)
                declaredResultType = nil
                contents = []
                return
            }
            declaredResultType = MRTR.declared(rawResultType)
            contents = try container.decode([Resource.Content].self, forKey: .contents)
            timeToLive = container.decodeDuration(forKey: .timeToLive)
            cacheScope = container.decodeCacheScope(forKey: .cacheScope)
        }
    }
}

extension ReadResource.Parameters: InputRespondingParameters {
    var stateBinding: (target: String, arguments: Value) { (uri, .object([:])) }

    func retrying(inputResponses: [String: InputResponse]?, requestState: String?) -> Self {
        var copy = self
        copy.inputResponses = inputResponses
        copy.requestState = requestState
        return copy
    }
}

extension ReadResource.Result: InputRequiringResult {
    var hasContent: Bool { !contents.isEmpty || timeToLive != nil || cacheScope != nil }
}

/// To discover available resource templates, clients send a `resources/templates/list` request.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/resources#resource-templates
public enum ListResourceTemplates: Method {
    public static let name: String = "resources/templates/list"

    /// The parameters of `resources/templates/list`.
    public struct Parameters: NotRequired, Hashable, Codable, Sendable {
        /// The cursor from the `nextCursor` of a previous result, or `nil` for the first page.
        public var cursor: String?

        /// Creates the parameters of a request for the first page.
        public init() {
            self.cursor = nil
        }

        /// Creates the parameters of a request for the page at `cursor`.
        ///
        /// - Parameter cursor: See ``cursor``.
        public init(cursor: String?) {
            self.cursor = cursor
        }
    }

    /// The result of `resources/templates/list`.
    public struct Result: Hashable, Codable, Sendable, CacheableResult {
        /// The resource templates on this page.
        ///
        /// On the wire this is `resourceTemplates`.
        public var templates: [Resource.Template]
        /// The cursor of the next page, or `nil` on the last page.
        public var nextCursor: String?
        /// Optional metadata about this result
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// How long the result may be reused (SEP-2549).
        public var timeToLive: Duration?
        /// Who may reuse the result (SEP-2549).
        public var cacheScope: CacheScope?

        /// Creates the result of a `resources/templates/list` request.
        ///
        /// - Parameters:
        ///   - templates: See ``templates``.
        ///   - nextCursor: See ``nextCursor``.
        ///   - meta: See ``meta``.
        ///   - timeToLive: See ``timeToLive``.
        ///   - cacheScope: See ``cacheScope``.
        public init(
            templates: [Resource.Template],
            nextCursor: String? = nil,
            meta: Metadata? = nil,
            timeToLive: Duration? = nil,
            cacheScope: CacheScope? = nil
        ) {
            self.templates = templates
            self.nextCursor = nextCursor
            self.meta = meta
            self.timeToLive = timeToLive
            self.cacheScope = cacheScope
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case templates = "resourceTemplates"
            case nextCursor
            case meta = "_meta"
            case timeToLive = "ttlMs"
            case cacheScope
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(templates, forKey: .templates)
            try container.encodeIfPresent(nextCursor, forKey: .nextCursor)
            try container.encodeIfPresent(meta, forKey: .meta)
            try container.encodeMilliseconds(timeToLive, forKey: .timeToLive)
            try container.encodeIfPresent(cacheScope, forKey: .cacheScope)
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            templates = try container.decode([Resource.Template].self, forKey: .templates)
            nextCursor = try container.decodeIfPresent(String.self, forKey: .nextCursor)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            timeToLive = container.decodeDuration(forKey: .timeToLive)
            cacheScope = container.decodeCacheScope(forKey: .cacheScope)
        }
    }
}

/// When the list of available resources changes, servers that declared the listChanged capability SHOULD send a notification.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/resources#list-changed-notification
public enum ResourceListChangedNotification: Notification {
    public static let name: String = "notifications/resources/list_changed"

    public typealias Parameters = Empty
}

/// Clients can subscribe to specific resources and receive notifications when they change.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/resources#subscriptions
public enum SubscribeToResource: Method {
    public static let name: String = "resources/subscribe"

    /// The parameters of `resources/subscribe`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The URI of the resource to subscribe to.
        public var uri: String
        /// Optional request metadata.
        public var meta: Metadata?

        /// Creates the parameters for the resource at `uri`.
        ///
        /// - Parameters:
        ///   - uri: See ``uri``.
        ///   - meta: See ``meta``.
        public init(uri: String, meta: Metadata? = nil) {
            self.uri = uri
            self.meta = meta
        }

        private enum CodingKeys: String, CodingKey {
            case uri
            case meta = "_meta"
        }
    }

    /// The result of `resources/subscribe`.
    public struct Result: Hashable, Codable, Sendable {
        /// Optional metadata about this result.
        public var meta: Metadata?

        /// Creates a `resources/subscribe` result.
        ///
        /// - Parameter meta: See ``meta``.
        public init(meta: Metadata? = nil) {
            self.meta = meta
        }

        private enum CodingKeys: String, CodingKey {
            case meta = "_meta"
        }
    }

    /// Creates a `resources/subscribe` response.
    ///
    /// - Parameters:
    ///   - id: The ID of the request being answered.
    ///   - meta: Optional result metadata.
    /// - Returns: A success response carrying ``Result``.
    public static func response(id: ID, meta: Metadata? = nil) -> Response<Self> {
        Response(id: id, result: Result(meta: meta))
    }
}

/// Renamed to ``SubscribeToResource``.
@available(*, unavailable, renamed: "SubscribeToResource")
public typealias ResourceSubscribe = SubscribeToResource

/// Sent from the client to request cancellation of resources/updated notifications from the server. This should follow a previous resources/subscribe request.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/resources#subscriptions
public enum UnsubscribeFromResource: Method {
    public static let name: String = "resources/unsubscribe"

    /// The parameters of `resources/unsubscribe`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The URI of the resource to unsubscribe from.
        public var uri: String
        /// Optional request metadata.
        public var meta: Metadata?

        /// Creates the parameters for the resource at `uri`.
        ///
        /// - Parameters:
        ///   - uri: See ``uri``.
        ///   - meta: See ``meta``.
        public init(uri: String, meta: Metadata? = nil) {
            self.uri = uri
            self.meta = meta
        }

        private enum CodingKeys: String, CodingKey {
            case uri
            case meta = "_meta"
        }
    }

    /// The result of `resources/unsubscribe`.
    public struct Result: Hashable, Codable, Sendable {
        /// Optional metadata about this result.
        public var meta: Metadata?

        /// Creates a `resources/unsubscribe` result.
        ///
        /// - Parameter meta: See ``meta``.
        public init(meta: Metadata? = nil) {
            self.meta = meta
        }

        private enum CodingKeys: String, CodingKey {
            case meta = "_meta"
        }
    }

    /// Creates a `resources/unsubscribe` response.
    ///
    /// - Parameters:
    ///   - id: The ID of the request being answered.
    ///   - meta: Optional result metadata.
    /// - Returns: A success response carrying ``Result``.
    public static func response(id: ID, meta: Metadata? = nil) -> Response<Self> {
        Response(id: id, result: Result(meta: meta))
    }
}

extension SubscribeToResource.Parameters: MutableMetaParameters {}

extension UnsubscribeFromResource.Parameters: MutableMetaParameters {}

/// Renamed to ``UnsubscribeFromResource``.
@available(*, unavailable, renamed: "UnsubscribeFromResource")
public typealias ResourceUnsubscribe = UnsubscribeFromResource

/// When a resource changes, servers that declared the updated capability SHOULD send a notification to subscribed clients.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/resources#subscriptions
public enum ResourceUpdatedNotification: Notification {
    public static let name: String = "notifications/resources/updated"

    /// The parameters of `notifications/resources/updated`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The URI of the resource that changed.
        public var uri: String

        /// Creates the parameters for the resource at `uri`.
        ///
        /// - Parameter uri: See ``uri``.
        public init(uri: String) {
            self.uri = uri
        }
    }

    /// Creates a `notifications/resources/updated` notification message for `uri`.
    ///
    /// On 2026-07-28 `subscriptions/listen` streams, `meta` is forwarded to
    /// every matching subscriber (with `io.modelcontextprotocol/subscriptionId`
    /// overwritten per stream). Avoid attaching caller-private or request-scoped
    /// metadata to broadcast notifications.
    ///
    /// - Parameters:
    ///   - uri: The URI of the resource that changed.
    ///   - meta: Optional notification-level metadata, sent as `params._meta`.
    /// - Returns: A notification message ready to pass to ``Server/notify(_:)``.
    public static func message(
        uri: String,
        meta: Metadata? = nil
    ) -> Message<ResourceUpdatedNotification> {
        message(Parameters(uri: uri), meta: meta)
    }
}

// MARK: - Presets

extension ListResources.Result: ExpressibleByArrayLiteral {
    /// Creates a `resources/list` result with the given resources.
    ///
    /// - Parameter resources: The resources on this page.
    public init(_ resources: [Resource]) {
        self.init(resources: resources)
    }

    /// Creates a `resources/list` result from an array literal of resources.
    ///
    /// - Parameter elements: The resources on this page.
    public init(arrayLiteral elements: Resource...) {
        self.init(resources: elements)
    }
}

extension ListResourceTemplates.Result: ExpressibleByArrayLiteral {
    /// Creates a `resources/templates/list` result with the given templates.
    ///
    /// - Parameter templates: The resource templates on this page.
    public init(_ templates: [Resource.Template]) {
        self.init(templates: templates)
    }

    /// Creates a `resources/templates/list` result from an array literal of templates.
    ///
    /// - Parameter elements: The resource templates on this page.
    public init(arrayLiteral elements: Resource.Template...) {
        self.init(templates: elements)
    }
}

extension ReadResource.Result: ExpressibleByArrayLiteral {
    /// Creates a `resources/read` result with the given resource contents.
    ///
    /// - Parameter contents: The contents of the resource.
    public init(_ contents: [Resource.Content]) {
        self.init(contents: contents)
    }

    /// Creates a `resources/read` result from an array literal of resource contents.
    ///
    /// - Parameter elements: The contents of the resource.
    public init(arrayLiteral elements: Resource.Content...) {
        self.init(contents: elements)
    }
}
