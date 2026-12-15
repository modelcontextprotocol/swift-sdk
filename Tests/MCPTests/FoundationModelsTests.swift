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

        /// Whether every choice of a converted root is an object, inline or under `$defs`,
        /// following nested choices.
        private func rootChoicesAreObjects(_ schema: Value) -> Bool {
            let defs = schema.objectValue?["$defs"]?.objectValue ?? [:]
            func isObject(_ node: Value, depth: Int) -> Bool {
                guard depth < 8, let keywords = node.objectValue else { return false }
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
    }
#endif
