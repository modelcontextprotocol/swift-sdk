// Checks that every public declaration of the MCP module has a doc comment and
// that no available public name or parameter label starts with an underscore.
//
//   swift scripts/doc-coverage.swift               list violations; fail if any
//   swift scripts/doc-coverage.swift --self-test   run inline fixture tests
//
// A declaration is `public` or `open` in Sources/MCP, a `case` of a public
// enum, or a requirement of a public protocol: cases and protocol requirements
// take no access modifier and inherit the access of their enclosing type.
// Cases of `private`, `internal` or `package` enums (`CodingKeys`) and members
// of non-public protocols are not checked, nor are the cases of `switch`
// statements. Exempt from doc comments are the members that conformances
// define and DocC documents from the protocol: Codable, Equatable, Hashable
// and RawRepresentable members, literal initializers, descriptions,
// `AsyncSequence` plumbing, and the `name` and `Parameters` / `Result` of
// `Method` and `Notification` types.
//
// Underscored public names (`public var _meta`, `public func _helper`) and
// underscored argument labels (`init(_meta: ...)`) are rejected because the
// symbol graph extractor (and DocC) omits underscored declarations, and Swift
// API Design Guidelines reserve `_` prefixes for implementation details.
// Exempt from the underscore check are enum case labels, `@available(*,
// unavailable)` tombstones, `@_` attributes, bare `_` unlabeled parameters,
// and non-public declarations.
//
// The scan reads lines, not a syntax tree: it finds enum and protocol bodies
// by counting braces outside string literals and comments, and skips the lines
// of multi-line string literals.

import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let sources = root.appendingPathComponent("Sources/MCP")

let declaration = try NSRegularExpression(
    pattern: #"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:public|open)\s+(?:(?:static|final|override|nonisolated|mutating|indirect|convenience|required|private\(set\)|internal\(set\))\s+)*(func|var|let|init|subscript|enum|struct|class|actor|protocol|typealias)\b"#)
let protocolRequirement = try NSRegularExpression(
    pattern: #"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:static|nonisolated|mutating|optional)\s+)*(func|var|let|init|subscript|associatedtype|typealias)\b"#)
let exempt = try NSRegularExpression(
    pattern: #"init\(from decoder|func encode\(to encoder|static func (==|~=|<)|func hash\(into|var (description|debugDescription|errorDescription|failureReason|recoverySuggestion)\b|let rawValue|init\((rawValue|stringLiteral|integerLiteral|floatLiteral|booleanLiteral|nilLiteral|arrayLiteral|dictionaryLiteral|stringInterpolation|unicodeScalarLiteral|extendedGraphemeClusterLiteral)\b|func makeAsyncIterator|func next\(\)|typealias (Element|AsyncIterator|RawValue|Parameters|Result|ArrayLiteralElement|Key|Value|StringLiteralType|IntegerLiteralType)\b|static let name(: String)? ="#)
/// A type declaration (`enum`, `protocol`, `struct`, `class`, `actor`);
/// group 1 is the access modifier (if any), group 2 is the keyword.
let typeDeclaration = try NSRegularExpression(
    pattern: #"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(public|open|package|internal|fileprivate|private)\s+)?(?:(?:final|indirect|nonisolated)\s+)*(enum|protocol|struct|class|actor)\s+\w"#)
/// Captures the declared name of a public/open declaration (group 1) or protocol requirement.
let publicDeclaredName = try NSRegularExpression(
    pattern: #"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:public|open)\s+(?:(?:static|final|override|nonisolated|mutating|indirect|convenience|required|private\(set\)|internal\(set\))\s+)*(?:func|var|let|enum|struct|class|actor|protocol|typealias)\s+(`?[A-Za-z_]\w*`?)"#)
let protocolDeclaredName = try NSRegularExpression(
    pattern: #"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:static|nonisolated|mutating|optional)\s+)*(?:func|var|let|associatedtype|typealias)\s+(`?[A-Za-z_]\w*`?)"#)
/// Matches an argument label starting with `_` followed by a word character
/// at the start of a single split parameter: `_meta:`, `_meta x:`.
/// A bare `_` followed by space (`_ x: Int`) does NOT match.
let underscoredLabel = try NSRegularExpression(
    pattern: #"^\s*(_[A-Za-z0-9_]+)(?:\s+[A-Za-z_]\w*)?\s*:"#)
/// String literals, raw (`#"…"#`) or not, so that braces and tokens in them are ignored.
let stringLiteral = try NSRegularExpression(pattern: ##"#"(?:[^"]|"(?!#))*"#|"(?:[^"\\]|\\.)*""##)

enum ScopeKind {
    case publicEnum
    case publicProtocol
    case nonPublicType
    case other
}

func matches(_ regex: NSRegularExpression, _ line: String) -> Bool {
    regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
}

/// The line without its string literals and its `//` comment.
func code(_ line: String) -> String {
    let stripped = stringLiteral.stringByReplacingMatches(
        in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "\"\"")
    guard let comment = stripped.range(of: "//") else { return stripped }
    return String(stripped[..<comment.lowerBound])
}

func count(_ character: Character, in line: String) -> Int {
    code(line).filter { $0 == character }.count
}

/// The first line of the attribute that ends on line `end`, when its
/// arguments span several lines: walking up from `end`, the parentheses
/// balance on a line that starts with `@`, at most 8 lines up.
func attributeStart(endingAt end: Int, in lines: [String]) -> Int? {
    var depth = 0
    for index in stride(from: end, through: max(0, end - 8), by: -1) {
        let text = lines[index].trimmingCharacters(in: .whitespaces)
        depth += count(")", in: text) - count("(", in: text)
        if text.hasPrefix("@") { return depth == 0 && index < end ? index : nil }
        if depth <= 0 { return nil }
    }
    return nil
}

/// Returns the contiguous attribute block lines directly above line `index`
/// (plus any inline attributes on line `index` itself), and the index of the
/// line immediately above those attributes.
func attributeBlock(for index: Int, in lines: [String]) -> (attributesText: String, aboveIndex: Int) {
    var previous = index - 1
    var attrLines: [String] = []
    while previous >= 0 {
        let text = lines[previous].trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("@") {
            attrLines.append(text)
            previous -= 1
        } else if let start = attributeStart(endingAt: previous, in: lines) {
            for k in start...previous {
                attrLines.append(lines[k].trimmingCharacters(in: .whitespaces))
            }
            previous = start - 1
        } else {
            break
        }
    }
    attrLines.append(lines[index].trimmingCharacters(in: .whitespaces))
    return (attrLines.joined(separator: " "), previous)
}

/// Whether the declaration on line `index` has a doc comment above it,
/// past its attributes.
func isDocumented(_ index: Int, in lines: [String]) -> Bool {
    let (_, previous) = attributeBlock(for: index, in: lines)
    let above = previous >= 0 ? lines[previous].trimmingCharacters(in: .whitespaces) : ""
    return above.hasPrefix("///") || above.hasSuffix("*/")
}

/// Whether the declaration on line `index` is marked `@available(*, unavailable, ...)`.
func isUnavailable(_ index: Int, in lines: [String]) -> Bool {
    let (attrs, _) = attributeBlock(for: index, in: lines)
    return attrs.range(
        of: #"@available\(\s*\*,\s*unavailable\b"#, options: .regularExpression) != nil
}

/// Joins the declaration starting at `index` across continuation lines until
/// its top-level parameter list `(...)` closes (if it has one).
func joinedSignature(startingAt index: Int, in lines: [String]) -> String {
    let first = code(lines[index])
    let hasCallable =
        first.range(
            of: #"\b(?:func\s+[^(\s<]+|init[?!]?|subscript)(?=[\s<(]|$)"#,
            options: .regularExpression) != nil
    if !hasCallable {
        return first
    }
    var parts: [String] = []
    var parenDepth = 0
    var angleDepth = 0
    var seenOpenParen = false
    for i in index..<min(lines.count, index + 40) {
        let piece = code(lines[i])
        parts.append(piece)
        let scanSlice: Substring
        if i == index,
            let kwRange = piece.range(
                of: #"\b(?:func\s+[^(\s<]+|init[?!]?|subscript)(?=[\s<(]|$)"#,
                options: .regularExpression)
        {
            scanSlice = piece[kwRange.upperBound...]
        } else {
            scanSlice = piece[...]
        }
        var previous: Character? = nil
        for ch in scanSlice {
            if ch == "(" {
                parenDepth += 1
                if angleDepth == 0 {
                    seenOpenParen = true
                }
            } else if ch == ")" {
                parenDepth = max(0, parenDepth - 1)
            } else if ch == "<" && parenDepth == 0 {
                angleDepth += 1
            } else if ch == ">" && previous != "-" && parenDepth == 0 && angleDepth > 0 {
                angleDepth -= 1
            } else if ch == "{" && parenDepth == 0 && angleDepth == 0 {
                return parts.joined(separator: " ")
            }
            previous = ch
        }
        if seenOpenParen && parenDepth == 0 && angleDepth == 0 {
            break
        }
        if !seenOpenParen && angleDepth == 0 {
            let trimmed = piece.trimmingCharacters(in: .whitespaces)
            if i > index && !trimmed.hasSuffix(",") && !trimmed.hasSuffix(">") {
                break
            }
        }
    }
    return parts.joined(separator: " ")
}

/// Extracts the text inside the first balanced `(...)` after the declaration
/// keyword (`func`, `init`, `subscript`), ignoring `@attribute(...)`, `private(set)`,
/// and arbitrarily nested generic `<...>` clauses.
func parameterListText(in signature: String) -> String? {
    guard let kwRange = signature.range(
        of: #"\b(?:func\s+[^(\s<]+|init[?!]?|subscript)(?=[\s<(])"#,
        options: .regularExpression)
    else { return nil }
    var i = kwRange.upperBound
    while i < signature.endIndex && signature[i].isWhitespace {
        i = signature.index(after: i)
    }
    if i < signature.endIndex && signature[i] == "<" {
        var angleDepth = 0
        var previous: Character? = nil
        while i < signature.endIndex {
            let ch = signature[i]
            if ch == "<" {
                angleDepth += 1
            } else if ch == ">" && previous != "-" {
                angleDepth -= 1
                if angleDepth == 0 {
                    i = signature.index(after: i)
                    break
                }
            }
            previous = ch
            i = signature.index(after: i)
        }
        while i < signature.endIndex && signature[i].isWhitespace {
            i = signature.index(after: i)
        }
    }
    guard i < signature.endIndex && signature[i] == "(" else { return nil }
    i = signature.index(after: i)
    var depth = 1
    let start = i
    while i < signature.endIndex && depth > 0 {
        let ch = signature[i]
        if ch == "(" { depth += 1 }
        else if ch == ")" {
            depth -= 1
            if depth == 0 { return String(signature[start..<i]) }
        }
        i = signature.index(after: i)
    }
    return nil
}

/// Whether `chars[index]` (a `<`) sits at a generic-open boundary: immediately after
/// an identifier character and not followed by `<` or `=`.
func looksLikeGenericOpen(at index: Int, in chars: [Character]) -> Bool {
    guard index > 0 else { return false }
    let prev = chars[index - 1]
    guard prev.isLetter || prev.isNumber || prev == "_" || prev == "`" else {
        return false
    }
    if index + 1 < chars.count {
        let next = chars[index + 1]
        if next == "<" || next == "=" {
            return false
        }
    }
    return true
}

/// If `chars[index]` (a `<`) opens a balanced generic argument list rather than a
/// comparison or bit-shift operator (`<`, `<=`, `<<`), returns the index of its
/// matching closing `>`.
func matchingGenericCloseAngle(at index: Int, in chars: [Character]) -> Int? {
    guard looksLikeGenericOpen(at: index, in: chars) else { return nil }
    var paren = 0
    var bracket = 0
    var brace = 0
    var angle = 1
    var i = index + 1
    while i < chars.count {
        let ch = chars[i]
        switch ch {
        case "(": paren += 1
        case ")":
            if paren == 0 { return nil }
            paren -= 1
        case "[": bracket += 1
        case "]":
            if bracket == 0 { return nil }
            bracket -= 1
        case "{": brace += 1
        case "}":
            if brace == 0 { return nil }
            brace -= 1
        case "<":
            if paren == 0 && bracket == 0 && brace == 0 && looksLikeGenericOpen(at: i, in: chars) {
                angle += 1
            }
        case ">":
            if paren == 0 && bracket == 0 && brace == 0 && chars[i - 1] != "-" {
                angle -= 1
                if angle == 0 { return i }
            }
        case ":", "=", ";":
            if paren == 0 && bracket == 0 && brace == 0 { return nil }
        default:
            break
        }
        i += 1
    }
    return nil
}

/// Splits top-level comma-separated parameters from `paramList` (ignoring commas
/// inside nested `(...)`, `[...]`, `{...}`, and generic `<...>`) and returns whether
/// any parameter's external argument label starts with `_` followed by a word character.
func hasUnderscoredLabel(in paramList: String) -> Bool {
    let chars = Array(paramList)
    var parenDepth = 0
    var bracketDepth = 0
    var braceDepth = 0
    var current = ""
    var items: [String] = []
    var i = 0
    while i < chars.count {
        let ch = chars[i]
        if ch == "<" && parenDepth == 0 && bracketDepth == 0 && braceDepth == 0,
            let closeIndex = matchingGenericCloseAngle(at: i, in: chars)
        {
            current.append(contentsOf: chars[i...closeIndex])
            i = closeIndex + 1
            continue
        }
        switch ch {
        case "(": parenDepth += 1
        case ")": parenDepth = max(0, parenDepth - 1)
        case "[": bracketDepth += 1
        case "]": bracketDepth = max(0, bracketDepth - 1)
        case "{": braceDepth += 1
        case "}": braceDepth = max(0, braceDepth - 1)
        default:
            break
        }
        if ch == "," && parenDepth == 0 && bracketDepth == 0 && braceDepth == 0 {
            items.append(current)
            current = ""
        } else {
            current.append(ch)
        }
        i += 1
    }
    if !current.trimmingCharacters(in: .whitespaces).isEmpty {
        items.append(current)
    }
    for item in items {
        if matches(underscoredLabel, item) {
            return true
        }
    }
    return false
}

/// Scans `text` (at `path`) and returns all doc-coverage and underscore violations.
func violations(in text: String, path: String) -> [String] {
    let lines = text.components(separatedBy: "\n")
    var results: [String] = []
    // One entry per open brace.
    var scopes: [ScopeKind] = []
    // The scope kind of the next `{` opened by a type declaration.
    var pendingScope: ScopeKind?
    var inMultilineString = false
    var inBlockComment = false

    for (index, line) in lines.enumerated() {
        if inBlockComment {
            if line.contains("*/") { inBlockComment = false }
            continue
        }
        let trimmedLine = line.trimmingCharacters(in: .whitespaces)
        if trimmedLine.hasPrefix("/*") && !trimmedLine.contains("*/") {
            inBlockComment = true
            continue
        }
        if line.components(separatedBy: "\"\"\"").count % 2 == 0 {
            inMultilineString.toggle()
            continue
        }
        if inMultilineString { continue }

        let stripped = code(line)
        let trimmedCode = stripped.trimmingCharacters(in: .whitespaces)
        let insideNonPublic = scopes.contains(.nonPublicType)

        let isPublicCase =
            !insideNonPublic && scopes.last == .publicEnum && trimmedCode.hasPrefix("case ")
        let isPublicProtocolReq =
            !insideNonPublic && scopes.last == .publicProtocol && matches(protocolRequirement, stripped)
        let isPublicDecl = !insideNonPublic && matches(declaration, stripped)

        if (isPublicCase || isPublicProtocolReq || isPublicDecl)
            && !matches(exempt, stripped)
            && !isDocumented(index, in: lines)
        {
            results.append("\(path):\(index + 1): \(trimmedLine)")
        }

        // Check underscored public/open names and argument labels (exempting enum cases and unavailable tombstones).
        if (isPublicDecl || isPublicProtocolReq) && !isPublicCase && !isUnavailable(index, in: lines) {
            let nameRegex = isPublicDecl ? publicDeclaredName : protocolDeclaredName
            var badUnderscore = false
            if let m = nameRegex.firstMatch(in: stripped, range: NSRange(stripped.startIndex..., in: stripped)),
                let r = Range(m.range(at: 1), in: stripped)
            {
                let name = String(stripped[r]).trimmingCharacters(in: CharacterSet(charactersIn: "`"))
                if name.hasPrefix("_") && name.count > 1 {
                    badUnderscore = true
                }
            }
            if !badUnderscore {
                let sig = joinedSignature(startingAt: index, in: lines)
                if let params = parameterListText(in: sig), hasUnderscoredLabel(in: params) {
                    badUnderscore = true
                }
            }
            if badUnderscore {
                results.append(
                    "\(path):\(index + 1): public name or label starts with \"_\": \(trimmedLine)")
            }
        }

        if let match = typeDeclaration.firstMatch(
            in: stripped, range: NSRange(stripped.startIndex..., in: stripped))
        {
            let access = Range(match.range(at: 1), in: stripped).map { String(stripped[$0]) }
            let kind = Range(match.range(at: 2), in: stripped).map { String(stripped[$0]) }
            let isPublicAccess = access == "public" || access == "open"
            if !isPublicAccess {
                pendingScope = .nonPublicType
            } else if kind == "enum" {
                pendingScope = .publicEnum
            } else if kind == "protocol" {
                pendingScope = .publicProtocol
            } else {
                pendingScope = .other
            }
        }

        for character in stripped {
            if character == "{" {
                scopes.append(pendingScope ?? .other)
                pendingScope = nil
            } else if character == "}" {
                _ = scopes.popLast()
            }
        }
    }
    return results
}

func runSelfTest() -> Bool {
    struct Fixture {
        let name: String
        let source: String
        let expected: [String]
    }

    let fixtures: [Fixture] = [
        Fixture(
            name: "documented and undocumented protocol requirements",
            source: """
                /// A service.
                public protocol Service {
                    /// Runs the service.
                    func run() async throws
                    func stop()
                    associatedtype Item
                    /// A requirement with an attribute.
                    @MainActor
                    func update()
                    @discardableResult
                    func refresh() -> Bool
                }
                """,
            expected: [
                "fixture.swift:5: func stop()",
                "fixture.swift:6: associatedtype Item",
                "fixture.swift:11: func refresh() -> Bool",
            ]
        ),
        Fixture(
            name: "underscored public property",
            source: """
                /// A box.
                public struct Box {
                    /// Metadata.
                    public var _meta: String?
                }
                """,
            expected: [
                "fixture.swift:4: public name or label starts with \"_\": public var _meta: String?"
            ]
        ),
        Fixture(
            name: "multi-line initializer with underscored label",
            source: """
                /// A box.
                public struct Box {
                    /// Creates a box.
                    public init(
                        name: String,
                        _meta: String? = nil
                    ) {}
                }
                """,
            expected: [
                "fixture.swift:4: public name or label starts with \"_\": public init("
            ]
        ),
        Fixture(
            name: "enum case with underscored label is exempt",
            source: """
                /// A block.
                public enum Block {
                    /// Text.
                    case text(_ text: String, _meta: String?)
                }
                """,
            expected: []
        ),
        Fixture(
            name: "unavailable tombstone with underscore is exempt",
            source: """
                /// A box.
                public struct Box {
                    /// Renamed to meta.
                    @available(*, unavailable, renamed: "meta")
                    public var _meta: String? { fatalError() }

                    /// Renamed.
                    @available(
                        *, unavailable,
                        message: "Use init(meta:)"
                    )
                    public init(_meta: String? = nil) { fatalError() }
                }
                """,
            expected: []
        ),
        Fixture(
            name: "unlabeled parameter _ x: Int is allowed",
            source: """
                /// A helper.
                public struct Helper {
                    /// Computes something.
                    public func f(_ x: Int, _ y: String) -> Int { x }
                }
                """,
            expected: []
        ),
        Fixture(
            name: "underscore in string literal or comment is ignored",
            source: """
                /// A helper.
                public struct Helper {
                    /// Wire key is `_meta`.
                    public static let key = "_meta"
                    // public var _meta: String?
                    /// Doc.
                    public func run(name: String = "_meta") {}
                }
                """,
            expected: []
        ),
        Fixture(
            name: "protocol nested in internal type is ignored",
            source: """
                struct InternalBox {
                    public protocol Hidden {
                        func undocumented()
                        var _secret: Int { get }
                    }
                }
                """,
            expected: []
        ),
        Fixture(
            name: "underscore attribute @_disfavoredOverload is exempt",
            source: """
                /// A choice.
                public struct Choice {
                    /// Creates a choice.
                    @_disfavoredOverload
                    public init(value: Int) {}
                }
                """,
            expected: []
        ),
        Fixture(
            name: "function-type arrow does not hide following underscored label",
            source: """
                /// A runner.
                public struct Runner {
                    /// Runs a callback.
                    public func run(cb: @Sendable (Int) -> Void, _meta: String? = nil) {}
                }
                """,
            expected: [
                "fixture.swift:4: public name or label starts with \"_\": public func run(cb: @Sendable (Int) -> Void, _meta: String? = nil) {}"
            ]
        ),
        Fixture(
            name: "nested tuple and dictionary defaults do not false-positive",
            source: """
                /// A helper.
                public struct Helper {
                    /// Accepts a dictionary and tuple.
                    public func f(d: [String: Int] = [k1: 1, _k2: 2], t: (a: Int, _b: Int)) {}
                }
                """,
            expected: []
        ),
        Fixture(
            name: "nested generic clause does not hide underscored label",
            source: """
                /// A helper.
                public struct Helper {
                    /// Consumes a sequence.
                    public func f<T: Sequence<Int>>(_meta: T) {}
                }
                """,
            expected: [
                "fixture.swift:4: public name or label starts with \"_\": public func f<T: Sequence<Int>>(_meta: T) {}"
            ]
        ),
        Fixture(
            name: "multiline generic clause does not hide underscored label",
            source: """
                /// A helper.
                public struct Helper {
                    /// Consumes a value.
                    public func f<
                        T: Sendable
                    >(_meta: T) {}
                }
                """,
            expected: [
                "fixture.swift:4: public name or label starts with \"_\": public func f<"
            ]
        ),
        Fixture(
            name: "failable and implicitly unwrapped initializers check underscored labels",
            source: """
                /// A box.
                public struct Box {
                    /// Creates a box.
                    public init?(_meta: Int) { nil }
                    /// Creates an unwrapped box.
                    public init!(_meta: String) { nil }
                    /// Creates a generic box.
                    public init?<T>(_meta: T) { nil }
                }
                """,
            expected: [
                "fixture.swift:4: public name or label starts with \"_\": public init?(_meta: Int) { nil }",
                "fixture.swift:6: public name or label starts with \"_\": public init!(_meta: String) { nil }",
                "fixture.swift:8: public name or label starts with \"_\": public init?<T>(_meta: T) { nil }",
            ]
        ),
        Fixture(
            name: "backtick-escaped function name checks underscored labels",
            source: """
                /// A helper.
                public struct Helper {
                    /// Returns the default.
                    public func `default`(_meta: Int) {}
                }
                """,
            expected: [
                "fixture.swift:4: public name or label starts with \"_\": public func `default`(_meta: Int) {}"
            ]
        ),
        Fixture(
            name: "inline attribute parens before multiline generic do not truncate signature",
            source: """
                /// A helper.
                public struct Helper {
                    /// Consumes a value.
                    @available(*, deprecated) public func f<
                        T: Sendable
                    >(_meta: T) {}
                }
                """,
            expected: [
                "fixture.swift:4: public name or label starts with \"_\": @available(*, deprecated) public func f<"
            ]
        ),
        Fixture(
            name: "property name containing init does not swallow following private init",
            source: """
                /// A helper.
                public struct Helper {
                    /// Initial value.
                    public var initialValue: Int
                    private init(_secret: Int) { self.initialValue = _secret }
                }
                """,
            expected: []
        ),
        Fixture(
            name: "shift and comparison operators in defaults do not hide following underscored label",
            source: """
                /// A transport.
                public struct Config {
                    /// Creates a config with a bit-shift default.
                    public init(limit: Int = 16 << 20, _meta: String? = nil) {}
                    /// Checks a comparison default.
                    public func check(ok: Bool = 1 < 2, _meta: String? = nil) {}
                    /// Checks unspaced shift and comparison defaults.
                    public func unspaced(a: Int = 16<<20, b: Bool = x<=y, c: Bool = x<y, _meta: Bool = u>v) {}
                    /// Checks a nested generic type followed by an underscored label.
                    public func map(d: Dictionary<String, Array<(Int) -> Void>>, _meta: String? = nil) {}
                    /// Parenthesized comparison and brace-scoped comma do not false-positive.
                    public func pick(n: Int = make(2 > 1, _helper: 0), f: () -> Int = { let a = 1, _arg: Int = 2; return a + _arg }) {}
                }
                """,
            expected: [
                "fixture.swift:4: public name or label starts with \"_\": public init(limit: Int = 16 << 20, _meta: String? = nil) {}",
                "fixture.swift:6: public name or label starts with \"_\": public func check(ok: Bool = 1 < 2, _meta: String? = nil) {}",
                "fixture.swift:8: public name or label starts with \"_\": public func unspaced(a: Int = 16<<20, b: Bool = x<=y, c: Bool = x<y, _meta: Bool = u>v) {}",
                "fixture.swift:10: public name or label starts with \"_\": public func map(d: Dictionary<String, Array<(Int) -> Void>>, _meta: String? = nil) {}",
            ]
        ),
    ]

    var ok = true
    for fixture in fixtures {
        let actual = violations(in: fixture.source, path: "fixture.swift")
        if actual != fixture.expected {
            ok = false
            print("FAIL: \(fixture.name)")
            print("  expected: \(fixture.expected)")
            print("  actual:   \(actual)")
        }
    }
    if ok {
        print("doc-coverage self-test passed (\(fixtures.count) fixtures)")
    }
    return ok
}

if CommandLine.arguments.contains("--self-test") {
    exit(runSelfTest() ? 0 : 1)
}

var allViolations: [String] = []
let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
    .compactMap { $0 as? URL }
    .filter { $0.pathExtension == "swift" }
    .sorted { $0.path < $1.path }
for file in files {
    let text = try String(contentsOf: file, encoding: .utf8)
    let path = file.path.replacingOccurrences(of: root.path + "/", with: "")
    allViolations.append(contentsOf: violations(in: text, path: path))
}

if allViolations.isEmpty {
    print("every public declaration is documented")
} else {
    allViolations.forEach { print($0) }
    print("\(allViolations.count) doc-coverage violation(s)")
    exit(1)
}
