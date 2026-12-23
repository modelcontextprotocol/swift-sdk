import Foundation

/// A JSON Schema engine the SDK can use to check tool arguments and results.
///
/// The SDK carries schemas as ``Value`` and ships no engine. Pass a conforming
/// type as `schemaValidator` to
/// ``Server/init(name:version:instructions:capabilities:configuration:requestStateProtection:admissionCheck:schemaValidator:)``
/// or ``Server/init(info:instructions:capabilities:configuration:requestStateProtection:admissionCheck:schemaValidator:)``
/// to check the arguments and results of tools registered with `addTool`:
///
/// - Arguments that do not match `inputSchema` become a tool error (`isError: true`,
///   SEP-1303), and the handler does not run.
/// - A result whose `structuredContent` does not match `outputSchema` becomes a
///   -32603 internal error with a generic message; the issue locations go to the log.
/// - A schema that cannot be used fails every call to its tool with -32603, without
///   running the handler (SEP-2106: rejected rather than treated as permissive).
///
/// Handlers installed with ``Server/setHandler(for:_:)`` for ``CallTool`` bypass the
/// registry and are not checked.
///
/// A conforming engine:
/// - treats a schema without `$schema` as JSON Schema 2020-12, and throws
///   ``JSONSchemaValidationError/Reason/unsupportedDialect`` for a dialect it
///   does not support;
/// - accepts boolean schemas (`true`, `false`) and ignores keywords it does not
///   know, such as `x-mcp-header`, as 2020-12 requires;
/// - compares numbers by value (`1` and `1.0` are equal, and `1.0` is an
///   integer); integers beyond `Int` reach it as `Double`;
/// - never fetches anything on its own, neither a `$ref` nor the meta-schema
///   that `$schema` names, and throws
///   ``JSONSchemaValidationError/Reason/unresolvedReference`` for a reference it
///   cannot resolve offline, instead of treating it as permissive (SEP-2106);
/// - bounds its work, compiling and validating, and throws
///   ``JSONSchemaValidationError/Reason/limitExceeded`` past its bounds.
///
/// Before calling ``compile(_:)``, the SDK itself refuses schemas nested
/// deeper than 64 levels and schemas
/// with a `$ref` that resolves to a network or file URI not declared in the
/// document. Resolving every other reference is the engine's job.
///
/// Bounded work and ECMA-262 `pattern` semantics are part of this contract:
/// an engine that does not meet them voids them, while the SDK's own checks
/// above still apply.
public protocol JSONSchemaEngine: Sendable {
    /// Prepares a schema once, so that each later check reuses it.
    ///
    /// The server calls this when a tool is added, on its own actor, so compiling
    /// should be fast; validation runs off the actor.
    func compile(_ schema: Value) throws(JSONSchemaValidationError) -> any PreparedJSONSchema
}

/// A schema prepared by a ``JSONSchemaEngine``.
public protocol PreparedJSONSchema: Sendable {
    /// Checks one instance. An instance that does not conform is a result,
    /// not an error; this throws only when the check cannot finish.
    func validate(_ instance: Value) throws(JSONSchemaValidationError) -> JSONSchemaValidationResult
}

/// The verdict of one schema check.
public struct JSONSchemaValidationResult: Hashable, Sendable {
    /// One reason an instance does not conform.
    public struct Issue: Hashable, Sendable {
        /// JSON Pointer to the failing part of the instance (`""` for the whole instance).
        public var instanceLocation: String
        /// JSON Pointer to the failing keyword in the schema.
        public var keywordLocation: String
        /// A short description, for people.
        public var message: String

        /// Creates an issue.
        public init(instanceLocation: String, keywordLocation: String, message: String) {
            self.instanceLocation = instanceLocation
            self.keywordLocation = keywordLocation
            self.message = message
        }
    }

    /// Why the instance does not conform; empty when it conforms.
    public var issues: [Issue]
    /// Whether the instance conforms.
    public var isValid: Bool { issues.isEmpty }

    /// Creates a verdict. An invalid verdict has at least one issue.
    public init(issues: [Issue] = []) {
        self.issues = issues
    }

    /// A conforming instance.
    public static let valid = JSONSchemaValidationResult()
}

/// A schema that cannot be used, or a check that cannot finish.
public struct JSONSchemaValidationError: Error, Hashable, Sendable, CustomStringConvertible {
    /// What went wrong.
    ///
    /// Open to new values in minor releases; a `switch` needs a `default`.
    public struct Reason: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
        /// The reason's name, such as `"invalidSchema"`.
        public let rawValue: String
        /// Creates a reason; engines may define their own.
        public init(rawValue: String) { self.rawValue = rawValue }
        /// The reason's name.
        public var description: String { rawValue }
        /// `$schema` names a dialect the engine does not support.
        public static let unsupportedDialect = Reason(rawValue: "unsupportedDialect")
        /// The schema is not valid in its dialect.
        public static let invalidSchema = Reason(rawValue: "invalidSchema")
        /// A `$ref` cannot be resolved without fetching it.
        public static let unresolvedReference = Reason(rawValue: "unresolvedReference")
        /// A bound on the work was reached.
        public static let limitExceeded = Reason(rawValue: "limitExceeded")
    }

    /// What went wrong.
    public var reason: Reason
    /// Details, for people.
    public var message: String

    /// Creates an error.
    public init(_ reason: Reason, _ message: String) {
        self.reason = reason
        self.message = message
    }

    /// The reason and the details.
    public var description: String { "\(reason): \(message)" }
}

// MARK: - SDK-side checks

enum SchemaPrecheck {
    private static let maximumNodes = 100_000
    /// How deeply subschemas may nest before the SDK refuses a schema.
    static let maximumDepth = 64
    /// Keywords whose value is one subschema.
    /// Older dialects' keywords are included for engines that support them; a 2020-12
    /// engine ignores them, so checking them costs nothing.
    private static let schemaKeywords: Set<String> = [
        "additionalProperties", "propertyNames", "items", "contains", "not", "if", "then", "else",
        "unevaluatedItems", "unevaluatedProperties", "contentSchema", "additionalItems",
    ]
    /// Keywords whose value maps names to subschemas (`dependencies` maps to a schema
    /// or to an array of names; only object members are visited).
    private static let schemaMapKeywords: Set<String> = [
        "properties", "patternProperties", "$defs", "definitions", "dependentSchemas", "dependencies",
    ]
    /// Keywords whose value is an array of subschemas.
    private static let schemaArrayKeywords: Set<String> = ["allOf", "anyOf", "oneOf", "prefixItems"]
    /// URI schemes that would make an engine reach outside the process.
    private static let fetchingSchemes: Set<String> = ["http", "https", "ftp", "ws", "wss", "file"]
    /// The 2020-12 meta-schemas; engines bundle them, so a reference to one is not a fetch.
    private static let metaSchemaPrefix = "https://json-schema.org/draft/2020-12/"

    private struct Pending {
        var schema: Value
        /// The base URI in effect, `""` for a document without an absolute `$id`.
        var base: String
        var depth: Int
    }

    /// Refuses, before any engine sees it, a schema that nests too deeply or whose
    /// `$ref` or `$dynamicRef` resolves to a network or file URI that the document does
    /// not declare with `$id`. Any other reference goes to the engine, which resolves
    /// it offline or throws ``JSONSchemaValidationError/Reason/unresolvedReference``.
    ///
    /// Only schema positions are visited, so a `"$ref"` inside `const`, `enum`, `default`,
    /// `examples` or an unknown keyword is data. A JSON Pointer reference makes its target
    /// a schema position, wherever it points, so the target is visited too.
    static func check(_ schema: Value) throws(JSONSchemaValidationError) {
        var resources: [String: Value] = ["": schema]
        var references: [(target: String, base: String)] = []
        var visited: Set<String> = []
        var stack = [Pending(schema: schema, base: "", depth: 0)]
        var nodes = 0
        var followed = 0
        while true {
            while let pending = stack.popLast() {
                nodes += 1
                guard nodes <= maximumNodes else {
                    throw JSONSchemaValidationError(.limitExceeded, "the schema has more than \(maximumNodes) nodes")
                }
                guard pending.depth <= maximumDepth else {
                    throw JSONSchemaValidationError(
                        .limitExceeded, "the schema nests deeper than \(maximumDepth)")
                }
                guard case .object(let object) = pending.schema else { continue }
                var base = pending.base
                if case .string(let id)? = object["$id"] {
                    base = documentPart(resolve(id, against: base))
                    if resources[base] == nil { resources[base] = pending.schema }
                }
                for keyword in ["$ref", "$dynamicRef"] {
                    if case .string(let reference)? = object[keyword] {
                        references.append((resolve(reference, against: base), base))
                    }
                }
                let depth = pending.depth + 1
                for (key, child) in object {
                    if schemaKeywords.contains(key) {
                        if case .array(let items) = child, key == "items" {
                            for item in items { stack.append(.init(schema: item, base: base, depth: depth)) }
                        } else {
                            stack.append(.init(schema: child, base: base, depth: depth))
                        }
                    } else if schemaMapKeywords.contains(key), case .object(let members) = child {
                        for member in members.values { stack.append(.init(schema: member, base: base, depth: depth)) }
                    } else if schemaArrayKeywords.contains(key), case .array(let items) = child {
                        for item in items { stack.append(.init(schema: item, base: base, depth: depth)) }
                    }
                }
            }
            // Follow JSON Pointer references into the document; their targets are schemas
            // even when they sit under `const`, `default` or an unknown keyword.
            guard followed < references.count else { break }
            while followed < references.count {
                let (target, _) = references[followed]
                followed += 1
                let parts = target.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, parts[1].hasPrefix("/") || parts[1].hasPrefix("%2F") || parts[1].hasPrefix("%2f"),
                    let resource = resources[String(parts[0])],
                    visited.insert(target).inserted,
                    let (found, base) = pointee(String(parts[1]), in: resource, base: String(parts[0]))
                else { continue }
                stack.append(.init(schema: found, base: base, depth: 0))
            }
        }
        for (target, _) in references {
            let document = documentPart(target)
            guard let scheme = scheme(of: document), fetchingSchemes.contains(scheme),
                !document.lowercased().hasPrefix(metaSchemaPrefix)
            else { continue }
            guard resources[document] != nil else {
                throw JSONSchemaValidationError(.unresolvedReference, "a reference would need fetching")
            }
        }
    }

    /// The lowercased scheme of an absolute URI reference, else `nil` (RFC 3986 section 3.1).
    private static func scheme(of text: String) -> String? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let name = text[..<colon]
        guard let first = name.unicodeScalars.first, ("a"..."z").contains(first) || ("A"..."Z").contains(first),
            name.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || "+-.".unicodeScalars.contains($0) })
        else { return nil }
        return name.lowercased()
    }

    /// Resolves a URI reference against a base (RFC 3986 section 5.2). The result keeps a
    /// fetching scheme whenever the reference or its base has one, even when Foundation
    /// cannot parse the text, so that no spelling slips past the check above.
    private static func resolve(_ text: String, against base: String) -> String {
        if scheme(of: text) != nil { return normalized(text) }
        if base.isEmpty { return text.hasPrefix("#") ? text : "relative:" + text }
        if text.hasPrefix("#") { return base + text }
        if let url = URL(string: text, relativeTo: URL(string: base))?.absoluteURL, url.scheme != nil {
            return normalized(url.absoluteString)
        }
        // Unparseable, but relative to a known base: keep the base's scheme so it is checked.
        return base + "/unresolvable:" + text
    }

    /// Lowercases scheme and host, as RFC 3986 section 6.2.2.1 allows.
    private static func normalized(_ text: String) -> String {
        guard var components = URLComponents(string: text) else { return text }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        return components.string ?? text
    }

    /// The URI without its fragment.
    private static func documentPart(_ text: String) -> String {
        text.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? text
    }

    /// The value a JSON Pointer fragment names, with the base URI in effect at its parent
    /// (an `$id` on the way changes it), or `nil`.
    private static func pointee(_ fragment: String, in root: Value, base rootBase: String) -> (Value, String)? {
        guard let decoded = fragment.removingPercentEncoding else { return nil }
        var current = root
        var base = rootBase
        var first = true
        for token in decoded.split(separator: "/", omittingEmptySubsequences: false).dropFirst() {
            // The resource root's own $id is already in rootBase.
            if !first, case .object(let object) = current, case .string(let id)? = object["$id"] {
                base = documentPart(resolve(id, against: base))
            }
            first = false
            let key = token.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
            switch current {
            case .object(let object):
                guard let next = object[key] else { return nil }
                current = next
            case .array(let array):
                guard let index = Int(key), array.indices.contains(index) else { return nil }
                current = array[index]
            default:
                return nil
            }
        }
        return (current, base)
    }
}

/// The compiled schemas of one tool, or why they could not be compiled.
struct ToolSchemaChecks: Sendable {
    let input: Swift.Result<any PreparedJSONSchema, JSONSchemaValidationError>
    let output: Swift.Result<any PreparedJSONSchema, JSONSchemaValidationError>?
    /// Whether the output schema can only be met by an object (`"type": "object"`).
    let outputIsObject: Bool

    init(tool: Tool, validator: any JSONSchemaEngine) {
        input = Self.compile(tool.inputSchema, validator)
        output = tool.outputSchema.map { Self.compile($0, validator) }
        let type = tool.outputSchema?.objectValue?["type"]
        outputIsObject = type == "object" || type == ["object"]
    }

    private static func compile(
        _ schema: Value, _ validator: any JSONSchemaEngine
    ) -> Swift.Result<any PreparedJSONSchema, JSONSchemaValidationError> {
        Swift.Result { () throws(JSONSchemaValidationError) in
            try SchemaPrecheck.check(schema)
            return try validator.compile(schema)
        }
    }

    /// The first schema that cannot be used, if any.
    var unusable: (kind: String, error: JSONSchemaValidationError)? {
        if case .failure(let error) = input { return ("input", error) }
        if case .failure(let error)? = output { return ("output", error) }
        return nil
    }

    /// Text shown to the model: control characters dropped, length capped.
    static func modelText(_ text: String, limit: Int = 200) -> String {
        let kept = String(String.UnicodeScalarView(text.unicodeScalars.filter { !$0.properties.isNoncharacterCodePoint && !(0...0x1F).contains($0.value) && $0.value != 0x7F }))
        return kept.count > limit ? String(kept.prefix(limit)) + "..." : kept
    }

    /// `nil` when the call may run, else the message of the tool error.
    func checkArguments(_ arguments: [String: Value]?, tool: String) -> String? {
        let name = Self.modelText(tool, limit: 128)
        do throws(JSONSchemaValidationError) {
            let verdict = try input.get().validate(.object(arguments ?? [:]))
            guard !verdict.isValid else { return nil }
            let shown = verdict.issues.prefix(5).map {
                "\(Self.modelText($0.instanceLocation.isEmpty ? "/" : $0.instanceLocation, limit: 120)): \(Self.modelText($0.message))"
            }
            let more = verdict.issues.count > shown.count ? " (\(verdict.issues.count - shown.count) more)" : ""
            return "Invalid arguments for tool '\(name)': " + shown.joined(separator: "; ") + more
        } catch {
            return "The arguments of tool '\(name)' could not be validated (\(error.reason))."
        }
    }

    /// The issues of a result that must not be returned, else `nil`.
    ///
    /// At revisions where `structuredContent` must be an object, a result without it
    /// passes unless the output schema requires an object.
    func checkResult(_ result: CallTool.Result, objectOnly: Bool) -> [String]? {
        guard let output, result.resultType == .complete, !result.isError else { return nil }
        guard let structured = result.structuredContent else {
            if objectOnly && !outputIsObject { return nil }
            return ["no structured content"]
        }
        do throws(JSONSchemaValidationError) {
            let verdict = try output.get().validate(structured)
            // Locations only: engine messages may quote the result, which can hold user data.
            return verdict.isValid ? nil : verdict.issues.map { "\($0.instanceLocation.isEmpty ? "/" : $0.instanceLocation) at \($0.keywordLocation)" }
        } catch {
            return ["could not be validated (\(error))"]
        }
    }
}
