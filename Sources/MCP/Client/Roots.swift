import Foundation

/// The Model Context Protocol (MCP) provides a mechanism for clients to expose
/// filesystem boundaries to servers through roots. Roots allow servers to understand
/// the scope of filesystem access they can request, enabling safe and controlled
/// file operations.
///
/// Unlike Resources/Tools/Prompts, Roots use bidirectional communication:
/// - Servers send `roots/list` requests TO clients
/// - Clients respond with available roots
/// - Clients send `notifications/roots/list_changed` when roots change
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/roots
///
/// > Important: Roots is deprecated by the specification (SEP-2577) and can be removed in the first
///   revision released on or after 2027-07-28. It works on every revision that has it. To migrate,
///   pass directories or files in tool arguments, resource URIs or server configuration.
public struct Root: Hashable, Codable, Sendable {
    /// The root URI (must use file:// scheme)
    public var uri: String
    /// Optional human-readable name for the root
    public var name: String?
    /// Optional metadata
    public var meta: Metadata?

    /// Renamed to ``meta``.
    @available(*, unavailable, renamed: "meta")
    public var _meta: Metadata? {
        get { fatalError() }
        set { fatalError() }
    }

    /// Creates a root.
    ///
    /// - Parameters:
    ///   - uri: The root URI (must use the `file://` scheme).
    ///   - name: An optional human-readable name for the root.
    ///   - meta: Optional metadata for the root.
    public init(
        uri: String,
        name: String? = nil,
        meta: Metadata? = nil
    ) {
        self.uri = uri
        self.name = name
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case uri
        case name
        case meta = "_meta"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        uri = try container.decode(String.self, forKey: .uri)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(uri, forKey: .uri)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(meta, forKey: .meta)
    }
}

// MARK: -

/// To discover available roots, servers send a `roots/list` request to the client.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/roots
///
/// > Important: Roots is deprecated by the specification (SEP-2577) and can be removed in the first
///   revision released on or after 2027-07-28. It works on every revision that has it. To migrate,
///   pass directories or files in tool arguments, resource URIs or server configuration.
public enum ListRoots: Method {
    public static let name: String = "roots/list"

    public typealias Parameters = Empty

    /// The result of `roots/list`.
    public struct Result: Hashable, Codable, Sendable {
        /// The roots the client exposes.
        public var roots: [Root]
        /// Optional metadata about this result
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// Creates a `roots/list` result.
        ///
        /// - Parameters:
        ///   - roots: The roots the client exposes.
        ///   - meta: Optional metadata about this result.
        public init(
            roots: [Root],
            meta: Metadata? = nil
        ) {
            self.roots = roots
            self.meta = meta
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case roots
            case meta = "_meta"
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(roots, forKey: .roots)
            try container.encodeIfPresent(meta, forKey: .meta)
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            roots = try container.decode([Root].self, forKey: .roots)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
        }
    }
}

// MARK: - Presets

extension ListRoots.Result: ExpressibleByArrayLiteral {
    /// Creates a `roots/list` result with the given roots.
    ///
    /// - Parameter roots: The roots the client exposes.
    public init(_ roots: [Root]) {
        self.init(roots: roots)
    }

    /// Creates a `roots/list` result from an array literal of roots.
    ///
    /// - Parameter elements: The roots the client exposes.
    public init(arrayLiteral elements: Root...) {
        self.init(roots: elements)
    }
}

/// When the list of roots changes, clients that declared the `roots` capability
/// SHOULD send this notification to inform servers.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/roots
///
/// > Important: Roots is deprecated by the specification (SEP-2577) and can be removed in the first
///   revision released on or after 2027-07-28. It works on every revision that has it. To migrate,
///   pass directories or files in tool arguments, resource URIs or server configuration.
public enum RootsListChangedNotification: Notification {
    public static let name: String = "notifications/roots/list_changed"

    public typealias Parameters = Empty
}
