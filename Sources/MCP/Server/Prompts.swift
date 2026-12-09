import Foundation

/// The Model Context Protocol (MCP) provides a standardized way
/// for servers to expose prompt templates to clients.
/// Prompts allow servers to provide structured messages and instructions
/// for interacting with language models.
/// Clients can discover available prompts, retrieve their contents,
/// and provide arguments to customize them.
///
/// A file that imports both `MCP` and `FoundationModels` sees two types named
/// `Prompt`; write `MCP.Prompt` and `FoundationModels.Prompt`. See
/// <doc:MCP#Name-Collisions>.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/prompts
public struct Prompt: Hashable, Codable, Sendable {
    /// The prompt name
    public var name: String
    /// A human-readable prompt title
    public var title: String?
    /// The prompt description
    public var description: String?
    /// The prompt arguments
    public var arguments: [Argument]?
    /// Optional set of sized icons that the client can display in a user interface
    public var icons: [Icon]?
    /// Optional metadata about this prompt
    public var meta: Metadata?

    /// Renamed to ``meta``.
    @available(*, unavailable, renamed: "meta")
    public var _meta: Metadata? {
        get { fatalError() }
        set { fatalError() }
    }

    /// Creates a prompt.
    ///
    /// - Parameters:
    ///   - name: See ``name``.
    ///   - title: See ``title``.
    ///   - description: See ``description``.
    ///   - arguments: See ``arguments``.
    ///   - icons: See ``icons``.
    ///   - meta: See ``meta``.
    public init(
        name: String,
        title: String? = nil,
        description: String? = nil,
        arguments: [Argument]? = nil,
        icons: [Icon]? = nil,
        meta: Metadata? = nil
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.arguments = arguments
        self.icons = icons
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case name, title, description, arguments, icons
        case meta = "_meta"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encodeIfPresent(arguments, forKey: .arguments)
        try container.encodeIfPresent(icons, forKey: .icons)
        try container.encodeIfPresent(meta, forKey: .meta)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        arguments = try container.decodeIfPresent([Argument].self, forKey: .arguments)
        icons = try container.decodeIfPresent([Icon].self, forKey: .icons)
        meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
    }

    /// An argument for a prompt
    public struct Argument: Hashable, Codable, Sendable {
        /// The argument name
        public var name: String
        /// A human-readable argument title
        public var title: String?
        /// The argument description
        public var description: String?
        /// Whether the argument is required
        public var isRequired: Bool

        /// Renamed to ``isRequired``.
        @available(*, unavailable, message: "Use isRequired")
        public var required: Bool? { fatalError() }

        /// Creates a prompt argument.
        ///
        /// - Parameters:
        ///   - name: See ``name``.
        ///   - title: See ``title``.
        ///   - description: See ``description``.
        ///   - isRequired: See ``isRequired``.
        public init(
            name: String,
            title: String? = nil,
            description: String? = nil,
            isRequired: Bool = false
        ) {
            self.name = name
            self.title = title
            self.description = description
            self.isRequired = isRequired
        }

        /// Replaced by ``init(name:title:description:isRequired:)``.
        @available(*, unavailable, message: "Use init(name:title:description:isRequired:)")
        public init(
            name: String,
            title: String? = nil,
            description: String? = nil,
            required: Bool? = nil
        ) {
            fatalError()
        }

        private enum CodingKeys: String, CodingKey {
            case name, title, description
            case isRequired = "required"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            title = try container.decodeIfPresent(String.self, forKey: .title)
            description = try container.decodeIfPresent(String.self, forKey: .description)
            isRequired = try container.decodeFlag(forKey: .isRequired)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encodeIfPresent(title, forKey: .title)
            try container.encodeIfPresent(description, forKey: .description)
            try container.encodeFlag(isRequired, forKey: .isRequired)
        }
    }

    /// A message in a prompt
    public struct Message: Hashable, Codable, Sendable {
        /// The message role.
        public typealias Role = MCP.Role

        /// The message role
        public var role: Role
        /// The message content
        public var content: Content

        /// Creates a message with the specified role and content.
        ///
        /// - Parameters:
        ///   - role: See ``role``.
        ///   - content: See ``content``.
        @available(
            *, deprecated, message: "Use static factory methods .user(_:) or .assistant(_:) instead"
        )
        public init(role: Role, content: Content) {
            self.role = role
            self.content = content
        }

        /// Private initializer for convenience methods to avoid deprecation warnings
        private init(_role role: Role, _content content: Content) {
            self.role = role
            self.content = content
        }

        /// Creates a user message with the specified content.
        ///
        /// - Parameter content: The content of the message.
        /// - Returns: A prompt message with the ``MCP/Role/user`` role.
        public static func user(_ content: Content) -> Message {
            return Message(_role: .user, _content: content)
        }

        /// Creates an assistant message with the specified content.
        ///
        /// - Parameter content: The content of the message.
        /// - Returns: A prompt message with the ``MCP/Role/assistant`` role.
        public static func assistant(_ content: Content) -> Message {
            return Message(_role: .assistant, _content: content)
        }

        /// Content types for messages.
        public typealias Content = ContentBlock
    }

    /// Reference type for prompts
    public struct Reference: Hashable, Codable, Sendable {
        /// The prompt reference name
        public var name: String
        /// A human-readable prompt title
        public var title: String?

        /// Creates a reference to the prompt named `name`.
        ///
        /// - Parameters:
        ///   - name: See ``name``.
        ///   - title: See ``title``.
        public init(name: String, title: String? = nil) {
            self.name = name
            self.title = title
        }

        private enum CodingKeys: String, CodingKey {
            case type, name, title
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("ref/prompt", forKey: .type)
            try container.encode(name, forKey: .name)
            try container.encodeIfPresent(title, forKey: .title)
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            _ = try container.decode(String.self, forKey: .type)
            name = try container.decode(String.self, forKey: .name)
            title = try container.decodeIfPresent(String.self, forKey: .title)
        }
    }
}

// MARK: -

/// To retrieve available prompts, clients send a `prompts/list` request.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/prompts#listing-prompts
public enum ListPrompts: Method {
    public static let name: String = "prompts/list"

    /// The parameters of `prompts/list`.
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
        public init(cursor: String) {
            self.cursor = cursor
        }
    }

    /// The result of `prompts/list`.
    public struct Result: Hashable, Codable, Sendable, CacheableResult {
        /// The prompts on this page.
        public var prompts: [Prompt]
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

        /// Creates the result of a `prompts/list` request.
        ///
        /// - Parameters:
        ///   - prompts: See ``prompts``.
        ///   - nextCursor: See ``nextCursor``.
        ///   - meta: See ``meta``.
        ///   - timeToLive: See ``timeToLive``.
        ///   - cacheScope: See ``cacheScope``.
        public init(
            prompts: [Prompt],
            nextCursor: String? = nil,
            meta: Metadata? = nil,
            timeToLive: Duration? = nil,
            cacheScope: CacheScope? = nil
        ) {
            self.prompts = prompts
            self.nextCursor = nextCursor
            self.meta = meta
            self.timeToLive = timeToLive
            self.cacheScope = cacheScope
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case prompts, nextCursor
            case meta = "_meta"
            case timeToLive = "ttlMs"
            case cacheScope
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(prompts, forKey: .prompts)
            try container.encodeIfPresent(nextCursor, forKey: .nextCursor)
            try container.encodeIfPresent(meta, forKey: .meta)
            try container.encodeMilliseconds(timeToLive, forKey: .timeToLive)
            try container.encodeIfPresent(cacheScope, forKey: .cacheScope)
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            prompts = try container.decode([Prompt].self, forKey: .prompts)
            nextCursor = try container.decodeIfPresent(String.self, forKey: .nextCursor)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            timeToLive = container.decodeDuration(forKey: .timeToLive)
            cacheScope = container.decodeCacheScope(forKey: .cacheScope)
        }
    }
}

/// To retrieve a specific prompt, clients send a `prompts/get` request.
/// Arguments may be auto-completed through the completion API.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/prompts#getting-a-prompt
public enum GetPrompt: Method {
    public static let name: String = "prompts/get"

    /// The parameters of `prompts/get`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The name of the prompt.
        public var name: String
        /// The values of the prompt's arguments, keyed by argument name.
        public var arguments: [String: String]?

        /// The client's responses to the server's input requests, keyed as
        /// the requests were (2026-07-28, SEP-2322).
        public var inputResponses: [String: InputResponse]?

        /// The `requestState` of the previous round, echoed unchanged.
        public var requestState: String?

        /// Creates the parameters of a `prompts/get` request.
        ///
        /// - Parameters:
        ///   - name: See ``name``.
        ///   - arguments: See ``arguments``.
        ///   - inputResponses: See ``inputResponses``.
        ///   - requestState: See ``requestState``.
        public init(
            name: String,
            arguments: [String: String]? = nil,
            inputResponses: [String: InputResponse]? = nil,
            requestState: String? = nil
        ) {
            self.name = name
            self.arguments = arguments
            self.inputResponses = inputResponses
            self.requestState = requestState
        }

        private enum CodingKeys: String, CodingKey {
            case name, arguments, inputResponses, requestState
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            arguments = try container.decodeIfPresent([String: String].self, forKey: .arguments)
            inputResponses = try MRTR.decodeInputResponses(container, forKey: .inputResponses)
            requestState = try container.decodeIfPresent(String.self, forKey: .requestState)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encodeIfPresent(arguments, forKey: .arguments)
            try container.encodeIfPresent(inputResponses, forKey: .inputResponses)
            try container.encodeIfPresent(requestState, forKey: .requestState)
        }
    }

    /// The prompt, or, at 2026-07-28, a request for more input (see
    /// ``inputRequired(_:meta:)``).
    public struct Result: Hashable, Codable, Sendable {
        /// A description of the prompt.
        public var description: String?
        /// The messages of the prompt, empty when the result asks for input.
        public var messages: [Prompt.Message]
        /// Optional metadata about this result
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// What the server asks the client for before the prompt can be returned (SEP-2322).
        public var inputRequirement: InputRequirement? {
            didSet {
                if inputRequirement != nil { declaredResultType = nil }
            }
        }

        private var declaredResultType: ResultType?

        /// Creates a result with the prompt's messages.
        ///
        /// - Parameters:
        ///   - messages: See ``messages``.
        ///   - description: See ``description``.
        ///   - meta: See ``meta``.
        public init(
            messages: [Prompt.Message],
            description: String? = nil,
            meta: Metadata? = nil
        ) {
            self.messages = messages
            self.description = description
            self.meta = meta
        }

        /// Replaced by ``init(messages:description:meta:)``.
        @available(*, unavailable, message: "Pass description: after messages:")
        public init(
            description: String? = nil,
            messages: [Prompt.Message],
            _meta: Metadata? = nil
        ) { fatalError() }

        /// Creates a result that asks the client for input and a retry (SEP-2322).
        ///
        /// For clients before 2026-07-28 the server sends the requests itself
        /// and calls the handler again with the responses.
        ///
        /// - Parameters:
        ///   - requirement: The input requests and optional state for the next round.
        ///   - meta: See ``meta``.
        /// - Returns: A `prompts/get` result whose ``resultType`` is
        ///   ``ResultType/inputRequired``.
        public static func inputRequired(
            _ requirement: InputRequirement,
            meta: Metadata? = nil
        ) -> Result {
            var result = Result(messages: [], meta: meta)
            result.inputRequirement = requirement
            return result
        }

        /// ``ResultType/inputRequired`` when the server asks for input.
        public var resultType: ResultType {
            MRTR.resultType(
                declared: declaredResultType, inputRequirement: inputRequirement)
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case description, messages
            case meta = "_meta"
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
            try container.encodeIfPresent(description, forKey: .description)
            try container.encode(messages, forKey: .messages)
            try container.encodeIfPresent(meta, forKey: .meta)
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
                description = nil
                messages = []
                return
            }
            declaredResultType = MRTR.declared(rawResultType)
            description = try container.decodeIfPresent(String.self, forKey: .description)
            messages = try container.decode([Prompt.Message].self, forKey: .messages)
        }
    }
}

extension GetPrompt.Parameters: InputRespondingParameters {
    var stateBinding: (target: String, arguments: Value) {
        (name, .object((arguments ?? [:]).mapValues(Value.string)))
    }

    func retrying(inputResponses: [String: InputResponse]?, requestState: String?) -> Self {
        var copy = self
        copy.inputResponses = inputResponses
        copy.requestState = requestState
        return copy
    }
}

extension GetPrompt.Result: InputRequiringResult {
    var hasContent: Bool { !messages.isEmpty || description != nil }
}

extension GetPrompt.Result: StatelessDirectEncodable {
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
        try copy.encode(to: encoder)
        if copy.resultType != .inputRequired {
            var extra = encoder.container(keyedBy: StatelessAnnotationKeys.self)
            try extra.encode(ResultType.complete, forKey: .resultType)
        }
    }
}

/// When the list of available prompts changes, servers that declared the listChanged capability SHOULD send a notification.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/prompts#list-changed-notification
public enum PromptListChangedNotification: Notification {
    public static let name: String = "notifications/prompts/list_changed"
}

// MARK: - Presets

extension ListPrompts.Result: ExpressibleByArrayLiteral {
    /// Creates a `prompts/list` result with the given prompts.
    ///
    /// - Parameter prompts: The prompts on this page.
    public init(_ prompts: [Prompt]) {
        self.init(prompts: prompts)
    }

    /// Creates a `prompts/list` result from an array literal of prompts.
    ///
    /// - Parameter elements: The prompts on this page.
    public init(arrayLiteral elements: Prompt...) {
        self.init(prompts: elements)
    }
}

extension GetPrompt.Result: ExpressibleByArrayLiteral {
    /// Creates a `prompts/get` result with the given messages.
    ///
    /// - Parameter messages: The messages of the prompt.
    public init(_ messages: [Prompt.Message]) {
        self.init(messages: messages)
    }

    /// Creates a `prompts/get` result from an array literal of messages.
    ///
    /// - Parameter elements: The messages of the prompt.
    public init(arrayLiteral elements: Prompt.Message...) {
        self.init(messages: elements)
    }
}
