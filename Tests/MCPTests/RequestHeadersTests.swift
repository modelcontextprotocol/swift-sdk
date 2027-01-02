import Foundation
import Testing

@testable import MCP

@Suite("Request Header Tests")
struct RequestHeadersTests {
    @Test("Values are sent as-is or Base64-wrapped", arguments: [
        ("us-west1", "us-west1"),
        ("us west 1", "us west 1"),
        ("Hello, 世界", "=?base64?SGVsbG8sIOS4lueVjA==?="),
        (" padded ", "=?base64?IHBhZGRlZCA=?="),
        ("\tindented", "=?base64?CWluZGVudGVk?="),
        ("line1\nline2", "=?base64?bGluZTEKbGluZTI=?="),
        ("", "=?base64??="),
        ("=?base64?abc?=", "=?base64?PT9iYXNlNjQ/YWJjPz0=?="),
    ])
    func testEncode(value: String, header: String) {
        #expect(MCPRequestHeaders.encode(value) == header)
        #expect(MCPRequestHeaders.decode(header) == value)
    }

    @Test("Decoding trims whitespace and treats unwrapped values as literal", arguments: [
        ("  echo  ", "echo"),
        ("SGVsbG8=", "SGVsbG8="),
        ("=?base64?SGVsbG8=", "=?base64?SGVsbG8="),
        ("SGVsbG8=?=", "SGVsbG8=?="),
        (" =?base64?SGVsbG8=?= ", "Hello"),
    ])
    func testDecodeLiteral(header: String, value: String) {
        #expect(MCPRequestHeaders.decode(header) == value)
    }

    @Test("Malformed Base64 does not decode", arguments: [
        "=?base64?SGVsbG8?=",
        "=?base64?SGVs!!!bG8=?=",
        "=?base64?SGVsbG9=?=",
        "=?base64?/w==?=",
    ])
    func testDecodeMalformed(header: String) {
        #expect(MCPRequestHeaders.decode(header) == nil)
    }

    @Test("Arguments render as header text")
    func testRender() {
        #expect(MCPRequestHeaders.render("a") == "a")
        #expect(MCPRequestHeaders.render(42) == "42")
        #expect(MCPRequestHeaders.render(.double(7)) == "7")
        #expect(MCPRequestHeaders.render(true) == "true")
        #expect(MCPRequestHeaders.render(false) == "false")
        #expect(MCPRequestHeaders.render(.double(3.5)) == nil)
        #expect(MCPRequestHeaders.render(.null) == nil)
        #expect(MCPRequestHeaders.render(["a"]) == nil)
    }

    // A 32-bit Int decodes integers past Int32.max as doubles.
    @Test("Whole doubles past a 32-bit Int render in decimal, the same on every platform")
    func testRenderLargeWholeDoubles() throws {
        #expect(MCPRequestHeaders.render(.double(3_000_000_000)) == "3000000000")
        #expect(MCPRequestHeaders.render(.double(-3_000_000_000)) == "-3000000000")
        #expect(MCPRequestHeaders.render(.double(9_007_199_254_740_991)) == "9007199254740991")
        #expect(MCPRequestHeaders.render(.double(-9_007_199_254_740_991)) == "-9007199254740991")
        #expect(MCPRequestHeaders.render(.double(-0.0)) == "0")
        #expect(MCPRequestHeaders.render(.double(9_007_199_254_740_992)) == nil)

        // As the server checks a tools/call argument against its header.
        let parameters = try MCPRequestHeaders.parameters(in: [
            "type": "object",
            "properties": ["n": ["type": "integer", "x-mcp-header": "N"]],
        ])
        let arguments: Value = ["n": .double(3_000_000_000)]
        #expect(MCPRequestHeaders.parameterHeaders(parameters, arguments: arguments) == ["Mcp-Param-N": "3000000000"])
        #expect(MCPRequestHeaders.validate(parameters, arguments: arguments) { _ in "3000000000" } == nil)
        #expect(MCPRequestHeaders.validate(parameters, arguments: arguments) { _ in "3000000001" } != nil)
    }

    @Test("x-mcp-header annotations are read through properties")
    func testParameters() throws {
        let schema: Value = [
            "type": "object",
            "properties": [
                "region": ["type": "string", "x-mcp-header": "Region"],
                "options": [
                    "type": "object",
                    "properties": ["level": ["type": "integer", "x-mcp-header": "Level"]],
                ],
                "query": ["type": "string"],
            ],
        ]
        let parameters = try MCPRequestHeaders.parameters(in: schema)
        #expect(
            parameters == [
                .init(nameSuffix: "Level", path: ["options", "level"], type: .integer),
                .init(nameSuffix: "Region", path: ["region"], type: .string),
            ])
        #expect(parameters.map(\.headerName) == ["Mcp-Param-Level", "Mcp-Param-Region"])
    }

    @Test("HTTPHeaderName exposes SEP-2243 request header constants")
    func testHTTPHeaderNameConstants() {
        #expect(HTTPHeaderName.mcpMethod == "Mcp-Method")
        #expect(HTTPHeaderName.mcpName == "Mcp-Name")
        #expect(HTTPHeaderName.mcpParameterPrefix == "Mcp-Param-")
    }

    @Test("Tool.HeaderParameter properties, open ParameterType, and AnnotationError")
    func testToolHeaderParameterTypes() throws {
        let stringParam = Tool.HeaderParameter(nameSuffix: "Region", path: ["region"], type: .string)
        let intParam = Tool.HeaderParameter(nameSuffix: "Count", path: ["opts", "count"], type: .integer)
        let boolParam = Tool.HeaderParameter(nameSuffix: "Verbose", path: ["verbose"], type: .boolean)
        let customType: Tool.HeaderParameter.ParameterType = "number"
        let customParam = Tool.HeaderParameter(nameSuffix: "Ratio", path: ["ratio"], type: customType)

        #expect(stringParam.nameSuffix == "Region")
        #expect(stringParam.headerName == "Mcp-Param-Region")
        #expect(stringParam.path == ["region"])
        #expect(stringParam.type == .string)
        #expect(stringParam.type.rawValue == "string")
        #expect(stringParam.type.description == "string")

        #expect(intParam.headerName == "Mcp-Param-Count")
        #expect(intParam.type == .integer)
        #expect(intParam.type.rawValue == "integer")

        #expect(boolParam.headerName == "Mcp-Param-Verbose")
        #expect(boolParam.type == .boolean)
        #expect(boolParam.type.rawValue == "boolean")

        #expect(customParam.type == Tool.HeaderParameter.ParameterType(rawValue: "number"))
        #expect(customParam.type.description == "number")
        let encodedType = try JSONEncoder().encode(customParam.type)
        #expect(try JSONDecoder().decode(Tool.HeaderParameter.ParameterType.self, from: encodedType) == customType)

        let annotationError = Tool.HeaderParameter.AnnotationError("region: bad annotation")
        #expect(annotationError.message == "region: bad annotation")
        #expect(annotationError.description == "region: bad annotation")
        #expect(annotationError.localizedDescription == "region: bad annotation")
        #expect("\(annotationError)" == "region: bad annotation")
        #expect(annotationError == Tool.HeaderParameter.AnnotationError("region: bad annotation"))
    }

    @Test("Invalid x-mcp-header annotations are rejected", arguments: [
        ["value": ["type": "string", "x-mcp-header": ""]],
        ["value": ["type": "string", "x-mcp-header": 1]],
        ["data": ["type": "object", "x-mcp-header": "Data"]],
        ["items": ["type": "array", "x-mcp-header": "Items"]],
        ["nil": ["type": "null", "x-mcp-header": "Nil"]],
        ["ratio": ["type": "number", "x-mcp-header": "Ratio"]],
        ["a": ["type": "string", "x-mcp-header": "Region"], "b": ["type": "string", "x-mcp-header": "Region"]],
        ["a": ["type": "string", "x-mcp-header": "MyField"], "b": ["type": "string", "x-mcp-header": "myfield"]],
        ["value": ["type": "string", "x-mcp-header": "My Region"]],
        ["value": ["type": "string", "x-mcp-header": "Region:Primary"]],
        ["value": ["type": "string", "x-mcp-header": "Région"]],
        ["value": ["type": "string", "x-mcp-header": "Region\t1"]],
    ] as [[String: Value]])
    func testInvalidAnnotations(properties: [String: Value]) {
        let tool = Tool(name: "t", description: nil, inputSchema: ["type": "object", "properties": .object(properties)])
        #expect(throws: Tool.HeaderParameter.AnnotationError.self) { try tool.headerParameters() }
    }

    @Test("An annotation off the properties chain is rejected", arguments: [
        ["type": "array", "items": ["type": "string", "x-mcp-header": "Item"]],
        ["type": "array", "prefixItems": [["type": "string", "x-mcp-header": "First"]]],
        ["type": "object", "additionalProperties": ["type": "string", "x-mcp-header": "Extra"]],
        ["anyOf": [["type": "string", "x-mcp-header": "Choice"], ["type": "integer"]]],
        ["allOf": [["properties": ["inner": ["type": "string", "x-mcp-header": "Inner"]]]]],
        ["not": ["type": "string", "x-mcp-header": "Not"]],
        ["if": ["type": "string"], "then": ["type": "string", "x-mcp-header": "Then"]],
        ["type": "object", "patternProperties": ["^x": ["type": "string", "x-mcp-header": "Pattern"]]],
    ] as [Value])
    func testUnreachableAnnotations(property: Value) {
        let schema: Value = ["type": "object", "properties": ["value": property]]
        #expect(throws: Tool.HeaderParameter.AnnotationError.self) { try MCPRequestHeaders.parameters(in: schema) }
    }

    @Test("An annotation in $defs, or on the root, is rejected")
    func testDefsAndRootAnnotations() {
        let defs: Value = [
            "type": "object",
            "properties": ["region": ["$ref": "#/$defs/region"]],
            "$defs": ["region": ["type": "string", "x-mcp-header": "Region"]],
        ]
        #expect(throws: Tool.HeaderParameter.AnnotationError.self) { try MCPRequestHeaders.parameters(in: defs) }
        let root: Value = ["type": "string", "x-mcp-header": "Root"]
        #expect(throws: Tool.HeaderParameter.AnnotationError.self) { try MCPRequestHeaders.parameters(in: root) }
    }

    @Test("Values and names that are not subschemas are not read for annotations")
    func testNonSchemaValues() throws {
        let schema: Value = [
            "type": "object",
            "properties": [
                "x-mcp-header": ["type": "string"],
                "region": [
                    "type": "string", "x-mcp-header": "Region",
                    "default": ["x-mcp-header": "Default"], "enum": [["x-mcp-header": "Enum"]],
                ],
                "list": ["type": "array", "items": ["type": "string"]],
            ],
            "examples": [["x-mcp-header": "Example"]],
        ]
        #expect(try MCPRequestHeaders.parameters(in: schema).map(\.nameSuffix) == ["Region"])
        #expect(try MCPRequestHeaders.parameters(in: schema).map(\.headerName) == ["Mcp-Param-Region"])
    }

    @Test("An annotation count above the limit is rejected")
    func testAnnotationLimit() throws {
        func schema(_ count: Int) -> Value {
            var properties: [String: Value] = [:]
            for index in 0..<count {
                properties["p\(index)"] = ["type": "string", "x-mcp-header": .string("H\(index)")]
            }
            return ["type": "object", "properties": .object(properties)]
        }
        #expect(try MCPRequestHeaders.parameters(in: schema(MCPRequestHeaders.maxAnnotations)).count == 64)
        #expect(throws: Tool.HeaderParameter.AnnotationError.self) {
            try MCPRequestHeaders.parameters(in: schema(MCPRequestHeaders.maxAnnotations + 1))
        }
    }

    @Test("x-mcp-header annotations on properties nested deeper than the limit are rejected")
    func testDepthLimit() throws {
        func schema(depth: Int) -> Value {
            var schema: Value = ["type": "object", "properties": ["leaf": ["type": "string", "x-mcp-header": "Leaf"]]]
            for _ in 0..<depth {
                schema = ["type": "object", "properties": ["next": schema]]
            }
            return schema
        }
        #expect(try MCPRequestHeaders.parameters(in: schema(depth: 30)).count == 1)
        #expect(throws: Tool.HeaderParameter.AnnotationError.self) {
            try MCPRequestHeaders.parameters(in: schema(depth: 40))
        }
    }

    @Test("A misplaced annotation is rejected down to maxSchemaDepth and ignored below it")
    func testMisplacedAnnotationDepthLimit() throws {
        func schema(depth: Int) -> Value {
            var schema: Value = ["type": "string", "x-mcp-header": "Deep"]
            for _ in 0..<depth {
                schema = ["type": "array", "items": schema]
            }
            return schema
        }
        #expect(throws: Tool.HeaderParameter.AnnotationError.self) {
            try MCPRequestHeaders.parameters(in: schema(depth: MCPRequestHeaders.maxSchemaDepth))
        }
        // Not inspected, so neither rejected nor mirrored.
        #expect(try MCPRequestHeaders.parameters(in: schema(depth: MCPRequestHeaders.maxSchemaDepth + 1)).isEmpty)
    }

    @Test("Subschemas nested deeper than maxSchemaDepth without annotations stay in stateless tools/list")
    func testDeepSubschemaWithoutAnnotations() async throws {
        var subschema: Value = ["type": "string"]
        for step in 0..<40 {
            subschema = step.isMultiple(of: 2)
                ? ["type": "array", "items": subschema]
                : ["anyOf": [subschema, ["type": "null"]]]
        }
        let schema: Value = ["type": "object", "properties": ["nested": subschema]]
        #expect(try MCPRequestHeaders.parameters(in: schema).isEmpty)

        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "deep", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [Tool(name: "deep", description: nil, inputSchema: schema)])
        }
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "c", version: "1"))
        _ = try await client.connect(transport: clientTransport)
        #expect(try await client.listTools().tools.map(\.name) == ["deep"])
        await client.disconnect()
        await server.stop()
    }

    private static func nestedPropertiesSchema(levels: Int, leaf: Value) -> Value {
        precondition(levels >= 1)
        var schema: Value = ["type": "object", "properties": ["leaf": leaf]]
        for _ in 1..<levels {
            schema = ["type": "object", "properties": ["next": schema]]
        }
        return schema
    }

    @Test("Unannotated properties nested deeper than maxSchemaDepth stay valid")
    func testDeepPropertiesWithoutAnnotations() throws {
        let plainLeaf: Value = ["type": "string"]
        #expect(try MCPRequestHeaders.parameters(in: Self.nestedPropertiesSchema(levels: 32, leaf: plainLeaf)).isEmpty)
        #expect(try MCPRequestHeaders.parameters(in: Self.nestedPropertiesSchema(levels: 33, leaf: plainLeaf)).isEmpty)
        #expect(try MCPRequestHeaders.parameters(in: Self.nestedPropertiesSchema(levels: 200, leaf: plainLeaf)).isEmpty)

        // Empty or non-object properties maps at and past maxSchemaDepth carry no annotations.
        let emptyAtLimit = Self.nestedPropertiesSchema(
            levels: MCPRequestHeaders.maxSchemaDepth,
            leaf: ["type": "object", "properties": [:]])
        #expect(try MCPRequestHeaders.parameters(in: emptyAtLimit).isEmpty)
        let emptyBelowLimit = Self.nestedPropertiesSchema(
            levels: MCPRequestHeaders.maxSchemaDepth + 2,
            leaf: [
                "type": "object",
                "properties": [
                    "empty": ["type": "object", "properties": [:]],
                    "nonObject": ["type": "object", "properties": "not-an-object"],
                ],
            ])
        #expect(try MCPRequestHeaders.parameters(in: emptyBelowLimit).isEmpty)

        // A shallow annotation alongside a deep unannotated sibling stays intact.
        let mixed: Value = [
            "type": "object",
            "properties": [
                "region": ["type": "string", "x-mcp-header": "Region"],
                "tree": Self.nestedPropertiesSchema(levels: 35, leaf: plainLeaf),
            ],
        ]
        #expect(try MCPRequestHeaders.parameters(in: mixed).map(\.headerName) == ["Mcp-Param-Region"])

        // Non-schema values, non-object property entries, and a property literally named x-mcp-header stay valid.
        let nonSchemaLeaf: Value = [
            "type": "object",
            "properties": [
                "bad": .bool(true),
                "x-mcp-header": ["type": "string"],
                "value": [
                    "type": "string",
                    "default": ["x-mcp-header": "Default"],
                    "enum": [["x-mcp-header": "Enum"]],
                ],
            ],
        ]
        #expect(
            try MCPRequestHeaders.parameters(in: Self.nestedPropertiesSchema(levels: 35, leaf: nonSchemaLeaf)).isEmpty)

        // A deep unannotated properties chain does not suppress unreachable-annotation rejection elsewhere.
        let withUnreachable: Value = [
            "type": "object",
            "properties": [
                "tree": Self.nestedPropertiesSchema(levels: 35, leaf: plainLeaf),
                "items": ["type": "array", "items": ["type": "string", "x-mcp-header": "Item"]],
            ],
        ]
        #expect(throws: Tool.HeaderParameter.AnnotationError.self) {
            try MCPRequestHeaders.parameters(in: withUnreachable)
        }

        // Mixed properties + non-properties boundary: a misplaced annotation under items at subschema
        // depth maxSchemaDepth (31 properties + items) is rejected, while one at depth maxSchemaDepth + 1
        // (32 properties + items) is not read by either rejectDeepAnnotations or rejectUnreachableAnnotations.
        let misplacedUnderItems: Value = ["type": "array", "items": ["type": "string", "x-mcp-header": "Item"]]
        #expect(throws: Tool.HeaderParameter.AnnotationError.self) {
            try MCPRequestHeaders.parameters(
                in: Self.nestedPropertiesSchema(levels: MCPRequestHeaders.maxSchemaDepth - 1, leaf: misplacedUnderItems))
        }
        #expect(
            try MCPRequestHeaders.parameters(
                in: Self.nestedPropertiesSchema(levels: MCPRequestHeaders.maxSchemaDepth, leaf: misplacedUnderItems)
            ).isEmpty)
    }

    @Test("x-mcp-header annotations on properties are accepted through maxSchemaDepth and rejected deeper")
    func testDeepAnnotatedPropertiesBoundary() throws {
        let annotatedLeaf: Value = ["type": "string", "x-mcp-header": "Leaf"]

        let atLimit = try MCPRequestHeaders.parameters(
            in: Self.nestedPropertiesSchema(levels: MCPRequestHeaders.maxSchemaDepth, leaf: annotatedLeaf))
        #expect(atLimit.count == 1)
        #expect(atLimit[0].path.count == MCPRequestHeaders.maxSchemaDepth)
        #expect(atLimit[0].headerName == "Mcp-Param-Leaf")

        // An annotated leaf at maxSchemaDepth whose schema also carries unannotated child properties stays valid.
        let annotatedWithUnannotatedChild: Value = [
            "type": "string",
            "x-mcp-header": "Leaf",
            "properties": ["child": ["type": "string"]],
        ]
        let atLimitWithChild = try MCPRequestHeaders.parameters(
            in: Self.nestedPropertiesSchema(levels: MCPRequestHeaders.maxSchemaDepth, leaf: annotatedWithUnannotatedChild))
        #expect(atLimitWithChild.count == 1)
        #expect(atLimitWithChild[0].headerName == "Mcp-Param-Leaf")

        // One level past maxSchemaDepth is rejected, even for malformed or null annotation values.
        for badLeaf: Value in [
            annotatedLeaf,
            ["type": "string", "x-mcp-header": .null],
            ["type": "object", "x-mcp-header": "Obj"],
        ] {
            #expect(throws: Tool.HeaderParameter.AnnotationError.self) {
                try MCPRequestHeaders.parameters(
                    in: Self.nestedPropertiesSchema(levels: MCPRequestHeaders.maxSchemaDepth + 1, leaf: badLeaf))
            }
        }

        // Backtracking past an unannotated sibling branch reports only the offending branch's path.
        var multiBranch: Value = [
            "type": "object",
            "properties": [
                "a": Self.nestedPropertiesSchema(levels: 4, leaf: ["type": "string"]),
                "b": [
                    "type": "object",
                    "properties": [
                        "c": annotatedLeaf
                    ],
                ],
            ],
        ]
        for _ in 0..<MCPRequestHeaders.maxSchemaDepth {
            multiBranch = ["type": "object", "properties": ["p": multiBranch]]
        }
        do {
            _ = try MCPRequestHeaders.parameters(in: multiBranch)
            Issue.record("expected an error")
        } catch let error as Tool.HeaderParameter.AnnotationError {
            let expectedPrefix = Array(repeating: "p", count: MCPRequestHeaders.maxSchemaDepth).joined(separator: ".")
            #expect(error.message == "\(expectedPrefix).b.c: x-mcp-header nested deeper than \(MCPRequestHeaders.maxSchemaDepth)")
            #expect(!error.message.contains(".a."))
        }

        // A deep annotated sibling still rejects the tool whether it sorts before or after a valid shallow annotation.
        for siblingKey in ["a_deep", "tree"] {
            let mixedInvalid: Value = [
                "type": "object",
                "properties": [
                    "region": ["type": "string", "x-mcp-header": "Region"],
                    siblingKey: Self.nestedPropertiesSchema(levels: 35, leaf: annotatedLeaf),
                ],
            ]
            #expect(throws: Tool.HeaderParameter.AnnotationError.self) {
                try MCPRequestHeaders.parameters(in: mixedInvalid)
            }
        }

        // Very deep annotated properties reject iteratively with a bounded, sanitized error message.
        let forgedLeaf: Value = ["type": "string", "x-mcp-header": "X\r\nInjected: yes"]
        do {
            _ = try MCPRequestHeaders.parameters(in: Self.nestedPropertiesSchema(levels: 200, leaf: forgedLeaf))
            Issue.record("expected an error")
        } catch let error as Tool.HeaderParameter.AnnotationError {
            let description = "\(error)"
            #expect(description.hasSuffix("...: x-mcp-header nested deeper than \(MCPRequestHeaders.maxSchemaDepth)"))
            #expect(!description.contains("Injected"))
            #expect(!description.contains("\r"))
            #expect(!description.unicodeScalars.contains { $0.value < 0x20 })
            #expect(description.count < 220)
        }
    }

    @Test("Tools with 34-level unannotated properties stay listed and callable at 2026-07-28 and 2025-11-25")
    func testDeepUnannotatedPropertiesToolListedAndCallable() async throws {
        let schema = Self.nestedPropertiesSchema(levels: 34, leaf: ["type": "string"])
        let deepTool = Tool(name: "deep", description: nil, inputSchema: schema)
        let deepAnnotatedTool = Tool(
            name: "deep_annotated",
            description: nil,
            inputSchema: Self.nestedPropertiesSchema(levels: 34, leaf: ["type": "string", "x-mcp-header": "Deep"]))

        // Default 2026-07-28 stateless client/server over InMemoryTransport:
        // unannotated deep tool stays listed and callable; annotated deep tool is dropped.
        do {
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            let server = Server(info: .init(name: "deep", version: "1"), capabilities: .init(tools: .init()))
            await server.setHandler(for: ListTools.self) { _, _ in .init(tools: [deepTool, deepAnnotatedTool]) }
            await server.setHandler(for: CallTool.self) { _, _ in .init(content: [.text("ok")]) }
            try await server.start(transport: serverTransport)
            let client = Client(info: .init(name: "c", version: "1"))
            _ = try await client.connect(transport: clientTransport)
            #expect(try await client.listTools().tools.map(\.name) == ["deep"])
            let callResult = try await client.callTool(name: "deep", arguments: ["x": "ok"])
            #expect(callResult.isError != true)
            await client.disconnect()
            await server.stop()
        }

        // 2025-11-25 handshake control: both tools remain listed and callable.
        do {
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            let server = Server(info: .init(name: "deep", version: "1"), capabilities: .init(tools: .init()))
            await server.setHandler(for: ListTools.self) { _, _ in .init(tools: [deepTool, deepAnnotatedTool]) }
            await server.setHandler(for: CallTool.self) { _, _ in .init(content: [.text("ok")]) }
            try await server.start(transport: serverTransport)
            let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
            _ = try await client.connect(transport: clientTransport)
            #expect(try await client.listTools().tools.map(\.name) == ["deep", "deep_annotated"])
            let callResult = try await client.callTool(name: "deep", arguments: ["x": "ok"])
            #expect(callResult.isError != true)
            await client.disconnect()
            await server.stop()
        }

        // Stateless HTTP with both high-level addTool and low-level setHandler:
        // unannotated "deep" stays listed and callable; annotated "deep_annotated" is dropped and gets -32020.
        let meta =
            #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
        let listBody = #"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{\#(meta)}}"#
        let callBody =
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"deep","arguments":{"x":"ok"},\#(meta)}}"#
        let badCallBody =
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"deep_annotated","arguments":{"x":"ok"},\#(meta)}}"#
        for useHighLevel in [true, false] {
            let server = Server(info: .init(name: "deep", version: "1"), capabilities: .init(tools: .init()))
            if useHighLevel {
                await server.addTool(deepTool) { _, _ in .text("ok") }
                await server.addTool(deepAnnotatedTool) { _, _ in .text("ok") }
            } else {
                await server.setHandler(for: ListTools.self) { _, _ in .init(tools: [deepTool, deepAnnotatedTool]) }
                await server.setHandler(for: CallTool.self) { _, _ in .init(content: [.text("ok")]) }
            }
            let transport = StatelessHTTPServerTransport()
            try await server.start(transport: transport)

            let listResponse = await transport.handleRequest(
                HTTPRequest(
                    method: "POST",
                    headers: [
                        "Content-Type": "application/json",
                        "Accept": "application/json",
                        HTTPHeaderName.protocolVersion: "2026-07-28",
                        MCPRequestHeaders.method: "tools/list",
                    ],
                    body: Data(listBody.utf8),
                    path: "/mcp"))
            #expect(listResponse.statusCode == 200)
            let listJSON = try JSONDecoder().decode(Value.self, from: try #require(listResponse.bodyData))
            let listedNames =
                listJSON.objectValue?["result"]?.objectValue?["tools"]?.arrayValue?
                .compactMap { $0.objectValue?["name"]?.stringValue } ?? []
            #expect(listedNames == ["deep"])

            let callResponse = await transport.handleRequest(
                HTTPRequest(
                    method: "POST",
                    headers: [
                        "Content-Type": "application/json",
                        "Accept": "application/json",
                        HTTPHeaderName.protocolVersion: "2026-07-28",
                        MCPRequestHeaders.method: "tools/call",
                        MCPRequestHeaders.name: "deep",
                    ],
                    body: Data(callBody.utf8),
                    path: "/mcp"))
            #expect(callResponse.statusCode == 200)
            let callJSON = try JSONDecoder().decode(Value.self, from: try #require(callResponse.bodyData))
            #expect(callJSON.objectValue?["error"] == nil)

            let badCallResponse = await transport.handleRequest(
                HTTPRequest(
                    method: "POST",
                    headers: [
                        "Content-Type": "application/json",
                        "Accept": "application/json",
                        HTTPHeaderName.protocolVersion: "2026-07-28",
                        MCPRequestHeaders.method: "tools/call",
                        MCPRequestHeaders.name: "deep_annotated",
                    ],
                    body: Data(badCallBody.utf8),
                    path: "/mcp"))
            #expect(badCallResponse.statusCode == 400)
            let badCallJSON = try JSONDecoder().decode(Value.self, from: try #require(badCallResponse.bodyData))
            #expect(badCallJSON.objectValue?["error"]?.objectValue?["code"] == -32020)
            await server.stop()
        }
    }

    @Test("Errors name the property path, escaped and truncated, not the annotation")
    func testErrorDescriptions() {
        let forged = "X\r\nInjected: yes"
        let key = String(repeating: "k", count: 300) + "\u{7}"
        let tool = Tool(
            name: "t", description: nil,
            inputSchema: ["type": "object", "properties": [.init(stringLiteral: key): ["type": "string", "x-mcp-header": .string(forged)]]])
        do {
            _ = try tool.headerParameters()
            Issue.record("expected an error")
        } catch {
            let description = "\(error)"
            #expect(!description.contains("Injected"))
            #expect(!description.contains("\r"))
            #expect(!description.unicodeScalars.contains { $0.value < 0x20 })
            #expect(description.count < 220)
        }
        #expect(MCPRequestHeaders.sanitized("a\nb\u{1F600}") == "a?b?")
        #expect(MCPRequestHeaders.sanitized(String(repeating: "x", count: 200)).count == 131)
        #expect(MCPRequestHeaders.describe([]) == "(root)")
        #expect(MCPRequestHeaders.describe(["a\nb", "c\u{1F600}"]) == "a?b.c?")
        #expect(MCPRequestHeaders.describe([String(repeating: "x", count: 128)]) == String(repeating: "x", count: 128))
        #expect(
            MCPRequestHeaders.describe([String(repeating: "x", count: 128), ""])
                == String(repeating: "x", count: 128) + "...")
        #expect(
            MCPRequestHeaders.describe([String(repeating: "x", count: 127), ""])
                == String(repeating: "x", count: 127) + ".")
        #expect(
            MCPRequestHeaders.describe([String(repeating: "x", count: 127), "y"])
                == String(repeating: "x", count: 127) + "....")
    }

    @Test("Mcp-Param headers mirror present, non-null arguments")
    func testParameterHeaders() throws {
        let parameters: [Tool.HeaderParameter] = [
            .init(nameSuffix: "Region", path: ["region"], type: .string),
            .init(nameSuffix: "Priority", path: ["priority"], type: .integer),
            .init(nameSuffix: "Verbose", path: ["verbose"], type: .boolean),
            .init(nameSuffix: "Note", path: ["note"], type: .string),
            .init(nameSuffix: "Level", path: ["options", "level"], type: .integer),
        ]
        let arguments: Value = [
            "region": "us west", "priority": 42, "verbose": .null, "note": " x", "options": ["level": 2],
            "query": "unmirrored",
        ]
        #expect(
            MCPRequestHeaders.parameterHeaders(parameters, arguments: arguments) == [
                "Mcp-Param-Region": "us west",
                "Mcp-Param-Priority": "42",
                "Mcp-Param-Note": "=?base64?IHg=?=",
                "Mcp-Param-Level": "2",
            ])
    }
}

@Suite("Repeated request headers")
struct RepeatedRequestHeaderTests {
    private static let listBody =
        #"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#

    /// POSTs `tools/list` at 2026-07-28 with `headers` added to a server
    /// that serves it.
    private func post(_ headers: [String: String]) async throws -> HTTPResponse {
        let server = Server(info: .init(name: "headers", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: ListTools.self) { _, _ in .init(tools: []) }
        let transport = StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        var all = ["Content-Type": "application/json", "Accept": "application/json"]
        all.merge(headers) { $1 }
        let response = await transport.handleRequest(
            HTTPRequest(method: "POST", headers: all, body: Data(Self.listBody.utf8)))
        await server.stop()
        return response
    }

    private func errorCode(_ response: HTTPResponse) throws -> Value? {
        try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
            .objectValue?["error"]?.objectValue?["code"]
    }

    @Test("Keys that differ only in case are joined in key order, whatever the dictionary order")
    func caseVariantKeysAreJoined() {
        var forward: [String: String] = [:]
        forward["mcp-method"] = "a"
        forward["MCP-Method"] = "b"
        var backward: [String: String] = [:]
        backward["MCP-Method"] = "b"
        backward["mcp-method"] = "a"
        for headers in [forward, backward] {
            #expect(HTTPRequest(method: "POST", headers: headers).value(forHeader: "Mcp-Method") == "b, a")
        }
        #expect(HTTPRequest(method: "POST", headers: ["Mcp-Method": "a"]).value(forHeader: "mcp-method") == "a")
    }

    @Test("The headers of one request are served")
    func singleHeaders() async throws {
        let response = try await post([HTTPHeaderName.protocolVersion: "2026-07-28", "Mcp-Method": "tools/list"])
        #expect(response.statusCode == 200)
    }

    @Test(
        "A repeated MCP-Protocol-Version or Mcp-Method is -32020",
        arguments: [
            [HTTPHeaderName.protocolVersion: "2026-07-28, 2026-07-28", "Mcp-Method": "tools/list"],
            ["MCP-Protocol-Version": "2026-07-28", "mcp-protocol-version": "2026-07-28", "Mcp-Method": "tools/list"],
            [HTTPHeaderName.protocolVersion: "2026-07-28", "Mcp-Method": "tools/list, tools/list"],
            [HTTPHeaderName.protocolVersion: "2026-07-28", "mcp-method": "tools/list", "Mcp-Method": "tools/call"],
        ])
    func repeatedHeaders(_ headers: [String: String]) async throws {
        let response = try await post(headers)
        #expect(response.statusCode == 400)
        #expect(try errorCode(response) == -32020)
    }

    @Test("A repeated handshake MCP-Protocol-Version stays -32022")
    func repeatedHandshakeVersion() async throws {
        let response = try await post([HTTPHeaderName.protocolVersion: "2025-11-25, 2025-11-25"])
        #expect(response.statusCode == 400)
        #expect(try errorCode(response) == -32022)
    }
}

@Suite("Header field lines")
struct HeaderFieldLineTests {
    private static let meta =
        #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#

    private static func call(_ name: String, arguments: String = "{}") -> String {
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"\#(name)","arguments":\#(arguments),\#(meta)}}"#
    }

    /// The headers of a 2026-07-28 `tools/call` of `name`, then `extra`.
    private static func fields(
        calling name: String, _ extra: [(name: String, value: String)] = []
    ) -> [(name: String, value: String)] {
        [
            ("Content-Type", "application/json"), ("Accept", "application/json"),
            (HTTPHeaderName.protocolVersion, "2026-07-28"), (MCPRequestHeaders.method, "tools/call"),
            (MCPRequestHeaders.name, name),
        ] + extra
    }

    /// Sends `body` with `fields` to a server with a `route` tool that
    /// mirrors `region` into `Mcp-Param-Region`.
    private func post(_ body: String, fields: [(name: String, value: String)]) async throws -> HTTPResponse {
        let server = Server(info: .init(name: "fields", version: "1"), capabilities: .init(tools: .init()))
        let route = Tool(
            name: "route", description: nil,
            inputSchema: ["type": "object", "properties": ["region": ["type": "string", "x-mcp-header": "Region"]]])
        await server.setHandler(for: ListTools.self) { _, _ in .init(tools: [route]) }
        await server.setHandler(for: CallTool.self) { params, _ in .init(content: [.text(params.name)]) }
        let transport = StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        let response = await transport.handleRequest(
            HTTPRequest(method: "POST", headerFields: fields, body: Data(body.utf8), path: "/mcp"))
        await server.stop()
        return response
    }

    private func errorCode(_ response: HTTPResponse) throws -> Value? {
        try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
            .objectValue?["error"]?.objectValue?["code"]
    }

    @Test("Field lines are folded case-insensitively and joined in order; each value stays readable")
    func folding() {
        let request = HTTPRequest(
            method: "POST",
            headerFields: [("Accept", "application/json"), ("X-Tag", "a"), ("x-tag", "b"), ("X-TAG", "c")])
        #expect(request.headers == ["Accept": "application/json", "X-Tag": "a, b, c"])
        #expect(request.value(forHeader: "x-tag") == "a, b, c")
        #expect(request.values(forHeader: "X-Tag") == ["a", "b", "c"])
        #expect(request.values(forHeader: "Accept") == ["application/json"])
        #expect(request.values(forHeader: "Missing") == [])

        let dictionary = HTTPRequest(method: "POST", headers: ["X-Tag": "a, b"])
        #expect(dictionary.values(forHeader: "x-tag") == ["a, b"])
    }

    @Test("One line of each header is served, including a name with a comma")
    func singleLines() async throws {
        for (name, arguments, extra) in [
            ("route", #"{"region":"us"}"#, [(name: "Mcp-Param-Region", value: "us")]),
            ("a,b", "{}", []),
        ] {
            let response = try await post(Self.call(name, arguments: arguments), fields: Self.fields(calling: name, extra))
            #expect(response.statusCode == 200, "\(name)")
        }
    }

    @Test("A repeated single-valued header on separate lines is -32020, even with equal values")
    func repeatedLines() async throws {
        let cases: [(String, [(name: String, value: String)])] = [
            ("protocol version", [(HTTPHeaderName.protocolVersion, "2026-07-28")]),
            ("method", [("mcp-method", "tools/call")]),
            ("name", [("MCP-NAME", "route")]),
            ("parameter", [("Mcp-Param-Region", "us"), ("mcp-param-region", "us")]),
        ]
        for (label, extra) in cases {
            let response = try await post(
                Self.call("route", arguments: #"{"region":"us"}"#), fields: Self.fields(calling: "route", extra))
            #expect(response.statusCode == 400, "\(label)")
            #expect(try errorCode(response) == -32020, "\(label)")
        }
    }

    @Test("argument(at:in:) and validate match keys and values by exact code points")
    func exactCodePointMatching() throws {
        // U+212A KELVIN SIGN equals "K", and "e\u{0301}" equals "\u{00E9}" in Swift String.
        let schema: Value = [
            "type": "object",
            "properties": [
                "Key": ["type": "string", "x-mcp-header": "Key"]
            ],
        ]
        let parameters = try MCPRequestHeaders.parameters(in: schema)
        #expect(MCPRequestHeaders.argument(at: ["Key"], in: ["\u{212A}ey": "v"]) == nil)
        #expect(MCPRequestHeaders.argument(at: ["Key"], in: ["Key": "v"]) == .string("v"))

        let exact = MCPRequestHeaders.validate(
            parameters, arguments: ["Key": "caf\u{E9}"],
            header: { _ in MCPRequestHeaders.encode("caf\u{E9}") })
        #expect(exact == nil)

        let nfdHeader = MCPRequestHeaders.validate(
            parameters, arguments: ["Key": "caf\u{E9}"],
            header: { _ in MCPRequestHeaders.encode("cafe\u{301}") })
        #expect(nfdHeader != nil)

        let kelvinHeader = MCPRequestHeaders.validate(
            parameters, arguments: ["Key": "Kelvin"],
            header: { _ in MCPRequestHeaders.encode("\u{212A}elvin") })
        #expect(kelvinHeader != nil)

        // Canonically equivalent argument key is rejected whether the header is sent or omitted.
        let kelvinKeyWithHeader = MCPRequestHeaders.validate(
            parameters, arguments: ["\u{212A}ey": "v"],
            header: { _ in "v" })
        #expect(kelvinKeyWithHeader != nil)

        let kelvinKeyWithoutHeader = MCPRequestHeaders.validate(
            parameters, arguments: ["\u{212A}ey": "v"],
            header: { _ in nil })
        #expect(kelvinKeyWithoutHeader != nil)

        // Nested canonical key mismatch is also rejected.
        let nestedSchema: Value = [
            "type": "object",
            "properties": [
                "Key": [
                    "type": "object",
                    "properties": [
                        "leaf": ["type": "string", "x-mcp-header": "Leaf"]
                    ],
                ]
            ],
        ]
        let nestedParameters = try MCPRequestHeaders.parameters(in: nestedSchema)
        #expect(
            MCPRequestHeaders.validate(
                nestedParameters, arguments: ["\u{212A}ey": ["leaf": "v"]], header: { _ in nil }) != nil)
    }
}

@Suite("Request header value validation", .timeLimit(.minutes(2)))
struct RequestHeaderValueValidationTests {
    private static let valuesRequiringEncoding = [
        "café", "東京", "a\tb", "a\nb", "a\rb", "a\u{0}b", "a\u{7f}b", " padded ",
    ]

    @Test("Unencoded non-ASCII and control characters do not decode")
    func invalidLiteralValues() {
        let controls = (0..<32 as Range<UInt8>).map { "a" + String(Unicode.Scalar($0)) + "b" }
        for value in controls + ["café", "東京", "a\u{7f}b", "\u{a0}route", "route\u{2003}"] {
            #expect(MCPRequestHeaders.decode(value) == nil)
            #expect(MCPRequestHeaders.decode(MCPRequestHeaders.encode(value)) == value)
        }
    }

    @Test("Only HTTP spaces and tabs are ignored around header field values")
    func optionalWhitespace() {
        #expect(MCPRequestHeaders.decode(" \techo\t ") == "echo")
        #expect(MCPRequestHeaders.decode("\t =?base64?SGVsbG8=?= \t") == "Hello")
        #expect(MCPRequestHeaders.decode("\rroute") == nil)
        #expect(MCPRequestHeaders.decode("route\n") == nil)
        #expect(MCPRequestHeaders.decode("\u{a0}route") == nil)
        #expect(MCPRequestHeaders.decode("route\u{2003}") == nil)
    }

    private func call(
        value: String, nameHeader: Bool, encoded: Bool, surroundingWhitespace: String = "",
        headerOverrides: [String: String] = [:]
    ) async throws -> (HTTPResponse, Int) {
        let name = nameHeader ? value : "route"
        let region = nameHeader ? "us" : value
        let calls = Counter()
        let server = Server(info: .init(name: "header-values", version: "1"), capabilities: .init(tools: .init()))
        let tool = Tool(name: name, description: nil, inputSchema: [
            "type": "object", "properties": ["region": ["type": "string", "x-mcp-header": "Region"]],
        ])
        await server.setHandler(for: ListTools.self) { _, _ in .init(tools: [tool]) }
        await server.setHandler(for: CallTool.self) { _, _ in
            await calls.increment()
            return .init(content: [.text("ok")])
        }
        let body: Value = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": [
            "name": .string(name), "arguments": ["region": .string(region)], "_meta": [
                MetaKey.protocolVersion: "2026-07-28", MetaKey.clientCapabilities: [:],
            ],
        ]]
        let data = try JSONEncoder().encode(body)
        let raw = surroundingWhitespace + (encoded ? MCPRequestHeaders.encode(value) : value) + surroundingWhitespace
        let transport = StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        var headers = [
            "Content-Type": "application/json", "Accept": "application/json",
            HTTPHeaderName.protocolVersion: "2026-07-28", MCPRequestHeaders.method: "tools/call",
            MCPRequestHeaders.name: nameHeader ? raw : "route",
            "Mcp-Param-Region": nameHeader ? "us" : raw,
        ]
        headers.merge(headerOverrides) { _, override in override }
        let response = await transport.handleRequest(HTTPRequest(method: "POST", headers: headers, body: data))
        await server.stop()
        return (response, await calls.value)
    }

    @Test("Both server header paths reject unencoded invalid values before calling the tool handler", arguments: [false, true])
    func rejectedValues(nameHeader: Bool) async throws {
        for value in Self.valuesRequiringEncoding {
            let (response, calls) = try await call(value: value, nameHeader: nameHeader, encoded: false)
            #expect(response.statusCode == 400)
            let body = try JSONDecoder().decode(Value.self, from: #require(response.bodyData))
            #expect(body.objectValue?["error"]?.objectValue?["code"] == -32020)
            #expect(body.objectValue?["id"] == 1)
            #expect(calls == 0)
        }
    }

    @Test("Both server header paths accept correctly encoded values", arguments: [false, true])
    func encodedValues(nameHeader: Bool) async throws {
        for value in Self.valuesRequiringEncoding {
            let (response, calls) = try await call(value: value, nameHeader: nameHeader, encoded: true)
            #expect(response.statusCode == 200)
            #expect(calls == 1)
        }
    }

    @Test("HTTP optional whitespace does not change valid literal or encoded values", arguments: [false, true])
    func paddedHeaders(nameHeader: Bool) async throws {
        for (value, encoded) in [("route", false), ("café", true)] {
            let (response, calls) = try await call(
                value: value, nameHeader: nameHeader, encoded: encoded, surroundingWhitespace: " \t")
            #expect(response.statusCode == 200)
            #expect(calls == 1)
        }
    }

    @Test("Non-ASCII padding is not HTTP optional whitespace", arguments: [false, true])
    func nonASCIIWhitespace(nameHeader: Bool) async throws {
        for whitespace in ["\u{a0}", "\u{2003}"] {
            let (response, calls) = try await call(
                value: "route", nameHeader: nameHeader, encoded: false, surroundingWhitespace: whitespace)
            #expect(response.statusCode == 400)
            let body = try JSONDecoder().decode(Value.self, from: #require(response.bodyData))
            #expect(body.objectValue?["error"]?.objectValue?["code"] == -32020)
            #expect(calls == 0)
        }
    }

    @Test("Literal ASCII spaces and punctuation succeed on both server header paths", arguments: [false, true])
    func printableASCIIValues(nameHeader: Bool) async throws {
        for value in ["us west", "https://example.com/a?x=1%20z&y=2", "!#$%&'()*+,-./:;<=>?@[\\]^_`{|}~"] {
            let (response, calls) = try await call(value: value, nameHeader: nameHeader, encoded: false)
            #expect(response.statusCode == 200)
            #expect(calls == 1)
        }
    }

    @Test("Literal validation leaves Base64 sentinels unchanged")
    func literalDoesNotDecode() {
        let encoded = MCPRequestHeaders.encode("café")
        #expect(MCPRequestHeaders.literalValue(" \t" + encoded + "\t ") == encoded)
    }

    @Test("Method and protocol version headers accept only HTTP optional whitespace",
          arguments: [MCPRequestHeaders.method, HTTPHeaderName.protocolVersion])
    func literalStandardHeaders(header: String) async throws {
        let value = header == MCPRequestHeaders.method ? "tools/call" : "2026-07-28"
        let (valid, validCalls) = try await call(
            value: "route", nameHeader: true, encoded: false,
            headerOverrides: [header: " \t" + value + "\t "])
        #expect(valid.statusCode == 200)
        #expect(validCalls == 1)

        for invalid in ["\u{a0}" + value + "\u{2003}", "\r" + value, value + "\n",
                        value + "\u{7f}", value + "\té", "=?base64?" + Data(value.utf8).base64EncodedString() + "?="] {
            let (response, calls) = try await call(
                value: "route", nameHeader: true, encoded: false, headerOverrides: [header: invalid])
            #expect(response.statusCode == 400)
            let body = try JSONDecoder().decode(Value.self, from: #require(response.bodyData))
            // The default version validator rejects unsupported revisions before body/header checks.
            let expectedCode: Value = header == HTTPHeaderName.protocolVersion ? -32022 : -32020
            #expect(body.objectValue?["error"]?.objectValue?["code"] == expectedCode)
            #expect(body.objectValue?["id"] == 1)
            #expect(calls == 0)
        }
    }

    @Test("Protocol version routing rejects invalid literals and preserves known and unknown revisions")
    func versionRouting() {
        for version in ["2026-07-28", "2099-01-01"] {
            let request = HTTPRequest(method: "POST", headers: [HTTPHeaderName.protocolVersion: " \t" + version + "\t "])
            #expect(request.statelessProtocolVersion == version)
        }
        for version in [" \t2025-11-25\t ", " \t", "\u{a0}2026-07-28\u{2003}",
                        "2026-07-28\n", "2026-07-28\u{7f}", "2026-07-\t28"] {
            let request = HTTPRequest(method: "POST", headers: [HTTPHeaderName.protocolVersion: version])
            #expect(request.statelessProtocolVersion == nil)
        }
        #expect(HTTPRequest(method: "POST").statelessProtocolVersion == nil)
    }

    @Test("Invalid name encoding is distinguished from a valid name that does not match")
    func nameErrorDetails() async throws {
        for (raw, detail) in [
            ("café", "Mcp-Name header has invalid characters or Base64"),
            ("=?base64?%%%?=", "Mcp-Name header has invalid characters or Base64"),
            ("wrong", "Mcp-Name header does not match the request"),
            (MCPRequestHeaders.encode("café"), "Mcp-Name header does not match the request"),
        ] {
            let (response, calls) = try await call(
                value: "route", nameHeader: true, encoded: false,
                headerOverrides: [MCPRequestHeaders.name: raw])
            #expect(response.statusCode == 400)
            let body = try JSONDecoder().decode(Value.self, from: #require(response.bodyData))
            let error = body.objectValue?["error"]?.objectValue
            #expect(error?["code"] == -32020)
            #expect(error?["data"]?.objectValue?["detail"] == .string(detail))
            #expect(calls == 0)
        }
    }
}
