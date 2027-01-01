import Foundation

/// The Model Context Protocol (MCP) allows servers to expose tools
/// that can be invoked by language models.
/// Tools enable models to interact with external systems, such as
/// querying databases, calling APIs, or performing computations.
/// Each tool is uniquely identified by a name and includes metadata
/// describing its schema.
///
/// A file that imports both `MCP` and `FoundationModels` sees two types named
/// `Tool`; write `MCP.Tool` and `FoundationModels.Tool`. See
/// <doc:MCP#Name-Collisions>.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/tools
public struct Tool: Hashable, Codable, Sendable {
    /// The tool name
    public var name: String
    /// The human-readable name of the tool for display purposes.
    public var title: String?
    /// The tool description
    public var description: String?
    /// The tool input schema.
    ///
    /// It must be a JSON Schema object with `"type": "object"`, as the
    /// specification requires. A server that lists a tool with any other
    /// value, such as `nil` or `[:]`, logs a warning once for the tool and
    /// still lists it.
    public var inputSchema: Value
    /// Optional set of sized icons that the client can display in a user interface
    public var icons: [Icon]?
    /// The tool output schema, defining expected output structure
    public var outputSchema: Value?
    /// Metadata fields for the tool (see spec for _meta usage)
    public var meta: Metadata?

    /// Renamed to ``meta``.
    @available(*, unavailable, renamed: "meta")
    public var _meta: Metadata? {
        get { fatalError() }
        set { fatalError() }
    }

    /// How the tool runs: whether it may run as a task. Sent to clients at
    /// protocol 2025-11-25 only; the server reads it at every revision.
    public var execution: Execution?

    /// How a tool runs.
    public struct Execution: Hashable, Codable, Sendable {
        /// Whether the tool may run as a task; `nil` means ``TaskSupport/forbidden``.
        public var taskSupport: TaskSupport?

        /// Creates the execution properties of a tool.
        ///
        /// - Parameter taskSupport: See ``taskSupport``.
        public init(taskSupport: TaskSupport? = nil) {
            self.taskSupport = taskSupport
        }

        /// The tool never runs as a task (``TaskSupport/forbidden``).
        public static let taskForbidden = Execution(taskSupport: .forbidden)
        /// The tool may run as a task (``TaskSupport/optional``).
        public static let taskOptional = Execution(taskSupport: .optional)
        /// The tool runs only as a task (``TaskSupport/required``).
        public static let taskRequired = Execution(taskSupport: .required)

        enum CodingKeys: String, CodingKey, CaseIterable {
            case taskSupport
        }
    }

    /// Annotations that provide display-facing and operational information for a Tool.
    ///
    /// - Note: All properties in `ToolAnnotations` are **hints**.
    ///         They are not guaranteed to provide a faithful description of
    ///         tool behavior (including descriptive properties like `title`).
    ///
    ///         Clients should never make tool use decisions based on `ToolAnnotations`
    ///         received from untrusted servers.
    public struct Annotations: Hashable, Codable, Sendable, ExpressibleByArrayLiteral {
        /// A single annotation hint used to construct ``Tool/Annotations`` from
        /// an array or array literal.
        ///
        /// Open type: new static members can appear in minor releases.
        public struct Hint: Hashable, Sendable {
            fileprivate enum Storage: Hashable, Sendable {
                case title(String)
                case readOnly(Bool)
                case destructive(Bool)
                case idempotent(Bool)
                case openWorld(Bool)
            }

            fileprivate let storage: Storage

            private init(_ storage: Storage) {
                self.storage = storage
            }

            /// Sets a human-readable ``Tool/Annotations/title`` for the tool.
            ///
            /// - Parameter title: The display title.
            /// - Returns: A hint setting ``Tool/Annotations/title``.
            public static func title(_ title: String) -> Hint {
                Hint(.title(title))
            }

            /// Marks the tool as read-only (`readOnlyHint = true`).
            public static let readOnly = Hint(.readOnly(true))

            /// Sets ``Tool/Annotations/readOnlyHint`` explicitly.
            ///
            /// - Parameter value: Whether the tool does not modify its environment.
            /// - Returns: A hint setting ``Tool/Annotations/readOnlyHint``.
            public static func readOnly(_ value: Bool) -> Hint {
                Hint(.readOnly(value))
            }

            /// Marks the tool as destructive (`destructiveHint = true`).
            public static let destructive = Hint(.destructive(true))

            /// Marks the tool as non-destructive / additive (`destructiveHint = false`).
            public static let nonDestructive = Hint(.destructive(false))

            /// Sets ``Tool/Annotations/destructiveHint`` explicitly.
            ///
            /// - Parameter value: Whether the tool may perform destructive updates.
            /// - Returns: A hint setting ``Tool/Annotations/destructiveHint``.
            public static func destructive(_ value: Bool) -> Hint {
                Hint(.destructive(value))
            }

            /// Marks the tool as idempotent (`idempotentHint = true`).
            public static let idempotent = Hint(.idempotent(true))

            /// Sets ``Tool/Annotations/idempotentHint`` explicitly.
            ///
            /// - Parameter value: Whether repeated calls with the same arguments
            ///   have no additional effect.
            /// - Returns: A hint setting ``Tool/Annotations/idempotentHint``.
            public static func idempotent(_ value: Bool) -> Hint {
                Hint(.idempotent(value))
            }

            /// Marks the tool as interacting with an open world (`openWorldHint = true`).
            public static let openWorld = Hint(.openWorld(true))

            /// Marks the tool as operating in a closed world (`openWorldHint = false`).
            public static let closedWorld = Hint(.openWorld(false))

            /// Sets ``Tool/Annotations/openWorldHint`` explicitly.
            ///
            /// - Parameter value: Whether the tool interacts with external entities.
            /// - Returns: A hint setting ``Tool/Annotations/openWorldHint``.
            public static func openWorld(_ value: Bool) -> Hint {
                Hint(.openWorld(value))
            }
        }

        /// A human-readable title for the tool
        public var title: String?

        /// If true, the tool may perform destructive updates to its environment.
        /// If false, the tool performs only additive updates.
        /// (This property is meaningful only when `readOnlyHint == false`)
        ///
        /// When unspecified, the implicit default is `true`.
        public var destructiveHint: Bool?

        /// If true, calling the tool repeatedly with the same arguments
        /// will have no additional effect on its environment.
        /// (This property is meaningful only when `readOnlyHint == false`)
        ///
        /// When unspecified, the implicit default is `false`.
        public var idempotentHint: Bool?

        /// If true, this tool may interact with an "open world" of external
        /// entities. If false, the tool's domain of interaction is closed.
        /// For example, the world of a web search tool is open, whereas that
        /// of a memory tool is not.
        ///
        /// When unspecified, the implicit default is `true`.
        public var openWorldHint: Bool?

        /// If true, the tool does not modify its environment.
        ///
        /// When unspecified, the implicit default is `false`.
        public var readOnlyHint: Bool?

        /// Returns true if all properties are nil
        public var isEmpty: Bool {
            title == nil && readOnlyHint == nil && destructiveHint == nil && idempotentHint == nil
                && openWorldHint == nil
        }

        /// Creates empty tool annotations with all hints unspecified (`nil`).
        public init() {
            self.title = nil
            self.readOnlyHint = nil
            self.destructiveHint = nil
            self.idempotentHint = nil
            self.openWorldHint = nil
        }

        /// Creates tool annotations.
        ///
        /// - Parameters:
        ///   - title: See ``title``.
        ///   - readOnlyHint: See ``readOnlyHint``.
        ///   - destructiveHint: See ``destructiveHint``.
        ///   - idempotentHint: See ``idempotentHint``.
        ///   - openWorldHint: See ``openWorldHint``.
        public init(
            title: String? = nil,
            readOnlyHint: Bool? = nil,
            destructiveHint: Bool? = nil,
            idempotentHint: Bool? = nil,
            openWorldHint: Bool? = nil
        ) {
            self.title = title
            self.readOnlyHint = readOnlyHint
            self.destructiveHint = destructiveHint
            self.idempotentHint = idempotentHint
            self.openWorldHint = openWorldHint
        }

        /// Creates tool annotations from an array of hints.
        ///
        /// Omitted hints remain `nil`. When multiple hints set the same field,
        /// the last one wins.
        ///
        /// - Parameter hints: The hints to apply.
        public init(_ hints: [Hint]) {
            self.init()
            for hint in hints {
                switch hint.storage {
                case .title(let value): title = value
                case .readOnly(let value): readOnlyHint = value
                case .destructive(let value): destructiveHint = value
                case .idempotent(let value): idempotentHint = value
                case .openWorld(let value): openWorldHint = value
                }
            }
        }

        /// Creates tool annotations from an array literal of hints.
        ///
        /// - Parameter elements: The hints to apply.
        public init(arrayLiteral elements: Hint...) {
            self.init(elements)
        }

        enum CodingKeys: String, CodingKey, CaseIterable {
            case title
            case destructiveHint
            case idempotentHint
            case openWorldHint
            case readOnlyHint
        }
    }

    /// Annotations that provide display-facing and operational information
    public var annotations: Annotations

    /// Creates a tool with a name, description, input schema, and optional metadata.
    ///
    /// - Parameters:
    ///   - name: See ``name``.
    ///   - description: See ``description``.
    ///   - inputSchema: See ``inputSchema``. Defaults to `["type": "object"]`.
    ///   - title: See ``title``.
    ///   - annotations: See ``annotations``.
    ///   - outputSchema: See ``outputSchema``.
    ///   - icons: See ``icons``.
    ///   - execution: See ``execution``.
    ///   - meta: See ``meta``.
    public init(
        name: String,
        description: String? = nil,
        inputSchema: Value = ["type": "object"],
        title: String? = nil,
        annotations: Annotations = [],
        outputSchema: Value? = nil,
        icons: [Icon]? = nil,
        execution: Execution? = nil,
        meta: Metadata? = nil
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.title = title
        self.outputSchema = outputSchema
        self.annotations = annotations
        self.meta = meta
        self.icons = icons
        self.execution = execution
    }

    /// Replaced by ``init(name:description:inputSchema:title:annotations:outputSchema:icons:execution:meta:)``.
    @available(*, unavailable, message: "Pass title: after inputSchema:")
    public init(
        name: String,
        title: String? = nil,
        description: String?,
        inputSchema: Value,
        annotations: Annotations = .init(),
        outputSchema: Value? = nil,
        icons: [Icon]? = nil,
        _meta: Metadata? = nil
    ) { fatalError() }

    /// Content types that can be returned by a tool.
    public typealias Content = ContentBlock

    enum CodingKeys: String, CodingKey, CaseIterable {
        case name
        case title
        case description
        case inputSchema
        case outputSchema
        case annotations
        case icons
        case meta = "_meta"
        case execution
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        inputSchema = try container.decode(Value.self, forKey: .inputSchema)
        outputSchema = try container.decodeIfPresent(Value.self, forKey: .outputSchema)
        annotations =
            try container.decodeIfPresent(Tool.Annotations.self, forKey: .annotations) ?? .init()
        icons = try container.decodeIfPresent([Icon].self, forKey: .icons)
        meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
        execution = try? container.decodeIfPresent(Execution.self, forKey: .execution)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encode(inputSchema, forKey: .inputSchema)
        try container.encodeIfPresent(outputSchema, forKey: .outputSchema)
        if !annotations.isEmpty {
            try container.encode(annotations, forKey: .annotations)
        }
        try container.encodeIfPresent(icons, forKey: .icons)
        try container.encodeIfPresent(meta, forKey: .meta)
        try container.encodeIfPresent(execution, forKey: .execution)
    }

    /// Whether the tool may run as a task.
    var taskSupport: TaskSupport { execution?.taskSupport ?? .forbidden }
}

// MARK: - Tool names (SEP-986)

extension Tool {
    /// The longest tool name the specification recommends.
    static let maximumNameLength = 128

    /// Returns whether `name` has the format the specification recommends for
    /// tool names.
    ///
    /// Valid names have 1 to 128 characters, each an ASCII letter (`A-Z`,
    /// `a-z`), a digit, `_`, `-` or `.`. The specification says SHOULD, so the
    /// SDK does not refuse other names. It logs a warning when a server lists
    /// a tool with such a name. Names are case-sensitive: `getUser` and
    /// `GetUser` are two names.
    ///
    /// - Parameter name: The tool name to validate.
    /// - Returns: `true` if `name` conforms to the recommended format;
    ///   otherwise `false`.
    public static func isValidName(_ name: String) -> Bool {
        nameProblem(name) == nil
    }

    /// Why `name` does not have the recommended format, or `nil`.
    ///
    /// A name longer than `maximumNameLength` bytes is reported for its
    /// length without listing its characters, and at most
    /// `maximumListedCharacters` characters are listed: a server can send
    /// names of any length, and checking one stays linear in its length.
    static func nameProblem(_ name: String) -> String? {
        if name.isEmpty { return "the name is empty" }
        let length = name.utf8.count
        if length > maximumNameLength {
            // A name with the format is ASCII, so a longer one has too many
            // characters or characters other than ASCII.
            if name.utf8.allSatisfy({ $0 < 0x80 }) {
                return "the name has \(length) characters, more than \(maximumNameLength)"
            }
            return "the name has characters other than A-Z, a-z, 0-9, _, - and ., and \(length) bytes in UTF-8"
        }
        var invalid: [Unicode.Scalar] = []
        var seen: Set<Unicode.Scalar> = []
        for scalar in name.unicodeScalars where !isNameCharacter(scalar) && seen.insert(scalar).inserted {
            invalid.append(scalar)
            if invalid.count == maximumListedCharacters { break }
        }
        if !invalid.isEmpty {
            let list = invalid.map { MCPRequestHeaders.sanitized(String($0)) }.map { "\"\($0)\"" }
            return "the name has characters other than A-Z, a-z, 0-9, _, - and .: "
                + list.joined(separator: ", ")
        }
        return nil
    }

    /// The most invalid characters a name problem lists.
    static let maximumListedCharacters = 8

    private static func isNameCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "A"..."Z", "a"..."z", "0"..."9", "_", "-", ".": return true
        default: return false
        }
    }
}

// MARK: - Tool input schemas

extension Tool {
    /// Why `schema` is not an input schema the specification allows, or `nil`.
    ///
    /// The specification (2025-11-25 and 2026-07-28) requires `inputSchema`
    /// to be a JSON Schema object with `"type": "object"`. A `Value` that
    /// compiles, such as `nil` (`Value.null`), `[:]` or `["type": "string"]`,
    /// lists a tool that strict clients reject, so the server logs a warning.
    /// It still lists the tool.
    static func inputSchemaProblem(_ schema: Value?) -> String? {
        guard let schema else { return "the tool has no inputSchema" }
        guard let object = schema.objectValue else { return "inputSchema is not a JSON object" }
        guard object["type"] == .string("object") else {
            return #"inputSchema does not have "type": "object""#
        }
        return nil
    }
}

/// Tool names that were logged as invalid or duplicate (SEP-986), and tools
/// whose `inputSchema` was logged as invalid, so that each is logged once.
/// Each kind is kept to `limit` entries, in its own set: a server that makes
/// up names cannot make a set grow without bound, and SEP-986 name warnings
/// (a SHOULD) cannot use up the budget of `inputSchema` warnings (a MUST).
struct ToolNameWarnings: Sendable {
    /// Bounded keys of the logged names (see `key(_:_:)`).
    private(set) var logged: Set<String> = []
    /// Bounded keys of the tools logged for their `inputSchema`.
    private(set) var loggedInputSchemas: Set<String> = []
    private let limit = 1000

    /// The warnings for `names` not logged before: one for each name with the
    /// wrong format and, when `checkDuplicates` is set, one for each name that
    /// appears more than once.
    mutating func warnings(for names: [String], checkDuplicates: Bool) -> [(name: String, problem: String)] {
        var result: [(name: String, problem: String)] = []
        var seen: Set<String> = []
        for name in names {
            let format = Self.key("format", name)
            if canRecord(format), let problem = Tool.nameProblem(name) {
                logged.insert(format)
                result.append((name, problem))
            }
            if checkDuplicates, !seen.insert(name).inserted {
                let duplicate = Self.key("duplicate", name)
                if canRecord(duplicate) {
                    logged.insert(duplicate)
                    result.append((name, "the name is listed more than once; tool names should be unique within a server"))
                }
            }
        }
        return result
    }

    /// The warnings for tools whose input schema the specification does not
    /// allow, each tool name logged once.
    mutating func inputSchemaWarnings(for tools: [(name: String, schema: Value?)]) -> [(name: String, problem: String)] {
        var result: [(name: String, problem: String)] = []
        for (name, schema) in tools {
            // The check is cheap; only a tool with a problem builds a key.
            guard let problem = Tool.inputSchemaProblem(schema) else { continue }
            let key = Self.key("inputSchema", name)
            if canRecord(key, in: loggedInputSchemas) {
                loggedInputSchemas.insert(key)
                result.append((name, problem))
            }
        }
        return result
    }

    private func canRecord(_ key: String) -> Bool {
        canRecord(key, in: logged)
    }

    private func canRecord(_ key: String, in set: Set<String>) -> Bool {
        set.count < limit && !set.contains(key)
    }

    /// The key of `name` for `kind`: the name itself when it is short, and a
    /// prefix, the length and a hash otherwise, so that a long name is not
    /// kept.
    static func key(_ kind: String, _ name: String) -> String {
        let length = name.utf8.count
        guard length > Tool.maximumNameLength else { return kind + ":" + name }
        let prefix = String(decoding: name.utf8.prefix(Tool.maximumNameLength), as: UTF8.self)
        return "\(kind):\(prefix)...\(length):\(name.hashValue)"
    }
}

// MARK: -

/// To discover available tools, clients send a `tools/list` request.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/tools#listing-tools
public enum ListTools: Method {
    public static let name = "tools/list"

    /// The parameters of `tools/list`.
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

    /// The result of `tools/list`.
    public struct Result: Hashable, Codable, Sendable, CacheableResult {
        /// The tools on this page.
        public var tools: [Tool]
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

        /// Creates the result of a `tools/list` request.
        ///
        /// - Parameters:
        ///   - tools: See ``tools``.
        ///   - nextCursor: See ``nextCursor``.
        ///   - meta: See ``meta``.
        ///   - timeToLive: See ``timeToLive``.
        ///   - cacheScope: See ``cacheScope``.
        public init(
            tools: [Tool],
            nextCursor: String? = nil,
            meta: Metadata? = nil,
            timeToLive: Duration? = nil,
            cacheScope: CacheScope? = nil
        ) {
            self.tools = tools
            self.nextCursor = nextCursor
            self.meta = meta
            self.timeToLive = timeToLive
            self.cacheScope = cacheScope
        }

        enum CodingKeys: String, CodingKey, CaseIterable {
            case tools, nextCursor
            case meta = "_meta"
            case timeToLive = "ttlMs"
            case cacheScope
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(tools, forKey: .tools)
            try container.encodeIfPresent(nextCursor, forKey: .nextCursor)
            try container.encodeIfPresent(meta, forKey: .meta)
            try container.encodeMilliseconds(timeToLive, forKey: .timeToLive)
            try container.encodeIfPresent(cacheScope, forKey: .cacheScope)
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            tools = try container.decode([Tool].self, forKey: .tools)
            nextCursor = try container.decodeIfPresent(String.self, forKey: .nextCursor)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            timeToLive = container.decodeDuration(forKey: .timeToLive)
            cacheScope = container.decodeCacheScope(forKey: .cacheScope)
        }
    }
}

func optionalStringField(_ fields: [String: Value], _ key: String) -> String?? {
    guard let value = fields[key], value != .null else { return .some(nil) }
    guard let string = value.stringValue else { return nil }
    return .some(string)
}

private func optionalBoolField(_ fields: [String: Value], _ key: String) -> Bool?? {
    guard let value = fields[key], value != .null else { return .some(nil) }
    guard let flag = value.boolValue else { return nil }
    return .some(flag)
}

private func optionalMetadataField(_ fields: [String: Value], _ key: String) -> Metadata?? {
    guard let value = fields[key], value != .null else { return .some(nil) }
    guard case .object(let dict) = value else { return nil }
    return .some(Metadata(fields: dict))
}

extension Tool.Annotations {
    init?(value: Value) {
        guard case .object(let fields) = value,
            let title = optionalStringField(fields, CodingKeys.title.rawValue),
            let readOnlyHint = optionalBoolField(fields, CodingKeys.readOnlyHint.rawValue),
            let destructiveHint = optionalBoolField(fields, CodingKeys.destructiveHint.rawValue),
            let idempotentHint = optionalBoolField(fields, CodingKeys.idempotentHint.rawValue),
            let openWorldHint = optionalBoolField(fields, CodingKeys.openWorldHint.rawValue)
        else { return nil }
        self.init(
            title: title,
            readOnlyHint: readOnlyHint,
            destructiveHint: destructiveHint,
            idempotentHint: idempotentHint,
            openWorldHint: openWorldHint)
    }
}

extension Tool {
    /// Fast-path construction from a `Value` tree matching `init(from:)`.
    /// Returns `nil` when a required field is missing or any field (including an element of
    /// `icons`) has an unexpected type so callers fall back to `JSONDecoder`.
    init?(value: Value) {
        guard case .object(let fields) = value,
            let name = fields[CodingKeys.name.rawValue]?.stringValue,
            let title = optionalStringField(fields, CodingKeys.title.rawValue),
            let description = optionalStringField(fields, CodingKeys.description.rawValue),
            let inputSchema = fields[CodingKeys.inputSchema.rawValue],
            let meta = optionalMetadataField(fields, CodingKeys.meta.rawValue)
        else { return nil }
        let icons: [Icon]?
        if let rawIcons = fields[CodingKeys.icons.rawValue], rawIcons != .null {
            guard case .array(let items) = rawIcons else { return nil }
            var parsed: [Icon] = []
            parsed.reserveCapacity(items.count)
            for item in items {
                guard let icon = Icon(value: item) else { return nil }
                parsed.append(icon)
            }
            icons = parsed
        } else {
            icons = nil
        }
        let outputSchema: Value?
        if let rawOutput = fields[CodingKeys.outputSchema.rawValue], rawOutput != .null {
            outputSchema = rawOutput
        } else {
            outputSchema = nil
        }
        let annotations: Tool.Annotations
        if let rawAnnotations = fields[CodingKeys.annotations.rawValue], rawAnnotations != .null {
            guard let parsed = Tool.Annotations(value: rawAnnotations) else { return nil }
            annotations = parsed
        } else {
            annotations = .init()
        }
        // Lenient, matching `try? container.decodeIfPresent(Execution.self, forKey: .execution)`.
        let execution: Tool.Execution?
        if case .object(let execFields)? = fields[CodingKeys.execution.rawValue] {
            if let rawSupport = execFields[Execution.CodingKeys.taskSupport.rawValue], rawSupport != .null {
                execution = rawSupport.stringValue.map { Execution(taskSupport: TaskSupport(rawValue: $0)) }
            } else {
                execution = Execution(taskSupport: nil)
            }
        } else {
            execution = nil
        }
        self.init(
            name: name,
            description: description,
            inputSchema: inputSchema,
            title: title,
            annotations: annotations,
            outputSchema: outputSchema,
            icons: icons,
            execution: execution,
            meta: meta)
    }
}

extension ListTools.Result {
    /// Fast-path construction from a `Value` tree matching `init(from:)`.
    /// Returns `nil` when any tool requires `JSONDecoder` or any typed field has an unexpected shape.
    init?(value: Value) {
        guard case .object(let fields) = value,
            case .array(let rawTools)? = fields[CodingKeys.tools.rawValue],
            let nextCursor = optionalStringField(fields, CodingKeys.nextCursor.rawValue),
            let meta = optionalMetadataField(fields, CodingKeys.meta.rawValue)
        else { return nil }
        var tools: [Tool] = []
        tools.reserveCapacity(rawTools.count)
        for rawTool in rawTools {
            guard let tool = Tool(value: rawTool) else { return nil }
            tools.append(tool)
        }
        // Lenient duration & cacheScope matching `decodeDuration` and `decodeCacheScope`.
        guard case .decoded(let timeToLive) = Duration.decodeWireMilliseconds(
            from: fields[CodingKeys.timeToLive.rawValue])
        else { return nil }
        let cacheScope =
            fields[CodingKeys.cacheScope.rawValue]?.stringValue.map(CacheScope.init(rawValue:))
        self.init(
            tools: tools,
            nextCursor: nextCursor,
            meta: meta,
            timeToLive: timeToLive,
            cacheScope: cacheScope)
    }
}

/// To call a tool, clients send a `tools/call` request.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/tools#calling-tools
public enum CallTool: Method {
    public static let name = "tools/call"

    /// The parameters of `tools/call`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// Optional request metadata including progress token.
        ///
        /// If `progressToken` is specified, the caller is requesting out-of-band
        /// progress notifications for this request.
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? { fatalError() }

        /// The name of the tool to call.
        public var name: String

        /// Arguments to use for the tool call.
        public var arguments: [String: Value]?

        /// The client's responses to the server's input requests, keyed as
        /// the requests were (2026-07-28, SEP-2322).
        public var inputResponses: [String: InputResponse]?

        /// The `requestState` of the previous round, echoed unchanged.
        public var requestState: String?

        /// Asks the server to run the call as a task (2025-11-25). Ignored at
        /// 2026-07-28, where the server decides.
        public var task: TaskMetadata?

        /// Creates the parameters of a `tools/call` request.
        ///
        /// - Parameters:
        ///   - name: See ``name``.
        ///   - arguments: See ``arguments``.
        ///   - meta: See ``meta``.
        ///   - inputResponses: See ``inputResponses``.
        ///   - requestState: See ``requestState``.
        ///   - task: See ``task``.
        public init(
            name: String,
            arguments: [String: Value]? = nil,
            meta: Metadata? = nil,
            inputResponses: [String: InputResponse]? = nil,
            requestState: String? = nil,
            task: TaskMetadata? = nil
        ) {
            self.meta = meta
            self.name = name
            self.arguments = arguments
            self.inputResponses = inputResponses
            self.requestState = requestState
            self.task = task
        }

        enum CodingKeys: String, CodingKey, CaseIterable {
            case meta = "_meta"
            case name
            case arguments
            case inputResponses
            case requestState
            case task
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            name = try container.decode(String.self, forKey: .name)
            arguments = try container.decodeIfPresent([String: Value].self, forKey: .arguments)
            inputResponses = try MRTR.decodeInputResponses(container, forKey: .inputResponses)
            requestState = try container.decodeIfPresent(String.self, forKey: .requestState)
            task = try container.decodeIfPresent(TaskMetadata.self, forKey: .task)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(meta, forKey: .meta)
            try container.encode(name, forKey: .name)
            try container.encodeIfPresent(arguments, forKey: .arguments)
            try container.encodeIfPresent(inputResponses, forKey: .inputResponses)
            try container.encodeIfPresent(requestState, forKey: .requestState)
            try container.encodeIfPresent(task, forKey: .task)
        }
    }
}

extension ListTools.Parameters: PlainObjectMetaParameters {}
extension ListTools.Result: CacheableStatelessResult {}

extension CallTool: RawJSONRequestDecodable {
    static func decodeRequestFromRawJSON(_ data: Data) -> Request<CallTool>? {
        MCPJSON.parseCallToolRequest(data)
    }
}

extension CallTool.Parameters: MutableMetaParameters {}

extension CallTool.Result: RawJSONDecodable {
    static func decodeFromRawJSON(_ data: Data, using decoder: JSONDecoder) -> CallTool.Result? {
        MCPJSON.parseCallToolResult(data, using: decoder, enclosingDepth: 1)
    }
}

extension CallTool.Result: StatelessDirectEncodable {
    private enum StatelessAnnotationKeys: String, CodingKey {
        case resultType
    }

    func encodeWithStatelessAnnotation(
        to encoder: any Encoder,
        serverInfoValue: Value?,
        serverInfoMeta: Metadata?,
        cacheHint: CacheHint?
    ) throws {
        var copy = self
        applyStatelessServerInfo(value: serverInfoValue, cachedMeta: serverInfoMeta, to: &copy.meta)
        try copy.encode(to: encoder)
        let alreadyWroteResultType = (copy.task?.generation == .v2) || (copy.task == nil && copy.resultType == .inputRequired)
        if !alreadyWroteResultType {
            var extra = encoder.container(keyedBy: StatelessAnnotationKeys.self)
            try extra.encode(ResultType.complete, forKey: .resultType)
        }
    }
}

extension CallTool {

    /// The result of a tool call: its content; at 2026-07-28, a request for
    /// more input (see ``inputRequired(_:meta:)``); or the task
    /// that runs the call (see ``task``).
    public struct Result: Hashable, Codable, Sendable {
        /// The unstructured content of the result.
        public var content: [Tool.Content]
        /// The structured content of the result, conforming to the tool's `outputSchema` when it has one.
        public var structuredContent: Value?
        /// Whether the tool reported an error, described in `content`.
        ///
        /// An error the tool reports is a result, not a JSON-RPC error.
        public var isError: Bool
        /// Optional metadata about this result
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// What the server asks the client for before the call can finish (SEP-2322).
        public var inputRequirement: InputRequirement? {
            didSet {
                if inputRequirement != nil { declaredResultType = nil }
            }
        }

        /// The task that runs the call, when the server runs it as one
        /// (SEP-1686, SEP-2663). The result then has no content: read the
        /// outcome through the task. Set by the server SDK.
        public internal(set) var task: TaskSnapshot?

        private var declaredResultType: ResultType?

        /// Creates an empty `tools/call` result with no content.
        public init() {
            self.content = []
            self.structuredContent = nil
            self.isError = false
            self.meta = nil
        }

        /// Creates the result of a `tools/call` request.
        ///
        /// - Parameters:
        ///   - content: See ``content``.
        ///   - structuredContent: See ``structuredContent``.
        ///   - isError: See ``isError``.
        ///   - meta: See ``meta``.
        public init(
            content: [Tool.Content] = [],
            structuredContent: Value? = nil,
            isError: Bool = false,
            meta: Metadata? = nil
        ) {
            self.content = content
            self.structuredContent = structuredContent
            self.isError = isError
            self.meta = meta
        }

        /// Creates a result whose structured content is `structuredContent` encoded as JSON.
        ///
        /// - Parameters:
        ///   - content: See ``content``.
        ///   - structuredContent: An encodable value serialized into ``structuredContent``.
        ///   - isError: See ``isError``.
        ///   - meta: See ``meta``.
        /// - Throws: An error thrown while encoding `structuredContent` as JSON.
        @_disfavoredOverload
        public init(
            content: [Tool.Content] = [],
            structuredContent: some Encodable,
            isError: Bool = false,
            meta: Metadata? = nil
        ) throws {
            let encoded = try Value(encoding: structuredContent)
            self.init(
                content: content,
                structuredContent: Optional.some(encoded),
                isError: isError,
                meta: meta
            )
        }

        /// Creates a result that asks the client for input and a retry (SEP-2322).
        ///
        /// For clients before 2026-07-28 the server sends the requests itself
        /// and calls the handler again with the responses.
        ///
        /// - Parameters:
        ///   - requirement: The input requests and optional state for the next round.
        ///   - meta: See ``meta``.
        /// - Returns: A `tools/call` result whose ``resultType`` is
        ///   ``ResultType/inputRequired``.
        public static func inputRequired(
            _ requirement: InputRequirement,
            meta: Metadata? = nil
        ) -> Result {
            var result = Result(meta: meta)
            result.inputRequirement = requirement
            return result
        }

        /// The result that creates `task`, in the task's form.
        static func creating(_ task: TaskSnapshot) -> Result {
            var result = Result()
            result.task = task.withoutOutcome
            if task.generation == .v2 { result.task?.meta = nil }
            return result
        }

        /// ``ResultType/inputRequired`` when the server asks for input,
        /// ``ResultType/task`` when it runs the call as a task.
        public var resultType: ResultType {
            if task != nil { return .task }
            return MRTR.resultType(
                declared: declaredResultType, inputRequirement: inputRequirement)
        }

        enum CodingKeys: String, CodingKey, CaseIterable {
            case content, structuredContent, isError
            case meta = "_meta"
            case resultType, inputRequests, requestState, task
        }

        public func encode(to encoder: Encoder) throws {
            if let task {
                switch task.generation {
                case .v2:
                    // Flat: the task's members beside `resultType`.
                    var flat = task
                    flat.meta = nil
                    try flat.encode(to: encoder)
                    var container = encoder.container(keyedBy: CodingKeys.self)
                    try container.encode(ResultType.task, forKey: .resultType)
                    try container.encodeIfPresent(meta, forKey: .meta)
                case .v1:
                    var container = encoder.container(keyedBy: CodingKeys.self)
                    try container.encode(task, forKey: .task)
                    try container.encodeIfPresent(meta, forKey: .meta)
                }
                return
            }
            var container = encoder.container(keyedBy: CodingKeys.self)
            if resultType == .inputRequired {
                try container.encode(resultType, forKey: .resultType)
                try container.encodeIfPresent(inputRequirement?.inputRequests, forKey: .inputRequests)
                try container.encodeIfPresent(inputRequirement?.requestState, forKey: .requestState)
                try container.encodeIfPresent(meta, forKey: .meta)
                return
            }
            try container.encode(content, forKey: .content)
            try container.encodeIfPresent(structuredContent, forKey: .structuredContent)
            try container.encodeFlag(isError, forKey: .isError)
            try container.encodeIfPresent(meta, forKey: .meta)
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let rawResultType = try container.decodeIfPresent(ResultType.self, forKey: .resultType)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            if rawResultType == .task || (rawResultType == nil && container.contains(.task)
                && !container.contains(.content))
            {
                // 2026-07-28: the task's members are the result's; 2025-11-25:
                // they are under `task`.
                task =
                    rawResultType == .task
                    ? try TaskSnapshot(from: decoder).withoutOutcome
                    : try container.decode(TaskSnapshot.self, forKey: .task)
                if rawResultType == .task { task?.meta = nil }
                declaredResultType = nil
                content = []
                structuredContent = nil
                isError = false
                return
            }
            if rawResultType == .inputRequired {
                inputRequirement = try MRTR.decodeInputRequirement(
                    from: container,
                    requestsKey: .inputRequests,
                    stateKey: .requestState,
                    resultTypeKey: .resultType)
                declaredResultType = nil
                content = []
                structuredContent = nil
                isError = false
                return
            }
            declaredResultType = MRTR.declared(rawResultType)
            content = try container.decode([Tool.Content].self, forKey: .content)
            structuredContent = try container.decodeIfPresent(
                Value.self, forKey: .structuredContent)
            isError = try container.decodeFlag(forKey: .isError)
        }
    }
}

extension CallTool.Parameters: InputRespondingParameters {
    var stateBinding: (target: String, arguments: Value) { (name, .object(arguments ?? [:])) }

    func retrying(inputResponses: [String: InputResponse]?, requestState: String?) -> Self {
        var copy = self
        copy.inputResponses = inputResponses
        copy.requestState = requestState
        return copy
    }
}

extension CallTool.Result: InputRequiringResult {
    var hasContent: Bool { !content.isEmpty || structuredContent != nil || isError }
}

/// When the list of available tools changes, servers that declared the listChanged capability SHOULD send a notification:
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/tools#list-changed-notification
public enum ToolListChangedNotification: Notification {
    public static let name: String = "notifications/tools/list_changed"
}

// MARK: - Presets

extension ListTools.Result: ExpressibleByArrayLiteral {
    /// Creates a `tools/list` result with the given tools.
    ///
    /// - Parameter tools: The tools on this page.
    public init(_ tools: [Tool]) {
        self.init(tools: tools)
    }

    /// Creates a `tools/list` result from an array literal of tools.
    ///
    /// - Parameter elements: The tools on this page.
    public init(arrayLiteral elements: Tool...) {
        self.init(tools: elements)
    }
}

extension CallTool.Result: ExpressibleByArrayLiteral {
    /// Creates a `tools/call` result from an array literal of content blocks.
    ///
    /// - Parameter elements: The content blocks of the result.
    public init(arrayLiteral elements: Tool.Content...) {
        self.init(content: elements)
    }

    /// Creates a `tools/call` result carrying a single text block.
    ///
    /// - Parameters:
    ///   - text: The text content to return.
    ///   - isError: Whether the tool reported an error; defaults to `false`.
    ///   - meta: Optional metadata about this result.
    /// - Returns: A `tools/call` result containing `[.text(text)]`.
    public static func text(
        _ text: String,
        isError: Bool = false,
        meta: Metadata? = nil
    ) -> Self {
        Self(content: [.text(text)], isError: isError, meta: meta)
    }

    /// Creates a tool-reported error result (`isError = true`) with a text message.
    ///
    /// - Parameters:
    ///   - message: The error message for the model.
    ///   - meta: Optional metadata about this result.
    /// - Returns: A `tools/call` result with `isError = true` and `[.text(message)]`.
    public static func error(
        _ message: String,
        meta: Metadata? = nil
    ) -> Self {
        Self(content: [.text(message)], isError: true, meta: meta)
    }

    /// Creates a `tools/call` result carrying a single image block.
    ///
    /// - Parameters:
    ///   - data: The raw image bytes (base64-encoded on the wire).
    ///   - mimeType: The image MIME type (for example `"image/png"`).
    ///   - annotations: Optional annotations for the image block.
    ///   - meta: Optional metadata about this result.
    /// - Returns: A `tools/call` result containing the image block.
    public static func image(
        _ data: Data,
        mimeType: String,
        annotations: Annotations? = nil,
        meta: Metadata? = nil
    ) -> Self {
        Self(content: [.image(data, mimeType: mimeType, annotations: annotations)], meta: meta)
    }

    /// Creates a `tools/call` result carrying a single audio block.
    ///
    /// - Parameters:
    ///   - data: The raw audio bytes (base64-encoded on the wire).
    ///   - mimeType: The audio MIME type (for example `"audio/mpeg"`).
    ///   - annotations: Optional annotations for the audio block.
    ///   - meta: Optional metadata about this result.
    /// - Returns: A `tools/call` result containing the audio block.
    public static func audio(
        _ data: Data,
        mimeType: String,
        annotations: Annotations? = nil,
        meta: Metadata? = nil
    ) -> Self {
        Self(content: [.audio(data, mimeType: mimeType, annotations: annotations)], meta: meta)
    }

    /// Creates a `tools/call` result carrying a single embedded resource block.
    ///
    /// - Parameters:
    ///   - content: The embedded resource content.
    ///   - annotations: Optional annotations for the resource block.
    ///   - meta: Optional metadata about this result.
    /// - Returns: A `tools/call` result containing the embedded resource block.
    public static func resource(
        _ content: Resource.Content,
        annotations: Annotations? = nil,
        meta: Metadata? = nil
    ) -> Self {
        Self(content: [.resource(content, annotations: annotations)], meta: meta)
    }

    /// Creates a `tools/call` result carrying a single resource link block.
    ///
    /// - Parameters:
    ///   - resource: The linked resource.
    ///   - meta: Optional metadata about this result.
    /// - Returns: A `tools/call` result containing the resource link block.
    public static func resourceLink(
        _ resource: Resource,
        meta: Metadata? = nil
    ) -> Self {
        Self(content: [.resourceLink(resource)], meta: meta)
    }

    /// Creates a `tools/call` result carrying structured JSON content.
    ///
    /// - Parameters:
    ///   - structuredContent: The structured JSON value conforming to the tool's output schema.
    ///   - content: Optional fallback unstructured content blocks; defaults to empty.
    ///   - isError: Whether the tool reported an error; defaults to `false`.
    ///   - meta: Optional metadata about this result.
    /// - Returns: A `tools/call` result with `structuredContent`.
    public static func structured(
        _ structuredContent: Value,
        content: [Tool.Content] = [],
        isError: Bool = false,
        meta: Metadata? = nil
    ) -> Self {
        Self(content: content, structuredContent: structuredContent, isError: isError, meta: meta)
    }

    /// Creates a `tools/call` result whose structured content is `structuredContent` encoded as JSON.
    ///
    /// - Parameters:
    ///   - structuredContent: An encodable value serialized into ``CallTool/Result/structuredContent``.
    ///   - content: Optional fallback unstructured content blocks; defaults to empty.
    ///   - isError: Whether the tool reported an error; defaults to `false`.
    ///   - meta: Optional metadata about this result.
    /// - Returns: A `tools/call` result with the encoded structured content.
    /// - Throws: An error thrown while encoding `structuredContent` as JSON.
    @_disfavoredOverload
    public static func structured(
        _ structuredContent: some Encodable,
        content: [Tool.Content] = [],
        isError: Bool = false,
        meta: Metadata? = nil
    ) throws -> Self {
        try Self(content: content, structuredContent: structuredContent, isError: isError, meta: meta)
    }
}
