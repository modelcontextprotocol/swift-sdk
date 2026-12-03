import Foundation
import RegexBuilder

/// A `data:` URL (RFC 2397): bytes with their media type.
///
/// MCP carries binary content in typed fields (image and audio `data`, a resource's `blob`),
/// so the SDK never turns a string into a `DataURL` by itself: a `data:` URL in a tool
/// argument or in `structuredContent` is a ``Value/string(_:)``. Parse it with ``init(_:)``,
/// or declare a `DataURL` property in a `Codable` type, which decodes and validates the string:
///
/// ```swift
/// struct Arguments: Codable {
///     var image: DataURL
/// }
/// ```
///
/// ``init(_:)`` accepts `data:` in lowercase, then an optional media type `type/subtype`,
/// then an optional `;charset=<value>`, then an optional `;base64`, then `,` and the payload.
/// The type, the subtype and the charset value are RFC 2045 tokens: printable ASCII without
/// space or `()<>@,;:\"/[]?=`. So prose such as `data: 3 rows, 2 columns` is not a `data:`
/// URL, and neither is one with another parameter, such as `;name=`. The names `charset` and
/// `base64` are matched without regard to ASCII case. A base64 payload may contain ASCII whitespace
/// and lack its `=` padding, but not `%XX` escapes; any other payload must have a well-formed
/// `%XX` after every `%`.
///
/// The MIME type rules:
///
/// - ``mimeType`` is `text/plain` for an empty media type, including when only parameters
///   are given (such as `;charset=utf-8`, which becomes `text/plain;charset=utf-8`).
/// - `;charset=` is kept only for a `text/` type or an empty media type, as in
///   `text/plain;charset=utf-8`; for other types it is dropped.
/// - The type, the subtype and the parameter names are lowercase (ASCII only).
///   ``init(data:mimeType:)`` and the ``mimeType`` setter also remove ASCII whitespace at
///   either end of the media type, around each `;`, and around the first `=` of each
///   parameter, so `text/html; charset=utf-8` becomes `text/html;charset=utf-8`; ``init(_:)``
///   rejects whitespace in the URL header and normalizes case and the default `text/plain`
///   (see ``mimeType``).
///
/// A media type that this grammar can't carry, set with ``init(data:mimeType:)`` or
/// ``mimeType``, doesn't parse back from ``description``, or parses to another value: another
/// parameter, or a space inside the type, the subtype or the charset, makes ``init(_:)``
/// return `nil`, a charset on a type that is not `text/` is dropped, and a `,` ends the media
/// type early, so the rest of it is read as the payload and the bytes change. ``encode(to:)``
/// throws for such a value instead of writing it, so a `Codable` round trip never changes a
/// `DataURL`.
///
/// - SeeAlso: [RFC 2397](https://www.rfc-editor.org/rfc/rfc2397.html)
public struct DataURL: Hashable, Sendable {
    /// The media type of ``data``, such as `image/png` or `text/plain;charset=utf-8`.
    ///
    /// The type, the subtype and the parameter names are lowercase, as RFC 2045 §5.1 makes
    /// them case-insensitive; parameter values keep their case. ASCII whitespace (tab, line
    /// feed, form feed, carriage return and space) is removed at either end of the value,
    /// around each `;`, and around the first `=` of each parameter: RFC 2045 §5.1 allows
    /// whitespace between tokens, as in the common `text/html; charset=utf-8`, and the URL
    /// form of RFC 2397 §3 has none. An empty type part after that becomes `text/plain`,
    /// whether the whole value is empty or starts with a parameter such as `;charset=utf-8`.
    ///
    /// ``init(data:mimeType:)`` and this setter apply all of this normalization, including
    /// whitespace trimming; ``init(_:)`` rejects whitespace in the header and applies the
    /// case and `text/plain` normalization, so `TEXT/PLAIN` and `text/plain` are equal and
    /// hash the same.
    public var mimeType: String {
        get { normalizedMIMEType }
        set { normalizedMIMEType = Self.normalized(newValue) }
    }

    /// The bytes.
    public var data: Data

    private var normalizedMIMEType: String

    /// Creates a `data:` URL of `data` with the media type `mimeType`.
    ///
    /// `mimeType` is normalized as ``mimeType`` describes; an empty or whitespace-only type
    /// part becomes `text/plain` (so `""` becomes `text/plain` and `;charset=utf-8` becomes
    /// `text/plain;charset=utf-8`). For ``description`` to parse back to an equal value, pass
    /// `type/subtype` (or omit it for `text/plain`), optionally with `;charset=` for a `text/`
    /// type.
    ///
    /// - Parameters:
    ///   - data: The bytes.
    ///   - mimeType: The media type of the bytes, such as `image/png`.
    public init(data: Data, mimeType: String) {
        self.data = data
        self.normalizedMIMEType = Self.normalized(mimeType)
    }

    private static let asciiWhitespace = CharacterSet(charactersIn: "\t\n\u{0C}\r ")

    /// `mimeType` with a lowercase type, subtype and parameter names (ASCII only), without
    /// ASCII whitespace at either end, around each `;` or around the first `=` of each
    /// parameter, and with an empty type part replaced by `text/plain`.
    private static func normalized(_ mimeType: String) -> String {
        var parts = mimeType.split(separator: ";", omittingEmptySubsequences: false).map { trimmed($0) }
        parts[0] = parts[0].isEmpty ? "text/plain" : asciiLowercased(parts[0])
        for index in parts.indices.dropFirst() {
            guard let equals = parts[index].firstIndex(of: "=") else { continue }
            let name = asciiLowercased(trimmed(parts[index][..<equals]))
            parts[index] = name + "=" + trimmed(parts[index][equals...].dropFirst())
        }
        return parts.joined(separator: ";")
    }

    /// `string` with ASCII uppercase letters (`A`–`Z`) folded to lowercase (`a`–`z`).
    /// Non-ASCII scalars are preserved so characters such as `U+212A` (Kelvin sign) are not
    /// silently rewritten into RFC 2045 ASCII tokens.
    private static func asciiLowercased(_ string: String) -> String {
        String(
            decoding: string.utf8.map { byte in
                (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte &+ 32 : byte
            },
            as: UTF8.self)
    }

    /// `string` without leading and trailing ASCII whitespace (tab, line feed, form feed,
    /// carriage return and space).
    private static func trimmed(_ string: Substring) -> String {
        string.trimmingCharacters(in: asciiWhitespace)
    }
}

// MARK: - Parsing

extension DataURL: CustomStringConvertible {
    /// Parses a `data:` URL; `nil` when `description` is not one.
    ///
    /// The type's documentation gives the grammar and the MIME type rules.
    ///
    /// - Parameter description: The string to parse, such as `data:image/png;base64,iVBORw==`.
    public init?(_ description: String) {
        guard let match = description.wholeMatch(of: Self.regex) else { return nil }
        let (_, mediaType, charset, base64Marker, payload) = match.output
        // A base64 payload is read with the forgiving-base64 rules (whitespace, missing
        // padding), but, unlike the WHATWG Fetch `data:` URL processor, it is not
        // percent-decoded first: `data:;base64,aGk%3D` is not a `data:` URL here.
        let bytes = base64Marker != nil ? Data(lenientBase64Encoded: payload) : Self.percentDecoded(payload)
        guard let bytes else { return nil }
        var type = mediaType.isEmpty ? "text/plain" : String(mediaType)
        if let charset, !charset.isEmpty, Self.asciiLowercased(type).hasPrefix("text/") {
            type += ";charset=\(charset)"
        }
        self.init(data: bytes, mimeType: type)
    }

    /// The URL in base64 form, `data:<mimeType>;base64,<payload>`.
    ///
    /// It is not always the spelling that was parsed: the media type is normalized and the
    /// payload is always base64, so `data:TEXT/Plain,hi` is `data:text/plain;base64,aGk=`.
    /// The media type is written as it is, so one that the grammar can't carry doesn't parse
    /// back to this value (see the type's documentation).
    public var description: String {
        "data:\(mimeType);base64,\(data.base64EncodedString())"
    }

    /// The grammar of the type's documentation: the media type, the charset, the base64
    /// marker and the payload.
    ///
    /// `Regex` does not conform to `Sendable` because a pattern can capture non-`Sendable`
    /// transform closures. This pattern has no transform closures, and its bytecode is warmed
    /// once inside static initialization before concurrent read-only matching.
    private nonisolated(unsafe) static let regex: Regex<(Substring, Substring, Substring?, Substring?, Substring)> = {
        // A `token` character of RFC 2045 §5.1: printable US-ASCII without
        // space and `tspecials`.
        let mediaTypeTokenCharacter = CharacterClass(
            .anyOf("!#$%&'*+-.^_`{|}~"), "a"..."z", "A"..."Z", "0"..."9")
        let compiled: Regex<(Substring, Substring, Substring?, Substring?, Substring)> = Regex {
            "data:"
            // RFC 2397 §3: `[ type "/" subtype ]`, so prose such as
            // `data: 3 rows, 2 columns` is not a data URL.
            Capture {
                Optionally {
                    OneOrMore(mediaTypeTokenCharacter)
                    "/"
                    OneOrMore(mediaTypeTokenCharacter)
                }
            }
            // RFC 2045 §5.1: parameter names are case-insensitive (ASCII only).
            Optionally {
                #/;[cC][hH][aA][rR][sS][eE][tT]=/#
                Capture {
                    OneOrMore(mediaTypeTokenCharacter)
                }
            }
            Optionally {
                Capture { #/;[bB][aA][sS][eE]64/# }
            }
            ","
            Capture {
                ZeroOrMore { .any }
            }
        }.matchingSemantics(.unicodeScalar)
        _ = "data:,".wholeMatch(of: compiled)
        return compiled
    }()

    /// Decodes `%XX` escapes directly into bytes, so any byte value is accepted.
    ///
    /// - Parameter string: The percent-encoded string.
    /// - Returns: The decoded bytes, or `nil` if an escape is malformed.
    private static func percentDecoded(_ string: Substring) -> Data? {
        var bytes = Data(capacity: string.utf8.count)
        var iterator = string.utf8.makeIterator()
        while let byte = iterator.next() {
            guard byte == UInt8(ascii: "%") else {
                bytes.append(byte)
                continue
            }
            guard let high = iterator.next().flatMap(hexValue),
                let low = iterator.next().flatMap(hexValue)
            else { return nil }
            bytes.append(high << 4 | low)
        }
        return bytes
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}

// MARK: - Codable

extension DataURL: Codable {
    /// Decodes a `data:` URL from a JSON string.
    ///
    /// - Throws: `DecodingError.typeMismatch` when the value is not a string, and
    ///   `DecodingError.dataCorrupted` when the string is not a `data:` URL.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let url = DataURL(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "The string is not a data: URL")
        }
        self = url
    }

    /// Encodes the URL as a JSON string, its ``description``.
    ///
    /// - Throws: `EncodingError.invalidValue` when ``init(_:)`` can't read the media type
    ///   back from ``description`` (see the type's documentation), so that decoding never
    ///   gives another value. The error holds the media type, not the bytes.
    public func encode(to encoder: any Encoder) throws {
        guard DataURL("data:\(mimeType);base64,")?.mimeType == mimeType else {
            throw EncodingError.invalidValue(
                mimeType,
                .init(
                    codingPath: encoder.codingPath,
                    debugDescription: "The media type can't be written in a data: URL that reads back as it"))
        }
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

// MARK: - Deprecated Data helpers

extension Data {
    /// Returns whether `string` is a valid `data:` URL (RFC 2397).
    ///
    /// - Parameter string: The string to check.
    /// - Returns: `true` if `string` parses as a ``DataURL``, otherwise `false`.
    /// - SeeAlso: ``DataURL``
    @available(*, deprecated, message: "Use DataURL(_:) != nil instead")
    public static func isDataURL(string: String) -> Bool {
        DataURL(string) != nil
    }

    /// Parses a `data:` URL string into its normalized MIME type and decoded bytes.
    ///
    /// - Parameter string: The `data:` URL string to parse.
    /// - Returns: A tuple of the normalized MIME type and decoded bytes, or `nil` if `string`
    ///   is not a valid `data:` URL.
    /// - SeeAlso: ``DataURL``
    @available(*, deprecated, message: "Use DataURL(_:) instead")
    public static func parseDataURL(_ string: String) -> (mimeType: String, data: Data)? {
        guard let url = DataURL(string) else { return nil }
        return (mimeType: url.mimeType, data: url.data)
    }

    /// Encodes the bytes as a base64 `data:` URL string with an optional MIME type.
    ///
    /// - Parameter mimeType: The MIME type of the bytes; defaults to `text/plain` when `nil`.
    /// - Returns: A `data:` URL string representation of the bytes.
    /// - SeeAlso: ``DataURL``
    @available(*, deprecated, message: "Use DataURL(data:mimeType:).description instead")
    public func dataURLEncoded(mimeType: String? = nil) -> String {
        DataURL(data: self, mimeType: mimeType ?? "text/plain").description
    }
}
