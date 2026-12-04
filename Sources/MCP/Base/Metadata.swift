import Foundation

/// Metadata of a request, notification, result or object (`_meta`).
///
/// The `_meta` object carries protocol metadata such as `progressToken` alongside
/// application- or vendor-defined keys. Custom keys use reverse-DNS prefixes; keys
/// with a prefix ending in `modelcontextprotocol` or `mcp` (such as
/// `io.modelcontextprotocol/...`) are reserved by the specification.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/index#_meta
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic#_meta
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/progress
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/progress
public struct Metadata: Hashable, Codable, Sendable, ExpressibleByDictionaryLiteral {
    /// The underlying fields dictionary.
    public var fields: [String: Value]

    /// Accesses the field for `key`, or `nil` when it is absent.
    ///
    /// - Parameter key: The metadata key to read or write.
    public subscript(_ key: String) -> Value? {
        get { fields[key] }
        set { fields[key] = newValue }
    }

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

    /// Creates empty metadata.
    public init() {
        self.fields = [:]
    }

    /// Creates metadata with an optional progress token and fields.
    ///
    /// - Parameters:
    ///   - progressToken: Optional progress token for receiving progress notifications.
    ///     If specified, the caller is requesting out-of-band progress notifications for this request.
    ///   - fields: Optional dictionary of additional metadata fields.
    ///     These fields will be included in the `_meta` object alongside the progress token.
    public init(progressToken: ProgressToken? = nil, fields: [String: Value] = [:]) {
        self.fields = fields
        if let progressToken {
            self.progressToken = progressToken
        }
    }

    /// Creates metadata from a dictionary literal of key-value pairs.
    ///
    /// - Parameter elements: The key-value pairs to store in ``fields``.
    public init(dictionaryLiteral elements: (String, Value)...) {
        var fields: [String: Value] = [:]
        fields.reserveCapacity(elements.count)
        for (key, value) in elements {
            fields[key] = value
        }
        self.fields = fields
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
