import Foundation

/// Progress notifications are used to report progress on long-running operations.
///
/// The sender (either client or server) that issued the original request may
/// include a progress token in the request's `_meta` field. If the receiver
/// supports progress reporting, it can send progress notifications
/// containing that token to indicate how the operation is proceeding. At
/// 2026-07-28, which has no server-to-client requests, only the server sends
/// them, for requests the client issued.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/progress
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/progress
public enum ProgressNotification: Notification {
    public static let name: String = "notifications/progress"

    /// The parameters of `notifications/progress`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The progress token from the original request.
        ///
        /// This is used to associate the progress notification with its
        /// originating request.
        public let progressToken: ProgressToken

        /// The current progress value.
        ///
        /// This should increase monotonically as the operation proceeds.
        /// It represents the amount of work completed so far.
        public let progress: Double

        /// The total expected progress value, if known.
        ///
        /// When provided, `progress / total` can be used to calculate
        /// a percentage completion.
        public let total: Double?

        /// An optional human-readable message describing the current progress.
        public let message: String?

        /// Creates progress parameters.
        public init(
            progressToken: ProgressToken,
            progress: Double,
            total: Double? = nil,
            message: String? = nil
        ) {
            self.progressToken = progressToken
            self.progress = progress
            self.total = total
            self.message = message
        }
    }
}

/// A token used to associate progress notifications with their originating request.
///
/// Progress tokens can be either strings or integers, chosen by the sender
/// of the request, and MUST be unique across all active requests; the
/// receiver sends them back unchanged. Two tokens are the same token when
/// their JSON values are: `.string("1")` and `.number(1)` differ, and so do
/// two strings with different Unicode scalars. Equality and hashing compare
/// a string's scalars exactly, as ``ID`` does, unlike Swift `String`
/// equality, which treats canonically equivalent spellings such as
/// `"\u{E9}"` and `"e\u{301}"` as equal.
///
/// Frozen: no case is added in 1.x (a progress token is a string or an integer).
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/progress
public enum ProgressToken: Hashable, Codable, Sendable {
    /// A string token.
    case string(String)
    /// An integer token.
    case number(Int)

    /// Renamed to ``number(_:)``.
    @available(*, unavailable, renamed: "number")
    public static func integer(_ value: Int) -> ProgressToken { fatalError() }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let intValue = try? container.decode(Int.self) {
            self = .number(intValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Progress token must be a string or integer"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        }
    }

    /// Creates a random progress token using UUID.
    public static var random: ProgressToken {
        .string(UUID().uuidString)
    }

    /// Replaced by ``random``.
    @available(*, unavailable, message: "Use ProgressToken.random")
    public static func unique() -> ProgressToken { fatalError() }

    /// Returns whether two tokens are the same token: integers that are
    /// equal, or strings with the same Unicode scalars.
    ///
    /// - Complexity: O(*n*), where *n* is the length of the strings in UTF-8.
    public static func == (lhs: ProgressToken, rhs: ProgressToken) -> Bool {
        switch (lhs, rhs) {
        case (.number(let lhs), .number(let rhs)):
            return lhs == rhs
        case (.string(let lhs), .string(let rhs)):
            return lhs.isExactly(rhs)
        case (.number, .string), (.string, .number):
            return false
        }
    }

    /// Hashes the case and the integer, or the string's UTF-8 bytes, so
    /// tokens that are equal hash alike.
    public func hash(into hasher: inout Hasher) {
        switch self {
        case .number(let integer):
            hasher.combine(0)
            hasher.combine(integer)
        case .string(let string):
            hasher.combine(1)
            string.hashExactly(into: &hasher)
        }
    }
}

/// Metadata that can be included in request parameters.
///
/// This structure represents the `_meta` field in MCP request parameters,
/// which can contain a progress token for receiving progress notifications.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/progress
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/progress
public struct Metadata: Hashable, Codable, Sendable {
    /// The field for `key`, or `nil` when it is absent.
    public subscript(_ key: String) -> Value? {
        fields[key]
    }

    /// The underlying fields dictionary.
    public var fields: [String: Value]

    /// The progress token for receiving progress notifications.
    ///
    /// If specified, the caller is requesting out-of-band progress notifications
    /// for this request. The value of this parameter is an opaque token that will
    /// be attached to any subsequent notifications. The receiver is not obligated
    /// to provide these notifications.
    public var progressToken: ProgressToken? {
        get {
            guard let value = fields["progressToken"] else { return nil }
            if let stringValue = value.stringValue {
                return .string(stringValue)
            } else if let intValue = value.intValue {
                return .number(intValue)
            }
            return nil
        }
        set {
            if let token = newValue {
                switch token {
                case .string(let s):
                    fields["progressToken"] = .string(s)
                case .number(let i):
                    fields["progressToken"] = .int(i)
                }
            } else {
                fields.removeValue(forKey: "progressToken")
            }
        }
    }

    /// Creates request metadata.
    ///
    /// - Parameters:
    ///   - progressToken: Optional progress token for receiving progress notifications.
    ///     If specified, the caller is requesting out-of-band progress notifications for this request.
    ///   - fields: Optional dictionary of additional metadata fields.
    ///     These fields will be included in the `_meta` object alongside the progress token.
    public init(progressToken: ProgressToken? = nil, fields: [String: Value] = [:]) {
        self.fields = fields
        self.progressToken = progressToken
    }

    /// Renamed to ``init(progressToken:fields:)``.
    @available(*, unavailable, renamed: "init(progressToken:fields:)")
    public init(progressToken: ProgressToken? = nil, additionalFields: [String: Value] = [:]) { fatalError() }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.fields = try container.decode([String: Value].self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(fields)
    }
}
