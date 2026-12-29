import Foundation

/// Types supporting the MCP elicitation flow.
///
/// Servers use elicitation to collect structured input from users via the client.
/// The schema subset mirrors the 2025-11-25 revision of the specification.
public enum Elicitation {
    /// Schema describing the expected response content.
    public struct RequestedSchema: Hashable, Codable, Sendable {
        /// Supported top-level schema types. Currently `"object"`.
        ///
        /// Open to new types in minor releases; a `switch` needs a `default`. A type
        /// the SDK does not know decodes as itself.
        public struct SchemaType: RawRepresentable, Hashable, Codable, Sendable,
            CustomStringConvertible, ExpressibleByStringLiteral
        {
            /// The JSON Schema type string.
            public let rawValue: String

            /// Creates a schema type from its raw JSON Schema string.
            ///
            /// - Parameter rawValue: The JSON Schema type string.
            public init(rawValue: String) {
                self.rawValue = rawValue
            }

            /// Creates a schema type from a string literal.
            ///
            /// - Parameter value: The JSON Schema type string.
            public init(stringLiteral value: String) {
                self.rawValue = value
            }

            /// The JSON Schema type string.
            public var description: String { rawValue }

            /// A JSON object whose properties are the requested fields.
            public static let object: SchemaType = "object"
        }

        /// Schema title presented to users.
        public var title: String?
        /// Schema description providing additional guidance.
        public var description: String?
        /// Raw JSON Schema fragments describing the requested fields.
        public var properties: [String: Value]
        /// List of required field keys.
        public var requiredProperties: [String]?

        /// Renamed to ``requiredProperties``.
        @available(*, unavailable, renamed: "requiredProperties")
        public var required: [String]? {
            get { fatalError() }
            set { fatalError() }
        }

        /// Top-level schema type. Defaults to `object`.
        public var type: SchemaType

        /// Creates a requested schema.
        ///
        /// - Parameters:
        ///   - title: An optional title presented to users.
        ///   - description: An optional description providing additional guidance.
        ///   - properties: Raw JSON Schema fragments describing the requested fields.
        ///   - requiredProperties: The keys of required fields, if any.
        ///   - type: The top-level schema type; defaults to ``SchemaType/object``.
        public init(
            title: String? = nil,
            description: String? = nil,
            properties: [String: Value] = [:],
            requiredProperties: [String]? = nil,
            type: SchemaType = .object
        ) {
            self.title = title
            self.description = description
            self.properties = properties
            self.requiredProperties = requiredProperties
            self.type = type
        }

        /// Replaced by ``init(title:description:properties:requiredProperties:type:)``.
        @available(*, unavailable, renamed: "init(title:description:properties:requiredProperties:type:)")
        public init(
            title: String? = nil,
            description: String? = nil,
            properties: [String: Value] = [:],
            required: [String]? = nil,
            type: SchemaType = .object
        ) {
            fatalError()
        }

        /// The default values declared on ``properties`` (SEP-1034).
        ///
        /// Extracts each property's `"default"` entry from its JSON Schema fragment,
        /// omitting fields without a `"default"`, non-object schema fragments, and
        /// defaults that are not valid elicitation content values (`string`, `number`,
        /// `boolean`, or an array of `string`s).
        ///
        /// The SDK does not automatically fill in answers for an elicitation handler;
        /// pass these defaults as initial values in your form UI or merge them with
        /// user-provided entries in ``CreateElicitation/Result/content``.
        ///
        /// - Complexity: O(*n*), where *n* is the number of entries in ``properties``.
        /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation#requested-schema
        public var defaultValues: [String: Value] {
            var defaults: [String: Value] = [:]
            for (name, field) in properties {
                guard let value = field.objectValue?["default"] else { continue }
                switch value {
                case .bool, .int, .double, .string:
                    defaults[name] = value
                case .array(let items) where items.allSatisfy({ $0.stringValue != nil }):
                    defaults[name] = value
                case .null, .object, .array:
                    break
                }
            }
            return defaults
        }

        private enum CodingKeys: String, CodingKey {
            case title, description, properties
            case requiredProperties = "required"
            case type
        }
    }

    /// Renamed to ``RequestedSchema``.
    @available(*, unavailable, renamed: "RequestedSchema")
    public typealias RequestSchema = RequestedSchema

    /// Elicitation mode indicating how user input is collected.
    ///
    /// New modes can appear in a later revision, so a `switch` needs a `default`. A mode the
    /// SDK does not know decodes as itself.
    public struct Mode: RawRepresentable, Hashable, Codable, Sendable,
        CustomStringConvertible, ExpressibleByStringLiteral
    {
        public let rawValue: String

        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        /// Creates an elicitation mode from a string literal.
        public init(stringLiteral value: String) {
            self.rawValue = value
        }

        public var description: String { rawValue }

        /// Form-based elicitation (client displays UI)
        public static let form: Mode = "form"
        /// URL-based elicitation (client opens external URL)
        public static let url: Mode = "url"
    }
}

/// To request information from a user, servers send an `elicitation/create` request.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/client/elicitation
public enum CreateElicitation: Method {
    public static let name = "elicitation/create"

    /// No other case is added in 1.x: a kind from a later revision is ``unknown(mode:_:)``.
    public enum Parameters: Hashable, Sendable {
        /// Form-based elicitation parameters
        case form(Form)
        /// URL-based elicitation parameters
        case url(URLMode)
        /// A mode the SDK does not know, from a later revision: the mode and the
        /// whole `params` as received.
        /// It encodes back to the same JSON value, except that a number is read
        /// as an `Int` or a `Double`, so one outside their range or precision is
        /// rounded. The bytes can differ: key order, whitespace, string escapes
        /// and number formatting may change.
        case unknown(mode: Elicitation.Mode, Value)

        /// Creates form-based elicitation parameters.
        ///
        /// - Parameters:
        ///   - message: The message displayed to the user describing the request.
        ///   - includesMode: Whether to include `"mode": "form"` on the wire. Defaults to `false` (omits `mode` for 2025-06-18 compatibility).
        ///   - requestedSchema: The schema describing the expected response content.
        ///   - meta: Optional request metadata.
        /// - Returns: Form-mode ``CreateElicitation/Parameters``.
        public static func form(
            message: String,
            includesMode: Bool = false,
            requestedSchema: Elicitation.RequestedSchema = .init(),
            meta: Metadata? = nil
        ) -> Parameters {
            .form(Form(message: message, includesMode: includesMode, requestedSchema: requestedSchema, meta: meta))
        }

        /// Creates URL-based elicitation parameters.
        ///
        /// - Parameters:
        ///   - message: The message displayed to the user describing the request.
        ///   - url: The URL for the user to visit.
        ///   - elicitationID: The unique identifier for this elicitation (2025-11-25).
        ///     `""` leaves `elicitationId` out of the
        ///     request, as 2026-07-28 requires; an empty ID is left out at every
        ///     protocol version.
        ///   - meta: Optional request metadata.
        /// - Returns: URL-mode ``CreateElicitation/Parameters``.
        /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation
        /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/client/elicitation
        public static func url(
            message: String,
            url: String,
            elicitationID: String,
            meta: Metadata? = nil
        ) -> Parameters {
            .url(URLMode(message: message, url: url, elicitationID: elicitationID, meta: meta))
        }

        /// Request metadata carried by elicitation parameters.
        ///
        /// For `.unknown`, reads and updates the `_meta` object on the underlying
        /// JSON object payload.
        public var meta: Metadata? {
            get {
                switch self {
                case .form(let form): return form.meta
                case .url(let url): return url.meta
                case .unknown(_, .object(let fields)):
                    if case .object(let metaFields) = fields["_meta"] {
                        return Metadata(fields: metaFields)
                    }
                    return nil
                case .unknown:
                    return nil
                }
            }
            set {
                switch self {
                case .form(var form):
                    form.meta = newValue
                    self = .form(form)
                case .url(var url):
                    url.meta = newValue
                    self = .url(url)
                case .unknown(let mode, let value):
                    if let newValue {
                        var fields = value.objectValue ?? [:]
                        fields["_meta"] = .object(newValue.fields)
                        self = .unknown(mode: mode, .object(fields))
                    } else if case .object(var fields) = value {
                        fields.removeValue(forKey: "_meta")
                        self = .unknown(mode: mode, .object(fields))
                    }
                }
            }
        }

        /// Parameters for form-based elicitation
        public struct Form: Hashable, Codable, Sendable {
            /// Message displayed to the user describing the request
            public var message: String
            /// Elicitation mode: `.form`, or `nil` when omitted on the wire (defaults to form).
            public let mode: Elicitation.Mode?
            /// Schema describing the expected response content (required per spec)
            public var requestedSchema: Elicitation.RequestedSchema
            /// Optional metadata
            public var meta: Metadata?

            /// Renamed to ``meta``.
            @available(*, unavailable, renamed: "meta")
            public var _meta: Metadata? {
                get { fatalError() }
                set { fatalError() }
            }

            /// Creates form elicitation parameters.
            ///
            /// By default `mode` is `nil`, omitting `"mode"` from the wire for
            /// 2025-06-18 compatibility (receivers read an omitted `mode` as `form`).
            /// Pass `includesMode: true` to emit `"mode": "form"`.
            ///
            /// - Parameters:
            ///   - message: The message displayed to the user describing the request.
            ///   - includesMode: Whether to emit `"mode": "form"` on the wire.
            ///   - requestedSchema: The schema describing the expected response content.
            ///   - meta: Optional request metadata.
            public init(
                message: String,
                includesMode: Bool = false,
                requestedSchema: Elicitation.RequestedSchema = .init(),
                meta: Metadata? = nil
            ) {
                self.message = message
                self.mode = includesMode ? .form : nil
                self.requestedSchema = requestedSchema
                self.meta = meta
            }

            /// Unavailable; ``Form/mode`` is always `.form` or omitted (`nil`).
            @available(
                *, unavailable,
                message: "Form mode is always 'form' or omitted; pass includesMode: true to emit \"mode\": \"form\", and rename _meta: to meta:."
            )
            public init(
                message: String,
                mode: Elicitation.Mode?,
                requestedSchema: Elicitation.RequestedSchema = .init(),
                _meta: Metadata? = nil
            ) {
                fatalError()
            }

            /// Decodes form elicitation parameters, rejecting any `mode` other than `"form"`.
            ///
            /// - Parameter decoder: The decoder to read data from.
            /// - Throws: `DecodingError` if required fields are missing or `mode` is present and not `"form"`.
            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                let decodedMode = try container.decodeIfPresent(Elicitation.Mode.self, forKey: .mode)
                if let decodedMode, decodedMode != .form {
                    throw DecodingError.dataCorruptedError(
                        forKey: .mode,
                        in: container,
                        debugDescription: "Expected elicitation mode 'form' or omitted, got '\(decodedMode.rawValue)'"
                    )
                }
                self.mode = decodedMode
                self.message = try container.decode(String.self, forKey: .message)
                self.requestedSchema = try container.decode(
                    Elicitation.RequestedSchema.self, forKey: .requestedSchema)
                self.meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            }

            private enum CodingKeys: String, CodingKey {
                case message, mode, requestedSchema
                case meta = "_meta"
            }
        }

        /// Renamed to ``Form``.
        @available(*, unavailable, renamed: "Form")
        public typealias FormParameters = Form

        /// Parameters for URL-based elicitation
        ///
        /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation
        /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/client/elicitation
        public struct URLMode: Hashable, Codable, Sendable {
            /// Message displayed to the user describing the request
            public var message: String
            /// Elicitation mode (always "url")
            public let mode: Elicitation.Mode
            /// URL for the user to visit
            public var url: String
            /// Unique identifier for this elicitation.
            ///
            /// Required by 2025-11-25. 2026-07-28 removed it from URL-mode
            /// requests, so a request without one decodes with an empty string,
            /// and an empty string is left out when encoding.
            public var elicitationID: String

            /// Renamed to ``elicitationID``.
            @available(*, unavailable, renamed: "elicitationID")
            public var elicitationId: String {
                get { fatalError() }
                set { fatalError() }
            }

            /// Optional metadata
            public var meta: Metadata?

            /// Renamed to ``meta``.
            @available(*, unavailable, renamed: "meta")
            public var _meta: Metadata? {
                get { fatalError() }
                set { fatalError() }
            }

            /// Creates URL elicitation parameters, with `mode` set to `url`.
            ///
            /// - Parameters:
            ///   - message: The message displayed to the user describing the request.
            ///   - url: The URL for the user to visit.
            ///   - elicitationID: The unique identifier for this elicitation (2025-11-25).
            ///     `""` leaves `elicitationId` out of the request, as 2026-07-28
            ///     requires; an empty ID is left out at every protocol version.
            ///   - meta: Optional request metadata.
            public init(
                message: String,
                url: String,
                elicitationID: String,
                meta: Metadata? = nil
            ) {
                self.message = message
                self.mode = .url
                self.url = url
                self.elicitationID = elicitationID
                self.meta = meta
            }

            /// Replaced by ``init(message:url:elicitationID:meta:)``.
            @available(*, unavailable, renamed: "init(message:url:elicitationID:meta:)")
            public init(
                message: String,
                url: String,
                elicitationId: String,
                _meta: Metadata? = nil
            ) {
                fatalError()
            }

            private enum CodingKeys: String, CodingKey {
                case message, mode, url
                case elicitationID = "elicitationId"
                case meta = "_meta"
            }

            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                let decodedMode = try container.decode(Elicitation.Mode.self, forKey: .mode)
                guard decodedMode == .url else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .mode,
                        in: container,
                        debugDescription: "Expected mode 'url', got '\(decodedMode.rawValue)'"
                    )
                }
                self.mode = .url
                self.message = try container.decode(String.self, forKey: .message)
                self.url = try container.decode(String.self, forKey: .url)
                self.elicitationID =
                    try container.decodeIfPresent(String.self, forKey: .elicitationID) ?? ""
                self.meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            }

            public func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(message, forKey: .message)
                try container.encode(mode, forKey: .mode)
                try container.encode(url, forKey: .url)
                if !elicitationID.isEmpty {
                    try container.encode(elicitationID, forKey: .elicitationID)
                }
                try container.encodeIfPresent(meta, forKey: .meta)
            }
        }

        /// Renamed to ``URLMode``.
        @available(*, unavailable, renamed: "URLMode")
        public typealias URLParameters = URLMode
    }

    /// The result of `elicitation/create`.
    public struct Result: Hashable, Codable, Sendable {
        /// Indicates how the user responded to the request.
        ///
        /// Open to new actions in minor releases; a `switch` needs a `default`. An action
        /// the SDK does not know decodes as itself.
        public struct Action: RawRepresentable, Hashable, Codable, Sendable,
            CustomStringConvertible, ExpressibleByStringLiteral
        {
            /// The wire action string.
            public let rawValue: String

            /// Creates an action from its wire string.
            ///
            /// - Parameter rawValue: The wire action string.
            public init(rawValue: String) {
                self.rawValue = rawValue
            }

            /// Creates an action from a string literal.
            ///
            /// - Parameter value: The wire action string.
            public init(stringLiteral value: String) {
                self.rawValue = value
            }

            /// The wire action string.
            public var description: String { rawValue }

            /// The user accepted the request: for a form, with the requested content.
            public static let accept: Action = "accept"
            /// The user explicitly declined the request.
            public static let decline: Action = "decline"
            /// The user dismissed the request without choosing.
            public static let cancel: Action = "cancel"
        }

        /// Selected action.
        public var action: Action
        /// Submitted content when action is `.accept`.
        public var content: [String: Value]?
        /// Optional metadata about this result
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// Creates an elicitation result.
        ///
        /// - Parameters:
        ///   - action: How the user responded to the request.
        ///   - content: The submitted content when `action` is ``Action/accept``.
        ///   - meta: Optional metadata about this result.
        public init(
            action: Action,
            content: [String: Value]? = nil,
            meta: Metadata? = nil
        ) {
            self.action = action
            self.content = content
            self.meta = meta
        }

        /// An accepted elicitation result with no content (for example, accepting a URL-mode request).
        public static let accept = Result(action: .accept)

        /// Creates an accepted elicitation result with optional form content and metadata.
        ///
        /// - Parameters:
        ///   - content: Submitted form values, or `nil` for URL-mode requests.
        ///   - meta: Optional metadata about this result.
        /// - Returns: An elicitation result with ``Action/accept``.
        public static func accept(_ content: [String: Value]? = nil, meta: Metadata? = nil) -> Result {
            Result(action: .accept, content: content, meta: meta)
        }

        /// A declined elicitation result.
        public static let decline = Result(action: .decline)

        /// Creates a declined elicitation result with optional metadata.
        ///
        /// - Parameter meta: Optional metadata about this result.
        /// - Returns: An elicitation result with ``Action/decline``.
        public static func decline(meta: Metadata?) -> Result {
            Result(action: .decline, meta: meta)
        }

        /// A cancelled elicitation result.
        public static let cancel = Result(action: .cancel)

        /// Creates a cancelled elicitation result with optional metadata.
        ///
        /// - Parameter meta: Optional metadata about this result.
        /// - Returns: An elicitation result with ``Action/cancel``.
        public static func cancel(meta: Metadata?) -> Result {
            Result(action: .cancel, meta: meta)
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case action, content
            case meta = "_meta"
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(action, forKey: .action)
            try container.encodeIfPresent(content, forKey: .content)
            try container.encodeIfPresent(meta, forKey: .meta)
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            action = try container.decode(Action.self, forKey: .action)
            content = try container.decodeIfPresent([String: Value].self, forKey: .content)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
        }
    }
}

// MARK: - Codable

extension CreateElicitation.Parameters: Codable {
    private enum CodingKeys: String, CodingKey {
        case mode, message, requestedSchema, url
        case elicitationID = "elicitationId"
        case meta = "_meta"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        // Read mode field (may be missing for backward compatibility)
        let mode = try container.decodeIfPresent(Elicitation.Mode.self, forKey: .mode)

        // Discriminate based on mode
        if let mode, mode != .url, mode != .form {
            self = .unknown(mode: mode, try UnknownBlock.decode(from: decoder))
        } else if mode == .url {
            self = .url(try URLMode(from: decoder))
        } else {
            self = .form(try Form(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .unknown(let mode, let params):
            try UnknownBlock.encode(params, kind: mode.rawValue, key: "mode", to: encoder)
        case .url(let params):
            try params.encode(to: encoder)
        case .form(let params):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(params.message, forKey: .message)
            try container.encodeIfPresent(params.mode, forKey: .mode)
            try container.encodeIfPresent(params.requestedSchema, forKey: .requestedSchema)
            try container.encodeIfPresent(params.meta, forKey: .meta)
        }
    }
}

extension CreateElicitation.Parameters: MutableMetaParameters {}

/// Notification sent when a URL-based elicitation is complete
public enum ElicitationCompleteNotification: Notification {
    public static let name = "notifications/elicitation/complete"

    /// The parameters of `notifications/elicitation/complete`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The elicitation ID that was completed
        public var elicitationID: String

        /// Renamed to ``elicitationID``.
        @available(*, unavailable, renamed: "elicitationID")
        public var elicitationId: String {
            get { fatalError() }
            set { fatalError() }
        }

        /// Creates the parameters for a completed elicitation.
        ///
        /// - Parameter elicitationID: The identifier of the completed elicitation.
        public init(elicitationID: String) {
            self.elicitationID = elicitationID
        }

        /// Replaced by ``init(elicitationID:)``.
        @available(*, unavailable, renamed: "init(elicitationID:)")
        public init(elicitationId: String) {
            fatalError()
        }

        private enum CodingKeys: String, CodingKey {
            case elicitationID = "elicitationId"
        }
    }

    /// Creates a `notifications/elicitation/complete` notification message.
    ///
    /// - Parameters:
    ///   - elicitationID: The identifier of the completed elicitation.
    ///   - meta: Optional notification-level metadata, sent as `params._meta`.
    /// - Returns: A notification message ready to pass to ``Server/notify(_:)``.
    public static func message(
        elicitationID: String,
        meta: Metadata? = nil
    ) -> Message<ElicitationCompleteNotification> {
        message(Parameters(elicitationID: elicitationID), meta: meta)
    }
}
