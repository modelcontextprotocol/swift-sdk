import Foundation

// Binary payloads (image and audio `data`, a resource's `blob`) are base64 strings
// (`@format byte` in the schema). Every one is read and written through this file:
// decoding is lenient, encoding is strict.

extension Data {
    /// Creates data by decoding `string` as standard base64 (RFC 4648 §4), the way the
    /// WHATWG forgiving-base64 decode (`atob`) does.
    ///
    /// ASCII whitespace is skipped (RFC 2045 §6.8 decoders ignore line breaks, and
    /// Python's `base64.encodebytes` wraps at 76 columns). Trailing `=` padding may be
    /// omitted completely (restored for a 2- or 3-symbol final quantum), or present in
    /// canonical 4-character groups with at most two `=` characters (`XX==` or `XXX=`).
    /// Partial padding (such as `"YQ="`), more than two trailing `=`, `=` before the end,
    /// or any character outside the standard alphabet (including URL-safe `-` and `_`)
    /// fails (RFC 4648 §3.3).
    ///
    /// The grammar is checked here, and Foundation only sees canonical padded input,
    /// because its decoders differ between Darwin and Linux on the rest: `"===="` is one
    /// zero byte on Darwin and empty on Linux, and `.ignoreUnknownCharacters` reads
    /// `"YQ==YQ=="` as one byte on Darwin and fails on Linux. Here both fail everywhere.
    ///
    /// - Parameter string: The base64 text, such as a `blob` or an image's `data`.
    /// - Returns: `nil` when `string` is not base64.
    init?(lenientBase64Encoded string: some StringProtocol) {
        var symbols = Data()
        symbols.reserveCapacity(string.utf8.count + 2)
        for byte in string.utf8 {
            switch byte {
            case 0x09, 0x0A, 0x0C, 0x0D, 0x20: continue  // ASCII whitespace (WHATWG Infra)
            default: symbols.append(byte)
            }
        }
        if symbols.count % 4 == 0 {
            if symbols.last == UInt8(ascii: "=") { symbols.removeLast() }
            if symbols.last == UInt8(ascii: "=") { symbols.removeLast() }
        }
        guard symbols.count % 4 != 1, symbols.allSatisfy(Self.isBase64Symbol) else { return nil }
        symbols.append(contentsOf: repeatElement(UInt8(ascii: "="), count: (4 - symbols.count % 4) % 4))
        guard let data = Data(base64Encoded: symbols) else { return nil }
        self = data
    }

    /// Whether `byte` is a character of the standard base64 alphabet (RFC 4648 §4), not `=`.
    private static func isBase64Symbol(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "+"), UInt8(ascii: "/"):
            return true
        default:
            return false
        }
    }
}

extension KeyedDecodingContainerProtocol {
    /// Decodes the base64 string at `key` leniently; see `Data(lenientBase64Encoded:)`.
    ///
    /// - Throws: `DecodingError.dataCorrupted` when the string is not base64, and the
    ///   errors of `decode(String.self, forKey:)` otherwise. The error names the key,
    ///   never the payload, which can be large or sensitive.
    func decodeBase64(forKey key: Key) throws -> Data {
        guard let data = Data(lenientBase64Encoded: try decode(String.self, forKey: key)) else {
            throw DecodingError.dataCorruptedError(
                forKey: key, in: self, debugDescription: "\(key.stringValue) is not base64")
        }
        return data
    }

    /// Decodes the base64 string at `key` like `decodeBase64(forKey:)`; `nil` when the
    /// key is absent or `null`.
    ///
    /// - Throws: The errors of `decodeBase64(forKey:)`, and those of `decodeNil(forKey:)`.
    func decodeBase64IfPresent(forKey key: Key) throws -> Data? {
        guard contains(key), try !decodeNil(forKey: key) else { return nil }
        return try decodeBase64(forKey: key)
    }
}

extension KeyedEncodingContainerProtocol {
    /// Encodes `data` as standard padded base64 (RFC 4648 §4), without line breaks.
    ///
    /// - Throws: The errors of `encode(_:forKey:)`, such as `EncodingError.invalidValue`.
    mutating func encodeBase64(_ data: Data, forKey key: Key) throws {
        try encode(data.base64EncodedString(), forKey: key)
    }
}
