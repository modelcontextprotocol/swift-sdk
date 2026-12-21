import Foundation
import Testing

@testable import MCP

// The bridge is unavailable on tvOS.
#if canImport(FoundationModels) && !os(tvOS)
    import FoundationModels

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @Generable(description: "A weather query")
    struct FMWeatherQuery {
        @Guide(description: "City name")
        var city: String
        @Guide(description: "Days ahead", .range(0...7))
        var days: Int?
        @Guide(.anyOf(["metric", "imperial"]))
        var units: String
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @Generable
    struct FMForecast {
        var city: String
        var high: Double
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @Generable
    enum FMSky {
        case sunny
        case rainy
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @Generable
    struct FMSkyReport {
        @Guide(description: "The sky now")
        var now: FMSky
        var later: FMSky?
        var week: [FMSky]
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @Generable
    struct FMNode {
        var name: String
        var children: [FMNode]
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @Generable
    struct FMEchoArguments {
        var text: String
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @Generable
    struct FMLargeIDArguments {
        var id: Int
    }

    struct FMNoSuchCity: LocalizedError {
        var errorDescription: String? { "No such city" }
    }

    struct FMInternalFailure: Error {
        let connectionString: String
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    struct FMCustomArguments: ConvertibleFromGeneratedContent {
        init(_ content: GeneratedContent) throws {
            throw MCPError.invalidRequest("Custom argument error")
        }
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    struct FMHandBuiltOutput: ConvertibleToGeneratedContent {
        let content: GeneratedContent
        var generatedContent: GeneratedContent { content }
    }

    /// Manual `Generable` conformance using `GeneratedContent(properties:)`, which
    /// records `nil` optionals as `.null` while `DynamicGenerationSchema` declares
    /// optional properties as non-nullable and omitted from `required`.
    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    struct FMManualForecast: Generable {
        var city: String
        var advisory: String?

        static var generationSchema: GenerationSchema {
            // Force-try is safe in tests: static valid object schema.
            try! GenerationSchema(
                root: DynamicGenerationSchema(
                    name: "FMManualForecast",
                    properties: [
                        .init(name: "city", schema: .init(type: String.self), isOptional: false),
                        .init(name: "advisory", schema: .init(type: String.self), isOptional: true),
                    ]),
                dependencies: [])
        }

        init(city: String, advisory: String? = nil) {
            self.city = city
            self.advisory = advisory
        }

        init(_ content: GeneratedContent) throws {
            self.city = try content.value(String.self, forProperty: "city")
            self.advisory = try content.value(String?.self, forProperty: "advisory")
        }

        var generatedContent: GeneratedContent {
            GeneratedContent(properties: ["city": city, "advisory": advisory])
        }
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @Generable
    struct FMOptionalForecast {
        var city: String
        var advisory: String?
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    struct FMWeatherTool: FoundationModels.Tool {
        let name = "get_weather"
        let description = "Forecast for a city"

        func call(arguments: FMWeatherQuery) async throws -> FMForecast {
            switch arguments.city {
            case "Nowhere": throw FMNoSuchCity()
            case "SecretDB": throw FMInternalFailure(connectionString: "postgres://admin:secret@internal.db")
            case "NaNCity": return FMForecast(city: "NaNCity", high: .nan)
            case "Forbidden": throw MCPError.invalidRequest("Forbidden city")
            case "Cancelled": throw CancellationError()
            default: return FMForecast(city: arguments.city, high: 21.5)
            }
        }
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    struct FMEchoTool: FoundationModels.Tool {
        let name = "echo"
        let description = "Echoes text"

        func call(arguments: FMEchoArguments) async throws -> String { arguments.text }
    }

    private actor PageCounter {
        private(set) var cursors: [String?] = []
        private(set) var calls = 0

        func record(_ cursor: String?) -> Int {
            cursors.append(cursor)
            calls += 1
            return calls
        }
    }

    private actor ArgumentRecorder {
        private(set) var recorded: [[String: Value]] = []

        func record(_ arguments: [String: Value]) {
            recorded.append(arguments)
        }
    }

    @Suite("Foundation Models")
    struct FoundationModelsTests {
        // MARK: - Value and GeneratedContent

        @Test("Value and GeneratedContent convert both ways")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func valueRoundTrip() throws {
            #if _pointerBitWidth(_64)
                let maxExactInt: Value = 9_007_199_254_740_991
            #else
                let maxExactInt: Value = .int(Int(Int32.max))
            #endif
            let value: Value = [
                "string": "text",
                "int": maxExactInt,
                "double": 2.5,
                "bool": true,
                "null": nil,
                "array": [1, "two", ["three": 3]],
            ]
            #expect(Value(GeneratedContent(value)) == value)
        }

        @Test("An integral number becomes an int, and a data: URL string stays a string")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func valueConversionEdges() throws {
            #expect(Value(GeneratedContent(Value.double(2))) == .int(2))
            #expect(Value(GeneratedContent(kind: .number(1e300))) == .double(1e300))
            #expect(GeneratedContent(Value.string("data:,hi")).kind == .string("data:,hi"))
            #expect(Value(GeneratedContent(Value.string("data:,hi"))) == .string("data:,hi"))
            let object = GeneratedContent(Value.object(["b": 1, "a": 2]))
            #expect(object.jsonString == #"{"a": 2, "b": 1}"#)
        }

        // MARK: - Server

        @Test("A Generable type is a tool's input schema")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func toolFromArguments() throws {
            let tool = try MCP.Tool(
                name: "get_weather", description: "Forecast for a city", arguments: FMWeatherQuery.self)
            expectWire(
                try Value(encoding: tool),
                matches: [
                    "name": "get_weather",
                    "description": "Forecast for a city",
                    "inputSchema": [
                        "type": "object",
                        "description": "A weather query",
                        "additionalProperties": false,
                        "properties": [
                            "city": ["type": "string", "description": "City name"],
                            "days": ["type": "integer", "description": "Days ahead", "minimum": 0, "maximum": 7],
                            "units": ["type": "string", "enum": ["metric", "imperial"]],
                        ],
                        "required": ["city", "units"],
                        "x-order": ["city", "days", "units"],
                    ],
                ])
            #expect(tool.outputSchema == nil)
        }

        @Test("A Generable output type is a tool's output schema")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func toolFromArgumentsAndOutput() throws {
            let tool = try MCP.Tool(
                name: "get_weather", description: nil, arguments: FMWeatherQuery.self, output: FMForecast.self)
            expectWire(
                try #require(tool.outputSchema),
                matches: [
                    "type": "object",
                    "properties": ["city": ["type": "string"], "high": ["type": "number"]],
                    "required": ["city", "high"],
                ])
        }

        @Test("Arguments or output that are not an object throw")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func toolFromNonObject() throws {
            let error = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try MCP.Tool(name: "sky", description: nil, arguments: FMSky.self)
            }
            #expect(error?.pointer == "")
            #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try MCP.Tool(name: "sky", description: nil, arguments: FMWeatherQuery.self, output: String.self)
            }
        }

        @Test("A FoundationModels tool is an MCP tool")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func toolFromFoundationModelsTool() throws {
            let tool = try MCP.Tool(FMWeatherTool(), annotations: .init(readOnlyHint: true))
            #expect(tool.name == "get_weather")
            #expect(tool.description == "Forecast for a city")
            #expect(tool.annotations.readOnlyHint == true)
            let expected = try MCP.Tool(
                name: "get_weather", description: nil, arguments: FMWeatherQuery.self, output: FMForecast.self)
            #expect(tool.inputSchema == expected.inputSchema)
            #expect(tool.outputSchema == expected.outputSchema)

            // A String output has no output schema.
            #expect(try MCP.Tool(FMEchoTool()).outputSchema == nil)
        }

        @Test("A Generable enum property is a self-contained string enum in the input schema")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func toolWithEnumProperties() throws {
            let tool = try MCP.Tool(name: "sky_report", description: nil, arguments: FMSkyReport.self)
            let schema = tool.inputSchema

            // macOS 27 writes the enum inline; macOS 26 may refer to it in `$defs`. Either
            // way, a client must be able to resolve every reference within the schema.
            let defs = schema.objectValue?["$defs"]?.objectValue ?? [:]
            func references(in node: Value) -> [String] {
                switch node {
                case .array(let items): return items.flatMap(references)
                case .object(let keywords):
                    return (keywords["$ref"]?.stringValue.map { [$0] } ?? [])
                        + keywords.values.flatMap(references)
                default: return []
                }
            }
            for ref in references(in: schema) {
                #expect(ref.hasPrefix("#/$defs/") && defs[String(ref.dropFirst("#/$defs/".count))] != nil, "\(ref)")
            }

            let sky: Value = ["type": "string", "enum": ["sunny", "rainy"]]
            #expect(
                normalized(schema) == [
                    "type": "object",
                    "title": "FMSkyReport",
                    "additionalProperties": false,
                    "properties": [
                        "now": ["type": "string", "enum": ["sunny", "rainy"], "description": "The sky now"],
                        "later": sky,
                        "week": ["type": "array", "items": sky],
                    ],
                    "required": ["now", "week"],
                    "x-order": ["now", "later", "week"],
                ], "\(schema)")

            // A client converts the schema back, and the server decodes conforming arguments.
            #expect(try converted(schema, name: "FMSkyReport") == normalized(schema))
            let report = try CallTool.Parameters(
                name: tool.name, arguments: ["now": "sunny", "week": ["rainy", "sunny"]]
            ).arguments(as: FMSkyReport.self)
            #expect(report.now == .sunny)
            #expect(report.later == nil)
            #expect(report.week == [.rainy, .sunny])
            let error = #expect(throws: MCPError.self) {
                try CallTool.Parameters(name: tool.name, arguments: ["now": "cloudy", "week": []])
                    .arguments(as: FMSkyReport.self)
            }
            #expect(error?.code == -32602)
        }

        @Test("Arguments decode into a Generable type")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func argumentsDecode() throws {
            let parameters = CallTool.Parameters(
                name: "get_weather", arguments: ["city": "Zürich", "units": "metric", "days": 2])
            let query = try parameters.arguments(as: FMWeatherQuery.self)
            #expect(query.city == "Zürich")
            #expect(query.days == 2)
            #expect(query.units == "metric")
        }

        @Test("Arguments that do not match or exceed Double integer precision answer -32602")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func argumentsMismatch() throws {
            for arguments: [String: Value]? in [["city": "Zürich"], ["city": 1, "units": "metric"], nil] {
                let parameters = CallTool.Parameters(name: "get_weather", arguments: arguments)
                let error = #expect(throws: MCPError.self) {
                    try parameters.arguments(as: FMWeatherQuery.self)
                }
                #expect(error?.code == -32602)
            }

            // 32-bit Int bounds decode on every architecture (including watchOS arm64_32).
            for id in [1, -1, Int(Int32.max), Int(Int32.min)] {
                let valid = CallTool.Parameters(name: "id_tool", arguments: ["id": .int(id)])
                #expect(try valid.arguments(as: FMLargeIDArguments.self).id == id)
            }
            #expect(CallTool.Parameters.isExactInDouble(1))
            #expect(CallTool.Parameters.isExactInDouble(Int64(Int32.max)))
            #expect(CallTool.Parameters.isExactInDouble(Int64(Int32.min)))
            #expect(CallTool.Parameters.isExactInDouble(Int64(1) << 53))
            #expect(!CallTool.Parameters.isExactInDouble((Int64(1) << 53) + 1))
            #expect(!CallTool.Parameters.isExactInDouble(-(Int64(1) << 53) - 1))
            #expect(JSONSchemaConverter.maxIntegerGuideMagnitude == (Int64(1) << 53) - 1)

            #if _pointerBitWidth(_64)
                // Exact boundary 2^53 succeeds; 2^53 + 1 (top-level or nested) is rejected rather than rounded.
                let exact = CallTool.Parameters(name: "id_tool", arguments: ["id": .int(1 << 53)])
                #expect(try exact.arguments(as: FMLargeIDArguments.self).id == (1 << 53))
                for badIntArgs: [String: Value] in [
                    ["id": .int((1 << 53) + 1)],
                    ["id": 1, "nested": ["list": [.int((1 << 53) + 1)]]],
                ] {
                    let imprecise = CallTool.Parameters(name: "id_tool", arguments: badIntArgs)
                    let precisionError = #expect(throws: MCPError.self) {
                        try imprecise.arguments(as: FMLargeIDArguments.self)
                    }
                    #expect(precisionError?.code == -32602)
                }
            #endif

            // Non-finite numbers (top-level or nested in objects/arrays) answer -32602.
            for badDoubleArgs: [String: Value] in [
                ["id": .double(.nan)],
                ["id": 1, "nested": ["values": [.double(.infinity)]]],
                ["id": 1, "nested": [.double(-.infinity)]],
            ] {
                let nonFinite = CallTool.Parameters(name: "id_tool", arguments: badDoubleArgs)
                let nonFiniteError = #expect(throws: MCPError.self) {
                    try nonFinite.arguments(as: FMLargeIDArguments.self)
                }
                #expect(nonFiniteError?.code == -32602)
            }

            // Custom ConvertibleFromGeneratedContent throwing an MCPError preserves its code.
            let custom = CallTool.Parameters(name: "custom", arguments: [:])
            let rethrown = #expect(throws: MCPError.self) {
                try custom.arguments(as: FMCustomArguments.self)
            }
            #expect(rethrown == .invalidRequest("Custom argument error"))
        }

        @Test("A structure result has structured content, JSON text, metadata, and throws on NaN")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func resultFromStructure() throws {
            let meta = Metadata(fields: ["trace": "1"])
            let result = try CallTool.Result(
                FMForecast(city: "Zürich", high: 21.5), isError: false, meta: meta)
            #expect(result.structuredContent == ["city": "Zürich", "high": 21.5])
            guard case .text(let text, _, _) = try #require(result.content.first) else {
                Issue.record("Expected text content")
                return
            }
            #expect(try wireJSON(text) == ["city": "Zürich", "high": 21.5])
            #expect(result.isError == false)
            #expect(result.meta == meta)

            // Non-finite numbers throw EncodingError instead of trapping inside FoundationModels.
            #expect(throws: EncodingError.self) {
                try CallTool.Result(FMForecast(city: "Zürich", high: .nan))
            }
            #expect(throws: EncodingError.self) {
                try CallTool.Result(Double.infinity)
            }

            // Hand-built GeneratedContent with inconsistent orderedKeys encodes safely via Value.
            let inconsistent = FMHandBuiltOutput(
                content: GeneratedContent(
                    kind: .structure(properties: ["a": .init(kind: .number(1))], orderedKeys: ["a", "missing"])))
            let built = try CallTool.Result(inconsistent)
            #expect(built.structuredContent == ["a": 1])

            // Nil optionals omit the property rather than sending `"advisory": null`, which
            // would violate the non-nullable property in the derived `outputSchema` (both for
            // `@Generable` types and for manual `GeneratedContent(properties:)` conformances).
            let manualTool = try MCP.Tool(
                name: "forecast", description: nil, arguments: FMWeatherQuery.self, output: FMManualForecast.self)
            #expect(
                manualTool.outputSchema?.objectValue?["properties"]?.objectValue?["advisory"]
                    == ["type": "string"])
            #expect(manualTool.outputSchema?.objectValue?["required"] == ["city"])

            let manualNil = try CallTool.Result(FMManualForecast(city: "Zürich", advisory: nil))
            #expect(manualNil.structuredContent == ["city": "Zürich"])
            guard case .text(let manualText, _, _) = try #require(manualNil.content.first) else {
                Issue.record("Expected text content")
                return
            }
            #expect(try wireJSON(manualText) == ["city": "Zürich"])

            let macroNil = try CallTool.Result(FMOptionalForecast(city: "Zürich", advisory: nil))
            #expect(macroNil.structuredContent == ["city": "Zürich"])

            let nestedNil = try CallTool.Result([FMManualForecast(city: "Bern", advisory: nil)])
            #expect(nestedNil.content == [.text(#"[{"city":"Bern"}]"#)])
        }

        @Test("A string result is text, another value its JSON")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func resultFromScalars() throws {
            let meta = Metadata(fields: ["k": "v"])
            let text = try CallTool.Result("Sunny", isError: true, meta: meta)
            #expect(text.content == [.text("Sunny")])
            #expect(text.structuredContent == nil)
            #expect(text.isError == true)
            #expect(text.meta == meta)

            let number = try CallTool.Result(42, isError: false, meta: meta)
            #expect(number.content == [.text("42")])
            #expect(number.structuredContent == nil)
            #expect(number.isError == false)
            #expect(number.meta == meta)

            let list = try CallTool.Result(["a", "b"])
            #expect(list.content == [.text(#"["a","b"]"#)])
        }

        @Test("A FoundationModels tool serves tools/call")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func toolCall() async throws {
            let tool = FMWeatherTool()
            let result = try await tool.call(
                CallTool.Parameters(name: tool.name, arguments: ["city": "Zürich", "units": "metric"]))
            #expect(result.structuredContent == ["city": "Zürich", "high": 21.5])
            #expect(result.isError == false)
        }

        @Test("Tool errors use localizedDescription without leaking internals; MCPError and cancellation throw")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func toolCallErrors() async throws {
            let tool = FMWeatherTool()
            func call(_ city: String) async throws -> CallTool.Result {
                try await tool.call(
                    CallTool.Parameters(name: tool.name, arguments: ["city": .string(city), "units": "metric"]))
            }

            let failed = try await call("Nowhere")
            #expect(failed.isError == true)
            #expect(failed.content == [.text("No such city")])
            #expect(failed.structuredContent == nil)

            // A non-LocalizedError sends neither its stored properties nor the module and type
            // names that the bridged `localizedDescription` contains.
            let internalErr = try await call("SecretDB")
            #expect(internalErr.isError == true)
            #expect(internalErr.content == [.text("The tool failed.")])

            // Non-finite output becomes an isError result rather than crashing the server.
            let nanResult = try await call("NaNCity")
            #expect(nanResult.isError == true)

            let forbidden = await #expect(throws: MCPError.self) { try await call("Forbidden") }
            #expect(forbidden == .invalidRequest("Forbidden city"))
            await #expect(throws: CancellationError.self) { try await call("Cancelled") }

            // Invalid arguments return a sanitized SEP-1303 tool error result, matching Server.addTool.
            let invalid = try await tool.call(CallTool.Parameters(name: tool.name, arguments: ["city": "Zürich"]))
            #expect(invalid.isError == true)
            #expect(invalid.content == [.text("Invalid arguments for tool 'get_weather'.")])
        }

        // MARK: - JSON Schema to GenerationSchema

        /// `schema` converted to a generation schema, encoded back to JSON Schema and
        /// ``normalized(_:)``.
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        private func converted(_ schema: Value, name: String = "t") throws -> Value {
            normalized(try Value(encoding: GenerationSchema(jsonSchema: schema, name: name)))
        }

        /// Converts `schema` and returns both the ``normalized(_:)`` JSON encoding and the number
        /// of converter-emitted dependencies.
        ///
        /// Prefer `dependencyCount` over raw encoded `$defs.count` for schemas with inline `anyOf`
        /// object branches: macOS 27 hoists inline choice branches into `$defs`, whereas macOS 26
        /// and iOS 26 encode them inline inside `anyOf`.
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        private func convertedWithDependencies(
            _ schema: Value, name: String = "t"
        ) throws -> (schema: Value, dependencyCount: Int) {
            var converter = JSONSchemaConverter(document: schema, rootName: name)
            let root = try converter.convertRoot()
            let generated = try GenerationSchema(root: root, dependencies: converter.dependencies)
            return (normalized(try Value(encoding: generated)), converter.dependencies.count)
        }

        /// The encoding of a generation schema without what changes between OS releases.
        ///
        /// A converted schema goes to a `LanguageModelSession`, not on the wire, and the
        /// framework's encoding of it differs by OS release for the same schema: macOS 26
        /// writes a string enum as a `$ref` to a named `$defs` entry and a string `const` as a
        /// one-value enum, macOS 27 writes both inline. So these tests pin what a schema
        /// means: string enums are inlined as `{"type": "string", "enum": [...]}`, and their
        /// `$defs` entries removed. The tool schemas the server sends are compared exactly.
        private func normalized(_ schema: Value) -> Value {
            guard case .object(var root) = schema else { return schema }
            var defs = root["$defs"]?.objectValue ?? [:]
            var inlined: [String: Value] = [:]
            for (name, def) in defs {
                if let values = Self.stringEnumValues(def) {
                    var enumSchema: [String: Value] = ["type": "string", "enum": .array(values.map(Value.string))]
                    enumSchema["description"] = def.objectValue?["description"]
                    inlined[name] = .object(enumSchema)
                }
            }
            func walk(_ node: Value) -> Value {
                switch node {
                case .array(let items):
                    return .array(items.map(walk))
                case .object(var keywords):
                    if let ref = keywords["$ref"]?.stringValue, ref.hasPrefix("#/$defs/"),
                        case .object(var target)? = inlined[String(ref.dropFirst("#/$defs/".count))]
                    {
                        if let description = keywords["description"] { target["description"] = description }
                        return .object(target)
                    }
                    if let values = Self.stringEnumValues(node) {
                        var enumSchema: [String: Value] = ["type": "string", "enum": .array(values.map(Value.string))]
                        enumSchema["description"] = keywords["description"]
                        return .object(enumSchema)
                    }
                    for (key, value) in keywords { keywords[key] = walk(value) }
                    return .object(keywords)
                default:
                    return node
                }
            }
            for name in inlined.keys { defs[name] = nil }
            root["$defs"] = nil
            root = walk(.object(root)).objectValue ?? root
            if !defs.isEmpty { root["$defs"] = walk(.object(defs)) }
            return .object(root)
        }

        /// The values of a schema that accepts only some strings, in any of the forms the
        /// framework writes: `enum`, `const`, or `anyOf` of those.
        private static func stringEnumValues(_ schema: Value) -> [String]? {
            guard let keywords = schema.objectValue else { return nil }
            let other = Set(keywords.keys).subtracting(["type", "enum", "const", "anyOf", "title", "description"])
            guard other.isEmpty, keywords["type"] == nil || keywords["type"] == "string" else { return nil }
            if let values = keywords["enum"]?.arrayValue, keywords["anyOf"] == nil, keywords["const"] == nil {
                let strings = values.compactMap(\.stringValue)
                return strings.count == values.count && !strings.isEmpty ? strings : nil
            }
            if let value = keywords["const"]?.stringValue, keywords["enum"] == nil, keywords["anyOf"] == nil {
                return [value]
            }
            if let choices = keywords["anyOf"]?.arrayValue, keywords["enum"] == nil, keywords["const"] == nil,
                !choices.isEmpty
            {
                var strings: [String] = []
                for choice in choices {
                    guard let values = stringEnumValues(choice) else { return nil }
                    strings += values
                }
                return strings
            }
            return nil
        }

        /// The description of property `name`: beside its `$ref`, or on the `$defs` entry it
        /// refers to (macOS 26 drops a description beside a `$ref` to a choice).
        private func description(ofProperty name: String, in schema: Value) -> String? {
            guard let property = property(name, of: schema)?.objectValue else { return nil }
            if let description = property["description"]?.stringValue { return description }
            guard let ref = property["$ref"]?.stringValue, ref.hasPrefix("#/$defs/") else { return nil }
            return schema.objectValue?["$defs"]?.objectValue?[String(ref.dropFirst("#/$defs/".count))]?
                .objectValue?["description"]?.stringValue
        }

        /// The schema of property `name` of a converted object.
        private func property(_ name: String, of schema: Value) -> Value? {
            schema.objectValue?["properties"]?.objectValue?[name]
        }

        @Test("A plain MCP input schema converts (#169)")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func plainSchema() throws {
            let schema = try converted(
                [
                    "type": "object",
                    "description": "Weather",
                    "properties": [
                        "city": ["type": "string", "description": "City name"],
                        "days": ["type": "integer"],
                    ],
                    "required": ["city"],
                ],
                name: "get_weather")
            expectWire(
                schema,
                matches: [
                    "type": "object",
                    "description": "Weather",
                    "properties": [
                        "city": ["type": "string", "description": "City name"],
                        "days": ["type": "integer"],
                    ],
                    "required": ["city"],
                    "x-order": ["city", "days"],
                ])
        }

        @Test("Empty, passthrough, typeless, and $ref object roots convert; typed root maps throw")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func rootForms() throws {
            for root: Value in [
                ["type": "object"],
                [:],
                ["properties": ["a": ["type": "string"]]],
                ["type": ["object"], "properties": ["a": ["type": "string"]]],
                ["type": "object", "properties": [:], "additionalProperties": false],
                ["type": "object", "additionalProperties": true],
                ["type": "object", "additionalProperties": [:]],
                [
                    "$ref": "#/definitions/Args",
                    "definitions": ["Args": ["type": "object", "properties": ["x": ["type": "integer"]]]],
                ],
                ["allOf": [["type": "object", "properties": ["x": ["type": "integer"]]]]],
            ] {
                let schema = try converted(root)
                #expect(schema.objectValue?["type"] == "object")
            }

            let mapError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try converted(["type": "object", "additionalProperties": ["type": "string"]])
            }
            #expect(mapError?.pointer == "/additionalProperties")

            let minPropsError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try converted(["type": "object", "minProperties": 1])
            }
            #expect(minPropsError?.pointer == "/minProperties")
        }

        @Test("Properties follow deduplicated x-order, then the other keys in sorted order")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func propertyOrder() throws {
            let schema = try converted([
                "type": "object",
                "properties": ["a": ["type": "string"], "b": ["type": "string"], "c": ["type": "string"]],
                "x-order": ["c", "c", "missing", "a", "c"],
            ])
            #expect(schema.objectValue?["x-order"] == ["c", "a", "b"])
        }

        @Test("Strings keep enum and const; pattern is dropped for guided-generation safety")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func strings() throws {
            let schema = try converted([
                "type": "object",
                "properties": [
                    "choice": ["type": "string", "enum": ["a", "b"]],
                    "untyped": ["enum": ["x", nil]],
                    "fixed": ["const": "k"],
                    "word": ["type": "string", "pattern": "^[a-z]+$"],
                    "broken": ["type": "string", "pattern": "[", "format": "email", "minLength": 2],
                ],
                "required": ["choice", "untyped", "fixed", "word", "broken"],
            ])
            #expect(property("choice", of: schema) == ["type": "string", "enum": ["a", "b"]])
            #expect(property("untyped", of: schema) == ["type": "string", "enum": ["x"]])
            #expect(property("fixed", of: schema) == ["type": "string", "enum": ["k"]])
            #expect(property("word", of: schema) == ["type": "string"])
            #expect(property("broken", of: schema) == ["type": "string"])
            #expect(schema.objectValue?["required"] == ["broken", "choice", "fixed", "word"])
        }

        @Test("Numbers keep safe bounds, handle draft-04 exclusive booleans, and drop extreme bounds")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func numbers() throws {
            #if _pointerBitWidth(_64)
                let maxSafeInt = (1 << 53) - 1
                let extremeIntBound: Value = .int(Int.min)
            #else
                let maxSafeInt = Int(Int32.max)
                let extremeIntBound: Value = .double(-9_223_372_036_854_775_808.0)
            #endif
            let schema = try converted([
                "type": "object",
                "properties": [
                    "range": ["type": "integer", "minimum": 1, "maximum": 5],
                    "exclusive": ["type": "integer", "exclusiveMinimum": 0, "exclusiveMaximum": 10],
                    "exclFrac": ["type": "integer", "exclusiveMinimum": 0.5],
                    "boolExclInt": ["type": "integer", "minimum": 1, "exclusiveMinimum": true],
                    "boolExclFracLow": ["type": "integer", "minimum": 1.5, "exclusiveMinimum": true],
                    "boolExclFracHigh": ["type": "integer", "maximum": 2.5, "exclusiveMaximum": true],
                    "low": ["type": "integer", "minimum": 1.5, "maximum": 4.7],
                    "safeInt": ["type": "integer", "minimum": .int(-maxSafeInt), "maximum": .int(maxSafeInt)],
                    "int64Min": ["type": "integer", "minimum": extremeIntBound],
                    "ratio": ["type": "number", "exclusiveMinimum": 0.5, "maximum": 2],
                    "high": ["type": "number", "maximum": 2.5],
                    "float64": [
                        "type": "number",
                        "minimum": .double(-Double.greatestFiniteMagnitude),
                        "maximum": .double(Double.greatestFiniteMagnitude),
                    ],
                    "flag": ["type": "boolean"],
                    "numbers": ["enum": [1, 2, 3]],
                    "mixedEnum": ["enum": [1, "a"]],
                    "intConst": ["const": 3],
                ],
            ])
            #expect(property("range", of: schema) == ["type": "integer", "minimum": 1, "maximum": 5])
            #expect(property("exclusive", of: schema) == ["type": "integer", "minimum": 1, "maximum": 9])
            #expect(property("exclFrac", of: schema) == ["type": "integer", "minimum": 1])
            #expect(property("boolExclInt", of: schema) == ["type": "integer", "minimum": 2])
            #expect(property("boolExclFracLow", of: schema) == ["type": "integer", "minimum": 2])
            #expect(property("boolExclFracHigh", of: schema) == ["type": "integer", "maximum": 2])
            #expect(property("low", of: schema) == ["type": "integer", "minimum": 2, "maximum": 4])
            #expect(
                property("safeInt", of: schema)
                    == ["type": "integer", "minimum": .int(-maxSafeInt), "maximum": .int(maxSafeInt)])
            #expect(property("int64Min", of: schema) == ["type": "integer"])
            expectWire(
                try #require(property("ratio", of: schema)),
                matches: ["type": "number", "minimum": 0.5, "maximum": 2])
            expectWire(try #require(property("high", of: schema)), matches: ["type": "number", "maximum": 2.5])
            #expect(property("float64", of: schema) == ["type": "number"])
            #expect(property("flag", of: schema) == ["type": "boolean"])
            #expect(property("numbers", of: schema) == ["type": "integer"])
            #expect(property("mixedEnum", of: schema) == ["$ref": "#/$defs/GeneratedContent"])
            #expect(property("intConst", of: schema) == ["type": "integer"])
        }

        @Test("Arrays keep items, clamp negative or huge maxItems, handle items:false, and reject huge minItems")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func arrays() throws {
            let schema = try converted([
                "type": "object",
                "properties": [
                    "tags": ["type": "array", "items": ["type": "string"], "minItems": 1, "maxItems": 3],
                    "maxOnly": ["type": "array", "items": ["type": "integer"], "maxItems": 2],
                    "hugeMax": ["type": "array", "items": ["type": "string"], "maxItems": 1_000_000],
                    "inferred": ["items": ["type": "string"]],
                    "closedEmpty": ["type": "array", "items": false],
                    "closedTuple": [
                        "type": "array",
                        "prefixItems": [["type": "string"], ["type": "integer"]],
                        "items": false,
                    ],
                    "numberTuple": [
                        "type": "array",
                        "prefixItems": [["type": "number"], ["type": "number"]],
                        "items": false,
                    ],
                    "legacyTuple": ["type": "array", "items": [["type": "string"]]],
                    "anything": ["type": "array"],
                ],
            ])
            #expect(
                property("tags", of: schema)
                    == ["type": "array", "items": ["type": "string"], "minItems": 1, "maxItems": 3])
            #expect(
                property("maxOnly", of: schema)
                    == ["type": "array", "items": ["type": "integer"], "maxItems": 2])
            #expect(property("hugeMax", of: schema) == ["type": "array", "items": ["type": "string"]])
            #expect(property("inferred", of: schema) == ["type": "array", "items": ["type": "string"]])
            #expect(
                property("closedEmpty", of: schema)
                    == ["type": "array", "items": ["type": "string"], "maxItems": 0])
            #expect(
                property("closedTuple", of: schema)
                    == ["type": "array", "items": ["$ref": "#/$defs/GeneratedContent"], "maxItems": 2])
            #expect(
                property("numberTuple", of: schema)
                    == ["type": "array", "items": ["$ref": "#/$defs/GeneratedContent"], "maxItems": 2])
            #expect(property("legacyTuple", of: schema)?.objectValue?["items"] == ["$ref": "#/$defs/GeneratedContent"])
            #expect(property("anything", of: schema)?.objectValue?["items"] == ["$ref": "#/$defs/GeneratedContent"])
        }

        private static let hugeCountBounds: [Value] = {
            var values: [Value] = [
                .int(Int.max),
                .double(1e20),
                .double(Double(Int32.max) + 1),
                .double(Double.greatestFiniteMagnitude),
            ]
            #if _pointerBitWidth(_64)
                values.append(.int(Int.max - 511))
                values.append(.double(0x1p63.nextDown))
                values.append(.double(0x1p63))
            #endif
            return values
        }()

        private static let contradictoryArrayCountCases: [(Value, Value)] = {
            var cases: [(Value, Value)] = [
                (.int(Int.max), .int(2)),
                (.double(1e20), .int(2)),
                (.double(Double(Int32.max) + 1), .int(2)),
                (.double(Double(Int32.max) + 2), .double(Double(Int32.max) + 1)),
                (.double(1e21), .double(1e20)),
                (.double(Double.greatestFiniteMagnitude), .double(1e20)),
                (.double(1e20), .int(Int.max)),
                (.int(1), .int(0)),
                (.int(1), .double(0.0)),
                (.int(1), .double(-0.0)),
                (.int(1), .int(-1)),
                (.int(1), .int(Int.min)),
                (.int(1), .double(-1.0)),
                (.int(1), .double(-1e20)),
            ]
            #if _pointerBitWidth(_64)
                cases.append((.int(Int.max - 511), .int(2)))
                cases.append((.int((1 << 53) + 1), .int(1 << 53)))
                cases.append((.int(Int.max), .int(Int.max - 1)))
                cases.append((.double(0x1p63), .int(Int.max)))
                cases.append((.int(Int.max), .double(0x1p63.nextDown)))
            #endif
            return cases
        }()

        private static let orderedHugeArrayCountCases: [(Value, Value)] = {
            var cases: [(Value, Value)] = [
                (.double(1e20), .double(1e21)),
                (.double(1e20), .double(1e20)),
                (.int(Int.max), .double(1e20)),
            ]
            #if _pointerBitWidth(_64)
                cases.append((.int(Int.max), .double(0x1p63)))
                cases.append((.double(0x1p63.nextDown), .int(Int.max)))
            #endif
            return cases
        }()

        @Test(
            "Root and root-choice minProperties reject large Int and huge Double bounds",
            arguments: Self.hugeCountBounds + [.double(1.0)])
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func rootMinPropertiesRejectLargeBounds(value: Value) throws {
            let rootErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try converted(["type": "object", "minProperties": value])
            }
            #expect(rootErr?.reason == .invalidRoot)
            #expect(rootErr?.pointer == "/minProperties")

            let anyOfErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try converted(["anyOf": [["type": "object", "minProperties": value]]])
            }
            #expect(anyOfErr?.reason == .invalidRoot)
            #expect(anyOfErr?.pointer == "/anyOf/0/minProperties")

            let oneOfErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try converted(["oneOf": [["type": "object", "minProperties": value]]])
            }
            #expect(oneOfErr?.reason == .invalidRoot)
            #expect(oneOfErr?.pointer == "/oneOf/0/minProperties")
        }

        @Test(
            "Contradictory array minItems > maxItems throw invalidBounds across representations",
            arguments: Self.contradictoryArrayCountCases)
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func contradictoryArrayCountBoundsThrow(minValue: Value, maxValue: Value) throws {
            let err = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try converted([
                    "type": "object",
                    "properties": [
                        "a": ["type": "array", "items": ["type": "string"], "minItems": minValue, "maxItems": maxValue]
                    ],
                ])
            }
            #expect(err?.reason == .invalidBounds)
            #expect(err?.pointer == "/properties/a")
            #expect(err?.message == "minItems is greater than maxItems")
        }

        @Test(
            "Oversized array minItems throw invalidBounds for unbounded and items:false schemas",
            arguments: Self.hugeCountBounds + [.int(1_001), .double(1_001.0)])
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func oversizedArrayMinItemsThrow(minValue: Value) throws {
            let exceedsErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try converted([
                    "type": "object",
                    "properties": ["a": ["type": "array", "items": ["type": "string"], "minItems": minValue]],
                ])
            }
            #expect(exceedsErr?.reason == .invalidBounds)
            #expect(exceedsErr?.pointer == "/properties/a/minItems")
            #expect(exceedsErr?.message == "minItems exceeds 1000")

            let closedErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try converted([
                    "type": "object",
                    "properties": ["a": ["type": "array", "items": false, "minItems": minValue]],
                ])
            }
            #expect(closedErr?.reason == .invalidBounds)
            #expect(closedErr?.pointer == "/properties/a")
            #expect(closedErr?.message == "minItems is greater than maxItems")
        }

        @Test(
            "Ordered huge array minItems <= maxItems above 1000 report minItems pointer",
            arguments: Self.orderedHugeArrayCountCases)
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func orderedHugeArrayCountBoundsThrowAtMinItems(minValue: Value, maxValue: Value) throws {
            let orderedErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try converted([
                    "type": "object",
                    "properties": [
                        "a": ["type": "array", "items": ["type": "string"], "minItems": minValue, "maxItems": maxValue]
                    ],
                ])
            }
            #expect(orderedErr?.reason == .invalidBounds)
            #expect(orderedErr?.pointer == "/properties/a/minItems")
            #expect(orderedErr?.message == "minItems exceeds 1000")
        }

        @Test(
            "Non-positive, fractional, non-finite, and non-numeric minProperties are accepted",
            arguments: [
                .int(0), .int(-1), .int(Int.min),
                .double(0.0), .double(-0.0), .double(-1.0), .double(-1e20),
                .double(1.5), .double(-1.5),
                .double(Double.leastNonzeroMagnitude), .double(-Double.leastNonzeroMagnitude),
                .double(.nan), .double(.infinity), .double(-.infinity),
                .string("5"), .bool(true), .null, .array([]), .object([:]),
            ] as [Value])
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func acceptedRootMinProperties(value: Value) throws {
            let root = try converted(["type": "object", "minProperties": value])
            #expect(root.objectValue?["type"] == "object")
        }

        @Test(
            "Array count controls keep valid limits, clamp negative bounds, and ignore non-integral values",
            arguments: [
                (
                    "intMaxCap",
                    ["type": "array", "items": ["type": "string"], "minItems": 1, "maxItems": .int(Int.max)],
                    ["type": "array", "items": ["type": "string"], "minItems": 1]
                ),
                (
                    "doubleHugeCap",
                    ["type": "array", "items": ["type": "string"], "minItems": 1, "maxItems": .double(1e20)],
                    ["type": "array", "items": ["type": "string"], "minItems": 1]
                ),
                (
                    "closedHugeCap",
                    [
                        "type": "array",
                        "prefixItems": [["type": "string"], ["type": "integer"]],
                        "items": false,
                        "maxItems": .double(1e20),
                    ],
                    ["type": "array", "items": ["$ref": "#/$defs/GeneratedContent"], "maxItems": 2]
                ),
                (
                    "closedSmallerCap",
                    [
                        "type": "array",
                        "prefixItems": [["type": "string"], ["type": "integer"]],
                        "items": false,
                        "maxItems": .double(1.0),
                    ],
                    ["type": "array", "items": ["$ref": "#/$defs/GeneratedContent"], "maxItems": 1]
                ),
                (
                    "closedNegativeCap",
                    [
                        "type": "array",
                        "prefixItems": [["type": "string"], ["type": "integer"]],
                        "items": false,
                        "maxItems": .double(-1.0),
                    ],
                    ["type": "array", "items": ["$ref": "#/$defs/GeneratedContent"], "maxItems": 0]
                ),
                (
                    "exactDoubles",
                    ["type": "array", "items": ["type": "string"], "minItems": .double(2.0), "maxItems": .double(4.0)],
                    ["type": "array", "items": ["type": "string"], "minItems": 2, "maxItems": 4]
                ),
                (
                    "limitInt",
                    ["type": "array", "items": ["type": "string"], "minItems": 1_000, "maxItems": 10_000],
                    ["type": "array", "items": ["type": "string"], "minItems": 1_000, "maxItems": 10_000]
                ),
                (
                    "limitDouble",
                    [
                        "type": "array", "items": ["type": "string"],
                        "minItems": .double(1_000.0), "maxItems": .double(10_000.0),
                    ],
                    ["type": "array", "items": ["type": "string"], "minItems": 1_000, "maxItems": 10_000]
                ),
                (
                    "overMaxInt",
                    ["type": "array", "items": ["type": "string"], "maxItems": 10_001],
                    ["type": "array", "items": ["type": "string"]]
                ),
                (
                    "overMaxDouble",
                    ["type": "array", "items": ["type": "string"], "maxItems": .double(10_001.0)],
                    ["type": "array", "items": ["type": "string"]]
                ),
                (
                    "zeroIntMax",
                    ["type": "array", "items": ["type": "string"], "maxItems": .int(0)],
                    ["type": "array", "items": ["type": "string"], "maxItems": 0]
                ),
                (
                    "zeroDoubleMax",
                    ["type": "array", "items": ["type": "string"], "maxItems": .double(0.0)],
                    ["type": "array", "items": ["type": "string"], "maxItems": 0]
                ),
                (
                    "negZeroMax",
                    ["type": "array", "items": ["type": "string"], "maxItems": .double(-0.0)],
                    ["type": "array", "items": ["type": "string"], "maxItems": 0]
                ),
                (
                    "negMax",
                    ["type": "array", "items": ["type": "string"], "maxItems": .double(-1e20)],
                    ["type": "array", "items": ["type": "string"], "maxItems": 0]
                ),
                (
                    "fractional",
                    ["type": "array", "items": ["type": "string"], "minItems": .double(1.5), "maxItems": .double(2.5)],
                    ["type": "array", "items": ["type": "string"]]
                ),
                (
                    "negFractionalWithMin",
                    ["type": "array", "items": ["type": "string"], "minItems": 1, "maxItems": .double(-0.5)],
                    ["type": "array", "items": ["type": "string"], "minItems": 1]
                ),
                (
                    "negFractional",
                    ["type": "array", "items": ["type": "string"], "minItems": .double(-0.5), "maxItems": .double(-1.5)],
                    ["type": "array", "items": ["type": "string"]]
                ),
                (
                    "subnormals",
                    [
                        "type": "array", "items": ["type": "string"],
                        "minItems": .double(Double.leastNonzeroMagnitude),
                        "maxItems": .double(-Double.leastNonzeroMagnitude),
                    ],
                    ["type": "array", "items": ["type": "string"]]
                ),
                (
                    "posInfMin",
                    ["type": "array", "items": ["type": "string"], "minItems": .double(.infinity), "maxItems": .double(.nan)],
                    ["type": "array", "items": ["type": "string"]]
                ),
                (
                    "nanMin",
                    ["type": "array", "items": ["type": "string"], "minItems": .double(.nan), "maxItems": .double(.infinity)],
                    ["type": "array", "items": ["type": "string"]]
                ),
                (
                    "negInf",
                    ["type": "array", "items": ["type": "string"], "minItems": .double(-.infinity), "maxItems": .double(-.infinity)],
                    ["type": "array", "items": ["type": "string"]]
                ),
                (
                    "nonNumeric",
                    ["type": "array", "items": ["type": "string"], "minItems": .string("5"), "maxItems": .bool(true)],
                    ["type": "array", "items": ["type": "string"]]
                ),
                (
                    "nullAndContainers",
                    ["type": "array", "items": ["type": "string"], "minItems": .null, "maxItems": .array([])],
                    ["type": "array", "items": ["type": "string"]]
                ),
                (
                    "objectCount",
                    ["type": "array", "items": ["type": "string"], "minItems": .object([:])],
                    ["type": "array", "items": ["type": "string"]]
                ),
            ] as [(String, Value, Value)])
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func arrayCountBoundControls(name: String, propertySchema: Value, expected: Value) throws {
            let schema = try converted(["type": "object", "properties": [name: propertySchema]])
            #expect(property(name, of: schema) == expected)
        }

        @Test("Wire-decoded JSON schemas and items:false capping enforce exact count bounds")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func wireDecodedAndItemsFalseCountBounds() throws {
            // items: false caps huge rawMax to prefixItems.count before comparing rawMin > rawMax.
            let closedCappedErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try converted([
                    "type": "object",
                    "properties": [
                        "a": [
                            "type": "array",
                            "prefixItems": [["type": "string"], ["type": "integer"]],
                            "items": false,
                            "minItems": 3,
                            "maxItems": .double(1e20),
                        ]
                    ],
                ])
            }
            #expect(closedCappedErr?.reason == .invalidBounds)
            #expect(closedCappedErr?.pointer == "/properties/a")
            #expect(closedCappedErr?.message == "minItems is greater than maxItems")

            // Wire-decoded JSON schemas with huge integer / scientific-notation counts must also reject.
            let wireRoot = try JSONDecoder().decode(
                Value.self, from: Data(#"{"type":"object","minProperties":9223372036854775807}"#.utf8))
            let wireRootErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try converted(wireRoot)
            }
            #expect(wireRootErr?.reason == .invalidRoot)
            #expect(wireRootErr?.pointer == "/minProperties")

            let wireArray = try JSONDecoder().decode(
                Value.self,
                from: Data(
                    #"{"type":"object","properties":{"a":{"type":"array","minItems":1e20,"maxItems":2}}}"#.utf8
                ))
            let wireArrayErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try converted(wireArray)
            }
            #expect(wireArrayErr?.reason == .invalidBounds)
            #expect(wireArrayErr?.pointer == "/properties/a")
            #expect(wireArrayErr?.message == "minItems is greater than maxItems")
        }

        @Test("anyOf, oneOf, sibling object properties, and deduplicated type lists convert")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func choices() throws {
            let schema = try converted([
                "type": "object",
                "properties": [
                    "either": ["anyOf": [["type": "string"], ["type": "integer"]], "description": "Either"],
                    "one": ["oneOf": [["type": "string"], ["type": "boolean"]]],
                    "maybe": ["anyOf": [["type": "string"], ["const": nil]]],
                    "listed": ["type": ["integer", "null"]],
                    "several": ["type": ["string", "integer", "null"]],
                    "dupTypes": ["type": ["string", "string"]],
                    "merged": [
                        "type": "object",
                        "properties": [
                            "name": ["type": "string"],
                            "a": ["type": "string"],
                            "b": ["type": "string"],
                        ],
                        "required": ["name"],
                        "anyOf": [["required": ["a"]], ["required": ["b"]]],
                    ],
                    "mergedRefs": [
                        "type": "object",
                        "properties": ["id": ["type": "string"]],
                        "required": ["id"],
                        "oneOf": [
                            ["$ref": "#/$defs/VariantA", "description": "First"],
                            ["$ref": "#/$defs/VariantB"],
                        ],
                    ],
                ],
                "required": ["either", "one", "maybe", "listed", "several", "dupTypes", "merged", "mergedRefs"],
                "$defs": [
                    "VariantA": [
                        "type": "object",
                        "properties": ["a": ["type": "integer"]],
                        "required": ["a"],
                    ],
                    "VariantB": [
                        "type": "object",
                        "properties": ["b": ["type": "boolean"]],
                        "required": ["b"],
                    ],
                ],
            ])
            #expect(property("either", of: schema)?.objectValue?["$ref"] == "#/$defs/t.either")
            #expect(description(ofProperty: "either", in: schema) == "Either")
            #expect(property("one", of: schema) == ["$ref": "#/$defs/t.one"])
            #expect(property("maybe", of: schema) == ["type": "string"])
            #expect(property("listed", of: schema) == ["type": "integer"])
            #expect(property("several", of: schema) == ["$ref": "#/$defs/t.several"])
            #expect(property("dupTypes", of: schema) == ["type": "string"])
            #expect(property("merged", of: schema) == ["$ref": "#/$defs/t.merged"])
            #expect(property("mergedRefs", of: schema) == ["$ref": "#/$defs/t.mergedRefs"])
            let defs = try #require(schema.objectValue?["$defs"]?.objectValue)
            expectWire(try #require(defs["t.either"]), matches: ["anyOf": [["type": "string"], ["type": "integer"]]])
            expectWire(try #require(defs["t.several"]), matches: ["anyOf": [["type": "string"], ["type": "integer"]]])
            expectWire(try #require(defs["t.merged.0"]), matches: ["required": ["a", "name"]])
            expectWire(try #require(defs["t.merged.1"]), matches: ["required": ["b", "name"]])
            expectWire(
                try #require(defs["t.mergedRefs.0"]),
                matches: [
                    "description": "First",
                    "properties": ["a": ["type": "integer"], "id": ["type": "string"]],
                    "required": ["a", "id"],
                ])
            expectWire(
                try #require(defs["t.mergedRefs.1"]),
                matches: [
                    "properties": ["b": ["type": "boolean"], "id": ["type": "string"]],
                    "required": ["b", "id"],
                ])
            #expect(schema.objectValue?["required"] == ["dupTypes", "either", "merged", "mergedRefs", "one"])

            // Root-level `oneOf` with `$ref` branches also merges sibling `properties` and `required`.
            let rootMerged = try converted([
                "type": "object",
                "properties": ["id": ["type": "string"]],
                "required": ["id"],
                "oneOf": [["$ref": "#/$defs/VariantA"], ["$ref": "#/$defs/VariantB"]],
                "$defs": [
                    "VariantA": ["type": "object", "properties": ["a": ["type": "integer"]], "required": ["a"]],
                    "VariantB": ["type": "object", "properties": ["b": ["type": "boolean"]], "required": ["b"]],
                ],
            ])
            let rootDefs = try #require(rootMerged.objectValue?["$defs"]?.objectValue)
            expectWire(try #require(rootDefs["t.0"]), matches: ["required": ["a", "id"]])
            expectWire(try #require(rootDefs["t.1"]), matches: ["required": ["b", "id"]])
        }

        @Test("References follow $defs, definitions, property pointers, percent-encoding, and preserve nullability")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func references() throws {
            let schema = try converted([
                "type": "object",
                "properties": [
                    "from": ["type": "object", "properties": ["x": ["type": "number"]], "required": ["x"]],
                    "to": ["$ref": "#/properties/from"],
                    "location": ["$ref": "#/$defs/Location", "description": "Where"],
                    "optLocation": ["anyOf": [["$ref": "#/$defs/Location"], ["type": "null"]]],
                    "unit": ["$ref": "#/definitions/Unit"],
                    "aliasUnit": ["$ref": "#/$defs/UnitAlias"],
                    "shape": ["$ref": "#/$defs/Shape"],
                    "maybe1": ["$ref": "#/$defs/MaybeObj"],
                    "maybe2": ["$ref": "#/$defs/MaybeObj"],
                    "encoded": ["$ref": "#/$defs/My%20Type"],
                    "list1": ["$ref": "#/$defs/ItemList"],
                    "list2": ["$ref": "#/$defs/ItemList"],
                    "parent": ["$ref": "#"],
                    "wrapped": ["allOf": [["$ref": "#/$defs/Location"]]],
                ],
                "required": ["from", "to", "location", "optLocation", "maybe1", "maybe2"],
                "$defs": [
                    "Location": ["type": "object", "properties": ["lat": ["type": "number"]], "required": ["lat"]],
                    "UnitAlias": ["$ref": "#/definitions/Unit"],
                    "Shape": ["anyOf": [["type": "string"], ["type": "integer"]]],
                    "MaybeObj": [
                        "type": ["object", "null"],
                        "properties": ["flag": ["type": "boolean"]],
                    ],
                    "My Type": ["const": "special"],
                    "ItemList": [
                        "type": "array",
                        "items": ["type": "object", "properties": ["id": ["type": "string"]]],
                    ],
                ],
                "definitions": ["Unit": ["type": "string", "enum": ["c", "f"]]],
            ])
            #expect(property("location", of: schema) == ["$ref": "#/$defs/Location", "description": "Where"])
            #expect(property("optLocation", of: schema) == ["$ref": "#/$defs/Location"])
            #expect(property("unit", of: schema) == ["type": "string", "enum": ["c", "f"]])
            #expect(property("aliasUnit", of: schema) == ["type": "string", "enum": ["c", "f"]])
            #expect(property("shape", of: schema) == ["$ref": "#/$defs/Shape"])
            #expect(property("encoded", of: schema) == ["type": "string", "enum": ["special"]])
            #expect(property("parent", of: schema) == ["$ref": "#"])
            #expect(property("wrapped", of: schema) == ["$ref": "#/$defs/Location"])
            // Both maybe1 and maybe2 inherit MaybeObj's nullability, and optLocation is optional.
            #expect(schema.objectValue?["required"] == ["from", "location", "to"])
            let defs = try #require(schema.objectValue?["$defs"]?.objectValue)
            expectWire(
                try #require(defs["Location"]),
                matches: ["type": "object", "properties": ["lat": ["type": "number"]], "required": ["lat"]])
            expectWire(try #require(defs["Shape"]), matches: ["anyOf": [["type": "string"], ["type": "integer"]]])
        }

        @Test("A recursive definition refers to itself")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func recursiveDefinition() throws {
            let schema = try converted([
                "type": "object",
                "properties": ["tree": ["$ref": "#/$defs/Tree"]],
                "$defs": [
                    "Tree": [
                        "type": "object",
                        "properties": ["children": ["type": "array", "items": ["$ref": "#/$defs/Tree"]]],
                    ]
                ],
            ])
            expectWire(
                try #require(schema.objectValue?["$defs"]?.objectValue?["Tree"]),
                matches: ["properties": ["children": ["items": ["$ref": "#/$defs/Tree"]]]])
        }

        @Test("Guarded recursive unnamed $defs wrappers convert independently of property order")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func guardedRecursiveUnnamedRefWrappers() throws {
            // (1) Nullable recursive `$ref` wrapper (`NullableTree -> Tree -> child: NullableTree`).
            let nullableTreeSchema = try converted([
                "type": "object",
                "required": ["root"],
                "properties": ["root": ["$ref": "#/$defs/NullableTree"]],
                "$defs": [
                    "NullableTree": ["anyOf": [["$ref": "#/$defs/Tree"], ["type": "null"]]],
                    "Tree": [
                        "type": "object",
                        "required": ["value", "child"],
                        "properties": [
                            "value": ["type": "string"],
                            "child": ["$ref": "#/$defs/NullableTree"],
                        ],
                    ],
                ],
            ])
            #expect(property("root", of: nullableTreeSchema) == ["$ref": "#/$defs/Tree"])
            let rootRequired = nullableTreeSchema.objectValue?["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
            #expect(!rootRequired.contains("root"))
            let treeDef = try #require(nullableTreeSchema.objectValue?["$defs"]?.objectValue?["Tree"])
            expectWire(
                treeDef,
                matches: [
                    "type": "object",
                    "properties": [
                        "value": ["type": "string"],
                        "child": ["$ref": "#/$defs/Tree"],
                    ],
                    "required": ["value"],
                ])

            // (2) Shared recursive array `$defs` wrapper (`NodeList -> Node -> children: NodeList`),
            // converting identically regardless of sibling property ordering.
            let nodeListDefs: Value = [
                "NodeList": ["type": "array", "items": ["$ref": "#/$defs/Node"]],
                "Node": [
                    "type": "object",
                    "required": ["name", "children"],
                    "properties": [
                        "name": ["type": "string"],
                        "children": ["$ref": "#/$defs/NodeList"],
                    ],
                ],
            ]
            for properties: [String: Value] in [
                ["nodes": ["$ref": "#/$defs/NodeList"]],
                ["a_node": ["$ref": "#/$defs/Node"], "nodes": ["$ref": "#/$defs/NodeList"]],
                ["nodes": ["$ref": "#/$defs/NodeList"], "z_node": ["$ref": "#/$defs/Node"]],
            ] {
                let nodeListSchema = try converted([
                    "type": "object",
                    "properties": .object(properties),
                    "$defs": nodeListDefs,
                ])
                expectWire(
                    try #require(property("nodes", of: nodeListSchema)),
                    matches: ["type": "array", "items": ["$ref": "#/$defs/Node"]])
                expectWire(
                    try #require(nodeListSchema.objectValue?["$defs"]?.objectValue?["Node"]),
                    matches: [
                        "type": "object",
                        "properties": [
                            "name": ["type": "string"],
                            "children": ["type": "array", "items": ["$ref": "#/$defs/Node"]],
                        ],
                    ])
            }

            // (3) Chained unnamed wrappers (`NullableList -> NodeList -> Node`), `allOf` wrappers,
            // and root `$ref` into a named object with a nullable recursive wrapper.
            let chainedSchema = try converted([
                "type": "object",
                "required": ["nodes"],
                "properties": ["nodes": ["$ref": "#/$defs/NullableList"]],
                "$defs": [
                    "NullableList": ["anyOf": [["$ref": "#/$defs/NodeList"], ["type": "null"]]],
                    "NodeList": ["type": "array", "items": ["$ref": "#/$defs/Node"]],
                    "Node": [
                        "type": "object",
                        "required": ["name", "children"],
                        "properties": [
                            "name": ["type": "string"],
                            "children": ["$ref": "#/$defs/NullableList"],
                        ],
                    ],
                ],
            ])
            let chainedRootReq = chainedSchema.objectValue?["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
            #expect(!chainedRootReq.contains("nodes"))
            let chainedNode = try #require(chainedSchema.objectValue?["$defs"]?.objectValue?["Node"])
            let chainedNodeReq = chainedNode.objectValue?["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
            #expect(chainedNodeReq == ["name"])
            expectWire(
                try #require(chainedNode.objectValue?["properties"]?.objectValue?["children"]),
                matches: ["type": "array", "items": ["$ref": "#/$defs/Node"]])

            let allOfWrapperSchema = try converted([
                "type": "object",
                "properties": ["root": ["$ref": "#/$defs/WrappedTree"]],
                "$defs": [
                    "WrappedTree": ["allOf": [["$ref": "#/$defs/Tree"]]],
                    "Tree": [
                        "type": "object",
                        "properties": ["child": ["$ref": "#/$defs/WrappedTree"]],
                    ],
                ],
            ])
            expectWire(
                try #require(allOfWrapperSchema.objectValue?["$defs"]?.objectValue?["Tree"]),
                matches: ["properties": ["child": ["$ref": "#/$defs/Tree"]]])

            let rootRefWrapperSchema = try converted([
                "$ref": "#/$defs/Tree",
                "$defs": [
                    "NullableTree": ["anyOf": [["$ref": "#/$defs/Tree"], ["type": "null"]]],
                    "Tree": [
                        "type": "object",
                        "properties": [
                            "value": ["type": "string"],
                            "child": ["$ref": "#/$defs/NullableTree"],
                        ],
                    ],
                ],
            ])
            #expect(property("child", of: rootRefWrapperSchema) == ["$ref": "#/$defs/Tree"])

            // (4) Guarded array entered before a named multi-branch choice (`Arr -> Expr -> Arr`),
            // both direct and through a nullable wrapper, independently of entry order.
            let arrayChoiceDefs: Value = [
                "NullableArr": ["anyOf": [["$ref": "#/$defs/Arr"], ["type": "null"]]],
                "Arr": ["type": "array", "items": ["$ref": "#/$defs/Expr"]],
                "Expr": [
                    "anyOf": [
                        ["$ref": "#/$defs/NullableArr"],
                        ["type": "string"],
                    ]
                ],
            ]
            for entryRef in ["#/$defs/NullableArr", "#/$defs/Arr", "#/$defs/Expr"] {
                let exprSchema = try converted([
                    "type": "object",
                    "properties": ["x": ["$ref": .string(entryRef)]],
                    "$defs": arrayChoiceDefs,
                ])
                expectWire(
                    try #require(exprSchema.objectValue?["$defs"]?.objectValue?["Expr"]),
                    matches: [
                        "anyOf": [
                            ["type": "array", "items": ["$ref": "#/$defs/Expr"]],
                            ["type": "string"],
                        ]
                    ])
            }

            // (5) Mutually recursive named objects each entered through unnamed nullable wrappers.
            let mutualSchema = try converted([
                "type": "object",
                "properties": ["start": ["$ref": "#/$defs/OuterWrapper"]],
                "$defs": [
                    "OuterWrapper": ["anyOf": [["$ref": "#/$defs/OuterNode"], ["type": "null"]]],
                    "OuterNode": [
                        "type": "object",
                        "properties": ["inner": ["$ref": "#/$defs/InnerWrapper"]],
                    ],
                    "InnerWrapper": ["anyOf": [["$ref": "#/$defs/InnerNode"], ["type": "null"]]],
                    "InnerNode": [
                        "type": "object",
                        "properties": [
                            "back": ["$ref": "#/$defs/OuterWrapper"],
                            "self": ["$ref": "#/$defs/InnerWrapper"],
                        ],
                    ],
                ],
            ])
            expectWire(
                try #require(mutualSchema.objectValue?["$defs"]?.objectValue?["InnerNode"]),
                matches: [
                    "properties": [
                        "back": ["$ref": "#/$defs/OuterNode"],
                        "self": ["$ref": "#/$defs/InnerNode"],
                    ]
                ])

            // (6) Shared unnamed array wrapper whose inline `items` is a named multi-branch choice
            // (8 variants, which would exceed `maxDepth` on O(k) re-entry), inline object, nullable
            // inline object, or multi-type schema promotes `items` once into `$defs` with O(1) depth
            // and no duplicate definitions.
            var blockDefs: [String: Value] = [:]
            var blockBranches: [Value] = []
            for i in 0..<8 {
                blockBranches.append(["$ref": .string("#/$defs/B\(i)")])
                blockDefs["B\(i)"] = [
                    "type": "object",
                    "properties": [
                        "tag": ["type": "string"],
                        "children": ["$ref": "#/$defs/BlockList"],
                    ],
                ]
            }
            blockDefs["BlockList"] = [
                "type": "array",
                "items": ["anyOf": .array(blockBranches)],
            ]
            for (propName, entryRef) in [("blocks", "#/$defs/BlockList"), ("root", "#/$defs/B0")] {
                let blockSchema = try converted([
                    "type": "object",
                    "properties": [propName: ["$ref": .string(entryRef)]],
                    "$defs": .object(blockDefs),
                ])
                let defs = try #require(blockSchema.objectValue?["$defs"]?.objectValue)
                #expect(defs.count == 9)
                let b0Children = try #require(
                    defs["B0"]?.objectValue?["properties"]?.objectValue?["children"]?.objectValue?["items"]?
                        .objectValue?["$ref"]?.stringValue)
                for i in 1..<8 {
                    let biChildren = try #require(
                        defs["B\(i)"]?.objectValue?["properties"]?.objectValue?["children"]?.objectValue?["items"]?
                            .objectValue?["$ref"]?.stringValue)
                    #expect(biChildren == b0Children)
                }
            }

            let inlineItemObjectSchema = try converted([
                "type": "object",
                "properties": ["list": ["$ref": "#/$defs/ItemList"]],
                "$defs": [
                    "ItemList": [
                        "type": "array",
                        "items": [
                            "type": ["object", "null"],
                            "properties": [
                                "id": ["type": "string"],
                                "node": ["$ref": "#/$defs/Node"],
                            ],
                        ],
                    ],
                    "Node": [
                        "type": "object",
                        "properties": ["items": ["$ref": "#/$defs/ItemList"]],
                    ],
                ],
            ])
            let itemObjectDefs = try #require(inlineItemObjectSchema.objectValue?["$defs"]?.objectValue)
            #expect(itemObjectDefs.count == 2)
            let rootItemRef = try #require(
                property("list", of: inlineItemObjectSchema)?.objectValue?["items"]?.objectValue?["$ref"]?.stringValue)
            let nodeItemRef = try #require(
                itemObjectDefs["Node"]?.objectValue?["properties"]?.objectValue?["items"]?.objectValue?["items"]?
                    .objectValue?["$ref"]?.stringValue)
            #expect(rootItemRef == nodeItemRef)

            let inlineMultiTypeSchema = try converted([
                "type": "object",
                "properties": ["list": ["$ref": "#/$defs/MultiList"]],
                "$defs": [
                    "MultiList": [
                        "type": "array",
                        "items": [
                            "type": ["object", "string"],
                            "properties": ["node": ["$ref": "#/$defs/Node"]],
                        ],
                    ],
                    "Node": [
                        "type": "object",
                        "properties": ["items": ["$ref": "#/$defs/MultiList"]],
                    ],
                ],
            ])
            let multiItemRef = try #require(
                property("list", of: inlineMultiTypeSchema)?.objectValue?["items"]?.objectValue?["$ref"]?.stringValue)
            let multiNodeItemRef = try #require(
                inlineMultiTypeSchema.objectValue?["$defs"]?.objectValue?["Node"]?.objectValue?["properties"]?
                    .objectValue?["items"]?.objectValue?["items"]?.objectValue?["$ref"]?.stringValue)
            #expect(multiItemRef == multiNodeItemRef)

            // Inline multi-branch `items` choice declaring its own sibling `properties` (no
            // inherited base) and inherited `propertyCanonicalPrefixes` object properties both
            // reuse `inProgressInlineNamed` / `namedReferences` by canonical pointer in O(1) depth.
            var siblingBlockDefs: [String: Value] = [:]
            var siblingBlockBranches: [Value] = []
            for i in 0..<8 {
                siblingBlockBranches.append(["$ref": .string("#/$defs/SB\(i)")])
                siblingBlockDefs["SB\(i)"] = [
                    "type": "object",
                    "properties": [
                        "val": ["type": "string"],
                        "children": ["$ref": "#/$defs/SiblingBlockList"],
                    ],
                ]
            }
            siblingBlockDefs["SiblingBlockList"] = [
                "type": "array",
                "items": [
                    "properties": [
                        "shared": [
                            "type": "object",
                            "properties": ["node": ["$ref": "#/$defs/SB0"]],
                        ]
                    ],
                    "anyOf": .array(siblingBlockBranches),
                ],
            ]
            let siblingBlockSchema = try converted([
                "type": "object",
                "properties": ["blocks": ["$ref": "#/$defs/SiblingBlockList"]],
                "$defs": .object(siblingBlockDefs),
            ])
            let siblingBlockItemRef = try #require(
                property("blocks", of: siblingBlockSchema)?.objectValue?["items"]?.objectValue?["$ref"]?.stringValue)
            let sb0ChildrenRef = try #require(
                siblingBlockSchema.objectValue?["$defs"]?.objectValue?["SB0"]?.objectValue?["properties"]?
                    .objectValue?["children"]?.objectValue?["items"]?.objectValue?["$ref"]?.stringValue)
            #expect(siblingBlockItemRef == sb0ChildrenRef)
            // Verify inherited `shared` property under `SiblingBlockList/items/properties/shared`
            // converts cleanly alongside merged `$ref` branches.
            #expect(objectDeclaring("node", in: siblingBlockSchema) != nil)

            // Non-redirected inline object choice branches inheriting sibling `shared` exercise
            // canonical-pointer keying (`effectiveCanonical != pointer`) in `convert()` so `shared`
            // is promoted once into `$defs` and reused across both branches and `Node.sharedRef`.
            let inheritedCanonReuseSchema = try converted([
                "type": "object",
                "properties": ["list": ["$ref": "#/$defs/InlineChoiceArr"]],
                "$defs": [
                    "InlineChoiceArr": [
                        "type": "array",
                        "items": [
                            "properties": [
                                "shared": [
                                    "type": "object",
                                    "properties": ["back": ["$ref": "#/$defs/Node"]],
                                ]
                            ],
                            "anyOf": [
                                ["type": "object", "properties": ["a": ["type": "string"]]],
                                ["type": "object", "properties": ["b": ["type": "integer"]]],
                            ],
                        ],
                    ],
                    "Node": [
                        "type": "object",
                        "properties": [
                            "list": ["$ref": "#/$defs/InlineChoiceArr"],
                            "sharedRef": ["$ref": "#/$defs/InlineChoiceArr/items/properties/shared"],
                        ],
                    ],
                ],
            ])
            let nodeSharedRef = try #require(
                inheritedCanonReuseSchema.objectValue?["$defs"]?.objectValue?["Node"]?.objectValue?["properties"]?
                    .objectValue?["sharedRef"]?.objectValue?["$ref"]?.stringValue)
            let branch0Obj = try #require(objectDeclaring("a", in: inheritedCanonReuseSchema))
            let branch1Obj = try #require(objectDeclaring("b", in: inheritedCanonReuseSchema))
            #expect(branch0Obj["properties"]?.objectValue?["shared"]?.objectValue?["$ref"]?.stringValue == nodeSharedRef)
            #expect(branch1Obj["properties"]?.objectValue?["shared"]?.objectValue?["$ref"]?.stringValue == nodeSharedRef)

            // Named `$ref` wrappers (`allOf` and single-branch nullable `anyOf`) around a
            // multi-type `["object", "string", "null"]` schema whose property references the inner
            // pointer must not let the synthesized single-type `object` branch claim or poison
            // `namedReferences` for the inner multi-type canonical pointer, while still retaining
            // `.descendantsOnly` reuse so inline descendant properties (`nested`) deduplicate via
            // `namedReferences` rather than downgrading to `.disallowed`.
            for (wrapKey, wrapDef, innerRef): (String, Value, String) in [
                (
                    "WrapAllOf",
                    [
                        "allOf": [
                            [
                                "type": ["object", "string", "null"],
                                "required": ["self"],
                                "properties": [
                                    "self": ["$ref": "#/$defs/WrapAllOf/allOf/0"],
                                    "nested": ["type": "object", "properties": ["k": ["type": "string"]]],
                                ],
                            ]
                        ]
                    ],
                    "#/$defs/WrapAllOf/allOf/0"
                ),
                (
                    "WrapAnyOf",
                    [
                        "anyOf": [
                            [
                                "type": ["object", "string", "null"],
                                "required": ["self"],
                                "properties": [
                                    "self": ["$ref": "#/$defs/WrapAnyOf/anyOf/0"],
                                    "nested": ["type": "object", "properties": ["k": ["type": "string"]]],
                                ],
                            ],
                            ["type": "null"],
                        ]
                    ],
                    "#/$defs/WrapAnyOf/anyOf/0"
                ),
            ] {
                let multiWrapSchema = try converted([
                    "type": "object",
                    "required": ["a_wrapped", "z_direct"],
                    "properties": [
                        "a_nested": ["$ref": .string("\(innerRef)/properties/nested")],
                        "a_wrapped": ["$ref": .string("#/$defs/\(wrapKey)")],
                        "z_direct": ["$ref": .string(innerRef)],
                    ],
                    "$defs": [wrapKey: wrapDef],
                ])
                let rootReq = multiWrapSchema.objectValue?["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
                #expect(!rootReq.contains("a_wrapped"))
                #expect(!rootReq.contains("z_direct"))
                let nestedRef = try #require(
                    property("a_nested", of: multiWrapSchema)?.objectValue?["$ref"]?.stringValue)
                let directRef = try #require(
                    property("z_direct", of: multiWrapSchema)?.objectValue?["$ref"]?.stringValue)
                let directDefName = String(directRef.dropFirst("#/$defs/".count))
                let directDef = try #require(multiWrapSchema.objectValue?["$defs"]?.objectValue?[directDefName])
                let directChoices = try #require(directDef.objectValue?["anyOf"]?.arrayValue)
                #expect(directChoices.count == 2)
                #expect(directChoices.contains(["type": "string"]))
                let selfObj = try #require(objectDeclaring("self", in: multiWrapSchema))
                let selfReq = selfObj["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
                #expect(!selfReq.contains("self"))
                #expect(selfObj["properties"]?.objectValue?["self"]?.objectValue?["$ref"]?.stringValue == directRef)
                #expect(selfObj["properties"]?.objectValue?["nested"]?.objectValue?["$ref"]?.stringValue == nestedRef)
            }

            // Inline multi-branch `items` choice with empty base containing a nested sibling-property
            // single-branch choice (direct or wrapped in single-element `allOf`) forwards
            // `hasInlineNamedAnchor` so guarded `$ref` leaves release the enclosing array wrapper.
            for (arrName, branch0): (String, Value) in [
                (
                    "EmptyBaseArr",
                    [
                        "properties": ["kind": ["type": "string"]],
                        "anyOf": [["$ref": "#/$defs/SB0"], ["type": "null"]],
                    ]
                ),
                (
                    "AllOfBranchArr",
                    [
                        "allOf": [
                            [
                                "properties": ["kind": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/SB0"], ["type": "null"]],
                            ]
                        ]
                    ]
                ),
            ] {
                let emptyBaseSchema = try converted([
                    "type": "object",
                    "properties": ["items": ["$ref": .string("#/$defs/\(arrName)")]],
                    "$defs": [
                        arrName: [
                            "type": "array",
                            "items": ["anyOf": [branch0, ["type": "string"]]],
                        ],
                        "SB0": [
                            "type": "object",
                            "properties": ["children": ["$ref": .string("#/$defs/\(arrName)")]],
                        ],
                    ],
                ])
                let rootItemsRef = try #require(
                    property("items", of: emptyBaseSchema)?.objectValue?["items"]?.objectValue?["$ref"]?.stringValue)
                let mergedObj = try #require(objectDeclaring("children", in: emptyBaseSchema))
                let childrenItemsRef = try #require(
                    mergedObj["properties"]?.objectValue?["children"]?.objectValue?["items"]?.objectValue?["$ref"]?
                        .stringValue)
                #expect(childrenItemsRef == rootItemsRef)
            }

            // `.notObject` fallback in `convertChoiceBranch()` (e.g. a branch carrying a shadowed
            // non-object `type` alongside `anyOf`) also forwards `hasInlineNamedAnchor`.
            let shadowedNotObjectSchema = try converted([
                "type": "object",
                "properties": ["items": ["$ref": "#/$defs/ShadowedBranchArr"]],
                "$defs": [
                    "ShadowedBranchArr": [
                        "type": "array",
                        "items": [
                            "properties": ["outer": ["type": "string"]],
                            "anyOf": [
                                [
                                    "type": "string",
                                    "properties": ["kind": ["type": "string"]],
                                    "anyOf": [["$ref": "#/$defs/SB0"], ["type": "null"]],
                                ],
                                ["type": "object", "properties": ["leaf": ["type": "string"]]],
                            ],
                        ],
                    ],
                    "SB0": [
                        "type": "object",
                        "properties": ["children": ["$ref": "#/$defs/ShadowedBranchArr"]],
                    ],
                ],
            ])
            let shadowedRootItemsRef = try #require(
                property("items", of: shadowedNotObjectSchema)?.objectValue?["items"]?.objectValue?["$ref"]?
                    .stringValue)
            let shadowedMergedObj = try #require(objectDeclaring("children", in: shadowedNotObjectSchema))
            let shadowedChildrenRef = try #require(
                shadowedMergedObj["properties"]?.objectValue?["children"]?.objectValue?["items"]?.objectValue?["$ref"]?
                    .stringValue)
            #expect(shadowedChildrenRef == shadowedRootItemsRef)

            // (7) Entry-order budget parity: re-entering an in-progress unnamed wrapper does not
            // double-charge null-choice or keyword-list budgets across `classifyNamedTarget`/`convert`.
            let sixHundredNulls = Array(repeating: Value.object(["type": "null"]), count: 600)
            var nullBudgetConverter = JSONSchemaConverter(
                document: [
                    "type": "object",
                    "properties": ["root": ["$ref": "#/$defs/NullableTree"]],
                    "$defs": [
                        "NullableTree": ["anyOf": .array(sixHundredNulls + [["$ref": "#/$defs/Tree"]])],
                        "Tree": [
                            "type": "object",
                            "properties": ["child": ["$ref": "#/$defs/NullableTree"]],
                        ],
                    ],
                ], rootName: "t")
            _ = try nullBudgetConverter.convertRoot()
            #expect(nullBudgetConverter.isNamedNullChoices == 600)

            let tenThousandArrayTypes = Array(repeating: Value.string("array"), count: 10_000)
            var typeListBudgetConverter = JSONSchemaConverter(
                document: [
                    "type": "object",
                    "properties": ["nodes": ["$ref": "#/$defs/NodeList"]],
                    "$defs": [
                        "NodeList": [
                            "type": .array(tenThousandArrayTypes),
                            "items": ["$ref": "#/$defs/Node"],
                        ],
                        "Node": [
                            "type": "object",
                            "properties": ["children": ["$ref": "#/$defs/NodeList"]],
                        ],
                    ],
                ], rootName: "t")
            _ = try typeListBudgetConverter.convertRoot()
            #expect(typeListBudgetConverter.isNamedKeywordListEntries == 10_000)

            // (8) Sibling-branch `defer` restoration positive controls:
            // - `object()` and `array()` restore `namedGuardedReferences` after branch 0 so branch 1
            //   can still release the enclosing wrapper;
            // - `reference()` restores `guardedActiveReferences` after a non-recursive named sibling
            //   (`Leaf`) so a subsequent named recursive choice (`Expr`) still releases `Arr`.
            let siblingObjChoiceSchema = try converted([
                "type": "object",
                "properties": ["p": ["$ref": "#/$defs/NullableExpr"]],
                "$defs": [
                    "NullableExpr": ["anyOf": [["$ref": "#/$defs/Expr"], ["type": "null"]]],
                    "Expr": [
                        "anyOf": [
                            ["type": "object", "properties": ["v": ["type": "string"]]],
                            ["type": "object", "properties": ["child": ["$ref": "#/$defs/NullableExpr"]]],
                        ]
                    ],
                ],
            ])
            let siblingObjDecl = try #require(objectDeclaring("child", in: siblingObjChoiceSchema))
            #expect(siblingObjDecl["properties"]?.objectValue?["child"] == ["$ref": "#/$defs/Expr"])

            let siblingArrChoiceSchema = try converted([
                "type": "object",
                "properties": ["p": ["$ref": "#/$defs/NullableExpr"]],
                "$defs": [
                    "NullableExpr": ["anyOf": [["$ref": "#/$defs/Expr"], ["type": "null"]]],
                    "Expr": [
                        "anyOf": [
                            ["type": "array", "items": ["type": "string"]],
                            ["type": "array", "items": ["$ref": "#/$defs/NullableExpr"]],
                        ]
                    ],
                ],
            ])
            expectWire(
                try #require(siblingArrChoiceSchema.objectValue?["$defs"]?.objectValue?["Expr"]),
                matches: [
                    "anyOf": [
                        ["type": "array", "items": ["type": "string"]],
                        ["type": "array", "items": ["$ref": "#/$defs/Expr"]],
                    ]
                ])

            let siblingNamedRestoreSchema = try converted([
                "type": "object",
                "properties": ["x": ["$ref": "#/$defs/Arr"]],
                "$defs": [
                    "Arr": [
                        "type": "array",
                        "items": ["anyOf": [["$ref": "#/$defs/Leaf"], ["$ref": "#/$defs/Expr"]]],
                    ],
                    "Leaf": ["type": "object", "properties": ["v": ["type": "string"]]],
                    "Expr": [
                        "anyOf": [
                            ["$ref": "#/$defs/Arr"],
                            ["type": "string"],
                        ]
                    ],
                ],
            ])
            let siblingArrExpr = try #require(
                siblingNamedRestoreSchema.objectValue?["$defs"]?.objectValue?["Expr"]?.objectValue?["anyOf"]?
                    .arrayValue)
            #expect(siblingArrExpr.count == 2)
            #expect(siblingArrExpr[0].objectValue?["type"] == "array")
            #expect(siblingArrExpr[1] == ["type": "string"])

            // (8e) Single-branch choice with sibling properties as inline `items` of a shared
            // recursive array wrapper must register and promote an inline anchor under the outer
            // canonical pointer so 6+ named recursive siblings stay O(1) deep without duplicates,
            // nested multi-branch choices and single `$ref` leaves convert regardless of property
            // order, multi-level / inner `["object", "null"]` nullability propagates, and
            // non-named leaves (`anyJSON` map, `.notObject` primitive, bare `$ref`) are not
            // spuriously promoted.
            var singleBranchDefs: [String: Value] = [:]
            var singleBranchLeafProps: [String: Value] = [:]
            for idx in 0..<6 {
                singleBranchDefs["N\(idx)"] = [
                    "type": "object",
                    "properties": ["w": ["$ref": "#/$defs/W"]],
                ]
                singleBranchLeafProps["n\(idx)"] = ["$ref": "#/$defs/N\(idx)"]
            }
            singleBranchDefs["W"] = [
                "type": "array",
                "items": [
                    "properties": ["kind": ["type": "string"]],
                    "anyOf": [
                        ["type": "object", "properties": .object(singleBranchLeafProps)],
                        ["type": "null"],
                    ],
                ],
            ]
            for (props, required, expectedRequired) in [
                (
                    ["x": ["$ref": "#/$defs/W"]] as [String: Value],
                    ["x"],
                    ["x"],
                ),
                (
                    ["a_n0": ["$ref": "#/$defs/N0"], "z_x": ["$ref": "#/$defs/W"]],
                    ["a_n0", "z_x"],
                    ["a_n0", "z_x"],
                ),
                (
                    ["a_items": ["$ref": "#/$defs/W/items"], "z_x": ["$ref": "#/$defs/W"]],
                    ["a_items", "z_x"],
                    ["z_x"],
                ),
                (
                    ["a_x": ["$ref": "#/$defs/W"], "z_items": ["$ref": "#/$defs/W/items"]],
                    ["a_x", "z_items"],
                    ["a_x"],
                ),
            ] {
                let singleBranchSchema = try converted([
                    "type": "object",
                    "properties": .object(props),
                    "required": .array(required.map { .string($0) }),
                    "$defs": .object(singleBranchDefs),
                ])
                let defs = try #require(singleBranchSchema.objectValue?["$defs"]?.objectValue)
                #expect(defs.count == 7)
                #expect(singleBranchSchema.objectValue?["required"] == .array(expectedRequired.map { .string($0) }))
            }

            // Nested multi-branch `anyOf` of `$ref`s (inline and via `$ref`) under a single-branch
            // nullable `anyOf` with sibling `properties`.
            for nestedBranch: Value in [
                ["anyOf": [["$ref": "#/$defs/B0"], ["$ref": "#/$defs/B1"]]],
                ["$ref": "#/$defs/InnerChoice"],
            ] {
                let nestedDefs: [String: Value] = [
                    "W": [
                        "type": "array",
                        "items": [
                            "properties": ["kind": ["type": "string"]],
                            "anyOf": [nestedBranch, ["type": "null"]],
                        ],
                    ],
                    "InnerChoice": ["anyOf": [["$ref": "#/$defs/B0"], ["$ref": "#/$defs/B1"]]],
                    "B0": ["type": "object", "properties": ["w": ["$ref": "#/$defs/W"]]],
                    "B1": ["type": "object", "properties": ["w": ["$ref": "#/$defs/W"]]],
                ]
                for (props, expectedRequired) in [
                    (["x": ["$ref": "#/$defs/W"]] as [String: Value], ["x"]),
                    (["a_items": ["$ref": "#/$defs/W/items"], "z_x": ["$ref": "#/$defs/W"]], ["z_x"]),
                    (["a_x": ["$ref": "#/$defs/W"], "z_items": ["$ref": "#/$defs/W/items"]], ["a_x"]),
                ] {
                    let (nestedSchema, dependencyCount) = try convertedWithDependencies([
                        "type": "object",
                        "properties": .object(props),
                        "required": .array(props.keys.sorted().map { .string($0) }),
                        "$defs": .object(nestedDefs),
                    ])
                    #expect(dependencyCount == 1)
                    #expect(nestedSchema.objectValue?["required"] == .array(expectedRequired.map { .string($0) }))
                    #expect(objectDeclaring("w", in: nestedSchema) != nil)
                }
            }

            // Single `$ref` leaf merged with sibling `properties` under a single-branch nullable `anyOf`.
            let singleRefLeafDefs: [String: Value] = [
                "SingleBranchArr": [
                    "type": "array",
                    "items": [
                        "properties": ["kind": ["type": "string"]],
                        "anyOf": [["$ref": "#/$defs/SB0"], ["type": "null"]],
                    ],
                ],
                "SB0": [
                    "type": "object",
                    "properties": ["children": ["$ref": "#/$defs/SingleBranchArr"]],
                ],
            ]
            for (props, expectedRequired) in [
                (["x": ["$ref": "#/$defs/SingleBranchArr"]] as [String: Value], ["x"]),
                (
                    ["a_items": ["$ref": "#/$defs/SingleBranchArr/items"], "z_x": ["$ref": "#/$defs/SingleBranchArr"]],
                    ["z_x"],
                ),
                (
                    ["a_x": ["$ref": "#/$defs/SingleBranchArr"], "z_items": ["$ref": "#/$defs/SingleBranchArr/items"]],
                    ["a_x"],
                ),
            ] {
                let singleRefSchema = try converted([
                    "type": "object",
                    "properties": .object(props),
                    "required": .array(props.keys.sorted().map { .string($0) }),
                    "$defs": .object(singleRefLeafDefs),
                ])
                let defs = try #require(singleRefSchema.objectValue?["$defs"]?.objectValue)
                #expect(defs.count == 1)
                #expect(singleRefSchema.objectValue?["required"] == .array(expectedRequired.map { .string($0) }))
            }

            // Multi-level nested single-branch choices and inner `type: ["object", "null"]` nullability
            // both propagate `nullable: true` to the outer promoted anchor.
            var multiLevelDefs = singleBranchDefs
            multiLevelDefs["W"] = [
                "type": "array",
                "items": [
                    "properties": ["outer": ["type": "string"]],
                    "anyOf": [
                        [
                            "properties": ["inner": ["type": "string"]],
                            "anyOf": [
                                ["type": "object", "properties": .object(singleBranchLeafProps)],
                            ],
                        ],
                        ["type": "null"],
                    ],
                ],
            ]
            let multiLevelSchema = try converted([
                "type": "object",
                "properties": ["a_x": ["$ref": "#/$defs/W"], "z_items": ["$ref": "#/$defs/W/items"]],
                "required": ["a_x", "z_items"],
                "$defs": .object(multiLevelDefs),
            ])
            #expect(multiLevelSchema.objectValue?["$defs"]?.objectValue?.count == 7)
            #expect(multiLevelSchema.objectValue?["required"] == ["a_x"])

            var innerNullableDefs = singleBranchDefs
            innerNullableDefs["W"] = [
                "type": "array",
                "items": [
                    "properties": ["kind": ["type": "string"]],
                    "anyOf": [
                        ["type": ["object", "null"], "properties": .object(singleBranchLeafProps)],
                    ],
                ],
            ]
            let innerNullableSchema = try converted([
                "type": "object",
                "properties": ["a_x": ["$ref": "#/$defs/W"], "z_items": ["$ref": "#/$defs/W/items"]],
                "required": ["a_x", "z_items"],
                "$defs": .object(innerNullableDefs),
            ])
            #expect(innerNullableSchema.objectValue?["$defs"]?.objectValue?.count == 7)
            #expect(innerNullableSchema.objectValue?["required"] == ["a_x"])

            // `.notObject` multi-type leaf under a single-branch nullable `anyOf` with sibling
            // `properties` also promotes under the outer anchor and preserves outer nullability.
            var multiTypeLeafDefs = singleBranchDefs
            multiTypeLeafDefs["W"] = [
                "type": "array",
                "items": [
                    "properties": ["ignored": ["type": "string"]],
                    "anyOf": [
                        [
                            "type": ["object", "string"],
                            "properties": .object(singleBranchLeafProps),
                        ],
                        ["type": "null"],
                    ],
                ],
            ]
            for (props, expectedRequired) in [
                (["a_x": ["$ref": "#/$defs/W"], "z_items": ["$ref": "#/$defs/W/items"]] as [String: Value], ["a_x"]),
                (["a_items": ["$ref": "#/$defs/W/items"], "z_x": ["$ref": "#/$defs/W"]], ["z_x"]),
            ] {
                let (multiTypeLeafSchema, dependencyCount) = try convertedWithDependencies([
                    "type": "object",
                    "properties": .object(props),
                    "required": .array(props.keys.sorted().map { .string($0) }),
                    "$defs": .object(multiTypeLeafDefs),
                ])
                // N0..N5 + promoted multi-type choice = 7 dependencies (its inline synthesized
                // object branch is hoisted to `$defs` on macOS 27 and inlined on macOS 26 / iOS 26).
                #expect(dependencyCount == 7)
                #expect(multiTypeLeafSchema.objectValue?["required"] == .array(expectedRequired.map { .string($0) }))
            }

            // Single-branch nullable choice WITHOUT sibling properties (`base.isEmpty`) and
            // single-element `allOf` wrapping a single-branch choice both anchor at the outer
            // `items` pointer so neither property order emits duplicate `$defs`.
            for wrappedItems: Value in [
                [
                    "anyOf": [
                        ["type": "object", "properties": ["n0": ["$ref": "#/$defs/N0"]]],
                        ["type": "null"],
                    ],
                ],
                [
                    "allOf": [
                        [
                            "properties": ["kind": ["type": "string"]],
                            "anyOf": [
                                ["type": "object", "properties": ["n0": ["$ref": "#/$defs/N0"]]],
                                ["type": "null"],
                            ],
                        ],
                    ],
                ],
            ] {
                let wrappedDefs: [String: Value] = [
                    "W": ["type": "array", "items": wrappedItems],
                    "N0": ["type": "object", "properties": ["w": ["$ref": "#/$defs/W"]]],
                ]
                for (props, expectedRequired) in [
                    (["a_x": ["$ref": "#/$defs/W"], "z_items": ["$ref": "#/$defs/W/items"]] as [String: Value], ["a_x"]),
                    (["a_items": ["$ref": "#/$defs/W/items"], "z_x": ["$ref": "#/$defs/W"]], ["z_x"]),
                ] {
                    let wrappedSchema = try converted([
                        "type": "object",
                        "properties": .object(props),
                        "required": .array(props.keys.sorted().map { .string($0) }),
                        "$defs": .object(wrappedDefs),
                    ])
                    #expect(wrappedSchema.objectValue?["$defs"]?.objectValue?.count == 2)
                    #expect(wrappedSchema.objectValue?["required"] == .array(expectedRequired.map { .string($0) }))
                }
            }

            // Non-named leaves (`anyJSON` map, `.notObject` primitive, array, bare `$ref`) under
            // single-branch nullable choices must not produce spurious promoted `$defs`.
            let nonNamedLeavesSchema = try converted([
                "type": "object",
                "properties": [
                    "mapLeaf": [
                        "required": ["k"],
                        "anyOf": [["type": "object"], ["type": "null"]],
                    ],
                    "primLeaf": [
                        "properties": ["ignored": ["type": "string"]],
                        "anyOf": [["type": "string"], ["type": "null"]],
                    ],
                    "arrLeaf": [
                        "properties": ["ignored": ["type": "string"]],
                        "anyOf": [["type": "array", "items": ["type": "string"]], ["type": "null"]],
                    ],
                    "bareRef": [
                        "anyOf": [["$ref": "#/$defs/Node"], ["type": "null"]],
                    ],
                ],
                "required": ["mapLeaf", "primLeaf", "arrLeaf", "bareRef"],
                "$defs": [
                    "Node": [
                        "type": "object",
                        "properties": ["v": ["type": "string"]],
                    ],
                ],
            ])
            #expect(nonNamedLeavesSchema.objectValue?["$defs"]?.objectValue?.keys.sorted() == ["GeneratedContent", "Node"])
            #expect(nonNamedLeavesSchema.objectValue?["required"] == [])

            // (8f) Wrapped inline named schemas (`object`, multi-branch `choice`, multi-type, and
            // `allOf` + single-branch `anyOf` chains) must register both outer anchor pointer(s)
            // and their own `effectiveCanonical` (with exact per-pointer nullability) so `$ref`s
            // targeting inner `/anyOf/0` or `/allOf/0` pointers deduplicate across property orders.
            for (props, required, expectedRequired) in [
                (
                    [
                        "a_node": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": [
                                        "next": ["$ref": "#/properties/a_node/anyOf/0"],
                                        "v": ["type": "string"],
                                    ],
                                    "required": ["next", "v"],
                                ],
                                ["type": "null"],
                            ],
                        ],
                        "z_outer": ["$ref": "#/properties/a_node"],
                        "zz_inner": ["$ref": "#/properties/a_node/anyOf/0"],
                    ] as [String: Value],
                    ["a_node", "z_outer", "zz_inner"],
                    ["zz_inner"],
                ),
                (
                    [
                        "a_inner": ["$ref": "#/properties/z_node/anyOf/0"],
                        "z_node": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": [
                                        "next": ["$ref": "#/properties/z_node/anyOf/0"],
                                        "v": ["type": "string"],
                                    ],
                                    "required": ["next", "v"],
                                ],
                                ["type": "null"],
                            ],
                        ],
                    ],
                    ["a_inner", "z_node"],
                    ["a_inner"],
                ),
            ] {
                let innerObjSchema = try converted([
                    "type": "object",
                    "properties": .object(props),
                    "required": .array(required.map { .string($0) }),
                ])
                let defs = try #require(innerObjSchema.objectValue?["$defs"]?.objectValue)
                #expect(defs.count == 1)
                #expect(innerObjSchema.objectValue?["required"] == .array(expectedRequired.map { .string($0) }))
                // Inside the promoted object definition, `next` targets the non-nullable `/anyOf/0`
                // pointer, so `next` must remain required.
                let promotedDef = try #require(defs.values.first?.objectValue)
                #expect(promotedDef["required"] == ["next", "v"])
            }

            // Multi-level `allOf` wrapping a single-branch nullable `anyOf` wrapping a multi-branch
            // choice: referencing outer, intermediate `/allOf/0`, and inner `/allOf/0/anyOf/0`
            // pointers across property orders emits one promoted choice dependency with exact
            // per-pointer nullability.
            for (props, required, expectedRequired) in [
                (
                    [
                        "a_wrapped": [
                            "allOf": [
                                [
                                    "anyOf": [
                                        [
                                            "anyOf": [
                                                [
                                                    "type": "object",
                                                    "properties": [
                                                        "self_inner": ["$ref": "#/properties/a_wrapped/allOf/0/anyOf/0"],
                                                    ],
                                                ],
                                                [
                                                    "type": "object",
                                                    "properties": ["leaf": ["type": "string"]],
                                                ],
                                            ],
                                        ],
                                        ["type": "null"],
                                    ],
                                ],
                            ],
                        ],
                        "b_mid": ["$ref": "#/properties/a_wrapped/allOf/0"],
                        "c_outer": ["$ref": "#/properties/a_wrapped"],
                        "d_inner": ["$ref": "#/properties/a_wrapped/allOf/0/anyOf/0"],
                    ] as [String: Value],
                    ["a_wrapped", "b_mid", "c_outer", "d_inner"],
                    ["d_inner"],
                ),
                (
                    [
                        "a_inner": ["$ref": "#/properties/z_wrapped/allOf/0/anyOf/0"],
                        "z_wrapped": [
                            "allOf": [
                                [
                                    "anyOf": [
                                        [
                                            "anyOf": [
                                                [
                                                    "type": "object",
                                                    "properties": [
                                                        "self_inner": ["$ref": "#/properties/z_wrapped/allOf/0/anyOf/0"],
                                                    ],
                                                ],
                                                [
                                                    "type": "object",
                                                    "properties": ["leaf": ["type": "string"]],
                                                ],
                                            ],
                                        ],
                                        ["type": "null"],
                                    ],
                                ],
                            ],
                        ],
                    ],
                    ["a_inner", "z_wrapped"],
                    ["a_inner"],
                ),
            ] {
                let (chainedChoiceSchema, dependencyCount) = try convertedWithDependencies([
                    "type": "object",
                    "properties": .object(props),
                    "required": .array(required.map { .string($0) }),
                ])
                #expect(dependencyCount == 1)
                #expect(chainedChoiceSchema.objectValue?["required"] == .array(expectedRequired.map { .string($0) }))
                #expect(objectDeclaring("self_inner", in: chainedChoiceSchema) != nil)
            }

            // Outer-pointer self-reference triggers promotion and populates both outer (nullable)
            // and inner `/anyOf/0` (non-nullable) pointers in `namedReferences`.
            let outerSelfRefSchema = try converted([
                "type": "object",
                "properties": [
                    "a_node": [
                        "anyOf": [
                            [
                                "type": "object",
                                "properties": [
                                    "next": ["$ref": "#/properties/a_node"],
                                    "v": ["type": "string"],
                                ],
                                "required": ["next", "v"],
                            ],
                            ["type": "null"],
                        ],
                    ],
                    "z_inner": ["$ref": "#/properties/a_node/anyOf/0"],
                ],
                "required": ["a_node", "z_inner"],
            ])
            let outerSelfDefs = try #require(outerSelfRefSchema.objectValue?["$defs"]?.objectValue)
            #expect(outerSelfDefs.count == 1)
            #expect(outerSelfRefSchema.objectValue?["required"] == ["z_inner"])
            #expect(outerSelfDefs.values.first?.objectValue?["required"] == ["v"])

            // Outer nullable single-branch `anyOf` wrapping non-nullable `allOf` keeps intermediate
            // `/anyOf/0` non-nullable, and non-nullable `allOf` wrapping `type: ["object", "null"]`
            // propagates inner nullability to the outer anchor.
            let anyOfAllOfSchema = try converted([
                "type": "object",
                "properties": [
                    "a_wrap": [
                        "anyOf": [
                            [
                                "allOf": [
                                    [
                                        "type": "object",
                                        "properties": [
                                            "next": ["$ref": "#/properties/a_wrap/anyOf/0/allOf/0"],
                                        ],
                                    ],
                                ],
                            ],
                            ["type": "null"],
                        ],
                    ],
                    "b_mid": ["$ref": "#/properties/a_wrap/anyOf/0"],
                    "c_outer": ["$ref": "#/properties/a_wrap"],
                    "d_inner": ["$ref": "#/properties/a_wrap/anyOf/0/allOf/0"],
                ],
                "required": ["a_wrap", "b_mid", "c_outer", "d_inner"],
            ])
            #expect(anyOfAllOfSchema.objectValue?["$defs"]?.objectValue?.count == 1)
            #expect(anyOfAllOfSchema.objectValue?["required"] == ["b_mid", "d_inner"])

            let allOfInnerNullSchema = try converted([
                "type": "object",
                "properties": [
                    "a_wrap": [
                        "allOf": [
                            [
                                "type": ["object", "null"],
                                "properties": [
                                    "next": ["$ref": "#/properties/a_wrap"],
                                ],
                            ],
                        ],
                    ],
                    "b_outer": ["$ref": "#/properties/a_wrap"],
                    "c_inner": ["$ref": "#/properties/a_wrap/allOf/0"],
                ],
                "required": ["a_wrap", "b_outer", "c_inner"],
            ])
            #expect(allOfInnerNullSchema.objectValue?["$defs"]?.objectValue?.count == 1)
            #expect(allOfInnerNullSchema.objectValue?["required"] == [])

            // `.notObject` multi-type leaf under a single-branch nullable `anyOf` referenced via
            // both the outer nullable pointer and the inner non-nullable `/anyOf/0` pointer across
            // property orders.
            for (props, required, expectedRequired) in [
                (
                    [
                        "a_mt": [
                            "properties": ["ignored": ["type": "string"]],
                            "anyOf": [
                                [
                                    "type": ["object", "string"],
                                    "properties": ["self_inner": ["$ref": "#/properties/a_mt/anyOf/0"]],
                                    "required": ["self_inner"],
                                ],
                                ["type": "null"],
                            ],
                        ],
                        "b_outer": ["$ref": "#/properties/a_mt"],
                        "c_inner": ["$ref": "#/properties/a_mt/anyOf/0"],
                    ] as [String: Value],
                    ["a_mt", "b_outer", "c_inner"],
                    ["c_inner"],
                ),
                (
                    [
                        "a_inner": ["$ref": "#/properties/z_mt/anyOf/0"],
                        "z_mt": [
                            "properties": ["ignored": ["type": "string"]],
                            "anyOf": [
                                [
                                    "type": ["object", "string"],
                                    "properties": ["self_inner": ["$ref": "#/properties/z_mt/anyOf/0"]],
                                    "required": ["self_inner"],
                                ],
                                ["type": "null"],
                            ],
                        ],
                    ],
                    ["a_inner", "z_mt"],
                    ["a_inner"],
                ),
            ] {
                let (innerMultiTypeSchema, dependencyCount) = try convertedWithDependencies([
                    "type": "object",
                    "properties": .object(props),
                    "required": .array(required.map { .string($0) }),
                ])
                // Promoted multi-type choice = 1 dependency (its inline synthesized object branch
                // is hoisted to `$defs` on macOS 27 and inlined on macOS 26 / iOS 26).
                #expect(dependencyCount == 1)
                #expect(innerMultiTypeSchema.objectValue?["required"] == .array(expectedRequired.map { .string($0) }))
                let mtObj = try #require(objectDeclaring("self_inner", in: innerMultiTypeSchema))
                #expect(mtObj["required"] == ["self_inner"])
            }

            // (8g) Nested `$defs` choice targets resolved via `$ref` from a sibling-property choice
            // (`stepMergedChoiceBranch` `.nestedChoice`) must carry `followedRef` so inline object
            // branches, direct `#/$defs/W` branches, single-branch nullable object choices (including
            // `x-order: []` empty-base resets), and `.notObject` multi-type leaves convert cleanly
            // across property orders.
            for innerChoiceDef: Value in [
                // Multi-branch `$defs/InnerChoice` with inline object branches referencing `#/$defs/W`.
                [
                    "anyOf": [
                        ["type": "object", "properties": ["w": ["$ref": "#/$defs/W"]]],
                        ["type": "object", "properties": ["leaf": ["type": "string"]]],
                    ],
                ],
                // Multi-branch `$defs/InnerChoice` with a direct `#/$defs/W` branch.
                [
                    "anyOf": [
                        ["$ref": "#/$defs/W"],
                        ["type": "string"],
                    ],
                ],
                // Single-branch nullable `$defs/InnerChoice` with an inline object branch.
                [
                    "anyOf": [
                        ["type": "object", "properties": ["w": ["$ref": "#/$defs/W"]]],
                        ["type": "null"],
                    ],
                ],
                // Single-branch nullable `$defs/InnerChoice` with `.notObject` multi-type leaf.
                [
                    "anyOf": [
                        [
                            "type": ["object", "string"],
                            "properties": ["w": ["$ref": "#/$defs/W"]],
                        ],
                        ["type": "null"],
                    ],
                ],
            ] {
                let nestedRefChoiceDefs: [String: Value] = [
                    "W": [
                        "type": "array",
                        "items": [
                            "properties": ["kind": ["type": "string"]],
                            "anyOf": [["$ref": "#/$defs/InnerChoice"], ["type": "null"]],
                        ],
                    ],
                    "InnerChoice": innerChoiceDef,
                ]
                for (props, expectedRequired) in [
                    (["x": ["$ref": "#/$defs/W"]] as [String: Value], ["x"]),
                    (["a_items": ["$ref": "#/$defs/W/items"], "z_x": ["$ref": "#/$defs/W"]], ["z_x"]),
                    (["a_x": ["$ref": "#/$defs/W"], "z_items": ["$ref": "#/$defs/W/items"]], ["a_x"]),
                ] {
                    let (schema, dependencyCount) = try convertedWithDependencies([
                        "type": "object",
                        "properties": .object(props),
                        "required": .array(props.keys.sorted().map { .string($0) }),
                        "$defs": .object(nestedRefChoiceDefs),
                    ])
                    #expect(dependencyCount == 1)
                    #expect(schema.objectValue?["required"] == .array(expectedRequired.map { .string($0) }))
                }
            }

            // `x-order: []` emptying `nextBase` on a `$ref`-resolved single-branch `$defs` choice
            // still releases `guardedActiveReferences` at the anchored inline `object()` leaf.
            let xOrderResetSchema = try converted([
                "type": "object",
                "properties": ["x": ["$ref": "#/$defs/W"]],
                "required": ["x"],
                "$defs": [
                    "W": [
                        "type": "array",
                        "items": [
                            "x-order": ["w"],
                            "anyOf": [["$ref": "#/$defs/ResetChoice"], ["type": "null"]],
                        ],
                    ],
                    "ResetChoice": [
                        "x-order": [],
                        "anyOf": [
                            ["type": "object", "properties": ["w": ["$ref": "#/$defs/W"]]],
                            ["type": "null"],
                        ],
                    ],
                ],
            ])
            #expect(xOrderResetSchema.objectValue?["$defs"]?.objectValue?.count == 1)

            // `allOf`-redirected object leaf inside a sibling-property choice still grants
            // `.allowed` reuse to properties with an exact `propCanonical`, so a nested
            // sibling-property choice referencing `$defs/InnerChoice` anchors and converts
            // across property orders.
            let allOfRedirectedDefs: [String: Value] = [
                "W": [
                    "type": "array",
                    "items": [
                        "properties": ["outer": ["type": "string"]],
                        "anyOf": [
                            [
                                "allOf": [
                                    [
                                        "type": "object",
                                        "properties": [
                                            "inner": [
                                                "properties": ["kind": ["type": "string"]],
                                                "anyOf": [["$ref": "#/$defs/InnerChoice"], ["type": "null"]],
                                            ],
                                        ],
                                    ],
                                ],
                            ],
                            ["type": "null"],
                        ],
                    ],
                ],
                "InnerChoice": [
                    "anyOf": [
                        ["type": "object", "properties": ["w": ["$ref": "#/$defs/W"]]],
                        ["type": "object", "properties": ["leaf": ["type": "string"]]],
                    ],
                ],
            ]
            for (props, expectedRequired) in [
                (["x": ["$ref": "#/$defs/W"]] as [String: Value], ["x"]),
                (["a_items": ["$ref": "#/$defs/W/items"], "z_x": ["$ref": "#/$defs/W"]], ["z_x"]),
                (["a_x": ["$ref": "#/$defs/W"], "z_items": ["$ref": "#/$defs/W/items"]], ["a_x"]),
            ] {
                let (redirectedSchema, dependencyCount) = try convertedWithDependencies([
                    "type": "object",
                    "properties": .object(props),
                    "required": .array(props.keys.sorted().map { .string($0) }),
                    "$defs": .object(allOfRedirectedDefs),
                ])
                #expect(dependencyCount == 1)
                #expect(redirectedSchema.objectValue?["required"] == .array(expectedRequired.map { .string($0) }))
                #expect(objectDeclaring("w", in: redirectedSchema) != nil)
            }

            // `array()` twin of `allOfRedirectedDefs`: an `allOf`-redirected `.nestedChoice` whose
            // `.notObject` branch is a `type: "array"` grants `.allowed` reuse when `itemsCanonical`
            // is exact, allowing a nested sibling-property choice in `items` referencing
            // `$defs/InnerChoice` to anchor and convert across property orders.
            let allOfRedirectedArrayDefs: [String: Value] = [
                "W": [
                    "type": "array",
                    "items": [
                        "properties": ["outer": ["type": "string"]],
                        "anyOf": [
                            [
                                "allOf": [
                                    [
                                        "anyOf": [
                                            [
                                                "type": "array",
                                                "items": [
                                                    "properties": ["kind": ["type": "string"]],
                                                    "anyOf": [["$ref": "#/$defs/InnerChoice"], ["type": "null"]],
                                                ],
                                            ],
                                            ["type": "null"],
                                        ],
                                    ],
                                ],
                            ],
                            ["type": "null"],
                        ],
                    ],
                ],
                "InnerChoice": [
                    "anyOf": [
                        ["type": "object", "properties": ["w": ["$ref": "#/$defs/W"]]],
                        ["type": "object", "properties": ["leaf": ["type": "string"]]],
                    ],
                ],
            ]
            for (props, expectedRequired) in [
                (["x": ["$ref": "#/$defs/W"]] as [String: Value], ["x"]),
                (["a_items": ["$ref": "#/$defs/W/items"], "z_x": ["$ref": "#/$defs/W"]], ["z_x"]),
                (["a_x": ["$ref": "#/$defs/W"], "z_items": ["$ref": "#/$defs/W/items"]], ["a_x"]),
            ] {
                let (redirectedArraySchema, dependencyCount) = try convertedWithDependencies([
                    "type": "object",
                    "properties": .object(props),
                    "required": .array(props.keys.sorted().map { .string($0) }),
                    "$defs": .object(allOfRedirectedArrayDefs),
                ])
                #expect(dependencyCount == 1)
                #expect(redirectedArraySchema.objectValue?["required"] == .array(expectedRequired.map { .string($0) }))
                #expect(objectDeclaring("w", in: redirectedArraySchema) != nil)
            }

            // `inheritedFollowedRef` flowing through `convertAllOf` (via `x-order: []` empty-base
            // reset) and through a 2-hop `.nestedChoice` (`$ref` hop 1 -> inline nested choice
            // hop 2, exercising `inheritedFollowedRef || followedRef`).
            let allOfInheritedRefSchema = try converted([
                "type": "object",
                "properties": ["x": ["$ref": "#/$defs/W"]],
                "required": ["x"],
                "$defs": [
                    "W": [
                        "type": "array",
                        "items": [
                            "x-order": ["w"],
                            "anyOf": [["$ref": "#/$defs/ResetAllOf"], ["type": "null"]],
                        ],
                    ],
                    "ResetAllOf": [
                        "x-order": [],
                        "anyOf": [
                            [
                                "allOf": [
                                    ["type": "object", "properties": ["w": ["$ref": "#/$defs/W"]]],
                                ],
                            ],
                            ["type": "null"],
                        ],
                    ],
                ],
            ])
            #expect(allOfInheritedRefSchema.objectValue?["$defs"]?.objectValue?.count == 1)

            let (twoHopNestedSchema, twoHopDependencyCount) = try convertedWithDependencies([
                "type": "object",
                "properties": ["x": ["$ref": "#/$defs/W"]],
                "required": ["x"],
                "$defs": [
                    "W": [
                        "type": "array",
                        "items": [
                            "properties": ["outer": ["type": "string"]],
                            "anyOf": [["$ref": "#/$defs/OuterNested"], ["type": "null"]],
                        ],
                    ],
                    "OuterNested": [
                        "anyOf": [
                            [
                                "anyOf": [
                                    ["type": "object", "properties": ["w": ["$ref": "#/$defs/W"]]],
                                    ["type": "object", "properties": ["leaf": ["type": "string"]]],
                                ],
                            ],
                            ["type": "null"],
                        ],
                    ],
                ],
            ])
            #expect(twoHopDependencyCount == 1)
            #expect(objectDeclaring("w", in: twoHopNestedSchema) != nil)

            // (8h) Branch-transitive nullability in multi-branch `choice()` composes with
            // `inProgressInlineNamed` promotion across property orders: when branch 0 self-references
            // the enclosing inline multi-branch choice (or recurses via an unnamed array wrapper
            // crossing a named `$defs` target) before nullable branch 1 (`type: ["string", "null"]`)
            // converts, both the recursive property and any sibling `$ref` observe `nullable: true`
            // regardless of property order.
            for (props, required, expectedRequired) in [
                (
                    [
                        "a_node": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": [
                                        "self_ref": ["$ref": "#/properties/a_node"],
                                        "tag": ["type": "string"],
                                    ],
                                    "required": ["self_ref", "tag"],
                                ],
                                ["type": ["string", "null"]],
                            ],
                        ],
                        "z_ref": ["$ref": "#/properties/a_node"],
                    ] as [String: Value],
                    ["a_node", "z_ref"],
                    [] as [String],
                ),
                (
                    [
                        "a_ref": ["$ref": "#/properties/z_node"],
                        "z_node": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": [
                                        "self_ref": ["$ref": "#/properties/z_node"],
                                        "tag": ["type": "string"],
                                    ],
                                    "required": ["self_ref", "tag"],
                                ],
                                ["type": ["string", "null"]],
                            ],
                        ],
                    ],
                    ["a_ref", "z_node"],
                    [] as [String],
                ),
            ] {
                let branchNullableInline = try converted([
                    "type": "object",
                    "properties": .object(props),
                    "required": .array(required.map { .string($0) }),
                ])
                #expect(branchNullableInline.objectValue?["required"] == .array(expectedRequired.map { .string($0) }))
                let selfObj = try #require(objectDeclaring("self_ref", in: branchNullableInline))
                #expect(selfObj["required"] == ["tag"])
            }

            let arrayBranchNullableDefs: [String: Value] = [
                "W": [
                    "type": "array",
                    "items": [
                        "anyOf": [
                            ["$ref": "#/$defs/Node"],
                            ["type": ["string", "null"]],
                        ],
                    ],
                ],
                "Node": [
                    "type": "object",
                    "properties": [
                        "w": ["$ref": "#/$defs/W"],
                        "item": ["$ref": "#/$defs/W/items"],
                        "tag": ["type": "string"],
                    ],
                    "required": ["w", "item", "tag"],
                ],
            ]
            for (props, expectedRequired) in [
                (["a_x": ["$ref": "#/$defs/W"], "z_items": ["$ref": "#/$defs/W/items"]] as [String: Value], ["a_x"]),
                (["a_items": ["$ref": "#/$defs/W/items"], "z_x": ["$ref": "#/$defs/W"]], ["z_x"]),
            ] {
                let arrBranchNullable = try converted([
                    "type": "object",
                    "properties": .object(props),
                    "required": .array(props.keys.sorted().map { .string($0) }),
                    "$defs": .object(arrayBranchNullableDefs),
                ])
                #expect(arrBranchNullable.objectValue?["$defs"]?.objectValue?.count == 2)
                #expect(arrBranchNullable.objectValue?["required"] == .array(expectedRequired.map { .string($0) }))
                let nodeObj = try #require(objectDeclaring("item", in: arrBranchNullable))
                #expect(nodeObj["required"] == ["tag", "w"])
            }

            // `choiceBranchesAcceptNull` must not treat `guardedActiveReferences` as blocked when
            // probing a named `$defs` choice or inline-anchored multi-branch choice reached through
            // a guarded nullable unnamed wrapper (`W`), so recursive `required` optionality stays
            // independent of entry/property order.
            let guardedNullableWrapperDefs: [String: Value] = [
                "W": [
                    "anyOf": [
                        ["type": "array", "items": ["$ref": "#/$defs/InnerChoice"]],
                        ["type": "null"],
                    ],
                ],
                "InnerChoice": [
                    "anyOf": [
                        [
                            "type": "object",
                            "properties": [
                                "next": ["$ref": "#/$defs/InnerChoice"],
                                "tag": ["type": "string"],
                            ],
                            "required": ["next", "tag"],
                        ],
                        ["$ref": "#/$defs/W"],
                    ],
                ],
            ]
            for rootProp: [String: Value] in [
                ["root": ["$ref": "#/$defs/W"]],
                ["root": ["$ref": "#/$defs/InnerChoice"]],
            ] {
                let schema = try converted([
                    "type": "object",
                    "properties": .object(rootProp),
                    "required": ["root"],
                    "$defs": .object(guardedNullableWrapperDefs),
                ])
                #expect(schema.objectValue?["required"] == [])
                let nextObj = try #require(objectDeclaring("next", in: schema))
                #expect(nextObj["required"] == ["tag"])
            }

            let inlineGuardedNullableWrapperDefs: [String: Value] = [
                "W": [
                    "anyOf": [
                        [
                            "type": "array",
                            "items": [
                                "anyOf": [
                                    [
                                        "type": "object",
                                        "properties": [
                                            "selfItem": ["$ref": "#/$defs/W/anyOf/0/items"],
                                            "tag": ["type": "string"],
                                        ],
                                        "required": ["selfItem", "tag"],
                                    ],
                                    ["$ref": "#/$defs/HelperChoice"],
                                ],
                            ],
                        ],
                        ["type": "null"],
                    ],
                ],
                "HelperChoice": [
                    "anyOf": [
                        ["type": "integer"],
                        ["$ref": "#/$defs/W"],
                    ],
                ],
            ]
            for rootProp: [String: Value] in [
                ["root": ["$ref": "#/$defs/W"]],
                ["root": ["$ref": "#/$defs/W/anyOf/0/items"]],
            ] {
                let schema = try converted([
                    "type": "object",
                    "properties": .object(rootProp),
                    "required": ["root"],
                    "$defs": .object(inlineGuardedNullableWrapperDefs),
                ])
                #expect(schema.objectValue?["required"] == [])
                let selfItemObj = try #require(objectDeclaring("selfItem", in: schema))
                #expect(selfItemObj["required"] == ["tag"])
            }

            // (9) Adversarial negative controls: stale-guard non-leakage, unnamed-only cycles,
            // `defer` restoration across named targets, and unguarded choice cycles must all fail
            // closed with `.invalidReference` (never `.tooDeep` or `.tooLarge`).
            for branchOrder: [Value] in [
                [["$ref": "#/$defs/Node"], ["$ref": "#/$defs/BadArr"]],
                [["$ref": "#/$defs/BadArr"], ["$ref": "#/$defs/Node"]],
            ] {
                let staleGuardError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(
                        jsonSchema: [
                            "type": "object",
                            "properties": ["x": ["$ref": "#/$defs/BadArr"]],
                            "$defs": [
                                "BadArr": [
                                    "type": "array",
                                    "items": ["anyOf": .array(branchOrder)],
                                ],
                                "Node": [
                                    "type": "object",
                                    "properties": ["next": ["$ref": "#/$defs/BadArr"]],
                                ],
                            ],
                        ], name: "t")
                }
                #expect(staleGuardError?.reason == .invalidReference)
            }

            let negativeSchemas: [Value] = [
                // Direct unnamed array self-cycle with no named target.
                [
                    "type": "object",
                    "properties": ["a": ["$ref": "#/$defs/Arr"]],
                    "$defs": [
                        "Arr": ["type": "array", "items": ["$ref": "#/$defs/Arr"]]
                    ],
                ],
                // Unnamed array wrapping an inline object (not a named `$ref` target).
                [
                    "type": "object",
                    "properties": ["a": ["$ref": "#/$defs/Arr"]],
                    "$defs": [
                        "Arr": [
                            "type": "array",
                            "items": [
                                "type": "object",
                                "properties": ["self": ["$ref": "#/$defs/Arr"]],
                            ],
                        ]
                    ],
                ],
                // Unnamed array self-cycle nested inside a guarded named object.
                [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/OuterWrapper"]],
                    "$defs": [
                        "OuterWrapper": ["anyOf": [["$ref": "#/$defs/Node"], ["type": "null"]]],
                        "Node": [
                            "type": "object",
                            "properties": ["bad": ["$ref": "#/$defs/BadArr"]],
                        ],
                        "BadArr": ["type": "array", "items": ["$ref": "#/$defs/BadArr"]],
                    ],
                ],
                // `defer` restoration after a named sibling branch (`Leaf`) inside `Arr`'s items
                // must keep `Arr` blocked on branch 1.
                [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/Arr"]],
                    "$defs": [
                        "Arr": [
                            "type": "array",
                            "items": ["anyOf": [["$ref": "#/$defs/Leaf"], ["$ref": "#/$defs/Arr"]]],
                        ],
                        "Leaf": ["type": "object", "properties": ["v": ["type": "string"]]],
                    ],
                ],
                // Unguarded choice cycle reached through a guarded array must still fail closed.
                [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/Arr"]],
                    "$defs": [
                        "Arr": ["type": "array", "items": ["$ref": "#/$defs/A"]],
                        "A": ["anyOf": [["type": "null"], ["$ref": "#/$defs/B"]]],
                        "B": ["anyOf": [["$ref": "#/$defs/A"], ["type": "string"]]],
                    ],
                ],
                // `defer` restoration in `convertLeafChoiceBranch` after a merged `$ref` sibling
                // branch (`SB0`) must keep `BadSiblingArr` blocked on branch 1.
                [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/BadSiblingArr"]],
                    "$defs": [
                        "BadSiblingArr": [
                            "type": "array",
                            "items": [
                                "properties": ["kind": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/SB0"], ["$ref": "#/$defs/BadSiblingArr"]],
                            ],
                        ],
                        "SB0": [
                            "type": "object",
                            "properties": ["children": ["$ref": "#/$defs/BadSiblingArr"]],
                        ],
                    ],
                ],
                // Inline-only single-branch nullable sibling-property self-cycle (no named `$defs`
                // target crossed, `resolved.followedRef == false`) must still fail closed with
                // `.invalidReference`.
                [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/InlineSingleBranchArr"]],
                    "$defs": [
                        "InlineSingleBranchArr": [
                            "type": "array",
                            "items": [
                                "properties": ["self": ["$ref": "#/$defs/InlineSingleBranchArr"]],
                                "anyOf": [
                                    ["type": "object", "properties": ["a": ["type": "string"]]],
                                    ["type": "null"],
                                ],
                            ],
                        ],
                    ],
                ],
                // Inline array leaf under a single-branch nullable choice with sibling properties
                // must neither promote nor release `activeReferences` on an unnamed-only cycle.
                [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/InlineArrayLeafArr"]],
                    "$defs": [
                        "InlineArrayLeafArr": [
                            "type": "array",
                            "items": [
                                "properties": ["ignored": ["type": "string"]],
                                "anyOf": [
                                    ["type": "array", "items": ["$ref": "#/$defs/InlineArrayLeafArr"]],
                                    ["type": "null"],
                                ],
                            ],
                        ],
                    ],
                ],
                // Single-branch `$defs` choice wrapping an inline array self-cycle must still fail
                // closed with `.invalidReference` (no named target crossed).
                [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/BadSingleArrChoice"]],
                    "$defs": [
                        "BadSingleArrChoice": [
                            "type": "array",
                            "items": [
                                "properties": ["kind": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/SingleArrChoice"], ["type": "null"]],
                            ],
                        ],
                        "SingleArrChoice": [
                            "anyOf": [
                                ["type": "array", "items": ["$ref": "#/$defs/BadSingleArrChoice"]],
                                ["type": "null"],
                            ],
                        ],
                    ],
                ],
                // `defer` restoration after a `$ref`-resolved `.nestedChoice` branch must keep
                // `BadAfterNestedArr` blocked on the unguarded sibling branch.
                [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/BadAfterNestedArr"]],
                    "$defs": [
                        "BadAfterNestedArr": [
                            "type": "array",
                            "items": [
                                "properties": ["kind": ["type": "string"]],
                                "anyOf": [
                                    ["$ref": "#/$defs/InnerNested"],
                                    ["$ref": "#/$defs/BadAfterNestedArr"],
                                ],
                            ],
                        ],
                        "InnerNested": [
                            "anyOf": [
                                ["$ref": "#/$defs/BadAfterNestedArr"],
                                ["type": "string"],
                            ],
                        ],
                    ],
                ],
                // Inline-only nested multi-branch choice (`followedRef == false`) with a direct
                // `#/$defs/InlineNestedArr` branch must still fail closed with `.invalidReference`.
                [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/InlineNestedArr"]],
                    "$defs": [
                        "InlineNestedArr": [
                            "type": "array",
                            "items": [
                                "properties": ["kind": ["type": "string"]],
                                "anyOf": [
                                    [
                                        "anyOf": [
                                            ["$ref": "#/$defs/InlineNestedArr"],
                                            ["type": "string"],
                                        ],
                                    ],
                                    ["type": "null"],
                                ],
                            ],
                        ],
                    ],
                ],
                // Unguarded choice cycle inside a `$ref`-resolved nested `$defs` choice must still
                // fail closed with `.invalidReference` (`inlinedChoicePointers` is not cleared).
                [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/BadUnguardedNestedArr"]],
                    "$defs": [
                        "BadUnguardedNestedArr": [
                            "type": "array",
                            "items": [
                                "properties": ["kind": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/CyclicInner"], ["type": "null"]],
                            ],
                        ],
                        "CyclicInner": [
                            "anyOf": [
                                ["$ref": "#/$defs/CyclicInner"],
                                ["type": "string"],
                            ],
                        ],
                    ],
                ],
                // Unguarded sibling-branch cycle after merging `SB0` through `convertChoiceBranch`'s
                // empty-base path (`hasInlineNamedAnchor == true`) must still fail with `.invalidReference`.
                [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/BadEmptyBaseArr"]],
                    "$defs": [
                        "BadEmptyBaseArr": [
                            "type": "array",
                            "items": [
                                "anyOf": [
                                    [
                                        "properties": ["kind": ["type": "string"]],
                                        "anyOf": [["$ref": "#/$defs/SB0"], ["type": "null"]],
                                    ],
                                    ["$ref": "#/$defs/BadEmptyBaseArr"],
                                ]
                            ],
                        ],
                        "SB0": [
                            "type": "object",
                            "properties": ["children": ["$ref": "#/$defs/BadEmptyBaseArr"]],
                        ],
                    ],
                ],
                // Unguarded sibling-branch cycle after merging `SB0` through `convertAllOf`
                // (`hasInlineNamedAnchor == true`) must still fail with `.invalidReference`.
                [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/BadAllOfArr"]],
                    "$defs": [
                        "BadAllOfArr": [
                            "type": "array",
                            "items": [
                                "anyOf": [
                                    [
                                        "allOf": [
                                            [
                                                "properties": ["kind": ["type": "string"]],
                                                "anyOf": [["$ref": "#/$defs/SB0"], ["type": "null"]],
                                            ]
                                        ]
                                    ],
                                    ["$ref": "#/$defs/BadAllOfArr"],
                                ]
                            ],
                        ],
                        "SB0": [
                            "type": "object",
                            "properties": ["children": ["$ref": "#/$defs/BadAllOfArr"]],
                        ],
                    ],
                ],
                // Unguarded sibling-branch cycle after merging `SB0` through `convertChoiceBranch`'s
                // `.notObject` shadowed-type path (`hasInlineNamedAnchor == true`) must still fail
                // with `.invalidReference`.
                [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/BadShadowedArr"]],
                    "$defs": [
                        "BadShadowedArr": [
                            "type": "array",
                            "items": [
                                "properties": ["outer": ["type": "string"]],
                                "anyOf": [
                                    [
                                        "type": "string",
                                        "properties": ["kind": ["type": "string"]],
                                        "anyOf": [["$ref": "#/$defs/SB0"], ["type": "null"]],
                                    ],
                                    ["$ref": "#/$defs/BadShadowedArr"],
                                ],
                            ],
                        ],
                        "SB0": [
                            "type": "object",
                            "properties": ["children": ["$ref": "#/$defs/BadShadowedArr"]],
                        ],
                    ],
                ],
                // Direct unnamed mutual `$ref` / `allOf` cycle with no guarded boundary or named target.
                [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/A"]],
                    "$defs": [
                        "A": ["allOf": [["$ref": "#/$defs/B"]]],
                        "B": ["anyOf": [["$ref": "#/$defs/A"], ["type": "null"]]],
                    ],
                ],
            ]
            for negativeSchema in negativeSchemas {
                let err = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(jsonSchema: negativeSchema, name: "t")
                }
                #expect(err?.reason == .invalidReference)
            }
        }

        @Test("Maps, untyped subschemas, and GeneratedContent name collisions are handled")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func anyJSONAndNameReservation() throws {
            let schema = try converted(
                [
                    "type": "object",
                    "properties": [
                        "map": ["type": "object", "additionalProperties": ["type": "string"]],
                        "patternMap": ["type": "object", "patternProperties": ["^a": ["type": "string"]]],
                        "closedEmpty": ["type": "object", "additionalProperties": false],
                        "object": ["type": "object"],
                        "untyped": ["description": "Anything"],
                        "always": true,
                        "namedGC": ["$ref": "#/$defs/GeneratedContent"],
                    ],
                    "$defs": [
                        "GeneratedContent": ["type": "object", "properties": ["k": ["type": "string"]]]
                    ],
                ],
                name: "GeneratedContent")
            for name in ["map", "patternMap", "object", "untyped", "always"] {
                expectWire(try #require(property(name, of: schema)), matches: ["$ref": "#/$defs/GeneratedContent"])
            }
            #expect(property("closedEmpty", of: schema) == ["$ref": "#/$defs/GeneratedContent_2.closedEmpty"])
            #expect(property("namedGC", of: schema) == ["$ref": "#/$defs/GeneratedContent_3"])
        }

        @Test("Schema names stay unique")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func uniqueNames() throws {
            let inner: Value = ["type": "object", "properties": ["x": ["type": "string"]]]
            let schema = try converted([
                "type": "object",
                "properties": [
                    "a": ["type": "object", "properties": ["b": inner]],
                    "a.b": inner,
                ],
                "$defs": ["t": inner],
            ])
            let defs = try #require(schema.objectValue?["$defs"]?.objectValue)
            #expect(defs["t.a"] != nil)
            #expect(defs["t.a.b"] != nil)
            #expect(defs["t.a.b_2"] != nil)
        }

        @Test("Deep nesting, duplicate type blowups, and exponential inlining are bounded")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func resourceBounds() throws {
            // Duplicate `type` entries are deduplicated, so 20 nested levels convert in linear time.
            var dupNested: Value = ["type": "string"]
            for _ in 0..<20 {
                dupNested = ["type": ["object", "object"], "properties": ["a": dupNested]]
            }
            let dupRoot: Value = ["type": "object", "properties": ["root": dupNested]]
            #expect(try converted(dupRoot).objectValue?["type"] == "object")

            // Exceeding maxDepth (32) throws JSONSchemaError rather than overflowing the stack.
            var tooDeep: Value = ["type": "string"]
            for _ in 0..<40 {
                tooDeep = ["type": "object", "properties": ["a": tooDeep]]
            }
            #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: tooDeep, name: "t")
            }

            // A deep `$defs` alias chain also hits maxDepth rather than overflowing the stack.
            var chainDefs: [String: Value] = ["C40": ["type": "string"]]
            for i in 0..<40 {
                chainDefs["C\(i)"] = ["$ref": .string("#/$defs/C\(i + 1)")]
            }
            let deepChain: Value = [
                "type": "object",
                "properties": ["x": ["$ref": "#/$defs/C0"]],
                "$defs": .object(chainDefs),
            ]
            #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: deepChain, name: "t")
            }

            // Chained inlined definitions quadrupling across 6 levels stay well within maxDepth (32)
            // while exceeding maxNodes (1,024).
            var defs: [String: Value] = ["D6": ["type": "string"]]
            for i in stride(from: 5, through: 0, by: -1) {
                let next: Value = ["$ref": .string("#/$defs/D\(i + 1)")]
                defs["D\(i)"] = [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "properties": ["a": next, "b": next, "c": next, "d": next],
                    ],
                ]
            }
            let bomb: Value = [
                "type": "object",
                "properties": ["x": ["$ref": "#/$defs/D0"]],
                "$defs": .object(defs),
            ]
            let bombError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: bomb, name: "t")
            }
            #expect(bombError?.reason == .tooLarge)
            #expect(bombError?.message.contains("\(JSONSchemaConverter.maxNodes)") == true)
        }

        private static func refDAGDefs(levels: Int, fanout: Int = 2, nullPadding: Int = 0) -> [String: Value] {
            var defs: [String: Value] = [
                "L\(levels)": ["type": "object", "properties": ["a": ["type": "string"]]]
            ]
            for i in stride(from: levels - 1, through: 0, by: -1) {
                let next: Value = ["$ref": .string("#/$defs/L\(i + 1)")]
                var choices = Array(repeating: Value.object(["type": "null"]), count: nullPadding)
                choices.append(contentsOf: Array(repeating: next, count: fanout))
                defs["L\(i)"] = ["anyOf": .array(choices)]
            }
            return defs
        }

        @Test("Root anyOf and oneOf $ref DAG expansion is bounded by maxNodes", .timeLimit(.minutes(2)))
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func rootRefDAGExpansionIsBounded() throws {
            // Shallow 3-level control converts cleanly.
            let control: Value = [
                "type": "object",
                "anyOf": [["$ref": "#/$defs/L0"], ["$ref": "#/$defs/L0"]],
                "$defs": .object(Self.refDAGDefs(levels: 3)),
            ]
            let controlConverted = try converted(control)
            #expect(rootChoicesAreObjects(controlConverted))

            // Deep binary $ref DAGs (within maxDepth = 32) stop at maxNodes instead of expanding 2^L branches.
            for keyword in ["anyOf", "oneOf"] {
                for levels in [10, 18, 30] {
                    let dag: Value = [
                        "type": "object",
                        keyword: [["$ref": "#/$defs/L0"], ["$ref": "#/$defs/L0"]],
                        "$defs": .object(Self.refDAGDefs(levels: levels)),
                    ]
                    var converter = JSONSchemaConverter(document: dag, rootName: "t")
                    let error = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                        _ = try converter.convertRoot()
                    }
                    #expect(error?.reason == .tooLarge)
                    #expect(error?.message.contains("\(JSONSchemaConverter.maxNodes)") == true)
                    // Stopped right when crossing maxNodes (at most one leaf property count over).
                    #expect(converter.rootChoiceNodes <= JSONSchemaConverter.maxNodes + 1)
                }
            }

            // Client.LanguageModelTool rejects the same server-supplied 30-level DAG with .tooLarge.
            let deepDAG: Value = [
                "type": "object",
                "anyOf": [["$ref": "#/$defs/L0"], ["$ref": "#/$defs/L0"]],
                "$defs": .object(Self.refDAGDefs(levels: 30)),
            ]
            let client = Client(info: .init(name: "test", version: "1.0"))
            let maliciousTool = MCP.Tool(name: "dag_tool", description: nil, inputSchema: deepDAG)
            let toolError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try Client.LanguageModelTool(maliciousTool, client: client)
            }
            #expect(toolError?.reason == .tooLarge)

            // Root sibling properties merged into a 30-level DAG also stop at maxNodes without eager expansion.
            let siblingDAG: Value = [
                "type": "object",
                "properties": ["shared": ["type": "string"]],
                "required": ["shared"],
                "anyOf": [["$ref": "#/$defs/L0"], ["$ref": "#/$defs/L0"]],
                "$defs": .object(Self.refDAGDefs(levels: 30)),
            ]
            var siblingConverter = JSONSchemaConverter(document: siblingDAG, rootName: "t")
            let siblingError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try siblingConverter.convertRoot()
            }
            #expect(siblingError?.reason == .tooLarge)
            #expect(siblingConverter.rootChoiceNodes <= JSONSchemaConverter.maxNodes + 2)

            // Ordinary schemas right at the maxNodes boundary (512 1-property choices = 1,024 nodes,
            // plus a null option) are not double-counted or falsely rejected.
            let choiceObj: Value = ["type": "object", "properties": ["a": ["type": "string"]]]
            var atLimitChoices = Array(repeating: choiceObj, count: JSONSchemaConverter.maxNodes / 2)
            atLimitChoices.append(["type": "null"])
            var atLimitConverter = JSONSchemaConverter(
                document: ["type": "object", "anyOf": .array(atLimitChoices)], rootName: "t")
            _ = try atLimitConverter.convertRoot()
            #expect(atLimitConverter.rootChoiceNodes == JSONSchemaConverter.maxNodes)

            // One extra property pushes it to maxNodes + 1 and trips .tooLarge.
            var overLimitChoices = atLimitChoices
            overLimitChoices[0] = [
                "type": "object",
                "properties": ["a": ["type": "string"], "b": ["type": "string"]],
            ]
            var overLimitConverter = JSONSchemaConverter(
                document: ["type": "object", "anyOf": .array(overLimitChoices)], rootName: "t")
            let overError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try overLimitConverter.convertRoot()
            }
            #expect(overError?.reason == .tooLarge)
        }

        @Test("Root and non-root null-choice budgets enforce exact maxNodes boundaries", .timeLimit(.minutes(2)))
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func choiceNullBudgetsAreBounded() throws {
            // Null-padded $ref DAGs cannot amplify work through skipped null choices.
            let nullPaddedDAG: Value = [
                "type": "object",
                "anyOf": [["$ref": "#/$defs/L0"], ["$ref": "#/$defs/L0"]],
                "$defs": .object(Self.refDAGDefs(levels: 12, fanout: 2, nullPadding: 200)),
            ]
            let nullError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: nullPaddedDAG, name: "t")
            }
            #expect(nullError?.reason == .tooLarge)

            // Exact rootNullChoices boundary: maxNodes null entries with one object branch succeeds;
            // maxNodes + 1 null entries trips .tooLarge.
            var nullsAtLimit = Array(repeating: Value.object(["type": "null"]), count: JSONSchemaConverter.maxNodes)
            nullsAtLimit.append(["type": "object", "properties": ["a": ["type": "string"]]])
            var nullsAtLimitConverter = JSONSchemaConverter(
                document: ["type": "object", "anyOf": .array(nullsAtLimit)], rootName: "t")
            _ = try nullsAtLimitConverter.convertRoot()

            var nullsOverLimit = nullsAtLimit
            nullsOverLimit.insert(["type": "null"], at: 0)
            var nullsOverLimitConverter = JSONSchemaConverter(
                document: ["type": "object", "anyOf": .array(nullsOverLimit)], rootName: "t")
            let nullsOverError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try nullsOverLimitConverter.convertRoot()
            }
            #expect(nullsOverError?.reason == .tooLarge)
            #expect(nullsOverError?.pointer == "/anyOf/\(JSONSchemaConverter.maxNodes)")
            #expect(nullsOverLimitConverter.rootChoiceNodes == 0)

            // Trailing non-object branch after `maxNodes + 1` nulls ensures deleting
            // `rootNullChoices > maxNodes` would throw `.invalidRoot` instead of `.tooLarge`.
            var nullsOverInvalid = Array(
                repeating: Value.object(["type": "null"]), count: JSONSchemaConverter.maxNodes + 1)
            nullsOverInvalid.append(["type": "string"])
            var nullsOverInvalidConverter = JSONSchemaConverter(
                document: ["type": "object", "anyOf": .array(nullsOverInvalid)], rootName: "t")
            let nullsOverInvalidError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try nullsOverInvalidConverter.convertRoot()
            }
            #expect(nullsOverInvalidError?.reason == .tooLarge)
            #expect(nullsOverInvalidError?.pointer == "/anyOf/\(JSONSchemaConverter.maxNodes)")
            #expect(nullsOverInvalidConverter.rootChoiceNodes == 0)

            // Redirected `$ref` root and non-root null-choice overflows report canonical target pointers.
            let redirectedRootNullError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/ManyNulls"]],
                        "$defs": ["ManyNulls": ["anyOf": .array(nullsOverLimit)]],
                    ], name: "t")
            }
            #expect(redirectedRootNullError?.reason == .tooLarge)
            #expect(redirectedRootNullError?.pointer == "/$defs/ManyNulls/anyOf/\(JSONSchemaConverter.maxNodes)")

            let redirectedNonRootNullError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "p": [
                                "properties": ["shared": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/ManyNulls"]],
                            ]
                        ],
                        "$defs": ["ManyNulls": ["anyOf": .array(nullsOverLimit)]],
                    ], name: "t")
            }
            #expect(redirectedNonRootNullError?.reason == .tooLarge)
            #expect(redirectedNonRootNullError?.pointer == "/$defs/ManyNulls/anyOf/\(JSONSchemaConverter.maxNodes)")

            // Exact non-root totalNullChoices boundary in `choice()` (totalNodes well below maxNodes).
            var nonRootNullsAtLimit = Array(
                repeating: Value.object(["type": "null"]), count: JSONSchemaConverter.maxNodes)
            nonRootNullsAtLimit.append(["type": "string"])
            _ = try converted([
                "type": "object",
                "properties": ["p": ["anyOf": .array(nonRootNullsAtLimit)]],
            ])
            var nonRootNullsOverLimit = nonRootNullsAtLimit
            nonRootNullsOverLimit.insert(["type": "null"], at: 0)
            let nonRootNullsOverError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["p": ["anyOf": .array(nonRootNullsOverLimit)]],
                    ], name: "t")
            }
            #expect(nonRootNullsOverError?.reason == .tooLarge)

            // Non-root null-padded $ref DAG with sibling properties trips .tooLarge on null choices.
            var nonRootNullDefs = Self.refDAGDefs(levels: 10, fanout: 2, nullPadding: 200)
            for i in 0..<10 {
                if var obj = nonRootNullDefs["L\(i)"]?.objectValue {
                    obj["properties"] = ["k\(i)": ["type": "string"]]
                    nonRootNullDefs["L\(i)"] = .object(obj)
                }
            }
            let nonRootNullDAG: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["base": ["type": "string"]],
                        "anyOf": [["$ref": "#/$defs/L0"], ["$ref": "#/$defs/L0"]],
                    ]
                ],
                "$defs": .object(nonRootNullDefs),
            ]
            let nonRootNullError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: nonRootNullDAG, name: "t")
            }
            #expect(nonRootNullError?.reason == .tooLarge)
        }

        @Test("Keyword-list entry budgets bound required, x-order, enum, and type lists", .timeLimit(.minutes(2)))
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func keywordListEntryBudgetsAreBounded() throws {
            let manyRequired = (0..<5_000).map { Value.string("req_\($0)") }

            // Exact maxKeywordListEntries boundary: 16,384 succeeds, 16,385 throws with /required
            // pointer and maxKeywordListEntries in the diagnostic message.
            let atListLimit = (0..<JSONSchemaConverter.maxKeywordListEntries).map { Value.string("k\($0)") }
            _ = try converted([
                "type": "object",
                "properties": ["a": ["type": "string"]],
                "required": .array(atListLimit),
            ])
            let overListLimit = atListLimit + [.string("extra")]
            let rootReqError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["a": ["type": "string"]],
                        "required": .array(overListLimit),
                        "anyOf": [["type": "object", "properties": ["b": ["type": "string"]]]],
                    ], name: "t")
            }
            #expect(rootReqError?.reason == .tooLarge)
            #expect(rootReqError?.pointer == "/required")
            #expect(rootReqError?.message.contains("\(JSONSchemaConverter.maxKeywordListEntries)") == true)

            // mergeObjectBase and applyLeafObjectBase also report /required pointers.
            let mergeReqError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["a": ["type": "string"]],
                        "anyOf": [
                            [
                                "type": "object",
                                "required": .array(overListLimit),
                                "anyOf": [["type": "object", "properties": ["b": ["type": "string"]]]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(mergeReqError?.reason == .tooLarge)
            #expect(mergeReqError?.pointer == "/anyOf/0/required")

            let leafReqError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["a": ["type": "string"]],
                        "required": ["a"],
                        "anyOf": [
                            [
                                "type": "object",
                                "properties": ["b": ["type": "string"]],
                                "required": .array(overListLimit),
                            ]
                        ],
                    ], name: "t")
            }
            #expect(leafReqError?.reason == .tooLarge)
            #expect(leafReqError?.pointer == "/anyOf/0/required")

            // Large root `required` (unused keys) with distinct intermediate `required` keys on
            // every level of a 9-level $ref DAG avoids O(maxNodes * R) Set cloning.
            var intermediateReqDefs = Self.refDAGDefs(levels: 9, fanout: 2)
            for i in 0..<9 {
                if var obj = intermediateReqDefs["L\(i)"]?.objectValue {
                    obj["required"] = [.string("k_\(i)")]
                    intermediateReqDefs["L\(i)"] = .object(obj)
                }
            }
            intermediateReqDefs["L9"] = ["type": "object"]
            let largeRequiredDAG: Value = [
                "type": "object",
                "required": .array(manyRequired),
                "anyOf": [["$ref": "#/$defs/L0"], ["$ref": "#/$defs/L0"]],
                "$defs": .object(intermediateReqDefs),
            ]
            var largeReqConverter = JSONSchemaConverter(document: largeRequiredDAG, rootName: "t")
            let largeReqError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try largeReqConverter.convertRoot()
            }
            #expect(largeReqError?.reason == .tooLarge)

            // Sub-limit DAG with unused root `required` keys converts cleanly and drops unused keys.
            let subLimitReqDAG: Value = [
                "type": "object",
                "required": .array(manyRequired + [.string("a")]),
                "anyOf": [["$ref": "#/$defs/L0"], ["$ref": "#/$defs/L0"]],
                "$defs": .object(Self.refDAGDefs(levels: 2, fanout: 2)),
            ]
            let subLimitReqConverted = try converted(subLimitReqDAG)
            let subLimitDefs = try #require(subLimitReqConverted.objectValue?["$defs"]?.objectValue)
            let leafBranches = subLimitDefs.values.filter { $0.objectValue?["type"] == "object" }
            #expect(!leafBranches.isEmpty)
            #expect(leafBranches.allSatisfy { $0.objectValue?["required"] == ["a"] })

            // Plain-object (no `anyOf`) `maxKeywordListEntries + 1` bounds in `object()` for
            // `required` and `x-order` independently.
            let plainObjReqError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["a": ["type": "string"]],
                        "required": .array(overListLimit),
                    ], name: "t")
            }
            #expect(plainObjReqError?.reason == .tooLarge)
            #expect(plainObjReqError?.pointer == "/required")

            let plainObjOrderError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["a": ["type": "string"]],
                        "x-order": .array(overListLimit),
                    ], name: "t")
            }
            #expect(plainObjOrderError?.reason == .tooLarge)
            #expect(plainObjOrderError?.pointer == "/x-order")

            // A 1-property `$ref` leaf carrying huge `required` or `x-order` arrays independently
            // across a 7-level DAG trips `.tooLarge` in `object()` at the canonical target pointer.
            var bloatedReqDefs = Self.refDAGDefs(levels: 7, fanout: 2)
            bloatedReqDefs["L7"] = [
                "type": "object",
                "properties": ["a": ["type": "string"]],
                "required": .array(manyRequired),
            ]
            let bloatedReqError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/L0"], ["$ref": "#/$defs/L0"]],
                        "$defs": .object(bloatedReqDefs),
                    ], name: "t")
            }
            #expect(bloatedReqError?.reason == .tooLarge)
            #expect(bloatedReqError?.pointer == "/$defs/L7/required")

            var bloatedOrderDefs = Self.refDAGDefs(levels: 7, fanout: 2)
            bloatedOrderDefs["L7"] = [
                "type": "object",
                "properties": ["a": ["type": "string"]],
                "x-order": .array(manyRequired),
            ]
            let bloatedOrderError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/L0"], ["$ref": "#/$defs/L0"]],
                        "$defs": .object(bloatedOrderDefs),
                    ], name: "t")
            }
            #expect(bloatedOrderError?.reason == .tooLarge)
            #expect(bloatedOrderError?.pointer == "/$defs/L7/x-order")

            // Bloated inline `enum` and duplicate `type` lists on a 7-level `$ref` DAG leaf
            // (sub-maxNodes) also trip `.tooLarge` on `maxKeywordListEntries` with canonical pointers.
            var bloatedEnumDefs = Self.refDAGDefs(levels: 7, fanout: 2)
            bloatedEnumDefs["L7"] = [
                "type": "object",
                "properties": ["a": ["type": "string", "enum": .array(manyRequired)]],
            ]
            let bloatedEnumError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/L0"], ["$ref": "#/$defs/L0"]],
                        "$defs": .object(bloatedEnumDefs),
                    ], name: "t")
            }
            #expect(bloatedEnumError?.reason == .tooLarge)
            #expect(bloatedEnumError?.pointer == "/$defs/L7/properties/a/enum")

            var bloatedTypeDefs = Self.refDAGDefs(levels: 7, fanout: 2)
            bloatedTypeDefs["L7"] = [
                "type": "object",
                "properties": [
                    "a": ["type": .array(Array(repeating: Value.string("string"), count: 5_000))]
                ],
            ]
            let bloatedTypeError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/L0"], ["$ref": "#/$defs/L0"]],
                        "$defs": .object(bloatedTypeDefs),
                    ], name: "t")
            }
            #expect(bloatedTypeError?.reason == .tooLarge)
            #expect(bloatedTypeError?.pointer == "/$defs/L7/properties/a/type")

            // Repeated `["object", ...]` type lists directly on root and non-root choice branches
            // are charged in `resolveObjectChoiceBranch` at `<branch>/type`.
            let hugeObjectTypes = Array(
                repeating: Value.string("object"), count: JSONSchemaConverter.maxKeywordListEntries + 1)
            let rootChoiceTypeError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [
                            ["type": .array(hugeObjectTypes), "properties": ["a": ["type": "string"]]]
                        ],
                    ], name: "t")
            }
            #expect(rootChoiceTypeError?.reason == .tooLarge)
            #expect(rootChoiceTypeError?.pointer == "/anyOf/0/type")

            let nonRootChoiceTypeError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "p": [
                                "properties": ["base": ["type": "string"]],
                                "anyOf": [
                                    ["type": .array(hugeObjectTypes), "properties": ["a": ["type": "string"]]]
                                ],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(nonRootChoiceTypeError?.reason == .tooLarge)
            #expect(nonRootChoiceTypeError?.pointer == "/properties/p/anyOf/0/type")

            // Large root `x-order` (10,000 entries <= maxKeywordListEntries) across two `anyOf`
            // branches is charged once and filtered to each leaf's properties rather than copied
            // verbatim and re-charged to 20,000 > 16,384.
            let largeRootOrder =
                (0..<9_998).map { Value.string("unused_\($0)") } + [.string("b"), .string("shared"), .string("a")]
            let largeOrderConverted = try converted([
                "type": "object",
                "properties": ["shared": ["type": "string"]],
                "x-order": .array(largeRootOrder),
                "anyOf": [
                    ["type": "object", "properties": ["a": ["type": "string"]]],
                    ["type": "object", "properties": ["b": ["type": "integer"]]],
                ],
            ])
            let largeOrderDefs = try #require(largeOrderConverted.objectValue?["$defs"]?.objectValue)
            expectWire(try #require(largeOrderDefs["t.0"]), matches: ["x-order": ["shared", "a"]])
            expectWire(try #require(largeOrderDefs["t.1"]), matches: ["x-order": ["b", "shared"]])

            // Oversized root and intermediate `x-order` lists fail fast at `/x-order`.
            let rootOrderError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["a": ["type": "string"]],
                        "x-order": .array(overListLimit),
                        "anyOf": [["type": "object", "properties": ["b": ["type": "string"]]]],
                    ], name: "t")
            }
            #expect(rootOrderError?.reason == .tooLarge)
            #expect(rootOrderError?.pointer == "/x-order")

            let mergeOrderError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["a": ["type": "string"]],
                        "anyOf": [
                            [
                                "type": "object",
                                "x-order": .array(overListLimit),
                                "anyOf": [["type": "object", "properties": ["b": ["type": "string"]]]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(mergeOrderError?.reason == .tooLarge)
            #expect(mergeOrderError?.pointer == "/anyOf/0/x-order")

            // Exact maxKeywordListEntries (16,384) boundaries on choice wrappers are not
            // double-charged between ObjectBase/resolveObjectChoiceBranch and object()/convert().
            let exactReqChoice = try converted([
                "type": "object",
                "properties": ["a": ["type": "string"]],
                "required": .array(atListLimit.dropLast() + [.string("a")]),
                "anyOf": [["type": "object", "properties": ["b": ["type": "string"]]]],
            ])
            #expect(exactReqChoice.objectValue?["required"] == ["a"])

            let exactOrderChoice = try converted([
                "type": "object",
                "properties": ["a": ["type": "string"]],
                "x-order": .array(atListLimit.dropLast(2) + [.string("b"), .string("a")]),
                "anyOf": [["type": "object", "properties": ["b": ["type": "string"]]]],
            ])
            #expect(exactOrderChoice.objectValue?["x-order"] == ["b", "a"])

            let exactNullableObjectTypes =
                Array(repeating: Value.string("object"), count: JSONSchemaConverter.maxKeywordListEntries - 1)
                + [.string("null")]
            _ = try converted([
                "type": "object",
                "properties": ["shared": ["type": "string"]],
                "anyOf": [["type": .array(exactNullableObjectTypes), "properties": ["a": ["type": "string"]]]],
            ])

            // Non-root `!base.isEmpty` choice wrappers under `properties.p` at exact
            // `maxKeywordListEntries` (16,384) bind `convertChoiceBranch()`'s `skipTypeListCharge`,
            // `skipRequiredCharge`, and `skipOrderCharge` flags independently.
            _ = try converted([
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["shared": ["type": "string"]],
                        "anyOf": [
                            ["type": .array(exactNullableObjectTypes), "properties": ["a": ["type": "string"]]]
                        ],
                    ]
                ],
            ])
            let nonRootExactReq = try converted([
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["a": ["type": "string"]],
                        "required": .array(atListLimit.dropLast() + [.string("a")]),
                        "anyOf": [["type": "object", "properties": ["b": ["type": "string"]]]],
                    ]
                ],
            ])
            let nonRootExactReqProp = try #require(
                (nonRootExactReq.objectValue?["$defs"]?.objectValue?.values.first {
                    $0.objectValue?["properties"]?.objectValue?["b"] != nil
                } ?? nonRootExactReq.objectValue?["properties"]?.objectValue?["p"])?.objectValue)
            #expect(nonRootExactReqProp["required"] == ["a"])

            let nonRootExactOrder = try converted([
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["a": ["type": "string"]],
                        "x-order": .array(atListLimit.dropLast(2) + [.string("b"), .string("a")]),
                        "anyOf": [["type": "object", "properties": ["b": ["type": "string"]]]],
                    ]
                ],
            ])
            let nonRootExactOrderProp = try #require(
                (nonRootExactOrder.objectValue?["$defs"]?.objectValue?.values.first {
                    $0.objectValue?["properties"]?.objectValue?["b"] != nil
                } ?? nonRootExactOrder.objectValue?["properties"]?.objectValue?["p"])?.objectValue)
            #expect(nonRootExactOrderProp["x-order"] == ["b", "a"])

            // `!branchHadOrder` in `rootObjectChoices` and `convertChoiceBranch`: when both the
            // choice wrapper and the leaf declare `x-order`, the leaf's own `x-order` is still
            // charged against `maxKeywordListEntries` (inline and `$ref`-redirected).
            let wrapperAndLeafOrderCases: [(doc: Value, expectedPointer: String)] = [
                (
                    [
                        "type": "object",
                        "properties": ["a": ["type": "string"]],
                        "x-order": ["a"],
                        "anyOf": [
                            [
                                "type": "object",
                                "properties": ["b": ["type": "string"]],
                                "x-order": .array(overListLimit),
                            ]
                        ],
                    ],
                    "/anyOf/0/x-order"
                ),
                (
                    [
                        "type": "object",
                        "properties": ["a": ["type": "string"]],
                        "x-order": ["a"],
                        "anyOf": [["$ref": "#/$defs/HugeOrderLeaf"]],
                        "$defs": [
                            "HugeOrderLeaf": [
                                "type": "object",
                                "properties": ["b": ["type": "string"]],
                                "x-order": .array(overListLimit),
                            ]
                        ],
                    ],
                    "/$defs/HugeOrderLeaf/x-order"
                ),
                (
                    [
                        "type": "object",
                        "properties": [
                            "p": [
                                "properties": ["a": ["type": "string"]],
                                "x-order": ["a"],
                                "anyOf": [
                                    [
                                        "type": "object",
                                        "properties": ["b": ["type": "string"]],
                                        "x-order": .array(overListLimit),
                                    ]
                                ],
                            ]
                        ],
                    ],
                    "/properties/p/anyOf/0/x-order"
                ),
                (
                    [
                        "type": "object",
                        "properties": [
                            "p": [
                                "properties": ["a": ["type": "string"]],
                                "x-order": ["a"],
                                "anyOf": [["$ref": "#/$defs/HugeOrderLeaf"]],
                            ]
                        ],
                        "$defs": [
                            "HugeOrderLeaf": [
                                "type": "object",
                                "properties": ["b": ["type": "string"]],
                                "x-order": .array(overListLimit),
                            ]
                        ],
                    ],
                    "/$defs/HugeOrderLeaf/x-order"
                ),
            ]
            for (doc, expectedPointer) in wrapperAndLeafOrderCases {
                let leafOrderErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(jsonSchema: doc, name: "t")
                }
                #expect(leafOrderErr?.reason == .tooLarge)
                #expect(leafOrderErr?.pointer == expectedPointer)
            }

            // `applyLeafObjectBase`'s `!base.requiredLayers.isEmpty` guard: a `properties`-only
            // wrapper (no wrapper `required`) with a `maxKeywordListEntries`-entry leaf `required`
            // is charged once in `object()` rather than double-charged.
            _ = try converted([
                "type": "object",
                "properties": ["shared": ["type": "string"]],
                "anyOf": [
                    [
                        "type": "object",
                        "properties": ["b": ["type": "string"]],
                        "required": .array(atListLimit.dropLast() + [.string("b")]),
                    ]
                ],
            ])
            _ = try converted([
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["shared": ["type": "string"]],
                        "anyOf": [
                            [
                                "type": "object",
                                "properties": ["b": ["type": "string"]],
                                "required": .array(atListLimit.dropLast() + [.string("b")]),
                            ]
                        ],
                    ]
                ],
            ])

            // Unnamed `$defs` target (`isNamed == false`) under a sibling-property choice wrapper
            // exercises `reference()`'s `skipTypeListChargePointer` forwarding on the inlined path.
            let tenThousandNullableStrings =
                Array(repeating: Value.string("string"), count: 9_999) + [.string("null")]
            _ = try converted([
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["shared": ["type": "string"]],
                        "anyOf": [["$ref": "#/$defs/UnnamedNullableString"]],
                    ]
                ],
                "$defs": [
                    "UnnamedNullableString": ["type": .array(tenThousandNullableStrings)]
                ],
            ])

            // A 10,000-entry multi-type fallback branch under a sibling-property wrapper is not
            // double-charged across resolveObjectChoiceBranch and convert().
            let tenThousandMixedTypes =
                Array(repeating: Value.string("object"), count: 9_999) + [.string("string")]
            _ = try converted([
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["shared": ["type": "string"]],
                        "anyOf": [
                            ["type": .array(tenThousandMixedTypes), "properties": ["a": ["type": "string"]]]
                        ],
                    ]
                ],
            ])

            // A redirected (`allOf` or `$ref`) 10,000-entry multi-type fallback branch under a
            // sibling-property wrapper is also not double-charged.
            _ = try converted([
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["shared": ["type": "string"]],
                        "anyOf": [
                            [
                                "allOf": [
                                    ["type": .array(tenThousandMixedTypes), "properties": ["a": ["type": "string"]]]
                                ]
                            ]
                        ],
                    ]
                ],
            ])
            _ = try converted([
                "type": "object",
                "properties": [
                    "q": [
                        "properties": ["shared": ["type": "string"]],
                        "anyOf": [["$ref": "#/$defs/MixedFallback"]],
                    ]
                ],
                "$defs": [
                    "MixedFallback": [
                        "type": .array(tenThousandMixedTypes),
                        "properties": ["a": ["type": "string"]],
                    ]
                ],
            ])
            // `$ref`-referenced outer sibling-keyword choice wrappers (whose single non-null branch
            // is a `$ref` or `allOf -> $ref` to a 10,000-entry multi-type target) do not double-charge
            // `isNamedKeywordListEntries` across outer `isNamed` and inner `reference()`.
            _ = try converted([
                "type": "object",
                "properties": ["q": ["$ref": "#/$defs/RefWrapper"]],
                "$defs": [
                    "RefWrapper": [
                        "properties": ["shared": ["type": "string"]],
                        "anyOf": [["$ref": "#/$defs/MixedFallback"]],
                    ],
                    "MixedFallback": [
                        "type": .array(tenThousandMixedTypes),
                        "properties": ["a": ["type": "string"]],
                    ],
                ],
            ])
            _ = try converted([
                "type": "object",
                "properties": ["q": ["$ref": "#/$defs/AllOfRefWrapper"]],
                "$defs": [
                    "AllOfRefWrapper": [
                        "properties": ["shared": ["type": "string"]],
                        "anyOf": [["allOf": [["$ref": "#/$defs/MixedFallback"]]]],
                    ],
                    "MixedFallback": [
                        "type": .array(tenThousandMixedTypes),
                        "properties": ["a": ["type": "string"]],
                    ],
                ],
            ])

            // `$ref`-referenced wrappers with inline and `allOf`-wrapped `tenThousandMixedTypes`
            // branches bind `isNamed`'s `chargedFallbackTypePointer` guard, and an
            // `exactNullableObjectTypes` leaf binds `isNamed`'s `skipTypeListCharge` guard.
            _ = try converted([
                "type": "object",
                "properties": ["q": ["$ref": "#/$defs/InlineFallbackWrapper"]],
                "$defs": [
                    "InlineFallbackWrapper": [
                        "properties": ["shared": ["type": "string"]],
                        "anyOf": [
                            ["type": .array(tenThousandMixedTypes), "properties": ["a": ["type": "string"]]]
                        ],
                    ]
                ],
            ])
            _ = try converted([
                "type": "object",
                "properties": ["q": ["$ref": "#/$defs/AllOfFallbackWrapper"]],
                "$defs": [
                    "AllOfFallbackWrapper": [
                        "properties": ["shared": ["type": "string"]],
                        "anyOf": [
                            [
                                "allOf": [
                                    [
                                        "type": .array(tenThousandMixedTypes),
                                        "properties": ["a": ["type": "string"]],
                                    ]
                                ]
                            ]
                        ],
                    ]
                ],
            ])
            _ = try converted([
                "type": "object",
                "properties": ["q": ["$ref": "#/$defs/NullableObjectWrapper"]],
                "$defs": [
                    "NullableObjectWrapper": [
                        "properties": ["shared": ["type": "string"]],
                        "anyOf": [
                            ["type": .array(exactNullableObjectTypes), "properties": ["a": ["type": "string"]]]
                        ],
                    ]
                ],
            ])

            // Redirected `$ref` choice branches report canonical target pointers on keyword-list
            // overflows in `mergeObjectBase` (`required` and `x-order`) and `applyLeafObjectBase`.
            let redirectedMergeReqError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["a": ["type": "string"]],
                        "anyOf": [["$ref": "#/$defs/HugeMergeReq"]],
                        "$defs": [
                            "HugeMergeReq": [
                                "type": "object",
                                "required": .array(overListLimit),
                                "anyOf": [["type": "object", "properties": ["b": ["type": "string"]]]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(redirectedMergeReqError?.reason == .tooLarge)
            #expect(redirectedMergeReqError?.pointer == "/$defs/HugeMergeReq/required")

            let redirectedMergeOrderError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["a": ["type": "string"]],
                        "anyOf": [["$ref": "#/$defs/HugeMergeOrder"]],
                        "$defs": [
                            "HugeMergeOrder": [
                                "type": "object",
                                "x-order": .array(overListLimit),
                                "anyOf": [["type": "object", "properties": ["b": ["type": "string"]]]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(redirectedMergeOrderError?.reason == .tooLarge)
            #expect(redirectedMergeOrderError?.pointer == "/$defs/HugeMergeOrder/x-order")

            let redirectedLeafReqError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "p": [
                                "properties": ["a": ["type": "string"]],
                                "required": ["a"],
                                "anyOf": [["$ref": "#/$defs/HugeLeafReq"]],
                            ]
                        ],
                        "$defs": [
                            "HugeLeafReq": [
                                "type": "object",
                                "properties": ["b": ["type": "string"]],
                                "required": .array(overListLimit),
                            ]
                        ],
                    ], name: "t")
            }
            #expect(redirectedLeafReqError?.reason == .tooLarge)
            #expect(redirectedLeafReqError?.pointer == "/$defs/HugeLeafReq/required")

            let redirectedRootLeafReqError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["a": ["type": "string"]],
                        "required": ["a"],
                        "anyOf": [["$ref": "#/$defs/HugeLeafReq"]],
                        "$defs": [
                            "HugeLeafReq": [
                                "type": "object",
                                "properties": ["b": ["type": "string"]],
                                "required": .array(overListLimit),
                            ]
                        ],
                    ], name: "t")
            }
            #expect(redirectedRootLeafReqError?.reason == .tooLarge)
            #expect(redirectedRootLeafReqError?.pointer == "/$defs/HugeLeafReq/required")

            let redirectedNonRootMergeReqError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "p": [
                                "properties": ["a": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/HugeMergeReq"]],
                            ]
                        ],
                        "$defs": [
                            "HugeMergeReq": [
                                "type": "object",
                                "required": .array(overListLimit),
                                "anyOf": [["type": "object", "properties": ["b": ["type": "string"]]]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(redirectedNonRootMergeReqError?.reason == .tooLarge)
            #expect(redirectedNonRootMergeReqError?.pointer == "/$defs/HugeMergeReq/required")

            // Redirected `$ref` and `allOf` choice branches report the target's JSON Pointer on
            // `type`-list overflow rather than the caller's choice pointer.
            let redirectedRefTypeError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/HugeType"]],
                        "$defs": [
                            "HugeType": [
                                "type": .array(hugeObjectTypes),
                                "properties": ["a": ["type": "string"]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(redirectedRefTypeError?.reason == .tooLarge)
            #expect(redirectedRefTypeError?.pointer == "/$defs/HugeType/type")

            let redirectedAllOfTypeError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [
                            [
                                "allOf": [
                                    [
                                        "type": .array(hugeObjectTypes),
                                        "properties": ["a": ["type": "string"]],
                                    ]
                                ]
                            ]
                        ],
                    ], name: "t")
            }
            #expect(redirectedAllOfTypeError?.reason == .tooLarge)
            #expect(redirectedAllOfTypeError?.pointer == "/anyOf/0/allOf/0/type")

            // A `$ref` target carrying thousands of ignored extension keys is projected to known
            // object keywords so DAG expansion does not CoW-clone ignored keys per branch.
            var bloatedTargetDefs = Self.refDAGDefs(levels: 30, fanout: 2)
            if var l0 = bloatedTargetDefs["L0"]?.objectValue {
                for i in 0..<5_000 { l0["x-ext-\(i)"] = .int(i) }
                bloatedTargetDefs["L0"] = .object(l0)
            }
            let bloatedTargetError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/L0"], ["$ref": "#/$defs/L0"]],
                        "$defs": .object(bloatedTargetDefs),
                    ], name: "t")
            }
            #expect(bloatedTargetError?.reason == .tooLarge)

            // Local `$ref` pointer cache boundary (`maxResolvedPointers = maxNodes * 4`):
            // 128 root choice branches x 32 unique `$ref` hops = 4,096 unique `$ref` resolutions
            // succeed (including a 129th branch reusing an already-cached `$ref`), while introducing
            // a 4,097th unique `$ref` fails fast with `.tooLarge` instead of falling back uncached.
            var chainDefs: [String: Value] = [:]
            var chainChoices: [Value] = []
            for branch in 0..<128 {
                chainChoices.append(["$ref": .string("#/$defs/C\(branch)_0")])
                for hop in 0..<31 {
                    chainDefs["C\(branch)_\(hop)"] = ["$ref": .string("#/$defs/C\(branch)_\(hop + 1)")]
                }
                chainDefs["C\(branch)_31"] = ["type": "object", "properties": ["k": ["type": "string"]]]
            }
            var exactCapChoices = chainChoices
            exactCapChoices.append(["$ref": "#/$defs/C0_0"])
            var exactCapConverter = JSONSchemaConverter(
                document: ["type": "object", "anyOf": .array(exactCapChoices), "$defs": .object(chainDefs)],
                rootName: "t")
            _ = try exactCapConverter.convertRoot()

            var overflowDefs = chainDefs
            overflowDefs["Extra"] = ["type": "object", "properties": ["k": ["type": "string"]]]
            var overflowChoices = chainChoices
            overflowChoices.append(["$ref": "#/$defs/Extra"])
            let overflowRefError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": .array(overflowChoices),
                        "$defs": .object(overflowDefs),
                    ], name: "t")
            }
            #expect(overflowRefError?.reason == .tooLarge)
            #expect(overflowRefError?.pointer == "/anyOf/128/$ref")
        }

        @Test("isNamed bounds cyclic $ref targets without double-counting valid schemas", .timeLimit(.minutes(2)))
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func isNamedBoundsCyclesWithoutDoubleCounting() throws {
            // Direct `isNamed` budget binding: each of the six guards (null choices, wrapper
            // `required`, wrapper `x-order`, choice-branch `type`, `enum`, and leaf `type`) throws
            // `.tooLarge` directly with its JSON Pointer rather than returning `false` and risking
            // error misclassification, while `$ref` cycle tracking stops cyclic targets after a single hop.
            let hugeNulls = Array(repeating: Value.object(["type": "null"]), count: 50_000)
            let hugeRequired = (0..<50_000).map { Value.string("r\($0)") }
            let hugeTypes = Array(repeating: Value.string("object"), count: 50_000)
            let validObj: Value = ["type": "object", "properties": ["a": ["type": "string"]]]

            // (1) Null-choice budget in `isNamed`
            let overNullsTarget: Value = ["anyOf": .array(hugeNulls + [validObj])]
            var overNullsConverter = JSONSchemaConverter(document: ["$defs": ["T": overNullsTarget]], rootName: "t")
            let overNullsError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try overNullsConverter.isNamed(overNullsTarget, initialPointer: "/$defs/T")
            }
            #expect(overNullsError?.reason == .tooLarge)
            #expect(overNullsError?.pointer == "/$defs/T/anyOf/\(JSONSchemaConverter.maxNodes)")
            #expect(overNullsConverter.isNamedNullChoices == JSONSchemaConverter.maxNodes + 1)

            // (2) Wrapper `required` keyword-list budget in `isNamed`
            let overReqTarget: Value = ["required": .array(hugeRequired), "anyOf": [validObj]]
            var overReqConverter = JSONSchemaConverter(document: ["$defs": ["T": overReqTarget]], rootName: "t")
            let overReqError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try overReqConverter.isNamed(overReqTarget, initialPointer: "/$defs/T")
            }
            #expect(overReqError?.reason == .tooLarge)
            #expect(overReqError?.pointer == "/$defs/T/required")
            #expect(overReqConverter.isNamedKeywordListEntries == 50_000)

            // (2b) Wrapper `x-order` keyword-list budget in `isNamed`
            let overOrderTarget: Value = ["x-order": .array(hugeRequired), "anyOf": [validObj]]
            var overOrderConverter = JSONSchemaConverter(document: ["$defs": ["T": overOrderTarget]], rootName: "t")
            let overOrderError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try overOrderConverter.isNamed(overOrderTarget, initialPointer: "/$defs/T")
            }
            #expect(overOrderError?.reason == .tooLarge)
            #expect(overOrderError?.pointer == "/$defs/T/x-order")
            #expect(overOrderConverter.isNamedKeywordListEntries == 50_000)

            // Non-array `x-order` on an inner wrapper clears `inheritedHasOrder` (`nextHasOrder = false`)
            // so `isNamed` does not unwrap a `$ref` object target (unlike when `x-order` is inherited).
            let clearedOrderWrapper: Value = [
                "x-order": ["a"],
                "anyOf": [["x-order": "bad", "anyOf": [["$ref": "#/$defs/Obj"]]]],
            ]
            var clearedOrderConverter = JSONSchemaConverter(
                document: ["$defs": ["T": clearedOrderWrapper, "Obj": validObj]], rootName: "t")
            #expect(try !clearedOrderConverter.isNamed(clearedOrderWrapper, initialPointer: "/$defs/T"))
            let inheritedOrderWrapper: Value = [
                "x-order": ["a"],
                "anyOf": [["anyOf": [["$ref": "#/$defs/Obj"]]]],
            ]
            var inheritedOrderConverter = JSONSchemaConverter(
                document: ["$defs": ["T": inheritedOrderWrapper, "Obj": validObj]], rootName: "t")
            #expect(try inheritedOrderConverter.isNamed(inheritedOrderWrapper, initialPointer: "/$defs/T"))

            // Malformed `allOf`, `anyOf`/`oneOf`, `enum`, and `type` `$ref` targets with sibling
            // `properties` short-circuit to `false` in `isNamed` instead of misclassifying as named.
            let malformedTargets: [Value] = [
                ["allOf": [], "properties": ["a": ["type": "string"]]],
                ["allOf": "bad", "properties": ["a": ["type": "string"]]],
                ["anyOf": "bad", "properties": ["a": ["type": "string"]]],
                ["oneOf": 123, "properties": ["a": ["type": "string"]]],
                ["enum": "bad", "properties": ["a": ["type": "string"]]],
                ["type": [1], "properties": ["a": ["type": "string"]]],
                ["type": 42, "properties": ["a": ["type": "string"]]],
            ]
            for malformed in malformedTargets {
                var malformedConverter = JSONSchemaConverter(
                    document: ["$defs": ["Bad": malformed]], rootName: "t")
                #expect(try !malformedConverter.isNamed(malformed, initialPointer: "/$defs/Bad"))
                let malformedSchemaError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(
                        jsonSchema: [
                            "type": "object",
                            "properties": ["p": ["$ref": "#/$defs/Bad"]],
                            "$defs": ["Bad": malformed],
                        ], name: "t")
                }
                #expect(malformedSchemaError?.reason == .invalidSchema)
            }

            // (3) Choice-branch `resolveObjectChoiceBranch` `type` budget in `isNamed`
            let overBranchTypeTarget: Value = [
                "properties": ["base": ["type": "string"]],
                "anyOf": [["type": .array(hugeTypes), "properties": ["a": ["type": "string"]]]],
            ]
            var overBranchTypeConverter = JSONSchemaConverter(
                document: ["$defs": ["T": overBranchTypeTarget]], rootName: "t")
            let overBranchTypeError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try overBranchTypeConverter.isNamed(overBranchTypeTarget, initialPointer: "/$defs/T")
            }
            #expect(overBranchTypeError?.reason == .tooLarge)
            #expect(overBranchTypeError?.pointer == "/$defs/T/anyOf/0/type")
            #expect(overBranchTypeConverter.isNamedKeywordListEntries == 50_000)

            // (4) `enum` keyword-list budget in `isNamed`
            let overEnumTarget: Value = ["enum": .array(hugeRequired)]
            var overEnumConverter = JSONSchemaConverter(document: ["$defs": ["T": overEnumTarget]], rootName: "t")
            let overEnumError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try overEnumConverter.isNamed(overEnumTarget, initialPointer: "/$defs/T")
            }
            #expect(overEnumError?.reason == .tooLarge)
            #expect(overEnumError?.pointer == "/$defs/T/enum")
            #expect(overEnumConverter.isNamedKeywordListEntries == 50_000)

            // (5) Leaf `type` keyword-list budget in `isNamed`
            let overLeafTypeTarget: Value = ["type": .array(hugeTypes), "properties": ["a": ["type": "string"]]]
            var overLeafTypeConverter = JSONSchemaConverter(
                document: ["$defs": ["T": overLeafTypeTarget]], rootName: "t")
            let overLeafTypeError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try overLeafTypeConverter.isNamed(overLeafTypeTarget, initialPointer: "/$defs/T")
            }
            #expect(overLeafTypeError?.reason == .tooLarge)
            #expect(overLeafTypeError?.pointer == "/$defs/T/type")
            #expect(overLeafTypeConverter.isNamedKeywordListEntries == 50_000)

            // (6) `$ref` cycle tracking in `isNamed`: checking `activeReferences`,
            // `inlinedChoicePointers`, and `visited` short-circuits a direct self-cycle before
            // inspecting shadowed `type`, and charges an indirect cycle's `type` list once on
            // the forward hop without double-charging the back-edge.
            let cyclicTarget: Value = [
                "type": .array(Array(repeating: Value.string("object"), count: 100)),
                "properties": ["a": ["type": "string"]],
                "anyOf": [["$ref": "#/$defs/Loop"]],
            ]
            var cyclicConverter = JSONSchemaConverter(document: ["$defs": ["Loop": cyclicTarget]], rootName: "t")
            let cyclicNamed = try cyclicConverter.isNamed(cyclicTarget, initialPointer: "/$defs/Loop")
            #expect(!cyclicNamed)
            #expect(cyclicConverter.isNamedKeywordListEntries == 0)

            let nineThousandObjects = Array(repeating: Value.string("object"), count: 9_000)
            let indirectCycleEntry: Value = [
                "properties": ["a": ["type": "string"]],
                "anyOf": [["$ref": "#/$defs/Loop"]],
            ]
            let indirectCycleLoop: Value = [
                "type": .array(nineThousandObjects),
                "anyOf": [["$ref": "#/$defs/Loop"]],
            ]
            var indirectCycleConverter = JSONSchemaConverter(
                document: ["$defs": ["A": indirectCycleEntry, "Loop": indirectCycleLoop]], rootName: "t")
            let indirectCycleNamed = try indirectCycleConverter.isNamed(
                indirectCycleEntry, initialPointer: "/$defs/A")
            #expect(!indirectCycleNamed)
            #expect(indirectCycleConverter.isNamedKeywordListEntries == 9_000)

            // (7) When `isNamed` lifetime counters diverge from `convert()` (via `namedReferences`
            // reuse) and overflow on a subsequent valid recursive `$ref`, `isNamed` throws `.tooLarge`
            // directly instead of returning `false` and triggering `.invalidReference` in `activeReferences`.
            let eightThousandObjects = Array(repeating: Value.string("object"), count: 8_000)
            let fiveHundredNullableObjects =
                Array(repeating: Value.string("object"), count: 500) + [.string("null")]
            let divergentOverflowError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "a": ["$ref": "#/properties/b/anyOf/0"],
                            "b": [
                                "anyOf": [
                                    [
                                        "type": .array(eightThousandObjects),
                                        "properties": ["x": ["type": "string"]],
                                    ],
                                    ["type": "null"],
                                ]
                            ],
                            "c": ["$ref": "#/properties/b"],
                            "d": ["$ref": "#/$defs/Rec"],
                        ],
                        "x-order": ["a", "b", "c", "d"],
                        "$defs": [
                            "Rec": [
                                "type": .array(fiveHundredNullableObjects),
                                "properties": ["next": ["$ref": "#/$defs/Rec"]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(divergentOverflowError?.reason == .tooLarge)
            #expect(divergentOverflowError?.pointer == "/$defs/Rec/type")

            // End-to-end `GenerationSchema` rejection on cyclic `$defs/Loop` payloads.
            let cyclicNullsError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["p": ["$ref": "#/$defs/Loop"]],
                        "$defs": ["Loop": ["anyOf": .array(hugeNulls + [["$ref": "#/$defs/Loop"]])]],
                    ], name: "t")
            }
            #expect(cyclicNullsError?.reason == .tooLarge)

            let cyclicReqError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["p": ["$ref": "#/$defs/Loop"]],
                        "$defs": [
                            "Loop": [
                                "required": .array(hugeRequired),
                                "anyOf": [["$ref": "#/$defs/Loop"]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(cyclicReqError?.reason == .tooLarge)

            let cyclicOrderError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["p": ["$ref": "#/$defs/Loop"]],
                        "$defs": [
                            "Loop": [
                                "x-order": .array(hugeRequired),
                                "anyOf": [["$ref": "#/$defs/Loop"]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(cyclicOrderError?.reason == .tooLarge)
            #expect(cyclicOrderError?.pointer == "/$defs/Loop/x-order")

            // `cyclicInBudgetNulls` exercises `reference()`'s pre-`isNamed` cycle guard
            // (`inlinedChoicePointers` checked before `activeReferences`), while `cyclicInBudgetReq`
            // (non-empty `ObjectBase`) exits through `convertChoiceBranch`'s `resolveObjectChoiceBranch`
            // check, throwing `.invalidReference` without double-charging.
            let sixHundredCycleNulls = Array(repeating: Value.object(["type": "null"]), count: 600)
            var cyclicInBudgetNulls = JSONSchemaConverter(
                document: [
                    "type": "object",
                    "properties": ["p": ["$ref": "#/$defs/Loop"]],
                    "$defs": ["Loop": ["anyOf": .array(sixHundredCycleNulls + [["$ref": "#/$defs/Loop"]])]],
                ], rootName: "t")
            let cyclicInBudgetNullsError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try cyclicInBudgetNulls.convertRoot()
            }
            #expect(cyclicInBudgetNullsError?.reason == .invalidReference)
            #expect(cyclicInBudgetNullsError?.pointer == "/$defs/Loop/anyOf/600/$ref")
            #expect(cyclicInBudgetNullsError?.message == "Cyclic choice $ref expansion is not supported")
            #expect(cyclicInBudgetNulls.isNamedNullChoices == 600)

            let nineThousandRequired = (0..<9_000).map { Value.string("r\($0)") }
            var cyclicInBudgetReq = JSONSchemaConverter(
                document: [
                    "type": "object",
                    "properties": ["p": ["$ref": "#/$defs/Loop"]],
                    "$defs": [
                        "Loop": [
                            "required": .array(nineThousandRequired),
                            "anyOf": [["$ref": "#/$defs/Loop"]],
                        ]
                    ],
                ], rootName: "t")
            let cyclicInBudgetReqError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try cyclicInBudgetReq.convertRoot()
            }
            #expect(cyclicInBudgetReqError?.reason == .invalidReference)
            #expect(cyclicInBudgetReqError?.pointer == "/$defs/Loop/anyOf/0/$ref")
            #expect(cyclicInBudgetReq.isNamedKeywordListEntries == 9_000)

            // Mutual unnamed cycle `A -> B -> A` (`A` has 600 nulls, `B` has sibling `properties`):
            // `isNamed(B)` checks `activeReferences` in `resolveObjectChoiceBranch` so it does
            // not re-scan `A`'s 600 nulls into `.tooLarge`, throwing `.invalidReference` at `/$defs/B/anyOf/0/$ref`.
            var mutualInBudgetCycle = JSONSchemaConverter(
                document: [
                    "type": "object",
                    "properties": ["p": ["$ref": "#/$defs/A"]],
                    "$defs": [
                        "A": ["anyOf": .array(sixHundredCycleNulls + [["$ref": "#/$defs/B"]])],
                        "B": ["properties": ["k": ["type": "string"]], "anyOf": [["$ref": "#/$defs/A"]]],
                    ],
                ], rootName: "t")
            let mutualInBudgetError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try mutualInBudgetCycle.convertRoot()
            }
            #expect(mutualInBudgetError?.reason == .invalidReference)
            #expect(mutualInBudgetError?.pointer == "/$defs/B/anyOf/0/$ref")
            #expect(mutualInBudgetCycle.isNamedNullChoices == 600)

            // Choice-expansion cycle tracking (`inlinedChoicePointers` in `convertChoiceBranch` and
            // `visitedPointers` in `rootObjectChoices`): inline sibling wrapper, indirect `$ref`
            // wrapper, and root choice referencing a self-cyclic 9,000-entry `required` choice all
            // fail fast with `.invalidReference` instead of double-charging into `.tooLarge` / `.tooDeep`.
            let inlineWrappedCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "p": [
                                "properties": ["outer": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/Loop"]],
                            ]
                        ],
                        "$defs": [
                            "Loop": [
                                "required": .array(nineThousandRequired),
                                "anyOf": [["$ref": "#/$defs/Loop"]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(inlineWrappedCycleError?.reason == .invalidReference)
            #expect(inlineWrappedCycleError?.pointer == "/$defs/Loop/anyOf/0/$ref")

            let indirectWrappedCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["p": ["$ref": "#/$defs/Outer"]],
                        "$defs": [
                            "Outer": ["properties": ["outer": ["type": "string"]], "anyOf": [["$ref": "#/$defs/Loop"]]],
                            "Loop": [
                                "required": .array(nineThousandRequired),
                                "anyOf": [["$ref": "#/$defs/Loop"]],
                            ],
                        ],
                    ], name: "t")
            }
            #expect(indirectWrappedCycleError?.reason == .invalidReference)
            #expect(indirectWrappedCycleError?.pointer == "/$defs/Loop/anyOf/0/$ref")

            let rootWrappedCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/Loop"]],
                        "$defs": [
                            "Loop": [
                                "required": .array(nineThousandRequired),
                                "anyOf": [["$ref": "#/$defs/Loop"]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(rootWrappedCycleError?.reason == .invalidReference)
            #expect(rootWrappedCycleError?.pointer == "/$defs/Loop/anyOf/0/$ref")

            // Positive control: `inlinedChoicePointers` resets when entering `object()`, so a
            // recursive named choice referenced via a leaf object property under a sibling-property
            // wrapper still converts cleanly.
            _ = try GenerationSchema(
                jsonSchema: [
                    "type": "object",
                    "properties": [
                        "p": [
                            "properties": ["tag": ["type": "string"]],
                            "anyOf": [["$ref": "#/$defs/Expr"]],
                        ]
                    ],
                    "$defs": [
                        "Expr": [
                            "anyOf": [
                                ["type": "object", "properties": ["val": ["type": "string"]]],
                                ["type": "object", "properties": ["child": ["$ref": "#/$defs/Expr"]]],
                            ]
                        ]
                    ],
                ], name: "t")

            // Property-guarded recursive alias (`Alias -> Node -> child: NullableAlias -> Alias`):
            // `activeReferences` excludes `namedGuardedReferences` once inside `object()`'s
            // property loop so valid recursive aliases convert, while an unguarded named multi-branch
            // choice (`A(600 nulls) -> B([$ref A, string])`) still throws `.invalidReference`.
            _ = try GenerationSchema(
                jsonSchema: [
                    "type": "object",
                    "properties": ["p": ["$ref": "#/$defs/Alias"]],
                    "$defs": [
                        "Alias": ["$ref": "#/$defs/Node"],
                        "Node": [
                            "type": "object",
                            "properties": ["child": ["$ref": "#/$defs/NullableAlias"]],
                        ],
                        "NullableAlias": [
                            "properties": ["extra": ["type": "string"]],
                            "anyOf": [["$ref": "#/$defs/Alias"], ["type": "null"]],
                        ],
                    ],
                ], name: "t")

            // Array-guarded recursive alias (`Alias -> NamedChoice(array) -> items: ItemWrapper -> Alias`):
            // exercises `namedGuardedReferences` subtraction inside `array()`.
            _ = try GenerationSchema(
                jsonSchema: [
                    "type": "object",
                    "properties": ["p": ["$ref": "#/$defs/Alias"]],
                    "$defs": [
                        "Alias": ["$ref": "#/$defs/NamedChoice"],
                        "NamedChoice": [
                            "anyOf": [
                                ["type": "array", "items": ["$ref": "#/$defs/ItemWrapper"]],
                                ["type": "string"],
                            ]
                        ],
                        "ItemWrapper": [
                            "properties": ["extra": ["type": "string"]],
                            "anyOf": [["$ref": "#/$defs/Alias"], ["type": "null"]],
                        ],
                    ],
                ], name: "t")

            var namedChoiceBackEdge = JSONSchemaConverter(
                document: [
                    "type": "object",
                    "properties": ["p": ["$ref": "#/$defs/A"]],
                    "$defs": [
                        "A": ["anyOf": .array(sixHundredCycleNulls + [["$ref": "#/$defs/B"]])],
                        "B": ["anyOf": [["$ref": "#/$defs/A"], ["type": "string"]]],
                    ],
                ], rootName: "t")
            let namedChoiceBackEdgeError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try namedChoiceBackEdge.convertRoot()
            }
            #expect(namedChoiceBackEdgeError?.reason == .invalidReference)
            #expect(namedChoiceBackEdgeError?.pointer == "/$defs/B/anyOf/0/$ref")
            #expect(namedChoiceBackEdgeError?.message == "Cyclic choice $ref expansion is not supported")
            #expect(namedChoiceBackEdge.isNamedNullChoices == 600)

            // `reference()` forwards `inlinedChoicePointers` across both cleared `"x-order": []`
            // bases and shadowed non-object `.notObject` fallbacks (unnamed and named targets).
            let clearedOrderCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "p": ["x-order": ["a"], "anyOf": [["$ref": "#/$defs/Loop"]]]
                        ],
                        "$defs": [
                            "Loop": [
                                "x-order": [],
                                "anyOf": .array(sixHundredCycleNulls + [["$ref": "#/$defs/Bridge"]]),
                            ],
                            "Bridge": ["$ref": "#/$defs/Loop"],
                        ],
                    ], name: "t")
            }
            #expect(clearedOrderCycleError?.reason == .invalidReference)
            #expect(clearedOrderCycleError?.pointer == "/$defs/Bridge/$ref")

            for shadowedBranches in [
                [Value.object(["$ref": "#/$defs/A"])],
                [Value.object(["$ref": "#/$defs/A"]), Value.object(["type": "string"])],
            ] {
                let shadowedCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(
                        jsonSchema: [
                            "type": "object",
                            "properties": [
                                "p": ["properties": ["outer": ["type": "string"]], "anyOf": [["$ref": "#/$defs/A"]]]
                            ],
                            "$defs": [
                                "A": ["anyOf": .array(sixHundredCycleNulls + [["$ref": "#/$defs/B"]])],
                                "B": ["type": "string", "anyOf": .array(shadowedBranches)],
                            ],
                        ], name: "t")
                }
                #expect(shadowedCycleError?.reason == .invalidReference)
                #expect(shadowedCycleError?.pointer == "/$defs/B/anyOf/0/$ref")
            }

            // Root `$ref` -> single-item `allOf` -> self-cyclic choice seeds traversed root pointers.
            let rootRefAllOfCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "$ref": "#/$defs/A",
                        "$defs": [
                            "A": [
                                "allOf": [
                                    [
                                        "required": .array(nineThousandRequired),
                                        "anyOf": [["$ref": "#/$defs/A"]],
                                    ]
                                ]
                            ]
                        ],
                    ], name: "t")
            }
            #expect(rootRefAllOfCycleError?.reason == .invalidReference)
            #expect(rootRefAllOfCycleError?.pointer == "/$defs/A/allOf/0/anyOf/0/$ref")

            // Canonical pointer seeding catches inline root/non-root self-cycles, `allOf`-unwrapped
            // self-cycles, and named multi-branch choice self-cycles with sibling `required`.
            let inlineRootCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [
                            [
                                "required": .array(nineThousandRequired),
                                "anyOf": [["$ref": "#/anyOf/0"]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(inlineRootCycleError?.reason == .invalidReference)
            #expect(inlineRootCycleError?.pointer == "/anyOf/0/anyOf/0/$ref")

            let inlineNonRootCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "p": [
                                "properties": ["a": ["type": "string"]],
                                "required": .array(nineThousandRequired),
                                "anyOf": [["$ref": "#/properties/p"]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(inlineNonRootCycleError?.reason == .invalidReference)
            #expect(inlineNonRootCycleError?.pointer == "/properties/p/anyOf/0/$ref")

            let allOfUnwrappedCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["p": ["$ref": "#/$defs/Loop"]],
                        "$defs": [
                            "Loop": [
                                "allOf": [
                                    [
                                        "required": .array(nineThousandRequired),
                                        "anyOf": [["$ref": "#/$defs/Loop/allOf/0"]],
                                    ]
                                ]
                            ]
                        ],
                    ], name: "t")
            }
            #expect(allOfUnwrappedCycleError?.reason == .invalidReference)
            #expect(allOfUnwrappedCycleError?.pointer == "/$defs/Loop/allOf/0/anyOf/0/$ref")

            let namedMultiChoiceSiblingReqCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["p": ["$ref": "#/$defs/Expr"]],
                        "$defs": [
                            "Expr": [
                                "required": .array(nineThousandRequired),
                                "anyOf": [
                                    ["$ref": "#/$defs/Expr"],
                                    ["type": "object", "properties": ["k": ["type": "string"]]],
                                ],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(namedMultiChoiceSiblingReqCycleError?.reason == .invalidReference)
            #expect(namedMultiChoiceSiblingReqCycleError?.pointer == "/$defs/Expr/anyOf/0/$ref")
            #expect(namedMultiChoiceSiblingReqCycleError?.message == "Cyclic choice $ref expansion is not supported")

            // `inlinedChoicePointers` `defer` restoration across branch 0 boundaries (`object()`,
            // `array()`, and leaf `convertChoiceBranch()`) before a cyclic `$ref` sibling at index 1.
            let restoreBoundaryCases: [(name: String, def: Value)] = [
                (
                    "ObjThenCycle",
                    [
                        "anyOf": [
                            ["type": "object", "properties": ["k": ["type": "string"]]],
                            ["$ref": "#/$defs/ObjThenCycle"],
                        ]
                    ]
                ),
                (
                    "ArrThenCycle",
                    [
                        "anyOf": [
                            ["type": "array", "items": ["type": "string"]],
                            ["$ref": "#/$defs/ArrThenCycle"],
                        ]
                    ]
                ),
                (
                    "LeafThenCycle",
                    [
                        "properties": ["base": ["type": "string"]],
                        "required": ["base"],
                        "anyOf": [
                            ["type": "object", "properties": ["k": ["type": "string"]]],
                            ["$ref": "#/$defs/LeafThenCycle"],
                        ],
                    ]
                ),
            ]
            for (defName, defSchema) in restoreBoundaryCases {
                let restoreErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(
                        jsonSchema: [
                            "type": "object",
                            "properties": ["p": ["$ref": .string("#/$defs/\(defName)")]],
                            "$defs": [defName: defSchema],
                        ], name: "t")
                }
                #expect(restoreErr?.reason == .invalidReference)
                #expect(restoreErr?.pointer == "/$defs/\(defName)/anyOf/1/$ref")
                #expect(restoreErr?.message == "Cyclic choice $ref expansion is not supported")
            }

            // `activeReferences` `defer` restoration across `object()` and `array()` when an
            // unnamed `$ref` alias targets a sibling-property choice: branch 0 subtracts `/$defs/Alias`
            // via `namedGuardedReferences`, and branch 1 must still block `/$defs/Alias` directly in
            // `resolveObjectChoiceBranch` rather than following through to `/$defs/Alias/$ref`.
            for branch0: Value in [
                ["type": "object", "properties": ["k": ["type": "string"]]],
                ["type": "array", "items": ["type": "string"]],
            ] {
                let aliasRestoreErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(
                        jsonSchema: [
                            "type": "object",
                            "properties": ["p": ["$ref": "#/$defs/Alias"]],
                            "$defs": [
                                "Alias": ["$ref": "#/$defs/Choice"],
                                "Choice": [
                                    "properties": ["base": ["type": "string"]],
                                    "anyOf": [branch0, ["$ref": "#/$defs/Alias"]],
                                ],
                            ],
                        ], name: "t")
                }
                #expect(aliasRestoreErr?.reason == .invalidReference)
                #expect(aliasRestoreErr?.pointer == "/$defs/Choice/anyOf/1/$ref")
            }

            // Direct unguarded choice-to-choice recursion throws `.invalidReference` consistently
            // regardless of property ordering (`namedReferences` pre-population) or entry point.
            let inlineChoiceCycleAlone = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "b": ["anyOf": [["$ref": "#/properties/b"], ["type": "string"]]]
                        ],
                    ], name: "t")
            }
            #expect(inlineChoiceCycleAlone?.reason == .invalidReference)
            #expect(inlineChoiceCycleAlone?.pointer == "/properties/b/anyOf/0/$ref")

            let inlineChoiceCyclePrePopulated = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "a": ["$ref": "#/properties/b"],
                            "b": ["anyOf": [["$ref": "#/properties/b"], ["type": "string"]]],
                        ],
                    ], name: "t")
            }
            #expect(inlineChoiceCyclePrePopulated?.reason == .invalidReference)
            #expect(inlineChoiceCyclePrePopulated?.pointer == "/properties/b/anyOf/0/$ref")

            let nestedNamedChoiceDefs: Value = [
                "A": [
                    "anyOf": [
                        ["anyOf": [["$ref": "#/$defs/A"], ["type": "string"]]],
                        ["type": "integer"],
                    ]
                ]
            ]
            for (entryRef, expectedPointer) in [
                ("#/$defs/A", "/$defs/A/anyOf/0/anyOf/0/$ref"),
                ("#/$defs/A/anyOf/0", "/$defs/A/anyOf/0"),
            ] {
                let entryErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(
                        jsonSchema: [
                            "type": "object",
                            "properties": ["p": ["$ref": .string(entryRef)]],
                            "$defs": nestedNamedChoiceDefs,
                        ], name: "t")
                }
                #expect(entryErr?.reason == .invalidReference)
                #expect(entryErr?.pointer == expectedPointer)
            }

            // Positive controls: redirected root and non-root choice branches seed canonical target
            // pointers rather than shadowed caller pointers, so referencing a shadowed sibling succeeds.
            _ = try GenerationSchema(
                jsonSchema: [
                    "type": "object",
                    "anyOf": [
                        [
                            "$ref": "#/$defs/RealOuter",
                            "anyOf": [["type": "object", "properties": ["a": ["type": "string"]]]],
                        ]
                    ],
                    "$defs": [
                        "RealOuter": ["anyOf": [["$ref": "#/anyOf/0/anyOf/0"]]]
                    ],
                ], name: "t")

            _ = try GenerationSchema(
                jsonSchema: [
                    "type": "object",
                    "properties": [
                        "p": [
                            "properties": ["outer": ["type": "string"]],
                            "anyOf": [
                                [
                                    "$ref": "#/$defs/RealOuter",
                                    "anyOf": [["type": "object", "properties": ["a": ["type": "string"]]]],
                                ]
                            ],
                        ]
                    ],
                    "$defs": [
                        "RealOuter": ["anyOf": [["$ref": "#/properties/p/anyOf/0/anyOf/0"]]]
                    ],
                ], name: "t")

            // Canonical `allOf` pointer tracking in `resolveObjectChoiceBranch` and `convert()`:
            // root pre-`allOf`, non-root pre-`allOf`, intermediate `allOf/0` in `isNamed`, and
            // inner-entry `allOf/0 -> enclosing` all throw `.invalidReference` without double-charging.
            let rootPreAllOfCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [
                            [
                                "allOf": [
                                    [
                                        "required": .array(nineThousandRequired),
                                        "anyOf": [["$ref": "#/anyOf/0"]],
                                    ]
                                ]
                            ]
                        ],
                    ], name: "t")
            }
            #expect(rootPreAllOfCycleError?.reason == .invalidReference)
            #expect(rootPreAllOfCycleError?.pointer == "/anyOf/0/allOf/0/anyOf/0/$ref")

            let nonRootPreAllOfCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "p": [
                                "properties": ["a": ["type": "string"]],
                                "anyOf": [
                                    [
                                        "allOf": [
                                            [
                                                "required": .array(nineThousandRequired),
                                                "anyOf": [["$ref": "#/properties/p/anyOf/0"]],
                                            ]
                                        ]
                                    ]
                                ],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(nonRootPreAllOfCycleError?.reason == .invalidReference)
            #expect(nonRootPreAllOfCycleError?.pointer == "/properties/p/anyOf/0/allOf/0/anyOf/0/$ref")

            let nestedAllOfOuter: Value = [
                "properties": ["a": ["type": "string"]],
                "anyOf": [["$ref": "#/$defs/A"]],
            ]
            let nestedAllOfTarget: Value = [
                "allOf": [
                    [
                        "allOf": [
                            [
                                "type": .array(nineThousandObjects),
                                "anyOf": [["$ref": "#/$defs/A/allOf/0"]],
                            ]
                        ]
                    ]
                ]
            ]
            var nestedAllOfIsNamedConverter = JSONSchemaConverter(
                document: ["$defs": ["Outer": nestedAllOfOuter, "A": nestedAllOfTarget]], rootName: "t")
            #expect(try !nestedAllOfIsNamedConverter.isNamed(nestedAllOfOuter, initialPointer: "/$defs/Outer"))
            #expect(nestedAllOfIsNamedConverter.isNamedKeywordListEntries == 9_000)

            let innerEntryAllOfCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["p": ["$ref": "#/$defs/A/allOf/0"]],
                        "$defs": [
                            "A": [
                                "allOf": [
                                    [
                                        "required": .array(nineThousandRequired),
                                        "anyOf": [["$ref": "#/$defs/A"]],
                                    ]
                                ]
                            ]
                        ],
                    ], name: "t")
            }
            #expect(innerEntryAllOfCycleError?.reason == .invalidReference)
            #expect(innerEntryAllOfCycleError?.pointer == "/$defs/A/allOf/0/anyOf/0/$ref")

            // Empty-base inner-entry `allOf/0` cycle reaches both `isNamed`'s `allOf/0` guard
            // (avoiding a second 600-null scan) and `convert()`'s `allOf/0` guard directly.
            var emptyBaseInnerEntryAllOf = JSONSchemaConverter(
                document: [
                    "type": "object",
                    "properties": ["p": ["$ref": "#/$defs/A/allOf/0"]],
                    "$defs": [
                        "A": [
                            "allOf": [
                                ["anyOf": .array(sixHundredCycleNulls + [["$ref": "#/$defs/A"]])]
                            ]
                        ]
                    ],
                ], rootName: "t")
            let emptyBaseInnerEntryAllOfError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try emptyBaseInnerEntryAllOf.convertRoot()
            }
            #expect(emptyBaseInnerEntryAllOfError?.reason == .invalidReference)
            #expect(emptyBaseInnerEntryAllOfError?.pointer == "/$defs/A/allOf/0")
            #expect(emptyBaseInnerEntryAllOf.isNamedNullChoices == 600)

            // Named multi-branch inner-entry cycles (`isNamed == true`, leaving `activeReferences`
            // empty) directly exercise `isNamed`'s `inlinedChoicePointers` guards at `allOf/0`,
            // `onlyPointer`, and `resolveObjectChoiceBranch`'s `BlockedPointers` (via `$ref` and `allOf/0`).
            let namedInnerEntryCases: [(doc: Value, expectedPointer: String)] = [
                (
                    [
                        "type": "object",
                        "properties": ["p": ["$ref": "#/$defs/A/allOf/0"]],
                        "$defs": [
                            "A": [
                                "allOf": [
                                    [
                                        "anyOf": .array(
                                            sixHundredCycleNulls + [["$ref": "#/$defs/A"], ["type": "string"]])
                                    ]
                                ]
                            ]
                        ],
                    ],
                    "/$defs/A/allOf/0"
                ),
                (
                    [
                        "type": "object",
                        "properties": ["p": ["$ref": "#/$defs/A/anyOf/0"]],
                        "$defs": [
                            "A": [
                                "anyOf": [
                                    [
                                        "anyOf": .array(
                                            sixHundredCycleNulls + [["$ref": "#/$defs/A"], ["type": "string"]])
                                    ]
                                ]
                            ]
                        ],
                    ],
                    "/$defs/A/anyOf/0"
                ),
                (
                    [
                        "type": "object",
                        "properties": ["p": ["$ref": "#/$defs/B"]],
                        "$defs": [
                            "B": [
                                "anyOf": .array(
                                    sixHundredCycleNulls + [["$ref": "#/$defs/A"], ["type": "string"]])
                            ],
                            "A": [
                                "properties": ["base": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/B"]],
                            ],
                        ],
                    ],
                    "/$defs/A/anyOf/0/$ref"
                ),
                (
                    [
                        "type": "object",
                        "properties": ["p": ["$ref": "#/$defs/A/anyOf/0/allOf/0"]],
                        "$defs": [
                            "A": [
                                "properties": ["base": ["type": "string"]],
                                "anyOf": [
                                    [
                                        "allOf": [
                                            [
                                                "anyOf": .array(
                                                    sixHundredCycleNulls + [["$ref": "#/$defs/A"], ["type": "string"]])
                                            ]
                                        ]
                                    ]
                                ],
                            ]
                        ],
                    ],
                    "/$defs/A/anyOf/0/allOf/0"
                ),
            ]
            for (doc, expectedPointer) in namedInnerEntryCases {
                var namedInnerConverter = JSONSchemaConverter(document: doc, rootName: "t")
                let namedInnerError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    _ = try namedInnerConverter.convertRoot()
                }
                #expect(namedInnerError?.reason == .invalidReference)
                #expect(namedInnerError?.pointer == expectedPointer)
                #expect(namedInnerConverter.isNamedNullChoices == 600)
            }

            // Inline `allOf/0` branch cycle inside a sibling-property choice exercises
            // `resolveObjectChoiceBranch`'s `lastRefPointer == nil` fallback to `nextCanon`.
            let inlineAllOfFallbackCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["p": ["$ref": "#/$defs/A/anyOf/0/allOf/0"]],
                        "$defs": [
                            "A": [
                                "properties": ["base": ["type": "string"]],
                                "anyOf": [
                                    [
                                        "allOf": [
                                            [
                                                "required": .array(nineThousandRequired),
                                                "anyOf": [["$ref": "#/$defs/A"]],
                                            ]
                                        ]
                                    ]
                                ],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(inlineAllOfFallbackCycleError?.reason == .invalidReference)
            #expect(inlineAllOfFallbackCycleError?.pointer == "/$defs/A/anyOf/0/allOf/0")

            // Canonical pointer tracking preserved across `$ref`-redirected non-root choice branches
            // (non-empty `base`, cleared `"x-order": []`, and shadowed `"type": "string"` `.notObject` fallback).
            let redirectedNestedBaseCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "p": [
                                "properties": ["outer": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/RealOuter"]],
                            ]
                        ],
                        "$defs": [
                            "RealOuter": [
                                "anyOf": [
                                    [
                                        "required": .array(nineThousandRequired),
                                        "anyOf": [["$ref": "#/$defs/RealOuter/anyOf/0"]],
                                    ]
                                ]
                            ]
                        ],
                    ], name: "t")
            }
            #expect(redirectedNestedBaseCycleError?.reason == .invalidReference)
            #expect(redirectedNestedBaseCycleError?.pointer == "/$defs/RealOuter/anyOf/0/anyOf/0/$ref")

            let redirectedClearedOrderCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "p": [
                                "x-order": ["a"],
                                "anyOf": [["$ref": "#/$defs/RealOuter"]],
                            ]
                        ],
                        "$defs": [
                            "RealOuter": [
                                "x-order": [],
                                "anyOf": [
                                    [
                                        "anyOf": .array(
                                            sixHundredCycleNulls + [["$ref": "#/$defs/RealOuter/anyOf/0"]])
                                    ]
                                ],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(redirectedClearedOrderCycleError?.reason == .invalidReference)
            #expect(redirectedClearedOrderCycleError?.pointer == "/$defs/RealOuter/anyOf/0/anyOf/600/$ref")

            let redirectedShadowedTypeCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "p": [
                                "properties": ["outer": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/RealOuter"]],
                            ]
                        ],
                        "$defs": [
                            "RealOuter": [
                                "anyOf": [
                                    [
                                        "type": "string",
                                        "anyOf": .array(
                                            sixHundredCycleNulls + [["$ref": "#/$defs/RealOuter/anyOf/0"]]),
                                    ]
                                ]
                            ]
                        ],
                    ], name: "t")
            }
            #expect(redirectedShadowedTypeCycleError?.reason == .invalidReference)
            #expect(redirectedShadowedTypeCycleError?.pointer == "/$defs/RealOuter/anyOf/0/anyOf/600/$ref")

            // Inline `allOf` self-cycle, inner-entry `anyOf/0 -> enclosing` cycles (non-root & root),
            // and positive control for valid recursive `allOf -> object`.
            let inlineAllOfSelfCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "p": [
                                "allOf": [
                                    ["anyOf": .array(sixHundredCycleNulls + [["$ref": "#/properties/p"]])]
                                ]
                            ]
                        ],
                    ], name: "t")
            }
            #expect(inlineAllOfSelfCycleError?.reason == .invalidReference)
            #expect(inlineAllOfSelfCycleError?.pointer == "/properties/p/allOf/0/anyOf/600/$ref")

            var innerEntryNonRootChoice = JSONSchemaConverter(
                document: [
                    "type": "object",
                    "properties": ["p": ["$ref": "#/$defs/A/anyOf/0"]],
                    "$defs": [
                        "A": [
                            "anyOf": [
                                ["anyOf": .array(sixHundredCycleNulls + [["$ref": "#/$defs/A"]])]
                            ]
                        ]
                    ],
                ], rootName: "t")
            let innerEntryNonRootError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try innerEntryNonRootChoice.convertRoot()
            }
            #expect(innerEntryNonRootError?.reason == .invalidReference)
            #expect(innerEntryNonRootError?.pointer == "/$defs/A/anyOf/0")
            #expect(innerEntryNonRootChoice.isNamedNullChoices == 600)

            let innerEntryRootChoiceError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/A/anyOf/0"]],
                        "$defs": [
                            "A": [
                                "anyOf": [
                                    [
                                        "required": .array(nineThousandRequired),
                                        "anyOf": [["$ref": "#/$defs/A"]],
                                    ]
                                ]
                            ]
                        ],
                    ], name: "t")
            }
            #expect(innerEntryRootChoiceError?.reason == .invalidReference)
            #expect(innerEntryRootChoiceError?.pointer == "/$defs/A/anyOf/0")

            _ = try GenerationSchema(
                jsonSchema: [
                    "type": "object",
                    "properties": ["p": ["$ref": "#/$defs/AllOfNode"]],
                    "$defs": [
                        "AllOfNode": [
                            "allOf": [
                                [
                                    "type": "object",
                                    "properties": ["next": ["$ref": "#/$defs/AllOfNode"]],
                                ]
                            ]
                        ]
                    ],
                ], name: "t")

            // Positive sibling reuse of a single-element `allOf` `$defs` target across sibling
            // properties and sibling choice branches verifies `convert()`'s `defer` cleanup.
            _ = try GenerationSchema(
                jsonSchema: [
                    "type": "object",
                    "properties": [
                        "first": ["$ref": "#/$defs/Wrap"],
                        "second": ["$ref": "#/$defs/Wrap"],
                        "choice": ["anyOf": [["$ref": "#/$defs/Wrap"], ["$ref": "#/$defs/Wrap"]]],
                    ],
                    "$defs": [
                        "Wrap": ["allOf": [["type": "string"]]]
                    ],
                ], name: "t")

            // Redirected choice leaf hitting the `inlined` cache in `reference()` reports the
            // canonical document pointer on `addNodes` `.tooLarge` overflow.
            var bigArrProps: [String: Value] = [:]
            for i in 0..<600 {
                bigArrProps["f\(i)"] = ["type": "string"]
            }
            let redirectedCachedOverflowError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/Leaf"]],
                        "$defs": [
                            "BigArr": [
                                "type": "array",
                                "items": ["type": "object", "properties": .object(bigArrProps)],
                            ],
                            "Leaf": [
                                "type": "object",
                                "properties": [
                                    "a": ["$ref": "#/$defs/BigArr"],
                                    "b": ["$ref": "#/$defs/BigArr"],
                                ],
                            ],
                        ],
                    ], name: "t")
            }
            #expect(redirectedCachedOverflowError?.reason == .tooLarge)
            #expect(redirectedCachedOverflowError?.pointer == "/$defs/Leaf/properties/b")

            // Canonical pointer propagation across redirected leaf object branches (`ChoiceHints`
            // and `convertChoiceBranch`), `typed()`/`object()`/`array()`, and sibling `ObjectBase`
            // property layers, plus inner-entry root `allOf/0` cycle guard in `resolveRootKeywords()`.
            let redirectedRootLeafPropError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/Leaf"]],
                        "$defs": [
                            "Leaf": [
                                "type": "object",
                                "properties": [
                                    "p": [
                                        "required": .array(nineThousandRequired),
                                        "anyOf": [["$ref": "#/$defs/Leaf/properties/p"]],
                                    ]
                                ],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(redirectedRootLeafPropError?.reason == .invalidReference)
            #expect(redirectedRootLeafPropError?.pointer == "/$defs/Leaf/properties/p/anyOf/0/$ref")

            let redirectedNonRootLeafPropError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "outer": [
                                "properties": ["base": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/Leaf"]],
                            ]
                        ],
                        "$defs": [
                            "Leaf": [
                                "type": "object",
                                "properties": [
                                    "p": [
                                        "required": .array(nineThousandRequired),
                                        "anyOf": [["$ref": "#/$defs/Leaf/properties/p"]],
                                    ]
                                ],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(redirectedNonRootLeafPropError?.reason == .invalidReference)
            #expect(redirectedNonRootLeafPropError?.pointer == "/$defs/Leaf/properties/p/anyOf/0/$ref")

            let redirectedArrayFallbackError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "outer": [
                                "properties": ["base": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/Outer"]],
                            ]
                        ],
                        "$defs": [
                            "Outer": [
                                "anyOf": [
                                    [
                                        "type": "array",
                                        "items": [
                                            "anyOf": .array(
                                                sixHundredCycleNulls + [["$ref": "#/$defs/Outer/anyOf/0/items"]])
                                        ],
                                    ]
                                ]
                            ]
                        ],
                    ], name: "t")
            }
            #expect(redirectedArrayFallbackError?.reason == .invalidReference)
            #expect(redirectedArrayFallbackError?.pointer == "/$defs/Outer/anyOf/0/items/anyOf/600/$ref")

            let redirectedMultiTypeFallbackError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "outer": [
                                "properties": ["base": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/Outer"]],
                            ]
                        ],
                        "$defs": [
                            "Outer": [
                                "anyOf": [
                                    [
                                        "type": ["object", "string"],
                                        "properties": [
                                            "p": [
                                                "required": .array(nineThousandRequired),
                                                "anyOf": [["$ref": "#/$defs/Outer/anyOf/0/properties/p"]],
                                            ]
                                        ],
                                    ]
                                ]
                            ]
                        ],
                    ], name: "t")
            }
            #expect(redirectedMultiTypeFallbackError?.reason == .invalidReference)
            #expect(redirectedMultiTypeFallbackError?.pointer == "/$defs/Outer/anyOf/0/properties/p/anyOf/0/$ref")

            let rootInheritedSiblingPropError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "p": [
                                "required": .array(nineThousandRequired),
                                "anyOf": [["$ref": "#/properties/p"]],
                            ]
                        ],
                        "anyOf": [["type": "object", "properties": ["b": ["type": "string"]]]],
                    ], name: "t")
            }
            #expect(rootInheritedSiblingPropError?.reason == .invalidReference)
            #expect(rootInheritedSiblingPropError?.pointer == "/properties/p/anyOf/0/$ref")

            let nonRootInheritedSiblingPropError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": [
                            "outer": [
                                "properties": [
                                    "p": [
                                        "required": .array(nineThousandRequired),
                                        "anyOf": [["$ref": "#/properties/outer/properties/p"]],
                                    ]
                                ],
                                "anyOf": [["type": "object", "properties": ["b": ["type": "string"]]]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(nonRootInheritedSiblingPropError?.reason == .invalidReference)
            #expect(nonRootInheritedSiblingPropError?.pointer == "/properties/outer/properties/p/anyOf/0/$ref")

            // Multi-layer intermediate override (`ObjectBase.mergedProperties` updating `inheritedPrefixes`)
            // and leaf-layer override (removing `inheritedPrefixes[key]` so `object()` uses leaf canonical).
            let intermediateLayerOverridePropError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["p": ["type": "string"]],
                        "anyOf": [
                            [
                                "type": "object",
                                "properties": [
                                    "p": [
                                        "required": .array(nineThousandRequired),
                                        "anyOf": [["$ref": "#/anyOf/0/properties/p"]],
                                    ]
                                ],
                                "oneOf": [["type": "object", "properties": ["b": ["type": "string"]]]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(intermediateLayerOverridePropError?.reason == .invalidReference)
            #expect(intermediateLayerOverridePropError?.pointer == "/anyOf/0/properties/p/anyOf/0/$ref")

            let leafLayerOverridePropError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["p": ["type": "string"]],
                        "anyOf": [
                            [
                                "type": "object",
                                "properties": [
                                    "p": [
                                        "required": .array(nineThousandRequired),
                                        "anyOf": [["$ref": "#/anyOf/0/properties/p"]],
                                    ]
                                ],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(leafLayerOverridePropError?.reason == .invalidReference)
            #expect(leafLayerOverridePropError?.pointer == "/anyOf/0/properties/p/anyOf/0/$ref")

            var deepAllOfChain: Value = ["$ref": "#/$defs/A"]
            for _ in 0..<20 {
                deepAllOfChain = ["allOf": [deepAllOfChain]]
            }
            let deepRootAllOfCycleError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "$ref": "#/$defs/A/allOf/0",
                        "$defs": ["A": deepAllOfChain],
                    ], name: "t")
            }
            #expect(deepRootAllOfCycleError?.reason == .invalidReference)
            #expect(deepRootAllOfCycleError?.pointer == "/$defs/A/allOf/0")

            // Indirect forward hop into a target with an oversized `type` array throws `.tooLarge`.
            let cyclicTypeError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["p": ["$ref": "#/$defs/Entry"]],
                        "$defs": [
                            "Entry": [
                                "properties": ["a": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/Loop"]],
                            ],
                            "Loop": [
                                "type": .array(hugeTypes),
                                "anyOf": [["$ref": "#/$defs/Loop"]],
                            ],
                        ],
                    ], name: "t")
            }
            #expect(cyclicTypeError?.reason == .tooLarge)
            #expect(cyclicTypeError?.pointer == "/$defs/Loop/type")

            let oversizedEnumError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["p": ["$ref": "#/$defs/HugeEnum"]],
                        "$defs": ["HugeEnum": ["enum": .array(hugeRequired)]],
                    ], name: "t")
            }
            #expect(oversizedEnumError?.reason == .tooLarge)

            // Valid `$ref` to a 10,000-entry string enum (> maxKeywordListEntries / 2) is not
            // double-counted between `isNamed` and `convert`. Exercise `convertRoot()` directly so
            // this budget check does not depend on iOS 26 FoundationModels validating 10,000 cases.
            let tenThousandValues = (0..<10_000).map { Value.string("v\($0)") }
            let bigEnumSchema: Value = [
                "type": "object",
                "properties": ["e": ["$ref": "#/$defs/BigEnum"]],
                "$defs": ["BigEnum": ["enum": .array(tenThousandValues)]],
            ]
            var bigEnumConverter = JSONSchemaConverter(document: bigEnumSchema, rootName: "t")
            _ = try bigEnumConverter.convertRoot()

            // Valid `$ref` to a nullable object choice with 600 nulls (> maxNodes / 2) is not
            // double-counted between `isNamed` and `convert`.
            let sixHundredNulls = Array(repeating: Value.object(["type": "null"]), count: 600)
            _ = try GenerationSchema(
                jsonSchema: [
                    "type": "object",
                    "properties": ["o": ["$ref": "#/$defs/NullableObj"]],
                    "$defs": [
                        "NullableObj": [
                            "anyOf": .array(
                                sixHundredNulls + [["type": "object", "properties": ["x": ["type": "string"]]]])
                        ]
                    ],
                ], name: "t")

            // Repeated `$ref` to a cached unnamed target with a large `enum` hits `inlined` before
            // re-running `isNamed`.
            var manyInlineProps: [String: Value] = [:]
            for i in 0..<200 { manyInlineProps["k\(i)"] = ["$ref": "#/$defs/BigIntEnum"] }
            let cachedInlineSchema: Value = [
                "type": "object",
                "properties": .object(manyInlineProps),
                "$defs": ["BigIntEnum": ["enum": .array((0..<5_000).map(Value.int))]],
            ]
            var cachedInlineConverter = JSONSchemaConverter(document: cachedInlineSchema, rootName: "t")
            _ = try cachedInlineConverter.convertRoot()
            #expect(cachedInlineConverter.isNamedKeywordListEntries == 5_000)

            // Positive `isNamed` with `inheritedHasProperties`: a `$defs` nullable single-choice
            // wrapper with sibling properties around a property-less object converts as a named
            // schema and is reused by reference across multiple properties.
            let namedInherited = try converted([
                "type": "object",
                "properties": [
                    "first": ["$ref": "#/$defs/WrappedObj"],
                    "second": ["$ref": "#/$defs/WrappedObj"],
                ],
                "$defs": [
                    "WrappedObj": [
                        "properties": ["a": ["type": "string"]],
                        "required": ["a"],
                        "anyOf": [
                            ["type": "object"],
                            ["type": "null"],
                        ],
                    ]
                ],
            ])
            let wrappedProps = try #require(namedInherited.objectValue?["properties"]?.objectValue)
            #expect(wrappedProps["first"]?.objectValue?["$ref"] == "#/$defs/WrappedObj")
            #expect(wrappedProps["second"]?.objectValue?["$ref"] == "#/$defs/WrappedObj")
            let wrappedDef = try #require(namedInherited.objectValue?["$defs"]?.objectValue?["WrappedObj"])
            expectWire(wrappedDef, matches: ["properties": ["a": ["type": "string"]], "required": ["a"]])
        }

        @Test("Cached reference hits reject unguarded choice cycles regardless of branch order")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func cachedReferenceChoiceCyclesAreRejected() throws {
            let guardObject: (String) -> Value = { target in
                ["type": "object", "properties": ["guard": ["$ref": .string(target)]]]
            }
            let guardArray: (String) -> Value = { target in
                ["type": "array", "items": ["$ref": .string(target)]]
            }

            // 1A: `inlined` cache hit in `reference()` (object-guarded and array-guarded, both branch
            // orders, direct `$ref`, single-item `allOf`, and single-non-null-branch `anyOf`).
            let inlinedTargets: [Value] = [
                ["$ref": "#/$defs/A"],
                ["allOf": [["$ref": "#/$defs/A"]]],
                ["anyOf": [["$ref": "#/$defs/A"], ["type": "null"]]],
            ]
            for targetB in inlinedTargets {
                for guardedBranch in [guardObject("#/$defs/B"), guardArray("#/$defs/B")] {
                    let guardedFirst: Value = [
                        "type": "object",
                        "properties": ["x": ["$ref": "#/$defs/A"]],
                        "$defs": [
                            "A": ["anyOf": [guardedBranch, ["$ref": "#/$defs/B"]]],
                            "B": targetB,
                        ],
                    ]
                    let errFirst = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                        try GenerationSchema(jsonSchema: guardedFirst, name: "t")
                    }
                    #expect(errFirst?.reason == .invalidReference)
                    #expect(errFirst?.pointer == "/$defs/A/anyOf/1/$ref")

                    let refFirst: Value = [
                        "type": "object",
                        "properties": ["x": ["$ref": "#/$defs/A"]],
                        "$defs": [
                            "A": ["anyOf": [["$ref": "#/$defs/B"], guardedBranch]],
                            "B": targetB,
                        ],
                    ]
                    let errSecond = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                        try GenerationSchema(jsonSchema: refFirst, name: "t")
                    }
                    #expect(errSecond?.reason == .invalidReference)
                }
            }

            // 1B: `namedReferences` cache hit in `reference()` (direct and `allOf`-wrapped choices).
            let namedTargets: [Value] = [
                ["anyOf": [["$ref": "#/$defs/A"], ["type": "string"]]],
                ["allOf": [["anyOf": [["$ref": "#/$defs/A"], ["type": "string"]]]]],
            ]
            for targetB in namedTargets {
                let guardedFirst: Value = [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/A"]],
                    "$defs": [
                        "A": ["anyOf": [guardObject("#/$defs/B"), ["$ref": "#/$defs/B"]]],
                        "B": targetB,
                    ],
                ]
                let errFirst = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(jsonSchema: guardedFirst, name: "t")
                }
                #expect(errFirst?.reason == .invalidReference)
                #expect(errFirst?.pointer == "/$defs/A/anyOf/1/$ref")

                let refFirst: Value = [
                    "type": "object",
                    "properties": ["x": ["$ref": "#/$defs/A"]],
                    "$defs": [
                        "A": ["anyOf": [["$ref": "#/$defs/B"], guardObject("#/$defs/B")]],
                        "B": targetB,
                    ],
                ]
                let errSecond = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(jsonSchema: refFirst, name: "t")
                }
                #expect(errSecond?.reason == .invalidReference)
            }

            // 1C: `namedReferences` direct reuse hit in `convert()` (both branch orders).
            let convertReuseFirst: Value = [
                "type": "object",
                "properties": ["x": ["$ref": "#/$defs/A"]],
                "$defs": [
                    "A": [
                        "anyOf": [
                            guardObject("#/$defs/A/anyOf/1"),
                            ["anyOf": [["$ref": "#/$defs/A"], ["type": "string"]]],
                        ]
                    ]
                ],
            ]
            let convertReuseFirstErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: convertReuseFirst, name: "t")
            }
            #expect(convertReuseFirstErr?.reason == .invalidReference)
            #expect(convertReuseFirstErr?.pointer == "/$defs/A/anyOf/1")

            let convertReuseSecond: Value = [
                "type": "object",
                "properties": ["x": ["$ref": "#/$defs/A"]],
                "$defs": [
                    "A": [
                        "anyOf": [
                            ["anyOf": [["$ref": "#/$defs/A"], ["type": "string"]]],
                            guardObject("#/$defs/A/anyOf/0"),
                        ]
                    ]
                ],
            ]
            let convertReuseSecondErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: convertReuseSecond, name: "t")
            }
            #expect(convertReuseSecondErr?.reason == .invalidReference)

            // 1D: Multi-hop sibling-property choice wrapper (`Mid` -> `B` -> `A`): giving `A` a
            // shadowed non-object `type` makes `resolveObjectChoiceBranch` return `.notObject` for
            // `B`'s `$ref` to `A` inside branch 0, so `Mid` finishes converting and caches in
            // `namedReferences`, binding `Mid -> Mid/anyOf/0 -> B -> B/anyOf/0 -> A` on branch 1.
            let siblingWrapperCycle: Value = [
                "type": "object",
                "properties": ["x": ["$ref": "#/$defs/A"]],
                "$defs": [
                    "A": [
                        "type": "string",
                        "anyOf": [
                            guardObject("#/$defs/Mid"),
                            ["$ref": "#/$defs/Mid"],
                        ],
                    ],
                    "Mid": [
                        "properties": ["sibling": ["type": "string"]],
                        "anyOf": [["$ref": "#/$defs/B"]],
                    ],
                    "B": ["anyOf": [["$ref": "#/$defs/A"], ["type": "integer"]]],
                ],
            ]
            let siblingErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: siblingWrapperCycle, name: "t")
            }
            #expect(siblingErr?.reason == .invalidReference)
            #expect(siblingErr?.pointer == "/$defs/A/anyOf/1/$ref")

            // Positive control 1: object-guarded mutual recursion plus sibling choice reuse.
            let validGuarded = try converted([
                "type": "object",
                "properties": [
                    "a": ["$ref": "#/$defs/A"],
                    "c": ["anyOf": [["$ref": "#/$defs/Choice"], ["type": "integer"]]],
                ],
                "$defs": [
                    "A": [
                        "type": "object",
                        "properties": ["child": ["$ref": "#/$defs/Choice"]],
                    ],
                    "Choice": ["anyOf": [["$ref": "#/$defs/A"], ["type": "string"]]],
                ],
            ])
            let guardedA = try #require(objectDeclaring("child", in: validGuarded))
            #expect(guardedA["properties"]?.objectValue?["child"] == ["$ref": "#/$defs/Choice"])

            // Positive control 2: `$defs`-array-guarded recursive choice (`Tree -> BranchList -> Tree`)
            // in both branch orders, plus array-guarded mutual recursion (`A -> B(array) -> C -> A`)
            // and inline array-guarded alias (`Choice -> array -> Alias -> Choice`).
            for branches in [
                [["$ref": "#/$defs/BranchList"], ["type": "string"]] as [Value],
                [["type": "string"], ["$ref": "#/$defs/BranchList"]] as [Value],
            ] {
                let arrayDefRecursive = try converted([
                    "type": "object",
                    "properties": ["tree": ["$ref": "#/$defs/Tree"]],
                    "$defs": [
                        "Tree": ["anyOf": .array(branches)],
                        "BranchList": ["type": "array", "items": ["$ref": "#/$defs/Tree"]],
                    ],
                ])
                #expect(property("tree", of: arrayDefRecursive) == ["$ref": "#/$defs/Tree"])
            }

            let arrayMutualRecursive = try converted([
                "type": "object",
                "properties": ["a": ["$ref": "#/$defs/A"]],
                "$defs": [
                    "A": ["anyOf": [["$ref": "#/$defs/B"], ["type": "string"]]],
                    "B": ["type": "array", "items": ["$ref": "#/$defs/C"]],
                    "C": ["anyOf": [["$ref": "#/$defs/A"], ["type": "integer"]]],
                ],
            ])
            #expect(property("a", of: arrayMutualRecursive) == ["$ref": "#/$defs/A"])

            let arrayAliasGuarded = try converted([
                "type": "object",
                "properties": [
                    "x": ["$ref": "#/$defs/Choice"],
                    "y": ["anyOf": [["$ref": "#/$defs/Choice"], ["type": "integer"]]],
                ],
                "$defs": [
                    "Choice": ["anyOf": [guardArray("#/$defs/Alias"), ["type": "string"]]],
                    "Alias": ["$ref": "#/$defs/Choice"],
                ],
            ])
            #expect(property("x", of: arrayAliasGuarded) == ["$ref": "#/$defs/Choice"])
        }

        @Test("Named reference reuse respects rewritten and redirected choice branches", .timeLimit(.minutes(2)))
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func namedReferenceReuseAcrossChoiceBranches() throws {
            // Direct JSON Pointer `$ref` to a merged leaf choice (both non-root and root) does not
            // replace the merged choice with an earlier unmerged `namedReferences` entry.
            let pointerToMergedNonRoot = try converted([
                "type": "object",
                "properties": [
                    "a": ["$ref": "#/properties/b/anyOf/0"],
                    "b": [
                        "type": "object",
                        "properties": ["shared": ["type": "string"]],
                        "required": ["shared"],
                        "anyOf": [
                            ["type": "object", "properties": ["x": ["type": "integer"]], "required": ["x"]],
                            ["type": "object", "properties": ["y": ["type": "boolean"]], "required": ["y"]],
                        ],
                    ],
                ],
                "x-order": ["a", "b"],
            ])
            let nonRootPtrDefs = try #require(pointerToMergedNonRoot.objectValue?["$defs"]?.objectValue)
            expectWire(
                try #require(nonRootPtrDefs["t.b.0"]),
                matches: [
                    "properties": ["shared": ["type": "string"], "x": ["type": "integer"]],
                    "required": ["shared", "x"],
                ])

            let pointerToMergedRoot = try converted([
                "type": "object",
                "properties": ["shared": ["type": "string"]],
                "required": ["shared"],
                "anyOf": [
                    [
                        "type": "object",
                        "properties": ["other": ["$ref": "#/anyOf/1"]],
                        "required": ["other"],
                    ],
                    [
                        "type": "object",
                        "properties": ["y": ["type": "integer"]],
                        "required": ["y"],
                    ],
                ],
            ])
            let rootPtrDefs = try #require(pointerToMergedRoot.objectValue?["$defs"]?.objectValue)
            expectWire(
                try #require(rootPtrDefs["t.1"]),
                matches: [
                    "properties": ["shared": ["type": "string"], "y": ["type": "integer"]],
                    "required": ["shared", "y"],
                ])

            // Descendant inline properties under an inline root choice still reuse `namedReferences`,
            // so a 600-property object referenced by a sibling branch stays well within maxNodes.
            var sharedProps: [String: Value] = [:]
            for i in 0..<600 { sharedProps["p\(i)"] = ["type": "string"] }
            let siblingSharedRef: Value = [
                "type": "object",
                "anyOf": [
                    ["type": "object", "properties": ["a": ["$ref": "#/anyOf/1/properties/shared"]]],
                    [
                        "type": "object",
                        "properties": ["shared": ["type": "object", "properties": .object(sharedProps)]],
                    ],
                ],
            ]
            _ = try GenerationSchema(jsonSchema: siblingSharedRef, name: "t")

            // A redirected `$ref` choice branch whose document node also carries a shadowed
            // `properties.shared` does not reuse a `namedReferences` entry registered from that
            // shadowed document pointer.
            let redirectedCollision = try converted([
                "type": "object",
                "anyOf": [
                    [
                        "type": "object",
                        "properties": ["other": ["$ref": "#/anyOf/1/properties/shared"]],
                    ],
                    [
                        "$ref": "#/$defs/RealBranch",
                        "properties": [
                            "shared": ["type": "object", "properties": ["shadowed": ["type": "integer"]]]
                        ],
                    ],
                ],
                "$defs": [
                    "RealBranch": [
                        "type": "object",
                        "properties": [
                            "shared": ["type": "object", "properties": ["real": ["type": "string"]]]
                        ],
                    ]
                ],
            ])
            let collisionDefs = try #require(redirectedCollision.objectValue?["$defs"]?.objectValue)
            let branch1Props = try #require(collisionDefs["t.1"]?.objectValue?["properties"]?.objectValue)
            let branch1SharedRef = try #require(branch1Props["shared"]?.objectValue?["$ref"]?.stringValue)
            let branch1SharedName = String(branch1SharedRef.dropFirst("#/$defs/".count))
            expectWire(
                try #require(collisionDefs[branch1SharedName]),
                matches: ["properties": ["real": ["type": "string"]]])

            // A leaf choice whose document `properties` is a JSON array overwritten by a non-empty
            // ObjectBase stays detached so base-injected key `"0"` does not collide with RFC 6901
            // array index 0 in `namedReferences`.
            let nonObjectPropsCollision = try converted([
                "type": "object",
                "properties": ["0": ["type": "string"]],
                "anyOf": [
                    ["type": "object", "properties": ["other": ["$ref": "#/anyOf/1/properties/0"]]],
                    [
                        "type": "object",
                        "properties": [["type": "object", "properties": ["z": ["type": "integer"]]]],
                    ],
                ],
            ])
            let nonObjCollisionDefs = try #require(nonObjectPropsCollision.objectValue?["$defs"]?.objectValue)
            expectWire(
                try #require(nonObjCollisionDefs["t.1"]),
                matches: ["properties": ["0": ["type": "string"]]])

            // Non-root counterparts exercising `!base.isEmpty` detachment guards (`branchReuse`
            // for `resolved.redirected` and `leafReuse` for non-object `properties`) in `convertChoiceBranch`.
            let nonRootRedirectedCollision = try converted([
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["outer": ["type": "string"]],
                        "anyOf": [
                            [
                                "type": "object",
                                "properties": ["other": ["$ref": "#/properties/p/anyOf/1/properties/shared"]],
                            ],
                            [
                                "$ref": "#/$defs/RealBranch",
                                "properties": [
                                    "shared": ["type": "object", "properties": ["shadowed": ["type": "integer"]]]
                                ],
                            ],
                        ],
                    ]
                ],
                "$defs": [
                    "RealBranch": [
                        "type": "object",
                        "properties": [
                            "shared": ["type": "object", "properties": ["real": ["type": "string"]]]
                        ],
                    ]
                ],
            ])
            let nonRootRedirDefs = try #require(nonRootRedirectedCollision.objectValue?["$defs"]?.objectValue)
            let nonRootBranch1Props = try #require(nonRootRedirDefs["t.p.1"]?.objectValue?["properties"]?.objectValue)
            let nonRootSharedRef = try #require(nonRootBranch1Props["shared"]?.objectValue?["$ref"]?.stringValue)
            let nonRootSharedName = String(nonRootSharedRef.dropFirst("#/$defs/".count))
            expectWire(
                try #require(nonRootRedirDefs[nonRootSharedName]),
                matches: ["properties": ["real": ["type": "string"]]])

            let nonRootNonObjectPropsCollision = try converted([
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["0": ["type": "string"]],
                        "anyOf": [
                            [
                                "type": "object",
                                "properties": ["other": ["$ref": "#/properties/p/anyOf/1/properties/0"]],
                            ],
                            [
                                "type": "object",
                                "properties": [["type": "object", "properties": ["z": ["type": "integer"]]]],
                            ],
                        ],
                    ]
                ],
            ])
            let nonRootNonObjDefs = try #require(nonRootNonObjectPropsCollision.objectValue?["$defs"]?.objectValue)
            expectWire(
                try #require(nonRootNonObjDefs["t.p.1"]),
                matches: ["properties": ["0": ["type": "string"]]])

            // Scoped root `detachedPointers` does not leak into a later `$ref` conversion of
            // `#/$defs/Root` when the root itself is `{"$ref": "#/$defs/Root"}`.
            var rootNestedProps: [String: Value] = [:]
            for i in 0..<350 { rootNestedProps["n\(i)"] = ["type": "string"] }
            let refRootDetachScope: Value = [
                "$ref": "#/$defs/Root",
                "$defs": [
                    "Root": [
                        "type": "object",
                        "anyOf": [
                            [
                                "allOf": [
                                    [
                                        "type": "object",
                                        "properties": [
                                            "nested": ["type": "object", "properties": .object(rootNestedProps)]
                                        ],
                                    ]
                                ]
                            ],
                            [
                                "type": "object",
                                "properties": [
                                    "first": ["$ref": "#/$defs/Root/anyOf/0/allOf/0/properties/nested"],
                                    "again": ["$ref": "#/$defs/Root"],
                                ],
                                "x-order": ["first", "again"],
                            ],
                        ],
                    ]
                ],
            ]
            _ = try GenerationSchema(jsonSchema: refRootDetachScope, name: "t")

            // Untouched non-object branch inside a nested non-root choice with sibling properties
            // still reuses `namedReferences`, keeping a 600-property multi-type branch within maxNodes.
            let nonObjectFallbackReuse = try converted([
                "type": "object",
                "properties": [
                    "first": ["$ref": "#/properties/outer/anyOf/1/anyOf/0"],
                    "outer": [
                        "properties": ["shared": ["type": "string"]],
                        "anyOf": [
                            ["type": "object", "properties": ["a": ["type": "string"]]],
                            [
                                "properties": ["inner": ["type": "string"]],
                                "anyOf": [
                                    ["type": ["object", "string"], "properties": .object(sharedProps)],
                                    ["type": "object", "properties": ["b": ["type": "integer"]]],
                                ],
                            ],
                        ],
                    ],
                ],
                "x-order": ["first", "outer"],
            ])
            let fallbackProps = try #require(nonObjectFallbackReuse.objectValue?["properties"]?.objectValue)
            let firstRef = try #require(fallbackProps["first"]?.objectValue?["$ref"])
            let fallbackDefs = try #require(nonObjectFallbackReuse.objectValue?["$defs"]?.objectValue)
            let nestedAnyOf = try #require(fallbackDefs["t.outer.1"]?.objectValue?["anyOf"]?.arrayValue)
            #expect(nestedAnyOf.contains { $0.objectValue?["$ref"] == firstRef })

            // Untouched inline root choice branch still reuses `namedReferences` when a peer
            // branch references `#/anyOf/1` directly (600 properties stays well within maxNodes).
            let untouchedPeerRootRef: Value = [
                "type": "object",
                "anyOf": [
                    ["type": "object", "properties": ["peer": ["$ref": "#/anyOf/1"]]],
                    ["type": "object", "properties": .object(sharedProps)],
                ],
            ]
            _ = try GenerationSchema(jsonSchema: untouchedPeerRootRef, name: "t")

            // `.disallowed` stays monotonic on inline descendants of a redirected root choice even
            // when the descendant is rewritten (e.g. via root sibling properties).
            let nestedRedirectedCollision = try converted([
                "type": "object",
                "properties": ["shared": ["type": "string"]],
                "anyOf": [
                    [
                        "type": "object",
                        "properties": ["other": ["$ref": "#/anyOf/1/anyOf/0/properties/nested"]],
                    ],
                    [
                        "$ref": "#/$defs/RealNestedChoice",
                        "anyOf": [
                            [
                                "type": "object",
                                "properties": [
                                    "nested": ["type": "object", "properties": ["shadowed": ["type": "integer"]]]
                                ],
                            ]
                        ],
                    ],
                ],
                "$defs": [
                    "RealNestedChoice": [
                        "type": "object",
                        "anyOf": [
                            [
                                "type": "object",
                                "properties": [
                                    "nested": ["type": "object", "properties": ["real": ["type": "string"]]]
                                ],
                            ]
                        ],
                    ]
                ],
            ])
            let nestedCollisionDefs = try #require(nestedRedirectedCollision.objectValue?["$defs"]?.objectValue)
            let realNestedProps = try #require(nestedCollisionDefs["t.1"]?.objectValue?["properties"]?.objectValue)
            let realNestedRef = try #require(realNestedProps["nested"]?.objectValue?["$ref"]?.stringValue)
            let realNestedName = String(realNestedRef.dropFirst("#/$defs/".count))
            expectWire(
                try #require(nestedCollisionDefs[realNestedName]),
                matches: ["properties": ["real": ["type": "string"]]])

            // An intermediate root choice whose descendant leaf was normalized (`additionalProperties: false`)
            // is marked rewritten so a peer `$ref` to `#/anyOf/1` does not leak non-root `anyJSON` to the root.
            let intermediateRewrittenRoot = try converted([
                "type": "object",
                "anyOf": [
                    ["type": "object", "properties": ["other": ["$ref": "#/anyOf/1"]]],
                    [
                        "type": "object",
                        "anyOf": [
                            ["type": "object"],
                            ["type": "object", "properties": ["b": ["type": "integer"]]],
                        ],
                    ],
                ],
            ])
            #expect(rootChoicesAreObjects(intermediateRewrittenRoot))

            // Even when an intermediate root choice `/anyOf/1` is marked rewritten because its sibling
            // leaf `/anyOf/1/anyOf/1` was normalized (`additionalProperties: false`), an untouched
            // 600-property child `/anyOf/1/anyOf/0` still reuses `namedReferences` for peer `$ref`s.
            let untouchedNestedChildUnderRewrittenIntermediate = try converted([
                "type": "object",
                "anyOf": [
                    ["type": "object", "properties": ["peer": ["$ref": "#/anyOf/1/anyOf/0"]]],
                    [
                        "type": "object",
                        "anyOf": [
                            ["type": "object", "properties": .object(sharedProps)],
                            ["type": "object"],
                        ],
                    ],
                ],
            ])
            #expect(rootChoicesAreObjects(untouchedNestedChildUnderRewrittenIntermediate))
            let nestedReuseDefs = try #require(
                untouchedNestedChildUnderRewrittenIntermediate.objectValue?["$defs"]?.objectValue)
            let peer0Props = try #require(nestedReuseDefs["t.0"]?.objectValue?["properties"]?.objectValue)
            let peerRef = try #require(peer0Props["peer"]?.objectValue?["$ref"])
            let nestedChoice1 = try #require(nestedReuseDefs["t.1"]?.objectValue?["anyOf"]?.arrayValue)
            #expect(nestedChoice1.contains { $0.objectValue?["$ref"] == peerRef })

            // Recursive `x-order`-only `$defs` single-choice wrapper around a `$ref` object is
            // recognized as named by `isNamed` and deduplicated via `namedReferences`.
            let recursiveOrderOnly = try converted([
                "type": "object",
                "properties": [
                    "first": ["$ref": "#/$defs/OrderWrapper"],
                    "second": ["$ref": "#/$defs/OrderWrapper"],
                ],
                "$defs": [
                    "OrderWrapper": [
                        "x-order": ["next", "val"],
                        "anyOf": [
                            ["$ref": "#/$defs/OrderNode"],
                            ["type": "null"],
                        ],
                    ],
                    "OrderNode": [
                        "type": "object",
                        "properties": [
                            "val": ["type": "string"],
                            "next": ["$ref": "#/$defs/OrderWrapper"],
                        ],
                    ],
                ],
            ])
            let orderWrapperDefs = try #require(recursiveOrderOnly.objectValue?["$defs"]?.objectValue)
            expectWire(try #require(orderWrapperDefs["OrderWrapper"]), matches: ["x-order": ["next", "val"]])

            // `shallowNullable` unwraps single-element `allOf` before inspecting choices/type so
            // recursive named definitions reserve the same nullability that `convert()` produces.
            let allOfShadowedNullable = try converted([
                "type": "object",
                "properties": ["root": ["$ref": "#/$defs/Node"]],
                "$defs": [
                    "Node": [
                        "allOf": [
                            [
                                "type": "object",
                                "properties": ["next": ["$ref": "#/$defs/Node"]],
                                "required": ["next"],
                            ]
                        ],
                        "type": ["object", "null"],
                    ]
                ],
            ])
            let shadowedNodeDef = try #require(allOfShadowedNullable.objectValue?["$defs"]?.objectValue?["Node"])
            #expect(shadowedNodeDef.objectValue?["required"] == ["next"])

            let allOfInnerNullable = try converted([
                "type": "object",
                "properties": ["root": ["$ref": "#/$defs/Node"]],
                "$defs": [
                    "Node": [
                        "allOf": [
                            [
                                "type": ["object", "null"],
                                "properties": ["next": ["$ref": "#/$defs/Node"]],
                                "required": ["next"],
                            ]
                        ]
                    ]
                ],
            ])
            let innerNodeDef = try #require(allOfInnerNullable.objectValue?["$defs"]?.objectValue?["Node"])
            let innerRequired = innerNodeDef.objectValue?["required"]?.arrayValue ?? []
            #expect(innerRequired.isEmpty)

            // `shallowNullable` honors `anyOf`/`oneOf` keyword precedence over shadowed
            // nullable `oneOf` and `type` lists when reserving recursive named definitions.
            let anyOfShadowsNullable = try converted([
                "type": "object",
                "properties": ["root": ["$ref": "#/$defs/Node"]],
                "$defs": [
                    "Node": [
                        "anyOf": [
                            [
                                "type": "object",
                                "properties": ["next": ["$ref": "#/$defs/Node"]],
                                "required": ["next"],
                            ],
                            [
                                "type": "object",
                                "properties": ["leaf": ["type": "string"]],
                            ],
                        ],
                        "oneOf": [["type": "string"], ["type": "null"]],
                        "type": ["object", "null"],
                    ]
                ],
            ])
            let anyOfNextBranch = try #require(objectDeclaring("next", in: anyOfShadowsNullable))
            #expect(anyOfNextBranch["required"] == ["next"])

            let oneOfShadowsNullableType = try converted([
                "type": "object",
                "properties": ["root": ["$ref": "#/$defs/Node"]],
                "$defs": [
                    "Node": [
                        "oneOf": [
                            [
                                "type": "object",
                                "properties": ["next": ["$ref": "#/$defs/Node"]],
                                "required": ["next"],
                            ],
                            [
                                "type": "object",
                                "properties": ["leaf": ["type": "string"]],
                            ],
                        ],
                        "type": ["object", "null"],
                    ]
                ],
            ])
            let oneOfNextBranch = try #require(objectDeclaring("next", in: oneOfShadowsNullableType))
            #expect(oneOfNextBranch["required"] == ["next"])

            // `shallowNullable` unwraps single-non-null-branch `anyOf`/`oneOf` wrappers so a
            // recursive named `$defs/Node` reserves `nullable: true` matching `convert()`.
            for choiceKeyword in ["anyOf", "oneOf"] {
                let singleChoiceNullable = try converted([
                    "type": "object",
                    "properties": ["root": ["$ref": "#/$defs/Node"]],
                    "$defs": [
                        "Node": [
                            choiceKeyword: [
                                [
                                    "type": ["object", "null"],
                                    "properties": ["next": ["$ref": "#/$defs/Node"]],
                                    "required": ["next"],
                                ]
                            ]
                        ]
                    ],
                ])
                let singleChoiceNodeDef = try #require(
                    singleChoiceNullable.objectValue?["$defs"]?.objectValue?["Node"])
                let singleChoiceRequired = singleChoiceNodeDef.objectValue?["required"]?.arrayValue ?? []
                #expect(singleChoiceRequired.isEmpty)

                // Multi-branch choices with a nullable branch propagate `nullable: true` in both
                // `choice()` and `classifyNamedTarget`, making both `root` and recursive `next`
                // optional; a non-nullable multi-branch control keeps both required.
                let multiBranchFirstNullable = try converted([
                    "type": "object",
                    "properties": ["root": ["$ref": "#/$defs/Node"]],
                    "required": ["root"],
                    "$defs": [
                        "Node": [
                            choiceKeyword: [
                                [
                                    "type": ["object", "null"],
                                    "properties": ["next": ["$ref": "#/$defs/Node"]],
                                    "required": ["next"],
                                ],
                                [
                                    "type": "object",
                                ],
                            ]
                        ]
                    ],
                ])
                let multiBranchFirstRootReq = multiBranchFirstNullable.objectValue?["required"]?.arrayValue ?? []
                #expect(multiBranchFirstRootReq.isEmpty)
                let multiBranchNext = try #require(objectDeclaring("next", in: multiBranchFirstNullable))
                let multiBranchNextReq = multiBranchNext["required"]?.arrayValue ?? []
                #expect(multiBranchNextReq.isEmpty)

                let multiBranchNonNull = try converted([
                    "type": "object",
                    "properties": ["root": ["$ref": "#/$defs/Node"]],
                    "required": ["root"],
                    "$defs": [
                        "Node": [
                            choiceKeyword: [
                                [
                                    "type": "object",
                                    "properties": ["next": ["$ref": "#/$defs/Node"]],
                                    "required": ["next"],
                                ],
                                [
                                    "type": "object",
                                ],
                            ]
                        ]
                    ],
                ])
                #expect(multiBranchNonNull.objectValue?["required"] == ["root"])
                let multiBranchNonNullNext = try #require(objectDeclaring("next", in: multiBranchNonNull))
                #expect(multiBranchNonNullNext["required"] == ["next"])

                // Multi-branch choices with a trailing explicit `null` option after >= 2 non-null
                // branches convert with `nullable: true`; `shallowNullable` must scan past the
                // second non-null branch to observe the trailing `isNull` option.
                let multiBranchTrailingNull = try converted([
                    "type": "object",
                    "properties": ["root": ["$ref": "#/$defs/Node"]],
                    "required": ["root"],
                    "$defs": [
                        "Node": [
                            choiceKeyword: [
                                [
                                    "type": "object",
                                    "properties": ["next": ["$ref": "#/$defs/Node"]],
                                    "required": ["next"],
                                ],
                                ["type": "string"],
                                ["type": "null"],
                            ]
                        ]
                    ],
                ])
                let trailingNullRootRequired = multiBranchTrailingNull.objectValue?["required"]?.arrayValue ?? []
                #expect(trailingNullRootRequired.isEmpty)
                let trailingNullNext = try #require(objectDeclaring("next", in: multiBranchTrailingNull))
                #expect(trailingNullNext["properties"]?.objectValue?["next"] == ["$ref": "#/$defs/Node"])
                let trailingNullNextRequired = trailingNullNext["required"]?.arrayValue ?? []
                #expect(trailingNullNextRequired.isEmpty)

                // `shallowNullable` follows local `$ref` hops inside single-branch choices that
                // carry sibling `properties`, `required`, or `x-order` (mirroring `isNamed`), so
                // recursive `$defs/Node` reserves `nullable: true` without double-charging budgets.
                let nearLimitTypes: [Value] =
                    Array(repeating: .string("object"), count: JSONSchemaConverter.maxKeywordListEntries - 3)
                    + [.string("null")]
                let refBodies: [Value] = [
                    ["type": ["object", "null"]],
                    ["anyOf": [["type": "object"], ["type": "null"]]],
                    ["allOf": [["type": ["object", "null"]]]],
                    ["type": .array(nearLimitTypes)],
                ]
                for body in refBodies {
                    let refSiblingNullable = try converted([
                        "type": "object",
                        "properties": ["root": ["$ref": "#/$defs/Node"]],
                        "required": ["root"],
                        "$defs": [
                            "NullableBody": body,
                            "Node": [
                                "properties": ["next": ["$ref": "#/$defs/Node"]],
                                "required": ["next"],
                                choiceKeyword: [["$ref": "#/$defs/NullableBody"]],
                            ],
                        ],
                    ])
                    let refRootRequired = refSiblingNullable.objectValue?["required"]?.arrayValue ?? []
                    #expect(refRootRequired.isEmpty)
                    let refNodeDef = try #require(
                        refSiblingNullable.objectValue?["$defs"]?.objectValue?["Node"])
                    #expect(refNodeDef.objectValue?["properties"]?.objectValue?["next"] == ["$ref": "#/$defs/Node"])
                    let refNodeRequired = refNodeDef.objectValue?["required"]?.arrayValue ?? []
                    #expect(refNodeRequired.isEmpty)
                }

                // Single-hop and 2-hop sibling-only wrappers (`properties`-only, `required`-only,
                // and `x-order`-only) each individually bind `nextHas*` and `inheritedHas*`
                // propagation in `shallowNullable`.
                let siblingOnlyCases: [(wrapper: [String: Value], leaf: Value)] = [
                    (
                        ["properties": ["next": ["$ref": "#/$defs/Node"]], choiceKeyword: [["$ref": "#/$defs/Leaf"]]],
                        ["type": ["object", "null"], "required": ["next"]]
                    ),
                    (
                        ["required": ["next"], choiceKeyword: [["$ref": "#/$defs/Leaf"]]],
                        [
                            "type": ["object", "null"],
                            "properties": ["next": ["$ref": "#/$defs/Node"]],
                        ]
                    ),
                    (
                        ["x-order": ["next"], choiceKeyword: [["$ref": "#/$defs/Leaf"]]],
                        [
                            "type": ["object", "null"],
                            "properties": ["next": ["$ref": "#/$defs/Node"]],
                            "required": ["next"],
                        ]
                    ),
                    (
                        ["properties": ["next": ["$ref": "#/$defs/Node"]], choiceKeyword: [["$ref": "#/$defs/Mid"]]],
                        ["type": ["object", "null"], "required": ["next"]]
                    ),
                    (
                        ["required": ["next"], choiceKeyword: [["$ref": "#/$defs/Mid"]]],
                        [
                            "type": ["object", "null"],
                            "properties": ["next": ["$ref": "#/$defs/Node"]],
                        ]
                    ),
                    (
                        ["x-order": ["next"], choiceKeyword: [["$ref": "#/$defs/Mid"]]],
                        [
                            "type": ["object", "null"],
                            "properties": ["next": ["$ref": "#/$defs/Node"]],
                            "required": ["next"],
                        ]
                    ),
                ]
                for testCase in siblingOnlyCases {
                    let siblingOnlyDoc: Value = [
                        "type": "object",
                        "properties": ["root": ["$ref": "#/$defs/Node"]],
                        "required": ["root"],
                        "$defs": [
                            "Leaf": testCase.leaf,
                            "Mid": [choiceKeyword: [["$ref": "#/$defs/Leaf"]]],
                            "Node": .object(testCase.wrapper),
                        ],
                    ]
                    let siblingOnlyConverted = try converted(siblingOnlyDoc)
                    let siblingOnlyRootRequired = siblingOnlyConverted.objectValue?["required"]?.arrayValue ?? []
                    #expect(siblingOnlyRootRequired.isEmpty)
                    let siblingOnlyNode = try #require(
                        siblingOnlyConverted.objectValue?["$defs"]?.objectValue?["Node"])
                    #expect(
                        siblingOnlyNode.objectValue?["properties"]?.objectValue?["next"] == ["$ref": "#/$defs/Node"])
                    let siblingOnlyRequired = siblingOnlyNode.objectValue?["required"]?.arrayValue ?? []
                    #expect(siblingOnlyRequired.isEmpty)
                }

                // When `resolveObjectChoiceBranch` returns `.notObject` for an inline multi-type
                // branch (`["object", "string", "null"]`), `shallowNullable` falls through to
                // inspect `only.schema` directly instead of returning `false`.
                let notObjectFallthrough = try converted([
                    "type": "object",
                    "properties": ["root": ["$ref": "#/$defs/Node"]],
                    "required": ["root"],
                    "$defs": [
                        "Node": [
                            "properties": ["extra": ["type": "string"]],
                            choiceKeyword: [
                                [
                                    "type": ["object", "string", "null"],
                                    "properties": ["next": ["$ref": "#/$defs/Node"]],
                                    "required": ["next"],
                                ]
                            ],
                        ]
                    ],
                ])
                let notObjectRootRequired = notObjectFallthrough.objectValue?["required"]?.arrayValue ?? []
                #expect(notObjectRootRequired.isEmpty)
                let notObjectNext = try #require(objectDeclaring("next", in: notObjectFallthrough))
                #expect(notObjectNext["properties"]?.objectValue?["next"] == ["$ref": "#/$defs/Node"])
                let notObjectNextRequired = notObjectNext["required"]?.arrayValue ?? []
                #expect(notObjectNextRequired.isEmpty)

                // Outer nullable single-branch choice propagates `inheritedNullable` across:
                // (a) inner non-nullable single-branch choice without sibling properties,
                // (b) inner non-nullable multi-branch choice, and
                // (c) inner non-nullable multi-type `["object", "string"]`; plus a leading `null`
                // before the 2nd non-null branch binds `sawNull` in multi-branch choices.
                let propagatedNullableTargets: [Value] = [
                    [
                        choiceKeyword: [
                            [
                                choiceKeyword: [
                                    [
                                        "type": "object",
                                        "properties": ["next": ["$ref": "#/$defs/Node"]],
                                        "required": ["next"],
                                    ]
                                ]
                            ],
                            ["type": "null"],
                        ]
                    ],
                    [
                        choiceKeyword: [
                            [
                                choiceKeyword: [
                                    [
                                        "type": "object",
                                        "properties": ["next": ["$ref": "#/$defs/Node"]],
                                        "required": ["next"],
                                    ],
                                    ["type": "string"],
                                ]
                            ],
                            ["type": "null"],
                        ]
                    ],
                    [
                        choiceKeyword: [
                            ["type": "null"],
                            [
                                "type": "object",
                                "properties": ["next": ["$ref": "#/$defs/Node"]],
                                "required": ["next"],
                            ],
                            ["type": "string"],
                        ]
                    ],
                    [
                        choiceKeyword: [
                            [
                                "type": ["object", "string"],
                                "properties": ["next": ["$ref": "#/$defs/Node"]],
                                "required": ["next"],
                            ],
                            ["type": "null"],
                        ]
                    ],
                ]
                for target in propagatedNullableTargets {
                    let propagated = try converted([
                        "type": "object",
                        "properties": ["root": ["$ref": "#/$defs/Node"]],
                        "required": ["root"],
                        "$defs": ["Node": target],
                    ])
                    let propagatedRootReq = propagated.objectValue?["required"]?.arrayValue ?? []
                    #expect(propagatedRootReq.isEmpty)
                    let propagatedNext = try #require(objectDeclaring("next", in: propagated))
                    #expect(propagatedNext["properties"]?.objectValue?["next"] == ["$ref": "#/$defs/Node"])
                    let propagatedNextReq = propagatedNext["required"]?.arrayValue ?? []
                    #expect(propagatedNextReq.isEmpty)
                }
            }

            // `classifyNamedTarget` / `isNamed` handles nullable string enums as named+nullable
            // and null-only enums as unnamed.
            var nullableEnumConverter = JSONSchemaConverter(
                document: [
                    "$defs": [
                        "NullableStatus": ["enum": ["open", .null]],
                        "NullOnlyEnum": ["enum": [.null]],
                    ]
                ],
                rootName: "t")
            #expect(
                try nullableEnumConverter.isNamed(
                    ["enum": ["open", .null]], initialPointer: "/$defs/NullableStatus"))
            #expect(try !nullableEnumConverter.isNamed(["enum": [.null]], initialPointer: "/$defs/NullOnlyEnum"))
            let nullableEnumDoc = try converted([
                "type": "object",
                "properties": ["status": ["$ref": "#/$defs/NullableStatus"]],
                "required": ["status"],
                "$defs": ["NullableStatus": ["enum": ["open", .null]]],
            ])
            let nullableEnumRootReq = nullableEnumDoc.objectValue?["required"]?.arrayValue ?? []
            #expect(nullableEnumRootReq.isEmpty)
        }

        @Test("ObjectBase property-union overflow and choice merging handle edge cases", .timeLimit(.minutes(2)))
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func objectBasePropertyMergingAndChoiceEdgeCases() throws {
            // Single-side property overflow on root and non-root choices fails fast.
            var manyProps: [String: Value] = [:]
            for i in 0..<2_000 { manyProps["p\(i)"] = ["type": "string"] }
            let emptyNestedChoiceDAG: Value = [
                "type": "object",
                "properties": .object(manyProps),
                "anyOf": .array(Array(repeating: ["$ref": "#/$defs/EmptyNested"], count: 1_024)),
                "$defs": ["EmptyNested": ["properties": ["x": ["type": "string"]], "anyOf": []]],
            ]
            let emptyNestedError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: emptyNestedChoiceDAG, name: "t")
            }
            #expect(emptyNestedError?.reason == .tooLarge)

            let nonRootManyChoices: Value = [
                "type": "object",
                "properties": ["p": ["$ref": "#/$defs/BigUnion"]],
                "$defs": [
                    "Leaf": ["type": "object", "properties": ["x": ["type": "string"]]],
                    "BigUnion": [
                        "type": "object",
                        "properties": .object(manyProps),
                        "anyOf": .array(Array(repeating: ["$ref": "#/$defs/Leaf"], count: 2_000)),
                    ],
                ],
            ]
            let nonRootBigError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: nonRootManyChoices, name: "t")
            }
            #expect(nonRootBigError?.reason == .tooLarge)

            // Non-root `anyOf` without oversized sibling `properties` containing > maxNodes
            // non-null options followed by `maxNodes + 1` trailing nulls: `choice()`'s early exit
            // stops scanning before reaching the trailing nulls, throwing `.tooLarge` at index 1,023
            // (without the early `break`, scanning would reach the nulls and fail at index 3,024).
            let nonRootChoiceOnlyOverflow: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "anyOf": .array(
                            Array(repeating: Value.object(["type": "string"]), count: 2_000)
                                + Array(
                                    repeating: Value.object(["type": "null"]),
                                    count: JSONSchemaConverter.maxNodes + 1))
                    ]
                ],
            ]
            let nonRootChoiceOnlyError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: nonRootChoiceOnlyOverflow, name: "t")
            }
            #expect(nonRootChoiceOnlyError?.reason == .tooLarge)
            #expect(nonRootChoiceOnlyError?.pointer == "/properties/p/anyOf/1023")

            // Combined property-union overflow where both sides are <= maxNodes (600 + 600 = 1,200):
            // exercises `applyLeafObjectBase`, `ObjectBase.merged`, and `unwrapNonNullBranch`.
            var baseProps: [String: Value] = [:]
            var branchProps: [String: Value] = [:]
            for i in 0..<600 {
                baseProps["a\(i)"] = ["type": "string"]
                branchProps["b\(i)"] = ["type": "string"]
            }
            let rootLeafUnion: Value = [
                "type": "object",
                "properties": .object(baseProps),
                "anyOf": [["type": "object", "properties": .object(branchProps)]],
            ]
            let rootLeafError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: rootLeafUnion, name: "t")
            }
            #expect(rootLeafError?.reason == .tooLarge)

            let rootNestedUnion: Value = [
                "type": "object",
                "properties": .object(baseProps),
                "anyOf": [
                    [
                        "type": "object",
                        "properties": .object(branchProps),
                        "anyOf": [["type": "object", "properties": ["leaf": ["type": "string"]]]],
                    ]
                ],
            ]
            let rootNestedError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: rootNestedUnion, name: "t")
            }
            #expect(rootNestedError?.reason == .tooLarge)

            let nonRootLeafUnion: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": .object(baseProps),
                        "anyOf": [["type": "object", "properties": .object(branchProps)]],
                    ]
                ],
            ]
            let nonRootUnionError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: nonRootLeafUnion, name: "t")
            }
            #expect(nonRootUnionError?.reason == .tooLarge)
            #expect(nonRootUnionError?.pointer == "/properties/p/anyOf/0")

            // Redirected `$ref` property-union overflows in `mergeObjectBase` and `applyLeafObjectBase`
            // and redirected non-budget errors in `convert`/`typed`/`array`/`enumeration` report
            // canonical target document pointers.
            var overMaxProps: [String: Value] = [:]
            for i in 0..<(JSONSchemaConverter.maxNodes + 1) { overMaxProps["m\(i)"] = ["type": "string"] }
            let redirectedMergeUnionError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["a": ["type": "string"]],
                        "anyOf": [["$ref": "#/$defs/UnionMid"]],
                        "$defs": [
                            "UnionMid": [
                                "type": "object",
                                "properties": .object(overMaxProps),
                                "anyOf": [["type": "object", "properties": ["b": ["type": "string"]]]],
                            ]
                        ],
                    ], name: "t")
            }
            #expect(redirectedMergeUnionError?.reason == .tooLarge)
            #expect(redirectedMergeUnionError?.pointer == "/$defs/UnionMid")

            let redirectedLeafUnionError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": .object(baseProps),
                        "anyOf": [["$ref": "#/$defs/UnionLeaf"]],
                        "$defs": [
                            "UnionLeaf": ["type": "object", "properties": .object(branchProps)]
                        ],
                    ], name: "t")
            }
            #expect(redirectedLeafUnionError?.reason == .tooLarge)
            #expect(redirectedLeafUnionError?.pointer == "/$defs/UnionLeaf")

            let redirectedNonBudgetCases: [(leafProp: Value, expectedReason: GenerationSchema.JSONSchemaError.Reason, expectedPointer: String)] = [
                (["type": "integer", "minimum": 5, "maximum": 1], .invalidBounds, "/$defs/Bad/properties/x"),
                (["type": "array", "minItems": 3, "maxItems": 1], .invalidBounds, "/$defs/Bad/properties/x"),
                (["enum": []], .invalidSchema, "/$defs/Bad/properties/x/enum"),
                (["anyOf": []], .invalidSchema, "/$defs/Bad/properties/x/anyOf"),
                (["oneOf": "bad"], .invalidSchema, "/$defs/Bad/properties/x/oneOf"),
                (["anyOf": [["type": "null"]]], .unsupportedKeyword, "/$defs/Bad/properties/x"),
                (false, .unsupportedKeyword, "/$defs/Bad/properties/x"),
                (["allOf": [["type": "string"], ["minLength": 1]]], .unsupportedKeyword, "/$defs/Bad/properties/x/allOf"),
            ]
            for (leafProp, expectedReason, expectedPointer) in redirectedNonBudgetCases {
                let err = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(
                        jsonSchema: [
                            "type": "object",
                            "anyOf": [["$ref": "#/$defs/Bad"]],
                            "$defs": ["Bad": ["type": "object", "properties": ["x": leafProp]]],
                        ], name: "t")
                }
                #expect(err?.reason == expectedReason)
                #expect(err?.pointer == expectedPointer)
            }

            // Two-layer empty-leaf `backfillRequiredNulls` overflow (600 outer + 600 intermediate
            // properties, empty leaf) directly binds `ObjectBase.mergedProperties`'s multi-layer cap.
            var nullableBaseProps = baseProps
            nullableBaseProps["a0"] = ["type": ["string", "null"]]
            let twoLayerEmptyLeafBackfill: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": .object(nullableBaseProps),
                        "required": ["a0"],
                        "anyOf": [
                            [
                                "properties": .object(branchProps),
                                "anyOf": [["type": "object"], ["type": "null"]],
                            ],
                            ["type": "null"],
                        ],
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": [:]], schema: twoLayerEmptyLeafBackfill)
                    == ["p": [:]])

            // In backfill, `unwrapNonNullBranch` returns nil on combined property-union overflow
            // without backfilling the required nullable `a0`, whereas a sub-limit union backfills it.
            let backfillUnionOverflow: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": .object(nullableBaseProps),
                        "required": ["a0"],
                        "anyOf": [
                            ["type": "object", "properties": .object(branchProps)],
                            ["type": "null"],
                        ],
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": [:]], schema: backfillUnionOverflow)
                    == ["p": [:]])

            let backfillUnionControl: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["a0": ["type": ["string", "null"]]],
                        "required": ["a0"],
                        "anyOf": [
                            ["type": "object", "properties": ["b0": ["type": "string"]]],
                            ["type": "null"],
                        ],
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": [:]], schema: backfillUnionControl)
                    == ["p": ["a0": .null]])

            // `unwrapNonNullBranch` must not merge sibling properties/required into an un-unwrapped
            // `allOf` branch returned by `resolveObjectChoiceBranch`.
            let backfillAllOfBranch: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["a0": ["type": ["string", "null"]]],
                        "required": ["a0"],
                        "anyOf": [
                            ["allOf": [["type": "string"], ["minLength": 1]]],
                            ["type": "null"],
                        ],
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": [:]], schema: backfillAllOfBranch)
                    == ["p": [:]])

            // Nested single-choice wrappers with outer/intermediate `required` targeting a leaf
            // nullable property preserve `required` all the way to the leaf during backfill.
            let nestedSingleChoiceBackfill: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "required": ["inner"],
                        "anyOf": [
                            [
                                "oneOf": [
                                    ["type": "object", "properties": ["inner": ["type": ["string", "null"]]]],
                                    ["type": "null"],
                                ]
                            ],
                            ["type": "null"],
                        ],
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": [:]], schema: nestedSingleChoiceBackfill)
                    == ["p": ["inner": .null]])

            // `x-order`-only root and non-root choice wrappers propagate ordering to leaves
            // without coercing untyped non-root empty branches.
            let orderOnlyRoot = try converted([
                "type": "object",
                "x-order": ["b", "a"],
                "anyOf": [
                    ["type": "object", "properties": ["a": ["type": "string"], "b": ["type": "integer"]]],
                    ["type": "object", "properties": ["a": ["type": "boolean"], "b": ["type": "string"]]],
                ],
            ])
            let orderOnlyRootDefs = try #require(orderOnlyRoot.objectValue?["$defs"]?.objectValue)
            expectWire(try #require(orderOnlyRootDefs["t.0"]), matches: ["x-order": ["b", "a"]])
            expectWire(try #require(orderOnlyRootDefs["t.1"]), matches: ["x-order": ["b", "a"]])

            let orderOnlyNonRoot = try converted([
                "type": "object",
                "properties": [
                    "p": [
                        "x-order": ["b", "a"],
                        "anyOf": [
                            ["type": "object", "properties": ["a": ["type": "string"], "b": ["type": "integer"]]],
                            ["type": "object", "properties": ["a": ["type": "boolean"], "b": ["type": "string"]]],
                            ["additionalProperties": false],
                            [:],
                        ],
                    ]
                ],
            ])
            let orderOnlyNonRootDefs = try #require(orderOnlyNonRoot.objectValue?["$defs"]?.objectValue)
            expectWire(try #require(orderOnlyNonRootDefs["t.p.0"]), matches: ["x-order": ["b", "a"]])
            expectWire(try #require(orderOnlyNonRootDefs["t.p.1"]), matches: ["x-order": ["b", "a"]])
            let orderOnlyChoices = try #require(orderOnlyNonRootDefs["t.p"]?.objectValue?["anyOf"]?.arrayValue)
            #expect(orderOnlyChoices.count == 4)
            #expect(orderOnlyChoices[2] == ["$ref": "#/$defs/GeneratedContent"])
            #expect(orderOnlyChoices[3] == ["$ref": "#/$defs/GeneratedContent"])
            let orderOnlyUntypedSingle: Value = [
                "x-order": ["a"],
                "anyOf": [["additionalProperties": false]],
            ]
            var orderOnlyUntypedConverter = JSONSchemaConverter(
                document: ["$defs": ["T": orderOnlyUntypedSingle]], rootName: "t")
            #expect(try !orderOnlyUntypedConverter.isNamed(orderOnlyUntypedSingle, initialPointer: "/$defs/T"))

            // Positive: non-root `anyOf` with sibling properties mixing an object branch and a
            // non-object (`string`) branch falls back cleanly for the non-object branch.
            let mixedNonRoot = try converted([
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["shared": ["type": "string"]],
                        "required": ["shared"],
                        "anyOf": [
                            ["type": "object", "properties": ["x": ["type": "integer"]], "required": ["x"]],
                            ["type": "string"],
                        ],
                    ]
                ],
            ])
            let mixedDefs = try #require(mixedNonRoot.objectValue?["$defs"]?.objectValue)
            expectWire(
                try #require(mixedDefs["t.p.0"]),
                matches: [
                    "properties": ["shared": ["type": "string"], "x": ["type": "integer"]],
                    "required": ["shared", "x"],
                ])
            let mixedChoice = try #require(mixedDefs["t.p"]?.objectValue?["anyOf"]?.arrayValue)
            #expect(mixedChoice.contains(.object(["type": "string"])))

            // Positive: three-level nested root choice accumulates multi-layer `required` and
            // inherits/overrides `x-order`.
            let threeLevelRoot = try converted([
                "type": "object",
                "properties": ["r": ["type": "string"]],
                "required": ["r"],
                "x-order": ["b", "m", "r"],
                "anyOf": [
                    [
                        "type": "object",
                        "properties": ["m": ["type": "integer"]],
                        "required": ["m"],
                        "oneOf": [
                            ["type": "object", "properties": ["b": ["type": "boolean"]], "required": ["b"]],
                            [
                                "type": "object",
                                "properties": ["c": ["type": "string"]],
                                "required": ["c"],
                                "x-order": ["r", "c", "m"],
                            ],
                        ],
                    ]
                ],
            ])
            let threeDefs = try #require(threeLevelRoot.objectValue?["$defs"]?.objectValue)
            let branchWithInheritedOrder = try #require(threeDefs["t.0"])
            expectWire(
                branchWithInheritedOrder,
                matches: [
                    "required": ["b", "m", "r"],
                    "x-order": ["b", "m", "r"],
                ])
            let branchWithOverriddenOrder = try #require(threeDefs["t.1"])
            expectWire(
                branchWithOverriddenOrder,
                matches: ["x-order": ["r", "c", "m"]])
            #expect(
                Set(branchWithOverriddenOrder.objectValue?["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
                    == ["r", "c", "m"])

            // Intermediate choice `x-order` override with duplicate keys (first-seen rank wins),
            // empty `[]` clearing ancestor ordering, and non-array `"x-order"` clearing ancestor ordering.
            let intermediateOrderCases = try converted([
                "type": "object",
                "properties": ["r": ["type": "string"]],
                "x-order": ["r", "m", "b"],
                "anyOf": [
                    [
                        "type": "object",
                        "properties": ["m": ["type": "integer"]],
                        "x-order": ["b", "r", "b", "m"],
                        "oneOf": [["type": "object", "properties": ["b": ["type": "boolean"]]]],
                    ],
                    [
                        "type": "object",
                        "properties": ["m": ["type": "integer"]],
                        "x-order": [],
                        "oneOf": [["type": "object", "properties": ["b": ["type": "boolean"]]]],
                    ],
                    [
                        "type": "object",
                        "properties": ["m": ["type": "integer"]],
                        "x-order": "bad",
                        "oneOf": [["type": "object", "properties": ["b": ["type": "boolean"]]]],
                    ],
                ],
            ])
            let interOrderDefs = try #require(intermediateOrderCases.objectValue?["$defs"]?.objectValue)
            expectWire(try #require(interOrderDefs["t.0"]), matches: ["x-order": ["b", "r", "m"]])
            expectWire(try #require(interOrderDefs["t.1"]), matches: ["x-order": ["b", "m", "r"]])
            expectWire(try #require(interOrderDefs["t.2"]), matches: ["x-order": ["b", "m", "r"]])

            // Layered `ObjectBase.propertyLayers`: intermediate merges append in O(1) without
            // materializing or cloning ancestor property dictionaries on branches ending in non-object
            // leaves (600 + 600 = 1,200 > maxNodes across layers succeeds when discarded at a string
            // leaf, whereas eager `ObjectBase.merged` would immediately throw `.tooLarge`), and later
            // layers override earlier ones at materialized leaves.
            var largeBaseProps: [String: Value] = [:]
            var midLayerProps: [String: Value] = [:]
            for i in 0..<600 {
                largeBaseProps["k\(i)"] = ["type": "string"]
                midLayerProps["m\(i)"] = ["type": "string"]
            }
            var chainBaseDefs: [String: Value] = [:]
            for level in 0..<30 {
                let next: Value = level == 29
                    ? ["type": "string"]
                    : ["$ref": .string("#/$defs/Step\(level + 1)")]
                let stepProps: [String: Value] = level == 0 ? midLayerProps : ["s\(level)": ["type": "string"]]
                chainBaseDefs["Step\(level)"] = [
                    "properties": .object(stepProps),
                    "anyOf": [next],
                ]
            }
            let nonObjectDiscardSchema: [String: Value] = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": .object(largeBaseProps),
                        "anyOf": .array(
                            Array(repeating: Value.object(["$ref": "#/$defs/Step0"]), count: 25)
                                + [Value.object(["type": "integer"])]),
                    ]
                ],
                "$defs": .object(chainBaseDefs),
            ]
            var nonObjectDiscardConverter = JSONSchemaConverter(
                document: .object(nonObjectDiscardSchema), rootName: "t")
            _ = try nonObjectDiscardConverter.convertRoot()

            let layeredOverride = try converted([
                "type": "object",
                "properties": ["x": ["type": "integer"], "outer": ["type": "string"]],
                "anyOf": [
                    [
                        "type": "object",
                        "properties": ["x": ["type": "string"], "mid": ["type": "boolean"]],
                        "oneOf": [
                            ["type": "object", "properties": ["x": ["type": "boolean"]]],
                            ["type": "object", "properties": ["leaf": ["type": "integer"]]],
                        ],
                    ]
                ],
            ])
            let layeredDefs = try #require(layeredOverride.objectValue?["$defs"]?.objectValue)
            expectWire(
                try #require(layeredDefs["t.0"]),
                matches: ["properties": ["x": ["type": "boolean"], "outer": ["type": "string"], "mid": ["type": "boolean"]]])
            expectWire(
                try #require(layeredDefs["t.1"]),
                matches: [
                    "properties": [
                        "x": ["type": "string"], "outer": ["type": "string"],
                        "mid": ["type": "boolean"], "leaf": ["type": "integer"],
                    ]
                ])
        }

        @Test("Root choices reject empty, non-array, and null-only lists with exact pointers")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func rootChoiceEmptyAndNullOnlyRejections() throws {
            let emptyRoot = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: ["type": "object", "anyOf": []], name: "t")
            }
            #expect(emptyRoot?.reason == .invalidSchema)
            #expect(emptyRoot?.pointer == "/anyOf")

            let nonArrayRoot = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: ["type": "object", "oneOf": "bad"], name: "t")
            }
            #expect(nonArrayRoot?.reason == .invalidSchema)
            #expect(nonArrayRoot?.pointer == "/oneOf")

            let nullOnlyRoot = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: ["type": "object", "anyOf": [["type": "null"]]], name: "t")
            }
            #expect(nullOnlyRoot?.reason == .unsupportedKeyword)
            #expect(nullOnlyRoot?.pointer == "")

            let nestedEmpty = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: ["type": "object", "anyOf": [["type": "object", "oneOf": []]]], name: "t")
            }
            #expect(nestedEmpty?.reason == .invalidSchema)
            #expect(nestedEmpty?.pointer == "/anyOf/0/oneOf")

            let nestedNullOnly = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: ["type": "object", "anyOf": [["type": "object", "oneOf": [["type": "null"]]]]],
                    name: "t")
            }
            #expect(nestedNullOnly?.reason == .unsupportedKeyword)
            #expect(nestedNullOnly?.pointer == "/anyOf/0")

            let allOfTrueSoleRoot = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: ["type": "object", "anyOf": [["allOf": [true]]]],
                    name: "t")
            }
            #expect(allOfTrueSoleRoot?.reason == .invalidRoot)
            #expect(allOfTrueSoleRoot?.pointer == "/anyOf/0")

            let allOfTrueMixedRoot = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [
                            ["type": "object", "properties": ["a": ["type": "string"]]],
                            ["allOf": [true]],
                        ],
                    ],
                    name: "t")
            }
            #expect(allOfTrueMixedRoot?.reason == .invalidRoot)
            #expect(allOfTrueMixedRoot?.pointer == "/anyOf/1")

            let nestedAllOfTrueRoot = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: ["type": "object", "anyOf": [["allOf": [["allOf": [true]]]]]],
                    name: "t")
            }
            #expect(nestedAllOfTrueRoot?.reason == .invalidRoot)
            #expect(nestedAllOfTrueRoot?.pointer == "/anyOf/0")

            let refAllOfTrueRoot = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/AnyAllOf"]],
                        "$defs": ["AnyAllOf": ["allOf": [true]]],
                    ],
                    name: "t")
            }
            #expect(refAllOfTrueRoot?.reason == .invalidRoot)
            #expect(refAllOfTrueRoot?.pointer == "/anyOf/0")

            // Malformed or `[false]` `allOf` branches still preserve their specific conversion errors.
            let allOfFalseRoot = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: ["type": "object", "anyOf": [["allOf": [false]]]],
                    name: "t")
            }
            #expect(allOfFalseRoot?.reason == .unsupportedKeyword)

            let allOfInvalidRoot = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: ["type": "object", "anyOf": [["allOf": [123]]]],
                    name: "t")
            }
            #expect(allOfInvalidRoot?.reason == .invalidSchema)

            // Sibling keywords (`anyOf`, `patternProperties`, `enum`, `items`, `type`, and
            // oversized `required`/`type`) must not mask malformed or unsupported `allOf` errors
            // in `resolveObjectChoiceBranch`, `rootObjectChoices`, `convertChoiceBranch`, or `isNamed`.
            let oversizedSiblingReq = (0...(JSONSchemaConverter.maxKeywordListEntries)).map { Value.string("r\($0)") }
            let oversizedSiblingTypes = Array(
                repeating: Value.string("string"), count: JSONSchemaConverter.maxKeywordListEntries + 1)
            var maxRootSiblingProps: [String: Value] = [:]
            for i in 0..<JSONSchemaConverter.maxNodes {
                maxRootSiblingProps["r\(i)"] = ["type": "string"]
            }
            var nonRootLayerAProps: [String: Value] = [:]
            var nonRootLayerBProps: [String: Value] = [:]
            for i in 0..<600 {
                nonRootLayerAProps["a\(i)"] = ["type": "string"]
                nonRootLayerBProps["b\(i)"] = ["type": "string"]
            }
            let allOfPrecedenceCases: [(doc: Value, expectedReason: GenerationSchema.JSONSchemaError.Reason, expectedPointer: String)] = [
                (
                    ["type": "object", "anyOf": [["allOf": [false], "anyOf": [["type": "string"]]]]],
                    .unsupportedKeyword,
                    "/anyOf/0/allOf/0"
                ),
                (
                    ["type": "object", "anyOf": [["allOf": [false], "type": "string"]]],
                    .unsupportedKeyword,
                    "/anyOf/0/allOf/0"
                ),
                (
                    ["type": "object", "anyOf": [["allOf": [], "enum": ["a"]]]],
                    .invalidSchema,
                    "/anyOf/0/allOf"
                ),
                (
                    ["type": "object", "anyOf": [["allOf": [], "items": ["type": "string"]]]],
                    .invalidSchema,
                    "/anyOf/0/allOf"
                ),
                (
                    ["type": "object", "anyOf": [["allOf": [], "type": .array(oversizedSiblingTypes)]]],
                    .invalidSchema,
                    "/anyOf/0/allOf"
                ),
                (
                    ["type": "object", "anyOf": [["allOf": [], "patternProperties": ["^a": ["type": "string"]]]]],
                    .invalidSchema,
                    "/anyOf/0/allOf"
                ),
                (
                    [
                        "type": "object",
                        "properties": .object(maxRootSiblingProps),
                        "anyOf": [["allOf": []]],
                    ],
                    .invalidSchema,
                    "/anyOf/0/allOf"
                ),
                (
                    [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/BadAllOf"]],
                        "$defs": ["BadAllOf": ["allOf": []]],
                    ],
                    .invalidSchema,
                    "/$defs/BadAllOf/allOf"
                ),
                (
                    ["type": "object", "anyOf": [["allOf": [["allOf": []]]]]],
                    .invalidSchema,
                    "/anyOf/0/allOf/0/allOf"
                ),
                (
                    [
                        "type": "object",
                        "anyOf": [
                            [
                                "allOf": [["type": "string"], ["minLength": 1]],
                                "required": .array(oversizedSiblingReq),
                            ]
                        ],
                    ],
                    .unsupportedKeyword,
                    "/anyOf/0/allOf"
                ),
                (
                    [
                        "type": "object",
                        "properties": [
                            "p": [
                                "properties": .object(nonRootLayerAProps),
                                "anyOf": [
                                    [
                                        "properties": .object(nonRootLayerBProps),
                                        "anyOf": [["allOf": []]],
                                    ]
                                ],
                            ]
                        ],
                    ],
                    .invalidSchema,
                    "/properties/p/anyOf/0/anyOf/0/allOf"
                ),
                (
                    [
                        "type": "object",
                        "properties": [
                            "p": [
                                "properties": ["base": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/BadAllOf"]],
                            ]
                        ],
                        "$defs": ["BadAllOf": ["allOf": []]],
                    ],
                    .invalidSchema,
                    "/$defs/BadAllOf/allOf"
                ),
                (
                    [
                        "type": "object",
                        "properties": [
                            "p": [
                                "properties": ["base": ["type": "string"]],
                                "anyOf": [
                                    [
                                        "allOf": [["type": "string"], ["minLength": 1]],
                                        "required": .array(oversizedSiblingReq),
                                        "type": .array(oversizedSiblingTypes),
                                        "anyOf": [["type": "string"]],
                                    ]
                                ],
                            ]
                        ],
                    ],
                    .unsupportedKeyword,
                    "/properties/p/anyOf/0/allOf"
                ),
                (
                    [
                        "type": "object",
                        "properties": ["p": ["$ref": "#/$defs/AllOfOverType"]],
                        "$defs": [
                            "AllOfOverType": [
                                "properties": ["base": ["type": "string"]],
                                "anyOf": [
                                    [
                                        "allOf": [],
                                        "type": .array(oversizedSiblingTypes),
                                    ]
                                ],
                            ]
                        ],
                    ],
                    .invalidSchema,
                    "/$defs/AllOfOverType/anyOf/0/allOf"
                ),
            ]
            for (doc, expectedReason, expectedPointer) in allOfPrecedenceCases {
                let err = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(jsonSchema: doc, name: "t")
                }
                #expect(err?.reason == expectedReason)
                #expect(err?.pointer == expectedPointer)
            }

            // Redirected `$ref` root-choice errors report canonical target document pointers.
            let redirectedRootChoiceCases: [(doc: Value, expectedReason: GenerationSchema.JSONSchemaError.Reason, expectedPointer: String)] = [
                (
                    [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/Map"]],
                        "$defs": ["Map": ["type": "object", "patternProperties": ["^a": ["type": "string"]]]],
                    ],
                    .invalidRoot,
                    "/$defs/Map/patternProperties"
                ),
                (
                    [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/EmptyChoice"]],
                        "$defs": ["EmptyChoice": ["anyOf": []]],
                    ],
                    .invalidSchema,
                    "/$defs/EmptyChoice/anyOf"
                ),
                (
                    [
                        "type": "object",
                        "anyOf": [["$ref": "#/$defs/NullOnly"]],
                        "$defs": ["NullOnly": ["anyOf": [["type": "null"]]]],
                    ],
                    .unsupportedKeyword,
                    "/$defs/NullOnly"
                ),
            ]
            for (doc, expectedReason, expectedPointer) in redirectedRootChoiceCases {
                let err = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(jsonSchema: doc, name: "t")
                }
                #expect(err?.reason == expectedReason)
                #expect(err?.pointer == expectedPointer)
            }
        }

        @Test("Root choices exceeding maxDepth throw tooDeep with canonical pointers")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func rootChoiceMaxDepthReportsCanonicalPointer() throws {
            for keyword in ["anyOf", "oneOf"] {
                // Place a non-object leaf (`string`) past `maxDepth` so deleting the `rootObjectChoices`
                // depth guard would throw `.invalidRoot` instead of `.tooDeep`.
                var inlineDeep: Value = ["type": "string"]
                for _ in 0...(JSONSchemaConverter.maxDepth + 1) {
                    inlineDeep = [keyword: [inlineDeep]]
                }
                let inlineErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(jsonSchema: inlineDeep, name: "t")
                }
                #expect(inlineErr?.reason == .tooDeep)
                #expect(
                    inlineErr?.pointer
                        == String(repeating: "/\(keyword)/0", count: JSONSchemaConverter.maxDepth + 1))

                var refDefs: [String: Value] = [:]
                for level in 0...JSONSchemaConverter.maxDepth {
                    let next: Value =
                        level == JSONSchemaConverter.maxDepth
                        ? [keyword: [["type": "string"]]]
                        : [keyword: [["$ref": .string("#/$defs/L\(level + 1)")]]]
                    refDefs["L\(level)"] = next
                }
                let refDeep: Value = [
                    "type": "object",
                    keyword: [["$ref": "#/$defs/L0"]],
                    "$defs": .object(refDefs),
                ]
                let refErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(jsonSchema: refDeep, name: "t")
                }
                #expect(refErr?.reason == .tooDeep)
                #expect(refErr?.pointer == "/$defs/L\(JSONSchemaConverter.maxDepth)")

                // Exact `depth == maxDepth` boundary: `rootObjectChoices` accepts depth 32 and
                // rejects the non-object leaf with `.invalidRoot` rather than `.tooDeep` (binding `<=`).
                var boundaryDefs: [String: Value] = [:]
                for level in 0..<JSONSchemaConverter.maxDepth {
                    let next: Value =
                        level == JSONSchemaConverter.maxDepth - 1
                        ? [keyword: [["type": "string"]]]
                        : [keyword: [["$ref": .string("#/$defs/L\(level + 1)")]]]
                    boundaryDefs["L\(level)"] = next
                }
                let boundaryDoc: Value = [
                    "type": "object",
                    keyword: [["$ref": "#/$defs/L0"]],
                    "$defs": .object(boundaryDefs),
                ]
                let boundaryErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(jsonSchema: boundaryDoc, name: "t")
                }
                #expect(boundaryErr?.reason == .invalidRoot)
            }
        }

        @Test("RFC 6901 array index parsing enforces canonical non-negative indices")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func rfc6901ArrayIndexCanonicalization() throws {
            let elements = Array(repeating: Value.object(["type": "string"]), count: 11)
            for valid in ["#/$defs/Arr/0", "#/$defs/Arr/10"] {
                let validPointer: Value = [
                    "type": "object",
                    "properties": ["x": ["$ref": .string(valid)]],
                    "$defs": ["Arr": .array(elements)],
                ]
                #expect(try converted(validPointer).objectValue?["type"] == "object")
            }
            for nonCanonical in [
                "#/$defs/Arr/00",
                "#/$defs/Arr/01",
                "#/$defs/Arr/+0",
                "#/$defs/Arr/-0",
                "#/$defs/Arr/-",
                "#/$defs/Arr/-1",
                "#/$defs/Arr/",
                "#/$defs/Arr/1a",
                "#/$defs/Arr/99999999999999999999999999999",
            ] {
                let badPointer: Value = [
                    "type": "object",
                    "properties": ["x": ["$ref": .string(nonCanonical)]],
                    "$defs": ["Arr": .array(elements)],
                ]
                let refError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(jsonSchema: badPointer, name: "t")
                }
                #expect(refError?.reason == .invalidReference)
            }

            // RFC 6901 §4 unescaping (`~1` before `~0` so `~01` decodes to `~1`), trailing empty
            // object-key segment, and `escaped(_:)` fast path for `~` and `/` in error pointers.
            let escapedRefsSchema = try converted([
                "type": "object",
                "properties": [
                    "tilde": ["$ref": "#/$defs/a~0b"],
                    "slash": ["$ref": "#/$defs/a~1b"],
                    "tildeOne": ["$ref": "#/$defs/~01"],
                    "emptyKey": ["$ref": "#/$defs/Obj/"],
                ],
                "$defs": [
                    "a~b": ["type": "string"],
                    "a/b": ["type": "integer"],
                    "~1": ["type": "boolean"],
                    "/": ["type": "number"],
                    "Obj": ["": ["type": "string"]],
                ],
            ])
            let escapedProps = try #require(escapedRefsSchema.objectValue?["properties"]?.objectValue)
            #expect(escapedProps["tilde"] == ["type": "string"])
            #expect(escapedProps["slash"] == ["type": "integer"])
            #expect(escapedProps["tildeOne"] == ["type": "boolean"])
            #expect(escapedProps["emptyKey"] == ["type": "string"])

            let tildeError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: ["type": "object", "properties": ["a~b": false]], name: "t")
            }
            #expect(tildeError?.reason == .unsupportedKeyword)
            #expect(tildeError?.pointer == "/properties/a~0b")

            let tildeSlashError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: ["type": "object", "properties": ["a~b/c": false]], name: "t")
            }
            #expect(tildeSlashError?.reason == .unsupportedKeyword)
            #expect(tildeSlashError?.pointer == "/properties/a~0b~1c")

            // RFC 6901 keys starting with or following combining marks (e.g. U+0301) must split on
            // UTF-8 `/` and escape/unescape `~`/`/` literally rather than merging grapheme clusters.
            let combiningRefsSchema = try converted([
                "type": "object",
                "properties": [
                    "rawCombining": ["$ref": "#/$defs/\u{0301}"],
                    "pctCombining": ["$ref": "#/$defs/%CC%81"],
                    "rootRawCombining": ["$ref": "#/\u{0301}"],
                    "rootPctCombining": ["$ref": "#/%CC%81"],
                    "escapedSlashCombining": ["$ref": "#/$defs/~1\u{0301}"],
                    "escapedTildeCombining": ["$ref": "#/$defs/~0\u{0301}"],
                ],
                "\u{0301}": ["type": "integer"],
                "$defs": [
                    "\u{0301}": ["type": "string"],
                    "/\u{0301}": ["type": "boolean"],
                    "~\u{0301}": ["type": "number"],
                ],
            ])
            let combiningProps = try #require(combiningRefsSchema.objectValue?["properties"]?.objectValue)
            #expect(combiningProps["rawCombining"] == ["type": "string"])
            #expect(combiningProps["pctCombining"] == ["type": "string"])
            #expect(combiningProps["rootRawCombining"] == ["type": "integer"])
            #expect(combiningProps["rootPctCombining"] == ["type": "integer"])
            #expect(combiningProps["escapedSlashCombining"] == ["type": "boolean"])
            #expect(combiningProps["escapedTildeCombining"] == ["type": "number"])

            let combiningEscapeError = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: ["type": "object", "properties": ["~\u{0301}/\u{0301}": false]], name: "t")
            }
            #expect(combiningEscapeError?.reason == .unsupportedKeyword)
            #expect(combiningEscapeError?.pointer == "/properties/~0\u{0301}~1\u{0301}")
        }

        @Test("A choice that refers to itself through $ref throws instead of recursing without bound")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func selfReferencingChoice() throws {
            let direct: Value = [
                "type": "object",
                "properties": ["p": ["$ref": "#/$defs/X"]],
                "$defs": ["X": ["properties": ["a": ["type": "string"]], "anyOf": [["$ref": "#/$defs/X"]]]],
            ]
            let mutual: Value = [
                "type": "object",
                "properties": ["p": ["$ref": "#/$defs/X"]],
                "$defs": [
                    "X": ["properties": ["a": ["type": "string"]], "anyOf": [["$ref": "#/$defs/Y"]]],
                    "Y": ["properties": ["b": ["type": "string"]], "anyOf": [["$ref": "#/$defs/X"]]],
                ],
            ]
            for schema in [direct, mutual] {
                #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(jsonSchema: schema, name: "t")
                }
                // Backfill walks the same choices and stays bounded too.
                _ = JSONSchemaConverter.backfillRequiredNulls(in: ["p": ["a": "x"]], schema: schema)
            }
        }

        @Test("Sibling properties merge into a choice typed [object, null]")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func mergeIntoNullableObjectChoice() throws {
            let schema = try converted([
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["id": ["type": "string"]],
                        "required": ["id"],
                        "anyOf": [
                            ["type": ["object", "null"], "properties": ["a": ["type": "string"]]],
                            ["properties": ["b": ["type": "string"]]],
                        ],
                    ]
                ],
                "required": ["p"],
            ])
            let defs = try #require(schema.objectValue?["$defs"]?.objectValue)
            expectWire(try #require(defs["t.p.0"]), matches: ["required": ["id"]])
            expectWire(try #require(defs["t.p.1"]), matches: ["required": ["id"]])
            #expect(defs["t.p.0"]?.objectValue?["properties"]?.objectValue?["id"] == ["type": "string"])
        }

        @Test("Every choice of a root anyOf or oneOf must be an object; a single $ref choice is the root")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func rootChoices() throws {
            let mixed = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "anyOf": [["type": "string"], ["type": "object", "properties": ["a": ["type": "string"]]]],
                    ],
                    name: "t")
            }
            #expect(mixed?.pointer == "/anyOf/0")

            let single = try converted([
                "anyOf": [["$ref": "#/$defs/X"]],
                "$defs": [
                    "X": [
                        "type": "object",
                        "properties": ["x": ["type": "string"], "again": ["$ref": "#"]],
                        "required": ["x"],
                    ]
                ],
            ])
            #expect(single.objectValue?["type"] == "object")
            #expect(single.objectValue?["title"] == "t")
            #expect(property("x", of: single) == ["type": "string"])
            #expect(property("again", of: single) == ["$ref": "#"])
            #expect(single.objectValue?["required"] == ["x"])
        }

        /// Returns the first object subschema declaring `property` anywhere in `schema`,
        /// whether `GenerationSchema` hoisted it to `$defs` (macOS 27) or encoded it inline
        /// inside an `anyOf` branch (macOS 26 / iOS 26).
        private func objectDeclaring(_ property: String, in schema: Value) -> [String: Value]? {
            switch schema {
            case .object(let keywords):
                if keywords["properties"]?.objectValue?[property] != nil {
                    return keywords
                }
                for key in keywords.keys.sorted() {
                    if let value = keywords[key], let found = objectDeclaring(property, in: value) {
                        return found
                    }
                }
                return nil
            case .array(let items):
                for item in items {
                    if let found = objectDeclaring(property, in: item) {
                        return found
                    }
                }
                return nil
            default:
                return nil
            }
        }

        /// Whether every choice of a converted root is an object, inline or under `$defs`,
        /// following nested choices.
        private func rootChoicesAreObjects(_ schema: Value) -> Bool {
            let defs = schema.objectValue?["$defs"]?.objectValue ?? [:]
            func isObject(_ node: Value, depth: Int) -> Bool {
                guard depth < 16, let keywords = node.objectValue else { return false }
                if let ref = keywords["$ref"]?.stringValue {
                    guard ref.hasPrefix("#/$defs/"), let target = defs[String(ref.dropFirst("#/$defs/".count))] else {
                        return false
                    }
                    return isObject(target, depth: depth + 1)
                }
                if let choices = keywords["anyOf"]?.arrayValue {
                    return !choices.isEmpty && choices.allSatisfy { isObject($0, depth: depth + 1) }
                }
                return keywords["type"] == "object"
            }
            return isObject(schema, depth: 0)
        }

        @Test(
            "Root choices that are empty, type-less or nested convert to objects",
            arguments: [
                ["anyOf": [["type": "object"]]],
                ["anyOf": [["type": "object"], ["type": "object", "properties": ["a": ["type": "string"]]]]],
                ["anyOf": [["required": ["a"]], ["properties": ["b": ["type": "string"]]]]],
                ["type": "object", "anyOf": [["type": "object", "additionalProperties": true]]],
                [
                    "type": "object",
                    "anyOf": [["anyOf": [["$ref": "#/$defs/A"], ["$ref": "#/$defs/B"]]]],
                    "$defs": [
                        "A": ["type": "object", "properties": ["a": ["type": "string"]]],
                        "B": ["type": "object", "properties": ["b": ["type": "string"]]],
                    ],
                ],
            ] as [Value])
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func rootChoicesBecomeObjects(schema: Value) throws {
            let result = try converted(schema)
            #expect(rootChoicesAreObjects(result), "\(result)")
        }

        @Test("Sibling properties reach the choices of a nested root choice")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func nestedRootChoiceMerge() throws {
            let schema = try converted([
                "type": "object",
                "properties": ["id": ["type": "string"]],
                "required": ["id"],
                "anyOf": [
                    ["oneOf": [["properties": ["a": ["type": "string"]]], ["properties": ["b": ["type": "string"]]]]]
                ],
            ])
            #expect(rootChoicesAreObjects(schema), "\(schema)")
            let defs = try #require(schema.objectValue?["$defs"]?.objectValue)
            let branches = defs.values.filter { $0.objectValue?["properties"]?.objectValue?["id"] != nil }
            #expect(branches.count == 2)
            #expect(branches.allSatisfy { $0.objectValue?["required"]?.arrayValue?.contains("id") == true })
        }

        @Test(
            "Root choices that are maps, require properties, or nest a non-object throw with their pointer",
            arguments: [
                (["anyOf": [["type": "object", "additionalProperties": ["type": "string"]]]], "/anyOf/0/additionalProperties"),
                (["anyOf": [["type": "object", "patternProperties": ["^a": ["type": "string"]]]]], "/anyOf/0/patternProperties"),
                (["anyOf": [["type": "object", "minProperties": 1]]], "/anyOf/0/minProperties"),
                (["type": "object", "anyOf": [["anyOf": [["type": "string"]]]]], "/anyOf/0/anyOf/0"),
                (
                    ["oneOf": [["$ref": "#/$defs/P"]], "$defs": ["P": ["oneOf": [["type": "integer"]]]]],
                    "/oneOf/0/oneOf/0"
                ),
            ] as [(Value, String)])
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func rootChoiceRejections(schema: Value, pointer: String) throws {
            let error = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: schema, name: "t")
            }
            #expect(error?.pointer == pointer)
        }

        @Test("A root choice that refers to itself throws instead of recursing without bound")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func selfReferencingRootChoice() throws {
            #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(
                    jsonSchema: [
                        "anyOf": [["$ref": "#/$defs/X"]],
                        "$defs": ["X": ["properties": ["a": ["type": "string"]], "anyOf": [["$ref": "#/$defs/X"]]]],
                    ],
                    name: "t")
            }
        }

        @Test("Backfill follows a single-choice wrapper with sibling properties, and every nesting level")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func backfillWrapperAndDepth() throws {
            let wrapper: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["n": ["type": ["string", "null"]]],
                        "required": ["n"],
                        "anyOf": [["$ref": "#/$defs/A"], ["type": "null"]],
                    ]
                ],
                "$defs": ["A": ["type": "object", "properties": ["a": ["type": "string"]]]],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": ["a": "x"]], schema: wrapper)
                    == ["p": ["a": "x", "n": .null]])

            // 20 nested levels convert (one depth unit each), so backfill must reach the leaf too.
            var schema: Value = [
                "type": "object", "properties": ["v": ["type": ["string", "null"]]], "required": ["v"],
            ]
            var arguments: Value = [:]
            var expected: Value = ["v": .null]
            for _ in 0..<20 {
                schema = ["type": "object", "properties": ["c": schema], "required": ["c"]]
                arguments = ["c": arguments]
                expected = ["c": expected]
            }
            _ = try GenerationSchema(jsonSchema: schema, name: "t")
            let filled = JSONSchemaConverter.backfillRequiredNulls(
                in: try #require(arguments.objectValue), schema: schema)
            #expect(Value.object(filled) == expected)
        }

        @Test("Backfill nullability resolves exponential $ref DAGs and Tarjan SCC cycles in linear work")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func backfillNullabilityDAGAndSCC() {
            // 30-layer diamond `$ref` DAG (2^30 paths): resolves both nullable and non-nullable
            // leaves without exponential blowup or starving a trailing nullable sibling.
            func makeDiamondDAG(leaf: Value, keyword: String = "anyOf") -> Value {
                var defs: [String: Value] = ["L30": leaf]
                for i in (0..<30).reversed() {
                    let next = "#/$defs/L\(i + 1)"
                    defs["L\(i)"] = [keyword: [["$ref": .string(next)], ["$ref": .string(next)]]]
                }
                return [
                    "type": "object",
                    "properties": [
                        "a_dag": ["$ref": "#/$defs/L0"],
                        "z_after": ["type": ["string", "null"]],
                    ],
                    "required": ["a_dag", "z_after"],
                    "$defs": .object(defs),
                ]
            }

            let nullableDAG = makeDiamondDAG(leaf: ["type": ["string", "null"]])
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: nullableDAG)
                    == ["a_dag": .null, "z_after": .null])

            let nonNullDAG = makeDiamondDAG(leaf: ["type": "string"], keyword: "oneOf")
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: nonNullDAG)
                    == ["z_after": .null])

            // Mutual cycle SCCs must propagate nullability to every member regardless of entry order:
            // A -> [B, null], B -> [C], C -> [A, B].
            let mutualCycleDefs: Value = [
                "A": ["anyOf": [["$ref": "#/$defs/B"], ["type": "null"]]],
                "B": ["anyOf": [["$ref": "#/$defs/C"]]],
                "C": ["anyOf": [["$ref": "#/$defs/A"], ["$ref": "#/$defs/B"]]],
            ]
            let mutualCycle: Value = [
                "type": "object",
                "properties": [
                    "a": ["$ref": "#/$defs/A"],
                    "b": ["$ref": "#/$defs/B"],
                    "c": ["$ref": "#/$defs/C"],
                ],
                "required": ["a", "b", "c"],
                "$defs": mutualCycleDefs,
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: mutualCycle)
                    == ["a": .null, "b": .null, "c": .null])

            // Querying B before A (via key sorting "a_b" < "b_a") must also backfill all SCC members.
            let mutualCycleBFirst: Value = [
                "type": "object",
                "properties": [
                    "a_b": ["$ref": "#/$defs/B"],
                    "b_c": ["$ref": "#/$defs/C"],
                    "c_a": ["$ref": "#/$defs/A"],
                ],
                "required": ["a_b", "b_c", "c_a"],
                "$defs": mutualCycleDefs,
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: mutualCycleBFirst)
                    == ["a_b": .null, "b_c": .null, "c_a": .null])

            // Complete non-nullable clique K_8 (8! = 40,320 simple paths > maxSteps = 16,384):
            // Tarjan SCC resolves K_8 in O(V + E) so the trailing nullable sibling `z` is still filled.
            var k8Defs: [String: Value] = [:]
            let refs = (0..<8).map { Value.object(["$ref": .string("#/$defs/K\($0)")]) }
            for i in 0..<8 {
                k8Defs["K\(i)"] = ["anyOf": .array(refs)]
            }
            let k8Schema: Value = [
                "type": "object",
                "properties": [
                    "a_clique": ["$ref": "#/$defs/K0"],
                    "b_clique": ["$ref": "#/$defs/K5"],
                    "z_nullable": ["type": ["string", "null"]],
                ],
                "required": ["a_clique", "b_clique", "z_nullable"],
                "$defs": .object(k8Defs),
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: k8Schema)
                    == ["z_nullable": .null])

            // Pure `$ref` cycles, root `"#"`, and cycles through inline property pointers terminate cleanly.
            let selfCycles: Value = [
                "type": "object",
                "properties": [
                    "loop": ["$ref": "#/$defs/Loop"],
                    "rootRef": ["$ref": "#"],
                    "inlineLoop": ["anyOf": [["$ref": "#/properties/inlineLoop"]]],
                    "inlineNullableLoop": ["anyOf": [["anyOf": [["$ref": "#/properties/inlineNullableLoop"]]], ["type": "null"]]],
                ],
                "required": ["loop", "rootRef", "inlineLoop", "inlineNullableLoop"],
                "$defs": ["Loop": ["$ref": "#/$defs/Loop"]],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: selfCycles)
                    == ["inlineNullableLoop": .null])

            // Direct cyclic root `{"$ref": "#"}` leaves arguments untouched.
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["x": "ok"], schema: ["$ref": "#"])
                    == ["x": "ok"])
        }

        @Test("Backfill enforces step, keyword-list, property-union, and deep-nesting budgets")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func backfillBudgetsAndDeepNesting() {
            // Exact boundary (16,384 entries) succeeds for `type` and `enum`; `required` uses `maxPlanKeywordListEntries` (49,152).
            let exactTypes = Array(repeating: Value.string("string"), count: 16_383) + [.string("null")]
            let exactEnum = Array(repeating: Value.string("a"), count: 16_383) + [.null]
            let exactRequired = (0..<16_383).map { Value.string("missing_\($0)") } + [.string("ok")]
            let exactBoundarySchema: Value = [
                "type": "object",
                "properties": [
                    "t": ["type": .array(exactTypes)],
                    "e": ["enum": .array(exactEnum)],
                ],
                "required": ["t", "e"],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: exactBoundarySchema)
                    == ["e": .null])  // `requiredKeys` runs sorted (`"e"` before `"t"`); `"t"` exceeds the 16,384 cap

            let exactTypeOnly: Value = [
                "type": "object",
                "properties": ["t": ["type": .array(exactTypes)]],
                "required": ["t"],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: exactTypeOnly)
                    == ["t": .null])

            let exactRequiredOnly: Value = [
                "type": "object",
                "properties": ["ok": ["type": ["string", "null"]]],
                "required": .array(exactRequired),
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: exactRequiredOnly)
                    == ["ok": .null])

            // Oversized unvalidated lists fail closed without hanging.
            let hugeTypes = Array(repeating: Value.string("string"), count: 40_000) + [.string("null")]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: [:],
                    schema: [
                        "type": "object",
                        "properties": ["a": ["type": .array(hugeTypes)]],
                        "required": ["a"],
                    ]) == [:])

            let hugeRequired = Array(repeating: Value.string("missing"), count: 60_000) + [.string("a")]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: [:],
                    schema: [
                        "type": "object",
                        "properties": ["a": ["type": ["string", "null"]]],
                        "required": .array(hugeRequired),
                    ]) == [:])

            let hugeNullChoices = Array(repeating: Value.object(["type": "null"]), count: 40_000)
                + [.object(["type": "object", "properties": ["a": ["type": ["string", "null"]]], "required": ["a"]])]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: [:], schema: ["anyOf": .array(hugeNullChoices)]) == [:])

            // Deep inline `allOf` chain (200 levels >> maxDepth = 32) stays iterative and resolves
            // without depth-cutoff failures or stack overflow on constrained simulator stacks.
            var deepAllOf: Value = ["type": ["string", "null"]]
            for _ in 0..<200 {
                deepAllOf = ["allOf": [deepAllOf]]
            }
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: [:],
                    schema: [
                        "type": "object",
                        "properties": ["a": deepAllOf],
                        "required": ["a"],
                    ]) == ["a": .null])

            // Nullability step budget (16,384) stops an oversized 20,000-branch choice cleanly.
            let hugeChoice = Array(repeating: Value.object(["type": "string"]), count: 20_000)
                + [.object(["type": "null"])]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: [:],
                    schema: [
                        "type": "object",
                        "properties": ["a": ["anyOf": .array(hugeChoice)]],
                        "required": ["a"],
                    ]) == [:])

            // Property-union overflow (> maxNodes) fails closed while sub-limit merges backfill.
            var baseProps: [String: Value] = [:]
            var leafProps: [String: Value] = [:]
            for i in 0..<600 {
                baseProps["a\(i)"] = ["type": ["string", "null"]]
                leafProps["b\(i)"] = ["type": "string"]
            }
            let overflowSchema: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": .object(baseProps),
                        "required": ["a0"],
                        "anyOf": [["type": "object", "properties": .object(leafProps)]],
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": [:]], schema: overflowSchema)
                    == ["p": [:]])

            var halfBase: [String: Value] = [:]
            var halfLeaf: [String: Value] = [:]
            for i in 0..<500 {
                halfBase["a\(i)"] = ["type": ["string", "null"]]
                halfLeaf["b\(i)"] = ["type": "string"]
            }
            let subLimitSchema: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": .object(halfBase),
                        "required": ["a0"],
                        "anyOf": [["type": "object", "properties": .object(halfLeaf)]],
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": [:]], schema: subLimitSchema)
                    == ["p": ["a0": .null]])
        }

        @Test("Backfill matches convert() keyword precedence and multi-branch sibling-override rules")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func backfillPrecedenceAndMultiBranchOverrides() throws {
            // Keyword precedence in nullability: `$ref` > `allOf` > `anyOf` > `oneOf` > `enum` > `const` > `type`.
            let precedenceSchema: Value = [
                "type": "object",
                "properties": [
                    "refShadowsType": ["$ref": "#/$defs/Str", "type": ["string", "null"]],
                    "allOfShadowsType": ["allOf": [["type": "string"]], "type": ["string", "null"]],
                    "multiAllOfShadowsType": ["allOf": [["type": "string"], ["minLength": 1]], "type": ["string", "null"]],
                    "anyOfShadowsOneOfAndType": [
                        "anyOf": [["type": "string"]],
                        "oneOf": [["type": "null"]],
                        "type": ["string", "null"],
                    ],
                    "emptyAnyOfShadowsType": ["anyOf": [], "type": ["string", "null"]],
                    "enumShadowsType": ["enum": ["a", "b"], "type": ["string", "null"]],
                    "constShadowsType": ["const": "a", "type": ["string", "null"]],
                    "constNull": ["const": .null, "type": "string"],
                    "enumNull": ["enum": ["a", .null], "type": "string"],
                    "boolTrue": .bool(true),
                    "boolFalse": .bool(false),
                    "malformedType": ["type": ["null", 1]],
                ],
                "required": [
                    "refShadowsType", "allOfShadowsType", "multiAllOfShadowsType",
                    "anyOfShadowsOneOfAndType", "emptyAnyOfShadowsType",
                    "enumShadowsType", "constShadowsType",
                    "constNull", "enumNull", "boolTrue", "boolFalse", "malformedType",
                ],
                "$defs": ["Str": ["type": "string"]],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: precedenceSchema)
                    == ["constNull": .null, "enumNull": .null, "boolTrue": .null])

            // `const`/`enum` ignore sibling `properties`/`items`; `type: object` and typeless-with-properties
            // ignore sibling `items`; `type: ["object", "array"]` handles both.
            let containerPrecedence: Value = [
                "type": "object",
                "properties": [
                    "constObj": [
                        "const": "x",
                        "properties": ["n": ["type": ["string", "null"]]],
                        "required": ["n"],
                    ],
                    "enumArr": [
                        "enum": ["x"],
                        "items": [
                            "type": "object",
                            "properties": ["n": ["type": ["string", "null"]]],
                            "required": ["n"],
                        ],
                    ],
                    "objWithItems": [
                        "type": "object",
                        "items": [
                            "type": "object",
                            "properties": ["n": ["type": ["string", "null"]]],
                            "required": ["n"],
                        ],
                    ],
                    "typelessPropsWithItems": [
                        "properties": ["a": ["type": "string"]],
                        "items": [
                            "type": "object",
                            "properties": ["n": ["type": ["string", "null"]]],
                            "required": ["n"],
                        ],
                    ],
                    "dual": [
                        "type": ["object", "array"],
                        "properties": ["o": ["type": ["string", "null"]]],
                        "required": ["o"],
                        "items": [
                            "type": "object",
                            "properties": ["i": ["type": ["string", "null"]]],
                            "required": ["i"],
                        ],
                    ],
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: [
                        "constObj": [:],
                        "enumArr": [[:]],
                        "objWithItems": [[:]],
                        "typelessPropsWithItems": [[:]],
                        "dual": [[:]],
                    ],
                    schema: containerPrecedence)
                    == [
                        "constObj": [:],
                        "enumArr": [[:]],
                        "objWithItems": [[:]],
                        "typelessPropsWithItems": [[:]],
                        "dual": [["i": .null]],
                    ])
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["dual": [:]], schema: containerPrecedence)
                    == ["dual": ["o": .null]])

            // Multi-branch `anyOf`: outer sibling property overridden by EVERY object leaf is NOT backfilled.
            let allOverridden: Value = [
                "type": "object",
                "properties": ["shared": ["type": ["string", "null"]]],
                "required": ["shared"],
                "anyOf": [
                    ["type": "object", "properties": ["shared": ["type": "string"], "a": ["type": "integer"]]],
                    ["type": "object", "properties": ["shared": ["type": "string"], "b": ["type": "integer"]]],
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["a": 1], schema: allOverridden)
                    == ["a": 1])

            // Multi-branch `anyOf` with nested choices & cyclic `$ref`: only properties surviving
            // un-overridden across EVERY reachable object branch are retained and backfilled.
            let universalOverride: Value = [
                "type": "object",
                "properties": [
                    "overriddenInOne": ["type": ["string", "null"]],
                    "survivesAll": ["type": ["string", "null"]],
                ],
                "required": ["overriddenInOne", "survivesAll"],
                "anyOf": [
                    ["$ref": "#/$defs/Nested"],
                    ["type": "object", "properties": ["overriddenInOne": ["type": "string"]]],
                ],
                "$defs": [
                    "Nested": [
                        "properties": ["overriddenInOne": ["type": "string"]],
                        "anyOf": [
                            ["$ref": "#/$defs/Nested"],
                            ["type": "object", "properties": ["x": ["type": "integer"]]],
                        ],
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["x": 1], schema: universalOverride)
                    == ["x": 1, "survivesAll": .null])

            // Nested object/array sibling property overridden in one branch and surviving in another
            // must NOT corrupt the overriding branch with outer required-nullable keys.
            let nestedPartialOverride: Value = [
                "type": "object",
                "properties": [
                    "cfg": [
                        "type": "object",
                        "properties": ["a": ["type": ["string", "null"]]],
                        "required": ["a"],
                    ],
                    "shared": ["type": ["string", "null"]],
                ],
                "required": ["shared"],
                "anyOf": [
                    [
                        "type": "object",
                        "properties": [
                            "cfg": [
                                "type": "object",
                                "properties": ["b": ["type": "string"]],
                                "required": ["b"],
                                "additionalProperties": false,
                            ]
                        ],
                    ],
                    ["type": "object", "properties": ["other": ["type": "integer"]]],
                ],
            ]
            _ = try GenerationSchema(jsonSchema: nestedPartialOverride, name: "t")
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: ["cfg": ["b": "hello"]], schema: nestedPartialOverride)
                    == ["cfg": ["b": "hello"], "shared": .null])

            // Root object schemas with `enum` or `const` (and explicit `type: "object"` or
            // `["object"]`) still backfill at the root and via `"$ref": "#"`, while non-root
            // `$ref`s to the same `$defs` target obey subschema `enum`/`const` precedence.
            let rootConstSchema: Value = [
                "type": "object",
                "const": ["a": .null],
                "properties": [
                    "a": ["type": ["string", "null"]],
                    "self": ["$ref": "#"],
                ],
                "required": ["a"],
            ]
            _ = try GenerationSchema(jsonSchema: rootConstSchema, name: "t")
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["self": [:]], schema: rootConstSchema)
                    == ["a": .null, "self": ["a": .null]])

            let sharedRootConstDef: Value = [
                "$ref": "#/$defs/RootObj",
                "$defs": [
                    "RootObj": [
                        "type": ["object"],
                        "enum": [["a": .null]],
                        "properties": [
                            "a": ["type": ["string", "null"]],
                            "nested": ["$ref": "#/$defs/RootObj"],
                        ],
                        "required": ["a"],
                    ]
                ],
            ]
            _ = try GenerationSchema(jsonSchema: sharedRootConstDef, name: "t")
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["nested": [:]], schema: sharedRootConstDef)
                    == ["a": .null, "nested": [:]])

            // Nested choice wrapper whose sub-branches are all non-object (e.g. string/null) must
            // NOT strip outer surviving keys from sibling object branches, whereas a wrapper whose
            // shared `$ref` choice reaches an object leaf DOES strip its own override.
            let nestedNonObjectChoice: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["x": ["type": ["string", "null"]]],
                        "required": ["x"],
                        "anyOf": [
                            ["type": "object", "properties": ["kind": ["const": "obj"]]],
                            [
                                "properties": ["x": ["type": "string"]],
                                "anyOf": [["type": "string"], ["type": "null"]],
                            ],
                        ],
                    ]
                ],
            ]
            _ = try GenerationSchema(jsonSchema: nestedNonObjectChoice, name: "t")
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": ["kind": "obj"]], schema: nestedNonObjectChoice)
                    == ["p": ["kind": "obj", "x": .null]])

            let sharedChoiceDAGOverride: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": [
                            "x": ["type": ["string", "null"]],
                            "y": ["type": ["string", "null"]],
                        ],
                        "required": ["x", "y"],
                        "anyOf": [
                            ["$ref": "#/$defs/LeafChoice"],
                            [
                                "properties": ["x": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/LeafChoice"]],
                            ],
                        ],
                    ]
                ],
                "$defs": [
                    "LeafChoice": ["anyOf": [["type": "object", "properties": ["k": ["type": "string"]]]]]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": ["k": "v"]], schema: sharedChoiceDAGOverride)
                    == ["p": ["k": "v", "y": .null]])

            // Tarjan SCC in `probeRetainedChoiceProperties`:
            // (a) A 16-level `$ref` DAG pointing into a self-cyclic choice memoizes in O(V + E)
            // without exhausting `planBudget` or starving a trailing sibling property.
            var dagCycleDefs: [String: Value] = [
                "Cycle": ["anyOf": [["$ref": "#/$defs/Cycle"], ["type": "object", "properties": ["a": ["type": "string"]]]]]
            ]
            for i in (0..<16).reversed() {
                let next = i == 15 ? "#/$defs/Cycle" : "#/$defs/D\(i + 1)"
                dagCycleDefs["D\(i)"] = ["anyOf": [["$ref": .string(next)], ["$ref": .string(next)]]]
            }
            let dagAboveCycle: Value = [
                "type": "object",
                "properties": [
                    "a_choice": [
                        "properties": ["shared": ["type": ["string", "null"]]],
                        "required": ["shared"],
                        "anyOf": [["$ref": "#/$defs/D0"], ["type": "string"]],
                    ],
                    "z_trailing": [
                        "type": "object",
                        "properties": ["v": ["type": ["string", "null"]]],
                        "required": ["v"],
                    ],
                ],
                "$defs": .object(dagCycleDefs),
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: ["a_choice": ["a": "ok"], "z_trailing": [:]], schema: dagAboveCycle)
                    == ["a_choice": ["a": "ok", "shared": .null], "z_trailing": ["v": .null]])

            // (b) A closed non-object cycle (`anyOf: [{$ref: NonObjCycle}, {type: string}]`)
            // beneath sibling-property wrappers must NOT taint ancestors or strip `x`/`y` from
            // `surviving`; a second wrapper exercises the `hasObjectLeafByPointer[ptr] == false` cache hit.
            let closedNonObjCycle: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": [
                            "x": ["type": ["string", "null"]],
                            "y": ["type": ["string", "null"]],
                        ],
                        "required": ["x", "y"],
                        "anyOf": [
                            ["type": "object", "properties": ["k": ["type": "string"]]],
                            [
                                "properties": ["x": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/NonObjCycle"]],
                            ],
                            [
                                "properties": ["y": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/NonObjCycle"]],
                            ],
                        ],
                    ]
                ],
                "$defs": [
                    "NonObjCycle": ["anyOf": [["$ref": "#/$defs/NonObjCycle"], ["type": "string"]]]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": ["k": "v"]], schema: closedNonObjCycle)
                    == ["p": ["k": "v", "x": .null, "y": .null]])

            // Pointer-addressed multi-choice ancestor (`OuterChoice`) enclosing both the inline
            // `x`-overriding wrapper around `NonObjCycle` and object leaf `k` directly binds
            // `returnedLowlink = Int.max` in `probeRetainedChoiceProperties` (otherwise the leaked
            // inline `sccStack` entry is popped when `OuterChoice` closes and strips `x`).
            let pointerClosedNonObjCycle: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["x": ["type": ["string", "null"]]],
                        "required": ["x"],
                        "anyOf": [["$ref": "#/$defs/OuterChoice"], ["type": "string"]],
                    ]
                ],
                "$defs": [
                    "OuterChoice": [
                        "anyOf": [
                            [
                                "properties": ["x": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/NonObjCycle"]],
                            ],
                            ["type": "object", "properties": ["k": ["type": "string"]]],
                        ]
                    ],
                    "NonObjCycle": ["anyOf": [["$ref": "#/$defs/NonObjCycle"], ["type": "string"]]],
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": ["k": "v"]], schema: pointerClosedNonObjCycle)
                    == ["p": ["k": "v", "x": .null]])

            // (c) Complete non-object choice clique K_8 beneath a sibling-property wrapper resolves
            // in O(V + E) and preserves outer `x` for the sibling object branch.
            var k8ChoiceDefs: [String: Value] = [:]
            let k8ChoiceRefs = (0..<8).map { Value.object(["$ref": .string("#/$defs/CK\($0)")]) }
            for i in 0..<8 {
                k8ChoiceDefs["CK\(i)"] = ["anyOf": .array(k8ChoiceRefs + [.object(["type": "string"])])]
            }
            let cliqueChoiceSchema: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["x": ["type": ["string", "null"]]],
                        "required": ["x"],
                        "anyOf": [
                            ["type": "object", "properties": ["k": ["type": "string"]]],
                            ["properties": ["x": ["type": "string"]], "anyOf": [["$ref": "#/$defs/CK0"]]],
                        ],
                    ]
                ],
                "$defs": .object(k8ChoiceDefs),
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": ["k": "v"]], schema: cliqueChoiceSchema)
                    == ["p": ["k": "v", "x": .null]])

            // (d) Inline sibling-property wrapper inside an open SCC whose enclosing SCC root
            // reaches an object leaf on a later branch: deferred `branchProps` must strip `x`
            // once the SCC root closes with `hasObjectLeaf == true`, while an inline non-object
            // wrapper with `lowlink == Int.max` under the same `$ref` root must NOT defer onto
            // `sccStack` or strip `y`.
            let openSCCInlineReachingObject: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": [
                            "x": ["type": ["string", "null"]],
                            "y": ["type": ["string", "null"]],
                        ],
                        "required": ["x", "y"],
                        "anyOf": [["$ref": "#/$defs/OpenSCC"], ["type": "string"]],
                    ]
                ],
                "$defs": [
                    "OpenSCC": [
                        "anyOf": [
                            [
                                "properties": ["x": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/OpenSCC"]],
                            ],
                            [
                                "properties": ["y": ["type": "string"]],
                                "anyOf": [["type": "string"], ["type": "null"]],
                            ],
                            ["type": "object", "properties": ["k": ["type": "string"]]],
                        ]
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: ["p": ["k": "v"]], schema: openSCCInlineReachingObject)
                    == ["p": ["k": "v", "y": .null]])

            // (e) Same open-SCC inline wrapper when the enclosing SCC reaches NO object leaf:
            // closing the SCC with `hasObjectLeaf == false` must discard its deferred `branchProps`
            // so outer `x` survives for the sibling object branch.
            let openSCCInlineNoObject: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["x": ["type": ["string", "null"]]],
                        "required": ["x"],
                        "anyOf": [
                            ["$ref": "#/$defs/DeadOpenSCC"],
                            ["type": "object", "properties": ["k": ["type": "string"]]],
                        ],
                    ]
                ],
                "$defs": [
                    "DeadOpenSCC": [
                        "anyOf": [
                            [
                                "properties": ["x": ["type": "string"]],
                                "anyOf": [["$ref": "#/$defs/DeadOpenSCC"]],
                            ],
                            ["type": "string"],
                        ]
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: ["p": ["k": "v"]], schema: openSCCInlineNoObject)
                    == ["p": ["k": "v", "x": .null]])

            // (f) Pointer-addressed non-root SCC member (`SCCB`) carrying `branchProps` finishes
            // before its SCC root (`SCCA`) discovers an object leaf; closing `SCCA` must still
            // strip `SCCB`'s `x` while preserving `y`.
            let nonRootPointerSCCOverride: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": [
                            "x": ["type": ["string", "null"]],
                            "y": ["type": ["string", "null"]],
                        ],
                        "required": ["x", "y"],
                        "anyOf": [["$ref": "#/$defs/SCCA"], ["type": "string"]],
                    ]
                ],
                "$defs": [
                    "SCCA": [
                        "anyOf": [
                            ["$ref": "#/$defs/SCCB"],
                            ["type": "object", "properties": ["k": ["type": "string"]]],
                        ]
                    ],
                    "SCCB": [
                        "properties": ["x": ["type": "string"]],
                        "anyOf": [["$ref": "#/$defs/SCCA"]],
                    ],
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: ["p": ["k": "v"]], schema: nonRootPointerSCCOverride)
                    == ["p": ["k": "v", "y": .null]])

            // (g) Single-choice nullable wrapper with sibling base unwrapping into a `$ref`-targeted
            // self-cyclic multi-choice preserves `branch.pointer` as `initialPointer` so the target
            // multi-choice does not push itself as a child frame and strip its own `inner` property.
            let singleChoiceToSelfCyclicRefMultiChoice: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["outer": ["type": ["string", "null"]]],
                        "required": ["outer"],
                        "anyOf": [["type": "null"], ["$ref": "#/$defs/SelfChoice"]],
                    ]
                ],
                "$defs": [
                    "SelfChoice": [
                        "properties": ["inner": ["type": ["string", "null"]]],
                        "required": ["inner"],
                        "anyOf": [
                            ["$ref": "#/$defs/SelfChoice"],
                            ["type": "object", "properties": ["k": ["type": "string"]]],
                        ],
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: ["p": ["k": "v"]], schema: singleChoiceToSelfCyclicRefMultiChoice)
                    == ["p": ["k": "v", "outer": .null, "inner": .null]])

            // When a nested object sibling property survives un-overridden in EVERY branch,
            // backfill descends into it as expected.
            let nestedUniversalSurvive: Value = [
                "type": "object",
                "properties": [
                    "cfg": [
                        "type": "object",
                        "properties": ["a": ["type": ["string", "null"]]],
                        "required": ["a"],
                    ]
                ],
                "anyOf": [
                    ["type": "object", "properties": ["x": ["type": "integer"]]],
                    ["type": "object", "properties": ["y": ["type": "string"]]],
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: ["cfg": [:], "x": 1], schema: nestedUniversalSurvive)
                    == ["cfg": ["a": .null], "x": 1])

            // Multi-branch `anyOf` mixing a merged object branch with an un-merged branch that can
            // accept JSON objects at runtime (including `const`/`enum` lowering to `anyJSON`) must
            // NOT fabricate outer required-nullable keys.
            let unmergedObjectCapableBranches: [Value] = [
                .bool(true),
                ["allOf": [.bool(true)]],
                ["allOf": [["type": "object", "properties": ["k": ["type": "string"]]], ["minProperties": 1]]],
                ["$ref": "#"],
                ["$ref": "#/$defs/TrueRef"],
                ["type": ["object", "string"], "properties": ["k": ["type": "string"]]],
                ["type": ["object", "array"], "properties": ["k": ["type": "string"]]],
                ["type": "object", "items": ["type": "string"]],
                ["const": [1]],
                ["const": ["x": 1]],
                ["enum": [[1]]],
                ["enum": [[1], .null]],
                ["enum": [["x": 1]]],
                ["enum": ["a", 1]],
                ["anyOf": [["type": "object", "properties": ["k": ["type": "string"]]]], "items": ["type": "string"]],
            ]
            for unmerged in unmergedObjectCapableBranches {
                let mixed: Value = [
                    "type": "object",
                    "properties": [
                        "p": [
                            "properties": ["outer": ["type": ["string", "null"]]],
                            "required": ["outer"],
                            "anyOf": [
                                ["type": "object", "properties": ["a": ["type": "string"]]],
                                unmerged,
                            ],
                        ]
                    ],
                    "$defs": ["TrueRef": .bool(true)],
                ]
                #expect(
                    JSONSchemaConverter.backfillRequiredNulls(in: ["p": ["k": "v"]], schema: mixed)
                        == ["p": ["k": "v"]])
            }

            // Positive mixed-union cases exercising `canAcceptObject(_:) == false`: pairing a merged
            // object branch with a non-object branch still backfills sibling `"outer": .null` on
            // object arguments while leaving scalar arguments untouched.
            let nonObjectBranches: [Value] = [
                ["type": "string"],
                ["type": ["string", "boolean"]],
                ["type": "array", "items": ["type": "string"]],
                ["items": ["type": "string"]],
                ["enum": ["a", "b"]],
                ["const": "a"],
                .bool(false),
                ["$ref": "#/$defs/ScalarStr"],
            ]
            for nonObject in nonObjectBranches {
                let mixed: Value = [
                    "type": "object",
                    "properties": [
                        "p": [
                            "properties": ["outer": ["type": ["string", "null"]]],
                            "required": ["outer"],
                            "anyOf": [
                                ["type": "object", "properties": ["a": ["type": "string"]]],
                                nonObject,
                            ],
                        ]
                    ],
                    "$defs": ["ScalarStr": ["type": "string"]],
                ]
                #expect(
                    JSONSchemaConverter.backfillRequiredNulls(in: ["p": ["a": "hi"]], schema: mixed)
                        == ["p": ["a": "hi", "outer": .null]])
                #expect(
                    JSONSchemaConverter.backfillRequiredNulls(in: ["p": "scalar"], schema: mixed)
                        == ["p": "scalar"])
            }

            // Single-choice wrappers around un-merged object-capable forms drop outer sibling base,
            // while `"$ref": "#"` still backfills root's own required-nullable property.
            for unmerged in [
                Value.bool(true),
                ["allOf": [.bool(true)]],
                ["type": ["object", "string"], "properties": ["k": ["type": "string"]]],
            ] {
                let wrapped: Value = [
                    "type": "object",
                    "properties": [
                        "p": [
                            "properties": ["outer": ["type": ["string", "null"]]],
                            "required": ["outer"],
                            "anyOf": [["type": "null"], unmerged],
                        ]
                    ],
                ]
                #expect(
                    JSONSchemaConverter.backfillRequiredNulls(in: ["p": ["k": "v"]], schema: wrapped)
                        == ["p": ["k": "v"]])
            }
            let wrappedRootRef: Value = [
                "type": "object",
                "properties": [
                    "rootNull": ["type": ["string", "null"]],
                    "child": [
                        "properties": ["outer": ["type": ["string", "null"]]],
                        "required": ["outer"],
                        "anyOf": [["type": "null"], ["$ref": "#"]],
                    ],
                ],
                "required": ["rootNull"],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["child": [:]], schema: wrappedRootRef)
                    == ["rootNull": .null, "child": ["rootNull": .null]])

            // Shadowed null keywords inside `anyOf`/`oneOf` options obey `$ref > allOf > anyOf > oneOf > enum > const > type`
            // in BOTH `GenerationSchema(jsonSchema:)` conversion and `backfillRequiredNulls`.
            let shadowedChoiceNull: Value = [
                "type": "object",
                "properties": [
                    "refShadow": ["anyOf": [["$ref": "#/$defs/Str", "type": "null"], ["type": "integer"]]],
                    "allOfShadow": ["anyOf": [["allOf": [["type": "string"]], "type": "null"], ["type": "integer"]]],
                    "anyOfShadow": ["anyOf": [["anyOf": [["type": "string"]], "type": "null"], ["type": "integer"]]],
                    "oneOfShadow": ["anyOf": [["oneOf": [["type": "string"]], "type": "null"], ["type": "integer"]]],
                    "enumShadow": ["anyOf": [["enum": ["a"], "type": "null"], ["type": "integer"]]],
                    "enumShadowConst": ["anyOf": [["enum": ["a"], "const": .null], ["type": "integer"]]],
                    "constShadow": ["anyOf": [["const": "a", "type": "null"], ["type": "integer"]]],
                    "trueNull": ["anyOf": [["type": "null"], ["type": "integer"]]],
                ],
                "required": [
                    "refShadow", "allOfShadow", "anyOfShadow", "oneOfShadow",
                    "enumShadow", "enumShadowConst", "constShadow", "trueNull",
                ],
                "$defs": ["Str": ["type": "string"]],
            ]
            let convertedShadow = try converted(shadowedChoiceNull)
            let shadowReq = Set(
                (convertedShadow.objectValue?["required"]?.arrayValue ?? []).compactMap(\.stringValue))
            #expect(
                shadowReq == [
                    "refShadow", "allOfShadow", "anyOfShadow", "oneOfShadow",
                    "enumShadow", "enumShadowConst", "constShadow",
                ])
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: shadowedChoiceNull)
                    == ["trueNull": .null])

            // Single-choice wrapper merging into a `type: ["object", "null"]` branch (including a
            // large non-mutated `type` array that must not be double-charged in `resolvePlan`).
            let bigNullableObjType = Array(repeating: Value.string("object"), count: 30_000) + [.string("null")]
            let arrayTypedObjectBranch: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["shared": ["type": ["string", "null"]]],
                        "required": ["shared"],
                        "anyOf": [
                            ["type": "null"],
                            [
                                "type": .array(bigNullableObjType),
                                "properties": ["a": ["type": ["string", "null"]]],
                                "required": ["a"],
                            ],
                        ],
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": [:]], schema: arrayTypedObjectBranch)
                    == ["p": ["a": .null, "shared": .null]])

            // `allOf` wrapping object `$ref`s/choices and Tarjan SCC cycles passing through `allOf`.
            let allOfCycles: Value = [
                "type": "object",
                "properties": [
                    "nullableCycle": ["$ref": "#/$defs/AllOfA"],
                    "nonNullCycle": ["$ref": "#/$defs/AllOfX"],
                    "objViaAllOf": ["allOf": [["$ref": "#/$defs/Obj"]]],
                ],
                "required": ["nullableCycle", "nonNullCycle"],
                "$defs": [
                    "AllOfA": ["allOf": [["anyOf": [["$ref": "#/$defs/AllOfB"], ["type": "null"]]]]],
                    "AllOfB": ["allOf": [["$ref": "#/$defs/AllOfA"]]],
                    "AllOfX": ["allOf": [["anyOf": [["$ref": "#/$defs/AllOfY"]]]]],
                    "AllOfY": ["allOf": [["$ref": "#/$defs/AllOfX"]]],
                    "Obj": [
                        "type": "object",
                        "properties": ["v": ["type": ["string", "null"]]],
                        "required": ["v"],
                    ],
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["objViaAllOf": [:]], schema: allOfCycles)
                    == ["nullableCycle": .null, "objViaAllOf": ["v": .null]])

            // Percent-encoded and `~0`/`~1`-escaped `$ref` spellings resolve to the same canonical pointer.
            let aliasedRefs: Value = [
                "type": "object",
                "properties": [
                    "first": ["$ref": "#/$defs/a~1b~0c"],
                    "second": ["$ref": "#/%24defs/a~1b~0c"],
                ],
                "required": ["first", "second"],
                "$defs": [
                    "a/b~c": ["anyOf": [["$ref": "#/%24defs/a~1b~0c"], ["type": "null"]]]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: aliasedRefs)
                    == ["first": .null, "second": .null])

            // Non-object `properties` value (e.g. array) alongside `items`: `convert()` treats
            // `properties != nil` as `"object"` and ignores `items`, so backfill does not descend.
            let arrayPropsWithItems: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["not-an-object"],
                        "items": [
                            "type": "object",
                            "properties": ["n": ["type": ["string", "null"]]],
                            "required": ["n"],
                        ],
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": [[:]]], schema: arrayPropsWithItems)
                    == ["p": [[:]]])

            // Multi-branch `anyOf` with only non-object branches never backfills outer sibling properties.
            let nonObjectChoices: Value = [
                "type": "object",
                "properties": ["shared": ["type": ["string", "null"]]],
                "required": ["shared"],
                "anyOf": [["type": "string"], ["type": "integer"]],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: nonObjectChoices) == [:])

            // Single-choice wrapper around a non-object branch (e.g. array) drops sibling base
            // and still backfills array elements.
            let nonObjectSingleChoice: Value = [
                "type": "object",
                "properties": [
                    "arr": [
                        "properties": ["ignored": ["type": ["string", "null"]]],
                        "required": ["ignored"],
                        "anyOf": [
                            ["type": "null"],
                            [
                                "type": "array",
                                "items": [
                                    "type": "object",
                                    "properties": ["v": ["type": ["string", "null"]]],
                                    "required": ["v"],
                                ],
                            ],
                        ],
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["arr": [[:]]], schema: nonObjectSingleChoice)
                    == ["arr": [["v": .null]]])
        }

        @Test("Backfill bounds probe amplification, merge chains, pointer cache poisoning, and null expansion")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func backfillAmplificationBounds() {
            // 1. Multi-branch probe amplification: 100 branches each carrying 600 properties exceeds
            // `maxPlanKeywordListEntries` (49,152) and fails closed cleanly.
            var branchProps: [String: Value] = [:]
            for i in 0..<600 { branchProps["k\(i)"] = ["type": "string"] }
            let probeAmplified: Value = [
                "type": "object",
                "properties": ["shared": ["type": ["string", "null"]]],
                "required": ["shared"],
                "anyOf": .array(
                    Array(
                        repeating: Value.object(["type": "object", "properties": .object(branchProps)]),
                        count: 100)),
            ]
            #expect(JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: probeAmplified) == [:])

            // 2. Single-choice merge amplification: 90 nested wrappers repeating 600 properties
            // exceeds `maxPlanKeywordListEntries` (49,152) and fails closed cleanly.
            var repeatedMergeProps: [String: Value] = ["a0": ["type": ["string", "null"]]]
            for i in 1..<600 { repeatedMergeProps["p\(i)"] = ["type": "string"] }
            var mergeChain: Value = ["type": "object", "properties": .object(repeatedMergeProps)]
            for _ in 0..<90 {
                mergeChain = [
                    "properties": .object(repeatedMergeProps),
                    "required": ["a0"],
                    "anyOf": [mergeChain],
                ]
            }
            #expect(JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: mergeChain) == [:])

            // 3. Negative-cache isolation: 4,200 distinct invalid `$ref`s do not evict or block
            // caching of valid `$ref`s; 600 repetitions of a 1,000-byte valid `$ref` (600 KiB >
            // 512 KiB if uncached) still hit the positive cache and reach the trailing null option.
            let poisonValidKey = String(repeating: "v", count: 1_000)
            let poisonValidRef = "#/$defs/\(poisonValidKey)"
            var poisonChoices: [Value] = (0..<4_200).map { ["$ref": .string("#/$defs/Missing\($0)")] }
            poisonChoices.append(contentsOf: Array(repeating: Value.object(["$ref": .string(poisonValidRef)]), count: 600))
            poisonChoices.append(["type": "null"])
            let poisonSchema: Value = [
                "type": "object",
                "properties": ["x": ["anyOf": .array(poisonChoices)]],
                "required": ["x"],
                "$defs": [poisonValidKey: ["type": "string"]],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: poisonSchema)
                    == ["x": .null])

            // 4a. Per-pointer cap (`maxSinglePointerBytes = 4_096`): a single 5,000-byte `$ref`
            // fails closed immediately before hashing or reaching the trailing null option.
            let singleOverLimit = String(repeating: "a", count: 5_000)
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: [:],
                    schema: [
                        "type": "object",
                        "properties": [
                            "x": ["anyOf": [["$ref": .string("#/$defs/\(singleOverLimit)")], ["type": "null"]]]
                        ],
                        "required": ["x"],
                    ]) == [:])

            // 4b. Aggregate parsed-pointer byte cap (`maxParsedPointerBytes = 524_288`): 140
            // distinct ~4,000-byte invalid `$ref`s (each <= 4,096; total ~560 KiB > 512 KiB) trip
            // the aggregate byte cap before reaching the trailing null option.
            let mediumSuffix = String(repeating: "a", count: 3_980)
            var hugeRefChoices: [Value] = (0..<140).map { ["$ref": .string("#/$defs/M\($0)_\(mediumSuffix)")] }
            hugeRefChoices.append(["type": "null"])
            let hugeRefSchema: Value = [
                "type": "object",
                "properties": ["x": ["anyOf": .array(hugeRefChoices)]],
                "required": ["x"],
            ]
            #expect(JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: hugeRefSchema) == [:])

            // 4c. Cache-hit step accounting: repeating one cached ~4,000-byte `$ref` 2,200 times
            // (both resolved and unresolved) charges extra steps proportional to length
            // (`2_200 * (1 + 7) = 17_600 > maxSteps`), preventing multi-GiB rehashing DoS.
            let cachedLongKey = String(repeating: "h", count: 3_980)
            let cachedLongChoices =
                Array(repeating: Value.object(["$ref": .string("#/$defs/\(cachedLongKey)")]), count: 2_200)
                + [.object(["type": "null"])]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: [:],
                    schema: [
                        "type": "object",
                        "properties": ["x": ["anyOf": .array(cachedLongChoices)]],
                        "required": ["x"],
                        "$defs": [cachedLongKey: ["type": "string"]],
                    ]) == [:])

            let missingCachedLongChoices =
                Array(repeating: Value.object(["$ref": .string("#/$defs/Missing_\(cachedLongKey)")]), count: 2_200)
                + [.object(["type": "null"])]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: [:],
                    schema: [
                        "type": "object",
                        "properties": ["x": ["anyOf": .array(missingCachedLongChoices)]],
                        "required": ["x"],
                    ]) == [:])

            // 5. Null-backfill bomb cap (`maxSynthesizedNulls = 65_536`): 100 required-nullable keys
            // across 800 empty objects (80,000 potential `.null`s) caps synthesized entries cleanly.
            var bombProps: [String: Value] = [:]
            var bombReq: [Value] = []
            for i in 0..<100 {
                let key = "f\(i)"
                bombProps[key] = ["type": ["string", "null"]]
                bombReq.append(.string(key))
            }
            let bombSchema: Value = [
                "type": "object",
                "properties": [
                    "items": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": .object(bombProps),
                            "required": .array(bombReq),
                        ],
                    ]
                ],
            ]
            let emptyItems = Array(repeating: Value.object([:]), count: 800)
            let bombResult = JSONSchemaConverter.backfillRequiredNulls(
                in: ["items": .array(emptyItems)], schema: bombSchema)
            let resultItems = bombResult["items"]?.arrayValue ?? []
            #expect(resultItems.count == 800)
            let totalSynthesized = resultItems.reduce(0) { $0 + ($1.objectValue?.count ?? 0) }
            #expect(totalSynthesized == 65_536)

            // 6. Repeated wrapped `$ref` leaf amplification: 60 properties each wrapping a 1,000-property
            // `$defs/Big` with a tiny `"required": ["r"]` wrapper exceeds `maxPlanKeywordListEntries`
            // (49,152) and fails closed on later properties.
            var bigLeafProps: [String: Value] = ["r": ["type": ["string", "null"]]]
            for i in 1..<1_000 { bigLeafProps["k\(i)"] = ["type": "string"] }
            var wrappedProps: [String: Value] = [:]
            var wrappedArgs: [String: Value] = [:]
            for i in 0..<60 {
                let name = String(format: "p%02d", i)
                wrappedProps[name] = [
                    "required": ["r"],
                    "anyOf": [["$ref": "#/$defs/Big"]],
                ]
                wrappedArgs[name] = [:]
            }
            let multiLeafWrapped: Value = [
                "type": "object",
                "properties": .object(wrappedProps),
                "$defs": ["Big": ["type": "object", "properties": .object(bigLeafProps)]],
            ]
            let wrappedResult = JSONSchemaConverter.backfillRequiredNulls(
                in: wrappedArgs, schema: multiLeafWrapped)
            #expect(wrappedResult["p00"] == ["r": .null])
            #expect(wrappedResult["p59"] == [:])

            // 7. Non-nullable required-key compaction: 500 non-nullable required keys + 1 nullable
            // required key across 1,000 empty objects would exceed `maxValueKeyChecks` (262,144) if
            // non-nullable keys were rescanned (`501 * 1,000 = 501,000`). Compaction drops them on
            // object 0 so all 1,000 objects still backfill `"ok": .null`.
            var compactProps: [String: Value] = ["ok": ["type": ["string", "null"]]]
            var compactReq: [Value] = ["ok"]
            for i in 0..<500 {
                let key = "s\(i)"
                compactProps[key] = ["type": "string"]
                compactReq.append(.string(key))
            }
            let compactSchema: Value = [
                "type": "object",
                "properties": [
                    "rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": .object(compactProps),
                            "required": .array(compactReq),
                        ],
                    ]
                ],
            ]
            let compactResult = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": .array(Array(repeating: Value.object([:]), count: 1_000))],
                schema: compactSchema)
            let compactRows = compactResult["rows"]?.arrayValue ?? []
            #expect(compactRows.count == 1_000)
            #expect(compactRows.first == ["ok": .null])
            #expect(compactRows.last == ["ok": .null])

            // 7b. Schema-valid array where all 50 non-nullable required keys are PRESENT on every
            // row (matching guided generation) and only `"ok"` is omitted across 3,000 rows:
            // without reuse compaction, `3,000 * 101 = 303,000 > maxValueKeyChecks (262,144)` would
            // truncate rows 2,596..2,999. Compaction on visit 2 drops all 50 present non-nullable
            // keys so every row (including a row where `"ok"` was present on visits 1-2) backfills.
            var validProps: [String: Value] = ["ok": ["type": ["string", "null"]]]
            var validReq: [Value] = ["ok"]
            var presentRow: [String: Value] = [:]
            for i in 0..<50 {
                let key = "s\(i)"
                validProps[key] = ["type": "string"]
                validReq.append(.string(key))
                presentRow[key] = "v"
            }
            let validArraySchema: Value = [
                "type": "object",
                "properties": [
                    "rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": .object(validProps),
                            "required": .array(validReq),
                        ],
                    ]
                ],
            ]
            var rowWithOkPresent = presentRow
            rowWithOkPresent["ok"] = "given"
            var validRows: [Value] = [.object(rowWithOkPresent), .object(rowWithOkPresent)]
            validRows.append(contentsOf: Array(repeating: .object(presentRow), count: 2_998))
            let validArrayResult = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": .array(validRows)], schema: validArraySchema)
            let filledValidRows = validArrayResult["rows"]?.arrayValue ?? []
            #expect(filledValidRows.count == 3_000)
            #expect(filledValidRows[0].objectValue?["ok"] == "given")
            #expect(filledValidRows[1].objectValue?["ok"] == "given")
            #expect(filledValidRows[2].objectValue?["ok"] == .null)
            #expect(filledValidRows[2_999].objectValue?["ok"] == .null)

            // 7c. Speculative reuse compaction of expensive present required keys is isolated from
            // pass-wide `nullabilityBudget` and `parsedPointerBytes`, and omitted keys are probed
            // before present keys so neither `"z_null"` nor a trailing sibling object is starved.
            let hugePresentEnum = Array(repeating: Value.int(1), count: 20_000)
            let compactionIsolationSchema: Value = [
                "type": "object",
                "properties": [
                    "a_rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": [
                                "a_huge": ["enum": .array(hugePresentEnum)],
                                "z_null": ["type": ["string", "null"]],
                            ],
                            "required": ["a_huge", "z_null"],
                        ],
                    ],
                    "z_sibling": [
                        "type": "object",
                        "properties": ["v": ["type": ["string", "null"]]],
                        "required": ["v"],
                    ],
                ],
            ]
            let compactionIsolationResult = JSONSchemaConverter.backfillRequiredNulls(
                in: [
                    "a_rows": [["a_huge": 1, "z_null": "first"], ["a_huge": 1]],
                    "z_sibling": [:],
                ],
                schema: compactionIsolationSchema)
            #expect(
                compactionIsolationResult
                    == [
                        "a_rows": [["a_huge": 1, "z_null": "first"], ["a_huge": 1, "z_null": .null]],
                        "z_sibling": ["v": .null],
                    ])

            // Three-row compaction exhaustion: `a_cheap` compacts on row 1 (setting `changed = true`),
            // `b_huge` exhausts `compactionBudget` while `z_null` is still present on rows 0 and 1,
            // and row 2 omits `z_null` — verifying trailing `presentKeys` were preserved in `unprobedRequired`.
            let threeRowCompactionSchema: Value = [
                "type": "object",
                "properties": [
                    "rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": [
                                "a_cheap": ["type": "string"],
                                "b_huge": ["enum": .array(hugePresentEnum)],
                                "z_null": ["type": ["string", "null"]],
                            ],
                            "required": ["a_cheap", "b_huge", "z_null"],
                        ],
                    ]
                ],
            ]
            let threeRowResult = JSONSchemaConverter.backfillRequiredNulls(
                in: [
                    "rows": [
                        ["a_cheap": "x", "b_huge": 1, "z_null": "r0"],
                        ["a_cheap": "y", "b_huge": 1, "z_null": "r1"],
                        ["a_cheap": "z", "b_huge": 1],
                    ]
                ],
                schema: threeRowCompactionSchema)
            #expect(threeRowResult["rows"]?.arrayValue?[2].objectValue?["z_null"] == .null)

            // 7d. Compaction pointer-byte and pointer-cache isolation:
            // (a) 140 distinct ~4,000-byte `$ref`s (> 512 KiB) on a present required key exhaust only
            // `compactionPointers.parsedBytes` without starving a trailing `$ref`-backed sibling object.
            let compactionMedRefs: [Value] = (0..<140).map { ["$ref": .string("#/$defs/CM\($0)_\(mediumSuffix)")] }
            let compactionRefByteSchema: Value = [
                "type": "object",
                "properties": [
                    "a_rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": [
                                "a_big": ["anyOf": .array(compactionMedRefs)],
                                "z_null": ["type": ["string", "null"]],
                            ],
                            "required": ["a_big", "z_null"],
                        ],
                    ],
                    "z_sibling": ["$ref": "#/$defs/TrailingObj"],
                ],
                "$defs": [
                    "TrailingObj": [
                        "type": "object",
                        "properties": ["v": ["type": ["string", "null"]]],
                        "required": ["v"],
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: [
                        "a_rows": [["a_big": 1, "z_null": "first"], ["a_big": 1]],
                        "z_sibling": [:],
                    ],
                    schema: compactionRefByteSchema)
                    == [
                        "a_rows": [["a_big": 1, "z_null": "first"], ["a_big": 1, "z_null": .null]],
                        "z_sibling": ["v": .null],
                    ])

            // (b) 4,100 distinct short `$ref`s compacted on a present key must NOT saturate
            // pass-wide `resolvedPointers`/`missingPointers`: a trailing sibling reusing one
            // 1,000-byte `$ref` 600 times (600 KiB > 512 KiB if uncached) still hits the cache.
            let longKey = String(repeating: "k", count: 1_000)
            let longRef = "#/$defs/\(longKey)"
            var cacheIsoDefs: [String: Value] = [longKey: ["type": "string"]]
            var compactShortRefs: [Value] = []
            for i in 0..<4_100 {
                let k = "d\(i)"
                cacheIsoDefs[k] = ["type": "string"]
                compactShortRefs.append(["$ref": .string("#/$defs/\(k)")])
            }
            let repeatedLongChoices = Array(repeating: Value.object(["$ref": .string(longRef)]), count: 600)
                + [.object(["type": "null"])]
            let compactionCacheIsoSchema: Value = [
                "type": "object",
                "properties": [
                    "a_rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": ["a_refs": ["anyOf": .array(compactShortRefs)]],
                            "required": ["a_refs"],
                        ],
                    ],
                    "z_sibling": [
                        "type": "object",
                        "properties": ["v": ["anyOf": .array(repeatedLongChoices)]],
                        "required": ["v"],
                    ],
                ],
                "$defs": .object(cacheIsoDefs),
            ]
            let cacheIsoResult = JSONSchemaConverter.backfillRequiredNulls(
                in: [
                    "a_rows": [["a_refs": "x"], ["a_refs": "y"]],
                    "z_sibling": [:],
                ],
                schema: compactionCacheIsoSchema)
            #expect(cacheIsoResult["z_sibling"] == ["v": .null])

            // (c) Same isolation for negative pointer caches (`compactionMissingPointers` vs
            // pass-wide `missingPointers`): 4,100 unresolved short `$ref`s compacted on a present
            // key must NOT block caching of a repeated 1,000-byte unresolved `$ref` on `z_sibling`.
            let missingShortRefs: [Value] = (0..<4_100).map { ["$ref": .string("#/$defs/NoSuch\($0)")] }
            let missingLongRef = "#/$defs/NoSuch_\(longKey)"
            let repeatedMissingLongChoices = Array(
                repeating: Value.object(["$ref": .string(missingLongRef)]), count: 600)
                + [.object(["type": "null"])]
            let missingCacheIsoSchema: Value = [
                "type": "object",
                "properties": [
                    "a_rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": ["a_refs": ["anyOf": .array(missingShortRefs)]],
                            "required": ["a_refs"],
                        ],
                    ],
                    "z_sibling": [
                        "type": "object",
                        "properties": ["v": ["anyOf": .array(repeatedMissingLongChoices)]],
                        "required": ["v"],
                    ],
                ],
            ]
            let missingCacheIsoResult = JSONSchemaConverter.backfillRequiredNulls(
                in: [
                    "a_rows": [["a_refs": "x"], ["a_refs": "y"]],
                    "z_sibling": [:],
                ],
                schema: missingCacheIsoSchema)
            #expect(missingCacheIsoResult["z_sibling"] == ["v": .null])

            // (d) `.compaction` isolation for `maxSinglePointerBytes` (> 4,096 bytes) and repeated
            // long-pointer cache-hit step charges (`compactionPointers.resolved` and `.missing`):
            // exhausting `compactionBudget` leaves pass-wide `nullabilityBudget` intact for `z_sibling`.
            let compactionSingleOverLimitSchema: Value = [
                "type": "object",
                "properties": [
                    "a_rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": [
                                "a_over": ["anyOf": [["$ref": .string("#/$defs/\(singleOverLimit)")], ["type": "null"]]],
                                "a_repeated_resolved": ["anyOf": .array(cachedLongChoices)],
                                "a_repeated_missing": ["anyOf": .array(missingCachedLongChoices)],
                            ],
                            "required": ["a_over", "a_repeated_resolved", "a_repeated_missing"],
                        ],
                    ],
                    "z_sibling": [
                        "type": "object",
                        "properties": ["v": ["type": ["string", "null"]]],
                        "required": ["v"],
                    ],
                ],
                "$defs": [cachedLongKey: ["type": "string"]],
            ]
            for compactionKey in ["a_over", "a_repeated_resolved", "a_repeated_missing"] {
                let row: Value = [
                    "a_over": "x", "a_repeated_resolved": "x", "a_repeated_missing": "x",
                ]
                var singleKeySchema = compactionSingleOverLimitSchema
                if var rootProps = singleKeySchema.objectValue?["properties"]?.objectValue,
                    var rowsSchema = rootProps["a_rows"]?.objectValue,
                    var itemSchema = rowsSchema["items"]?.objectValue
                {
                    itemSchema["required"] = [.string(compactionKey)]
                    rowsSchema["items"] = .object(itemSchema)
                    rootProps["a_rows"] = .object(rowsSchema)
                    singleKeySchema = [
                        "type": "object",
                        "properties": .object(rootProps),
                        "$defs": [cachedLongKey: ["type": "string"]],
                    ]
                }
                let isoOut = JSONSchemaConverter.backfillRequiredNulls(
                    in: ["a_rows": [row, row], "z_sibling": [:]],
                    schema: singleKeySchema)
                #expect(isoOut["z_sibling"] == ["v": .null])

                // Companion exhaustion oracle: if `.compaction` failed to exhaust on row 1, the
                // trailing `["type": "null"]` branch would promote `compactionKey` into
                // `confirmedNullableRequired` and synthesize `.null` on row 2.
                let exhaustOut = JSONSchemaConverter.backfillRequiredNulls(
                    in: ["a_rows": [row, row, [:]]],
                    schema: singleKeySchema)
                #expect(exhaustOut["a_rows"]?.arrayValue?[2].objectValue?[compactionKey] == nil)
            }

            // Positive `.compaction` cache-hit check for `compactionPointers.resolved` and
            // `compactionPointers.missing`: 600 repetitions of a 1,000-byte `$ref` (~600 KiB >
            // `maxParsedPointerBytes` if uncached, ~1,202 steps if cached) must promote `cachedKey`
            // on row 1 before row 2 exhausts `nullabilityBudget`, so row 3 still backfills `.null`.
            for (cachedKey, repeatedChoices) in [
                ("a_cached_resolved", repeatedLongChoices),
                ("a_cached_missing", repeatedMissingLongChoices),
            ] {
                let compactionPositiveCacheSchema: Value = [
                    "type": "object",
                    "properties": [
                        "a_rows": [
                            "type": "array",
                            "items": [
                                "type": "object",
                                "properties": [
                                    cachedKey: ["anyOf": .array(repeatedChoices)],
                                    "b_exhaust": ["enum": .array(hugePresentEnum)],
                                ],
                                "required": [.string(cachedKey), "b_exhaust"],
                            ],
                        ]
                    ],
                    "$defs": [longKey: ["type": "string"]],
                ]
                let bothPresent: Value = [cachedKey: "x", "b_exhaust": 1]
                let positiveCacheOut = JSONSchemaConverter.backfillRequiredNulls(
                    in: [
                        "a_rows": [
                            bothPresent,
                            bothPresent,
                            [cachedKey: "x"],
                            ["b_exhaust": 1],
                        ]
                    ],
                    schema: compactionPositiveCacheSchema)
                #expect(positiveCacheOut["a_rows"]?.arrayValue?[3].objectValue?[cachedKey] == .null)
            }

            // Non-poisoning of shared `nullableByPointer` across `.compaction` -> `.nullability`:
            // 3-row array (`rows[0]` sets `hasBeenVisited`, `rows[1]` runs `.compaction` burning
            // `a_burn` then exhausting mid-probe on `$ref` `b_shared`, `rows[2]` omits `b_shared`
            // so `.nullability` re-probes the same pointer and must still backfill `.null`).
            let burnRefChoices: [Value] = (0..<131).map { i in
                let suffix = String(format: "%04d", i)
                let pad = String(repeating: "p", count: 3_988)
                return ["$ref": .string("#/$defs/\(pad)\(suffix)")]  // 4,000 bytes each -> 524,000 B <= 524,288
            }
            let actualNullKey = "ActualNull_" + String(repeating: "n", count: 300)  // ref = 319 B -> 524,344 > 524,288
            let poisonCases: [(burn: Value, sharedDefName: String, defs: [String: Value])] = [
                (
                    // (1) `acceptsNull` `resolveRef` exhaustion guard on `$ref`-to-`$ref`.
                    burn: ["anyOf": .array(burnRefChoices)],
                    sharedDefName: "SharedNullableRef",
                    defs: [
                        "SharedNullableRef": ["$ref": .string("#/$defs/\(actualNullKey)")],
                        actualNullKey: ["type": "null"],
                    ]
                ),
                (
                    // (2) `acceptsNull` `checkLeafNullable` keyword-list exhaustion guard.
                    burn: ["enum": .array(Array(repeating: Value.string("x"), count: 16_000))],
                    sharedDefName: "SharedNullableLeaf",
                    defs: [
                        "SharedNullableLeaf": [
                            "type": .array(Array(repeating: Value.string("string"), count: 1_000) + [.string("null")])
                        ]
                    ]
                ),
                (
                    // (3) `acceptsNull` choice `.budgetExceeded` guard before trailing null.
                    burn: ["anyOf": .array(Array(repeating: Value.object(["type": "string"]), count: 16_000))],
                    sharedDefName: "SharedNullableChoice",
                    defs: [
                        "SharedNullableChoice": [
                            "anyOf": .array(
                                Array(repeating: Value.object(["type": "string"]), count: 500)
                                    + [.object(["type": "null"])])
                        ]
                    ]
                ),
            ]
            for poisonCase in poisonCases {
                let poisonSchema: Value = [
                    "type": "object",
                    "properties": [
                        "rows": [
                            "type": "array",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "a_burn": poisonCase.burn,
                                    "b_shared": ["$ref": .string("#/$defs/\(poisonCase.sharedDefName)")],
                                ],
                                "required": ["a_burn", "b_shared"],
                            ],
                        ]
                    ],
                    "$defs": .object(poisonCase.defs),
                ]
                let bothPresent: Value = ["a_burn": "x", "b_shared": "x"]
                let nonPoisonOut = JSONSchemaConverter.backfillRequiredNulls(
                    in: ["rows": [bothPresent, bothPresent, ["a_burn": "x"]]],
                    schema: poisonSchema)
                #expect(nonPoisonOut["rows"]?.arrayValue?[2].objectValue?["b_shared"] == .null)
            }

            // (e) Preservation of `presentKeys` when `changed == true` without compaction (first
            // visit `isReused == false`): row 0 probes omitted `a` while `b` is present, and row 1
            // omits `b`, verifying `b` stayed in `unprobedRequired` and backfills `.null`.
            let firstVisitPreservationSchema: Value = [
                "type": "object",
                "properties": [
                    "rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": [
                                "a": ["type": ["string", "null"]],
                                "b": ["type": ["string", "null"]],
                            ],
                            "required": ["a", "b"],
                        ],
                    ]
                ],
            ]
            let firstVisitOut = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": [["b": "ok"], ["a": "ok"]]],
                schema: firstVisitPreservationSchema)
            #expect(firstVisitOut["rows"] == [["a": .null, "b": "ok"], ["a": "ok", "b": .null]])

            // 7e. Once `nullabilityBudget.exhausted` is true, reused rows do not repeatedly rescan
            // omitted `unprobedRequired` keys (preserving `valueKeyChecks` for already-confirmed
            // nullable keys across all 500 rows) and do not promote present keys via compaction.
            var postExhaustProps: [String: Value] = [
                "a_confirmed": ["type": ["string", "null"]],
                "b_exhaust": ["enum": .array(hugePresentEnum)],
                "z_presentNullable": ["type": ["string", "null"]],
            ]
            var postExhaustReq: [Value] = ["a_confirmed", "b_exhaust", "z_presentNullable"]
            for i in 0..<600 {
                let k = String(format: "m%03d", i)
                postExhaustProps[k] = ["type": "string"]
                postExhaustReq.append(.string(k))
            }
            let postExhaustSchema: Value = [
                "type": "object",
                "properties": [
                    "rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": .object(postExhaustProps),
                            "required": .array(postExhaustReq),
                        ],
                    ]
                ],
            ]
            var postExhaustRows: [Value] = Array(repeating: ["z_presentNullable": "kept"], count: 499)
            postExhaustRows.append([:])  // last row omits both `a_confirmed` and `z_presentNullable`
            let postExhaustResult = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": .array(postExhaustRows)], schema: postExhaustSchema)
            let filledPostExhaust = postExhaustResult["rows"]?.arrayValue ?? []
            #expect(filledPostExhaust.count == 500)
            #expect(filledPostExhaust[0].objectValue?["a_confirmed"] == .null)
            #expect(filledPostExhaust[499].objectValue?["a_confirmed"] == .null)
            #expect(filledPostExhaust[499].objectValue?["z_presentNullable"] == nil)

            // Same-visit mid-Loop-1 exhaustion on a reused row (`isReused == true`) must also skip
            // Loop 2 compaction so `a_presentNullable` (collected into `presentKeys` before
            // `b_exhaust` tripped `nullabilityBudget`) is not promoted into `confirmedNullableRequired`.
            let sameVisitExhaustSchema: Value = [
                "type": "object",
                "properties": [
                    "rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": [
                                "a_presentNullable": ["type": ["string", "null"]],
                                "b_exhaust": ["enum": .array(hugePresentEnum)],
                            ],
                            "required": ["a_presentNullable", "b_exhaust"],
                        ],
                    ]
                ],
            ]
            let sameVisitResult = JSONSchemaConverter.backfillRequiredNulls(
                in: [
                    "rows": [
                        ["a_presentNullable": "r0", "b_exhaust": 1],
                        ["a_presentNullable": "r1"],
                        [:],
                    ]
                ],
                schema: sameVisitExhaustSchema)
            let sameVisitRows = sameVisitResult["rows"]?.arrayValue ?? []
            #expect(sameVisitRows.count == 3)
            #expect(sameVisitRows[2].objectValue?["a_presentNullable"] == nil)

            // 8. `maxVisitedArgumentNodes` (65,536) isolated from `maxSynthesizedNulls` using
            // zero-null-synthesis elements across all non-descending `backfillValue` branches:
            // (a) type-mismatched scalars (`.string`), (b) empty arrays (`.array([])`), and
            // (c) `.object` elements against an array-only plan.
            let objItemsSchema: Value = [
                "type": "object",
                "properties": [
                    "rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": ["v": ["type": ["string", "null"]]],
                            "required": ["v"],
                        ],
                    ]
                ],
            ]
            let scalarControl = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": .array(Array(repeating: .string("x"), count: 100) + [.object([:])])],
                schema: objItemsSchema)
            #expect(scalarControl["rows"]?.arrayValue?.last == ["v": .null])
            let scalarCapped = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": .array(Array(repeating: .string("x"), count: 66_000) + [.object([:])])],
                schema: objItemsSchema)
            #expect(scalarCapped["rows"]?.arrayValue?.last == [:])

            let dualItemsSchema: Value = [
                "type": "object",
                "properties": [
                    "rows": [
                        "type": "array",
                        "items": [
                            "type": ["object", "array"],
                            "properties": ["v": ["type": ["string", "null"]]],
                            "required": ["v"],
                            "items": [
                                "type": "object",
                                "properties": ["w": ["type": ["string", "null"]]],
                                "required": ["w"],
                            ],
                        ],
                    ]
                ],
            ]
            let emptyArrayControl = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": .array(Array(repeating: .array([]), count: 10) + [.object([:])])],
                schema: dualItemsSchema)
            #expect(emptyArrayControl["rows"]?.arrayValue?.last == ["v": .null])
            let emptyArrayCapped = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": .array(Array(repeating: .array([]), count: 66_000) + [.object([:])])],
                schema: dualItemsSchema)
            #expect(emptyArrayCapped["rows"]?.arrayValue?.last == [:])

            let arrayOnlyItemsSchema: Value = [
                "type": "object",
                "properties": [
                    "rows": [
                        "type": "array",
                        "items": [
                            "type": "array",
                            "items": [
                                "type": "object",
                                "properties": ["w": ["type": ["string", "null"]]],
                                "required": ["w"],
                            ],
                        ],
                    ]
                ],
            ]
            let objMismatchControl = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": .array(Array(repeating: .object([:]), count: 10) + [.array([.object([:])])])],
                schema: arrayOnlyItemsSchema)
            #expect(objMismatchControl["rows"]?.arrayValue?.last == [["w": .null]])
            let objMismatchCapped = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": .array(Array(repeating: .object([:]), count: 66_000) + [.array([.object([:])])])],
                schema: arrayOnlyItemsSchema)
            #expect(objMismatchCapped["rows"]?.arrayValue?.last == [[:]])

            // 9. `.plan`-budget `maxParsedPointerBytes` exhaustion (140 x ~4,000-byte `$ref`s) fails
            // closed on uncached `z_reuse` while row 1 still reuses cached `propertyPlans["a_cached"]`.
            var planHugeRefProps: [String: Value] = [
                "a_cached": ["$ref": "#/$defs/ValidObj"],
                "z_reuse": ["$ref": "#/$defs/ValidObj"],
            ]
            var row0PlanArgs: [String: Value] = ["a_cached": [:]]
            for i in 0..<140 {
                let key = String(format: "b_ref%03d", i)
                planHugeRefProps[key] = ["$ref": .string("#/$defs/P\(i)_\(mediumSuffix)")]
                row0PlanArgs[key] = [:]
            }
            let planHugeRefSchema: Value = [
                "type": "object",
                "properties": [
                    "rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": .object(planHugeRefProps),
                        ],
                    ]
                ],
                "$defs": [
                    "ValidObj": [
                        "type": "object",
                        "properties": ["v": ["type": ["string", "null"]]],
                        "required": ["v"],
                    ]
                ],
            ]
            let planHugeRefResult = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": [.object(row0PlanArgs), ["a_cached": [:], "z_reuse": [:]]]],
                schema: planHugeRefSchema)
            let planHugeRows = planHugeRefResult["rows"]?.arrayValue ?? []
            #expect(planHugeRows.count == 2)
            #expect(planHugeRows[0].objectValue?["a_cached"] == ["v": .null])
            #expect(planHugeRows[1].objectValue?["a_cached"] == ["v": .null])
            #expect(planHugeRows[1].objectValue?["z_reuse"] == [:])

            // 10. `maxValueKeyChecks` (262,144) isolated from `maxVisitedArgumentNodes` and
            // `maxSynthesizedNulls`: 600 rows each carrying 500 declared scalar keys + 1 omitted
            // nullable key crosses 262,144 key checks around row 523 (< 1,000 visited nodes).
            var manyScalarRow: [String: Value] = [:]
            var manyScalarProps: [String: Value] = ["v": ["type": ["string", "null"]]]
            for i in 0..<500 {
                manyScalarRow["k\(i)"] = "x"
                manyScalarProps["k\(i)"] = ["type": "string"]
            }
            let keyChecksSchema: Value = [
                "type": "object",
                "properties": [
                    "rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": .object(manyScalarProps),
                            "required": ["v"],
                        ],
                    ]
                ],
            ]
            let keyChecksResult = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": .array(Array(repeating: .object(manyScalarRow), count: 600))],
                schema: keyChecksSchema)
            let keyCheckRows = keyChecksResult["rows"]?.arrayValue ?? []
            #expect(keyCheckRows.count == 600)
            #expect(keyCheckRows[0].objectValue?["v"] == .null)
            #expect(keyCheckRows[599].objectValue?["v"] == nil)

            // Companion check for the `arguments.count > properties.count` branch of `backfillObject`:
            // 502 argument keys (> 501 declared properties) across 600 rows still caps at `maxValueKeyChecks`.
            var overPropsScalarRow = manyScalarRow
            overPropsScalarRow["extra0"] = "x"
            overPropsScalarRow["extra1"] = "x"
            let overPropsKeyChecksResult = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": .array(Array(repeating: .object(overPropsScalarRow), count: 600))],
                schema: keyChecksSchema)
            let overPropsRows = overPropsKeyChecksResult["rows"]?.arrayValue ?? []
            #expect(overPropsRows.count == 600)
            #expect(overPropsRows[0].objectValue?["v"] == .null)
            #expect(overPropsRows[599].objectValue?["v"] == nil)

            // 10b. `backfillObject` iterates `min(arguments, properties)`: 600 rows each carrying
            // 500 undeclared extra keys plus declared nested `.object` (`child`) and `.array`
            // (`items`) properties spend O(properties.count) key checks per row instead of starving.
            var undeclaredRow = manyScalarRow
            undeclaredRow["child"] = [:]
            undeclaredRow["items"] = [[:]]
            let undeclaredKeysSchema: Value = [
                "type": "object",
                "properties": [
                    "rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": [
                                "child": [
                                    "type": "object",
                                    "properties": ["v": ["type": ["string", "null"]]],
                                    "required": ["v"],
                                ],
                                "items": [
                                    "type": "array",
                                    "items": [
                                        "type": "object",
                                        "properties": ["v": ["type": ["string", "null"]]],
                                        "required": ["v"],
                                    ],
                                ],
                            ],
                        ],
                    ]
                ],
            ]
            let undeclaredResult = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": .array(Array(repeating: .object(undeclaredRow), count: 600))],
                schema: undeclaredKeysSchema)
            let undeclaredRows = undeclaredResult["rows"]?.arrayValue ?? []
            #expect(undeclaredRows.count == 600)
            #expect(undeclaredRows[0].objectValue?["child"] == ["v": .null])
            #expect(undeclaredRows[0].objectValue?["items"] == [["v": .null]])
            #expect(undeclaredRows[599].objectValue?["child"] == ["v": .null])
            #expect(undeclaredRows[599].objectValue?["items"] == [["v": .null]])

            // 10c. Lazy copy and flat-schema fast path: an unchanged 70,000-element array (exceeding
            // `maxVisitedArgumentNodes`) returns cleanly without tail copying, while a mutated array
            // preserves unmodified elements; flat schemas without valid `properties` return in O(1).
            let largeUnchangedSchema: Value = [
                "type": "object",
                "properties": [
                    "rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": ["v": ["type": ["string", "null"]]],
                            "required": ["v"],
                        ],
                    ]
                ],
            ]
            let seventyThousandPresent = Array(repeating: Value.object(["v": "ok"]), count: 70_000)
            let unchangedOut = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": .array(seventyThousandPresent)],
                schema: largeUnchangedSchema)
            #expect(unchangedOut["rows"]?.arrayValue?.count == 70_000)
            #expect(unchangedOut["rows"]?.arrayValue?.last == ["v": "ok"])

            var firstOmitted = Array(repeating: Value.object(["v": "ok"]), count: 10)
            firstOmitted[0] = [:]
            let mutatedOut = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": .array(firstOmitted)],
                schema: largeUnchangedSchema)
            #expect(mutatedOut["rows"]?.arrayValue?.first == ["v": .null])
            #expect(mutatedOut["rows"]?.arrayValue?.last == ["v": "ok"])

            let undeclaredContainerArgs: [String: Value] = ["extra": ["nested": [1, 2, 3]]]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: undeclaredContainerArgs, schema: ["type": "object"])
                    == undeclaredContainerArgs)
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: undeclaredContainerArgs,
                    schema: ["type": "object", "properties": [:]])
                    == undeclaredContainerArgs)
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: undeclaredContainerArgs,
                    schema: ["type": "object", "properties": ["declared": ["type": "string"]]])
                    == undeclaredContainerArgs)

            // Exact `maxNodes` (1,024 vs 1,025) boundary on the flat-schema root fast path.
            var maxNodeProps: [String: Value] = ["p0": ["type": ["string", "null"]]]
            for i in 1..<JSONSchemaConverter.maxNodes {
                maxNodeProps["p\(i)"] = ["type": "string"]
            }
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: [:],
                    schema: ["type": "object", "properties": .object(maxNodeProps), "required": ["p0"]])
                    == ["p0": .null])
            maxNodeProps["p\(JSONSchemaConverter.maxNodes)"] = ["type": "string"]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: [:],
                    schema: ["type": "object", "properties": .object(maxNodeProps), "required": ["p0"]])
                    == [:])

            // Flat-schema fast path `arguments.count > props.count` branch: undeclared containers
            // alone stay unchanged, while declared nested `.object` and `.array` properties still
            // fall through and backfill.
            let manyUndeclaredContainers: [String: Value] = [
                "extra1": ["nested": 1],
                "extra2": [1, 2, 3],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: manyUndeclaredContainers,
                    schema: ["type": "object", "properties": ["declared": ["type": "string"]]])
                    == manyUndeclaredContainers)

            let flatNestedRootSchema: Value = [
                "type": "object",
                "properties": [
                    "obj": [
                        "type": "object",
                        "properties": ["v": ["type": ["string", "null"]]],
                        "required": ["v"],
                    ],
                    "arr": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": ["v": ["type": ["string", "null"]]],
                            "required": ["v"],
                        ],
                    ],
                ],
            ]
            let flatNestedObjOut = JSONSchemaConverter.backfillRequiredNulls(
                in: ["e1": "x", "e2": "y", "e3": "z", "obj": [:]],
                schema: flatNestedRootSchema)
            #expect(flatNestedObjOut["obj"] == ["v": .null])
            let flatNestedArrOut = JSONSchemaConverter.backfillRequiredNulls(
                in: ["e1": "x", "e2": "y", "e3": "z", "arr": [[:]]],
                schema: flatNestedRootSchema)
            #expect(flatNestedArrOut["arr"] == [["v": .null]])

            // 11. `maxDepth` (32) exact boundaries for nested objects (32 vs 33) and nested arrays (31 vs 32).
            func nestedObjectBackfill(levels: Int) -> Value? {
                var schema: Value = [
                    "type": "object",
                    "properties": ["v": ["type": ["string", "null"]]],
                    "required": ["v"],
                ]
                var args: [String: Value] = [:]
                for _ in 0..<levels {
                    schema = ["type": "object", "properties": ["c": schema]]
                    args = ["c": .object(args)]
                }
                let out = JSONSchemaConverter.backfillRequiredNulls(in: args, schema: schema)
                var cursor: Value? = .object(out)
                for _ in 0..<levels { cursor = cursor?.objectValue?["c"] }
                return cursor
            }
            #expect(nestedObjectBackfill(levels: 32) == ["v": .null])
            #expect(nestedObjectBackfill(levels: 33) == [:])

            func nestedArrayBackfill(arrayLevels: Int) -> Value? {
                var schema: Value = [
                    "type": "object",
                    "properties": ["v": ["type": ["string", "null"]]],
                    "required": ["v"],
                ]
                var args: Value = [:]
                for _ in 0..<arrayLevels {
                    schema = ["type": "array", "items": schema]
                    args = [args]
                }
                let rootSchema: Value = ["type": "object", "properties": ["a": schema]]
                let out = JSONSchemaConverter.backfillRequiredNulls(in: ["a": args], schema: rootSchema)
                var cursor: Value? = out["a"]
                for _ in 0..<arrayLevels { cursor = cursor?.arrayValue?.first }
                return cursor
            }
            #expect(nestedArrayBackfill(arrayLevels: 31) == ["v": .null])
            #expect(nestedArrayBackfill(arrayLevels: 32) == [:])
        }

        @Test("Backfill memoizes inline arrays, recursive $ref trees, and isolates wrapped $ref plans")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func backfillPlanMemoizationAndIsolation() {
            // 1D inline array of 2,000 objects omitting a complex inline nullable property:
            // hoisting the inline element plan prevents re-resolving and re-checking per element.
            var deepChoice: Value = ["type": ["string", "null"]]
            for _ in 0..<20 {
                deepChoice = ["anyOf": [["type": "integer"], deepChoice]]
            }
            let arraySchema: Value = [
                "type": "object",
                "properties": [
                    "rows": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": ["note": deepChoice, "id": ["type": "integer"]],
                            "required": ["note", "id"],
                        ],
                    ]
                ],
            ]
            let rows: [Value] = (0..<2_000).map { ["id": .int($0)] }
            let filledArray = JSONSchemaConverter.backfillRequiredNulls(
                in: ["rows": .array(rows)], schema: arraySchema)
            let filledRows = filledArray["rows"]?.arrayValue ?? []
            #expect(filledRows.count == 2_000)
            #expect(filledRows.first == ["id": 0, "note": .null])
            #expect(filledRows.last == ["id": 1999, "note": .null])

            // 2D inline array (40 x 40) reuses hoisted inner & outer plans across every cell.
            let gridSchema: Value = [
                "type": "object",
                "properties": [
                    "grid": [
                        "type": "array",
                        "items": [
                            "type": "array",
                            "items": [
                                "type": "object",
                                "properties": ["v": ["type": ["string", "null"]]],
                                "required": ["v"],
                            ],
                        ],
                    ]
                ],
            ]
            let grid: [Value] = Array(repeating: .array(Array(repeating: .object([:]), count: 40)), count: 40)
            let filledGrid = JSONSchemaConverter.backfillRequiredNulls(
                in: ["grid": .array(grid)], schema: gridSchema)
            #expect(filledGrid["grid"]?.arrayValue?.count == 40)
            #expect(filledGrid["grid"]?.arrayValue?[39].arrayValue?[39] == ["v": .null])

            // Recursive `$ref` tree (`#/$defs/Node` with `children` array) and self-referential root `"#"`.
            let treeSchema: Value = [
                "type": "object",
                "properties": [
                    "label": ["type": ["string", "null"]],
                    "children": ["type": "array", "items": ["$ref": "#"]],
                ],
                "required": ["label"],
            ]
            let leaf: Value = [:]
            let mid: Value = ["children": .array(Array(repeating: leaf, count: 10))]
            let rootTree: [String: Value] = ["children": .array(Array(repeating: mid, count: 10))]
            let filledTree = JSONSchemaConverter.backfillRequiredNulls(in: rootTree, schema: treeSchema)
            #expect(filledTree["label"] == .null)
            #expect(filledTree["children"]?.arrayValue?[9].objectValue?["label"] == .null)
            #expect(
                filledTree["children"]?.arrayValue?[9].objectValue?["children"]?.arrayValue?[9]
                    == ["label": .null])

            // Recursive `$defs` tree (`#/$defs/Node`) exercises local pointer resolution and
            // `planByPointer["/$defs/Node"]` reuse across every tree node.
            let defsTreeSchema: Value = [
                "type": "object",
                "properties": ["root": ["$ref": "#/$defs/Node"]],
                "$defs": [
                    "Node": [
                        "type": "object",
                        "properties": [
                            "label": ["type": ["string", "null"]],
                            "children": ["type": "array", "items": ["$ref": "#/$defs/Node"]],
                        ],
                        "required": ["label"],
                    ]
                ],
            ]
            let filledDefsTree = JSONSchemaConverter.backfillRequiredNulls(
                in: ["root": .object(rootTree)], schema: defsTreeSchema)
            let rootNode = filledDefsTree["root"]?.objectValue
            #expect(rootNode?["label"] == .null)
            #expect(rootNode?["children"]?.arrayValue?[9].objectValue?["label"] == .null)
            #expect(
                rootNode?["children"]?.arrayValue?[9].objectValue?["children"]?.arrayValue?[9]
                    == ["label": .null])

            // Wrapped `$ref` with merged sibling properties must NOT pollute plain `$ref` target plan
            // (tested in both key orders: wrapper-first and plain-first).
            let isolationSchema: Value = [
                "type": "object",
                "properties": [
                    "a_wrapped": [
                        "properties": ["extra": ["type": ["string", "null"]]],
                        "required": ["extra"],
                        "anyOf": [["type": "null"], ["$ref": "#/$defs/Leaf"]],
                    ],
                    "b_plain": ["$ref": "#/$defs/Leaf"],
                    "c_wrapped": [
                        "properties": ["extra2": ["type": ["string", "null"]]],
                        "required": ["extra2"],
                        "anyOf": [["type": "null"], ["$ref": "#/$defs/Leaf"]],
                    ],
                ],
                "$defs": [
                    "Leaf": [
                        "type": "object",
                        "properties": ["base": ["type": ["string", "null"]]],
                        "required": ["base"],
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(
                    in: ["a_wrapped": [:], "b_plain": [:], "c_wrapped": [:]],
                    schema: isolationSchema)
                    == [
                        "a_wrapped": ["base": .null, "extra": .null],
                        "b_plain": ["base": .null],
                        "c_wrapped": ["base": .null, "extra2": .null],
                    ])

            // Multi-level nested single-choice wrappers preserve all ancestor required keys.
            let nestedWrappers: Value = [
                "type": "object",
                "properties": [
                    "p": [
                        "properties": ["outer": ["type": ["string", "null"]]],
                        "required": ["outer"],
                        "anyOf": [
                            ["type": "null"],
                            [
                                "properties": ["mid": ["type": ["string", "null"]]],
                                "required": ["mid"],
                                "oneOf": [
                                    [
                                        "type": "object",
                                        "properties": ["leaf": ["type": ["string", "null"]]],
                                        "required": ["leaf"],
                                    ]
                                ],
                            ],
                        ],
                    ]
                ],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["p": [:]], schema: nestedWrappers)
                    == ["p": ["outer": .null, "mid": .null, "leaf": .null]])

            // Flat schema without `required` or nested containers takes the zero-allocation fast path.
            let flatSchema: Value = [
                "type": "object",
                "properties": ["x": ["type": "string"], "y": ["type": "integer"]],
            ]
            #expect(
                JSONSchemaConverter.backfillRequiredNulls(in: ["x": "hello", "y": 42], schema: flatSchema)
                    == ["x": "hello", "y": 42])
        }

        @Test(
            "Schemas the bridge cannot express throw with their pointer",
            arguments: [
                (Value.string("x"), ""),
                (["type": "string"], ""),
                (["type": ["object", "null"]], ""),
                (["type": "object", "properties": ["a": false]], "/properties/a"),
                (["type": "object", "properties": ["a": 42]], "/properties/a"),
                (["type": "object", "properties": ["a": ["allOf": []]]], "/properties/a/allOf"),
                (
                    ["type": "object", "properties": ["a": ["allOf": [["type": "string"], ["minLength": 1]]]]],
                    "/properties/a/allOf"
                ),
                (["type": "object", "properties": ["a": ["anyOf": []]]], "/properties/a/anyOf"),
                (["type": "object", "properties": ["a": ["anyOf": [["type": "null"]]]]], "/properties/a"),
                (["type": "object", "properties": ["a": ["enum": "x"]]], "/properties/a/enum"),
                (["type": "object", "properties": ["a": ["enum": [nil]]]], "/properties/a"),
                (["type": "object", "properties": ["a": ["const": nil]]], "/properties/a/const"),
                (["type": "object", "properties": ["a": ["type": [1]]]], "/properties/a/type"),
                (["type": "object", "properties": ["a": ["type": 1]]], "/properties/a/type"),
                (["type": "object", "properties": ["a": ["type": "date"]]], "/properties/a/type"),
                (["type": "object", "properties": ["a": ["type": "null"]]], "/properties/a"),
                (["type": "object", "properties": ["a": ["type": "integer", "minimum": 5, "maximum": 1]]], "/properties/a"),
                (["type": "object", "properties": ["a": ["type": "number", "minimum": 5, "maximum": 1]]], "/properties/a"),
                (["type": "object", "properties": ["a": ["type": "array", "minItems": 3, "maxItems": 1]]], "/properties/a"),
                (["type": "object", "properties": ["a": ["type": "array", "minItems": 10_000]]], "/properties/a/minItems"),
                (["type": "object", "properties": ["a": ["$ref": 1]]], "/properties/a/$ref"),
                (["type": "object", "properties": ["a": ["$ref": "https://example.com/schema"]]], "/properties/a/$ref"),
                (["type": "object", "properties": ["a/b": ["$ref": "#/$defs/Missing"]]], "/properties/a~1b/$ref"),
                (
                    [
                        "type": "object",
                        "properties": ["a": ["$ref": "#/$defs/List"]],
                        "$defs": ["List": ["type": "array", "items": ["$ref": "#/$defs/List"]]],
                    ],
                    "/$defs/List/items/$ref"
                ),
            ] as [(Value, String)])
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func unsupported(schema: Value, pointer: String) throws {
            let error = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try GenerationSchema(jsonSchema: schema, name: "t")
            }
            #expect(error?.pointer == pointer)
        }

        @Test("The macOS 26 and macOS 27 encodings of one schema normalize alike")
        func normalizationOfEncodings() {
            // macOS 27: string enums and consts inline.
            let inline: Value = [
                "type": "object",
                "properties": [
                    "choice": ["type": "string", "enum": ["a", "b"]],
                    "fixed": ["const": "k"],
                    "either": ["$ref": "#/$defs/t.either", "description": "Either"],
                ],
                "$defs": ["t.either": ["anyOf": [["type": "string"], ["type": "integer"]], "description": "Either"]],
            ]
            // macOS 26: a named string enum, a one-value enum, no description beside a $ref.
            let named: Value = [
                "type": "object",
                "properties": [
                    "choice": ["$ref": "#/$defs/t.choice"],
                    "fixed": ["type": "string", "enum": ["k"]],
                    "either": ["$ref": "#/$defs/t.either"],
                ],
                "$defs": [
                    "t.choice": ["type": "string", "enum": ["a", "b"], "title": "t.choice"],
                    "t.either": ["anyOf": [["type": "string"], ["type": "integer"]], "description": "Either"],
                ],
            ]
            // A string enum written as a choice of constants.
            let constants: Value = [
                "type": "object",
                "properties": ["choice": ["$ref": "#/$defs/t.choice"]],
                "$defs": ["t.choice": ["anyOf": [["const": "a"], ["const": "b"]], "title": "t.choice"]],
            ]
            let expectedChoice: Value = ["type": "string", "enum": ["a", "b"]]
            for schema in [inline, named, constants] {
                let result = normalized(schema)
                #expect(property("choice", of: result) == expectedChoice, "\(result)")
                #expect(result.objectValue?["$defs"]?.objectValue?["t.choice"] == nil)
            }
            for schema in [inline, named] {
                let result = normalized(schema)
                #expect(property("fixed", of: result) == ["type": "string", "enum": ["k"]])
                #expect(property("either", of: result)?.objectValue?["$ref"] == "#/$defs/t.either")
                #expect(description(ofProperty: "either", in: result) == "Either")
            }
            // Integer enums, plain strings and other choices are left as they are.
            let untouched: Value = [
                "type": "object",
                "properties": [
                    "n": ["type": "integer", "enum": [1, 2]],
                    "s": ["type": "string"],
                    "c": ["anyOf": [["type": "string"], ["type": "integer"]]],
                ],
            ]
            #expect(normalized(untouched) == untouched)

            // Dependency `anyOf` object branches are hoisted into `$defs` on macOS 27 and
            // inlined inside `$defs["Node"]["anyOf"]` on macOS 26 / iOS 26.
            let hoistedBranch: Value = [
                "type": "object",
                "properties": ["root": ["$ref": "#/$defs/Node"]],
                "$defs": [
                    "Node": ["anyOf": [["$ref": "#/$defs/Node.0"], ["$ref": "#/$defs/Node.1"]]],
                    "Node.0": [
                        "type": "object",
                        "properties": ["next": ["$ref": "#/$defs/Node"]],
                        "required": ["next"],
                    ],
                    "Node.1": ["type": "object", "properties": ["leaf": ["type": "string"]]],
                ],
            ]
            let inlinedBranch: Value = [
                "type": "object",
                "properties": ["root": ["$ref": "#/$defs/Node"]],
                "$defs": [
                    "Node": [
                        "anyOf": [
                            [
                                "type": "object",
                                "properties": ["next": ["$ref": "#/$defs/Node"]],
                                "required": ["next"],
                            ],
                            ["type": "object", "properties": ["leaf": ["type": "string"]]],
                        ]
                    ]
                ],
            ]
            #expect(objectDeclaring("next", in: hoistedBranch)?["required"] == ["next"])
            #expect(objectDeclaring("next", in: inlinedBranch)?["required"] == ["next"])
        }

        @Test("A Generable schema converts back to itself", arguments: ["FMWeatherQuery", "FMNode"])
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func generableRoundTrip(name: String) throws {
            let original = name == "FMNode" ? FMNode.generationSchema : FMWeatherQuery.generationSchema
            let value = try Value(encoding: original)
            #expect(try converted(value, name: name) == normalized(value))
        }

        // MARK: - Client

        @Test("Tool results, errors, unknown blocks, and descriptions format accurately")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func resultTextAndDescriptions() throws {
            let result = CallTool.Result(content: [
                .text("First"),
                .image(Data("hi".utf8), mimeType: "image/png"),
                .resource(.text("Second", uri: "file:///a.txt")),
                .resource(.binary(Data("hi".utf8), uri: "file:///b.bin")),
                .resourceLink(Resource(name: "c", uri: "file:///c.txt")),
                .audio(Data("hi".utf8), mimeType: "audio/wav"),
                .unknown(type: "custom", .object([:])),
            ])
            #expect(
                Client.LanguageModelTool.text(of: result)
                    == "First\n\nSecond\n\n[image: image/png]\n[resource: file:///b.bin]\n[resource: file:///c.txt]\n[audio: audio/wav]\n[custom]"
            )

            let structured = CallTool.Result(structuredContent: Value?.some(["city": "Zürich", "url": "https://a/b"]))
            #expect(Client.LanguageModelTool.text(of: structured) == #"{"city":"Zürich","url":"https://a/b"}"#)

            // When text is present, structuredContent is not duplicated.
            let both = CallTool.Result(
                content: [.text("Human text")],
                structuredContent: Value?.some(["city": "Zürich"]))
            #expect(Client.LanguageModelTool.text(of: both) == "Human text")

            // Error results are prefixed with "Error: ", with a non-empty fallback when empty.
            let errWithText = CallTool.Result(content: [.text("Bad city")], isError: true)
            #expect(Client.LanguageModelTool.text(of: errWithText) == "Error: Bad city")
            let emptyErr = CallTool.Result(content: [], isError: true)
            #expect(Client.LanguageModelTool.text(of: emptyErr) == "Error: Tool call failed.")

            // Description fallback chain and visibility check on LanguageModelTool.init.
            let client = Client(info: .init(name: "test", version: "1.0"))
            let schema: Value = ["type": "object"]
            let titleTool = MCP.Tool(name: "t1", description: nil, inputSchema: schema, title: "Title 1")
            #expect(try Client.LanguageModelTool(titleTool, client: client).description == "Title 1")
            let annotatedTool = MCP.Tool(
                name: "t2", description: nil, inputSchema: schema, annotations: .init(title: "Annotated"))
            #expect(try Client.LanguageModelTool(annotatedTool, client: client).description == "Annotated")
            let emptyDescTool = MCP.Tool(name: "t3", description: nil, inputSchema: schema)
            #expect(try Client.LanguageModelTool(emptyDescTool, client: client).description == "")

            var appOnly = MCP.Tool(name: "app_only", description: "App", inputSchema: schema)
            appOnly.ui = UIToolMetadata(resourceURI: "ui://app", visibility: [.app])
            let visibilityError = #expect(throws: MCPError.self) {
                try Client.LanguageModelTool(appOnly, client: client)
            }
            #expect(visibilityError?.code == -32602)
        }

        @Test(
            "The client offers tools, enforces approval, and backfills required-nullable arguments",
            arguments: [Client.Configuration.default, .handshake])
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func endToEnd(configuration: Client.Configuration) async throws {
            let weather = FMWeatherTool()
            var viewOnly = try MCP.Tool(FMEchoTool())
            viewOnly.ui = UIToolMetadata(resourceURI: "ui://echo", visibility: [.app])
            let unsupported = MCP.Tool(
                name: "unsupported", description: nil,
                inputSchema: ["type": "object", "properties": ["a": ["allOf": [["type": "string"], ["minLength": 1]]]]])
            let nullableSearch = MCP.Tool(
                name: "search",
                description: "Search with nullable limit and nested filter",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string"],
                        "limit": ["anyOf": [["type": "integer"], ["type": "null"]]],
                        "filter": ["$ref": "#/$defs/Filter"],
                        "clauses": ["type": "array", "items": ["$ref": "#/$defs/Filter"]],
                    ],
                    "required": ["query", "limit"],
                    "$defs": [
                        "Filter": [
                            "type": "object",
                            "properties": [
                                "field": ["type": "string"],
                                "cursor": ["type": ["string", "null"]],
                            ],
                            "required": ["field", "cursor"],
                        ]
                    ],
                ])
            let tools = [try MCP.Tool(weather), viewOnly, unsupported, nullableSearch]
            let recorder = ArgumentRecorder()

            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            let server = Server(info: .init(name: "test", version: "1.0"), capabilities: .init(tools: .init()))
            await server.setHandler(for: ListTools.self) { _, _ in .init(tools: tools) }
            await server.setHandler(for: CallTool.self) { params, _ in
                switch params.name {
                case weather.name:
                    return try await weather.call(params)
                case "search":
                    await recorder.record(params.arguments ?? [:])
                    return CallTool.Result(content: [.text("ok")])
                default:
                    throw MCPError.invalidParams("Unknown tool")
                }
            }
            try await server.start(transport: serverTransport)

            let client = Client(info: .init(name: "test", version: "1.0"), configuration: configuration)
            _ = try await client.connect(transport: clientTransport)

            let offered = try await client.listLanguageModelTools { tool, args in
                !(tool.name == "get_weather" && args["city"] == "Denied")
            }
            #expect(offered.map(\.name) == ["get_weather", "search"])
            let weatherTool = try #require(offered.first)
            #expect(weatherTool.description == "Forecast for a city")
            #expect(weatherTool.tool == tools[0])

            let answer = try await weatherTool.call(
                arguments: GeneratedContent(json: #"{"city": "Zürich", "units": "metric"}"#))
            #expect(try wireJSON(answer) == ["city": "Zürich", "high": 21.5])
            let failure = try await weatherTool.call(
                arguments: GeneratedContent(json: #"{"city": "Nowhere", "units": "metric"}"#))
            #expect(failure == "Error: No such city")
            let denied = try await weatherTool.call(
                arguments: GeneratedContent(json: #"{"city": "Denied", "units": "metric"}"#))
            #expect(denied == "Error: Tool call to get_weather was not approved.")
            await #expect(throws: MCPError.self) {
                try await weatherTool.call(arguments: GeneratedContent(kind: .array([])))
            }

            // Omitted required+nullable fields (top-level, `$ref` object, and array items) are backfilled with `.null`.
            let searchTool = try #require(offered.last)
            let searchAnswer = try await searchTool.call(
                arguments: GeneratedContent(
                    json: #"{"query": "shoes", "filter": {"field": "color"}, "clauses": [{"field": "size"}]}"#))
            #expect(searchAnswer == "ok")
            #expect(
                await recorder.recorded
                    == [
                        [
                            "query": "shoes",
                            "limit": .null,
                            "filter": ["field": "color", "cursor": .null],
                            "clauses": [["field": "size", "cursor": .null]],
                        ]
                    ])

            await client.disconnect()
            await server.stop()
        }

        @Test("listLanguageModelTools pages across cursors and stops on empty, repeated, or 100 pages")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func pagingAndCursorGuards() async throws {
            let schema: Value = ["type": "object"]
            let toolA = MCP.Tool(name: "a", description: "A", inputSchema: schema)
            let toolB = MCP.Tool(name: "b", description: "B", inputSchema: schema)

            // 1. Multi-page listing ending with an empty cursor.
            do {
                let counter = PageCounter()
                let (ct, st) = InMemoryTransport.makePair()
                let server = Server(info: .init(name: "test", version: "1.0"), capabilities: .init(tools: .init()))
                await server.setHandler(for: ListTools.self) { params, _ in
                    _ = await counter.record(params.cursor)
                    if params.cursor == nil {
                        return .init(tools: [toolA], nextCursor: "page2")
                    }
                    return .init(tools: [toolB], nextCursor: "")
                }
                try await server.start(transport: st)
                let client = Client(info: .init(name: "test", version: "1.0"))
                _ = try await client.connect(transport: ct)
                let listed = try await client.listLanguageModelTools()
                #expect(listed.map(\.name) == ["a", "b"])
                #expect(await counter.cursors == [nil, "page2"])
                await client.disconnect()
                await server.stop()
            }

            // 2. Repeated cursor stops immediately without duplicating tools.
            do {
                let counter = PageCounter()
                let (ct, st) = InMemoryTransport.makePair()
                let server = Server(info: .init(name: "test", version: "1.0"), capabilities: .init(tools: .init()))
                await server.setHandler(for: ListTools.self) { params, _ in
                    _ = await counter.record(params.cursor)
                    return .init(tools: [toolA], nextCursor: "same")
                }
                try await server.start(transport: st)
                let client = Client(info: .init(name: "test", version: "1.0"))
                _ = try await client.connect(transport: ct)
                let listed = try await client.listLanguageModelTools()
                #expect(listed.map(\.name) == ["a"])
                #expect(await counter.calls == 2)
                await client.disconnect()
                await server.stop()
            }

            // 3. Unique cursors stop at `Client.maxListingPages` (100).
            do {
                let counter = PageCounter()
                let (ct, st) = InMemoryTransport.makePair()
                let server = Server(info: .init(name: "test", version: "1.0"), capabilities: .init(tools: .init()))
                await server.setHandler(for: ListTools.self) { params, _ in
                    let n = await counter.record(params.cursor)
                    return .init(tools: [MCP.Tool(name: "t\(n)", description: nil, inputSchema: schema)], nextCursor: "c\(n)")
                }
                try await server.start(transport: st)
                let client = Client(info: .init(name: "test", version: "1.0"))
                _ = try await client.connect(transport: ct)
                let listed = try await client.listLanguageModelTools()
                #expect(listed.count == 100)
                #expect(await counter.calls == 100)
                await client.disconnect()
                await server.stop()
            }
        }

        @Test("GenerationSchema.JSONSchemaError is Hashable with typed open Reason and pattern matching")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func jsonSchemaErrorReasonAndHashable() throws {
            let a = GenerationSchema.JSONSchemaError(
                pointer: "/properties/x", reason: .invalidBounds, message: "min > max")
            let b = GenerationSchema.JSONSchemaError(
                pointer: "/properties/x", reason: .invalidBounds, message: "min > max")
            #expect(a == b)
            #expect(Set([a, b]).count == 1)
            #expect(a.description == "/properties/x: min > max")
            #expect(a.errorDescription == a.description)
            #expect(GenerationSchema.JSONSchemaError.Reason.invalidBounds ~= a)
            #expect(!(GenerationSchema.JSONSchemaError.Reason.tooLarge ~= a))
            let literalReason: GenerationSchema.JSONSchemaError.Reason = "invalidBounds"
            #expect(literalReason == .invalidBounds)

            do {
                _ = try GenerationSchema(jsonSchema: ["type": "string"], name: "t")
                Issue.record("Expected invalidRoot error")
            } catch GenerationSchema.JSONSchemaError.Reason.invalidRoot {
                // Matched via Reason.~=
            }

            let invalidSchemaErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try GenerationSchema(jsonSchema: ["allOf": []], name: "t")
            }
            #expect(invalidSchemaErr?.reason == .invalidSchema)

            let unsupportedErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try GenerationSchema(
                    jsonSchema: ["allOf": [["type": "object"], ["type": "object"]]], name: "t")
            }
            #expect(unsupportedErr?.reason == .unsupportedKeyword)

            let invalidRefErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try GenerationSchema(
                    jsonSchema: ["type": "object", "properties": ["x": ["$ref": "#/$defs/Missing"]]], name: "t")
            }
            #expect(invalidRefErr?.reason == .invalidReference)

            let invalidBoundsErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try GenerationSchema(
                    jsonSchema: [
                        "type": "object",
                        "properties": ["x": ["type": "array", "items": ["type": "string"], "minItems": 5, "maxItems": 2]],
                    ], name: "t")
            }
            #expect(invalidBoundsErr?.reason == .invalidBounds)

            var deep: Value = ["type": "string"]
            for _ in 0..<40 {
                deep = ["type": "object", "properties": ["n": deep]]
            }
            let tooDeepErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try GenerationSchema(jsonSchema: deep, name: "t")
            }
            #expect(tooDeepErr?.reason == .tooDeep)

            // Boolean root schemas and boolean false subschemas classify accurately (F4, F5).
            let boolTrueRootErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try GenerationSchema(jsonSchema: .bool(true), name: "t")
            }
            #expect(boolTrueRootErr?.reason == .invalidRoot)

            let boolFalseRootErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try GenerationSchema(jsonSchema: .bool(false), name: "t")
            }
            #expect(boolFalseRootErr?.reason == .unsupportedKeyword)
            #expect(boolFalseRootErr?.message == "The schema false accepts no value")

            let nonSchemaRootErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try GenerationSchema(jsonSchema: .int(42), name: "t")
            }
            #expect(nonSchemaRootErr?.reason == .invalidSchema)

            let boolFalseSubschemaErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                _ = try GenerationSchema(
                    jsonSchema: ["type": "object", "properties": ["x": .bool(false)]], name: "t")
            }
            #expect(boolFalseSubschemaErr?.reason == .unsupportedKeyword)
        }

        @Test("Tool.call(_:) and arguments(as:) rethrow MCPError.invalidParams and CancellationError from custom init")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func customInitRethrowsMCPErrorAndCancellation() async throws {
            struct ThrowingArguments: Generable {
                static var generationSchema: GenerationSchema {
                    try! GenerationSchema(root: DynamicGenerationSchema(name: "ThrowingArguments", properties: []), dependencies: [])
                }
                var generatedContent: GeneratedContent { GeneratedContent(properties: [:]) }
                init(_ content: GeneratedContent) throws {
                    let mode: String? = try content.value(forProperty: "mode")
                    if mode == "cancel" {
                        throw CancellationError()
                    }
                    throw MCPError.invalidParams("Custom invalidParams detail")
                }
            }
            struct ThrowingArgsTool: FoundationModels.Tool {
                let name = "throwing_args"
                let description = "Tool with custom throwing Arguments init"
                func call(arguments: ThrowingArguments) async throws -> String { "unreachable" }
            }

            let invalidParamsCall = CallTool.Parameters(name: "throwing_args", arguments: ["mode": "invalid"])
            let cancelCall = CallTool.Parameters(name: "throwing_args", arguments: ["mode": "cancel"])

            let directInvalid = #expect(throws: MCPError.self) {
                _ = try invalidParamsCall.arguments(as: ThrowingArguments.self)
            }
            #expect(directInvalid == .invalidParams("Custom invalidParams detail"))
            #expect(throws: CancellationError.self) {
                _ = try cancelCall.arguments(as: ThrowingArguments.self)
            }

            let tool = ThrowingArgsTool()
            let toolInvalid = await #expect(throws: MCPError.self) {
                _ = try await tool.call(invalidParamsCall)
            }
            #expect(toolInvalid == .invalidParams("Custom invalidParams detail"))
            await #expect(throws: CancellationError.self) {
                _ = try await tool.call(cancelCall)
            }

            // End-to-end through Server.addTool: custom MCPError.invalidParams propagates as a protocol error (-32602).
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            let server = Server(info: .init(name: "fm-test", version: "1.0"))
            try await server.addTool(tool)
            try await server.start(transport: serverTransport)
            let client = Client(info: .init(name: "fm-client", version: "1.0"))
            _ = try await client.connect(transport: clientTransport)
            defer { Task { await client.disconnect(); await server.stop() } }

            let serverInvalid = await #expect(throws: MCPError.self) {
                _ = try await client.callTool(name: "throwing_args", arguments: ["mode": "invalid"])
            }
            #expect(serverInvalid == .invalidParams("Custom invalidParams detail"))
        }

        @Test("arguments(as:) sanitizes tool names and omits raw errors and integer literals in -32602")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func argumentsSanitizesInvalidParamsErrors() async throws {
            struct CustomDecodeFailure: Error {
                let internalDetail: String
            }
            struct LocalizedDecodeFailure: LocalizedError {
                var errorDescription: String? { "internal localized decode detail" }
            }
            struct FailingCustomArguments: ConvertibleFromGeneratedContent {
                init(_ content: GeneratedContent) throws {
                    let mode: String? = try content.value(forProperty: "mode")
                    switch mode {
                    case "localized":
                        throw LocalizedDecodeFailure()
                    case "nserror":
                        throw NSError(
                            domain: "InternalDecodeDomain",
                            code: 42,
                            userInfo: [NSLocalizedDescriptionKey: "internal ns detail"])
                    default:
                        throw CustomDecodeFailure(internalDetail: "internal-state-token")
                    }
                }
            }

            let rawControlName = "tool\r\nname\u{0000}"
            let expectedControlName = "tool??name?"
            let nonASCIIName = "café"
            let expectedNonASCIIName = "caf?"
            let overlongName = String(repeating: "a", count: 140)
            let expectedOverlongName = String(repeating: "a", count: 128) + "..."

            // 1. Custom non-MCPError, LocalizedError, and bridged NSError do not leak error dumps or control chars.
            for mode in ["custom", "localized", "nserror"] {
                let params = CallTool.Parameters(name: rawControlName, arguments: ["mode": .string(mode)])
                let error = #expect(throws: MCPError.self) {
                    _ = try params.arguments(as: FailingCustomArguments.self)
                }
                #expect(error == .invalidParams("Invalid arguments for tool '\(expectedControlName)'."))
                let description = error?.errorDescription ?? ""
                #expect(!description.contains("CustomDecodeFailure"))
                #expect(!description.contains("LocalizedDecodeFailure"))
                #expect(!description.contains("internal-state-token"))
                #expect(!description.contains("internal localized decode detail"))
                #expect(!description.contains("InternalDecodeDomain"))
                #expect(!description.contains("internal ns detail"))
                #expect(!description.contains("\r"))
                #expect(!description.contains("\n"))
                #expect(!description.contains("\u{0000}"))
            }

            // 2. Non-ASCII and overlong tool names are sanitized and truncated.
            let nonASCIIError = #expect(throws: MCPError.self) {
                _ = try CallTool.Parameters(name: nonASCIIName, arguments: ["city": 123])
                    .arguments(as: FMWeatherQuery.self)
            }
            #expect(nonASCIIError == .invalidParams("Invalid arguments for tool '\(expectedNonASCIIName)'."))

            let overlongError = #expect(throws: MCPError.self) {
                _ = try CallTool.Parameters(name: overlongName, arguments: ["city": 123])
                    .arguments(as: FMWeatherQuery.self)
            }
            #expect(overlongError == .invalidParams("Invalid arguments for tool '\(expectedOverlongName)'."))

            // 3. @Generable mismatch omits GeneratedContent diagnostics and echoed argument payloads.
            let mismatchPayload = "sentinel-argument-payload"
            let mismatchError = #expect(throws: MCPError.self) {
                _ = try CallTool.Parameters(
                    name: "get_weather",
                    arguments: ["city": 123, "units": .string(mismatchPayload)]
                ).arguments(as: FMWeatherQuery.self)
            }
            #expect(mismatchError == .invalidParams("Invalid arguments for tool 'get_weather'."))
            let mismatchDescription = mismatchError?.errorDescription ?? ""
            #expect(!mismatchDescription.contains("GeneratedContent"))
            #expect(!mismatchDescription.contains(mismatchPayload))
            #expect(!mismatchDescription.contains("123"))

            // 4. Out-of-precision Int omits the raw integer literal and sanitizes the tool name.
            #if _pointerBitWidth(_64)
                let oversizedPositive = (1 << 53) + 1
                let oversizedNegative = -((1 << 53) + 1)
                for oversized in [oversizedPositive, oversizedNegative] {
                    let precisionError = #expect(throws: MCPError.self) {
                        _ = try CallTool.Parameters(
                            name: rawControlName,
                            arguments: ["id": .int(oversized)]
                        ).arguments(as: FMLargeIDArguments.self)
                    }
                    #expect(
                        precisionError
                            == .invalidParams(
                                "Invalid arguments for tool '\(expectedControlName)': integer exceeds exact Double precision."
                            ))
                    let precisionDescription = precisionError?.errorDescription ?? ""
                    #expect(!precisionDescription.contains("\(oversized)"))
                }
            #endif

            // 5. Non-finite Double sanitizes the tool name and matches Server.decodeFoundationModelsArguments.
            for nonFinite in [Double.nan, .infinity, -.infinity] {
                let nonFiniteError = #expect(throws: MCPError.self) {
                    _ = try CallTool.Parameters(
                        name: rawControlName,
                        arguments: ["id": .double(nonFinite)]
                    ).arguments(as: FMLargeIDArguments.self)
                }
                #expect(
                    nonFiniteError
                        == .invalidParams(
                            "Invalid arguments for tool '\(expectedControlName)': non-finite number is not valid JSON."
                        ))
            }

            // 6. End-to-end JSON-RPC -32602 through a low-level CallTool handler carries sanitized message and data.detail.
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            let server = Server(
                info: .init(name: "fm-sanitize-server", version: "1.0"),
                capabilities: .init(tools: .init()))
            await server.setHandler(for: CallTool.self) { params, _ in
                if params.name.hasPrefix("custom") {
                    _ = try params.arguments(as: FailingCustomArguments.self)
                } else if params.name.hasPrefix("weather") {
                    _ = try params.arguments(as: FMWeatherQuery.self)
                } else {
                    _ = try params.arguments(as: FMLargeIDArguments.self)
                }
                return CallTool.Result(content: [.text("ok")])
            }
            try await server.start(transport: serverTransport)
            let client = Client(info: .init(name: "fm-sanitize-client", version: "1.0"))
            _ = try await client.connect(transport: clientTransport)

            let wireCustom = await #expect(throws: MCPError.self) {
                _ = try await client.callTool(name: "custom\r\ntool", arguments: ["mode": "custom"])
            }
            #expect(wireCustom == .invalidParams("Invalid arguments for tool 'custom??tool'."))
            #expect(wireCustom?.data == ["detail": .string("Invalid arguments for tool 'custom??tool'.")])

            let wireGenerable = await #expect(throws: MCPError.self) {
                _ = try await client.callTool(
                    name: "weather\r\ntool",
                    arguments: ["city": 123, "units": .string(mismatchPayload)])
            }
            #expect(wireGenerable == .invalidParams("Invalid arguments for tool 'weather??tool'."))
            #expect(wireGenerable?.data == ["detail": .string("Invalid arguments for tool 'weather??tool'.")])

            #if _pointerBitWidth(_64)
                let oversized = (1 << 53) + 1
                let wirePrecision = await #expect(throws: MCPError.self) {
                    _ = try await client.callTool(name: "id\r\ntool", arguments: ["id": .int(oversized)])
                }
                #expect(
                    wirePrecision
                        == .invalidParams(
                            "Invalid arguments for tool 'id??tool': integer exceeds exact Double precision."
                        ))
                #expect(
                    wirePrecision?.data
                        == [
                            "detail": .string(
                                "Invalid arguments for tool 'id??tool': integer exceeds exact Double precision."
                            )
                        ])
            #endif

            await client.disconnect()
            await server.stop()

            // 7. Server.decodeFoundationModelsArguments shares sanitization and uses explicit toolName (not params.name).
            let mismatchedParams = CallTool.Parameters(name: "client_supplied_name", arguments: ["mode": "custom"])
            let serverDecoded = try Server.decodeFoundationModelsArguments(
                mismatchedParams,
                as: FailingCustomArguments.self,
                toolName: rawControlName)
            guard case .failure(let serverErrorResult) = serverDecoded else {
                Issue.record("Expected sanitized failure result from Server.decodeFoundationModelsArguments")
                return
            }
            #expect(serverErrorResult.isError)
            #expect(serverErrorResult.content == [.text("Invalid arguments for tool '\(expectedControlName)'.")])
        }

        @Test("Multi-branch anyOf and oneOf propagate branch nullability to required properties")
        @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
        func multiBranchChoicePropagatesBranchNullability() throws {
            for keyword in ["anyOf", "oneOf"] {
                let doc: Value = [
                    "type": "object",
                    "properties": [
                        "typedNull": [keyword: [["type": ["string", "null"]], ["type": "integer"]]],
                        "multiTypeNull": [keyword: [["type": ["string", "boolean", "null"]], ["type": "integer"]]],
                        "refNull": [keyword: [["$ref": "#/$defs/NullableStr"], ["type": "integer"]]],
                        "refNullableUnion": [keyword: [["$ref": "#/$defs/NullableUnion"], ["type": "boolean"]]],
                        "enumNull": [keyword: [["enum": ["a", "b", .null]], ["type": "integer"]]],
                        "nestedChoiceNull": [
                            keyword: [[keyword: [["type": "string"], ["type": "null"]]], ["type": "integer"]]
                        ],
                        "allOfNull": [keyword: [["allOf": [["type": ["string", "null"]]]], ["type": "integer"]]],
                        "mergedObjNull": [
                            "properties": ["shared": ["type": "string"]],
                            keyword: [
                                ["type": ["object", "null"], "properties": ["a": ["type": "string"]]],
                                ["type": "object", "properties": ["b": ["type": "integer"]]],
                            ],
                        ],
                        "nonNullableControl": [keyword: [["type": "string"], ["type": "integer"]]],
                    ],
                    "required": [
                        "typedNull", "multiTypeNull", "refNull", "refNullableUnion",
                        "enumNull", "nestedChoiceNull", "allOfNull", "mergedObjNull",
                        "nonNullableControl",
                    ],
                    "$defs": [
                        "NullableStr": ["type": ["string", "null"]],
                        "NullableUnion": [keyword: [["type": ["string", "null"]], ["type": "integer"]]],
                    ],
                ]
                let schema = try converted(doc)
                #expect(schema.objectValue?["required"] == ["nonNullableControl"])

                let backfilled = JSONSchemaConverter.backfillRequiredNulls(
                    in: ["nonNullableControl": "ok"], schema: doc)
                #expect(
                    backfilled == [
                        "typedNull": .null,
                        "multiTypeNull": .null,
                        "refNull": .null,
                        "refNullableUnion": .null,
                        "enumNull": .null,
                        "nestedChoiceNull": .null,
                        "allOfNull": .null,
                        "mergedObjNull": .null,
                        "nonNullableControl": "ok",
                    ])

                // Self-recursive named multi-branch choice where the recursive object branch appears
                // BEFORE the nullable branch: `classifyNamedTarget` must reserve `nullable: true`
                // so the recursive `required` property `"next"` is optional too.
                let nullableBranches: [Value] = [
                    ["type": ["string", "null"]],
                    ["enum": ["leaf", .null]],
                    [keyword: [["type": "string"], ["type": "null"]]],
                    ["allOf": [["type": ["string", "null"]]]],
                    ["$ref": "#/$defs/NullableLeaf"],
                    ["$ref": "#/$defs/NullableUnionLeaf"],
                ]
                for nullableBranch in nullableBranches {
                    let recursiveDoc: Value = [
                        "type": "object",
                        "properties": ["root": ["$ref": "#/$defs/Node"]],
                        "required": ["root"],
                        "$defs": [
                            "NullableLeaf": ["type": ["string", "null"]],
                            "NullableUnionLeaf": [keyword: [["type": ["string", "null"]], ["type": "integer"]]],
                            "Node": [
                                keyword: [
                                    [
                                        "type": "object",
                                        "properties": ["next": ["$ref": "#/$defs/Node"]],
                                        "required": ["next"],
                                    ],
                                    nullableBranch,
                                ]
                            ],
                        ],
                    ]
                    let recursiveConverted = try converted(recursiveDoc)
                    let rootReq = recursiveConverted.objectValue?["required"]?.arrayValue ?? []
                    #expect(rootReq.isEmpty)
                    let nextObj = try #require(objectDeclaring("next", in: recursiveConverted))
                    #expect(nextObj["properties"]?.objectValue?["next"] == ["$ref": "#/$defs/Node"])
                    let nextReq = nextObj["required"]?.arrayValue ?? []
                    #expect(nextReq.isEmpty)
                    #expect(
                        JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: recursiveDoc)
                            == ["root": .null])
                }

                // Shadowed `type: "null"` beside `$ref` / `allOf` / `anyOf` / `oneOf` / `enum` /
                // `const` (and `anyOf` shadowing `oneOf` containing `null`) inside a self-recursive
                // multi-branch choice must stay non-nullable.
                let shadowedRecursiveDoc: Value = [
                    "type": "object",
                    "properties": ["root": ["$ref": "#/$defs/Node"]],
                    "required": ["root"],
                    "$defs": [
                        "NonNullStr": ["type": "string"],
                        "Node": [
                            keyword: [
                                [
                                    "type": "object",
                                    "properties": ["next": ["$ref": "#/$defs/Node"]],
                                    "required": ["next"],
                                ],
                                ["$ref": "#/$defs/NonNullStr", "type": "null"],
                                ["allOf": [["type": "string"]], "type": "null"],
                                [keyword: [["type": "string"], ["type": "integer"]], "type": "null"],
                                [
                                    "anyOf": [["type": "string"], ["type": "integer"]],
                                    "oneOf": [["type": "string"], ["type": "null"]],
                                ],
                                ["enum": ["a"], "type": "null"],
                                ["const": "a", "type": "null"],
                            ]
                        ],
                    ],
                ]
                let shadowedConverted = try converted(shadowedRecursiveDoc)
                #expect(shadowedConverted.objectValue?["required"] == ["root"])
                let shadowedNextObj = try #require(objectDeclaring("next", in: shadowedConverted))
                #expect(shadowedNextObj["required"] == ["next"])
                #expect(JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: shadowedRecursiveDoc) == [:])
            }

            // Bounded linear traversal on a 10-level 4-way `$ref` DAG of named multi-branch choices
            // (4^10 = 1,048,576 paths, 12 unique nodes, within `maxDepth = 32`): both non-nullable
            // (full DAG traversal) and nullable leaves finish in linear work and propagate nullability.
            for leafNullable in [false, true] {
                var defs: [String: Value] = [:]
                for i in 0..<10 {
                    let ref: Value = ["$ref": "#/$defs/L\(i + 1)"]
                    defs["L\(i)"] = ["anyOf": [ref, ref, ref, ref]]
                }
                defs["L10"] =
                    leafNullable
                    ? ["anyOf": [["type": ["string", "null"]], ["type": "integer"]]]
                    : ["anyOf": [["type": "string"], ["type": "integer"]]]
                defs["Node"] = [
                    "anyOf": [
                        [
                            "type": "object",
                            "properties": ["next": ["$ref": "#/$defs/Node"]],
                            "required": ["next"],
                        ],
                        ["$ref": "#/$defs/L0"],
                    ]
                ]
                let dagDoc: Value = [
                    "type": "object",
                    "properties": ["root": ["$ref": "#/$defs/Node"]],
                    "required": ["root"],
                    "$defs": .object(defs),
                ]
                let dagConverted = try converted(dagDoc)
                let dagRootReq = dagConverted.objectValue?["required"]?.arrayValue ?? []
                let dagNextObj = try #require(objectDeclaring("next", in: dagConverted))
                let dagNextReq = dagNextObj["required"]?.arrayValue ?? []
                if leafNullable {
                    #expect(dagRootReq.isEmpty)
                    #expect(dagNextReq.isEmpty)
                } else {
                    #expect(dagRootReq == ["root"])
                    #expect(dagNextReq == ["next"])
                }
            }

            // Depth-independent probe (F1): under sibling `ObjectBase`, a 32-hop `$ref` chain and
            // a 32-hop `allOf` chain to a nullable leaf both succeed in `convert()` and reserve
            // `nullable: true` in `classifyNamedTarget` so recursive `next` is optional.
            do {
                var refChainDefs: [String: Value] = [
                    "Leaf": [
                        "type": ["object", "null"],
                        "properties": ["b": ["type": "string"]],
                    ]
                ]
                for i in 0..<31 {
                    refChainDefs["H\(i)"] = ["$ref": "#/$defs/\(i == 30 ? "Leaf" : "H\(i + 1)")"]
                }
                refChainDefs["Node"] = [
                    "properties": ["shared": ["type": "string"]],
                    "anyOf": [
                        [
                            "type": "object",
                            "properties": ["next": ["$ref": "#/$defs/Node"]],
                            "required": ["next"],
                        ],
                        ["$ref": "#/$defs/H0"],
                    ],
                ]
                let refChainConverted = try converted([
                    "type": "object",
                    "properties": ["root": ["$ref": "#/$defs/Node"]],
                    "required": ["root"],
                    "$defs": .object(refChainDefs),
                ])
                let refChainRootReq = refChainConverted.objectValue?["required"]?.arrayValue ?? []
                #expect(refChainRootReq.isEmpty)
                let refChainNext = try #require(objectDeclaring("next", in: refChainConverted))
                let refChainNextReq = refChainNext["required"]?.arrayValue ?? []
                #expect(refChainNextReq.isEmpty)

                var wrappedAllOf: Value = [
                    "type": ["object", "null"],
                    "properties": ["b": ["type": "string"]],
                ]
                for _ in 0..<32 {
                    wrappedAllOf = ["allOf": [wrappedAllOf]]
                }
                let allOfChainConverted = try converted([
                    "type": "object",
                    "properties": ["root": ["$ref": "#/$defs/Node"]],
                    "required": ["root"],
                    "$defs": [
                        "Node": [
                            "properties": ["shared": ["type": "string"]],
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["next": ["$ref": "#/$defs/Node"]],
                                    "required": ["next"],
                                ],
                                wrappedAllOf,
                            ],
                        ]
                    ],
                ])
                let allOfChainRootReq = allOfChainConverted.objectValue?["required"]?.arrayValue ?? []
                #expect(allOfChainRootReq.isEmpty)
                let allOfChainNext = try #require(objectDeclaring("next", in: allOfChainConverted))
                let allOfChainNextReq = allOfChainNext["required"]?.arrayValue ?? []
                #expect(allOfChainNextReq.isEmpty)
            }

            // Canonical-pointer deduplication (F2): an inline 8,192-entry (`maxKeywordListEntries / 2`)
            // `enum` or multi-type array also referenced by a sibling `$ref` must be charged to probe
            // `listEntries` only once; without deduplication, 8,192 + 8,192 exhausts all 16,384 list
            // entries and causes the trailing `["type": ["string", "null"]]` branch to hit `leaf.capped`.
            let halfListBudget = JSONSchemaConverter.maxKeywordListEntries / 2
            for largeBranch: Value in [
                ["enum": .array((0..<halfListBudget).map { .string("v\($0)") })],
                [
                    "type": .array(
                        Array(repeating: Value.string("string"), count: halfListBudget - 1) + [.string("integer")])
                ],
            ] {
                let dedupConverted = try converted([
                    "type": "object",
                    "properties": ["root": ["$ref": "#/$defs/Node"]],
                    "required": ["root"],
                    "$defs": [
                        "Node": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["next": ["$ref": "#/$defs/Node"]],
                                    "required": ["next"],
                                ],
                                ["$ref": "#/$defs/Node/anyOf/2"],
                                largeBranch,
                                ["type": ["string", "null"]],
                            ]
                        ]
                    ],
                ])
                let dedupRootReq = dedupConverted.objectValue?["required"]?.arrayValue ?? []
                #expect(dedupRootReq.isEmpty)
                let dedupNext = try #require(objectDeclaring("next", in: dedupConverted))
                let dedupNextReq = dedupNext["required"]?.arrayValue ?? []
                #expect(dedupNextReq.isEmpty)
            }

            // Cross-call memoization & error-order isolation (F3):
            // (a) A valid depth-14 chain sharing a max-budget `enum` (`16,381` + 1 root `required`
            // + 2 `["string", "null"]` = `maxKeywordListEntries`) scans the enum once across all
            // `classifyNamedTarget` calls.
            // (b) A failing multi-branch choice with an invalid `$ref` on branch 0 and >4,096
            // unique trailing `$ref`s preserves `.invalidReference` (not `.tooLarge`).
            // (c) An oversized (>4,096-byte) `$ref` beside a valid trailing nullable branch is
            // capped safely without mutating `resolvedPointers` or poisoning later branches.
            do {
                // `BigEnum` sits on branch 0 before `C_{i+1}` at every level so every
                // `classifyNamedTarget` visits `BigEnum` first; exact budget is
                // 1 (root `required`) + 2 (`["string", "null"]`) + 16,381 (`BigEnum`) = 16,384.
                let maxEnum = (0..<(JSONSchemaConverter.maxKeywordListEntries - 3)).map { Value.string("e\($0)") }
                var chainDefs: [String: Value] = [
                    "BigEnum": ["enum": .array(maxEnum)],
                    "C13": ["anyOf": [["$ref": "#/$defs/BigEnum"], ["type": ["string", "null"]]]],
                ]
                for i in 0..<13 {
                    chainDefs["C\(i)"] = [
                        "anyOf": [["$ref": "#/$defs/BigEnum"], ["$ref": "#/$defs/C\(i + 1)"]]
                    ]
                }
                let chainConverted = try converted([
                    "type": "object",
                    "properties": ["root": ["$ref": "#/$defs/C0"]],
                    "required": ["root"],
                    "$defs": .object(chainDefs),
                ])
                let chainRootReq = chainConverted.objectValue?["required"]?.arrayValue ?? []
                #expect(chainRootReq.isEmpty)

                var trailingRefs: [Value] = [["$ref": "#/$defs/MissingBranch0"]]
                trailingRefs.reserveCapacity(JSONSchemaConverter.maxResolvedPointers + 10)
                for i in 0..<(JSONSchemaConverter.maxResolvedPointers + 5) {
                    trailingRefs.append(["$ref": "#/$defs/Trailing\(i)"])
                }
                let errOrder = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(
                        jsonSchema: [
                            "type": "object",
                            "properties": ["p": ["$ref": "#/$defs/FailChoice"]],
                            "$defs": ["FailChoice": ["anyOf": .array(trailingRefs)]],
                        ],
                        name: "t")
                }
                #expect(errOrder?.reason == .invalidReference)
                #expect(errOrder?.pointer == "/$defs/FailChoice/anyOf/0/$ref")

                let oversizedRef = "#/$defs/" + String(repeating: "a", count: 5_000)
                let oversizedErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(
                        jsonSchema: [
                            "type": "object",
                            "properties": ["p": ["$ref": "#/$defs/Oversized"]],
                            "$defs": [
                                "Oversized": [
                                    "anyOf": [
                                        ["$ref": .string(oversizedRef)],
                                        ["type": ["string", "null"]],
                                    ]
                                ]
                            ],
                        ],
                        name: "t")
                }
                #expect(oversizedErr?.reason == .invalidReference)
            }

            // ObjectBase hop-envelope budget (F4): 90 branches x 25 inline `allOf` hops (2,250 hops
            // > 2,048, < 1,024 converted nodes) preceding a wrapped trailing nullable `$ref` branch
            // still propagates `nullable: true` into recursive `next`.
            do {
                var wrappedObj: Value = ["type": "object"]
                for _ in 0..<25 {
                    wrappedObj = ["allOf": [wrappedObj]]
                }
                var branches: [Value] = [
                    [
                        "type": "object",
                        "properties": ["next": ["$ref": "#/$defs/Node"]],
                        "required": ["next"],
                    ]
                ]
                for _ in 0..<90 {
                    branches.append(wrappedObj)
                }
                branches.append(["$ref": "#/$defs/NullableLeaf"])
                let wideAllOfConverted = try converted([
                    "type": "object",
                    "properties": ["root": ["$ref": "#/$defs/Node"]],
                    "required": ["root"],
                    "$defs": [
                        "NullableLeaf": ["type": ["object", "null"], "properties": ["leaf": ["type": "string"]]],
                        "Node": [
                            "properties": ["shared": ["type": "string"]],
                            "anyOf": .array(branches),
                        ],
                    ],
                ])
                let wideAllOfRootReq = wideAllOfConverted.objectValue?["required"]?.arrayValue ?? []
                #expect(wideAllOfRootReq.isEmpty)
                let wideAllOfNext = try #require(objectDeclaring("next", in: wideAllOfConverted))
                let wideAllOfNextReq = wideAllOfNext["required"]?.arrayValue ?? []
                #expect(wideAllOfNextReq.isEmpty)
            }

            // Additional probe edge cases: warm `namedReferences` & `inlined` hits (nullable and
            // non-nullable), mutual recursion `A <-> B`, nested `const: null`, non-string nullable
            // `enum`, `"$ref": "#"`, single-branch `allOf`/`anyOf` wrapper into self-recursive
            // multi-branch choice, percent-encoded `$ref` alias, and malformed non-string `type`.
            do {
                let warmAndEdgeDoc: Value = [
                    "type": "object",
                    "properties": [
                        "aWarmNamedNull": ["$ref": "#/$defs/NamedNull"],
                        "bWarmNamedNonNull": ["$ref": "#/$defs/NamedNonNull"],
                        "cWarmInlinedNull": ["$ref": "#/$defs/InlinedNull"],
                        "dWarmInlinedNonNull": ["$ref": "#/$defs/InlinedNonNull"],
                        "eNodeFromNamedNull": ["$ref": "#/$defs/NodeWarmNamedNull"],
                        "fNodeFromInlinedNull": ["$ref": "#/$defs/NodeWarmInlinedNull"],
                        "gNodeNonNull": ["$ref": "#/$defs/NodeWarmNonNull"],
                        "hMutualA": ["$ref": "#/$defs/MutualA"],
                        "iNestedConstAndNonStrEnum": ["$ref": "#/$defs/NodeExtraNulls"],
                        "jWrappedNode": ["$ref": "#/$defs/WrappedNode"],
                        "kPercentAlias": ["$ref": "#/$defs/NodePercentAlias"],
                    ],
                    "x-order": [
                        "aWarmNamedNull", "bWarmNamedNonNull", "cWarmInlinedNull", "dWarmInlinedNonNull",
                        "eNodeFromNamedNull", "fNodeFromInlinedNull", "gNodeNonNull",
                        "hMutualA", "iNestedConstAndNonStrEnum", "jWrappedNode", "kPercentAlias",
                    ],
                    "required": [
                        "eNodeFromNamedNull", "fNodeFromInlinedNull", "gNodeNonNull",
                        "hMutualA", "iNestedConstAndNonStrEnum", "jWrappedNode", "kPercentAlias",
                    ],
                    "$defs": [
                        "NamedNull": ["anyOf": [["type": ["string", "null"]], ["type": "integer"]]],
                        "NamedNonNull": ["anyOf": [["type": "string"], ["type": "integer"]]],
                        "InlinedNull": ["type": ["string", "null"]],
                        "InlinedNonNull": ["type": "string"],
                        "NodeWarmNamedNull": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["nextNamed": ["$ref": "#/$defs/NodeWarmNamedNull"]],
                                    "required": ["nextNamed"],
                                ],
                                ["$ref": "#/$defs/NamedNull"],
                            ]
                        ],
                        "NodeWarmInlinedNull": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["nextInlined": ["$ref": "#/$defs/NodeWarmInlinedNull"]],
                                    "required": ["nextInlined"],
                                ],
                                ["$ref": "#/$defs/InlinedNull"],
                            ]
                        ],
                        "NodeWarmNonNull": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["nextNonNull": ["$ref": "#/$defs/NodeWarmNonNull"]],
                                    "required": ["nextNonNull"],
                                ],
                                ["$ref": "#/$defs/NamedNonNull"],
                                ["$ref": "#/$defs/InlinedNonNull"],
                                ["$ref": "#"],
                            ]
                        ],
                        "MutualA": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["nextA": ["$ref": "#/$defs/MutualA"]],
                                    "required": ["nextA"],
                                ],
                                ["$ref": "#/$defs/MutualB"],
                            ]
                        ],
                        "MutualB": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["nextB": ["$ref": "#/$defs/MutualA"]],
                                    "required": ["nextB"],
                                ],
                                ["enum": [1, 2, .null]],
                            ]
                        ],
                        "NodeExtraNulls": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["nextExtra": ["$ref": "#/$defs/NodeExtraNulls"]],
                                    "required": ["nextExtra"],
                                ],
                                ["anyOf": [["type": "integer"], ["const": .null]]],
                            ]
                        ],
                        "WrappedNode": [
                            "allOf": [
                                [
                                    "anyOf": [
                                        [
                                            "anyOf": [
                                                [
                                                    "type": "object",
                                                    "properties": ["nextWrapped": ["$ref": "#/$defs/WrappedNode"]],
                                                    "required": ["nextWrapped"],
                                                ],
                                                ["type": ["string", "null"]],
                                            ]
                                        ]
                                    ]
                                ]
                            ]
                        ],
                        "Leaf": ["type": ["string", "null"]],
                        "NodePercentAlias": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["nextAlias": ["$ref": "#/$defs/NodePercentAlias"]],
                                    "required": ["nextAlias"],
                                ],
                                ["$ref": "#/$defs/%4Ceaf"],
                            ]
                        ],
                    ],
                ]
                let warmEdgeConverted = try converted(warmAndEdgeDoc)
                #expect(warmEdgeConverted.objectValue?["required"] == ["gNodeNonNull"])
                for optionalProp in [
                    "nextNamed", "nextInlined", "nextA", "nextB", "nextExtra", "nextWrapped", "nextAlias",
                ] {
                    let obj = try #require(objectDeclaring(optionalProp, in: warmEdgeConverted))
                    let objReq = obj["required"]?.arrayValue ?? []
                    #expect(objReq.isEmpty)
                }
                let nonNullObj = try #require(objectDeclaring("nextNonNull", in: warmEdgeConverted))
                #expect(nonNullObj["required"] == ["nextNonNull"])

                let malformedTypeErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(
                        jsonSchema: [
                            "type": "object",
                            "properties": ["p": ["$ref": "#/$defs/BadType"]],
                            "$defs": [
                                "BadType": [
                                    "anyOf": [
                                        ["type": [1, "null"]],
                                        ["type": "integer"],
                                    ]
                                ]
                            ],
                        ],
                        name: "t")
                }
                #expect(malformedTypeErr?.reason == .invalidSchema)
            }

            // Probe hardening (D1-D4):
            // (a) Call-local tainted memoization prevents exponential blowup on a 10-level 4-way
            // `$ref` DAG (4^10 = 1,048,576 paths) whose leaf references a valid >4 KiB `$defs` key,
            // preserving nullability from the trailing nullable branch.
            // (b) Step charging before memo/blocked checks bounds repeated tainted DAG fanout
            // pointing at a large branch without quadratic uncharged scanning.
            // (c) Oversized `$defs` keys (20 KiB) and `~`-escaped >4 KiB canonical pointers stay
            // bounded without allocating oversized memo keys.
            // (d) An in-progress `namedReferences` provisional `false` entry cannot permanently
            // poison `memoByPointer` for later self-recursive choices.
            do {
                let longNonNullKey = String(repeating: "k", count: 4_100)
                var taintedDAGDefs: [String: Value] = [
                    longNonNullKey: ["type": "string"]
                ]
                for i in 0..<10 {
                    let ref: Value = ["$ref": "#/$defs/T\(i + 1)"]
                    taintedDAGDefs["T\(i)"] = ["anyOf": [ref, ref, ref, ref]]
                }
                taintedDAGDefs["T10"] = [
                    "anyOf": [["$ref": .string("#/$defs/\(longNonNullKey)")], ["type": "integer"]]
                ]
                taintedDAGDefs["Node"] = [
                    "anyOf": [
                        [
                            "type": "object",
                            "properties": ["next": ["$ref": "#/$defs/Node"]],
                            "required": ["next"],
                        ],
                        ["$ref": "#/$defs/T0"],
                        ["type": ["string", "null"]],
                    ]
                ]
                let taintedDAGConverted = try converted([
                    "type": "object",
                    "properties": ["root": ["$ref": "#/$defs/Node"]],
                    "required": ["root"],
                    "$defs": .object(taintedDAGDefs),
                ])
                let taintedDAGRootReq = taintedDAGConverted.objectValue?["required"]?.arrayValue ?? []
                #expect(taintedDAGRootReq.isEmpty)
                let taintedDAGNext = try #require(objectDeclaring("next", in: taintedDAGConverted))
                let taintedDAGNextReq = taintedDAGNext["required"]?.arrayValue ?? []
                #expect(taintedDAGNextReq.isEmpty)

                // Tainted fanout into a large branch with cyclic blocked reference fails fast.
                var bigBranches: [Value] = [["$ref": "#/$defs/RootChoice"]]
                bigBranches.reserveCapacity(4_001)
                for _ in 0..<4_000 {
                    bigBranches.append([:])
                }
                let fanoutRefs = Array(repeating: Value.object(["$ref": "#/$defs/Big"]), count: 75)
                let taintedFanoutErr = #expect(throws: GenerationSchema.JSONSchemaError.self) {
                    try GenerationSchema(
                        jsonSchema: [
                            "type": "object",
                            "properties": ["p": ["$ref": "#/$defs/RootChoice"]],
                            "$defs": [
                                "RootChoice": ["anyOf": [["$ref": "#/$defs/D0"], ["type": "string"]]],
                                "D0": ["anyOf": .array(fanoutRefs)],
                                "Big": ["anyOf": .array(bigBranches)],
                            ],
                        ],
                        name: "t")
                }
                #expect(taintedFanoutErr?.reason == .tooLarge || taintedFanoutErr?.reason == .invalidReference)

                // 20 KiB `$defs` key with recursive `required` property + bare-tilde `<= 4 KiB` `$ref`
                // (`2,508` B input -> `5,007` B `~0`-escaped canonical pointer > `maxSinglePointerBytes`)
                // exercises the post-resolution canonical-pointer cap without losing nullability, and a
                // 4,000-byte key with 200 branches (~803 KiB > 512 KiB `maxMemoPointerBytes`) exercises
                // memo-byte capping and pointer-length step throttling while preserving recursive optionality.
                let hugeKey = String(repeating: "h", count: 20_000)
                let tildeKey = String(repeating: "~", count: 2_500)
                let bareTildeRef = "#/$defs/" + tildeKey
                let longKeyConverted = try converted([
                    "type": "object",
                    "properties": ["root": ["$ref": .string("#/$defs/\(hugeKey)")]],
                    "required": ["root"],
                    "$defs": [
                        tildeKey: ["type": "string"],
                        hugeKey: [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["nextHuge": ["$ref": .string("#/$defs/\(hugeKey)")]],
                                    "required": ["nextHuge"],
                                ],
                                ["$ref": .string(bareTildeRef)],
                                ["type": ["string", "null"]],
                            ]
                        ],
                    ],
                ])
                let longKeyRootReq = longKeyConverted.objectValue?["required"]?.arrayValue ?? []
                #expect(longKeyRootReq.isEmpty)
                let nextHugeObj = try #require(objectDeclaring("nextHuge", in: longKeyConverted))
                let nextHugeReq = nextHugeObj["required"]?.arrayValue ?? []
                #expect(nextHugeReq.isEmpty)

                let nearCapKey = String(repeating: "m", count: 4_000)
                var nearCapBranches: [Value] = [
                    [
                        "type": "object",
                        "properties": ["nextNearCap": ["$ref": .string("#/$defs/\(nearCapKey)")]],
                        "required": ["nextNearCap"],
                    ]
                ]
                for _ in 0..<200 {
                    nearCapBranches.append([:])
                }
                nearCapBranches.append(["type": ["string", "null"]])
                let nearCapConverted = try converted([
                    "type": "object",
                    "properties": ["root": ["$ref": .string("#/$defs/\(nearCapKey)")]],
                    "required": ["root"],
                    "$defs": [
                        nearCapKey: ["anyOf": .array(nearCapBranches)]
                    ],
                ])
                let nearCapRootReq = nearCapConverted.objectValue?["required"]?.arrayValue ?? []
                #expect(nearCapRootReq.isEmpty)
                let nextNearCapObj = try #require(objectDeclaring("nextNearCap", in: nearCapConverted))
                let nextNearCapReq = nextNearCapObj["required"]?.arrayValue ?? []
                #expect(nextNearCapReq.isEmpty)

                // In-progress `namedReferences` non-poisoning: `A` provisionally reserves `false`
                // because its nullable branch sits behind a valid >4 KiB `$ref` key; while `A` is
                // still converting, `B/anyOf/1` references `A` and must not permanently memoize
                // `false` once `A` finalizes as `nullable: true` before `C` references `B/anyOf/1`.
                let longNullableKey = String(repeating: "n", count: 4_100)
                let nonPoisonConverted = try converted([
                    "type": "object",
                    "properties": [
                        "a": ["$ref": "#/$defs/A"],
                        "c": ["$ref": "#/$defs/C"],
                    ],
                    "x-order": ["a", "c"],
                    "required": ["a", "c"],
                    "$defs": [
                        longNullableKey: ["type": ["string", "null"]],
                        "A": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["b": ["$ref": "#/$defs/B"]],
                                ],
                                ["$ref": .string("#/$defs/\(longNullableKey)")],
                            ]
                        ],
                        "B": [
                            "anyOf": [
                                ["type": "integer"],
                                ["$ref": "#/$defs/A"],
                            ]
                        ],
                        "C": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["nextC": ["$ref": "#/$defs/C"]],
                                    "required": ["nextC"],
                                ],
                                ["$ref": "#/$defs/B/anyOf/1"],
                            ]
                        ],
                    ],
                ])
                let nonPoisonRootReq = nonPoisonConverted.objectValue?["required"]?.arrayValue ?? []
                #expect(nonPoisonRootReq.isEmpty)
                let nextCObj = try #require(objectDeclaring("nextC", in: nonPoisonConverted))
                let nextCReq = nextCObj["required"]?.arrayValue ?? []
                #expect(nextCReq.isEmpty)

                // Trailing direct-null fast check after `nullabilityProbe.steps` saturation:
                // an earlier 3,800-byte-key `ObjectBase` choice with 180 x 25 `allOf` hops spends
                // > `maxSteps` (`33,792`) inside `choiceBranchesAcceptNull` while staying within
                // `maxNodes`; a subsequent recursive choice with a trailing `{"type": "null"}`
                // must still reserve `nullable: true` via the direct-null fast check.
                var deepAllOfObj: Value = ["type": "object"]
                for _ in 0..<25 {
                    deepAllOfObj = ["allOf": [deepAllOfObj]]
                }
                let stepDrainKey = String(repeating: "s", count: 3_800)
                let stepDrainBranches = Array(repeating: deepAllOfObj, count: 180)
                let trailingAfterBudgetDoc: Value = [
                    "type": "object",
                    "properties": [
                        "a": ["$ref": .string("#/$defs/\(stepDrainKey)")],
                        "b": ["$ref": "#/$defs/TrailingNullNode"],
                    ],
                    "x-order": ["a", "b"],
                    "required": ["b"],
                    "$defs": [
                        stepDrainKey: [
                            "properties": ["shared": ["type": "string"]],
                            "anyOf": .array(stepDrainBranches),
                        ],
                        "TrailingNullNode": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["nextTrailing": ["$ref": "#/$defs/TrailingNullNode"]],
                                    "required": ["nextTrailing"],
                                ],
                                ["type": "string"],
                                ["type": "null"],
                            ]
                        ],
                    ],
                ]
                let trailingAfterBudget = try converted(trailingAfterBudgetDoc)
                let trailingAfterBudgetRootReq = trailingAfterBudget.objectValue?["required"]?.arrayValue ?? []
                #expect(trailingAfterBudgetRootReq.isEmpty)
                let nextTrailingObj = try #require(objectDeclaring("nextTrailing", in: trailingAfterBudget))
                let nextTrailingReq = nextTrailingObj["required"]?.arrayValue ?? []
                #expect(nextTrailingReq.isEmpty)
                #expect(
                    JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: trailingAfterBudgetDoc)
                        == ["b": .null])

                // Capped `probeLeafNullable` leaves are treated as tainted rather than aborting,
                // and call-local `localCleanFalse` prevents duplicate re-charging after
                // `memoPointerBytes` fills:
                // (a) `memoFillKey` (4,000 B x 140 branches) leaves 2,188 B free in `memoPointerBytes`;
                // `bigEnumKey` (`2,507` B > 2,188 B free, <= 4,096 B) overflows `storeMemo` in
                // `OuterChoice` (spending 9,000 list entries without persisting to `memoByPointer`),
                // then before `OuterChoice` converts branch 1 (`inlined` still empty), `CappedLeafNode`
                // hits `leaf.capped` (9,000 > 7,384 remaining) and must continue to `["string", "null"]`.
                let memoFillKey = String(repeating: "f", count: 4_000)
                let memoFillBranches = Array(repeating: Value.object([:]), count: 140)
                let bigEnumKey = String(repeating: "e", count: 2_500)
                let bigNonStringEnum = (0..<9_000).map { Value.int($0) }
                let cappedLeafDoc: Value = [
                    "type": "object",
                    "properties": [
                        "a": ["$ref": .string("#/$defs/\(memoFillKey)")],
                        "b": ["$ref": "#/$defs/OuterChoice"],
                    ],
                    "x-order": ["a", "b"],
                    "required": ["b"],
                    "$defs": [
                        memoFillKey: ["anyOf": .array(memoFillBranches)],
                        bigEnumKey: ["enum": .array(bigNonStringEnum)],
                        "OuterChoice": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["inner": ["$ref": "#/$defs/CappedLeafNode"]],
                                    "required": ["inner"],
                                ],
                                ["$ref": .string("#/$defs/\(bigEnumKey)")],
                            ]
                        ],
                        "CappedLeafNode": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["nextCappedLeaf": ["$ref": "#/$defs/CappedLeafNode"]],
                                    "required": ["nextCappedLeaf"],
                                ],
                                ["$ref": .string("#/$defs/\(bigEnumKey)")],
                                ["type": ["string", "null"]],
                            ]
                        ],
                    ],
                ]
                let cappedLeafConverted = try converted(cappedLeafDoc)
                let innerObj = try #require(objectDeclaring("inner", in: cappedLeafConverted))
                let innerReq = innerObj["required"]?.arrayValue ?? []
                #expect(innerReq.isEmpty)
                let nextCappedLeafObj = try #require(objectDeclaring("nextCappedLeaf", in: cappedLeafConverted))
                let nextCappedLeafReq = nextCappedLeafObj["required"]?.arrayValue ?? []
                #expect(nextCappedLeafReq.isEmpty)

                // (b) Call-local `localCleanFalse` fallback when `storeMemo` overflows: three
                // duplicate `$ref`s to a 5,461-entry non-string enum under a 2,500-byte key
                // (5,461 * 3 = 16,383, leaving only 1 list entry if un-deduplicated) must charge
                // once so the trailing 2-entry `["type": ["string", "null"]]` still propagates.
                let midEnumKey = String(repeating: "d", count: 2_500)
                let midNonStringEnum = (0..<5_461).map { Value.int($0) }
                let localCleanFalseDoc: Value = [
                    "type": "object",
                    "properties": [
                        "a": ["$ref": .string("#/$defs/\(memoFillKey)")],
                        "b": ["$ref": "#/$defs/LocalCleanNode"],
                    ],
                    "x-order": ["a", "b"],
                    "required": ["b"],
                    "$defs": [
                        memoFillKey: ["anyOf": .array(memoFillBranches)],
                        midEnumKey: ["enum": .array(midNonStringEnum)],
                        "LocalCleanNode": [
                            "anyOf": [
                                [
                                    "type": "object",
                                    "properties": ["nextLocalClean": ["$ref": "#/$defs/LocalCleanNode"]],
                                    "required": ["nextLocalClean"],
                                ],
                                ["$ref": .string("#/$defs/\(midEnumKey)")],
                                ["$ref": .string("#/$defs/\(midEnumKey)")],
                                ["$ref": .string("#/$defs/\(midEnumKey)")],
                                ["type": ["string", "null"]],
                            ]
                        ],
                    ],
                ]
                let localCleanConverted = try converted(localCleanFalseDoc)
                let localCleanRootReq = localCleanConverted.objectValue?["required"]?.arrayValue ?? []
                #expect(localCleanRootReq.isEmpty)
                let nextLocalCleanObj = try #require(objectDeclaring("nextLocalClean", in: localCleanConverted))
                let nextLocalCleanReq = nextLocalCleanObj["required"]?.arrayValue ?? []
                #expect(nextLocalCleanReq.isEmpty)
                #expect(
                    JSONSchemaConverter.backfillRequiredNulls(in: [:], schema: localCleanFalseDoc)
                        == ["b": .null])
            }
        }
    }
#endif
