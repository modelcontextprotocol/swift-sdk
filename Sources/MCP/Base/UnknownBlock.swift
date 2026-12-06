import Foundation

/// The coding of blocks and requests whose kind the SDK does not know: the
/// whole JSON object, kept as received.
enum UnknownBlock {
    /// The whole JSON object `decoder` holds, kept as a `Value`.
    ///
    /// It encodes back to the same JSON, strings exactly as sent, except that
    /// a number is read as an `Int` or a `Double`, so one outside their range
    /// or precision can change value, not only spelling. The bytes can
    /// differ: key order, whitespace, string escapes and number formatting
    /// (`1.0` is written `1`).
    static func decode(from decoder: any Decoder) throws -> Value {
        try Value(from: decoder)
    }

    /// Encodes `value` with its kind under `key` (`type` for content blocks).
    static func encode(_ value: Value, kind: String, key: String = "type", to encoder: any Encoder) throws {
        var object = value.objectValue ?? [:]
        object[key] = .string(kind)
        try Value.object(object).encode(to: encoder)
    }
}
