import Foundation
import Logging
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
        let client = Client(info: .init(name: "c", version: "1"), configuration: .init(discoveryTimeout: nil))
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

    // MARK: - ListTools direct-encode, ToolRegistry cache, and Value fast decode

    @Test("ListTools.Result StatelessDirectEncodable matches StatelessRequests.annotate byte-for-byte")
    func testListToolsStatelessDirectEncodableParity() throws {
        let serverInfo = Implementation(name: "srv", version: "1.2.3")
        let serverInfoValue = try Value(encoding: serverInfo)
        let defaultHint = CacheHint(timeToLive: .seconds(30), scope: .public)
        let tool = Tool(
            name: "alpha",
            description: "First tool",
            inputSchema: ["type": "object", "properties": ["q": ["type": "string"]]],
            annotations: [.readOnly])

        let cases: [ListTools.Result] = [
            ListTools.Result(tools: [tool]),
            ListTools.Result(
                tools: [tool],
                nextCursor: "next-1",
                meta: Metadata(fields: ["vendor.example/k": .string("v")])),
            ListTools.Result(
                tools: [tool],
                meta: Metadata(fields: [MetaKey.serverInfo: .object(["name": "custom", "version": "9"])]),
                timeToLive: .seconds(5),
                cacheScope: .private),
        ]

        let sortedEncoder = MCPJSON.makeSortedEncoder()
        for result in cases {
            let directData = try sortedEncoder.encode(
                DirectAnnotatedResponse(
                    id: .number(7),
                    result: result,
                    serverInfoValue: serverInfoValue,
                    serverInfoMeta: nil,
                    cacheHint: defaultHint))

            let referenceAnnotated = StatelessRequests.annotate(
                try Value(encoding: result),
                method: ListTools.name,
                serverInfo: serverInfo,
                serverInfoValue: serverInfoValue,
                cacheHint: defaultHint)
            let referenceData = try sortedEncoder.encode(
                Response<AnyMethod>(id: .number(7), result: .success(referenceAnnotated)))

            #expect(directData == referenceData)
        }
    }

    @Test("ListTools.Result(value:) and Tool(value:) match JSONDecoder across valid, lenient, and fallback payloads")
    func testListToolsResultValueInitParity() throws {
        let decoder = JSONDecoder()

        let fastPathPayloads: [String] = [
            #"{"tools":[]}"#,
            #"{"tools":[{"name":"bare","inputSchema":{"type":"object"}}]}"#,
            #"{"tools":[{"name":"full","title":"Full Tool","description":"Does work\nfast","inputSchema":{"type":"object","properties":{"x":{"type":"integer"}}},"outputSchema":{"type":"object"},"annotations":{"title":"Hint","readOnlyHint":true,"destructiveHint":false,"idempotentHint":true,"openWorldHint":false},"_meta":{"vendor.example/a":1},"execution":{"taskSupport":"optional"},"icons":null}],"nextCursor":"p2","_meta":{"io.modelcontextprotocol/serverInfo":{"name":"s","version":"1"}},"ttlMs":5000,"cacheScope":"public","resultType":"complete"}"#,
            #"{"tools":[{"name":"exec-empty","inputSchema":{},"execution":{}},{"name":"exec-unknown","inputSchema":{},"execution":{"taskSupport":"future"}},{"name":"exec-null","inputSchema":{},"execution":{"taskSupport":null}},{"name":"exec-bad-type","inputSchema":{},"execution":"invalid"},{"name":"exec-bad-field","inputSchema":{},"execution":{"taskSupport":123}}],"ttlMs":0.4,"cacheScope":"custom-scope"}"#,
            #"{"tools":[{"name":"lenient-cache","inputSchema":{},"annotations":null,"title":null,"description":null,"outputSchema":null,"_meta":null}],"nextCursor":null,"_meta":null,"ttlMs":-5,"cacheScope":123}"#,
            #"{"tools":[{"name":"frac-ttl","inputSchema":{}}],"ttlMs":12.9,"cacheScope":null}"#,
            #"{"tools":[{"name":"max-ttl","inputSchema":{}}],"ttlMs":\#(Int.max)}"#,
            #"{"tools":[{"name":"extra-ann","inputSchema":{},"annotations":{"title":"Hint","readOnlyHint":true,"unknownHint":"ignored","extraNum":42}}]}"#,
            #"{"tools":[{"name":"iconed","inputSchema":{"type":"object"},"icons":[{"src":"https://example.com/i.png","mimeType":"image/png","sizes":["48x48","any"],"theme":"dark"},{"src":"https://example.com/custom.svg","mimeType":null,"sizes":null,"theme":"high-contrast"}]}]}"#,
            #"{"tools":[{"name":"empty-icons","inputSchema":{"type":"object"},"icons":[]}]}"#,
        ]

        for json in fastPathPayloads {
            let data = Data(json.utf8)
            let value = try #require(MCPJSON.parseValue(data))
            let fast = try #require(ListTools.Result(value: value), "Expected fast path for: \(json)")
            let expected = try decoder.decode(ListTools.Result.self, from: data)
            #expect(fast == expected, "Mismatch for: \(json)")

            let viaPending: ListTools.Result = try decodeResponseResult(fromResultData: data)
            #expect(viaPending == expected)
            let viaPendingValue: ListTools.Result = try decodeResponseResult(value)
            #expect(viaPendingValue == expected)
        }

        // ttlMs at Int.max, Int64.max (saturates to Int.max on 32-bit), and Int64.max + 1 (9223372036854775808 -> nil).
        let maxTTLData = Data(#"{"tools":[{"name":"max-ttl","inputSchema":{}}],"ttlMs":\#(Int.max)}"#.utf8)
        let maxTTLResult: ListTools.Result = try decodeResponseResult(fromResultData: maxTTLData)
        #expect(maxTTLResult.timeToLive == Duration(wireMilliseconds: Int.max))

        let int64MaxTTLData = Data(#"{"tools":[{"name":"i64max-ttl","inputSchema":{}}],"ttlMs":9223372036854775807}"#.utf8)
        let int64MaxResult: ListTools.Result = try decodeResponseResult(fromResultData: int64MaxTTLData)
        let int64MaxExpected = try decoder.decode(ListTools.Result.self, from: int64MaxTTLData)
        #expect(int64MaxResult.timeToLive == Duration(wireMilliseconds: Int.max))
        #expect(int64MaxResult == int64MaxExpected)

        let overflowTTLData = Data(#"{"tools":[{"name":"overflow-ttl","inputSchema":{}}],"ttlMs":9223372036854775808}"#.utf8)
        let overflowValue = try #require(MCPJSON.parseValue(overflowTTLData))
        #expect(overflowValue == (try decoder.decode(Value.self, from: overflowTTLData)))
        let overflowExpected = try decoder.decode(ListTools.Result.self, from: overflowTTLData)
        #if _pointerBitWidth(_64)
            let overflowFast = try #require(ListTools.Result(value: overflowValue))
            #expect(overflowFast.timeToLive == nil)
            #expect(overflowFast == overflowExpected)
        #else
            #expect(ListTools.Result(value: overflowValue) == nil)
        #endif
        let overflowViaPending: ListTools.Result = try decodeResponseResult(fromResultData: overflowTTLData)
        #expect(overflowViaPending == overflowExpected)

        // Parameterized bit-width coverage ensures the 32-bit Double(Int64.max) fallback
        // branch is exercised on 64-bit CI too.
        #expect(
            Duration.decodeWireMilliseconds(from: .double(Double(Int64.max)), intBitWidth: 32)
                == .needsRawInt64Fallback)
        #expect(
            Duration.decodeWireMilliseconds(from: .double(Double(Int64.max)), intBitWidth: 64)
                == .decoded(nil))
        let belowInt64MaxDouble = Double(Int64.max).nextDown
        #expect(
            Duration.decodeWireMilliseconds(from: .double(belowInt64MaxDouble), intBitWidth: 32)
                == .decoded(Duration(wireMilliseconds: Int(clamping: Int64(belowInt64MaxDouble)))))

        // Direct Value ttlMs .double edge cases (whole, negative, non-finite).
        let doubleTTLCases: [(Double, Duration?)] = [
            (1.0, .milliseconds(1)),
            (-0.5, nil),
            (.nan, nil),
            (.infinity, nil),
        ]
        for (rawTTL, expectedTTL) in doubleTTLCases {
            let val: Value = .object([
                "tools": .array([.object(["name": .string("t"), "inputSchema": .object([:])])]),
                "ttlMs": .double(rawTTL),
            ])
            let decoded: ListTools.Result = try decodeResponseResult(val)
            #expect(decoded.timeToLive == expectedTTL)
        }

        // `inputSchema: null` decodes as `.null` directly on the fast path, matching JSONDecoder.
        let nullSchemaJSON = #"{"tools":[{"name":"null-schema","inputSchema":null}]}"#
        let nullSchemaData = Data(nullSchemaJSON.utf8)
        let nullSchemaValue = try #require(MCPJSON.parseValue(nullSchemaData))
        let nullSchemaFast = try #require(ListTools.Result(value: nullSchemaValue))
        let nullSchemaExpected = try decoder.decode(ListTools.Result.self, from: nullSchemaData)
        #expect(nullSchemaFast == nullSchemaExpected)
        #expect(nullSchemaFast.tools.first?.inputSchema == .null)
        let nullSchemaViaData: ListTools.Result = try decodeResponseResult(fromResultData: nullSchemaData)
        let nullSchemaViaValue: ListTools.Result = try decodeResponseResult(nullSchemaValue)
        #expect(nullSchemaViaData == nullSchemaExpected)
        #expect(nullSchemaViaValue == nullSchemaExpected)

        // PendingRequest `Value.self` fast path (including whole-number floats below 2^53) and fallback path.
        let fastValData = Data(#"{"ok":true,"n":7,"whole":1.0,"negZero":-0.0}"#.utf8)
        #expect(MCPJSON.parseValue(fastValData) != nil)
        let decodedFastVal: Value = try decodeResponseResult(fromResultData: fastValData)
        #expect(decodedFastVal == .object(["ok": .bool(true), "n": .int(7), "whole": .int(1), "negZero": .int(0)]))

        let fallbackValData = Data(#"{"n":9007199254740992.0}"#.utf8)
        #expect(MCPJSON.parseValue(fallbackValData) == nil)
        let decodedFallbackVal: Value = try decodeResponseResult(fromResultData: fallbackValData)
        #expect(decodedFallbackVal == (try decoder.decode(Value.self, from: fallbackValData)))

        // ListTools.Result nesting depth parity with offset 1 (response root + result + tools + tool = 4 containers).
        let maxSchemaDepth = Value.maximumCodingDepth - 4
        let atLimitSchema =
            String(repeating: #"{"a":"#, count: maxSchemaDepth) + "1"
            + String(repeating: "}", count: maxSchemaDepth)
        let overLimitSchema =
            String(repeating: #"{"a":"#, count: maxSchemaDepth + 1) + "1"
            + String(repeating: "}", count: maxSchemaDepth + 1)
        let atLimitListData = Data(#"{"tools":[{"name":"deep","inputSchema":\#(atLimitSchema)}]}"#.utf8)
        let overLimitListData = Data(#"{"tools":[{"name":"deep","inputSchema":\#(overLimitSchema)}]}"#.utf8)
        let decodedAtLimitList: ListTools.Result = try decodeResponseResult(fromResultData: atLimitListData)
        let fullAtLimitList = try decoder.decode(
            Response<ListTools>.self,
            from: Data(#"{"jsonrpc":"2.0","id":1,"result":"#.utf8) + atLimitListData + Data("}".utf8))
        #expect(decodedAtLimitList == (try fullAtLimitList.result.get()))

        do {
            let _: ListTools.Result = try decodeResponseResult(fromResultData: overLimitListData)
            Issue.record("Expected ResultDecodingError for over-limit ListTools.Result")
        } catch let error as ResultDecodingError {
            guard case DecodingError.dataCorrupted = error.underlyingError else {
                Issue.record("Expected underlying DecodingError.dataCorrupted, got \(error.underlyingError)")
                return
            }
            #expect(error.rawResult == .null)
        }

        // Invalid shapes return nil from ListTools.Result(value:) and throw ResultDecodingError with exact rawResult.
        let malformedPayloads: [String] = [
            #"{"tools":"not-an-array"}"#,
            #"{"tools":[{"name":123,"inputSchema":{}}]}"#,
            #"{"tools":[{"name":"missing-schema"}]}"#,
            #"{"tools":[{"name":"bad-ann","inputSchema":{},"annotations":"nope"}]}"#,
            #"{"tools":[{"name":"bad-ann-hint","inputSchema":{},"annotations":{"readOnlyHint":"yes"}}]}"#,
            #"{"tools":[{"name":"bad-icons","inputSchema":{},"icons":"not-array"}]}"#,
            #"{"tools":[{"name":"bad-icon-src","inputSchema":{},"icons":[{"src":123}]}]}"#,
            #"{"tools":[{"name":"bad-icon-sizes","inputSchema":{},"icons":[{"src":"https://e/i.png","sizes":[1]}]}]}"#,
            #"{"tools":[],"nextCursor":99}"#,
            #"{"tools":[],"_meta":"not-an-object"}"#,
        ]
        for json in malformedPayloads {
            let data = Data(json.utf8)
            let value = try #require(MCPJSON.parseValue(data))
            #expect(ListTools.Result(value: value) == nil, "Expected nil for malformed: \(json)")
            do {
                let _: ListTools.Result = try decodeResponseResult(fromResultData: data)
                Issue.record("Expected ResultDecodingError for malformed: \(json)")
            } catch let error as ResultDecodingError {
                #expect(error.rawResult == value)
                #expect(error.expectedTypeName == String(reflecting: ListTools.Result.self))
            }
            do {
                let _: ListTools.Result = try decodeResponseResult(value)
                Issue.record("Expected ResultDecodingError from Value for malformed: \(json)")
            } catch let error as ResultDecodingError {
                #expect(error.rawResult == value)
                #expect(error.expectedTypeName == String(reflecting: ListTools.Result.self))
            }
        }

        // Malformed payload where MCPJSON.parseValue returns nil (due to >= 2^53 float) still populates rawResult via JSONDecoder.
        let fallbackMalformedData = Data(#"{"tools":"bad","n":9007199254740992.0}"#.utf8)
        #expect(MCPJSON.parseValue(fallbackMalformedData) == nil)
        let fallbackMalformedValue = try decoder.decode(Value.self, from: fallbackMalformedData)
        do {
            let _: ListTools.Result = try decodeResponseResult(fromResultData: fallbackMalformedData)
            Issue.record("Expected ResultDecodingError for fallback malformed payload")
        } catch let error as ResultDecodingError {
            #expect(error.rawResult == fallbackMalformedValue)
            #expect(error.expectedTypeName == String(reflecting: ListTools.Result.self))
        }
    }

    @Test("ToolRegistry pre-encoded tools/list cache serves exact wire bytes and invalidates on add/remove", .timeLimit(.minutes(2)))
    func testToolRegistryListCacheAndInvalidation() async throws {
        let serverInfo = Implementation(name: "cache-srv", version: "1.0")
        let cacheHint = CacheHint(timeToLive: .seconds(60), scope: .public)
        let server = Server(
            info: serverInfo,
            configuration: .init(cacheHints: [ListTools.name: cacheHint]))

        let toolA = Tool(
            name: "alpha",
            description: "Alpha tool",
            inputSchema: ["type": "object"],
            execution: .taskOptional)
        let regA = await server.addTool(toolA) { _, _ in .text("a") }

        // Test stateless (2026-07-28): execution stripped, stateless annotations present, cache hit with distinct IDs.
        let mockStateless = MockTransport()
        try await server.start(transport: mockStateless)

        let statelessMeta =
            #"{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
        await mockStateless.queue(
            data: Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":\#(statelessMeta)}}"#.utf8))
        let deadline0 = ContinuousClock.now + .seconds(30)
        while await mockStateless.sentData.count < 1 && ContinuousClock.now < deadline0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        await mockStateless.queue(
            data: Data(#"{"jsonrpc":"2.0","id":"req/2","method":"tools/list","params":{"_meta":\#(statelessMeta)}}"#.utf8))

        let deadline1 = ContinuousClock.now + .seconds(30)
        while await mockStateless.sentData.count < 2 && ContinuousClock.now < deadline1 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let sent1 = await mockStateless.sentData
        try #require(sent1.count >= 2)

        var strippedA = toolA
        strippedA.execution = nil
        let expectedStateless1 = try MCPJSON.makeSortedEncoder().encode(
            DirectAnnotatedResponse(
                id: .number(1),
                result: ListTools.Result(tools: [strippedA]),
                serverInfoValue: try Value(encoding: serverInfo),
                serverInfoMeta: nil,
                cacheHint: cacheHint))
        let expectedStateless2 = try MCPJSON.makeSortedEncoder().encode(
            DirectAnnotatedResponse(
                id: .string("req/2"),
                result: ListTools.Result(tools: [strippedA]),
                serverInfoValue: try Value(encoding: serverInfo),
                serverInfoMeta: nil,
                cacheHint: cacheHint))
        #expect(sent1[0] == expectedStateless1)
        #expect(sent1[1] == expectedStateless2)

        // Add a second tool -> cache invalidates.
        let toolB = Tool(name: "beta", description: "Beta tool", inputSchema: ["type": "object"])
        await server.addTool(toolB) { _, _ in .text("b") }
        await mockStateless.queue(
            data: Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{"_meta":\#(statelessMeta)}}"#.utf8))
        let deadline2 = ContinuousClock.now + .seconds(30)
        while await mockStateless.sentData.count < 3 && ContinuousClock.now < deadline2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let sent2 = await mockStateless.sentData
        try #require(sent2.count >= 3)
        let res3 = try JSONDecoder().decode(Response<ListTools>.self, from: sent2[2])
        #expect(try res3.result.get().tools.map(\.name) == ["alpha", "beta"])

        // Replace toolA in place with the same name -> cache invalidates and wire bytes update while preserving order.
        let toolAUpdated = Tool(
            name: "alpha",
            description: "Updated alpha tool",
            inputSchema: ["type": "object", "properties": ["q": ["type": "string"]]],
            execution: .taskOptional)
        let regAUpdated = await server.addTool(toolAUpdated) { _, _ in .text("a2") }
        await mockStateless.queue(
            data: Data(#"{"jsonrpc":"2.0","id":4,"method":"tools/list","params":{"_meta":\#(statelessMeta)}}"#.utf8))
        let deadlineReplace = ContinuousClock.now + .seconds(30)
        while await mockStateless.sentData.count < 4 && ContinuousClock.now < deadlineReplace {
            try await Task.sleep(for: .milliseconds(20))
        }
        let sentReplace = await mockStateless.sentData
        try #require(sentReplace.count >= 4)
        var strippedAUpdated = toolAUpdated
        strippedAUpdated.execution = nil
        let expectedAfterReplace = try MCPJSON.makeSortedEncoder().encode(
            DirectAnnotatedResponse(
                id: .number(4),
                result: ListTools.Result(tools: [strippedAUpdated, toolB]),
                serverInfoValue: try Value(encoding: serverInfo),
                serverInfoMeta: nil,
                cacheHint: cacheHint))
        #expect(sentReplace[3] == expectedAfterReplace)

        // Removing stale regA must have no effect on toolAUpdated or the cache.
        await regA.remove()
        await mockStateless.queue(
            data: Data(#"{"jsonrpc":"2.0","id":40,"method":"tools/list","params":{"_meta":\#(statelessMeta)}}"#.utf8))
        let deadlineStale = ContinuousClock.now + .seconds(30)
        while await mockStateless.sentData.count < 5 && ContinuousClock.now < deadlineStale {
            try await Task.sleep(for: .milliseconds(20))
        }
        let sentStale = await mockStateless.sentData
        try #require(sentStale.count >= 5)
        let expectedAfterStaleRemove = try MCPJSON.makeSortedEncoder().encode(
            DirectAnnotatedResponse(
                id: .number(40),
                result: ListTools.Result(tools: [strippedAUpdated, toolB]),
                serverInfoValue: try Value(encoding: serverInfo),
                serverInfoMeta: nil,
                cacheHint: cacheHint))
        #expect(sentStale[4] == expectedAfterStaleRemove)

        // Remove replaced toolA -> cache invalidates again.
        await regAUpdated.remove()
        await mockStateless.queue(
            data: Data(#"{"jsonrpc":"2.0","id":5,"method":"tools/list","params":{"_meta":\#(statelessMeta)}}"#.utf8))
        let deadline3 = ContinuousClock.now + .seconds(30)
        while await mockStateless.sentData.count < 6 && ContinuousClock.now < deadline3 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let sentRemove = await mockStateless.sentData
        try #require(sentRemove.count >= 6)
        let res5 = try JSONDecoder().decode(Response<ListTools>.self, from: sentRemove[5])
        #expect(try res5.result.get().tools.map(\.name) == ["beta"])
        await server.stop()

        // Test live ListCacheKey isolation across 2026-07-28, 2025-11-25 (miss + hit), and
        // 2025-06-18 (miss + hit) on the same running Server without stop() or tool mutations.
        await server.addTool(toolA) { _, _ in .text("a") }
        let sessionlessTransport = StatelessHTTPServerTransport(validators: [])
        try await server.start(transport: sessionlessTransport)

        func sendListTools(id: Int, protocolVersion: String, stateless: Bool) async -> Data? {
            let body: Data
            var headers = [
                HTTPHeaderName.accept: ContentType.json,
                HTTPHeaderName.contentType: ContentType.json,
                HTTPHeaderName.protocolVersion: protocolVersion,
            ]
            if stateless {
                headers[HTTPHeaderName.mcpMethod] = ListTools.name
                body = Data(
                    #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/list","params":{"_meta":\#(statelessMeta)}}"#.utf8)
            } else {
                body = Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"tools/list"}"#.utf8)
            }
            let req = HTTPRequest(method: "POST", headers: headers, body: body)
            let response = await sessionlessTransport.handleRequest(req)
            #expect(response.statusCode == 200)
            return response.bodyData
        }

        let liveStateless1 = try #require(await sendListTools(id: 101, protocolVersion: "2026-07-28", stateless: true))
        let live20251125Miss = try #require(await sendListTools(id: 102, protocolVersion: "2025-11-25", stateless: false))
        let live20251125Hit = try #require(await sendListTools(id: 103, protocolVersion: "2025-11-25", stateless: false))
        let live20250618Miss = try #require(await sendListTools(id: 104, protocolVersion: "2025-06-18", stateless: false))
        let live20250618Hit = try #require(await sendListTools(id: 105, protocolVersion: "2025-06-18", stateless: false))
        let liveStateless2 = try #require(await sendListTools(id: 106, protocolVersion: "2026-07-28", stateless: true))

        let expectedLiveStateless1 = try MCPJSON.makeSortedEncoder().encode(
            DirectAnnotatedResponse(
                id: .number(101),
                result: ListTools.Result(tools: [toolB, strippedA]),
                serverInfoValue: try Value(encoding: serverInfo),
                serverInfoMeta: nil,
                cacheHint: cacheHint))
        let expectedLiveStateless2 = try MCPJSON.makeSortedEncoder().encode(
            DirectAnnotatedResponse(
                id: .number(106),
                result: ListTools.Result(tools: [toolB, strippedA]),
                serverInfoValue: try Value(encoding: serverInfo),
                serverInfoMeta: nil,
                cacheHint: cacheHint))
        let expectedLive20251125Miss = try MCPJSON.makeSortedEncoder().encode(
            Response<ListTools>(id: .number(102), result: .success(ListTools.Result(tools: [toolB, toolA]))))
        let expectedLive20251125Hit = try MCPJSON.makeSortedEncoder().encode(
            Response<ListTools>(id: .number(103), result: .success(ListTools.Result(tools: [toolB, toolA]))))
        let expectedLive20250618Miss = try MCPJSON.makeSortedEncoder().encode(
            Response<ListTools>(id: .number(104), result: .success(ListTools.Result(tools: [toolB, strippedA]))))
        let expectedLive20250618Hit = try MCPJSON.makeSortedEncoder().encode(
            Response<ListTools>(id: .number(105), result: .success(ListTools.Result(tools: [toolB, strippedA]))))

        #expect(liveStateless1 == expectedLiveStateless1)
        #expect(live20251125Miss == expectedLive20251125Miss)
        #expect(live20251125Hit == expectedLive20251125Hit)
        #expect(live20250618Miss == expectedLive20250618Miss)
        #expect(live20250618Hit == expectedLive20250618Hit)
        #expect(liveStateless2 == expectedLiveStateless2)
        await server.stop()
    }

    @Test("JSON-RPC batch containing tools/list exercises sendResponse == false path", .timeLimit(.minutes(2)))
    func testBatchContainingListTools() async throws {
        let server = Server(info: .init(name: "batch-srv", version: "1.0"))
        let toolA = Tool(
            name: "alpha",
            description: "Alpha tool",
            inputSchema: ["type": "object"],
            execution: .taskOptional)
        let badHeaderTool = Tool(
            name: "bad_header",
            inputSchema: [
                "type": "object",
                "properties": ["x": ["type": "string", "x-mcp-header": "not valid!"]],
            ])
        await server.addTool(toolA) { _, _ in .text("a") }
        await server.addTool(badHeaderTool) { _, _ in .text("b") }

        let mock = MockTransport()
        try await server.start(transport: mock)

        let statelessMeta =
            #"{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
        let batch = """
            [
              {"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":\(statelessMeta)}},
              {"jsonrpc":"2.0","id":2,"method":"server/discover","params":{"_meta":\(statelessMeta)}}
            ]
            """
        await mock.queue(data: Data(batch.utf8))

        let deadline = ContinuousClock.now + .seconds(30)
        while await mock.sentData.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let batchData = try #require(await mock.sentData.first)
        let replies = try JSONDecoder().decode([Response<AnyMethod>].self, from: batchData)
        #expect(replies.count == 2)
        #expect(replies[0].id == .number(1))
        #expect(replies[1].id == .number(2))

        let listValue = try replies[0].result.get()
        #expect(listValue.objectValue?["resultType"] == .string("complete"))
        let decodedList: ListTools.Result = try decodeResponseResult(listValue)
        #expect(decodedList.tools.map(\.name) == ["alpha"])
        #expect(decodedList.tools[0].execution == nil)
        await server.stop()
    }

    @Test("ToolRegistry filters invalid x-mcp-header tools on stateless and warns SEP-986 once per generation", .timeLimit(.minutes(2)))
    func testToolRegistryInvalidHeadersAndGenerationWarnings() async throws {
        let log = CapturingLogHandler()
        let logger = Logger(label: "test.tool-registry") { _ in log }
        let server = Server(info: .init(name: "s", version: "1"))

        let validHeaderTool = Tool(
            name: "valid_header",
            inputSchema: [
                "type": "object",
                "properties": ["tenant": ["type": "string", "x-mcp-header": "Tenant"]],
            ])
        let invalidHeaderTool = Tool(
            name: "invalid_header",
            inputSchema: [
                "type": "object",
                "properties": ["bad": ["type": "string", "x-mcp-header": "bad header name!"]],
            ])
        let badNameTool = Tool(name: "bad tool", inputSchema: ["type": "object"])

        await server.addTool(validHeaderTool) { _, _ in .text("ok") }
        await server.addTool(invalidHeaderTool) { _, _ in .text("bad") }
        await server.addTool(badNameTool) { _, _ in .text("name") }

        let (clientEnd, serverEnd) = InMemoryTransport.makePair(logger: logger)
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: .automatic, discoveryTimeout: nil))
        try await client.connect(transport: clientEnd)

        let first = try await client.listTools()
        let second = try await client.listTools()
        #expect(first.tools.map(\.name) == ["valid_header", "bad tool"])
        #expect(second.tools.map(\.name) == ["valid_header", "bad tool"])

        let sep986CountAfterTwo = log.messages.count(where: {
            $0.hasPrefix("Tool name does not follow the specification (SEP-986)")
        })
        let headerWarningCount = log.messages.count(where: {
            $0 == "Tool not listed: invalid x-mcp-header annotation"
        })
        #expect(sep986CountAfterTwo == 1)
        #expect(headerWarningCount == 1)

        // Adding another invalid-name tool advances registry generation -> warns for the new tool.
        await server.addTool(Tool(name: "second bad", inputSchema: ["type": "object"])) { _, _ in .text("x") }
        let third = try await client.listTools()
        #expect(third.tools.map(\.name) == ["valid_header", "bad tool", "second bad"])
        let sep986CountAfterAdd = log.messages.count(where: {
            $0.hasPrefix("Tool name does not follow the specification (SEP-986)")
        })
        #expect(sep986CountAfterAdd == 2)

        await client.disconnect()
        await server.stop()

        // Restarting the server resets generation warnings and re-warns on the new connection.
        let (clientEnd2, serverEnd2) = InMemoryTransport.makePair(logger: logger)
        try await server.start(transport: serverEnd2)
        try await client.connect(transport: clientEnd2)
        _ = try await client.listTools()
        let sep986CountAfterRestart = log.messages.count(where: {
            $0.hasPrefix("Tool name does not follow the specification (SEP-986)")
        })
        #expect(sep986CountAfterRestart == 4)
        await client.disconnect()
        await server.stop()
    }

    @Test("Custom ListTools handler direct-encode supports cursors, stateless filtering, execution stripping, and invalid params", .timeLimit(.minutes(2)))
    func testCustomListToolsHandlerDirectEncode() async throws {
        let server = Server(info: .init(name: "custom", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: ListTools.self) { params, _ in
            if params.cursor == "page-2" {
                return ListTools.Result(
                    tools: [Tool(name: "page2_tool", inputSchema: ["type": "object"])],
                    timeToLive: .seconds(10),
                    cacheScope: .private)
            }
            return ListTools.Result(
                tools: [
                    Tool(
                        name: "good_tool",
                        inputSchema: ["type": "object"],
                        execution: .taskRequired),
                    Tool(
                        name: "bad_header_tool",
                        inputSchema: [
                            "type": "object",
                            "properties": ["x": ["type": "string", "x-mcp-header": "not valid!"]],
                        ]),
                ],
                nextCursor: "page-2")
        }

        // Stateless (2026-07-28): drops bad_header_tool, strips execution, preserves cursor and custom cache hints.
        let (c1, s1) = InMemoryTransport.makePair()
        try await server.start(transport: s1)
        let statelessClient = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: .automatic, discoveryTimeout: nil))
        try await statelessClient.connect(transport: c1)
        let p1 = try await statelessClient.listTools()
        #expect(p1.tools.map(\.name) == ["good_tool"])
        #expect(p1.tools[0].execution == nil)
        #expect(p1.nextCursor == "page-2")
        let p2 = try await statelessClient.listTools(cursor: "page-2")
        #expect(p2.tools.map(\.name) == ["page2_tool"])
        #expect(p2.timeToLive == .seconds(10))
        #expect(p2.cacheScope == .private)
        await statelessClient.disconnect()
        await server.stop()

        // Handshake (2025-11-25): keeps both tools and preserves execution.
        let (c2, s2) = InMemoryTransport.makePair()
        try await server.start(transport: s2)
        let handshakeClient = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: .handshake))
        try await handshakeClient.connect(transport: c2)
        let hp1 = try await handshakeClient.listTools()
        #expect(hp1.tools.map(\.name) == ["good_tool", "bad_header_tool"])
        #expect(hp1.tools[0].execution == .taskRequired)
        await handshakeClient.disconnect()
        await server.stop()

        // Handshake (2025-06-18): strips execution and matches literal wire golden on custom typed handler.
        let wire = WireExchange(server: server)
        try await wire.start()
        _ = try await wire.send(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
        )
        await wire.transport.queue(data: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        let legacyReply = try await wire.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        expectWire(
            legacyReply[0],
            matches: try wireJSON(
                #"{"jsonrpc":"2.0","id":2,"result":{"nextCursor":"page-2","tools":[{"inputSchema":{"type":"object"},"name":"good_tool"},{"inputSchema":{"properties":{"x":{"type":"string","x-mcp-header":"not valid!"}},"type":"object"},"name":"bad_header_tool"}]}}"#
            ))
        let legacyResult = try #require(legacyReply[0].objectValue?["result"])
        expectWireLacks(legacyResult, "resultType", "ttlMs", "cacheScope", "_meta")
        let legacyGoodTool = try #require(legacyResult.objectValue?["tools"]?.arrayValue?.first)
        expectWireLacks(legacyGoodTool, "execution")
        await wire.stop()

        // Invalid params (`cursor: 123`) returns -32602 invalidParams.
        let mock = MockTransport()
        try await server.start(transport: mock)
        await mock.queue(data: Data(#"{"jsonrpc":"2.0","id":9,"method":"tools/list","params":{"cursor":123}}"#.utf8))
        let deadline = ContinuousClock.now + .seconds(30)
        while await mock.sentData.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let errResp = try JSONDecoder().decode(Response<AnyMethod>.self, from: try #require(await mock.sentData.first))
        if case .failure(let error) = errResp.result {
            #expect(error.code == MCPError.Code.invalidParams)
        } else {
            Issue.record("Expected invalidParams error for non-string cursor")
        }
        await server.stop()
    }

    @Test("Overriding addTool with a custom non-ListTools Method falls back to Value post-processing", .timeLimit(.minutes(2)))
    func testCustomRawResultMethodOverridesToolRegistry() async throws {
        let server = Server(info: .init(name: "raw-override", version: "1"))
        await server.addTool(Tool(name: "registry_tool", inputSchema: ["type": "object"])) { _, _ in .text("r") }

        await server.setHandler(for: RawResult<ListTools>.self) { _, _ in
            .object([
                "tools": .array([
                    .object([
                        "name": .string("custom_good"),
                        "inputSchema": .object(["type": .string("object")]),
                        "execution": .object(["taskSupport": .string("optional")]),
                    ]),
                    .object([
                        "name": .string("custom_bad_header"),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "x": .object([
                                    "type": .string("string"),
                                    "x-mcp-header": .string("bad header!"),
                                ])
                            ]),
                        ]),
                    ]),
                ])
            ])
        }

        // Stateless (2026-07-28): runs custom RawResult handler (not registry), drops invalid header tool, strips execution.
        let (c1, s1) = InMemoryTransport.makePair()
        try await server.start(transport: s1)
        let statelessClient = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: .automatic, discoveryTimeout: nil))
        try await statelessClient.connect(transport: c1)
        let statelessList = try await statelessClient.listTools()
        #expect(statelessList.tools.map(\.name) == ["custom_good"])
        #expect(statelessList.tools[0].execution == nil)
        await statelessClient.disconnect()
        await server.stop()

        // Handshake (2025-11-25): keeps both custom tools and preserves execution.
        let (c2, s2) = InMemoryTransport.makePair()
        try await server.start(transport: s2)
        let handshakeClient = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: .handshake))
        try await handshakeClient.connect(transport: c2)
        let handshakeList = try await handshakeClient.listTools()
        #expect(handshakeList.tools.map(\.name) == ["custom_good", "custom_bad_header"])
        #expect(handshakeList.tools[0].execution == .taskOptional)
        await handshakeClient.disconnect()
        await server.stop()
    }

    @Test("Literal wire goldens: tools/list at 2025-11-25 preserves execution and omits 2026-07-28 annotations", .timeLimit(.minutes(2)))
    func testListToolsWireGolden20251125() async throws {
        let server = Server(info: .init(name: "wire-srv", version: "1.0"))
        await server.addTool(
            Tool(
                name: "search",
                description: "Search docs",
                inputSchema: [
                    "type": "object",
                    "properties": ["q": ["type": "string"]],
                    "required": ["q"],
                ],
                title: "Search",
                annotations: [.readOnly, .idempotent],
                icons: [Icon(src: "https://example.com/s.png", mimeType: "image/png", sizes: ["48x48"], theme: .light)],
                execution: .taskOptional)
        ) { _, _ in .text("ok") }

        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }

        _ = try await wire.send(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
        )
        await wire.transport.queue(data: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))

        // Send twice to verify both cache miss and cache hit against literal wire JSON.
        let miss = try await wire.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let hit = try await wire.send(#"{"jsonrpc":"2.0","id":"req/3","method":"tools/list"}"#)

        expectWire(
            miss[0],
            matches: try wireJSON(
                #"{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"search","title":"Search","description":"Search docs","inputSchema":{"type":"object","properties":{"q":{"type":"string"}},"required":["q"]},"annotations":{"readOnlyHint":true,"idempotentHint":true},"icons":[{"src":"https://example.com/s.png","mimeType":"image/png","sizes":["48x48"],"theme":"light"}],"execution":{"taskSupport":"optional"}}]}}"#
            ))
        expectWire(
            hit[0],
            matches: try wireJSON(
                #"{"jsonrpc":"2.0","id":"req/3","result":{"tools":[{"name":"search","title":"Search","description":"Search docs","inputSchema":{"type":"object","properties":{"q":{"type":"string"}},"required":["q"]},"annotations":{"readOnlyHint":true,"idempotentHint":true},"icons":[{"src":"https://example.com/s.png","mimeType":"image/png","sizes":["48x48"],"theme":"light"}],"execution":{"taskSupport":"optional"}}]}}"#
            ))
        let missResult = try #require(miss[0].objectValue?["result"])
        let hitResult = try #require(hit[0].objectValue?["result"])
        expectWireLacks(missResult, "resultType", "ttlMs", "cacheScope", "_meta")
        expectWireLacks(hitResult, "resultType", "ttlMs", "cacheScope", "_meta")
    }

    @Test("Literal wire goldens: tools/list at 2025-06-18 strips execution and omits 2026-07-28 annotations", .timeLimit(.minutes(2)))
    func testListToolsWireGolden20250618() async throws {
        let server = Server(info: .init(name: "wire-srv", version: "1.0"))
        await server.addTool(
            Tool(
                name: "search",
                description: "Search docs",
                inputSchema: [
                    "type": "object",
                    "properties": ["q": ["type": "string"]],
                    "required": ["q"],
                ],
                title: "Search",
                annotations: [.readOnly],
                execution: .taskOptional)
        ) { _, _ in .text("ok") }

        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }

        _ = try await wire.send(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
        )
        await wire.transport.queue(data: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))

        // Send twice to verify both cache miss and cache hit against literal wire JSON.
        let miss = try await wire.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let hit = try await wire.send(#"{"jsonrpc":"2.0","id":"req/3","method":"tools/list"}"#)

        expectWire(
            miss[0],
            matches: try wireJSON(
                #"{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"search","title":"Search","description":"Search docs","inputSchema":{"type":"object","properties":{"q":{"type":"string"}},"required":["q"]},"annotations":{"readOnlyHint":true}}]}}"#
            ))
        expectWire(
            hit[0],
            matches: try wireJSON(
                #"{"jsonrpc":"2.0","id":"req/3","result":{"tools":[{"name":"search","title":"Search","description":"Search docs","inputSchema":{"type":"object","properties":{"q":{"type":"string"}},"required":["q"]},"annotations":{"readOnlyHint":true}}]}}"#
            ))

        for reply in [miss[0], hit[0]] {
            let result = try #require(reply.objectValue?["result"])
            expectWireLacks(result, "resultType", "ttlMs", "cacheScope", "_meta")
            let tool = try #require(result.objectValue?["tools"]?.arrayValue?.first)
            expectWireLacks(tool, "execution")
        }
    }

    @Test("Tool, Icon, Tool.Annotations, and Tool.Execution explicit CodingKeys cover every stored property on the wire")
    func testAnnotationsAndExecutionCodingKeysCompleteness() throws {
        let annotations = Tool.Annotations(
            title: "All Hints",
            readOnlyHint: true,
            destructiveHint: false,
            idempotentHint: true,
            openWorldHint: false)
        let encodedAnnotations = try MCPJSON.makeSortedEncoder().encode(annotations)
        let decodedAnnotationsObj = try #require(
            try JSONDecoder().decode(Value.self, from: encodedAnnotations).objectValue)
        let expectedAnnotationKeys: Set<String> = [
            "title", "destructiveHint", "idempotentHint", "openWorldHint", "readOnlyHint",
        ]
        #expect(Set(decodedAnnotationsObj.keys) == expectedAnnotationKeys)
        #expect(Set(Tool.Annotations.CodingKeys.allCases.map(\.rawValue)) == expectedAnnotationKeys)
        #expect(Mirror(reflecting: annotations).children.count == Tool.Annotations.CodingKeys.allCases.count)

        let execution = Tool.Execution(taskSupport: .optional)
        let encodedExecution = try MCPJSON.makeSortedEncoder().encode(execution)
        let decodedExecutionObj = try #require(
            try JSONDecoder().decode(Value.self, from: encodedExecution).objectValue)
        let expectedExecutionKeys: Set<String> = ["taskSupport"]
        #expect(Set(decodedExecutionObj.keys) == expectedExecutionKeys)
        #expect(Set(Tool.Execution.CodingKeys.allCases.map(\.rawValue)) == expectedExecutionKeys)
        #expect(Mirror(reflecting: execution).children.count == Tool.Execution.CodingKeys.allCases.count)

        let icon = Icon(
            src: "https://example.com/icon.png",
            mimeType: "image/png",
            sizes: ["48x48"],
            theme: .light)
        let encodedIcon = try MCPJSON.makeSortedEncoder().encode(icon)
        let decodedIconObj = try #require(
            try JSONDecoder().decode(Value.self, from: encodedIcon).objectValue)
        let expectedIconKeys: Set<String> = ["src", "mimeType", "sizes", "theme"]
        #expect(Set(decodedIconObj.keys) == expectedIconKeys)
        #expect(Set(Icon.CodingKeys.allCases.map(\.rawValue)) == expectedIconKeys)
        #expect(Mirror(reflecting: icon).children.count == Icon.CodingKeys.allCases.count)

        let tool = Tool(
            name: "complete",
            description: "All fields set",
            inputSchema: ["type": "object"],
            title: "Complete Tool",
            annotations: annotations,
            outputSchema: ["type": "object"],
            icons: [icon],
            execution: execution,
            meta: Metadata(fields: ["vendor.example/k": .string("v")]))
        let encodedTool = try MCPJSON.makeSortedEncoder().encode(tool)
        let decodedToolObj = try #require(
            try JSONDecoder().decode(Value.self, from: encodedTool).objectValue)
        let expectedToolKeys: Set<String> = [
            "name", "title", "description", "inputSchema", "outputSchema",
            "annotations", "icons", "_meta", "execution",
        ]
        #expect(Set(decodedToolObj.keys) == expectedToolKeys)
        #expect(Set(Tool.CodingKeys.allCases.map(\.rawValue)) == expectedToolKeys)
        #expect(Mirror(reflecting: tool).children.count == Tool.CodingKeys.allCases.count)
    }

    @Test("Cached ToolRegistry tools/list encode enforces enclosing result depth matching Value.maximumCodingDepth", .timeLimit(.minutes(2)))
    func testToolRegistryCachedEncodeEnforcesResultDepthOffset() async throws {
        func nestedSchema(depth: Int) -> Value {
            var value: Value = .int(1)
            for _ in 0..<depth {
                value = .object(["n": value])
            }
            return value
        }

        // In {"id":...,"jsonrpc":"2.0","result":{"tools":[{"inputSchema":<S>}]}}:
        // enclosing containers before <S> are result (1) -> tools (2) -> tool (3) -> inputSchema (4).
        // So 76 nested containers inside inputSchema reach depth 80 (valid), while 77 reach 81 (rejected).
        let maxValidDepth = Value.maximumCodingDepth - 4 // 76
        let overLimitDepth = maxValidDepth + 1 // 77

        for stateless in [false, true] {
            // 1. Depth 76 succeeds on the cached registry path and decodes cleanly on the client.
            let okServer = Server(info: .init(name: "depth-ok", version: "1"))
            await okServer.addTool(Tool(name: "deep_ok", inputSchema: nestedSchema(depth: maxValidDepth))) { _, _ in
                .text("ok")
            }
            let (c1, s1) = InMemoryTransport.makePair()
            try await okServer.start(transport: s1)
            let client = Client(
                info: .init(name: "c", version: "1"),
                configuration: stateless ? .init(protocolMode: .automatic, discoveryTimeout: nil) : .handshake)
            try await client.connect(transport: c1)
            let listed = try await client.listTools()
            #expect(listed.tools.map(\.name) == ["deep_ok"])
            await client.disconnect()
            await okServer.stop()

            // 2. Depth 77 fails with JSON-RPC -32603 on the server instead of emitting an 81-deep frame.
            let overServer = Server(info: .init(name: "depth-over", version: "1"))
            await overServer.addTool(Tool(name: "deep_over", inputSchema: nestedSchema(depth: overLimitDepth))) { _, _ in
                .text("ok")
            }
            let mock = MockTransport()
            try await overServer.start(transport: mock)
            if stateless {
                let statelessMeta =
                    #"{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
                await mock.queue(
                    data: Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"_meta":\#(statelessMeta)}}"#.utf8))
            } else {
                await mock.queue(
                    data: Data(
                        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
                            .utf8))
                let initDeadline = ContinuousClock.now + .seconds(30)
                while await mock.sentData.count < 1 && ContinuousClock.now < initDeadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                try #require(await mock.sentData.count >= 1)
                await mock.queue(data: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                await mock.queue(data: Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8))
            }
            let expectedReplyCount = stateless ? 1 : 2
            let deadline = ContinuousClock.now + .seconds(30)
            while await mock.sentData.count < expectedReplyCount && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let sent = await mock.sentData
            try #require(sent.count >= expectedReplyCount)
            let reply = try JSONDecoder().decode(Response<AnyMethod>.self, from: sent[expectedReplyCount - 1])
            #expect(reply.id == .number(2))
            if case .failure(let error) = reply.result {
                #expect(error.code == MCPError.Code.internalError)
            } else {
                Issue.record("Expected -32603 internalError for 77-level inputSchema (stateless=\(stateless))")
            }
            await overServer.stop()
        }
    }
}
