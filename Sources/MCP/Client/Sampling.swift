import Foundation

/// The Model Context Protocol (MCP) allows servers to request LLM completions
/// through the client, enabling sophisticated agentic behaviors while maintaining
/// security and privacy.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/sampling
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/deprecated
///
/// > Important: Sampling is deprecated by the specification (SEP-2577) and can be removed in the
///   first revision released on or after 2027-07-28. It works on every revision that has it. To
///   migrate, call the API of an LLM provider from the server.
public enum Sampling {
    /// A message in the conversation history.
    public struct Message: Hashable, Sendable {
        /// The message role.
        public typealias Role = MCP.Role

        /// The message role
        public var role: Role
        /// The message content
        public var content: Content
        /// Optional metadata
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// Creates a message with the specified role and content.
        ///
        /// - Parameters:
        ///   - role: The message role.
        ///   - content: The message content.
        ///   - meta: Optional metadata for the message.
        public init(role: Role, content: Content, meta: Metadata? = nil) {
            self.role = role
            self.content = content
            self.meta = meta
        }

        /// Creates a user message with the specified content.
        ///
        /// - Parameters:
        ///   - content: The message content.
        ///   - meta: Optional metadata for the message.
        /// - Returns: A message with ``MCP/Role/user`` role.
        public static func user(_ content: Content, meta: Metadata? = nil) -> Message {
            return Message(role: .user, content: content, meta: meta)
        }

        /// Creates an assistant message with the specified content.
        ///
        /// - Parameters:
        ///   - content: The message content.
        ///   - meta: Optional metadata for the message.
        /// - Returns: A message with ``MCP/Role/assistant`` role.
        public static func assistant(_ content: Content, meta: Metadata? = nil) -> Message {
            return Message(role: .assistant, content: content, meta: meta)
        }

        /// Content types for sampling messages
        ///
        /// Frozen: no case is added in 1.x (content is one block or an array of blocks).
        public enum Content: Hashable, Sendable {
            /// Single content block
            case single(ContentBlock)
            /// Multiple content blocks
            case multiple([ContentBlock])

            /// Individual content blocks in messages.
            ///
            /// No other case is added in 1.x: a kind from a later revision is ``unknown(type:_:)``.
            ///
            /// Binary `image` and `audio` blocks decode `data` as standard RFC 4648 §4 base64
            /// (accepting ASCII whitespace and omitted trailing `=` padding). Per the MCP
            /// specification, non-standard URL-safe base64 (`-`, `_`), invalid base64, or a nested
            /// ``Resource/Content`` in a `tool_result` block with both or neither of `text` and
            /// `blob` throws `DecodingError.dataCorrupted` and fails decoding of the containing
            /// message or result.
            ///
            /// > Important: Sampling is deprecated by the specification (SEP-2577) and can be
            ///   removed in the first revision released on or after 2027-07-28. It works on every
            ///   revision that has it. To migrate, call the API of an LLM provider from the server.
            public enum ContentBlock: Hashable, Sendable {
                /// Text content.
                case text(_ text: String, annotations: Annotations? = nil, meta: Metadata? = nil)
                /// Image content: the image's bytes, sent base64-encoded in `data`, and its MIME type.
                case image(_ data: Data, mimeType: String, annotations: Annotations? = nil, meta: Metadata? = nil)
                /// Audio content: the audio's bytes, sent base64-encoded in `data`, and its MIME type.
                case audio(_ data: Data, mimeType: String, annotations: Annotations? = nil, meta: Metadata? = nil)
                /// Tool use content.
                case toolUse(Sampling.ToolUseContent)
                /// Tool result content.
                case toolResult(Sampling.ToolResultContent)
                /// A block of a type the SDK does not know, from a later revision: its
                /// `type` and the whole block as received.
                /// It encodes back to the same JSON value, except that a number is read
                /// as an `Int` or a `Double`, so one outside their range or precision is
                /// rounded. The bytes can differ: key order, whitespace, string escapes
                /// and number formatting may change.
                case unknown(type: String, Value)

                /// The text string when this block is ``text(_:annotations:meta:)``; otherwise `nil`.
                public var textValue: String? {
                    if case .text(let text, _, _) = self { return text }
                    return nil
                }

                /// Replaced by ``image(_:mimeType:annotations:meta:)``.
                @available(*, unavailable, message: "Pass Data directly with .image(_:mimeType:annotations:meta:) instead")
                public static func image(data: String, mimeType: String) -> Self {
                    fatalError()
                }

                /// Replaced by ``audio(_:mimeType:annotations:meta:)``.
                @available(*, unavailable, message: "Pass Data directly with .audio(_:mimeType:annotations:meta:) instead")
                public static func audio(data: String, mimeType: String) -> Self {
                    fatalError()
                }
            }

            /// Whether this value holds a single content block.
            public var isSingle: Bool {
                if case .single = self { return true }
                return false
            }

            /// The content blocks as an array.
            public var blocks: [ContentBlock] {
                switch self {
                case .single(let block):
                    return [block]
                case .multiple(let blocks):
                    return blocks
                }
            }

            /// Renamed to ``blocks``.
            @available(*, unavailable, renamed: "blocks")
            public var asArray: [ContentBlock] { fatalError() }

            /// Creates content from a text string.
            ///
            /// - Parameters:
            ///   - text: The text content.
            ///   - annotations: Optional annotations describing audience, priority, or recency.
            ///   - meta: Optional metadata for the block (`_meta`).
            /// - Returns: A single-block text ``Sampling/Message/Content``.
            public static func text(
                _ text: String,
                annotations: Annotations? = nil,
                meta: Metadata? = nil
            ) -> Content {
                .single(.text(text, annotations: annotations, meta: meta))
            }

            /// Creates content from an image's bytes, sent base64-encoded.
            ///
            /// - Parameters:
            ///   - data: The raw image bytes.
            ///   - mimeType: The image's MIME type (for example `image/png`).
            ///   - annotations: Optional annotations describing audience, priority, or recency.
            ///   - meta: Optional metadata for the block (`_meta`).
            /// - Returns: A single-block image ``Sampling/Message/Content``.
            public static func image(
                _ data: Data,
                mimeType: String,
                annotations: Annotations? = nil,
                meta: Metadata? = nil
            ) -> Content {
                .single(.image(data, mimeType: mimeType, annotations: annotations, meta: meta))
            }

            /// Replaced by ``image(_:mimeType:annotations:meta:)``.
            @available(*, unavailable, message: "Pass Data directly with .image(_:mimeType:annotations:meta:) instead")
            public static func image(data: String, mimeType: String) -> Content {
                fatalError()
            }

            /// Creates content from audio bytes, sent base64-encoded.
            ///
            /// - Parameters:
            ///   - data: The raw audio bytes.
            ///   - mimeType: The audio's MIME type (for example `audio/wav`).
            ///   - annotations: Optional annotations describing audience, priority, or recency.
            ///   - meta: Optional metadata for the block (`_meta`).
            /// - Returns: A single-block audio ``Sampling/Message/Content``.
            public static func audio(
                _ data: Data,
                mimeType: String,
                annotations: Annotations? = nil,
                meta: Metadata? = nil
            ) -> Content {
                .single(.audio(data, mimeType: mimeType, annotations: annotations, meta: meta))
            }

            /// Replaced by ``audio(_:mimeType:annotations:meta:)``.
            @available(*, unavailable, message: "Pass Data directly with .audio(_:mimeType:annotations:meta:) instead")
            public static func audio(data: String, mimeType: String) -> Content {
                fatalError()
            }
        }
    }

    /// Model preferences for sampling requests
    public struct ModelPreferences: Hashable, Codable, Sendable {
        /// Model hints for selection
        public struct Hint: Hashable, Codable, Sendable {
            /// Suggested model name/family
            public var name: String?

            /// Creates a model hint.
            ///
            /// - Parameter name: The suggested model name or family.
            public init(name: String? = nil) {
                self.name = name
            }
        }

        /// Array of model name suggestions that clients can use to select an appropriate model
        public var hints: [Hint]?
        /// Importance of minimizing costs (0-1 normalized)
        public var costPriority: UnitInterval?
        /// Importance of low latency response (0-1 normalized)
        public var speedPriority: UnitInterval?
        /// Importance of advanced model capabilities (0-1 normalized)
        public var intelligencePriority: UnitInterval?

        /// Creates model preferences.
        ///
        /// - Parameters:
        ///   - hints: Model name suggestions the client can use to choose a model.
        ///   - costPriority: The importance of minimizing cost, normalized to `0...1`.
        ///   - speedPriority: The importance of low latency, normalized to `0...1`.
        ///   - intelligencePriority: The importance of model capability, normalized to `0...1`.
        public init(
            hints: [Hint]? = nil,
            costPriority: UnitInterval? = nil,
            speedPriority: UnitInterval? = nil,
            intelligencePriority: UnitInterval? = nil
        ) {
            self.hints = hints
            self.costPriority = costPriority
            self.speedPriority = speedPriority
            self.intelligencePriority = intelligencePriority
        }
    }

    /// Context inclusion options for sampling requests
    ///
    /// Frozen: no case is added in 1.x (soft-deprecated at 2025-11-25, so it can only shrink).
    ///
    /// `thisServer` and `allServers` are deprecated by the specification
    /// (SEP-2596). They are removed no later than sampling. Omit
    /// `includeContext`, or use ``none``. They still decode and encode.
    public enum ContextInclusion: String, Hashable, Codable, Sendable, Comparable {
        /// No additional context
        case none
        /// Context from the requesting server.
        @available(*, deprecated, message: "Deprecated by the specification (SEP-2596): omit includeContext, or use .none")
        case thisServer
        /// Context from all connected MCP servers.
        @available(*, deprecated, message: "Deprecated by the specification (SEP-2596): omit includeContext, or use .none")
        case allServers

        /// The position in the order `none`, `thisServer`, `allServers`.
        ///
        /// Reads the raw value, so the SDK does not name the deprecated cases.
        private var level: Int {
            switch rawValue {
            case "none": return 0
            case "thisServer": return 1
            default: return 2
            }
        }

        /// Orders the levels by how much context they share: `none` is below
        /// `thisServer`, which is below `allServers`.
        public static func < (lhs: ContextInclusion, rhs: ContextInclusion) -> Bool {
            lhs.level < rhs.level
        }
    }

    /// Stop reason for sampling completion.
    ///
    /// The spec defines this as an open string — any provider-specific value is valid.
    /// The well-known values are exposed as static constants.
    public struct StopReason: RawRepresentable, Hashable, Codable, Sendable,
        CustomStringConvertible, ExpressibleByStringLiteral
    {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public init(stringLiteral value: String) { self.rawValue = value }
        public var description: String { rawValue }

        /// Natural end of turn
        public static let endTurn: StopReason = "endTurn"
        /// Hit a stop sequence
        public static let stopSequence: StopReason = "stopSequence"
        /// Reached maximum tokens
        public static let maxTokens: StopReason = "maxTokens"
        /// Model wants to use a tool
        public static let toolUse: StopReason = "toolUse"
    }

    /// Content representing a tool use request from the model
    public struct ToolUseContent: Hashable, Codable, Sendable {
        /// Unique identifier for this tool use
        public var id: String
        /// Name of the tool being invoked
        public var name: String
        /// Input parameters for the tool
        public var input: [String: Value]
        /// Optional metadata
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// Creates tool use content.
        ///
        /// - Parameters:
        ///   - id: The unique identifier for this tool use.
        ///   - name: The name of the tool being invoked.
        ///   - input: The input arguments for the tool.
        ///   - meta: Optional metadata for this content block.
        public init(id: String, name: String, input: [String: Value], meta: Metadata? = nil) {
            self.id = id
            self.name = name
            self.input = input
            self.meta = meta
        }

        private enum CodingKeys: String, CodingKey {
            case id, name, input
            case meta = "_meta"
        }
    }

    /// Content representing the result of a tool execution
    public struct ToolResultContent: Hashable, Codable, Sendable {
        /// ID of the tool use this result corresponds to
        public var toolUseID: String

        /// Renamed to ``toolUseID``.
        @available(*, unavailable, renamed: "toolUseID")
        public var toolUseId: String { fatalError() }

        /// Content blocks from tool execution
        public var content: [ContentBlock]
        /// Structured data from tool execution
        public var structuredContent: [String: Value]?
        /// Whether the tool execution resulted in an error
        public var isError: Bool
        /// Optional metadata
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// Individual content blocks in tool results.
        public typealias ContentBlock = MCP.ContentBlock

        /// Creates tool result content.
        ///
        /// - Parameters:
        ///   - toolUseID: The identifier of the tool use this result corresponds to.
        ///   - content: The content blocks produced by executing the tool.
        ///   - structuredContent: Optional structured data produced by executing the tool.
        ///   - isError: Whether the tool execution resulted in an error; defaults to `false`.
        ///   - meta: Optional metadata for this content block.
        public init(
            toolUseID: String,
            content: [ContentBlock],
            structuredContent: [String: Value]? = nil,
            isError: Bool = false,
            meta: Metadata? = nil
        ) {
            self.toolUseID = toolUseID
            self.content = content
            self.structuredContent = structuredContent
            self.isError = isError
            self.meta = meta
        }

        /// Replaced by ``init(toolUseID:content:structuredContent:isError:meta:)``.
        @available(*, unavailable, message: "Use init(toolUseID:content:structuredContent:isError:meta:); isError is now Bool")
        public init(
            toolUseId: String,
            content: [ContentBlock],
            structuredContent: [String: Value]? = nil,
            isError: Bool? = nil,
            _meta: Metadata? = nil
        ) {
            fatalError()
        }

        private enum CodingKeys: String, CodingKey {
            case toolUseID = "toolUseId"
            case content, structuredContent, isError
            case meta = "_meta"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            toolUseID = try container.decode(String.self, forKey: .toolUseID)
            content = try container.decode([ContentBlock].self, forKey: .content)
            structuredContent = try container.decodeIfPresent([String: Value].self, forKey: .structuredContent)
            isError = try container.decodeFlag(forKey: .isError)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(toolUseID, forKey: .toolUseID)
            try container.encode(content, forKey: .content)
            try container.encodeIfPresent(structuredContent, forKey: .structuredContent)
            try container.encodeFlag(isError, forKey: .isError)
            try container.encodeIfPresent(meta, forKey: .meta)
        }
    }
}

// MARK: - Codable

extension Sampling.Message: Codable {
    private enum CodingKeys: String, CodingKey {
        case role, content
        case meta = "_meta"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        role = try container.decode(Role.self, forKey: .role)
        content = try container.decode(Content.self, forKey: .content)
        meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(role, forKey: .role)
        try container.encode(content, forKey: .content)
        try container.encodeIfPresent(meta, forKey: .meta)
    }
}

extension Sampling.Message.Content.ContentBlock: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, text, data, mimeType, annotations
        case id, name, input
        case toolUseID = "toolUseId"
        case content, structuredContent, isError
        case meta = "_meta"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)

        switch type {
        case "text":
            let text = try container.decode(String.self, forKey: .text)
            let annotations = try container.decodeIfPresent(Annotations.self, forKey: .annotations)
            let meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            self = .text(text, annotations: annotations, meta: meta)
        case "image":
            let data = try container.decodeBase64(forKey: .data)
            let mimeType = try container.decode(String.self, forKey: .mimeType)
            let annotations = try container.decodeIfPresent(Annotations.self, forKey: .annotations)
            let meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            self = .image(data, mimeType: mimeType, annotations: annotations, meta: meta)
        case "audio":
            let data = try container.decodeBase64(forKey: .data)
            let mimeType = try container.decode(String.self, forKey: .mimeType)
            let annotations = try container.decodeIfPresent(Annotations.self, forKey: .annotations)
            let meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            self = .audio(data, mimeType: mimeType, annotations: annotations, meta: meta)
        case "tool_use":
            let id = try container.decode(String.self, forKey: .id)
            let name = try container.decode(String.self, forKey: .name)
            let input = try container.decode([String: Value].self, forKey: .input)
            let meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            self = .toolUse(Sampling.ToolUseContent(id: id, name: name, input: input, meta: meta))
        case "tool_result":
            let toolUseID = try container.decode(String.self, forKey: .toolUseID)
            let content = try container.decode([Sampling.ToolResultContent.ContentBlock].self, forKey: .content)
            let structuredContent = try container.decodeIfPresent([String: Value].self, forKey: .structuredContent)
            let isError = try container.decodeFlag(forKey: .isError)
            let meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            self = .toolResult(Sampling.ToolResultContent(
                toolUseID: toolUseID,
                content: content,
                structuredContent: structuredContent,
                isError: isError,
                meta: meta))
        default:
            self = .unknown(type: type, try UnknownBlock.decode(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        if case .unknown(let type, let block) = self {
            try UnknownBlock.encode(block, kind: type, to: encoder)
            return
        }
        var container = encoder.container(keyedBy: CodingKeys.self)

        switch self {
        case .text(let text, let annotations, let meta):
            try container.encode("text", forKey: .type)
            try container.encode(text, forKey: .text)
            try container.encodeIfPresent(annotations, forKey: .annotations)
            try container.encodeIfPresent(meta, forKey: .meta)
        case .image(let data, let mimeType, let annotations, let meta):
            try container.encode("image", forKey: .type)
            try container.encodeBase64(data, forKey: .data)
            try container.encode(mimeType, forKey: .mimeType)
            try container.encodeIfPresent(annotations, forKey: .annotations)
            try container.encodeIfPresent(meta, forKey: .meta)
        case .audio(let data, let mimeType, let annotations, let meta):
            try container.encode("audio", forKey: .type)
            try container.encodeBase64(data, forKey: .data)
            try container.encode(mimeType, forKey: .mimeType)
            try container.encodeIfPresent(annotations, forKey: .annotations)
            try container.encodeIfPresent(meta, forKey: .meta)
        case .toolUse(let toolUse):
            try container.encode("tool_use", forKey: .type)
            try container.encode(toolUse.id, forKey: .id)
            try container.encode(toolUse.name, forKey: .name)
            try container.encode(toolUse.input, forKey: .input)
            try container.encodeIfPresent(toolUse.meta, forKey: .meta)
        case .toolResult(let toolResult):
            try container.encode("tool_result", forKey: .type)
            try container.encode(toolResult.toolUseID, forKey: .toolUseID)
            try container.encode(toolResult.content, forKey: .content)
            try container.encodeIfPresent(toolResult.structuredContent, forKey: .structuredContent)
            try container.encodeFlag(toolResult.isError, forKey: .isError)
            try container.encodeIfPresent(toolResult.meta, forKey: .meta)
        case .unknown:
            return
        }
    }
}

extension Sampling.Message.Content: Codable {
    public init(from decoder: Decoder) throws {
        // The `try?` only tests the JSON shape (an array or not), so an
        // element's own error, such as data that is not base64, propagates.
        if var container = try? decoder.unkeyedContainer() {
            var blocks: [ContentBlock] = []
            if let count = container.count { blocks.reserveCapacity(count) }
            while !container.isAtEnd {
                blocks.append(try container.decode(ContentBlock.self))
            }
            // A single-element array reads as a single block.
            self = blocks.count == 1 ? .single(blocks[0]) : .multiple(blocks)
        } else {
            self = .single(try ContentBlock(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .single(let block):
            // Encode single block directly (not as array)
            try block.encode(to: encoder)
        case .multiple(let blocks):
            // Encode as array
            try blocks.encode(to: encoder)
        }
    }
}

// MARK: - ExpressibleByStringLiteral

extension Sampling.Message.Content: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) {
        self = .single(.text(value))
    }
}

// MARK: - ExpressibleByStringInterpolation

extension Sampling.Message.Content: ExpressibleByStringInterpolation {
    public init(stringInterpolation: DefaultStringInterpolation) {
        self = .single(.text(String(stringInterpolation: stringInterpolation)))
    }
}

// MARK: -

/// To request sampling from a client, servers send a `sampling/createMessage` request.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/sampling
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/deprecated
///
/// > Important: Sampling is deprecated by the specification (SEP-2577) and can be removed in the
///   first revision released on or after 2027-07-28. It works on every revision that has it. To
///   migrate, call the API of an LLM provider from the server.
public enum CreateSamplingMessage: Method {
    public static let name = "sampling/createMessage"

    /// Tool choice configuration for sampling
    public struct ToolChoice: Hashable, Codable, Sendable {
        /// Tool choice mode.
        ///
        /// New modes can appear in a later revision, so a `switch` needs a `default`. A mode
        /// the SDK does not know decodes as itself.
        public struct Mode: RawRepresentable, Hashable, Codable, Sendable,
            CustomStringConvertible, ExpressibleByStringLiteral
        {
            public let rawValue: String

            public init(rawValue: String) {
                self.rawValue = rawValue
            }

            /// Creates a tool choice mode from a string literal.
            public init(stringLiteral value: String) {
                self.rawValue = value
            }

            public var description: String { rawValue }

            /// Lets the model decide whether to use tools.
            public static let auto: Mode = "auto"
            /// Requires the model to use at least one tool.
            public static let required: Mode = "required"
            /// Prevents the model from using tools.
            public static let none: Mode = "none"
        }

        /// The tool choice mode.
        ///
        /// Decoding stores ``Mode/auto`` when `mode` is omitted on the wire,
        /// and encoding omits ``Mode/auto`` (the default).
        public var mode: Mode

        /// Creates a tool choice.
        ///
        /// A mode of `.auto` is omitted from the wire, where it is the default.
        ///
        /// - Parameter mode: The tool choice mode; defaults to ``Mode/auto``.
        public init(mode: Mode = .auto) {
            self.mode = mode
        }

        /// Lets the model decide whether to use tools (`mode = .auto`).
        public static let auto = ToolChoice(mode: .auto)

        /// Requires the model to use at least one tool (`mode = .required`).
        public static let required = ToolChoice(mode: .required)

        /// Prevents the model from using tools (`mode = .none`).
        ///
        /// Named `disabled` rather than `none` so optional `ToolChoice?`
        /// parameters do not resolve `.none` to `nil`.
        public static let disabled = ToolChoice(mode: .none)

        /// Removed in 1.0: pass a ``Mode``. With an optional parameter, `.none`
        /// was `nil` and so `auto`, not ``Mode/none``.
        @_disfavoredOverload
        @available(*, unavailable, message: "Pass a Mode (.auto, .required or .none); nil was .auto")
        public init(mode: Mode?) { fatalError() }

        private enum CodingKeys: String, CodingKey {
            case mode
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            mode = try container.decodeIfPresent(Mode.self, forKey: .mode) ?? .auto
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            if mode != .auto {
                try container.encode(mode, forKey: .mode)
            }
        }
    }

    /// The parameters of `sampling/createMessage`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The conversation history to send to the LLM
        public var messages: [Sampling.Message]
        /// Model selection preferences
        public var modelPreferences: Sampling.ModelPreferences?
        /// Optional system prompt
        public var systemPrompt: String?
        /// What MCP context to include
        public var includeContext: Sampling.ContextInclusion?
        /// Controls randomness (0.0 to 1.0)
        public var temperature: Double?
        /// Maximum tokens to generate
        public var maxTokens: Int
        /// Array of sequences that stop generation
        public var stopSequences: [String]?
        /// Optional request metadata
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// Tools available for the model to use
        public var tools: [Tool]?
        /// Tool choice configuration
        public var toolChoice: ToolChoice?
        /// Provider-specific metadata to pass to the LLM
        public var metadata: [String: Value]?

        /// Creates `sampling/createMessage` parameters.
        ///
        /// - Parameters:
        ///   - messages: The conversation history to send to the model.
        ///   - maxTokens: The maximum number of tokens to generate.
        ///   - modelPreferences: Preferences for selecting a model.
        ///   - systemPrompt: An optional system prompt.
        ///   - includeContext: Which MCP server contexts to include.
        ///   - temperature: Sampling temperature.
        ///   - stopSequences: Sequences that stop generation when encountered.
        ///   - tools: Tools made available for the model to call.
        ///   - toolChoice: Controls how the model chooses among `tools`.
        ///   - metadata: Provider-specific metadata to pass to the model.
        ///   - meta: Optional request metadata.
        public init(
            messages: [Sampling.Message],
            maxTokens: Int,
            modelPreferences: Sampling.ModelPreferences? = nil,
            systemPrompt: String? = nil,
            includeContext: Sampling.ContextInclusion? = nil,
            temperature: Double? = nil,
            stopSequences: [String]? = nil,
            tools: [Tool]? = nil,
            toolChoice: ToolChoice? = nil,
            metadata: [String: Value]? = nil,
            meta: Metadata? = nil
        ) {
            self.messages = messages
            self.modelPreferences = modelPreferences
            self.systemPrompt = systemPrompt
            self.includeContext = includeContext
            self.temperature = temperature
            self.maxTokens = maxTokens
            self.stopSequences = stopSequences
            self.meta = meta
            self.tools = tools
            self.toolChoice = toolChoice
            self.metadata = metadata
        }

        /// Replaced by ``init(messages:maxTokens:modelPreferences:systemPrompt:includeContext:temperature:stopSequences:tools:toolChoice:metadata:meta:)``.
        @_disfavoredOverload
        @available(*, unavailable, message: "Pass maxTokens: immediately after messages:, and meta: last")
        public init(
            messages: [Sampling.Message],
            modelPreferences: Sampling.ModelPreferences? = nil,
            systemPrompt: String? = nil,
            includeContext: Sampling.ContextInclusion? = nil,
            temperature: Double? = nil,
            maxTokens: Int,
            stopSequences: [String]? = nil,
            _meta: Metadata? = nil,
            tools: [Tool]? = nil,
            toolChoice: ToolChoice? = nil,
            metadata: [String: Value]? = nil
        ) { fatalError() }

        private enum CodingKeys: String, CodingKey {
            case messages, modelPreferences, systemPrompt, includeContext, temperature
            case maxTokens, stopSequences, tools, toolChoice, metadata
            case meta = "_meta"
        }
    }

    /// The result of `sampling/createMessage`.
    ///
    /// When the request has tools, `content` can hold several blocks, such as
    /// one ``Sampling/Message/Content/ContentBlock/toolUse(_:)`` for each tool
    /// the model calls, with ``Sampling/StopReason/toolUse``.
    public struct Result: Hashable, Codable, Sendable {
        /// Name of the model used
        public var model: String
        /// Why sampling stopped
        public var stopReason: Sampling.StopReason?
        /// The role of the completion
        public var role: Sampling.Message.Role
        /// The completion content
        public var content: Sampling.Message.Content
        /// Optional metadata about this result
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// Creates a `sampling/createMessage` result.
        ///
        /// - Parameters:
        ///   - model: The name of the model that produced the completion.
        ///   - role: The role of the completion message.
        ///   - content: The completion content.
        ///   - stopReason: Why generation stopped, if reported.
        ///   - meta: Optional metadata about this result.
        public init(
            model: String,
            role: Sampling.Message.Role,
            content: Sampling.Message.Content,
            stopReason: Sampling.StopReason? = nil,
            meta: Metadata? = nil
        ) {
            self.model = model
            self.stopReason = stopReason
            self.role = role
            self.content = content
            self.meta = meta
        }

        /// Replaced by ``init(model:role:content:stopReason:meta:)``.
        @_disfavoredOverload
        @available(*, unavailable, message: "Pass stopReason: after content:, and rename _meta: to meta:")
        public init(
            model: String,
            stopReason: Sampling.StopReason? = nil,
            role: Sampling.Message.Role,
            content: Sampling.Message.Content,
            _meta: Metadata? = nil
        ) { fatalError() }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case model, stopReason, role, content
            case meta = "_meta"
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(model, forKey: .model)
            try container.encodeIfPresent(stopReason, forKey: .stopReason)
            try container.encode(role, forKey: .role)
            try container.encode(content, forKey: .content)
            try container.encodeIfPresent(meta, forKey: .meta)
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            model = try container.decode(String.self, forKey: .model)
            stopReason = try container.decodeIfPresent(
                Sampling.StopReason.self, forKey: .stopReason)
            role = try container.decode(Sampling.Message.Role.self, forKey: .role)
            content = try container.decode(Sampling.Message.Content.self, forKey: .content)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
        }
    }
}

// MARK: - Tools in sampling (SEP-1577)

extension CreateSamplingMessage.Parameters {
    /// Whether the request uses tools: it has `tools` or `toolChoice`. Such a
    /// request needs the client's `sampling.tools` capability.
    var usesTools: Bool { tools != nil || toolChoice != nil }

    /// Whether the request asks for context from MCP servers: an
    /// `includeContext` other than `none`. Such a request needs the client's
    /// `sampling.context` capability.
    var usesContext: Bool {
        guard let includeContext else { return false }
        return includeContext != Sampling.ContextInclusion.none
    }

    /// The request with `includeContext` lowered to `maximum`. A request with
    /// no `includeContext`, or one at or below `maximum`, is returned as it is.
    func capping(includeContext maximum: Sampling.ContextInclusion) -> CreateSamplingMessage.Parameters {
        guard let requested = includeContext, requested > maximum else { return self }
        return CreateSamplingMessage.Parameters(
            messages: messages,
            maxTokens: maxTokens,
            modelPreferences: modelPreferences,
            systemPrompt: systemPrompt,
            includeContext: maximum,
            temperature: temperature,
            stopSequences: stopSequences,
            tools: tools,
            toolChoice: toolChoice,
            metadata: metadata,
            meta: meta
        )
    }

    /// The first violation of the message rules for tools, or `nil`.
    ///
    /// The rules of the specification:
    /// - Tool uses are in assistant messages, tool results in user messages.
    /// - A message with tool results holds only tool results.
    /// - Each tool use in a message has a tool result in the next message,
    ///   which is a user message.
    /// - Each tool result answers a tool use in the message before it.
    ///
    /// Blocks of an unknown type are not counted: a later revision decides
    /// where they may appear.
    ///
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/sampling#message-content-constraints
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/sampling#message-roles
    func toolMessageProblem() -> String? {
        for (index, message) in messages.enumerated() {
            let blocks = message.content.blocks
            var uses: [String] = []
            var results: [String] = []
            var others = 0
            for block in blocks {
                switch block {
                case .toolUse(let use): uses.append(use.id)
                case .toolResult(let result): results.append(result.toolUseID)
                case .unknown: break
                default: others += 1
                }
            }
            if !uses.isEmpty, message.role != .assistant {
                return "messages[\(index)] has tool uses, which belong in an assistant message"
            }
            if !results.isEmpty {
                if message.role != .user {
                    return "messages[\(index)] has tool results, which belong in a user message"
                }
                if others > 0 || !uses.isEmpty {
                    return "messages[\(index)] has tool results and other content"
                }
                let answered = index > 0 ? Self.toolUseIDs(in: messages[index - 1]) : []
                if let unmatched = results.first(where: { !answered.contains($0) }) {
                    return "messages[\(index)] has a result for tool use \(unmatched), which is not in the message before it"
                }
            }
            guard !uses.isEmpty else { continue }
            guard index + 1 < messages.count else {
                return "messages[\(index)] has tool uses, and no message with their results follows it"
            }
            let next = messages[index + 1]
            let answers = Set(next.content.blocks.compactMap { block -> String? in
                if case .toolResult(let result) = block { return result.toolUseID }
                return nil
            })
            if next.role != .user || answers.isEmpty {
                return "messages[\(index + 1)] must be a user message with the results of the tool uses in messages[\(index)]"
            }
            if let unanswered = uses.first(where: { !answers.contains($0) }) {
                return "messages[\(index + 1)] has no result for tool use \(unanswered)"
            }
        }
        return nil
    }

    private static func toolUseIDs(in message: Sampling.Message) -> Set<String> {
        Set(message.content.blocks.compactMap { block -> String? in
            if case .toolUse(let use) = block { return use.id }
            return nil
        })
    }
}

extension CreateSamplingMessage.Parameters: MutableMetaParameters {}
