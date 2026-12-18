import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// Internal JSON encoding and fast byte-scanning utilities shared across the SDK.
enum MCPJSON {
    /// Marks a `JSONDecoder` as decoding strict RFC 8259 JSON so ``Value/init(from:)``
    /// can test `String` before `Int`/`Double`/`Bool` without affecting lenient decoders
    /// such as `Yams.YAMLDecoder`.
    static let strictJSONKey = CodingUserInfoKey(rawValue: "io.modelcontextprotocol.swift-sdk.strictJSON")!

    /// Creates a `JSONEncoder` configured with `.withoutEscapingSlashes`.
    ///
    /// Avoiding `\/` escaping shrinks wire payloads (base64, URIs, `_meta` keys) and
    /// keeps `JSONDecoder` on its fast unescaped-string path.
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }

    /// Creates a `JSONEncoder` configured with `.sortedKeys` and `.withoutEscapingSlashes`.
    static func makeSortedEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// Creates a `JSONDecoder` configured with ``strictJSONKey`` so ``Value/init(from:)``
    /// avoids speculative scalar decoding throws on JSON strings.
    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[strictJSONKey] = true
        return decoder
    }

    /// Parses strict RFC 8259 UTF-8 JSON bytes into a ``Value`` without throwing `DecodingError`s.
    ///
    /// Enforces `maximumDepth` (defaulting to ``Value/maximumCodingDepth``) including
    /// `enclosingDepth` outer containers so fast-path slice decodes match `Value.init(from:)`
    /// depth bounds identically. Returns `nil` on malformed JSON, UTF-8 BOM, nesting deeper
    /// than `maximumDepth`, duplicate object keys, or extreme numeric edge cases so callers
    /// fall back to `JSONDecoder` for identical diagnostics and behavior.
    static func parseValue(
        _ data: Data, enclosingDepth: Int = 0, maximumDepth: Int = Value.maximumCodingDepth
    ) -> Value? {
        data.withUnsafeBytes { raw -> Value? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count > 0 else {
                return nil
            }
            var parser = ValueParser(base: base, count: raw.count)
            return parser.parseRoot(enclosingDepth: enclosingDepth, maximumDepth: maximumDepth)
        }
    }

    /// Parses a complete `CallTool.Result` directly from raw UTF-8 JSON bytes, using the
    /// zero-throw ``parseValue(_:enclosingDepth:maximumDepth:)`` parser for `structuredContent`
    /// and `_meta`.
    ///
    /// Unknown top-level keys outside `CallTool.Result.CodingKeys` (including duplicates) are
    /// skipped (matching `JSONDecoder` while keeping exhaustive compile-time drift protection
    /// over all SDK keys). Returns `nil` for task or input-required fields (`task`,
    /// `inputRequests`, `requestState`), non-`"complete"` `resultType`, duplicate known keys,
    /// escaped keys, missing `content`, excessive nesting depth, or any malformed JSON so
    /// callers fall back to `JSONDecoder`.
    static func parseCallToolResult(
        _ data: Data, using decoder: JSONDecoder, enclosingDepth: Int = 0
    ) -> CallTool.Result? {
        data.withUnsafeBytes { raw -> CallTool.Result? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count > 0 else {
                return nil
            }
            var parser = ValueParser(base: base, count: raw.count)
            return parser.parseCallToolResult(data: data, decoder: decoder, enclosingDepth: enclosingDepth)
        }
    }

    /// Parses a standard `tools/call` JSON-RPC request directly from raw UTF-8 JSON bytes,
    /// decoding `params._meta` once and `params.arguments` via the zero-throw ``Value`` parser.
    ///
    /// Unknown envelope keys and unknown parameter keys outside `CallTool.Parameters.CodingKeys`
    /// (including duplicates) are skipped (matching `JSONDecoder` while keeping exhaustive
    /// compile-time drift protection over all SDK keys). `requestState: null` and `task: null`
    /// are accepted on the fast path; `inputResponses` (including `null`), non-`null`
    /// `requestState` or `task`, duplicate known keys, escaped keys, excessive nesting depth, or
    /// any malformed JSON return `nil` so callers fall back to `JSONDecoder` with identical
    /// `MCPError.invalidParams` coding-path diagnostics.
    static func parseCallToolRequest(_ data: Data) -> Request<CallTool>? {
        data.withUnsafeBytes { raw -> Request<CallTool>? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count > 0 else {
                return nil
            }
            var parser = ValueParser(base: base, count: raw.count)
            return parser.parseCallToolRequest()
        }
    }

    /// Extracts a top-level `"taskId"` or `"task"."taskId"` string from a tool-call result
    /// JSON object without materializing the rest of the payload.
    ///
    /// Enforces `maximumDepth` (defaulting to ``Value/maximumCodingDepth``) including
    /// `enclosingDepth` outer containers so fast scanning and ``parseValue(_:enclosingDepth:maximumDepth:)``
    /// fallback enforce identical nesting bounds. Returns `.some(taskID)` when found,
    /// `.some(nil)` when the object is valid JSON with no task identifier, or `nil` when the
    /// input is ambiguous (escaped/duplicate keys, nesting deeper than `maximumDepth`, or
    /// malformed JSON) so callers can fall back to `JSONDecoder`.
    static func extractTaskID(
        from data: Data, enclosingDepth: Int = 0, maximumDepth: Int = Value.maximumCodingDepth
    ) -> String?? {
        data.withUnsafeBytes { raw -> String?? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count > 0 else {
                return nil
            }
            var parser = ValueParser(base: base, count: raw.count)
            return parser.extractTaskID(enclosingDepth: enclosingDepth, maximumDepth: maximumDepth)
        }
    }

    /// Returns the first non-JSON-whitespace byte in `data`, or `nil` if `data` is empty
    /// or contains only JSON whitespace (`0x20`, `0x09`, `0x0A`, `0x0D`).
    static func firstNonWhitespaceByte(in data: Data) -> UInt8? {
        data.withUnsafeBytes { raw in
            for byte in raw {
                switch byte {
                case 0x20, 0x09, 0x0A, 0x0D: continue
                default: return byte
                }
            }
            return nil
        }
    }

    /// Returns `true` if `data` opens more than `limit` nested JSON containers (`{` or `[`)
    /// outside string literals. Runs iteratively in O(N) time with O(1) stack and zero heap allocations.
    static func nestingDepthExceeds(_ data: Data, limit: Int) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count > 0 else {
                return false
            }
            let count = raw.count
            var i = 0
            var depth = 0
            while i < count {
                let b = base[i]
                switch b {
                case 0x22: // '"'
                    i += 1
                    while i < count {
                        let s = base[i]
                        if s == 0x5C { // '\'
                            i += 2
                        } else if s == 0x22 {
                            i += 1
                            break
                        } else {
                            i += 1
                        }
                    }
                case 0x7B, 0x5B: // '{', '['
                    depth += 1
                    if depth > limit { return true }
                    i += 1
                case 0x7D, 0x5D: // '}', ']'
                    if depth > 0 { depth -= 1 }
                    i += 1
                default:
                    i += 1
                }
            }
            return false
        }
    }

    /// Parses a top-level UTF-8 JSON object with `JSONSerialization` only after rejecting raw
    /// NUL bytes (which excludes UTF-16/UTF-32 inputs that `JSONSerialization` auto-detects per
    /// RFC 4627 §3) and verifying that container nesting does not exceed `maximumDepth`.
    static func jsonObject(
        with data: Data, maximumDepth: Int = Value.maximumCodingDepth
    ) -> [String: Any]? {
        guard data.firstByteIndex(of: 0) == nil,
            !nestingDepthExceeds(data, limit: maximumDepth)
        else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Encodes a JSON-RPC `ID` as a JSON value token (string or integer).
    static func encodeID(_ id: ID) -> Data {
        switch id {
        case .number(let n):
            return Data(String(n).utf8)
        case .string(let s):
            // Fast path: plain ASCII string without quotes, backslashes, or control characters.
            let needsEscape = s.utf8.contains { $0 < 0x20 || $0 == 0x22 || $0 == 0x5C }
            if !needsEscape {
                var out = Data(capacity: s.utf8.count + 2)
                out.append(0x22)
                out.append(contentsOf: s.utf8)
                out.append(0x22)
                return out
            }
            return (try? makeEncoder().encode(s)) ?? Data("\"\"".utf8)
        }
    }
}

extension Data {
    /// Vectorized `memchr`-backed search for the first occurrence of `byte` in `self`.
    ///
    /// Works identically on slices whose `startIndex != 0`.
    func firstByteIndex(of byte: UInt8) -> Data.Index? {
        #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
            return withUnsafeBytes { raw -> Data.Index? in
                guard let base = raw.baseAddress, raw.count > 0 else { return nil }
                guard let found = memchr(base, Int32(byte), raw.count) else { return nil }
                return startIndex + base.distance(to: found)
            }
        #else
            return firstIndex(of: byte)
        #endif
    }
}

// MARK: - Top-Level JSON-RPC Scanner

/// Lightweight single-pass scanner for JSON-RPC objects.
///
/// Inspects top-level members (`jsonrpc`, `id`, `method`, `result`, `error`, and optionally
/// `params.name`/`uri`/`taskId`/`_meta.protocolVersion`) while skipping large payloads (such as
/// multi-MiB base64 strings inside `result` or `params`) using vectorized `memchr` scans.
///
/// Returns `nil` for any ambiguous or unusual input (duplicate keys, escaped keys, malformed JSON,
/// deeply nested values, or non-object roots) so callers can fall back to `JSONDecoder` /
/// `JSONSerialization` with zero semantic drift.
enum TopLevelJSONScanner {
    /// Result of scanning a clean, single-object JSON-RPC message.
    struct ScannedMessage: Sendable {
        var jsonrpcIs2_0: Bool = false
        var hasID: Bool = false
        var id: ID?
        var idIsNull: Bool = false
        var idValueRange: Range<Int>?
        var hasMethod: Bool = false
        var method: String?
        var hasResult: Bool = false
        var resultValueRange: Range<Int>?
        var hasError: Bool = false
        var errorCode: Int?
        var paramsName: String?
        var paramsURI: String?
        var paramsTaskID: String?
        var paramsMetaRange: Range<Int>?
        var metaProtocolVersion: String?
        var hasEmptyMetaProtocolVersion: Bool = false
    }

    /// Scans `data` as a top-level JSON object.
    ///
    /// - Parameters:
    ///   - data: The raw JSON bytes.
    ///   - inspectParams: When `true`, also inspects `params` (for `name`, `uri`, `taskId`,
    ///     and `_meta["io.modelcontextprotocol/protocolVersion"]`) and rejects duplicate keys in
    ///     `params` and `params._meta`.
    /// - Returns: A `ScannedMessage` if `data` is a strictly valid JSON object with unique
    ///   unescaped keys at the inspected levels, or `nil` to fall back to `JSONDecoder`.
    static func scan(_ data: Data, inspectParams: Bool = false) -> ScannedMessage? {
        data.withUnsafeBytes { raw -> ScannedMessage? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count > 0 else {
                return nil
            }
            var parser = ValueParser(base: base, count: raw.count)
            return parser.scanTopLevel(inspectParams: inspectParams)
        }
    }

    /// Replaces the JSON token at `valueRange` (0-based byte offsets in `data`) with `replacement`.
    static func splice(_ data: Data, range: Range<Int>, with replacement: Data) -> Data {
        var out = Data()
        out.reserveCapacity(data.count - range.count + replacement.count)
        let base = data.startIndex
        out.append(data[base..<(base + range.lowerBound)])
        out.append(replacement)
        out.append(data[(base + range.upperBound)...])
        return out
    }
}

// MARK: - Shared RFC 8259 / RFC 3629 Byte Validation

private enum JSONByteValidation {
    static let maxDepth = 512

    /// Validates that `ptr[0..<len]` contains no unescaped JSON control bytes (`< 0x20`) and
    /// is strictly valid UTF-8 (RFC 3629). Uses SWAR to scan 8 ASCII bytes per iteration.
    static func validateStringSpan(_ ptr: UnsafePointer<UInt8>, count len: Int) -> Bool {
        var offset = 0
        while offset + 8 <= len {
            var word: UInt64 = 0
            withUnsafeMutableBytes(of: &word) { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(start: ptr.advanced(by: offset), count: 8))
            }
            if ((word &- 0x2020_2020_2020_2020) & ~word & 0x8080_8080_8080_8080) != 0 {
                return false
            }
            if (word & 0x8080_8080_8080_8080) != 0 {
                return validateUTF8NoControl(ptr, from: offset, count: len)
            }
            offset += 8
        }
        while offset < len {
            let b = ptr[offset]
            if b < 0x20 { return false }
            if b >= 0x80 {
                return validateUTF8NoControl(ptr, from: offset, count: len)
            }
            offset += 1
        }
        return true
    }

    /// Strict RFC 3629 UTF-8 + non-control-byte validation for spans containing non-ASCII bytes.
    static func validateUTF8NoControl(
        _ ptr: UnsafePointer<UInt8>, from start: Int, count len: Int
    ) -> Bool {
        var i = start
        while i < len {
            let b = ptr[i]
            if b < 0x80 {
                if b < 0x20 { return false }
                i += 1
            } else if b >= 0xC2 && b <= 0xDF {
                guard i + 1 < len, (ptr[i + 1] & 0xC0) == 0x80 else { return false }
                i += 2
            } else if b == 0xE0 {
                guard i + 2 < len,
                    ptr[i + 1] >= 0xA0 && ptr[i + 1] <= 0xBF,
                    (ptr[i + 2] & 0xC0) == 0x80
                else { return false }
                i += 3
            } else if (b >= 0xE1 && b <= 0xEC) || b == 0xEE || b == 0xEF {
                guard i + 2 < len,
                    (ptr[i + 1] & 0xC0) == 0x80,
                    (ptr[i + 2] & 0xC0) == 0x80
                else { return false }
                i += 3
            } else if b == 0xED {
                guard i + 2 < len,
                    ptr[i + 1] >= 0x80 && ptr[i + 1] <= 0x9F,
                    (ptr[i + 2] & 0xC0) == 0x80
                else { return false }
                i += 3
            } else if b == 0xF0 {
                guard i + 3 < len,
                    ptr[i + 1] >= 0x90 && ptr[i + 1] <= 0xBF,
                    (ptr[i + 2] & 0xC0) == 0x80,
                    (ptr[i + 3] & 0xC0) == 0x80
                else { return false }
                i += 4
            } else if b >= 0xF1 && b <= 0xF3 {
                guard i + 3 < len,
                    (ptr[i + 1] & 0xC0) == 0x80,
                    (ptr[i + 2] & 0xC0) == 0x80,
                    (ptr[i + 3] & 0xC0) == 0x80
                else { return false }
                i += 4
            } else if b == 0xF4 {
                guard i + 3 < len,
                    ptr[i + 1] >= 0x80 && ptr[i + 1] <= 0x8F,
                    (ptr[i + 2] & 0xC0) == 0x80,
                    (ptr[i + 3] & 0xC0) == 0x80
                else { return false }
                i += 4
            } else {
                return false
            }
        }
        return true
    }

    @inline(__always)
    static func hexNibble(_ byte: UInt8) -> UInt16? {
        if byte >= 0x30 && byte <= 0x39 { return UInt16(byte - 0x30) }
        if byte >= 0x41 && byte <= 0x46 { return UInt16(byte - 0x41 + 10) }
        if byte >= 0x61 && byte <= 0x66 { return UInt16(byte - 0x61 + 10) }
        return nil
    }
}

// MARK: - Zero-Throw UTF-8 JSON Value Parser & Scanner

/// Single-pass RFC 8259 UTF-8 JSON parser and scanner producing ``TopLevelJSONScanner/ScannedMessage``,
/// ``Value``, `CallTool.Result`, `Request<CallTool>`, or lightweight `taskId` extractions without
/// throwing `DecodingError`s.
private struct ValueParser {
    let base: UnsafePointer<UInt8>
    let count: Int
    var index: Int = 0

    mutating func scanTopLevel(inspectParams: Bool) -> TopLevelJSONScanner.ScannedMessage? {
        skipWhitespace()
        guard index < count, base[index] == 0x7B else { return nil } // '{'
        index += 1
        skipWhitespace()

        var result = TopLevelJSONScanner.ScannedMessage()
        var seenKeys: Set<String> = []
        seenKeys.reserveCapacity(8)

        if index < count && base[index] == 0x7D { // '}'
            index += 1
            skipWhitespace()
            return index == count ? result : nil
        }

        while true {
            guard let key = readUnescapedKey() else { return nil }
            guard seenKeys.insert(key).inserted else { return nil }

            skipWhitespace()
            guard index < count, base[index] == 0x3A else { return nil } // ':'
            index += 1
            skipWhitespace()
            guard index < count else { return nil }

            switch key {
            case "jsonrpc":
                if base[index] == 0x22 {
                    guard let s = parseString() else { return nil }
                    result.jsonrpcIs2_0 = (s == "2.0")
                } else {
                    guard skipValue(depth: 1) else { return nil }
                }
            case "id":
                result.hasID = true
                let start = index
                let b = base[index]
                if b == 0x22 { // '"'
                    guard let s = parseString() else { return nil }
                    result.id = .string(s)
                    result.idValueRange = start..<index
                } else if b == 0x6E { // 'n' -> null
                    guard matchLiteral(0x6E, 0x75, 0x6C, 0x6C) else { return nil }
                    result.idIsNull = true
                    result.idValueRange = start..<index
                } else if b == 0x2D || (b >= 0x30 && b <= 0x39) {
                    guard let n = readStrictIntValue() else { return nil }
                    result.id = .number(n)
                    result.idValueRange = start..<index
                } else {
                    // Invalid or non-standard id type: fall back to JSONDecoder for exact error reason.
                    return nil
                }
            case "method":
                result.hasMethod = true
                if base[index] == 0x22 {
                    guard let s = parseString() else { return nil }
                    result.method = s
                } else {
                    guard skipValue(depth: 1) else { return nil }
                }
            case "result":
                result.hasResult = true
                let start = index
                guard skipValue(depth: 1) else { return nil }
                result.resultValueRange = start..<index
            case "error":
                result.hasError = true
                if base[index] == 0x7B {
                    guard let code = scanErrorObject() else { return nil }
                    result.errorCode = code
                } else {
                    guard skipValue(depth: 1) else { return nil }
                }
            case "params" where inspectParams:
                if base[index] == 0x7B {
                    guard scanParamsObject(into: &result) else { return nil }
                } else {
                    guard skipValue(depth: 1) else { return nil }
                }
            default:
                guard skipValue(depth: 1) else { return nil }
            }

            skipWhitespace()
            guard index < count else { return nil }
            let sep = base[index]
            if sep == 0x2C { // ','
                index += 1
                skipWhitespace()
                continue
            } else if sep == 0x7D { // '}'
                index += 1
                skipWhitespace()
                return index == count ? result : nil
            } else {
                return nil
            }
        }
    }

    private mutating func scanErrorObject() -> Int?? {
        // Current byte is '{'. Returns .some(code) on valid object, nil on invalid/duplicate.
        index += 1
        skipWhitespace()
        if index < count && base[index] == 0x7D {
            index += 1
            return .some(nil)
        }
        var errorCode: Int?
        var seenKeys: Set<String> = []
        while true {
            guard let key = readUnescapedKey() else { return nil }
            guard seenKeys.insert(key).inserted else { return nil }
            skipWhitespace()
            guard index < count, base[index] == 0x3A else { return nil }
            index += 1
            skipWhitespace()
            guard index < count else { return nil }
            if key == "code", base[index] == 0x2D || (base[index] >= 0x30 && base[index] <= 0x39) {
                if let n = readStrictIntValue() {
                    errorCode = n
                } else {
                    return nil
                }
            } else {
                guard skipValue(depth: 2) else { return nil }
            }
            skipWhitespace()
            guard index < count else { return nil }
            let sep = base[index]
            if sep == 0x2C {
                index += 1
                skipWhitespace()
            } else if sep == 0x7D {
                index += 1
                return .some(errorCode)
            } else {
                return nil
            }
        }
    }

    private mutating func scanParamsObject(into result: inout TopLevelJSONScanner.ScannedMessage) -> Bool {
        // Current byte is '{'.
        index += 1
        skipWhitespace()
        if index < count && base[index] == 0x7D {
            index += 1
            return true
        }
        var seenKeys: Set<String> = []
        while true {
            guard let key = readUnescapedKey() else { return false }
            guard seenKeys.insert(key).inserted else { return false }
            skipWhitespace()
            guard index < count, base[index] == 0x3A else { return false }
            index += 1
            skipWhitespace()
            guard index < count else { return false }

            switch key {
            case "name":
                if base[index] == 0x22 {
                    guard let s = parseString() else { return false }
                    result.paramsName = s
                } else {
                    guard skipValue(depth: 2) else { return false }
                }
            case "uri":
                if base[index] == 0x22 {
                    guard let s = parseString() else { return false }
                    result.paramsURI = s
                } else {
                    guard skipValue(depth: 2) else { return false }
                }
            case "taskId":
                if base[index] == 0x22 {
                    guard let s = parseString() else { return false }
                    result.paramsTaskID = s
                } else {
                    guard skipValue(depth: 2) else { return false }
                }
            case "_meta":
                if base[index] == 0x7B {
                    let start = index
                    guard scanMetaObject(into: &result) else { return false }
                    result.paramsMetaRange = start..<index
                } else {
                    guard skipValue(depth: 2) else { return false }
                }
            default:
                guard skipValue(depth: 2) else { return false }
            }

            skipWhitespace()
            guard index < count else { return false }
            let sep = base[index]
            if sep == 0x2C {
                index += 1
                skipWhitespace()
            } else if sep == 0x7D {
                index += 1
                return true
            } else {
                return false
            }
        }
    }

    private mutating func scanMetaObject(into result: inout TopLevelJSONScanner.ScannedMessage) -> Bool {
        // Current byte is '{'.
        index += 1
        skipWhitespace()
        if index < count && base[index] == 0x7D {
            index += 1
            return true
        }
        var seenKeys: Set<String> = []
        while true {
            guard let key = readUnescapedKey() else { return false }
            guard seenKeys.insert(key).inserted else { return false }
            skipWhitespace()
            guard index < count, base[index] == 0x3A else { return false }
            index += 1
            skipWhitespace()
            guard index < count else { return false }

            if key == MetaKey.protocolVersion {
                if base[index] == 0x22 {
                    guard let s = parseString() else { return false }
                    if s.isEmpty {
                        result.hasEmptyMetaProtocolVersion = true
                        result.metaProtocolVersion = nil
                    } else {
                        result.metaProtocolVersion = s
                    }
                } else {
                    guard skipValue(depth: 3) else { return false }
                }
            } else {
                guard skipValue(depth: 3) else { return false }
            }

            skipWhitespace()
            guard index < count else { return false }
            let sep = base[index]
            if sep == 0x2C {
                index += 1
                skipWhitespace()
            } else if sep == 0x7D {
                index += 1
                return true
            } else {
                return false
            }
        }
    }

    mutating func parseRoot(
        enclosingDepth: Int = 0, maximumDepth: Int = Value.maximumCodingDepth
    ) -> Value? {
        skipWhitespace()
        guard index < count else { return nil }
        guard let value = parseValue(depth: enclosingDepth, maximumDepth: maximumDepth) else { return nil }
        skipWhitespace()
        // Use `guard` rather than ternary `value : nil` because `Value: ExpressibleByNilLiteral`
        // would coerce the ternary's `nil` branch to `Value.null` (`.some(.null)`).
        guard index == count else { return nil }
        return value
    }

    private enum ContainerFrame {
        case object([String: Value], pendingKey: String)
        case array([Value])
    }

    /// Iterative RFC 8259 value parser (O(1) OS thread stack usage).
    mutating func parseValue(
        depth initialDepth: Int, maximumDepth: Int = Value.maximumCodingDepth
    ) -> Value? {
        var stack: [ContainerFrame] = []

        while true {
            guard index < count else { return nil }
            var value: Value
            switch base[index] {
            case 0x22: // '"'
                guard let s = parseString() else { return nil }
                value = .string(s)
            case 0x7B: // '{'
                guard initialDepth + stack.count < maximumDepth else { return nil }
                index += 1
                skipWhitespace()
                if index < count, base[index] == 0x7D {
                    index += 1
                    value = .object([:])
                } else {
                    guard let key = parseString() else { return nil }
                    skipWhitespace()
                    guard index < count, base[index] == 0x3A else { return nil }
                    index += 1
                    skipWhitespace()
                    stack.append(.object([:], pendingKey: key))
                    continue
                }
            case 0x5B: // '['
                guard initialDepth + stack.count < maximumDepth else { return nil }
                index += 1
                skipWhitespace()
                if index < count, base[index] == 0x5D {
                    index += 1
                    value = .array([])
                } else {
                    stack.append(.array([]))
                    continue
                }
            case 0x74: // 't' -> true
                guard matchLiteral(0x74, 0x72, 0x75, 0x65) else { return nil }
                value = .bool(true)
            case 0x66: // 'f' -> false
                guard matchLiteral5(0x66, 0x61, 0x6C, 0x73, 0x65) else { return nil }
                value = .bool(false)
            case 0x6E: // 'n' -> null
                guard matchLiteral(0x6E, 0x75, 0x6C, 0x6C) else { return nil }
                value = .null
            case 0x2D, 0x30...0x39:
                guard let num = parseNumber() else { return nil }
                value = num
            default:
                return nil
            }

            // Deliver `value` up the explicit container stack.
            var needsNextValue = false
            while !stack.isEmpty {
                let frame = stack.removeLast()
                switch consume frame {
                case .object(var dict, let pendingKey):
                    // Duplicate keys are implementation-defined across JSONDecoder implementations;
                    // return nil so callers fall back to Foundation for exact host parity.
                    guard dict.updateValue(value, forKey: pendingKey) == nil else { return nil }
                    skipWhitespace()
                    guard index < count else { return nil }
                    let sep = base[index]
                    if sep == 0x2C {
                        index += 1
                        skipWhitespace()
                        guard let nextKey = parseString() else { return nil }
                        skipWhitespace()
                        guard index < count, base[index] == 0x3A else { return nil }
                        index += 1
                        skipWhitespace()
                        stack.append(.object(consume dict, pendingKey: nextKey))
                        needsNextValue = true
                    } else if sep == 0x7D {
                        index += 1
                        value = .object(consume dict)
                    } else {
                        return nil
                    }
                case .array(var array):
                    array.append(value)
                    skipWhitespace()
                    guard index < count else { return nil }
                    let sep = base[index]
                    if sep == 0x2C {
                        index += 1
                        skipWhitespace()
                        stack.append(.array(consume array))
                        needsNextValue = true
                    } else if sep == 0x5D {
                        index += 1
                        value = .array(consume array)
                    } else {
                        return nil
                    }
                }
                if needsNextValue { break }
            }
            if !needsNextValue {
                return value
            }
        }
    }

    private mutating func parseObject(depth: Int) -> [String: Value]? {
        guard index < count, base[index] == 0x7B,
            case .object(let dict) = parseValue(depth: depth)
        else { return nil }
        return dict
    }

    // MARK: Fast Structured Decoders

    mutating func parseCallToolResult(
        data: Data, decoder: JSONDecoder, enclosingDepth: Int = 0
    ) -> CallTool.Result? {
        skipWhitespace()
        guard index < count, base[index] == 0x7B else { return nil }
        index += 1
        skipWhitespace()
        if index < count, base[index] == 0x7D {
            // Missing required `content` -> fall back to JSONDecoder for exact DecodingError.
            return nil
        }

        var content: [Tool.Content]?
        var structuredContent: Value?
        var isError = false
        var meta: Metadata?

        var seenContent = false
        var seenStructured = false
        var seenIsError = false
        var seenMeta = false
        var seenResultType = false

        while true {
            guard let key = readUnescapedKey() else { return nil }
            skipWhitespace()
            guard index < count, base[index] == 0x3A else { return nil }
            index += 1
            skipWhitespace()
            guard index < count else { return nil }

            if let knownKey = CallTool.Result.CodingKeys(rawValue: key) {
                switch knownKey {
                case .content:
                    guard !seenContent, base[index] == 0x5B else { return nil }
                    seenContent = true
                    guard let parsed = parseContentArray(
                        data: data, decoder: decoder, enclosingDepth: enclosingDepth)
                    else { return nil }
                    content = parsed

                case .structuredContent:
                    guard !seenStructured else { return nil }
                    seenStructured = true
                    if base[index] == 0x6E {
                        guard matchLiteral(0x6E, 0x75, 0x6C, 0x6C) else { return nil }
                        structuredContent = nil
                    } else {
                        guard let value = parseValue(depth: enclosingDepth + 1) else { return nil }
                        structuredContent = value
                    }

                case .isError:
                    guard !seenIsError else { return nil }
                    seenIsError = true
                    switch base[index] {
                    case 0x74:
                        guard matchLiteral(0x74, 0x72, 0x75, 0x65) else { return nil }
                        isError = true
                    case 0x66:
                        guard matchLiteral5(0x66, 0x61, 0x6C, 0x73, 0x65) else { return nil }
                        isError = false
                    case 0x6E:
                        guard matchLiteral(0x6E, 0x75, 0x6C, 0x6C) else { return nil }
                        isError = false
                    default:
                        return nil
                    }

                case .meta:
                    guard !seenMeta else { return nil }
                    seenMeta = true
                    if base[index] == 0x6E {
                        guard matchLiteral(0x6E, 0x75, 0x6C, 0x6C) else { return nil }
                        meta = nil
                    } else if base[index] == 0x7B {
                        guard let fields = parseObject(depth: enclosingDepth + 1) else { return nil }
                        meta = Metadata(fields: fields)
                    } else {
                        return nil
                    }

                case .resultType:
                    guard !seenResultType else { return nil }
                    seenResultType = true
                    if base[index] == 0x6E {
                        guard matchLiteral(0x6E, 0x75, 0x6C, 0x6C) else { return nil }
                    } else if base[index] == 0x22 {
                        guard let raw = parseString(), raw == ResultType.complete.rawValue else { return nil }
                    } else {
                        return nil
                    }

                case .task, .inputRequests, .requestState:
                    // Defer task and input-required shapes to JSONDecoder.
                    return nil
                }
            } else {
                // Unknown top-level key outside `CallTool.Result.CodingKeys`: skip without
                // discarding already-parsed `content` (exhaustive switch above prevents SDK drift).
                guard skipValue(depth: enclosingDepth + 1) else { return nil }
            }

            skipWhitespace()
            guard index < count else { return nil }
            let sep = base[index]
            if sep == 0x2C {
                index += 1
                skipWhitespace()
            } else if sep == 0x7D {
                index += 1
                skipWhitespace()
                guard index == count, let content else { return nil }
                return CallTool.Result(
                    content: content,
                    structuredContent: structuredContent,
                    isError: isError,
                    meta: meta)
            } else {
                return nil
            }
        }
    }

    /// Parses a `CallTool.Result.content` array element-by-element. Text blocks
    /// (`{"type":"text","text":"..."}`, with optional `annotations` and `_meta`) are decoded
    /// directly without re-scanning the `"text"` payload; any other block kind (e.g. `image`,
    /// `audio`, `resource`, `resource_link`, or blocks with unknown extra keys) bails out on
    /// the first non-text key before scanning large values, rewinds only that element, and
    /// decodes that single `Tool.Content` via `decoder`.
    private mutating func parseContentArray(
        data: Data, decoder: JSONDecoder, enclosingDepth: Int
    ) -> [Tool.Content]? {
        guard index < count, base[index] == 0x5B else { return nil }
        index += 1
        skipWhitespace()
        if index < count, base[index] == 0x5D {
            index += 1
            return []
        }
        var blocks: [Tool.Content] = []
        while true {
            guard index < count else { return nil }
            let blockStart = index
            if base[index] == 0x7B,
                let plain = parsePlainTextContentBlock(
                    data: data, decoder: decoder, enclosingDepth: enclosingDepth)
            {
                blocks.append(plain)
            } else {
                index = blockStart
                guard skipValue(depth: enclosingDepth + 2) else { return nil }
                let sliceStart = data.startIndex + blockStart
                let sliceEnd = data.startIndex + index
                guard
                    let decoded = try? Value.withDecodingDepthOffset(enclosingDepth + 2, operation: {
                        try decoder.decode(Tool.Content.self, from: data[sliceStart..<sliceEnd])
                    })
                else {
                    return nil
                }
                blocks.append(decoded)
            }

            skipWhitespace()
            guard index < count else { return nil }
            let sep = base[index]
            if sep == 0x2C {
                index += 1
                skipWhitespace()
            } else if sep == 0x5D {
                index += 1
                return blocks
            } else {
                return nil
            }
        }
    }

    private mutating func parsePlainTextContentBlock(
        data: Data, decoder: JSONDecoder, enclosingDepth: Int
    ) -> Tool.Content? {
        guard index < count, base[index] == 0x7B else { return nil }
        index += 1
        skipWhitespace()
        if index < count, base[index] == 0x7D { return nil }

        var isTextType = false
        var text: String?
        var annotations: Annotations?
        var meta: Metadata?
        var seenType = false
        var seenText = false
        var seenAnnotations = false
        var seenMeta = false

        while true {
            guard let key = readUnescapedKey() else { return nil }
            skipWhitespace()
            guard index < count, base[index] == 0x3A else { return nil }
            index += 1
            skipWhitespace()
            guard index < count else { return nil }

            switch key {
            case "type":
                guard !seenType, base[index] == 0x22, let s = parseString(), s == "text" else {
                    return nil
                }
                seenType = true
                isTextType = true
            case "text":
                guard !seenText, base[index] == 0x22, let s = parseString() else { return nil }
                seenText = true
                text = s
            case "annotations":
                guard !seenAnnotations else { return nil }
                seenAnnotations = true
                if base[index] == 0x6E {
                    guard matchLiteral(0x6E, 0x75, 0x6C, 0x6C) else { return nil }
                } else if base[index] == 0x7B {
                    let annStart = index
                    guard skipValue(depth: enclosingDepth + 3) else { return nil }
                    let sliceStart = data.startIndex + annStart
                    let sliceEnd = data.startIndex + index
                    guard let decoded = try? decoder.decode(Annotations.self, from: data[sliceStart..<sliceEnd]) else {
                        return nil
                    }
                    annotations = decoded
                } else {
                    return nil
                }
            case "_meta":
                guard !seenMeta else { return nil }
                seenMeta = true
                if base[index] == 0x6E {
                    guard matchLiteral(0x6E, 0x75, 0x6C, 0x6C) else { return nil }
                } else if base[index] == 0x7B {
                    guard let fields = parseObject(depth: enclosingDepth + 3) else { return nil }
                    meta = Metadata(fields: fields)
                } else {
                    return nil
                }
            default:
                // Bail out immediately before skipping unknown/non-text values (e.g. multi-MiB
                // base64 `"data"` or `"resource"` fields that sort before `"type"`).
                return nil
            }

            skipWhitespace()
            guard index < count else { return nil }
            let sep = base[index]
            if sep == 0x2C {
                index += 1
                skipWhitespace()
            } else if sep == 0x7D {
                index += 1
                break
            } else {
                return nil
            }
        }

        guard isTextType, let text else { return nil }
        return .text(text, annotations: annotations, meta: meta)
    }

    mutating func parseCallToolRequest() -> Request<CallTool>? {
        skipWhitespace()
        guard index < count, base[index] == 0x7B else { return nil }
        index += 1
        skipWhitespace()
        if index < count, base[index] == 0x7D { return nil }

        var jsonrpcValid = false
        var id: ID?
        var method: String?
        var params: CallTool.Parameters?

        var seenJSONRPC = false
        var seenID = false
        var seenMethod = false
        var seenParams = false

        while true {
            guard let key = readUnescapedKey() else { return nil }
            skipWhitespace()
            guard index < count, base[index] == 0x3A else { return nil }
            index += 1
            skipWhitespace()
            guard index < count else { return nil }

            switch key {
            case "jsonrpc":
                guard !seenJSONRPC, base[index] == 0x22, let s = parseString(), s == "2.0" else {
                    return nil
                }
                seenJSONRPC = true
                jsonrpcValid = true

            case "id":
                guard !seenID else { return nil }
                seenID = true
                let b = base[index]
                if b == 0x22 {
                    guard let s = parseString() else { return nil }
                    id = .string(s)
                } else if b == 0x2D || (b >= 0x30 && b <= 0x39) {
                    guard let n = readStrictIntValue() else { return nil }
                    id = .number(n)
                } else {
                    return nil
                }

            case "method":
                guard !seenMethod, base[index] == 0x22, let s = parseString() else { return nil }
                seenMethod = true
                method = s

            case "params":
                guard !seenParams, base[index] == 0x7B else { return nil }
                seenParams = true
                guard let parsed = parseCallToolParameters() else { return nil }
                params = parsed

            default:
                guard skipValue(depth: 1) else { return nil }
            }

            skipWhitespace()
            guard index < count else { return nil }
            let sep = base[index]
            if sep == 0x2C {
                index += 1
                skipWhitespace()
            } else if sep == 0x7D {
                index += 1
                skipWhitespace()
                guard index == count, jsonrpcValid, let id, let method, let params else {
                    return nil
                }
                return Request<CallTool>(id: id, method: method, params: params, meta: params.meta)
            } else {
                return nil
            }
        }
    }

    private mutating func parseCallToolParameters() -> CallTool.Parameters? {
        // Current byte is '{'.
        index += 1
        skipWhitespace()
        if index < count, base[index] == 0x7D { return nil }

        var name: String?
        var arguments: [String: Value]?
        var meta: Metadata?

        var seenName = false
        var seenArguments = false
        var seenMeta = false
        var seenRequestState = false
        var seenTask = false

        while true {
            guard let key = readUnescapedKey() else { return nil }
            skipWhitespace()
            guard index < count, base[index] == 0x3A else { return nil }
            index += 1
            skipWhitespace()
            guard index < count else { return nil }

            if let knownKey = CallTool.Parameters.CodingKeys(rawValue: key) {
                switch knownKey {
                case .name:
                    guard !seenName, base[index] == 0x22, let s = parseString() else { return nil }
                    seenName = true
                    name = s

                case .arguments:
                    guard !seenArguments else { return nil }
                    seenArguments = true
                    if base[index] == 0x6E {
                        guard matchLiteral(0x6E, 0x75, 0x6C, 0x6C) else { return nil }
                        arguments = nil
                    } else if base[index] == 0x7B {
                        guard let obj = parseObject(depth: 2) else { return nil }
                        arguments = obj
                    } else {
                        return nil
                    }

                case .meta:
                    guard !seenMeta else { return nil }
                    seenMeta = true
                    if base[index] == 0x6E {
                        guard matchLiteral(0x6E, 0x75, 0x6C, 0x6C) else { return nil }
                        meta = nil
                    } else if base[index] == 0x7B {
                        guard let fields = parseObject(depth: 2) else { return nil }
                        meta = Metadata(fields: fields)
                    } else {
                        return nil
                    }

                case .inputResponses:
                    // Always defer to JSONDecoder (MRTR.decodeInputResponses rejects `null` as dataCorrupted).
                    return nil

                case .requestState:
                    guard !seenRequestState, base[index] == 0x6E, matchLiteral(0x6E, 0x75, 0x6C, 0x6C) else {
                        return nil
                    }
                    seenRequestState = true

                case .task:
                    guard !seenTask, base[index] == 0x6E, matchLiteral(0x6E, 0x75, 0x6C, 0x6C) else {
                        return nil
                    }
                    seenTask = true
                }
            } else {
                // Unknown parameter key outside `CallTool.Parameters.CodingKeys`: skip without
                // discarding the fast path (exhaustive switch above prevents SDK drift).
                guard skipValue(depth: 2) else { return nil }
            }

            skipWhitespace()
            guard index < count else { return nil }
            let sep = base[index]
            if sep == 0x2C {
                index += 1
                skipWhitespace()
            } else if sep == 0x7D {
                index += 1
                guard let name else { return nil }
                return CallTool.Parameters(name: name, arguments: arguments, meta: meta)
            } else {
                return nil
            }
        }
    }

    mutating func extractTaskID(
        enclosingDepth: Int = 0, maximumDepth: Int = Value.maximumCodingDepth
    ) -> String?? {
        skipWhitespace()
        guard enclosingDepth >= 0, enclosingDepth < maximumDepth,
            index < count, base[index] == 0x7B
        else { return nil }
        index += 1
        skipWhitespace()
        if index < count, base[index] == 0x7D {
            index += 1
            skipWhitespace()
            return index == count ? .some(nil) : nil
        }

        var topLevelTaskID: String?
        var nestedTaskID: String?
        var seenTaskID = false
        var seenTask = false

        while true {
            guard let key = readUnescapedKey() else { return nil }
            skipWhitespace()
            guard index < count, base[index] == 0x3A else { return nil }
            index += 1
            skipWhitespace()
            guard index < count else { return nil }

            if key == "taskId" {
                guard !seenTaskID else { return nil }
                seenTaskID = true
                if base[index] == 0x22 {
                    guard let s = parseString() else { return nil }
                    topLevelTaskID = s
                } else {
                    guard skipValue(depth: enclosingDepth + 1, maximumDepth: maximumDepth) else { return nil }
                }
            } else if key == "task" {
                guard !seenTask else { return nil }
                seenTask = true
                if base[index] == 0x7B {
                    guard let nested = extractNestedTaskID(
                        enclosingDepth: enclosingDepth + 1, maximumDepth: maximumDepth)
                    else { return nil }
                    nestedTaskID = nested
                } else {
                    guard skipValue(depth: enclosingDepth + 1, maximumDepth: maximumDepth) else { return nil }
                }
            } else {
                guard skipValue(depth: enclosingDepth + 1, maximumDepth: maximumDepth) else { return nil }
            }

            skipWhitespace()
            guard index < count else { return nil }
            let sep = base[index]
            if sep == 0x2C {
                index += 1
                skipWhitespace()
            } else if sep == 0x7D {
                index += 1
                skipWhitespace()
                return index == count ? .some(topLevelTaskID ?? nestedTaskID) : nil
            } else {
                return nil
            }
        }
    }

    private mutating func extractNestedTaskID(enclosingDepth: Int, maximumDepth: Int) -> String?? {
        // Current byte is '{'.
        guard enclosingDepth < maximumDepth else { return nil }
        index += 1
        skipWhitespace()
        if index < count, base[index] == 0x7D {
            index += 1
            return .some(nil)
        }
        var found: String?
        var seenTaskID = false
        while true {
            guard let key = readUnescapedKey() else { return nil }
            skipWhitespace()
            guard index < count, base[index] == 0x3A else { return nil }
            index += 1
            skipWhitespace()
            guard index < count else { return nil }

            if key == "taskId" {
                guard !seenTaskID else { return nil }
                seenTaskID = true
                if base[index] == 0x22 {
                    guard let s = parseString() else { return nil }
                    found = s
                } else {
                    guard skipValue(depth: enclosingDepth + 1, maximumDepth: maximumDepth) else { return nil }
                }
            } else {
                guard skipValue(depth: enclosingDepth + 1, maximumDepth: maximumDepth) else { return nil }
            }

            skipWhitespace()
            guard index < count else { return nil }
            let sep = base[index]
            if sep == 0x2C {
                index += 1
                skipWhitespace()
            } else if sep == 0x7D {
                index += 1
                return .some(found)
            } else {
                return nil
            }
        }
    }

    // MARK: Primitives

    @inline(__always)
    private mutating func skipWhitespace() {
        while index < count {
            switch base[index] {
            case 0x20, 0x09, 0x0A, 0x0D:
                index += 1
            default:
                return
            }
        }
    }

    private mutating func readUnescapedKey() -> String? {
        guard index < count, base[index] == 0x22 else { return nil }
        let start = index + 1
        guard start < count else { return nil }
        #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
            guard let quotePtr = memchr(base.advanced(by: start), 0x22, count - start) else { return nil }
            let end = base.distance(to: quotePtr.assumingMemoryBound(to: UInt8.self))
            let len = end - start
            if len > 0, memchr(base.advanced(by: start), 0x5C, len) != nil {
                return nil
            }
            if len > 0, !JSONByteValidation.validateStringSpan(base.advanced(by: start), count: len) {
                return nil
            }
        #else
            var end = start
            while end < count && base[end] != 0x22 {
                let b = base[end]
                if b == 0x5C || b < 0x20 { return nil }
                end += 1
            }
            guard end < count else { return nil }
            let len = end - start
            if len > 0, !JSONByteValidation.validateStringSpan(base.advanced(by: start), count: len) {
                return nil
            }
        #endif
        index = end + 1
        return String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: len), as: UTF8.self)
    }

    private mutating func parseString() -> String? {
        guard index < count, base[index] == 0x22 else { return nil }
        index += 1
        guard index < count else { return nil }
        #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
            guard let quotePtr = memchr(base.advanced(by: index), 0x22, count - index) else {
                return nil
            }
            let quotePos = base.distance(to: quotePtr.assumingMemoryBound(to: UInt8.self))
            let span = quotePos - index
            if span == 0 {
                index = quotePos + 1
                return ""
            }
            if let slashPtr = memchr(base.advanced(by: index), 0x5C, span) {
                let slashPos = base.distance(to: slashPtr.assumingMemoryBound(to: UInt8.self))
                return parseEscapedString(firstSlash: slashPos, initialQuote: quotePos)
            }
            guard JSONByteValidation.validateStringSpan(base.advanced(by: index), count: span) else {
                return nil
            }
            let result = String(
                decoding: UnsafeBufferPointer(start: base.advanced(by: index), count: span),
                as: UTF8.self)
            index = quotePos + 1
            return result
        #else
            let start = index
            while index < count {
                let b = base[index]
                if b == 0x22 {
                    let len = index - start
                    if len > 0, !JSONByteValidation.validateStringSpan(base.advanced(by: start), count: len) {
                        return nil
                    }
                    let result = String(
                        decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: len),
                        as: UTF8.self)
                    index += 1
                    return result
                }
                if b == 0x5C {
                    let slashPos = index
                    index = start
                    return parseEscapedStringFallback(firstSlash: slashPos)
                }
                if b < 0x20 { return nil }
                index += 1
            }
            return nil
        #endif
    }

    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        private mutating func parseEscapedString(firstSlash: Int, initialQuote: Int) -> String? {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(max(32, initialQuote - index))
            var quotePos = initialQuote
            var slashPos = firstSlash

            while true {
                if slashPos > index {
                    let len = slashPos - index
                    let segPtr = base.advanced(by: index)
                    guard JSONByteValidation.validateStringSpan(segPtr, count: len) else { return nil }
                    bytes.append(contentsOf: UnsafeBufferPointer(start: segPtr, count: len))
                }
                index = slashPos + 1
                guard appendEscape(into: &bytes) else { return nil }

                if quotePos < index {
                    guard index < count,
                        let quotePtr = memchr(base.advanced(by: index), 0x22, count - index)
                    else { return nil }
                    quotePos = base.distance(to: quotePtr.assumingMemoryBound(to: UInt8.self))
                }
                let span = quotePos - index
                if span > 0, let nextSlashPtr = memchr(base.advanced(by: index), 0x5C, span) {
                    slashPos = base.distance(to: nextSlashPtr.assumingMemoryBound(to: UInt8.self))
                    continue
                }
                if span > 0 {
                    let tailPtr = base.advanced(by: index)
                    guard JSONByteValidation.validateStringSpan(tailPtr, count: span) else { return nil }
                    bytes.append(contentsOf: UnsafeBufferPointer(start: tailPtr, count: span))
                }
                index = quotePos + 1
                return String(decoding: bytes, as: UTF8.self)
            }
        }
    #else
        private mutating func parseEscapedStringFallback(firstSlash: Int) -> String? {
            var bytes: [UInt8] = []
            var segmentStart = index
            index = firstSlash
            while index < count {
                let b = base[index]
                if b == 0x22 {
                    if index > segmentStart {
                        let len = index - segmentStart
                        let segPtr = base.advanced(by: segmentStart)
                        guard JSONByteValidation.validateStringSpan(segPtr, count: len) else { return nil }
                        bytes.append(contentsOf: UnsafeBufferPointer(start: segPtr, count: len))
                    }
                    index += 1
                    return String(decoding: bytes, as: UTF8.self)
                }
                if b == 0x5C {
                    if index > segmentStart {
                        let len = index - segmentStart
                        let segPtr = base.advanced(by: segmentStart)
                        guard JSONByteValidation.validateStringSpan(segPtr, count: len) else { return nil }
                        bytes.append(contentsOf: UnsafeBufferPointer(start: segPtr, count: len))
                    }
                    index += 1
                    guard appendEscape(into: &bytes) else { return nil }
                    segmentStart = index
                    continue
                }
                if b < 0x20 { return nil }
                index += 1
            }
            return nil
        }
    #endif

    private mutating func appendEscape(into bytes: inout [UInt8]) -> Bool {
        guard index < count else { return false }
        switch base[index] {
        case 0x22: bytes.append(0x22); index += 1; return true // \"
        case 0x5C: bytes.append(0x5C); index += 1; return true // \\
        case 0x2F: bytes.append(0x2F); index += 1; return true // \/
        case 0x62: bytes.append(0x08); index += 1; return true // \b
        case 0x66: bytes.append(0x0C); index += 1; return true // \f
        case 0x6E: bytes.append(0x0A); index += 1; return true // \n
        case 0x72: bytes.append(0x0D); index += 1; return true // \r
        case 0x74: bytes.append(0x09); index += 1; return true // \t
        case 0x75: // \uXXXX
            index += 1
            guard let cu = readHex4() else { return false }
            if cu >= 0xD800 && cu <= 0xDBFF {
                guard index + 6 <= count, base[index] == 0x5C, base[index + 1] == 0x75 else {
                    return false
                }
                index += 2
                guard let low = readHex4(), low >= 0xDC00 && low <= 0xDFFF else { return false }
                let cp: UInt32 = 0x10000 + ((UInt32(cu - 0xD800) << 10) | UInt32(low - 0xDC00))
                bytes.append(0xF0 | UInt8(cp >> 18))
                bytes.append(0x80 | UInt8((cp >> 12) & 0x3F))
                bytes.append(0x80 | UInt8((cp >> 6) & 0x3F))
                bytes.append(0x80 | UInt8(cp & 0x3F))
                return true
            }
            if cu >= 0xDC00 && cu <= 0xDFFF {
                return false
            }
            if cu < 0x80 {
                bytes.append(UInt8(cu))
            } else if cu < 0x800 {
                bytes.append(0xC0 | UInt8(cu >> 6))
                bytes.append(0x80 | UInt8(cu & 0x3F))
            } else {
                bytes.append(0xE0 | UInt8(cu >> 12))
                bytes.append(0x80 | UInt8((cu >> 6) & 0x3F))
                bytes.append(0x80 | UInt8(cu & 0x3F))
            }
            return true
        default:
            return false
        }
    }

    private mutating func readHex4() -> UInt16? {
        guard index + 4 <= count,
            let n0 = JSONByteValidation.hexNibble(base[index]),
            let n1 = JSONByteValidation.hexNibble(base[index + 1]),
            let n2 = JSONByteValidation.hexNibble(base[index + 2]),
            let n3 = JSONByteValidation.hexNibble(base[index + 3])
        else { return nil }
        index += 4
        return (n0 << 12) | (n1 << 8) | (n2 << 4) | n3
    }

    private mutating func parseNumber() -> Value? {
        let tokenStart = index
        var negative = false
        if base[index] == 0x2D {
            negative = true
            index += 1
            guard index < count else { return nil }
        }
        let intStart = index
        let first = base[index]
        guard first >= 0x30 && first <= 0x39 else { return nil }
        var anyNonZeroMantissa = first != 0x30
        if first == 0x30 {
            index += 1
            if index < count, base[index] >= 0x30 && base[index] <= 0x39 { return nil }
        } else {
            index += 1
            while index < count, base[index] >= 0x30 && base[index] <= 0x39 {
                index += 1
            }
        }
        let intEnd = index

        var hasFraction = false
        var allFractionZeros = true
        var fracDigits = 0
        if index < count, base[index] == 0x2E {
            hasFraction = true
            index += 1
            let fracStart = index
            guard index < count, base[index] >= 0x30 && base[index] <= 0x39 else { return nil }
            while index < count, base[index] >= 0x30 && base[index] <= 0x39 {
                if base[index] != 0x30 {
                    allFractionZeros = false
                    anyNonZeroMantissa = true
                }
                index += 1
            }
            fracDigits = index - fracStart
        }

        var hasExponent = false
        if index < count, base[index] == 0x65 || base[index] == 0x45 {
            hasExponent = true
            index += 1
            if index < count, base[index] == 0x2B || base[index] == 0x2D {
                index += 1
            }
            guard index < count, base[index] >= 0x30 && base[index] <= 0x39 else { return nil }
            while index < count, base[index] >= 0x30 && base[index] <= 0x39 {
                index += 1
            }
        }

        let intDigits = intEnd - intStart
        let isExactWholeForm = !hasExponent && (!hasFraction || allFractionZeros)
        // Fast exact integer path (covers plain integers and exact whole-number decimals `< 2^53`).
        if isExactWholeForm {
            if intDigits <= 19, let exactInt = parseExactInt(intStart..<intEnd, negative: negative) {
                // Whole-number decimals with magnitude >= 2^53 (e.g. `9223372036854775807.0`,
                // `-9223372036854775808.0`) can diverge across Foundation versions; fall back
                // to the host JSONDecoder for exact parity.
                if hasFraction && UInt64(exactInt.magnitude) >= 9_007_199_254_740_992 {
                    return nil
                }
                return .int(exactInt)
            }
            // Overflowed Int (e.g. `-9223372036854775809`, `9223372036854775808`):
            // decode directly as Double without calling `Int(exactly:)`, because IEEE 754
            // rounding of `-9223372036854775809` produces `-9223372036854775808.0` (`Int.min`).
            let tokenLen = index - tokenStart
            let str = String(
                decoding: UnsafeBufferPointer(start: base.advanced(by: tokenStart), count: tokenLen),
                as: UTF8.self)
            guard let d = Double(str), d.isFinite else { return nil }
            if hasFraction && d == -9_223_372_036_854_775_808.0 {
                return nil
            }
            return .double(d)
        }

        // Fall back to Foundation for >53-bit exponent literals (e.g. `9007199254740993e0`) so
        // exact integer coercion matches Foundation bit-for-bit.
        if hasExponent && (intDigits + fracDigits) > 15 {
            return nil
        }

        let tokenLen = index - tokenStart
        let str = String(
            decoding: UnsafeBufferPointer(start: base.advanced(by: tokenStart), count: tokenLen),
            as: UTF8.self)
        guard let d = Double(str), d.isFinite else { return nil }
        // Subnormal underflow to zero (e.g. `1e-324`): fall back to Foundation.
        if d == 0.0 && anyNonZeroMantissa {
            return nil
        }
        // Any non-whole-form number (exponent or non-zero fraction) with magnitude in [2^53, 2^63]
        // risks IEEE 754 Double precision loss or rounding onto an exact integer (e.g.
        // `1.00000000000001e17`, `9.22337203685e18`, `9007199254740991.5`, `-9223372036854775809.5`);
        // fall back to Foundation for exact parity.
        if d.magnitude >= 9_007_199_254_740_992.0 && d.magnitude <= 9_223_372_036_854_775_808.0 {
            return nil
        }
        if let exact = Int(exactly: d) {
            return .int(exact)
        }
        return .double(d)
    }

    private func parseExactInt(_ range: Range<Int>, negative: Bool) -> Int? {
        var value: Int = 0
        if negative {
            for p in range {
                let d = Int(base[p] - 0x30)
                let (m, ov1) = value.multipliedReportingOverflow(by: 10)
                let (s, ov2) = m.subtractingReportingOverflow(d)
                if ov1 || ov2 { return nil }
                value = s
            }
        } else {
            for p in range {
                let d = Int(base[p] - 0x30)
                let (m, ov1) = value.multipliedReportingOverflow(by: 10)
                let (s, ov2) = m.addingReportingOverflow(d)
                if ov1 || ov2 { return nil }
                value = s
            }
        }
        return value
    }

    private mutating func readStrictIntValue() -> Int? {
        var negative = false
        if base[index] == 0x2D {
            negative = true
            index += 1
            guard index < count else { return nil }
        }
        let digitStart = index
        let firstDigit = base[index]
        guard firstDigit >= 0x30 && firstDigit <= 0x39 else { return nil }
        if firstDigit == 0x30 {
            index += 1
            if index < count, base[index] >= 0x30 && base[index] <= 0x39 { return nil }
        } else {
            while index < count, base[index] >= 0x30 && base[index] <= 0x39 {
                index += 1
            }
        }
        if index < count, base[index] == 0x2E || base[index] == 0x65 || base[index] == 0x45 {
            return nil
        }
        let digitCount = index - digitStart
        guard digitCount > 0, digitCount <= 19 else { return nil }
        return parseExactInt(digitStart..<index, negative: negative)
    }

    /// Fixed-size 512-bit stack-allocated bitset tracking whether each open container
    /// in `skipValue(depth:)` is an object (`true`) or an array (`false`).
    private struct ContainerKindStack {
        static let capacity = 512

        private var w0: UInt64 = 0
        private var w1: UInt64 = 0
        private var w2: UInt64 = 0
        private var w3: UInt64 = 0
        private var w4: UInt64 = 0
        private var w5: UInt64 = 0
        private var w6: UInt64 = 0
        private var w7: UInt64 = 0

        @inline(__always)
        mutating func setObject(_ isObject: Bool, at level: Int) {
            let mask = UInt64(1) << (level & 63)
            switch level >> 6 {
            case 0: w0 = isObject ? (w0 | mask) : (w0 & ~mask)
            case 1: w1 = isObject ? (w1 | mask) : (w1 & ~mask)
            case 2: w2 = isObject ? (w2 | mask) : (w2 & ~mask)
            case 3: w3 = isObject ? (w3 | mask) : (w3 & ~mask)
            case 4: w4 = isObject ? (w4 | mask) : (w4 & ~mask)
            case 5: w5 = isObject ? (w5 | mask) : (w5 & ~mask)
            case 6: w6 = isObject ? (w6 | mask) : (w6 & ~mask)
            case 7: w7 = isObject ? (w7 | mask) : (w7 & ~mask)
            default: preconditionFailure("ContainerKindStack index out of range")
            }
        }

        @inline(__always)
        func isObject(at level: Int) -> Bool {
            let mask = UInt64(1) << (level & 63)
            switch level >> 6 {
            case 0: return (w0 & mask) != 0
            case 1: return (w1 & mask) != 0
            case 2: return (w2 & mask) != 0
            case 3: return (w3 & mask) != 0
            case 4: return (w4 & mask) != 0
            case 5: return (w5 & mask) != 0
            case 6: return (w6 & mask) != 0
            case 7: return (w7 & mask) != 0
            default: preconditionFailure("ContainerKindStack index out of range")
            }
        }
    }

    /// Iterative zero-heap RFC 8259 value skipper (O(1) stack usage even at `maxDepth = 512`).
    private mutating func skipValue(
        depth initialDepth: Int, maximumDepth: Int = JSONByteValidation.maxDepth
    ) -> Bool {
        guard initialDepth >= 0, index < count else { return false }
        let depthLimit = min(maximumDepth, JSONByteValidation.maxDepth)
        // Fast path for scalars avoids initializing the 64-byte ContainerKindStack.
        switch base[index] {
        case 0x22:
            return skipString()
        case 0x74:
            return matchLiteral(0x74, 0x72, 0x75, 0x65)
        case 0x66:
            return matchLiteral5(0x66, 0x61, 0x6C, 0x73, 0x65)
        case 0x6E:
            return matchLiteral(0x6E, 0x75, 0x6C, 0x6C)
        case 0x2D, 0x30...0x39:
            return skipNumber()
        case 0x7B, 0x5B:
            break
        default:
            return false
        }

        var kinds = ContainerKindStack()
        var openCount = 0
        var inObject = false

        while true {
            guard index < count else { return false }
            switch base[index] {
            case 0x22:
                guard skipString() else { return false }
            case 0x7B:
                guard initialDepth + openCount < depthLimit,
                    openCount < ContainerKindStack.capacity
                else { return false }
                index += 1
                skipWhitespace()
                if index < count, base[index] == 0x7D {
                    index += 1
                } else {
                    kinds.setObject(true, at: openCount)
                    openCount += 1
                    inObject = true
                    guard skipString() else { return false }
                    skipWhitespace()
                    guard index < count, base[index] == 0x3A else { return false }
                    index += 1
                    skipWhitespace()
                    continue
                }
            case 0x5B:
                guard initialDepth + openCount < depthLimit,
                    openCount < ContainerKindStack.capacity
                else { return false }
                index += 1
                skipWhitespace()
                if index < count, base[index] == 0x5D {
                    index += 1
                } else {
                    kinds.setObject(false, at: openCount)
                    openCount += 1
                    inObject = false
                    continue
                }
            case 0x74:
                guard matchLiteral(0x74, 0x72, 0x75, 0x65) else { return false }
            case 0x66:
                guard matchLiteral5(0x66, 0x61, 0x6C, 0x73, 0x65) else { return false }
            case 0x6E:
                guard matchLiteral(0x6E, 0x75, 0x6C, 0x6C) else { return false }
            case 0x2D, 0x30...0x39:
                guard skipNumber() else { return false }
            default:
                return false
            }

            afterValue: while openCount > 0 {
                skipWhitespace()
                guard index < count else { return false }
                let sep = base[index]
                if sep == 0x2C {
                    index += 1
                    skipWhitespace()
                    if inObject {
                        guard skipString() else { return false }
                        skipWhitespace()
                        guard index < count, base[index] == 0x3A else { return false }
                        index += 1
                        skipWhitespace()
                    }
                    break afterValue
                } else if (inObject && sep == 0x7D) || (!inObject && sep == 0x5D) {
                    index += 1
                    openCount -= 1
                    if openCount > 0 {
                        inObject = kinds.isObject(at: openCount - 1)
                    }
                } else {
                    return false
                }
            }
            if openCount == 0 {
                return true
            }
        }
    }

    private mutating func skipString() -> Bool {
        guard index < count, base[index] == 0x22 else { return false }
        index += 1
        #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
            var quotePos = -1
            while index < count {
                if quotePos < index {
                    guard let quotePtr = memchr(base.advanced(by: index), 0x22, count - index) else {
                        return false
                    }
                    quotePos = base.distance(to: quotePtr.assumingMemoryBound(to: UInt8.self))
                }
                let span = quotePos - index
                if span > 0, let slashPtr = memchr(base.advanced(by: index), 0x5C, span) {
                    let slashPos = base.distance(to: slashPtr.assumingMemoryBound(to: UInt8.self))
                    if slashPos > index,
                        !JSONByteValidation.validateStringSpan(base.advanced(by: index), count: slashPos - index)
                    {
                        return false
                    }
                    index = slashPos + 1
                    guard skipEscape() else { return false }
                    continue
                }
                if span > 0, !JSONByteValidation.validateStringSpan(base.advanced(by: index), count: span) {
                    return false
                }
                index = quotePos + 1
                return true
            }
            return false
        #else
            var segmentStart = index
            while index < count {
                let b = base[index]
                if b == 0x22 {
                    if index > segmentStart,
                        !JSONByteValidation.validateStringSpan(base.advanced(by: segmentStart), count: index - segmentStart)
                    {
                        return false
                    }
                    index += 1
                    return true
                }
                if b == 0x5C {
                    if index > segmentStart,
                        !JSONByteValidation.validateStringSpan(base.advanced(by: segmentStart), count: index - segmentStart)
                    {
                        return false
                    }
                    index += 1
                    guard skipEscape() else { return false }
                    segmentStart = index
                    continue
                }
                if b < 0x20 { return false }
                index += 1
            }
            return false
        #endif
    }

    private mutating func skipEscape() -> Bool {
        guard index < count else { return false }
        switch base[index] {
        case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
            index += 1
            return true
        case 0x75:
            index += 1
            guard let cu = readHex4() else { return false }
            if cu >= 0xD800 && cu <= 0xDBFF {
                guard index + 6 <= count, base[index] == 0x5C, base[index + 1] == 0x75 else {
                    return false
                }
                index += 2
                guard let low = readHex4(), low >= 0xDC00 && low <= 0xDFFF else { return false }
                return true
            }
            return !(cu >= 0xDC00 && cu <= 0xDFFF)
        default:
            return false
        }
    }

    private mutating func skipNumber() -> Bool {
        if base[index] == 0x2D {
            index += 1
            guard index < count else { return false }
        }
        let first = base[index]
        guard first >= 0x30 && first <= 0x39 else { return false }
        let intStart = index
        if first == 0x30 {
            index += 1
            if index < count, base[index] >= 0x30 && base[index] <= 0x39 { return false }
        } else {
            while index < count, base[index] >= 0x30 && base[index] <= 0x39 { index += 1 }
        }
        if index - intStart > 19 { return false }
        if index < count, base[index] == 0x2E {
            index += 1
            let fracStart = index
            guard index < count, base[index] >= 0x30 && base[index] <= 0x39 else { return false }
            while index < count, base[index] >= 0x30 && base[index] <= 0x39 { index += 1 }
            if index - fracStart > 18 { return false }
        }
        if index < count, base[index] == 0x65 || base[index] == 0x45 {
            index += 1
            if index < count, base[index] == 0x2B || base[index] == 0x2D { index += 1 }
            let expStart = index
            guard index < count, base[index] >= 0x30 && base[index] <= 0x39 else { return false }
            var expVal = 0
            while index < count, base[index] >= 0x30 && base[index] <= 0x39 {
                if expVal <= 100 { expVal = expVal * 10 + Int(base[index] - 0x30) }
                index += 1
            }
            if index - expStart > 3 || expVal > 100 { return false }
        }
        return true
    }

    private mutating func matchLiteral(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Bool {
        guard index + 4 <= count,
            base[index] == a, base[index + 1] == b, base[index + 2] == c, base[index + 3] == d
        else { return false }
        index += 4
        return true
    }

    private mutating func matchLiteral5(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8, _ e: UInt8) -> Bool {
        guard index + 5 <= count,
            base[index] == a, base[index + 1] == b, base[index + 2] == c,
            base[index + 3] == d, base[index + 4] == e
        else { return false }
        index += 5
        return true
    }
}
