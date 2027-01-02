import Foundation

/// The standard and custom request headers of the Streamable HTTP transport
/// at protocol 2026-07-28 and later (SEP-2243).
///
/// - `Mcp-Method` carries the JSON-RPC method of every POST.
/// - `Mcp-Name` carries `params.name` of `tools/call` and `prompts/get`,
///   `params.uri` of `resources/read`, and `params.taskId` of `tasks/get`,
///   `tasks/update` and `tasks/cancel` (SEP-2663).
/// - `Mcp-Param-<Name>` mirrors a `tools/call` argument whose input schema
///   property has `"x-mcp-header": "<Name>"`.
///
/// Values that are not printable ASCII, or that have leading or trailing
/// whitespace, are sent as `=?base64?<Base64 of UTF-8>?=`.
enum MCPRequestHeaders {
    /// The `Mcp-Method` header: the JSON-RPC method of the request.
    static let method = HTTPHeaderName.mcpMethod
    /// The `Mcp-Name` header: the tool or prompt name, the resource URI, or
    /// the task identifier.
    static let name = HTTPHeaderName.mcpName
    /// The prefix of `Mcp-Param-<Name>` headers, which mirror tool arguments.
    static let parameterPrefix = HTTPHeaderName.mcpParameterPrefix

    /// The JSON Schema keyword that designates a mirrored argument.
    static let schemaKeyword = "x-mcp-header"

    private static let base64Prefix = "=?base64?"
    private static let base64Suffix = "?="
    private static let optionalWhitespace = CharacterSet(charactersIn: " \t")

    // MARK: - Value encoding

    /// Encodes a header value, wrapping it in Base64 when it is not safe as-is.
    static func encode(_ value: String) -> String {
        // Some HTTP stacks drop empty header values; send them wrapped.
        let safe =
            !value.isEmpty
            && value.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
            && value.first.map { $0 != " " } ?? true
            && value.last.map { $0 != " " } ?? true
            && !(value.hasPrefix(base64Prefix) && value.hasSuffix(base64Suffix))
        guard safe else {
            return base64Prefix + Data(value.utf8).base64EncodedString() + base64Suffix
        }
        return value
    }

    /// Removes HTTP optional whitespace and rejects characters outside printable ASCII.
    /// Does not decode Base64: only `Mcp-Name` and `Mcp-Param-*` permit that encoding.
    static func literalValue(_ header: String) -> String? {
        let value = header.trimmingCharacters(in: optionalWhitespace)
        guard value.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else { return nil }
        return value
    }

    /// Removes HTTP optional whitespace and unwraps `=?base64?...?=`.
    /// Returns `nil` for invalid literal characters, malformed Base64, or invalid UTF-8.
    static func decode(_ header: String) -> String? {
        guard let value = literalValue(header) else { return nil }
        guard value.hasPrefix(base64Prefix), value.hasSuffix(base64Suffix),
            value.count >= base64Prefix.count + base64Suffix.count
        else { return value }
        let payload = String(value.dropFirst(base64Prefix.count).dropLast(base64Suffix.count))
        guard payload.count % 4 == 0,
            payload.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+/=".contains($0)) }),
            let data = Data(base64Encoded: payload),
            data.base64EncodedString() == payload,
            let decoded = String(data: data, encoding: .utf8)
        else { return nil }
        return decoded
    }

    /// The header text of a primitive argument: strings as-is, booleans as
    /// `true`/`false`, integers in decimal. `nil` for null, non-integral
    /// numbers, arrays and objects.
    static func render(_ value: Value) -> String? {
        switch value {
        case .string(let string): return string
        case .bool(let bool): return bool ? "true" : "false"
        case .int(let int): return String(int)
        case .double(let double) where double.rounded() == double && abs(double) < 9_007_199_254_740_992:
            // Int64, not Int: the value may be past a 32-bit Int.
            return String(Int64(double))
        default: return nil
        }
    }

    // MARK: - Standard headers

    /// The `Mcp-Name` value of a request: `params.name` for `tools/call` and
    /// `prompts/get`, `params.uri` for `resources/read`, `params.taskId` for
    /// `tasks/get`, `tasks/update` and `tasks/cancel`.
    static func nameValue(method: String, params: Value?) -> String? {
        let object = params?.objectValue
        return nameValue(
            method: method, name: object?["name"]?.stringValue, uri: object?["uri"]?.stringValue,
            taskID: object?["taskId"]?.stringValue)
    }

    /// The `Mcp-Name` value of a request from its `params.name`,
    /// `params.uri` and `params.taskId`.
    static func nameValue(method: String, name: String?, uri: String?, taskID: String?) -> String? {
        switch method {
        case CallTool.name, GetPrompt.name: return name
        case ReadResource.name: return uri
        case GetTask.name, UpdateTask.name, CancelTask.name: return taskID
        default: return nil
        }
    }

    // MARK: - Custom headers

    /// The most `x-mcp-header` annotations of one tool.
    static let maxAnnotations = 64

    /// The deepest `properties` nesting where `x-mcp-header` annotations are
    /// accepted, and the deepest total subschema nesting inspected for misplaced
    /// ones: an `x-mcp-header` annotation on a `properties` chain deeper than
    /// this is rejected, deeper unannotated `properties` stay valid, and any
    /// subschema off the root `properties` chain nested deeper than this total
    /// depth is not read.
    static let maxSchemaDepth = 32

    /// The mirrored arguments of a tool input schema.
    static func parameters(in schema: Value) throws -> [Tool.HeaderParameter] {
        var found: [Tool.HeaderParameter] = []
        var names: Set<String> = []
        func walk(_ schema: Value, path: [String]) throws {
            guard let properties = schema.objectValue?["properties"]?.objectValue else { return }
            guard path.count < maxSchemaDepth else {
                try rejectDeepAnnotations(in: properties, prefix: path)
                return
            }
            for key in properties.keys.sorted() {
                guard let property = properties[key]?.objectValue else { continue }
                let propertyPath = path + [key]
                if let annotation = property[schemaKeyword] {
                    let location = describe(propertyPath)
                    guard let name = annotation.stringValue, !name.isEmpty else {
                        throw Tool.HeaderParameter.AnnotationError(
                            "\(location): empty or non-string \(schemaKeyword)")
                    }
                    guard name.unicodeScalars.allSatisfy(isTokenCharacter) else {
                        throw Tool.HeaderParameter.AnnotationError(
                            "\(location): \(schemaKeyword) is not a valid HTTP header name")
                    }
                    let typeString = property["type"]?.stringValue ?? ""
                    guard ["string", "integer", "boolean"].contains(typeString) else {
                        throw Tool.HeaderParameter.AnnotationError(
                            "\(location): this type cannot be mirrored")
                    }
                    guard names.insert(name.lowercased()).inserted else {
                        throw Tool.HeaderParameter.AnnotationError(
                            "\(location): duplicate header name")
                    }
                    guard names.count <= maxAnnotations else {
                        throw Tool.HeaderParameter.AnnotationError(
                            "more than \(maxAnnotations) \(schemaKeyword) annotations")
                    }
                    found.append(
                        Tool.HeaderParameter(
                            nameSuffix: name,
                            path: propertyPath,
                            type: Tool.HeaderParameter.ParameterType(rawValue: typeString)))
                }
                try walk(.object(property), path: propertyPath)
            }
        }
        try walk(schema, path: [])
        try rejectUnreachableAnnotations(in: schema)
        return found
    }

    /// Walks `properties` nested past ``maxSchemaDepth`` iteratively and throws
    /// if any descendant property carries ``schemaKeyword``.
    private static func rejectDeepAnnotations(
        in rootProperties: [String: Value],
        prefix: [String]
    ) throws {
        guard !rootProperties.isEmpty else { return }
        struct Frame {
            let properties: [String: Value]
            let keys: [String]
            var nextIndex: Int
        }
        var path = prefix
        var stack: [Frame] = [
            Frame(properties: rootProperties, keys: rootProperties.keys.sorted(), nextIndex: 0)
        ]
        while !stack.isEmpty {
            let frameIndex = stack.count - 1
            if stack[frameIndex].nextIndex >= stack[frameIndex].keys.count {
                stack.removeLast()
                if !stack.isEmpty {
                    path.removeLast()
                }
                continue
            }
            let key = stack[frameIndex].keys[stack[frameIndex].nextIndex]
            stack[frameIndex].nextIndex += 1
            guard let property = stack[frameIndex].properties[key]?.objectValue else { continue }
            if property[schemaKeyword] != nil {
                path.append(key)
                throw Tool.HeaderParameter.AnnotationError(
                    "\(describe(path)): \(schemaKeyword) nested deeper than \(maxSchemaDepth)")
            }
            if let nested = property["properties"]?.objectValue, !nested.isEmpty {
                path.append(key)
                stack.append(Frame(properties: nested, keys: nested.keys.sorted(), nextIndex: 0))
            }
        }
    }

    /// Keywords whose value is one subschema (JSON Schema 2020-12 and draft-07).
    private static let subschemaKeywords: Set<String> = [
        "items", "additionalItems", "additionalProperties", "unevaluatedItems", "unevaluatedProperties",
        "not", "if", "then", "else", "contains", "propertyNames",
    ]
    /// Keywords whose value is an array of subschemas.
    private static let subschemaArrayKeywords: Set<String> = ["prefixItems", "allOf", "anyOf", "oneOf", "items"]
    /// Keywords whose value maps names to subschemas.
    private static let subschemaMapKeywords: Set<String> = [
        "properties", "$defs", "definitions", "patternProperties", "dependentSchemas", "dependencies",
    ]

    /// Throws for an annotation that is not on a property reached through
    /// a chain of `properties` keys from the root. Subschemas are found by
    /// keyword, so values such as `default`, `const` or `enum`, which may
    /// hold any JSON, are not read. Subschemas more than ``maxSchemaDepth``
    /// levels down are not read either, so that a deep schema without
    /// annotations stays valid.
    private static func rejectUnreachableAnnotations(in schema: Value) throws {
        func visit(_ schema: Value, path: [String], depth: Int, onChain: Bool) throws {
            guard let object = schema.objectValue else { return }
            if object[schemaKeyword] != nil, !onChain || path.isEmpty {
                throw Tool.HeaderParameter.AnnotationError(
                    "\(describe(path)): \(schemaKeyword) is not statically reachable through properties")
            }
            guard depth < maxSchemaDepth else { return }
            for key in object.keys.sorted() {
                guard let value = object[key] else { continue }
                switch value {
                case .object(let members) where subschemaMapKeywords.contains(key):
                    for name in members.keys.sorted() {
                        // A property's path is its name, as in `parameters(in:)`.
                        let child = key == "properties" ? path + [name] : path + [key, name]
                        try visit(members[name]!, path: child, depth: depth + 1, onChain: onChain && key == "properties")
                    }
                case .object where subschemaKeywords.contains(key):
                    try visit(value, path: path + [key], depth: depth + 1, onChain: false)
                case .array(let items) where subschemaArrayKeywords.contains(key):
                    for (index, item) in items.enumerated() {
                        try visit(item, path: path + ["\(key)[\(index)]"], depth: depth + 1, onChain: false)
                    }
                default:
                    continue
                }
            }
        }
        try visit(schema, path: [], depth: 0, onChain: true)
    }

    /// A property path for messages: control and non-ASCII characters
    /// escaped, at most 128 characters.
    static func describe(_ path: [String]) -> String {
        guard !path.isEmpty else { return "(root)" }
        let limit = 128
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(limit)
        var exceeded = false
        for (index, segment) in path.enumerated() {
            if index > 0 {
                if scalars.count == limit {
                    exceeded = true
                    break
                }
                scalars.append(".")
            }
            for scalar in segment.unicodeScalars {
                if scalars.count == limit {
                    exceeded = true
                    break
                }
                scalars.append((0x20...0x7E).contains(scalar.value) ? scalar : "?")
            }
            if exceeded { break }
        }
        let result = String(scalars)
        return exceeded ? result + "..." : result
    }

    /// Peer text for logs and errors: characters outside printable ASCII
    /// replaced with `?`, at most `limit` characters.
    static func sanitized(_ text: String, limit: Int = 128) -> String {
        LogRedaction.peerText(text, limit: limit)
    }

    /// RFC 9110 `tchar`.
    private static func isTokenCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9": return true
        default: return "!#$%&'*+-.^_`|~".unicodeScalars.contains(scalar)
        }
    }

    private enum ArgumentLookup {
        case absent
        case value(Value)
        /// A key along the path matched only by Unicode canonical equivalence:
        /// Swift's `Dictionary` subscript would read it, while exact-scalar
        /// matching would treat it as absent.
        case canonicalKeyMismatch
    }

    private static func lookupArgument(at path: [String], in arguments: Value?) -> ArgumentLookup {
        var current = arguments
        for key in path {
            guard let object = current?.objectValue, let index = object.index(forKey: key) else {
                return .absent
            }
            guard object[index].key.isExactly(key) else { return .canonicalKeyMismatch }
            current = object[index].value
        }
        guard let current, current != .null else { return .absent }
        return .value(current)
    }

    /// The argument at `path`, or `nil` when absent or null.
    static func argument(at path: [String], in arguments: Value?) -> Value? {
        guard case .value(let value) = lookupArgument(at: path, in: arguments) else { return nil }
        return value
    }

    /// The `Mcp-Param-*` headers for a `tools/call`.
    static func parameterHeaders(_ parameters: [Tool.HeaderParameter], arguments: Value?) -> [String: String] {
        var headers: [String: String] = [:]
        for parameter in parameters {
            guard let value = argument(at: parameter.path, in: arguments),
                let text = render(value)
            else { continue }
            headers[parameter.headerName] = encode(text)
        }
        return headers
    }

    /// Checks `Mcp-Param-*` headers against `tools/call` arguments.
    ///
    /// A header must be present exactly when its argument is present and not
    /// null, and its decoded value must equal the rendered argument.
    /// Returns a description of the first mismatch.
    static func validate(
        _ parameters: [Tool.HeaderParameter], arguments: Value?, header: (String) -> String?
    ) -> String? {
        for parameter in parameters {
            let raw = header(parameter.headerName)
            switch lookupArgument(at: parameter.path, in: arguments) {
            case .canonicalKeyMismatch:
                return "\(parameter.headerName) argument key spelling does not match the schema"
            case .absent:
                if raw != nil {
                    return "\(parameter.headerName) header sent for an absent argument"
                }
            case .value(let value):
                guard let raw else {
                    return "Missing \(parameter.headerName) header"
                }
                guard let decoded = decode(raw) else {
                    return "\(parameter.headerName) header has invalid characters or Base64"
                }
                guard let expected = render(value) else {
                    return "\(parameter.headerName) argument is not a primitive value"
                }
                guard decoded.isExactly(expected) else {
                    return "\(parameter.headerName) header does not match the argument"
                }
            }
        }
        return nil
    }
}

extension Tool {
    /// An argument a tool mirrors into an `Mcp-Param-` header (SEP-2243).
    public struct HeaderParameter: Hashable, Sendable {
        /// A JSON Schema type a header parameter may have.
        ///
        /// Open to values added in a later revision.
        public struct ParameterType: RawRepresentable, Hashable, Codable, Sendable,
            CustomStringConvertible, ExpressibleByStringLiteral
        {
            /// The JSON Schema type name.
            public let rawValue: String

            /// Creates a parameter type from a JSON Schema type name.
            ///
            /// - Parameter rawValue: The JSON Schema type name.
            public init(rawValue: String) {
                self.rawValue = rawValue
            }

            /// Creates a parameter type from a string literal.
            ///
            /// - Parameter value: The JSON Schema type name.
            public init(stringLiteral value: String) {
                self.rawValue = value
            }

            /// The JSON Schema type name.
            public var description: String { rawValue }

            /// JSON Schema `"string"`.
            public static let string: ParameterType = "string"
            /// JSON Schema `"integer"`.
            public static let integer: ParameterType = "integer"
            /// JSON Schema `"boolean"`.
            public static let boolean: ParameterType = "boolean"
        }

        /// Why a schema's `x-mcp-header` annotation is invalid.
        public struct AnnotationError: Error, LocalizedError, Hashable, CustomStringConvertible, Sendable {
            /// A readable reason, prefixed with the property path when one applies.
            public let message: String

            /// A textual description of the error.
            public var description: String { message }

            /// The message, for `localizedDescription`.
            public var errorDescription: String? { message }

            /// Creates an annotation error with a readable message.
            ///
            /// - Parameter message: A human-readable explanation of why the annotation is invalid.
            public init(_ message: String) {
                self.message = message
            }
        }

        /// The header name after `Mcp-Param-`, as the schema's `x-mcp-header` gives it.
        public var nameSuffix: String
        /// The full header name, `Mcp-Param-` followed by ``nameSuffix``.
        public var headerName: String { HTTPHeaderName.mcpParameterPrefix + nameSuffix }
        /// The path of the argument in `arguments`.
        public var path: [String]
        /// The JSON Schema type of the argument.
        public var type: ParameterType

        /// Creates a header parameter descriptor.
        ///
        /// - Parameters:
        ///   - nameSuffix: The header name suffix after `Mcp-Param-`, as given by `x-mcp-header`.
        ///   - path: The property path of the argument in `arguments`.
        ///   - type: The JSON Schema type of the argument.
        public init(nameSuffix: String, path: [String], type: ParameterType) {
            self.nameSuffix = nameSuffix
            self.path = path
            self.type = type
        }
    }

    /// Extracts the arguments this tool mirrors into `Mcp-Param-*` headers (SEP-2243).
    ///
    /// - Returns: The header parameter descriptors declared by `x-mcp-header` annotations in ``inputSchema``.
    /// - Throws: ``HeaderParameter/AnnotationError`` for an invalid `x-mcp-header` annotation.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#schema-extension
    public func headerParameters() throws -> [HeaderParameter] {
        try MCPRequestHeaders.parameters(in: inputSchema)
    }
}
