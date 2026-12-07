import Foundation
import Testing

@testable import MCP

@Suite("Wire Golden Tests")
struct WireGoldenTests {
    private func makeServer() async -> Server {
        let server = Server(
            info: .init(name: "golden", version: "1.0.0"),
            capabilities: .init(resources: .init(), tools: .init()))
        await server.setHandler(for: ReadResource.self) { params, _ in
            throw MCPError.resourceNotFound(uri: params.uri)
        }
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [Tool(name: "t", description: nil, inputSchema: ["type": "object"])])
        }
        return server
    }

    @Test("Legacy initialize negotiates and omits 2026 members")
    func testLegacyInitialize() async throws {
        let wire = WireExchange(server: await makeServer())
        try await wire.start()
        defer { Task { await wire.stop() } }

        let reply = try await wire.send(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
        )
        expectWire(
            reply[0],
            matches: try wireJSON(
                #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","serverInfo":{"name":"golden","version":"1.0.0"},"capabilities":{"tools":{}}}}"#
            ))
        expectWireLacks(try #require(reply[0].objectValue?["result"]), "resultType", "ttlMs", "cacheScope")
    }

    @Test("Resource not found is -32602 with data.uri")
    func testResourceNotFound() async throws {
        let wire = WireExchange(server: await makeServer())
        try await wire.start()
        defer { Task { await wire.stop() } }

        let reply = try await wire.send(
            #"{"jsonrpc":"2.0","id":"r","method":"resources/read","params":{"uri":"test://missing"}}"#)
        expectWire(
            reply[0],
            matches: try wireJSON(
                #"{"jsonrpc":"2.0","id":"r","error":{"code":-32602,"message":"<any>","data":{"uri":"test://missing"}}}"#
            ))
    }

    @Test("Unknown method is -32601")
    func testUnknownMethod() async throws {
        let wire = WireExchange(server: await makeServer())
        try await wire.start()
        defer { Task { await wire.stop() } }

        let reply = try await wire.send(#"{"jsonrpc":"2.0","id":2,"method":"nope/nope","params":{}}"#)
        expectWire(reply[0], matches: try wireJSON(#"{"id":2,"error":{"code":-32601}}"#))
    }

    @Test("Request _meta reaches typed parameters unchanged")
    func testMetaPassthrough() async throws {
        let server = await makeServer()
        let seen = MetaRecorder()
        await server.setHandler(for: CallTool.self) { params, _ in
            await seen.record(params.meta)
            return .init(content: [])
        }
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }

        try await wire.send(
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"t","_meta":{"io.modelcontextprotocol/logLevel":"debug","progressToken":9}}}"#
        )
        let meta = try #require(await seen.meta)
        #expect(meta.logLevel == .debug)
        #expect(meta.progressToken == .number(9))
    }

    @Test("A reply that never comes throws instead of returning fewer messages")
    func testSendTimeoutThrows() async throws {
        let wire = WireExchange(server: await makeServer())
        try await wire.start()
        defer { Task { await wire.stop() } }

        // A notification gets no reply.
        let error = await #expect(throws: WireExchange.Timeout.self) {
            try await wire.send(
                #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
                timeout: .milliseconds(100))
        }
        #expect(error?.expected == 1)
        #expect(error?.received == 0)
    }

    @Test("resources/read sends a binary item as base64 in blob")
    func testBinaryResource() async throws {
        let server = Server(info: .init(name: "golden", version: "1.0.0"), capabilities: .init(resources: .init()))
        await server.setHandler(for: ReadResource.self) { _, _ in
            .init(contents: [.binary(Data([0xFF, 0xFE, 0xFD, 0x00]), uri: "file:///b.bin")])
        }
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }

        let reply = try await wire.send(
            #"{"jsonrpc":"2.0","id":1,"method":"resources/read","params":{"uri":"file:///b.bin"}}"#)
        expectWire(
            reply[0],
            matches: try wireJSON(
                #"{"jsonrpc":"2.0","id":1,"result":{"contents":[{"uri":"file:///b.bin","blob":"//79AA=="}]}}"#))
        let item = try #require(reply[0].objectValue?["result"]?.objectValue?["contents"]?.arrayValue?.first)
        expectWireLacks(item, "text", "mimeType")
        let raw = String(decoding: try #require(await wire.transport.sentData.last), as: UTF8.self)
        #expect(raw.contains(#""blob":"//79AA==""#))
    }

    @Test("tools/call sends image bytes as base64 data")
    func testImageContent() async throws {
        let server = Server(info: .init(name: "golden", version: "1.0.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, _ in
            .init(content: [.image(Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png")])
        }
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }

        let reply = try await wire.send(
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"t"}}"#)
        expectWire(
            reply[0],
            matches: try wireJSON(
                #"{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"image","data":"iVBORw==","mimeType":"image/png"}]}}"#
            ))
        let block = try #require(reply[0].objectValue?["result"]?.objectValue?["content"]?.arrayValue?.first)
        expectWireLacks(block, "annotations", "_meta")
        let raw = String(decoding: try #require(await wire.transport.sentData.last), as: UTF8.self)
        #expect(raw.contains(#""content":[{"data":"iVBORw==","mimeType":"image/png","type":"image"}]"#), "\(raw)")
    }

    @Test("ContentBlock wire goldens: text, prompt annotations/_meta, resource_link full Resource, sampling tool_result, unknown, and audience")
    func testContentBlockWireGoldens() throws {
        // 1. Plain text block wire format unchanged.
        let plain = ContentBlock.text("x")
        expectWire(try Value(encoding: plain), matches: try wireJSON(#"{"type":"text","text":"x"}"#))
        #expect(try JSONDecoder().decode(ContentBlock.self, from: Data(#"{"type":"text","text":"x"}"#.utf8)) == plain)

        // 2. Prompt message text block preserves annotations (audience as ["user"]) and _meta.
        let promptMsg = Prompt.Message.user(
            .text(
                "hi",
                annotations: Annotations(audience: [.user], priority: 0.5, lastModified: "2026-01-01T00:00:00Z"),
                meta: Metadata(fields: ["k": .string("v")])
            )
        )
        let promptJSON = try Value(encoding: promptMsg)
        expectWire(
            promptJSON,
            matches: try wireJSON(
                #"{"role":"user","content":{"type":"text","text":"hi","annotations":{"audience":["user"],"priority":0.5,"lastModified":"2026-01-01T00:00:00Z"},"_meta":{"k":"v"}}}"#
            )
        )
        let decodedPrompt = try JSONDecoder().decode(Prompt.Message.self, from: JSONEncoder().encode(promptMsg))
        #expect(decodedPrompt == promptMsg)

        // 3. Tool result resource_link round-trips full Resource fields (size, icons, _meta, annotations, etc.).
        let linkResource = Resource(
            name: "spec",
            uri: "https://example.com/spec.md",
            title: "Spec",
            description: "The spec",
            mimeType: "text/markdown",
            size: 1024,
            annotations: Annotations(audience: [.user, .assistant], priority: 0.9),
            icons: [Icon(src: "https://example.com/icon.png", mimeType: "image/png", sizes: ["32x32"])],
            meta: Metadata(fields: ["vendor.example/tag": .string("v1")])
        )
        let toolResult = CallTool.Result(content: [.resourceLink(linkResource)])
        let toolJSON = try Value(encoding: toolResult)
        expectWire(
            toolJSON,
            matches: try wireJSON(
                #"{"content":[{"type":"resource_link","name":"spec","uri":"https://example.com/spec.md","title":"Spec","description":"The spec","mimeType":"text/markdown","size":1024,"annotations":{"audience":["user","assistant"],"priority":0.9},"icons":[{"src":"https://example.com/icon.png","mimeType":"image/png","sizes":["32x32"]}],"_meta":{"vendor.example/tag":"v1"}}]}"#
            )
        )
        let decodedTool = try JSONDecoder().decode(CallTool.Result.self, from: JSONEncoder().encode(toolResult))
        #expect(decodedTool == toolResult)

        // 4. Sampling tool_result with an embedded resource block.
        let samplingResult = Sampling.ToolResultContent(
            toolUseID: "call-1",
            content: [
                .resource(
                    .text("body", uri: "file:///doc.txt", mimeType: "text/plain"),
                    annotations: Annotations(audience: [.assistant]),
                    meta: Metadata(fields: ["src": .string("tool")])
                )
            ]
        )
        let samplingJSON = try Value(encoding: samplingResult)
        expectWire(
            samplingJSON,
            matches: try wireJSON(
                #"{"toolUseId":"call-1","content":[{"type":"resource","resource":{"uri":"file:///doc.txt","mimeType":"text/plain","text":"body"},"annotations":{"audience":["assistant"]},"_meta":{"src":"tool"}}]}"#
            )
        )
        let decodedSampling = try JSONDecoder().decode(
            Sampling.ToolResultContent.self, from: JSONEncoder().encode(samplingResult))
        #expect(decodedSampling == samplingResult)

        // 5. Unknown block round-trip.
        let unknownWire = #"{"type":"future_widget","payload":{"a":1}}"#
        let unknown = try JSONDecoder().decode(ContentBlock.self, from: Data(unknownWire.utf8))
        guard case .unknown(let kind, _) = unknown else {
            Issue.record("Expected .unknown, got \(unknown)")
            return
        }
        #expect(kind == "future_widget")
        expectWire(try Value(encoding: unknown), matches: try wireJSON(unknownWire))
    }

    @Test("Implementation encodes identically as clientInfo in Initialize.Parameters and serverInfo in Initialize.Result")
    func testImplementationWireGolden() throws {
        let info = Implementation(
            name: "example",
            version: "1.2.3",
            title: "Example",
            description: "An example implementation",
            websiteURL: "https://example.com",
            icons: [
                Icon(
                    src: "https://example.com/icon.png",
                    mimeType: "image/png",
                    sizes: ["48x48"],
                    theme: .light
                )
            ]
        )
        let expectedInfoWire =
            #"{"description":"An example implementation","icons":[{"mimeType":"image/png","sizes":["48x48"],"src":"https://example.com/icon.png","theme":"light"}],"name":"example","title":"Example","version":"1.2.3","websiteUrl":"https://example.com"}"#
        let expectedInfo = try wireJSON(expectedInfoWire)
        #expect(try wireString(info) == expectedInfoWire)

        let params = Initialize.Parameters(
            capabilities: .init(),
            clientInfo: info,
            protocolVersion: Version.v2025_11_25
        )
        let paramsWire = try wireString(params)
        #expect(paramsWire.contains(#""clientInfo":\#(expectedInfoWire)"#))
        #expect(!paramsWire.contains("websiteURL"))
        let paramsValue = try wireJSON(paramsWire)
        let clientInfoValue = try #require(paramsValue.objectValue?["clientInfo"])
        #expect(clientInfoValue == expectedInfo)
        #expect(try JSONDecoder().decode(Initialize.Parameters.self, from: Data(paramsWire.utf8)) == params)

        let result = Initialize.Result(
            protocolVersion: Version.v2025_11_25,
            capabilities: .init(),
            serverInfo: info
        )
        let resultWire = try wireString(result)
        #expect(resultWire.contains(#""serverInfo":\#(expectedInfoWire)"#))
        #expect(!resultWire.contains("websiteURL"))
        let resultValue = try wireJSON(resultWire)
        let serverInfoValue = try #require(resultValue.objectValue?["serverInfo"])
        #expect(serverInfoValue == expectedInfo)
        #expect(clientInfoValue == serverInfoValue)
        #expect(try JSONDecoder().decode(Initialize.Result.self, from: Data(resultWire.utf8)) == result)
    }

    @Test("InputRequirement wire goldens for requests, requests with state, state alone, and empty input_required")
    func testInputRequirementWireGoldens() throws {
        let requestsOnly = CallTool.Result.inputRequired(.requests(["roots": .listRoots()]))
        let requestsOnlyWire =
            #"{"inputRequests":{"roots":{"method":"roots/list","params":{}}},"resultType":"input_required"}"#
        #expect(try wireString(requestsOnly) == requestsOnlyWire)
        #expect(try JSONDecoder().decode(CallTool.Result.self, from: Data(requestsOnlyWire.utf8)) == requestsOnly)

        let withState = CallTool.Result.inputRequired(.requests(["roots": .listRoots()], requestState: "s1"))
        let withStateWire =
            #"{"inputRequests":{"roots":{"method":"roots/list","params":{}}},"requestState":"s1","resultType":"input_required"}"#
        #expect(try wireString(withState) == withStateWire)
        #expect(try JSONDecoder().decode(CallTool.Result.self, from: Data(withStateWire.utf8)) == withState)

        let stateOnly = CallTool.Result.inputRequired(.requestState("s2"))
        let stateOnlyWire = #"{"requestState":"s2","resultType":"input_required"}"#
        #expect(try wireString(stateOnly) == stateOnlyWire)
        #expect(try JSONDecoder().decode(CallTool.Result.self, from: Data(stateOnlyWire.utf8)) == stateOnly)

        let emptyInputRequired = Data(#"{"resultType":"input_required"}"#.utf8)
        let decoders: [() throws -> Void] = [
            { _ = try JSONDecoder().decode(CallTool.Result.self, from: emptyInputRequired) },
            { _ = try JSONDecoder().decode(GetPrompt.Result.self, from: emptyInputRequired) },
            { _ = try JSONDecoder().decode(ReadResource.Result.self, from: emptyInputRequired) },
        ]
        for decodeEmpty in decoders {
            do {
                try decodeEmpty()
                Issue.record("Expected DecodingError.dataCorrupted for empty input_required result")
            } catch DecodingError.dataCorrupted {
                // Expected
            }
        }
    }

    @Test("Server.Capabilities.Tasks wire golden and lenient marker decoding")
    func testServerCapabilitiesTasksWireGolden() throws {
        let tasks = Server.Capabilities.Tasks(
            list: .init(),
            cancel: .init(),
            requests: .init(tools: .init(call: .init()))
        )
        let expectedWire = #"{"cancel":{},"list":{},"requests":{"tools":{"call":{}}}}"#
        #expect(try wireString(tasks) == expectedWire)
        expectWire(
            try Value(encoding: tasks),
            matches: try wireJSON(#"{"list":{},"cancel":{},"requests":{"tools":{"call":{}}}}"#)
        )
        #expect(try JSONDecoder().decode(Server.Capabilities.Tasks.self, from: Data(expectedWire.utf8)) == tasks)

        let lenient = try JSONDecoder().decode(
            Server.Capabilities.Tasks.self,
            from: Data(#"{"list":{"x":1}}"#.utf8)
        )
        #expect(lenient == Server.Capabilities.Tasks(list: .init()))
    }

    @Test("GetTask.request merges _meta into params._meta and decodes back")
    func testGetTaskRequestMetaWireGolden() throws {
        let meta = Metadata(fields: ["trace": .string("abc")])
        let request = GetTask.request(.init(taskID: "t1"), id: .number(7), meta: meta)
        let expectedWire =
            #"{"id":7,"jsonrpc":"2.0","method":"tasks/get","params":{"_meta":{"trace":"abc"},"taskId":"t1"}}"#
        #expect(try wireString(request) == expectedWire)

        let decoded = try JSONDecoder().decode(Request<GetTask>.self, from: Data(expectedWire.utf8))
        #expect(decoded == request)
        #expect(decoded.params == GetTask.Parameters(taskID: "t1"))
        #expect(decoded.meta == meta)
    }

    @Test("TaskSnapshot v1 and v2 tasks/get results encode byte-identical ISO 8601 UTC millisecond timestamps")
    func testTaskSnapshotWireGoldens() throws {
        let createdAt = Date(timeIntervalSince1970: 1_790_000_000.25)
        let updatedAt = Date(timeIntervalSince1970: 1_790_000_005.5)

        let v2 = TaskSnapshot(
            taskID: "t1",
            status: .working,
            createdAt: createdAt,
            lastUpdatedAt: updatedAt,
            timeToLive: .seconds(60),
            pollInterval: .milliseconds(500)
        )
        let expectedV2Result =
            #"{"createdAt":"2026-09-21T14:13:20.250Z","lastUpdatedAt":"2026-09-21T14:13:25.500Z","pollIntervalMs":500,"status":"working","taskId":"t1","ttlMs":60000}"#
        let expectedV2Response = #"{"id":1,"jsonrpc":"2.0","result":\#(expectedV2Result)}"#
        #expect(try wireString(v2) == expectedV2Result)
        #expect(try wireString(GetTask.response(id: .number(1), result: v2)) == expectedV2Response)
        let decodedV2 = try JSONDecoder().decode(GetTask.Result.self, from: Data(expectedV2Result.utf8))
        #expect(decodedV2 == v2)
        #expect(decodedV2.createdAt == createdAt)
        #expect(decodedV2.lastUpdatedAt == updatedAt)

        let v1 = v2.shaped(as: .v1)
        let expectedV1Result =
            #"{"createdAt":"2026-09-21T14:13:20.250Z","lastUpdatedAt":"2026-09-21T14:13:25.500Z","pollInterval":500,"status":"working","taskId":"t1","ttl":60000}"#
        let expectedV1Response = #"{"id":2,"jsonrpc":"2.0","result":\#(expectedV1Result)}"#
        #expect(try wireString(v1) == expectedV1Result)
        #expect(try wireString(GetTask.response(id: .number(2), result: v1)) == expectedV1Response)
        let decodedV1 = try JSONDecoder().decode(GetTask.Result.self, from: Data(expectedV1Result.utf8))
        #expect(decodedV1 == v1)
        #expect(decodedV1.generation == .v1)
        #expect(decodedV1.createdAt == createdAt)
        #expect(decodedV1.lastUpdatedAt == updatedAt)
    }
}

@Suite("Data URL String Tests")
struct DataURLStringTests {
    /// The last message the server sent, parsed with `JSONSerialization`.
    private func lastSent(_ wire: WireExchange) async throws -> Any {
        let data = try #require(await wire.transport.sentData.last)
        return try JSONSerialization.jsonObject(with: data)
    }

    @Test("A typed string that is a data: URL reaches the handler and the peer as written")
    func testServerKeepsDataURLStrings() async throws {
        let server = Server(
            info: .init(name: "s", version: "1"), capabilities: .init(resources: .init(), tools: .init()))
        let seen = StringRecorder()
        await server.setHandler(for: ReadResource.self) { params, _ in
            await seen.record(params.uri)
            return .init(contents: [.text("x", uri: params.uri)])
        }
        await server.setHandler(for: CallTool.self) { _, _ in
            .init(content: [.text("data:,hello")])
        }
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }

        try await wire.send(
            #"{"jsonrpc":"2.0","id":1,"method":"resources/read","params":{"uri":"data:,abc"}}"#)
        #expect(await seen.values == ["data:,abc"])

        try await wire.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"t"}}"#)
        let reply = try #require(try await lastSent(wire) as? [String: Any])
        let content = (reply["result"] as? [String: Any])?["content"] as? [[String: Any]]
        #expect(content?.first?["text"] as? String == "data:,hello")

        try await wire.send(
            #"[{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"data:,batch"}}]"#)
        #expect(await seen.values == ["data:,abc", "data:,batch"])
    }

    /// Calls tool `t` with `string` as its `blob` argument, from a handler that
    /// returns the argument in a text block and in `structuredContent`, and
    /// checks the argument and the reply.
    private func expectEcho(_ string: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let seen = ValueRecorder()
        await server.setHandler(for: CallTool.self) { params, _ in
            await seen.record(params.arguments?["blob"])
            let text = params.arguments?["blob"]?.stringValue ?? ""
            return .init(content: [.text(text)], structuredContent: ["blob": .string(text)])
        }
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }

        let argument = try wireString(string)
        let reply = try await wire.send(
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"t","arguments":{"blob":\#(argument)}}}"#
        )
        #expect(await seen.value == .string(string), sourceLocation: sourceLocation)
        expectWire(
            reply[0],
            matches: try wireJSON(
                #"{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":\#(argument)}],"structuredContent":{"blob":\#(argument)}}}"#
            ), sourceLocation: sourceLocation)
        let sent = String(decoding: try #require(await wire.transport.sentData.last), as: UTF8.self)
        #expect(sent.contains(#""blob":\#(argument)"#), "\(sent)", sourceLocation: sourceLocation)
    }

    @Test("A data: URL tool argument reaches the handler as a string and goes back as written")
    func testHandlerValueSemantics() async throws {
        try await expectEcho("data:,x")
        try await expectEcho("data:image/png;base64,iVBORw==")
    }

    @Test("Prose that starts with data: is a string")
    func testProseStaysString() async throws {
        try await expectEcho("data: 3 rows, 2 columns")
    }

    @Test("The client reads a data: URL text block as sent")
    func testClientKeepsDataURLStrings() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, _ in
            .init(content: [.text("data:,hello")], structuredContent: .string("data:,hi"))
        }
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "c", version: "1"))
        defer { Task { await client.disconnect(); await server.stop() } }
        _ = try await client.connect(transport: clientTransport)

        let result = try await client.send(CallTool.request(.init(name: "t"))).value
        guard case .text(let text, _, _) = result.content.first else {
            Issue.record("Expected a text block, got \(result.content)")
            return
        }
        #expect(text == "data:,hello")
        #expect(result.structuredContent == .string("data:,hi"))
    }
}

private actor StringRecorder {
    var values: [String] = []
    func record(_ value: String) { values.append(value) }
}

private actor ValueRecorder {
    var value: Value?
    func record(_ value: Value?) { self.value = value }
}

private actor MetaRecorder {
    var meta: Metadata?
    func record(_ meta: Metadata?) { self.meta = meta }
}
