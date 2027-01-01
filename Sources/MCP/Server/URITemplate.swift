import Foundation

/// A compiled RFC 6570 URI template supporting Level-1 `{var}`, reserved
/// `{+var}`, and single-variable path-segment `{/var}` (§3.2.6) expressions
/// for routing `resources/read` requests.
///
/// Matching uses a non-backtracking dynamic-programming NFA simulation over
/// UTF-8 byte positions, guaranteeing O(*n* × *|template|*) worst-case time in
/// the URI byte length *n* (bounded by ``maxURILength``) and template byte
/// length *|template|* (bounded by ``maxTemplateLength`` and ``maxTokenCount``)
/// with no catastrophic backtracking.
///
/// Literal characters that a URI cannot hold, such as non-ASCII text or spaces,
/// match both verbatim and percent-encoded, the form RFC 6570 §3.1 expansion
/// gives them. Only that form matches: lowercase hex digits (`%e3`) and
/// literals that are encoded only in part do not. A URI that fails the verbatim
/// pass is matched a second time against the expanded literals, which at most
/// doubles the matching time.
///
/// Repeated variable names (such as `mirror://{id}/copy/{id}`) require equal
/// decoded values under the deterministic leftmost non-backtracking match
/// rather than performing general backreference search, preserving linear-time
/// guarantees.
struct URITemplate: Sendable, Equatable {
    /// A parsed unit of a URI template.
    enum Token: Sendable, Equatable {
        /// A literal UTF-8 byte sequence that must match verbatim.
        case literal([UInt8])
        /// A variable expression: `{name}` (`reserved == false`, single segment
        /// without `/`) or `{+name}` (`reserved == true`, multi-segment).
        case variable(name: String, reserved: Bool)
    }

    private enum ParsedExpression {
        case variable(name: String, reserved: Bool)
        case pathSegment(name: String)
    }

    /// Maximum accepted URI length in UTF-8 bytes; longer URIs fail to match
    /// immediately before allocating matching tables.
    static let maxURILength = 8192
    /// Maximum accepted template length in UTF-8 bytes; longer templates fail
    /// closed with `isValid == false`.
    static let maxTemplateLength = 4096
    /// Maximum accepted token count (literals plus variables); templates with
    /// more tokens fail closed with `isValid == false`.
    static let maxTokenCount = 128

    private static let slash = UInt8(ascii: "/")
    private static let openBrace = UInt8(ascii: "{")
    private static let closeBrace = UInt8(ascii: "}")

    /// The original URI template string.
    let rawTemplate: String
    /// The parsed sequence of literal and variable tokens.
    let tokens: [Token]
    /// `tokens` with literals as RFC 6570 §3.1 expands them, or `nil` when
    /// expansion leaves every literal unchanged.
    private let expandedTokens: [Token]?
    /// The UTF-8 byte length of the leading literal prefix, used for
    /// longest-literal-prefix matching priority.
    let literalPrefixLength: Int
    /// The minimum UTF-8 byte length any matching URI must have.
    private let minimumLength: Int
    /// The number of `.variable` tokens in `tokens`.
    private let variableCount: Int
    /// Whether the template parsed cleanly with only supported RFC 6570 expressions.
    let isValid: Bool

    /// Compiles `template` into a matcher.
    ///
    /// Malformed or oversized templates (exceeding ``maxTemplateLength`` or
    /// ``maxTokenCount``, unclosed braces, nested braces, empty expressions,
    /// invalid variable names, or unsupported RFC 6570 operators) produce a
    /// template with `isValid == false` that safely matches no URIs.
    init(_ template: String) {
        self.rawTemplate = template

        let bytes = Array(template.utf8)
        guard bytes.count <= Self.maxTemplateLength else {
            self.tokens = []
            self.expandedTokens = nil
            self.isValid = false
            self.literalPrefixLength = 0
            self.minimumLength = 0
            self.variableCount = 0
            return
        }

        var parsed: [Token] = []
        var literalBuffer: [UInt8] = []
        var valid = true
        var index = 0

        while index < bytes.count {
            let byte = bytes[index]
            if byte == Self.closeBrace {
                valid = false
                break
            }
            if byte == Self.openBrace {
                index += 1
                let exprStart = index
                while index < bytes.count && bytes[index] != Self.closeBrace && bytes[index] != Self.openBrace {
                    index += 1
                }
                guard index < bytes.count, bytes[index] == Self.closeBrace else {
                    valid = false
                    break
                }
                let exprBytes = bytes[exprStart..<index]
                index += 1  // consume '}'

                guard let expression = Self.parseExpression(exprBytes) else {
                    valid = false
                    break
                }
                switch expression {
                case .variable(let name, let reserved):
                    if !literalBuffer.isEmpty {
                        parsed.append(.literal(literalBuffer))
                        literalBuffer.removeAll(keepingCapacity: true)
                        if parsed.count > Self.maxTokenCount {
                            valid = false
                        }
                    }
                    if valid {
                        parsed.append(.variable(name: name, reserved: reserved))
                        if parsed.count > Self.maxTokenCount {
                            valid = false
                        }
                    }
                case .pathSegment(let name):
                    literalBuffer.append(Self.slash)
                    parsed.append(.literal(literalBuffer))
                    literalBuffer.removeAll(keepingCapacity: true)
                    if parsed.count > Self.maxTokenCount {
                        valid = false
                    }
                    if valid {
                        parsed.append(.variable(name: name, reserved: false))
                        if parsed.count > Self.maxTokenCount {
                            valid = false
                        }
                    }
                }
                if !valid {
                    break
                }
            } else {
                literalBuffer.append(byte)
                index += 1
            }
        }

        if valid && !literalBuffer.isEmpty {
            parsed.append(.literal(literalBuffer))
            if parsed.count > Self.maxTokenCount {
                valid = false
            }
        }

        if valid {
            self.tokens = parsed
            let expanded = parsed.map { token -> Token in
                guard case .literal(let literal) = token else { return token }
                return .literal(Self.expandLiteral(literal))
            }
            self.expandedTokens = expanded == parsed ? nil : expanded
            self.isValid = true
            if case .literal(let prefix)? = parsed.first {
                self.literalPrefixLength = prefix.count
            } else {
                self.literalPrefixLength = 0
            }
            var minLen = 0
            var varCount = 0
            for token in parsed {
                switch token {
                case .literal(let lit):
                    minLen += lit.count
                case .variable:
                    minLen += 1
                    varCount += 1
                }
            }
            self.minimumLength = minLen
            self.variableCount = varCount
        } else {
            self.tokens = []
            self.expandedTokens = nil
            self.isValid = false
            self.literalPrefixLength = 0
            self.minimumLength = 0
            self.variableCount = 0
        }
    }

    /// Matches `uri` against this template and returns percent-decoded variable
    /// bindings on success, or `nil` when `uri` does not match or exceeds
    /// ``maxURILength``.
    func match(_ uri: String) -> [String: String]? {
        matchWithStepCount(uri).variables
    }

    /// Matches `uri` against this template and returns both the matched
    /// variable bindings and the number of DP state transitions evaluated.
    func matchWithStepCount(_ uri: String) -> (variables: [String: String]?, steps: Int) {
        guard isValid else { return (nil, 0) }

        let verbatim = match(uri, against: tokens)
        guard verbatim.variables == nil, let expandedTokens else { return verbatim }
        let expanded = match(uri, against: expandedTokens)
        return (expanded.variables, verbatim.steps + expanded.steps)
    }

    /// Matches `uri` against `candidateTokens`, which is either ``tokens`` or
    /// `expandedTokens`.
    private func match(_ uri: String, against candidateTokens: [Token]) -> (variables: [String: String]?, steps: Int) {
        let n = uri.utf8.count
        guard n <= Self.maxURILength, n >= minimumLength else { return (nil, 0) }

        if candidateTokens.isEmpty {
            return (n == 0 ? [:] : nil, 0)
        }

        // Fast literal prefix check before copying URI bytes or allocating DP tables.
        if case .literal(let prefix) = candidateTokens[0] {
            guard uri.utf8.starts(with: prefix) else { return (nil, 0) }
            if candidateTokens.count == 1 {
                return (n == prefix.count ? [:] : nil, 0)
            }
        }

        let bytes = Array(uri.utf8)

        // Fast literal suffix check before allocating DP tables.
        if case .literal(let suffix) = candidateTokens[candidateTokens.count - 1] {
            guard n >= suffix.count, bytes[(n - suffix.count)..<n].elementsEqual(suffix) else {
                return (nil, 0)
            }
        }

        // Predecessor rows are allocated only for `.variable` tokens; literal
        // spans are reconstructed directly via `pos - literal.count`.
        var variablePredecessors = [[Int32]](repeating: [], count: variableCount)
        var reachable = [Bool](repeating: false, count: n + 1)
        reachable[0] = true
        var nextVariableIndex = 0
        var steps = 0

        for token in candidateTokens {
            var nextReachable = [Bool](repeating: false, count: n + 1)
            var anyReachable = false

            switch token {
            case .literal(let literal):
                let litLen = literal.count
                if litLen <= n {
                    for pos in 0...(n - litLen) where reachable[pos] {
                        steps += 1
                        let end = pos + litLen
                        if !nextReachable[end] && bytes[pos..<end].elementsEqual(literal) {
                            nextReachable[end] = true
                            anyReachable = true
                        }
                    }
                }

            case .variable(_, let reserved):
                var prev = [Int32](repeating: -1, count: n + 1)
                var activeStart: Int32?
                for i in 0...n {
                    steps += 1
                    if let start = activeStart {
                        // Only split at valid UTF-8 scalar boundaries so adjacent variables
                        // never bisect a multi-byte character.
                        if i == n || (bytes[i] & 0xC0) != 0x80 {
                            nextReachable[i] = true
                            prev[i] = start
                            anyReachable = true
                        }
                    }
                    if !reserved && i < n && bytes[i] == Self.slash {
                        activeStart = nil
                    } else if activeStart == nil && reachable[i] {
                        activeStart = Int32(i)
                    }
                }
                variablePredecessors[nextVariableIndex] = prev
                nextVariableIndex += 1
            }

            guard anyReachable else { return (nil, steps) }
            reachable = nextReachable
        }

        guard reachable[n] else { return (nil, steps) }

        // Reconstruct matched variable spans from end to start.
        var variables: [String: String] = [:]
        var pos = n
        var varIndex = variableCount - 1
        for tokenIndex in stride(from: candidateTokens.count - 1, through: 0, by: -1) {
            switch candidateTokens[tokenIndex] {
            case .literal(let literal):
                guard pos >= literal.count else { return (nil, steps) }
                pos -= literal.count
            case .variable(let name, _):
                let start = Int(variablePredecessors[varIndex][pos])
                guard start >= 0 else { return (nil, steps) }
                let raw = String(decoding: bytes[start..<pos], as: UTF8.self)
                guard let decoded = raw.removingPercentEncoding else { return (nil, steps) }
                if let existing = variables[name], !existing.isExactly(decoded) {
                    return (nil, steps)
                }
                variables[name] = decoded
                pos = start
                varIndex -= 1
            }
        }

        return (variables, steps)
    }

    /// Percent-encodes the bytes of a literal that are not allowed in a URI, as
    /// RFC 6570 §3.1 literal expansion does. Reserved and unreserved characters
    /// and existing percent-encoded triplets are kept.
    static func expandLiteral(_ literal: [UInt8]) -> [UInt8] {
        let hexDigits = Array("0123456789ABCDEF".utf8)
        var expanded: [UInt8] = []
        expanded.reserveCapacity(literal.count)
        for (index, byte) in literal.enumerated() {
            let isTriplet =
                byte == UInt8(ascii: "%") && index + 2 < literal.count
                && isHexDigit(literal[index + 1]) && isHexDigit(literal[index + 2])
            if isTriplet || isURICharacter(byte) {
                expanded.append(byte)
            } else {
                expanded.append(UInt8(ascii: "%"))
                expanded.append(hexDigits[Int(byte >> 4)])
                expanded.append(hexDigits[Int(byte & 0x0F)])
            }
        }
        return expanded
    }

    /// Whether `b` is an RFC 3986 reserved or unreserved character.
    private static func isURICharacter(_ b: UInt8) -> Bool {
        isVarChar(b) || "-.~:/?#[]@!$&'()*+,;=".utf8.contains(b)
    }

    /// Parses the inside of `{...}` as a Level-1 `varname`, reserved `+varname`,
    /// or RFC 6570 §3.2.6 path-segment `/varname`.
    private static func parseExpression(_ expr: ArraySlice<UInt8>) -> ParsedExpression? {
        guard let first = expr.first else { return nil }
        if first == UInt8(ascii: "+") {
            let nameSlice = expr.dropFirst()
            guard isValidVariableName(nameSlice) else { return nil }
            return .variable(name: String(decoding: nameSlice, as: UTF8.self), reserved: true)
        }
        if first == Self.slash {
            let nameSlice = expr.dropFirst()
            guard isValidVariableName(nameSlice) else { return nil }
            return .pathSegment(name: String(decoding: nameSlice, as: UTF8.self))
        }
        guard isValidVariableName(expr) else { return nil }
        return .variable(name: String(decoding: expr, as: UTF8.self), reserved: false)
    }

    /// Validates an RFC 6570 §2.3 `varname` (`varchar *( ["."] varchar )`).
    private static func isValidVariableName(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard !bytes.isEmpty else { return false }
        var index = bytes.startIndex
        var expectSegmentChar = true
        while index < bytes.endIndex {
            let b = bytes[index]
            if b == UInt8(ascii: ".") {
                // Dots may separate segments, not lead, trail, or repeat.
                if expectSegmentChar { return false }
                expectSegmentChar = true
                index = bytes.index(after: index)
            } else if b == UInt8(ascii: "%") {
                // RFC 6570 allows pct-encoded (`%` HEXDIG HEXDIG) in varchar.
                let next1 = bytes.index(after: index)
                guard next1 < bytes.endIndex else { return false }
                let next2 = bytes.index(after: next1)
                guard next2 < bytes.endIndex else { return false }
                guard isHexDigit(bytes[next1]) && isHexDigit(bytes[next2]) else { return false }
                expectSegmentChar = false
                index = bytes.index(after: next2)
            } else if isVarChar(b) {
                expectSegmentChar = false
                index = bytes.index(after: index)
            } else {
                return false
            }
        }
        return !expectSegmentChar
    }

    private static func isVarChar(_ b: UInt8) -> Bool {
        (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z"))
            || (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
            || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
            || b == UInt8(ascii: "_")
    }

    private static func isHexDigit(_ b: UInt8) -> Bool {
        (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
            || (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "F"))
            || (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "f"))
    }
}
