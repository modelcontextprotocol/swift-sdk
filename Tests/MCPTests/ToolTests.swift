import Foundation
import Testing

@testable import MCP

@Suite("Tool Tests")
struct ToolTests {
    @Test("Tool initialization with valid parameters")
    func testToolInitialization() throws {
        let tool = Tool(
            name: "test_tool",
            description: "A test tool",
            inputSchema: .object([
                "properties": .object([
                    "param1": .string("Test parameter")
                ])
            ])
        )

        #expect(tool.name == "test_tool")
        #expect(tool.description == "A test tool")
        #expect(tool.inputSchema != nil)
        #expect(tool.title == nil)
        #expect(tool.outputSchema == nil)
    }

    @Test("A tool without a description encodes no description key")
    func testToolWithoutDescriptionOmitsKey() throws {
        let tool = Tool(name: "bare", description: nil, inputSchema: ["type": "object"])
        let object = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(tool)).objectValue
        #expect(object?["description"] == nil)
        #expect(object?["name"] == "bare")
        let decoded = try JSONDecoder().decode(Tool.self, from: JSONEncoder().encode(tool))
        #expect(decoded.description == nil)
    }

    @Test("Tool Annotations initialization and properties")
    func testToolAnnotationsInitialization() throws {
        // Empty annotations
        let emptyAnnotations = Tool.Annotations()
        #expect(emptyAnnotations.isEmpty)
        #expect(emptyAnnotations.title == nil)
        #expect(emptyAnnotations.readOnlyHint == nil)
        #expect(emptyAnnotations.destructiveHint == nil)
        #expect(emptyAnnotations.idempotentHint == nil)
        #expect(emptyAnnotations.openWorldHint == nil)

        // Full annotations
        let fullAnnotations = Tool.Annotations(
            title: "Test Tool",
            readOnlyHint: true,
            destructiveHint: false,
            idempotentHint: true,
            openWorldHint: false
        )

        #expect(!fullAnnotations.isEmpty)
        #expect(fullAnnotations.title == "Test Tool")
        #expect(fullAnnotations.readOnlyHint == true)
        #expect(fullAnnotations.destructiveHint == false)
        #expect(fullAnnotations.idempotentHint == true)
        #expect(fullAnnotations.openWorldHint == false)

        // Partial annotations - should not be empty
        let partialAnnotations = Tool.Annotations(title: "Partial Test")
        #expect(!partialAnnotations.isEmpty)
        #expect(partialAnnotations.title == "Partial Test")
    }

    @Test("Tool Annotations encoding and decoding")
    func testToolAnnotationsEncodingDecoding() throws {
        let annotations = Tool.Annotations(
            title: "Test Tool",
            readOnlyHint: true,
            destructiveHint: false,
            idempotentHint: true,
            openWorldHint: false
        )

        #expect(!annotations.isEmpty)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(annotations)
        let decoded = try decoder.decode(Tool.Annotations.self, from: data)

        #expect(decoded.title == annotations.title)
        #expect(decoded.readOnlyHint == annotations.readOnlyHint)
        #expect(decoded.destructiveHint == annotations.destructiveHint)
        #expect(decoded.idempotentHint == annotations.idempotentHint)
        #expect(decoded.openWorldHint == annotations.openWorldHint)

        // Test that empty annotations are encoded as expected
        let emptyAnnotations = Tool.Annotations()
        let emptyData = try encoder.encode(emptyAnnotations)
        let decodedEmpty = try decoder.decode(Tool.Annotations.self, from: emptyData)

        #expect(decodedEmpty.isEmpty)
    }

    @Test("Tool with annotations encoding and decoding")
    func testToolWithAnnotationsEncodingDecoding() throws {
        let annotations = Tool.Annotations(
            title: "Calculator",
            destructiveHint: false
        )

        let tool = Tool(
            name: "calculate",
            description: "Performs calculations",
            inputSchema: .object([
                "properties": .object([
                    "expression": .string("Mathematical expression to evaluate")
                ])
            ]),
            annotations: annotations
        )

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(tool)
        let decoded = try decoder.decode(Tool.self, from: data)

        #expect(decoded.name == tool.name)
        #expect(decoded.description == tool.description)
        #expect(decoded.annotations.title == annotations.title)
        #expect(decoded.annotations.destructiveHint == annotations.destructiveHint)

        // Verify that the annotations field is properly included in the JSON
        let jsonString = String(data: data, encoding: .utf8)!
        #expect(jsonString.contains("\"annotations\""))
        #expect(jsonString.contains("\"title\":\"Calculator\""))
    }

    @Test("Tool with empty annotations")
    func testToolWithEmptyAnnotations() throws {
        var tool = Tool(
            name: "test_tool",
            description: "Test tool description",
            inputSchema: [:]
        )

        do {
            #expect(tool.annotations.isEmpty)

            let encoder = JSONEncoder()
            let data = try encoder.encode(tool)

            // Verify that empty annotations are not included in the JSON
            let jsonString = String(data: data, encoding: .utf8)!
            #expect(!jsonString.contains("\"annotations\""))
        }

        do {
            tool.annotations.title = "Test"

            #expect(!tool.annotations.isEmpty)

            let encoder = JSONEncoder()
            let data = try encoder.encode(tool)

            // Verify that empty annotations are not included in the JSON
            let jsonString = String(data: data, encoding: .utf8)!
            #expect(jsonString.contains("\"annotations\""))
        }
    }

    @Test("Tool with explicit empty annotations")
    func testToolWithExplicitEmptyAnnotations() throws {
        let tool = Tool(
            name: "test_tool",
            description: "Test tool description",
            inputSchema: [:],
            annotations: .init()
        )

        #expect(tool.annotations.isEmpty)

        let encoder = JSONEncoder()
        let data = try encoder.encode(tool)

        // Verify that empty annotations are not included in the JSON
        let jsonString = String(data: data, encoding: .utf8)!
        #expect(!jsonString.contains("\"annotations\""))
    }

    @Test("Tool encoding and decoding")
    func testToolEncodingDecoding() throws {
        let tool = Tool(
            name: "test_tool",
            description: "Test tool description",
            inputSchema: .object([
                "properties": .object([
                    "param1": .string("String parameter"),
                    "param2": .int(42),
                ])
            ])
        )

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(tool)
        let decoded = try decoder.decode(Tool.self, from: data)

        #expect(decoded.name == tool.name)
        #expect(decoded.description == tool.description)
        #expect(decoded.inputSchema == tool.inputSchema)
    }

    @Test("Tool encoding and decoding with title and output schema")
    func testToolEncodingDecodingWithTitleAndOutputSchema() throws {
        let tool = Tool(
            name: "test_tool",
            description: "Test tool description",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "param1": .string("String parameter")
                ]),
            ]),
            title: "Readable Test Tool",
            outputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "result": .string("String result")
                ]),
            ])
        )

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(tool)
        let decoded = try decoder.decode(Tool.self, from: data)

        #expect(decoded.title == tool.title)
        #expect(decoded.outputSchema == tool.outputSchema)

        let jsonString = String(decoding: data, as: UTF8.self)
        #expect(jsonString.contains("\"title\":\"Readable Test Tool\""))
        #expect(jsonString.contains("\"outputSchema\""))
    }

    @Test("Text content encoding and decoding")
    func testToolContentTextEncoding() throws {
        let content = Tool.Content.text("Hello, world!")
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(content)
        let decoded = try decoder.decode(Tool.Content.self, from: data)

        if case .text(let text, _, _) = decoded {
            #expect(text == "Hello, world!")
        } else {
            #expect(Bool(false), "Expected text content")
        }
    }

    @Test("Image content encoding and decoding")
    func testToolContentImageEncoding() throws {
        let content = Tool.Content.image(
            Data("image bytes".utf8),
            mimeType: "image/png",
            annotations: nil,
            meta: nil
        )
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(content)
        let decoded = try decoder.decode(Tool.Content.self, from: data)

        if case .image(let data, let mimeType, _, _) = decoded {
            #expect(data == Data("image bytes".utf8))
            #expect(mimeType == "image/png")
        } else {
            #expect(Bool(false), "Expected image content")
        }
    }

    @Test("Resource content encoding and decoding")
    func testToolContentResourceEncoding() throws {
        let resourceContent = Resource.Content.text(
            "Sample text",
            uri: "file://test.txt",
            mimeType: "text/plain"
        )
        let content = Tool.Content.resource(resourceContent, annotations: nil, meta: nil)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(content)
        let decoded = try decoder.decode(Tool.Content.self, from: data)

        if case .resource(let resource, let annotations, let meta) = decoded {
            #expect(resource.uri == "file://test.txt")
            #expect(resource.mimeType == "text/plain")
            #expect(resource.body == .text("Sample text"))
            #expect(annotations == nil)
            #expect(meta == nil)
        } else {
            #expect(Bool(false), "Expected resource content")
        }
    }

    @Test("Resource link content includes title")
    func testToolContentResourceLinkEncoding() throws {
        let content = Tool.Content.resourceLink(
            Resource(
                name: "resource_name",
                uri: "file://resource.txt",
                title: "Resource Title",
                description: "Resource description",
                mimeType: "text/plain"
            )
        )
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(content)
        let jsonString = String(decoding: data, as: UTF8.self)
        #expect(jsonString.contains("\"title\":\"Resource Title\""))

        let decoded = try decoder.decode(Tool.Content.self, from: data)
        if case .resourceLink(let resource) = decoded {
            #expect(resource.uri == "file://resource.txt")
            #expect(resource.name == "resource_name")
            #expect(resource.title == "Resource Title")
            #expect(resource.description == "Resource description")
            #expect(resource.mimeType == "text/plain")
            #expect(resource.annotations == nil)
        } else {
            #expect(Bool(false), "Expected resourceLink content")
        }
    }

    @Test("Resource link content round-trips all Resource fields on the wire")
    func testToolContentResourceLinkRoundTripsFullResource() throws {
        let annotations = Annotations(
            audience: [.user, .assistant],
            priority: 0.8,
            lastModified: "2026-01-04T12:00:00Z"
        )
        let icons = [
            Icon(src: "https://example.com/icon.png", mimeType: "image/png", sizes: ["48x48"], theme: .dark)
        ]
        let meta = Metadata(fields: ["vendor.example/origin": .string("link")])
        let resource = Resource(
            name: "report",
            uri: "file:///report.pdf",
            title: "Quarterly Report",
            description: "Q1 summary",
            mimeType: "application/pdf",
            size: 4096,
            annotations: annotations,
            icons: icons,
            meta: meta
        )
        let content = ContentBlock.resourceLink(resource)

        let wire = try wireString(content)
        let wireObject = try JSONDecoder().decode(Value.self, from: Data(wire.utf8)).objectValue
        #expect(wireObject?["type"] == "resource_link")
        #expect(wireObject?["name"] == "report")
        #expect(wireObject?["uri"] == "file:///report.pdf")
        #expect(wireObject?["title"] == "Quarterly Report")
        #expect(wireObject?["description"] == "Q1 summary")
        #expect(wireObject?["mimeType"] == "application/pdf")
        #expect(wireObject?["size"] == 4096)
        #expect(wireObject?["annotations"] != nil)
        #expect(wireObject?["icons"] != nil)
        #expect(wireObject?["_meta"] == ["vendor.example/origin": "link"])

        let decoded = try JSONDecoder().decode(ContentBlock.self, from: Data(wire.utf8))
        #expect(decoded == content)
        if case .resourceLink(let decodedResource) = decoded {
            #expect(decodedResource == resource)
        } else {
            Issue.record("Expected resourceLink content")
        }
    }

    @Test("Audio content encoding and decoding")
    func testToolContentAudioEncoding() throws {
        let content = Tool.Content.audio(
            Data("audio bytes".utf8),
            mimeType: "audio/wav",
            annotations: nil,
            meta: nil
        )
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(content)
        let decoded = try decoder.decode(Tool.Content.self, from: data)

        if case .audio(let data, let mimeType, _, _) = decoded {
            #expect(data == Data("audio bytes".utf8))
            #expect(mimeType == "audio/wav")
        } else {
            #expect(Bool(false), "Expected audio content")
        }
    }

    @Test("Text content encoding includes annotations and meta fields")
    func testToolContentTextEncodingIncludesAnnotationsAndMeta() throws {
        let annotations = Annotations(
            audience: [.assistant],
            priority: 0.75,
            lastModified: "2026-01-01T00:00:00Z"
        )
        let meta = Metadata(fields: [
            "vendor.example/source": .string("tool-text")
        ])
        let expected = Tool.Content.text(
            "Hello with metadata",
            annotations: annotations,
            meta: meta
        )

        let data = try JSONEncoder().encode(expected)
        let decoded = try JSONDecoder().decode(Tool.Content.self, from: data)
        #expect(decoded == expected)
    }

    @Test("Image content encoding includes annotations and meta fields")
    func testToolContentImageEncodingIncludesAnnotationsAndMeta() throws {
        let annotations = Annotations(
            audience: [.user],
            priority: 0.9,
            lastModified: "2026-01-02T00:00:00Z"
        )
        let meta = Metadata(fields: [
            "vendor.example/source": .string("tool-image")
        ])
        let expected = Tool.Content.image(
            Data([0xFF, 0xD8, 0xFF]),
            mimeType: "image/jpeg",
            annotations: annotations,
            meta: meta
        )

        let data = try JSONEncoder().encode(expected)
        let decoded = try JSONDecoder().decode(Tool.Content.self, from: data)
        #expect(decoded == expected)
    }

    @Test("Audio content encoding includes annotations and meta fields")
    func testToolContentAudioEncodingIncludesAnnotationsAndMeta() throws {
        let annotations = Annotations(
            audience: [.assistant],
            priority: 0.4,
            lastModified: "2026-01-03T00:00:00Z"
        )
        let meta = Metadata(fields: [
            "vendor.example/source": .string("tool-audio")
        ])
        let expected = Tool.Content.audio(
            Data([0x49, 0x44, 0x33]),
            mimeType: "audio/mp3",
            annotations: annotations,
            meta: meta
        )

        let data = try JSONEncoder().encode(expected)
        let decoded = try JSONDecoder().decode(Tool.Content.self, from: data)
        #expect(decoded == expected)
    }

    @Test("Image content encodes its bytes as base64 data")
    func imageGolden() throws {
        let content = Tool.Content.image(Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png")
        #expect(try wireString(content) == #"{"data":"iVBORw==","mimeType":"image/png","type":"image"}"#)
    }

    @Test("Audio content encodes its bytes as base64 data")
    func audioGolden() throws {
        let content = Tool.Content.audio(Data("RIFF".utf8), mimeType: "audio/wav")
        #expect(try wireString(content) == #"{"data":"UklGRg==","mimeType":"audio/wav","type":"audio"}"#)
    }

    @Test("Image and audio decode a fixed base64 literal")
    func decodeLiteral() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        for data in [#""iVBORw==""#, #""iVBO\nRw""#] {
            let image = #"{"type":"image","data":\#(data),"mimeType":"image/png"}"#
            #expect(try JSONDecoder().decode(Tool.Content.self, from: Data(image.utf8)) == .image(png, mimeType: "image/png"))
            let audio = #"{"type":"audio","data":\#(data),"mimeType":"audio/wav"}"#
            #expect(try JSONDecoder().decode(Tool.Content.self, from: Data(audio.utf8)) == .audio(png, mimeType: "audio/wav"))
        }
    }

    @Test("Image and audio data that is not base64 fails", arguments: ["image", "audio"])
    func invalidData(type: String) throws {
        let json = #"{"type":"\#(type)","data":"not base64!","mimeType":"x/y"}"#
        let error = try #require(throws: DecodingError.self) {
            try JSONDecoder().decode(Tool.Content.self, from: Data(json.utf8))
        }
        guard case .dataCorrupted = error else {
            Issue.record("Expected dataCorrupted, got \(error)")
            return
        }
        #expect(codingPath(of: error) == ["data"])
    }

    @Test("A tool result with a non-base64 image fails with ResultDecodingError")
    func clientRefusesInvalidImage() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: RawResult<CallTool>.self) { _, _ in
            ["content": [["type": "image", "data": "%%%", "mimeType": "image/png"]]]
        }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "c", version: "1"))
        try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect(); await server.stop() } }

        do {
            _ = try await client.callTool(name: "t")
            Issue.record("Expected a response decoding error")
        } catch let error as ResultDecodingError {
            #expect(error.expectedTypeName == String(reflecting: CallTool.Result.self))
            #expect(codingPath(of: error.underlyingError) == ["content", "0", "data"])
            #expect(!error.description.contains("%%%"))
        }
    }

    @Test("ListTools parameters validation")
    func testListToolsParameters() throws {
        let params = ListTools.Parameters(cursor: "next_page")
        #expect(params.cursor == "next_page")

        let emptyParams = ListTools.Parameters()
        #expect(emptyParams.cursor == nil)
        #expect(ListTools.Parameters(cursor: nil) == emptyParams)
    }

    @Test("Tool.init defaults description to nil and places execution before meta")
    func testToolInitDefaultsAndOrder() {
        let minimal = Tool(name: "ping")
        #expect(minimal.name == "ping")
        #expect(minimal.description == nil)
        #expect(minimal.inputSchema == ["type": "object"])

        let meta = Metadata(fields: ["vendor.example/k": .string("v")])
        let withTaskAndMeta = Tool(
            name: "job",
            execution: .taskOptional,
            meta: meta
        )
        #expect(withTaskAndMeta.execution == .taskOptional)
        #expect(withTaskAndMeta.meta == meta)
    }

    @Test("ListTools request decoding with omitted params")
    func testListToolsRequestDecodingWithOmittedParams() throws {
        // Test decoding when params field is omitted
        let jsonString = """
            {"jsonrpc":"2.0","id":"test-id","method":"tools/list"}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Request<ListTools>.self, from: data)

        #expect(decoded.id == "test-id")
        #expect(decoded.method == ListTools.name)
    }

    @Test("ListTools request decoding with null params")
    func testListToolsRequestDecodingWithNullParams() throws {
        // Test decoding when params field is null
        let jsonString = """
            {"jsonrpc":"2.0","id":"test-id","method":"tools/list","params":null}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Request<ListTools>.self, from: data)

        #expect(decoded.id == "test-id")
        #expect(decoded.method == ListTools.name)
    }

    @Test("ListTools result validation")
    func testListToolsResult() throws {
        let tools = [
            Tool(name: "tool1", description: "First tool", inputSchema: [:]),
            Tool(name: "tool2", description: "Second tool", inputSchema: [:]),
        ]

        let result = ListTools.Result(tools: tools, nextCursor: "next_page")
        #expect(result.tools.count == 2)
        #expect(result.tools[0].name == "tool1")
        #expect(result.tools[1].name == "tool2")
        #expect(result.nextCursor == "next_page")
    }

    @Test("CallTool parameters validation")
    func testCallToolParameters() throws {
        let arguments: [String: Value] = [
            "param1": .string("value1"),
            "param2": .int(42),
        ]

        let params = CallTool.Parameters(name: "test_tool", arguments: arguments)
        #expect(params.name == "test_tool")
        #expect(params.arguments?["param1"] == .string("value1"))
        #expect(params.arguments?["param2"] == .int(42))
    }

    @Test("CallTool success result validation")
    func testCallToolResult() throws {
        let content = [
            Tool.Content.text("Result 1"),
            Tool.Content.text("Result 2"),
        ]

        let result = CallTool.Result(content: content)
        #expect(result.content.count == 2)
        #expect(result.isError == false)

        if case .text(let text, _, _) = result.content[0] {
            #expect(text == "Result 1")
        } else {
            #expect(Bool(false), "Expected text content")
        }
    }

    @Test("CallTool error result validation")
    func testCallToolErrorResult() throws {
        let errorContent = [Tool.Content.text("Error message")]
        let errorResult = CallTool.Result(content: errorContent, isError: true)
        #expect(errorResult.content.count == 1)
        #expect(errorResult.isError == true)

        if case .text(let text, _, _) = errorResult.content[0] {
            #expect(text == "Error message")
        } else {
            #expect(Bool(false), "Expected error text content")
        }
    }

    @Test("CallTool.Result(structuredContent:) disambiguates Value? and Encodable overloads")
    func testCallToolResultStructuredContentOverloads() throws {
        // Value literal and nil pick the non-throwing Value? overload (no `try` required).
        let literal = CallTool.Result(structuredContent: ["a": 1])
        #expect(literal.structuredContent == .object(["a": .int(1)]))

        let empty = CallTool.Result(structuredContent: nil)
        #expect(empty.structuredContent == nil)

        // An Encodable-only struct picks the throwing `some Encodable` overload.
        struct EncodableOnly: Encodable {
            let answer: Int
            let label: String
        }
        let encoded = try CallTool.Result(structuredContent: EncodableOnly(answer: 42, label: "ok"))
        #expect(encoded.structuredContent == .object(["answer": .int(42), "label": .string("ok")]))
        #expect(try wireString(encoded) == #"{"content":[],"structuredContent":{"answer":42,"label":"ok"}}"#)
    }

    @Test("ToolListChanged notification name validation")
    func testToolListChangedNotification() throws {
        #expect(ToolListChangedNotification.name == "notifications/tools/list_changed")
    }

    @Test("ListTools handler invocation without params")
    func testListToolsHandlerWithoutParams() async throws {
        let jsonString = """
            {"jsonrpc":"2.0","id":1,"method":"tools/list"}
            """
        let jsonData = jsonString.data(using: .utf8)!

        let anyRequest = try JSONDecoder().decode(AnyRequest.self, from: jsonData)

        let handler = RequestHandlerBox<Void> { (request: Request<ListTools>, _: Void) -> Response<ListTools> in
            #expect(request.method == ListTools.name)
            #expect(request.id == 1)
            #expect(request.params.cursor == nil)

            let testTool = Tool(
                name: "test_tool",
                description: "Test tool for verification",
                inputSchema: [:]
            )
            return ListTools.response(id: request.id, result: ListTools.Result(tools: [testTool]))
        }

        let response = try await handler(anyRequest, context: ())

        if case .success(let value) = response.result {
            let encoder = JSONEncoder()
            let decoder = JSONDecoder()
            let data = try encoder.encode(value)
            let result = try decoder.decode(ListTools.Result.self, from: data)

            #expect(result.tools.count == 1)
            #expect(result.tools[0].name == "test_tool")
        } else {
            #expect(Bool(false), "Expected success result")
        }
    }

    @Test("Tool with missing description")
    func testToolWithMissingDescription() throws {
        let jsonString = """
            {
                "name": "test_tool",
                "inputSchema": {}
            }
            """
        let jsonData = jsonString.data(using: .utf8)!

        let tool = try JSONDecoder().decode(Tool.self, from: jsonData)

        #expect(tool.name == "test_tool")
        #expect(tool.description == nil)
        #expect(tool.inputSchema == [:])
    }

    @Test("CallTool.Result isError omits false on the wire, defaults missing/null to false, and rejects non-booleans")
    func testCallToolResultIsErrorFlagCodec() throws {
        let decoder = JSONDecoder()

        #expect(try wireString(CallTool.Result(content: [])) == #"{"content":[]}"#)
        #expect(try wireString(CallTool.Result(content: [], isError: false)) == #"{"content":[]}"#)
        #expect(try wireString(CallTool.Result(content: [], isError: true)) == #"{"content":[],"isError":true}"#)

        for json in [
            #"{"content":[]}"#,
            #"{"content":[],"isError":false}"#,
            #"{"content":[],"isError":null}"#,
        ] {
            let decoded = try decoder.decode(CallTool.Result.self, from: Data(json.utf8))
            #expect(decoded.isError == false)
        }

        let errorResult = try decoder.decode(
            CallTool.Result.self, from: Data(#"{"content":[],"isError":true}"#.utf8))
        #expect(errorResult.isError == true)

        for bad in [
            #"{"content":[],"isError":"yes"}"#,
            #"{"content":[],"isError":1}"#,
        ] {
            #expect(throws: DecodingError.self) {
                try decoder.decode(CallTool.Result.self, from: Data(bad.utf8))
            }
        }
    }
}
