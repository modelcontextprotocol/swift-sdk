import Foundation

/// The Model Context Protocol (MCP) provides a standardized way for servers to offer
/// autocompletion suggestions for the arguments of prompts and resource templates.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/utilities/completion

// MARK: - Reference Types

/// A reference to a prompt by name.
///
/// This is a typealias for `Prompt.Reference` — the two types are equivalent.
public typealias PromptReference = Prompt.Reference

/// A reference to a resource by URI
public struct ResourceReference: Hashable, Codable, Sendable {
    /// The resource URI
    public var uri: String

    /// Creates a reference to the resource or resource template at `uri`.
    ///
    /// - Parameter uri: See ``uri``.
    public init(uri: String) {
        self.uri = uri
    }

    private enum CodingKeys: String, CodingKey {
        case type, uri
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode("ref/resource", forKey: .type)
        try container.encode(uri, forKey: .uri)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        guard type == "ref/resource" else {
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Expected ref/resource type"
            )
        }
        uri = try container.decode(String.self, forKey: .uri)
    }
}

/// A reference type for completion requests (either prompt or resource).
///
/// No other case is added in 1.x: a reference type from a later revision is ``unknown(type:_:)``.
public enum CompletionReference: Hashable, Codable, Sendable {
    /// References a prompt by name
    case prompt(PromptReference)
    /// References a resource URI
    case resource(ResourceReference)
    /// A reference type the SDK does not know, from a later revision: the `type` string
    /// and the whole reference object as received.
    /// It encodes back to the same JSON value, except that a number is read
    /// as an `Int` or a `Double`, so one outside their range or precision is
    /// rounded. The bytes can differ: key order, whitespace, string escapes
    /// and number formatting may change.
    case unknown(type: String, Value)

    private enum CodingKeys: String, CodingKey {
        case type
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)

        switch type {
        case "ref/prompt":
            self = .prompt(try PromptReference(from: decoder))
        case "ref/resource":
            self = .resource(try ResourceReference(from: decoder))
        default:
            self = .unknown(type: type, try UnknownBlock.decode(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .prompt(let ref):
            try ref.encode(to: encoder)
        case .resource(let ref):
            try ref.encode(to: encoder)
        case .unknown(let type, let value):
            try UnknownBlock.encode(value, kind: type, to: encoder)
        }
    }
}

extension CompletionReference {
    /// Creates a prompt completion reference for `name`.
    ///
    /// - Parameters:
    ///   - name: The name of the prompt.
    ///   - title: Optional human-readable prompt title.
    /// - Returns: A ``CompletionReference`` targeting the prompt.
    public static func prompt(named name: String, title: String? = nil) -> CompletionReference {
        .prompt(PromptReference(name: name, title: title))
    }

    /// Creates a resource or resource-template completion reference for `uri`.
    ///
    /// - Parameter uri: The URI or URI template of the resource.
    /// - Returns: A ``CompletionReference`` targeting the resource.
    public static func resource(uri: String) -> CompletionReference {
        .resource(ResourceReference(uri: uri))
    }
}

// MARK: - Completion Request

/// To get completion suggestions, clients send a `completion/complete` request.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/utilities/completion
public enum Complete: Method {
    public static let name = "completion/complete"

    /// The parameters of `completion/complete`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The reference to what is being completed
        public var reference: CompletionReference
        /// The argument being completed
        public var argument: Argument
        /// Optional context with already-resolved arguments
        public var context: Context?

        /// Renamed to ``reference``.
        @available(*, unavailable, renamed: "reference")
        public var ref: CompletionReference { fatalError() }

        /// Creates the parameters of a `completion/complete` request.
        ///
        /// - Parameters:
        ///   - reference: See ``reference``.
        ///   - argument: See ``argument``.
        ///   - context: See ``context``.
        public init(
            reference: CompletionReference,
            argument: Argument,
            context: Context? = nil
        ) {
            self.reference = reference
            self.argument = argument
            self.context = context
        }

        /// Renamed to ``init(reference:argument:context:)``.
        @available(*, unavailable, renamed: "init(reference:argument:context:)")
        public init(
            ref: CompletionReference,
            argument: Argument,
            context: Context? = nil
        ) {
            fatalError()
        }

        private enum CodingKeys: String, CodingKey {
            case reference = "ref"
            case argument, context
        }

        /// The argument being completed
        public struct Argument: Hashable, Codable, Sendable {
            /// The argument name
            public var name: String
            /// The current value (partial or complete)
            public var value: String

            /// Creates an argument with its name and current value.
            ///
            /// - Parameters:
            ///   - name: See ``name``.
            ///   - value: See ``value``.
            public init(name: String, value: String) {
                self.name = name
                self.value = value
            }
        }

        /// Context containing already-resolved arguments
        public struct Context: Hashable, Codable, Sendable {
            /// A mapping of already-resolved argument names to their values
            public var arguments: [String: String]

            /// Creates a context from the already-resolved arguments.
            ///
            /// - Parameter arguments: See ``arguments``.
            public init(arguments: [String: String]) {
                self.arguments = arguments
            }
        }
    }

    /// The result of `completion/complete`.
    public struct Result: Hashable, Codable, Sendable {
        /// The completion result
        public var completion: Completion
        /// Optional metadata about this result
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// Creates the result of a `completion/complete` request.
        ///
        /// - Parameters:
        ///   - completion: See ``completion``.
        ///   - meta: See ``meta``.
        public init(completion: Completion, meta: Metadata? = nil) {
            self.completion = completion
            self.meta = meta
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case completion
            case meta = "_meta"
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(completion, forKey: .completion)
            try container.encodeIfPresent(meta, forKey: .meta)
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            completion = try container.decode(Completion.self, forKey: .completion)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
        }

        /// Completion result containing suggested values
        public struct Completion: Hashable, Codable, Sendable {
            /// Array of completion values (max 100 items)
            public var values: [String]
            /// Optional total number of available matches
            public var total: Int?
            /// Whether additional results exist
            public var hasMore: Bool

            /// Creates a completion with suggested values.
            ///
            /// - Parameters:
            ///   - values: See ``values``.
            ///   - total: See ``total``.
            ///   - hasMore: See ``hasMore``.
            public init(
                values: [String],
                total: Int? = nil,
                hasMore: Bool = false
            ) {
                self.values = values
                self.total = total
                self.hasMore = hasMore
            }

            private enum CodingKeys: String, CodingKey {
                case values, total, hasMore
            }

            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                values = try container.decode([String].self, forKey: .values)
                total = try container.decodeIfPresent(Int.self, forKey: .total)
                hasMore = try container.decodeFlag(forKey: .hasMore)
            }

            public func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(values, forKey: .values)
                try container.encodeIfPresent(total, forKey: .total)
                try container.encodeFlag(hasMore, forKey: .hasMore)
            }
        }
    }
}

extension Complete.Parameters: PlainObjectMetaParameters {}
extension Complete.Result: SimpleStatelessResult {}

// MARK: - Presets

extension Complete.Result: ExpressibleByArrayLiteral {
    /// Creates a `completion/complete` result directly from completion values.
    ///
    /// - Parameters:
    ///   - values: Suggested completion values (max 100 items).
    ///   - total: Optional total number of available matches.
    ///   - hasMore: Whether additional results exist; defaults to `false`.
    ///   - meta: Optional metadata about this result.
    public init(
        values: [String],
        total: Int? = nil,
        hasMore: Bool = false,
        meta: Metadata? = nil
    ) {
        self.init(completion: Completion(values: values, total: total, hasMore: hasMore), meta: meta)
    }

    /// Creates a `completion/complete` result from an array literal of values.
    ///
    /// - Parameter elements: Suggested completion values.
    public init(arrayLiteral elements: String...) {
        self.init(values: elements)
    }
}
