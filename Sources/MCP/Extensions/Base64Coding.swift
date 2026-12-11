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
    /// Decoded directly in a single pass with a 256-entry lookup table instead of
    /// delegating to Foundation, because Foundation's decoders differ between Darwin and
    /// Linux on edge cases: `"===="` is one zero byte on Darwin and empty on Linux, and
    /// `.ignoreUnknownCharacters` reads `"YQ==YQ=="` as one byte on Darwin and fails on
    /// Linux. Here both fail everywhere.
    ///
    /// - Parameter string: The base64 text, such as a `blob` or an image's `data`.
    /// - Returns: `nil` when `string` is not base64.
    init?(lenientBase64Encoded string: some StringProtocol) {
        if let decoded = string.utf8.withContiguousStorageIfAvailable(Self.decodeLenientBase64) {
            guard let decoded else { return nil }
            self = decoded
        } else {
            let bytes = Array(string.utf8)
            guard let decoded = bytes.withUnsafeBufferPointer(Self.decodeLenientBase64) else {
                return nil
            }
            self = decoded
        }
    }

    /// Lookup table mapping each byte to its base64 value (`0..<64`), `0xFD` for `'='`,
    /// `0xFE` for WHATWG ASCII whitespace (`\t`, `\n`, `\u{0C}`, `\r`, `' '`), or `0xFF`
    /// for any rejected byte.
    private static let base64DecodeTable: [UInt8] = {
        var table = [UInt8](repeating: 0xFF, count: 256)
        for c in UInt8(ascii: "A")...UInt8(ascii: "Z") { table[Int(c)] = c - UInt8(ascii: "A") }
        for c in UInt8(ascii: "a")...UInt8(ascii: "z") { table[Int(c)] = c - UInt8(ascii: "a") + 26 }
        for c in UInt8(ascii: "0")...UInt8(ascii: "9") { table[Int(c)] = c - UInt8(ascii: "0") + 52 }
        table[Int(UInt8(ascii: "+"))] = 62
        table[Int(UInt8(ascii: "/"))] = 63
        table[Int(UInt8(ascii: "="))] = 0xFD
        table[0x09] = 0xFE
        table[0x0A] = 0xFE
        table[0x0C] = 0xFE
        table[0x0D] = 0xFE
        table[0x20] = 0xFE
        return table
    }()

    private static func decodeLenientBase64(_ src: UnsafeBufferPointer<UInt8>) -> Data? {
        let count = src.count
        guard count > 0 else { return Data() }

        let remainder = count % 4
        let maxOutput = (count / 4) * 3 + (remainder >= 2 ? remainder - 1 : 0)
        var output = Data(count: maxOutput)

        let decodedLength: Int? = base64DecodeTable.withUnsafeBufferPointer { lut in
            output.withUnsafeMutableBytes { rawOut in
                let dst = rawOut.bindMemory(to: UInt8.self)
                var i = 0
                var outLen = 0
                var q0: UInt8 = 0
                var q1: UInt8 = 0
                var q2: UInt8 = 0
                var qCount = 0
                var paddingCount = 0

                while i < count {
                    // Fast path: decode a contiguous 4-symbol quantum without whitespace or padding.
                    if qCount == 0 && paddingCount == 0 && i + 4 <= count {
                        let v0 = lut[Int(src[i])]
                        let v1 = lut[Int(src[i + 1])]
                        let v2 = lut[Int(src[i + 2])]
                        let v3 = lut[Int(src[i + 3])]
                        if (v0 | v1 | v2 | v3) < 64 {
                            dst[outLen] = (v0 << 2) | (v1 >> 4)
                            dst[outLen + 1] = ((v1 & 0x0F) << 4) | (v2 >> 2)
                            dst[outLen + 2] = ((v2 & 0x03) << 6) | v3
                            outLen += 3
                            i += 4
                            continue
                        }
                    }

                    let v = lut[Int(src[i])]
                    i += 1

                    if v < 64 {
                        // Any data symbol after '=' is invalid (e.g. "YQ==YQ==").
                        guard paddingCount == 0 else { return nil }
                        switch qCount {
                        case 0:
                            q0 = v
                            qCount = 1
                        case 1:
                            q1 = v
                            qCount = 2
                        case 2:
                            q2 = v
                            qCount = 3
                        default:
                            dst[outLen] = (q0 << 2) | (q1 >> 4)
                            dst[outLen + 1] = ((q1 & 0x0F) << 4) | (q2 >> 2)
                            dst[outLen + 2] = ((q2 & 0x03) << 6) | v
                            outLen += 3
                            qCount = 0
                        }
                    } else if v == 0xFE {
                        continue
                    } else if v == 0xFD {
                        paddingCount += 1
                        // At most two '=' characters, only completing a 2- or 3-symbol final quantum.
                        guard qCount >= 2, paddingCount <= 2, qCount + paddingCount <= 4 else { return nil }
                    } else {
                        return nil
                    }
                }

                // Trailing padding, if present, must complete the 4-character quantum.
                if paddingCount > 0 && qCount + paddingCount != 4 {
                    return nil
                }

                switch qCount {
                case 0:
                    return outLen
                case 1:
                    return nil
                case 2:
                    dst[outLen] = (q0 << 2) | (q1 >> 4)
                    return outLen + 1
                case 3:
                    dst[outLen] = (q0 << 2) | (q1 >> 4)
                    dst[outLen + 1] = ((q1 & 0x0F) << 4) | (q2 >> 2)
                    return outLen + 2
                default:
                    return nil
                }
            }
        }

        guard let decodedLength else { return nil }
        if decodedLength == 0 { return Data() }
        if maxOutput > 4096 && decodedLength < maxOutput / 2 {
            return output.withUnsafeBytes { raw in
                Data(bytes: raw.baseAddress!, count: decodedLength)
            }
        }
        output.count = decodedLength
        return output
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
