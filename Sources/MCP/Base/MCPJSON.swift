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

    /// Must not exceed `Scanner.ContainerKindStack.capacity` (512).
    private static let maxDepth = Scanner.ContainerKindStack.capacity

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
            var scanner = Scanner(base: base, count: raw.count, data: data)
            return scanner.scanTopLevel(inspectParams: inspectParams)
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

    private struct Scanner {
        let base: UnsafePointer<UInt8>
        let count: Int
        let data: Data
        var index: Int = 0

        mutating func scanTopLevel(inspectParams: Bool) -> ScannedMessage? {
            skipWhitespace()
            guard index < count, base[index] == 0x7B else { return nil } // '{'
            index += 1
            skipWhitespace()

            var result = ScannedMessage()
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
                        guard let s = readStringValue() else { return nil }
                        result.jsonrpcIs2_0 = (s == "2.0")
                    } else {
                        guard skipValue(depth: 1) else { return nil }
                    }
                case "id":
                    result.hasID = true
                    let start = index
                    let b = base[index]
                    if b == 0x22 { // '"'
                        guard let s = readStringValue() else { return nil }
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
                        guard let s = readStringValue() else { return nil }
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

        private mutating func scanParamsObject(into result: inout ScannedMessage) -> Bool {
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
                        guard let s = readStringValue() else { return false }
                        result.paramsName = s
                    } else {
                        guard skipValue(depth: 2) else { return false }
                    }
                case "uri":
                    if base[index] == 0x22 {
                        guard let s = readStringValue() else { return false }
                        result.paramsURI = s
                    } else {
                        guard skipValue(depth: 2) else { return false }
                    }
                case "taskId":
                    if base[index] == 0x22 {
                        guard let s = readStringValue() else { return false }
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

        private mutating func scanMetaObject(into result: inout ScannedMessage) -> Bool {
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
                        guard let s = readStringValue() else { return false }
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

        /// Reads a JSON object key string that contains no backslash escapes or control bytes.
        /// Returns `nil` if the key has escapes or invalid UTF-8 (triggering safe fallback to `JSONDecoder`).
        private mutating func readUnescapedKey() -> String? {
            guard index < count, base[index] == 0x22 else { return nil }
            let start = index + 1
            #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
                guard let quotePtr = memchr(base.advanced(by: start), 0x22, count - start) else { return nil }
                let end = base.distance(to: quotePtr.assumingMemoryBound(to: UInt8.self))
                let len = end - start
                if len > 0, memchr(base.advanced(by: start), 0x5C, len) != nil {
                    return nil
                }
                if len > 0, !Self.validateStringSpan(base.advanced(by: start), count: len) {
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
                if len > 0, !Self.validateStringSpan(base.advanced(by: start), count: len) {
                    return nil
                }
            #endif
            index = end + 1
            return String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: len), as: UTF8.self)
        }

        /// Reads a JSON string value, decoding escapes via `JSONDecoder` only when a backslash is present.
        private mutating func readStringValue() -> String? {
            guard index < count, base[index] == 0x22 else { return nil }
            let tokenStart = index
            guard let hasEscape = skipStringReturningEscapeFlag() else { return nil }
            let tokenEnd = index
            if !hasEscape {
                let len = (tokenEnd - 1) - (tokenStart + 1)
                return String(
                    decoding: UnsafeBufferPointer(start: base.advanced(by: tokenStart + 1), count: len),
                    as: UTF8.self)
            }
            let sliceStart = data.startIndex + tokenStart
            let sliceEnd = data.startIndex + tokenEnd
            return try? JSONDecoder().decode(String.self, from: data[sliceStart..<sliceEnd])
        }

        /// Parses a strict JSON integer (no fraction or exponent) into `Int`.
        private mutating func readStrictIntValue() -> Int? {
            let start = index
            var negative = false
            if base[index] == 0x2D {
                negative = true
                index += 1
                guard index < count else { return nil }
            }
            let firstDigit = base[index]
            guard firstDigit >= 0x30 && firstDigit <= 0x39 else { return nil }
            if firstDigit == 0x30 {
                index += 1
                // Leading zero cannot be followed by another digit.
                if index < count, base[index] >= 0x30 && base[index] <= 0x39 { return nil }
            } else {
                while index < count, base[index] >= 0x30 && base[index] <= 0x39 {
                    index += 1
                }
            }
            // Reject fractional or exponent numbers from the fast Int path so JSONDecoder handles them.
            if index < count, base[index] == 0x2E || base[index] == 0x65 || base[index] == 0x45 {
                return nil
            }
            // Handle `-0` conservatively via fallback or 0.
            let digitStart = negative ? start + 1 : start
            let digitCount = index - digitStart
            guard digitCount > 0, digitCount <= 19 else { return nil }
            var value: Int = 0
            if negative {
                for p in digitStart..<index {
                    let d = Int(base[p] - 0x30)
                    let (m, ov1) = value.multipliedReportingOverflow(by: 10)
                    let (s, ov2) = m.subtractingReportingOverflow(d)
                    if ov1 || ov2 { return nil }
                    value = s
                }
            } else {
                for p in digitStart..<index {
                    let d = Int(base[p] - 0x30)
                    let (m, ov1) = value.multipliedReportingOverflow(by: 10)
                    let (s, ov2) = m.addingReportingOverflow(d)
                    if ov1 || ov2 { return nil }
                    value = s
                }
            }
            return value
        }

        /// Fixed-size 512-bit stack-allocated bitset tracking whether each open container
        /// in `skipValue(depth:)` is an object (`true`) or an array (`false`).
        struct ContainerKindStack {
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

        private mutating func skipValue(depth initialDepth: Int) -> Bool {
            guard initialDepth >= 0, index < count else { return false }
            // Fast path for scalars avoids initializing the 64-byte ContainerKindStack.
            switch base[index] {
            case 0x22: // '"'
                return skipStringReturningEscapeFlag() != nil
            case 0x74: // true
                return matchLiteral(0x74, 0x72, 0x75, 0x65)
            case 0x66: // false
                return matchLiteral5(0x66, 0x61, 0x6C, 0x73, 0x65)
            case 0x6E: // null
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
                case 0x22: // '"'
                    guard skipStringReturningEscapeFlag() != nil else { return false }
                case 0x7B: // '{'
                    guard initialDepth + openCount < TopLevelJSONScanner.maxDepth,
                        openCount < ContainerKindStack.capacity
                    else { return false }
                    index += 1
                    skipWhitespace()
                    if index < count && base[index] == 0x7D {
                        index += 1
                    } else {
                        kinds.setObject(true, at: openCount)
                        openCount += 1
                        inObject = true
                        guard skipStringReturningEscapeFlag() != nil else { return false }
                        skipWhitespace()
                        guard index < count, base[index] == 0x3A else { return false }
                        index += 1
                        skipWhitespace()
                        continue
                    }
                case 0x5B: // '['
                    guard initialDepth + openCount < TopLevelJSONScanner.maxDepth,
                        openCount < ContainerKindStack.capacity
                    else { return false }
                    index += 1
                    skipWhitespace()
                    if index < count && base[index] == 0x5D {
                        index += 1
                    } else {
                        kinds.setObject(false, at: openCount)
                        openCount += 1
                        inObject = false
                        continue
                    }
                case 0x74: // true
                    guard matchLiteral(0x74, 0x72, 0x75, 0x65) else { return false }
                case 0x66: // false
                    guard matchLiteral5(0x66, 0x61, 0x6C, 0x73, 0x65) else { return false }
                case 0x6E: // null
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
                    if sep == 0x2C { // ','
                        index += 1
                        skipWhitespace()
                        if inObject {
                            guard skipStringReturningEscapeFlag() != nil else { return false }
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

        /// Validates that `ptr[0..<len]` contains no unescaped JSON control bytes (`< 0x20`) and
        /// is strictly valid UTF-8 (RFC 3629). Uses SWAR to scan 8 ASCII bytes per iteration.
        private static func validateStringSpan(_ ptr: UnsafePointer<UInt8>, count len: Int) -> Bool {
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
        private static func validateUTF8NoControl(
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
        private static func hexNibble(_ byte: UInt8) -> UInt16? {
            if byte >= 0x30 && byte <= 0x39 { return UInt16(byte - 0x30) }
            if byte >= 0x41 && byte <= 0x46 { return UInt16(byte - 0x41 + 10) }
            if byte >= 0x61 && byte <= 0x66 { return UInt16(byte - 0x61 + 10) }
            return nil
        }

        private mutating func readHex4() -> UInt16? {
            guard index + 4 <= count,
                let n0 = Self.hexNibble(base[index]),
                let n1 = Self.hexNibble(base[index + 1]),
                let n2 = Self.hexNibble(base[index + 2]),
                let n3 = Self.hexNibble(base[index + 3])
            else { return nil }
            index += 4
            return (n0 << 12) | (n1 << 8) | (n2 << 4) | n3
        }

        /// Skips a `\uXXXX` escape (already past `\u`), rejecting unpaired UTF-16 surrogates.
        private mutating func skipUnicodeEscape() -> Bool {
            guard let codeUnit = readHex4() else { return false }
            if codeUnit >= 0xD800 && codeUnit <= 0xDBFF {
                guard index + 6 <= count, base[index] == 0x5C, base[index + 1] == 0x75 else {
                    return false
                }
                index += 2
                guard let low = readHex4(), low >= 0xDC00 && low <= 0xDFFF else { return false }
                return true
            }
            if codeUnit >= 0xDC00 && codeUnit <= 0xDFFF {
                return false
            }
            return true
        }

        /// Skips a JSON string starting at `"` using `memchr`. Returns `true` if any `\` escape was seen,
        /// `false` if unescaped, or `nil` if malformed.
        private mutating func skipStringReturningEscapeFlag() -> Bool? {
            guard index < count, base[index] == 0x22 else { return nil }
            index += 1
            var sawEscape = false
            #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
                var quotePos = -1
                while index < count {
                    if quotePos < index {
                        let remaining = count - index
                        guard let quotePtr = memchr(base.advanced(by: index), 0x22, remaining) else {
                            return nil
                        }
                        quotePos = base.distance(to: quotePtr.assumingMemoryBound(to: UInt8.self))
                    }
                    let span = quotePos - index
                    if span > 0, let slashPtr = memchr(base.advanced(by: index), 0x5C, span) {
                        sawEscape = true
                        let slashPos = base.distance(to: slashPtr.assumingMemoryBound(to: UInt8.self))
                        if slashPos > index, !Self.validateStringSpan(base.advanced(by: index), count: slashPos - index) {
                            return nil
                        }
                        index = slashPos + 1
                        guard index < count else { return nil }
                        let esc = base[index]
                        switch esc {
                        case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                            index += 1
                        case 0x75: // \uXXXX
                            index += 1
                            guard skipUnicodeEscape() else { return nil }
                        default:
                            return nil
                        }
                        continue
                    }
                    if span > 0, !Self.validateStringSpan(base.advanced(by: index), count: span) {
                        return nil
                    }
                    index = quotePos + 1
                    return sawEscape
                }
                return nil
            #else
                var segmentStart = index
                while index < count {
                    let b = base[index]
                    if b == 0x22 {
                        if index > segmentStart,
                            !Self.validateStringSpan(base.advanced(by: segmentStart), count: index - segmentStart)
                        {
                            return nil
                        }
                        index += 1
                        return sawEscape
                    }
                    if b == 0x5C {
                        sawEscape = true
                        if index > segmentStart,
                            !Self.validateStringSpan(base.advanced(by: segmentStart), count: index - segmentStart)
                        {
                            return nil
                        }
                        index += 1
                        guard index < count else { return nil }
                        let esc = base[index]
                        switch esc {
                        case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                            index += 1
                        case 0x75:
                            index += 1
                            guard skipUnicodeEscape() else { return nil }
                        default:
                            return nil
                        }
                        segmentStart = index
                        continue
                    }
                    if b < 0x20 { return nil }
                    index += 1
                }
                return nil
            #endif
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
                // RFC 8259 §6: leading zero cannot be followed by another digit.
                if index < count && base[index] >= 0x30 && base[index] <= 0x39 { return false }
            } else {
                while index < count && base[index] >= 0x30 && base[index] <= 0x39 { index += 1 }
            }
            let intDigits = index - intStart
            // Stay strictly inside NSDecimal (38-digit mantissa, exponent -128...127) and
            // IEEE 754 Double bounds on both Darwin and Linux; larger/extreme literals fall
            // back to Foundation. 19 integer digits covers all Int64/UInt64 values; 18
            // fractional digits covers full Double precision with 37 total digits max.
            if intDigits > 19 { return false }
            if index < count && base[index] == 0x2E {
                index += 1
                let fracStart = index
                guard index < count && base[index] >= 0x30 && base[index] <= 0x39 else { return false }
                while index < count && base[index] >= 0x30 && base[index] <= 0x39 { index += 1 }
                if index - fracStart > 18 { return false }
            }
            if index < count && (base[index] == 0x65 || base[index] == 0x45) {
                index += 1
                if index < count && (base[index] == 0x2B || base[index] == 0x2D) {
                    index += 1
                }
                let expStart = index
                guard index < count && base[index] >= 0x30 && base[index] <= 0x39 else { return false }
                var expVal = 0
                while index < count && base[index] >= 0x30 && base[index] <= 0x39 {
                    if expVal <= 100 {
                        expVal = expVal * 10 + Int(base[index] - 0x30)
                    }
                    index += 1
                }
                // Reject >= 4-digit exponents (including leading-zero forms like `1e+0001`) and
                // |exponent| > 100 so effective decimal exponent stays within -118...+118.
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
}
