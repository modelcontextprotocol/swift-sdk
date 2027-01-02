@preconcurrency import Foundation
import Logging
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

private func makeStatelessServer(
    versions: [String] = Version.stateless + Version.handshake
) async -> Server {
    let server = Server(
        info: .init(name: "discoverable", version: "3.1.4"), instructions: "Hello",
        capabilities: .init(logging: .init(), tools: .init()),
        configuration: .init(protocolVersions: versions))
    await server.setHandler(for: ListTools.self) { _, context in
        let summary =
            "\(context.isStateless)|\(context.clientInfo?.name ?? "-")|\(context.logLevel?.rawValue ?? "-")"
        return .init(tools: [Tool(name: summary, description: nil, inputSchema: ["type": "object"])])
    }
    return server
}

private func connectClient(
    _ server: Server, mode: Client.ProtocolMode, logLevel: LogLevel? = nil
) async throws -> (Client, Client.ConnectionInfo) {
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)
    let client = Client(
        info: .init(name: "probe", version: "1.0"),
        configuration: .init(protocolMode: mode, logLevel: logLevel, discoveryTimeout: nil))
    let result = try await client.connect(transport: clientTransport)
    return (client, result)
}

@Suite("Client Stateless Connection Tests")
struct ClientStatelessTests {
    @Test("Automatic mode discovers a stateless server")
    func testAutomaticDiscovers() async throws {
        let server = await makeStatelessServer()
        let (client, result) = try await connectClient(server, mode: .automatic, logLevel: .warning)
        defer { Task { await client.disconnect(); await server.stop() } }

        #expect(result.protocolVersion == Version.v2026_07_28)
        #expect(result.serverInfo?.name == "discoverable")
        #expect(result.instructions == "Hello")
        #expect(await client.connectionInfo?.isStateless == true)
        #expect(await client.connectionInfo?.protocolVersion == Version.v2026_07_28)
        #expect(await client.connectionInfo?.serverInfo?.version == "3.1.4")
        #expect(await client.connectionInfo?.capabilities.tools != nil)

        // Every request carries the _meta envelope.
        let tools = try await client.listTools().tools
        #expect(tools.first?.name == "true|probe|warning")
    }

    @Test("Automatic mode falls back to initialize on a handshake-only server")
    func testAutomaticFallsBack() async throws {
        let server = await makeStatelessServer(versions: Version.handshake)
        let (client, result) = try await connectClient(server, mode: .automatic)
        defer { Task { await client.disconnect(); await server.stop() } }

        #expect(result.protocolVersion == Version.v2025_11_25)
        #expect(await client.connectionInfo?.isStateless == false)
        let tools = try await client.listTools().tools
        #expect(tools.first?.name == "false|probe|-")
    }

    @Test("Reconnecting after a stateless connection negotiates afresh")
    func testReconnectAfterStateless() async throws {
        let stateless = await makeStatelessServer()
        let (client, first) = try await connectClient(stateless, mode: .automatic)
        #expect(first.protocolVersion == Version.v2026_07_28)
        await client.disconnect()
        await stateless.stop()

        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let handshake = await makeStatelessServer(versions: Version.handshake)
        try await handshake.start(transport: serverTransport)
        defer { Task { await client.disconnect(); await handshake.stop() } }
        let result = try await client.connect(transport: clientTransport)

        #expect(result.protocolVersion == Version.v2025_11_25)
        #expect(await client.connectionInfo?.isStateless == false)
        // Requests no longer carry the stateless _meta envelope.
        let tools = try await client.listTools().tools
        #expect(tools.first?.name == "false|probe|-")
    }

    @Test("Handshake mode never sends server/discover")
    func testHandshakeMode() async throws {
        let server = await makeStatelessServer()
        let (client, result) = try await connectClient(server, mode: .handshake)
        defer { Task { await client.disconnect(); await server.stop() } }

        #expect(result.protocolVersion == Version.v2025_11_25)
        #expect(await client.connectionInfo?.isStateless == false)
    }

    @Test("Pinned stateless mode fails when the server does not serve it")
    func testPinnedStatelessFails() async throws {
        let server = await makeStatelessServer(versions: Version.handshake)
        await #expect(throws: MCPError.self) {
            _ = try await connectClient(server, mode: .stateless(version: Version.v2026_07_28))
        }
        await server.stop()
    }

    @Test("Ping on a stateless connection sends server/discover")
    func testStatelessPing() async throws {
        let server = await makeStatelessServer()
        let (client, _) = try await connectClient(server, mode: .automatic)
        defer { Task { await client.disconnect(); await server.stop() } }
        try await client.ping()
    }

    @Test("setLoggingLevel on a stateless connection stamps the level")
    @available(*, deprecated, message: "Tests the deprecated logging API (SEP-2577)")
    func testStatelessLogLevel() async throws {
        let server = await makeStatelessServer()
        let (client, _) = try await connectClient(server, mode: .automatic)
        defer { Task { await client.disconnect(); await server.stop() } }

        try await client.setLoggingLevel(.error)
        let tools = try await client.listTools().tools
        #expect(tools.first?.name == "true|probe|error")
    }

    @Test("configuration.logLevel sets the initial stateless log level and setLoggingLevel overrides it")
    @available(*, deprecated, message: "Tests the deprecated logging API (SEP-2577)")
    func testConfigurationLogLevelAndSetLoggingLevel() async throws {
        let server = await makeStatelessServer()
        let (client, _) = try await connectClient(server, mode: .automatic, logLevel: .debug)
        defer { Task { await client.disconnect(); await server.stop() } }

        #expect(client.configuration.logLevel == .debug)
        #expect(await client.logLevel == .debug)
        #expect(try await client.listTools().tools.first?.name == "true|probe|debug")

        try await client.setLoggingLevel(.error)
        #expect(client.configuration.logLevel == .debug)
        #expect(await client.logLevel == .error)
        #expect(try await client.listTools().tools.first?.name == "true|probe|error")

        let quietServer = await makeStatelessServer()
        let (quietClient, _) = try await connectClient(quietServer, mode: .automatic, logLevel: nil)
        defer { Task { await quietClient.disconnect(); await quietServer.stop() } }
        #expect(quietClient.configuration.logLevel == nil)
        #expect(await quietClient.logLevel == nil)
        #expect(try await quietClient.listTools().tools.first?.name == "true|probe|-")
    }

    @Test("A reconnect starts from configuration.logLevel")
    @available(*, deprecated, message: "Tests the deprecated logging API (SEP-2577)")
    func testReconnectResetsLogLevel() async throws {
        let first = await makeStatelessServer()
        let second = await makeStatelessServer()
        let (client, _) = try await connectClient(first, mode: .automatic, logLevel: .warning)
        defer { Task { await client.disconnect(); await first.stop(); await second.stop() } }
        try await client.setLoggingLevel(.error)
        #expect(try await client.listTools().tools.first?.name == "true|probe|error")

        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await second.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)
        #expect(await client.logLevel == .warning)
        #expect(try await client.listTools().tools.first?.name == "true|probe|warning")
    }
}

/// Lists different tools on each call: `a` first, then `b`.
private actor ToolListing {
    private var calls = 0
    func next() -> String {
        calls += 1
        return calls == 1 ? "a" : "b"
    }
}

/// Waits until the client has sent `count` messages and returns the last one.
private func sent(_ transport: MockTransport, count: Int) async throws -> [String: Value] {
    try await transport.waitForSentMessages(count: count)
    let data = try #require(await transport.sentData.dropFirst(count - 1).first)
    return try #require(try JSONDecoder().decode(Value.self, from: data).objectValue)
}

private func reply(_ transport: MockTransport, to message: [String: Value], _ body: String) async throws {
    let id = try #require(message["id"])
    let idJSON = String(decoding: try JSONEncoder().encode(id), as: UTF8.self)
    await transport.queue(data: Data(#"{"jsonrpc":"2.0","id":\#(idJSON),\#(body)}"#.utf8))
}

private let discoverResult =
    #""result":{"supportedVersions":["2026-07-28"],"capabilities":{"tools":{}},"resultType":"complete","_meta":{"io.modelcontextprotocol/serverInfo":{"name":"mock","version":"1"}}}"#

/// Reports the tools in the client's header record each time the client
/// warns about a tool with an invalid annotation. The warning is logged on
/// the client's actor, so the record is read as the client left it.
private struct HeaderRecordLogHandler: LogHandler {
    let client: Client
    let sink: AsyncStream<[String]>.Continuation
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .trace

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
        source: String, file: String, function: String, line: UInt
    ) {
        guard message.description.contains("invalid x-mcp-header") else { return }
        sink.yield(client.assumeIsolated { $0.toolHeaderParameters.keys.sorted() })
    }
}

@Suite("Client tool header cache")
struct ClientToolHeaderCacheTests {
    private func server(_ listing: ToolListing) async -> Server {
        let server = Server(
            info: .init(name: "headers", version: "1"), capabilities: .init(tools: .init()),
            configuration: .init(protocolVersions: Version.stateless + Version.handshake))
        await server.setHandler(for: ListTools.self) { _, _ in
            let name = await listing.next()
            return .init(tools: [
                Tool(
                    name: name, description: nil,
                    inputSchema: ["type": "object", "properties": ["r": ["type": "string", "x-mcp-header": "R"]]])
            ])
        }
        return server
    }

    @Test("A first page replaces earlier tools, and disconnect clears them")
    func replacesAndClears() async throws {
        let server = await server(ToolListing())
        let (client, _) = try await connectClient(server, mode: .automatic)
        _ = try await client.listTools()
        #expect(await client.toolHeaderParameters.keys.sorted() == ["a"])
        _ = try await client.listTools()
        #expect(await client.toolHeaderParameters.keys.sorted() == ["b"])
        await client.disconnect()
        #expect(await client.toolHeaderParameters.isEmpty)
        await server.stop()
    }

    @Test("Every valid tool of a page is recorded before an invalid one is reported")
    func recordedBeforeWarning() async throws {
        let client = Client(info: .init(name: "probe", version: "1.0"), configuration: .init(protocolMode: .automatic, discoveryTimeout: nil))
        let (records, sink) = AsyncStream<[String]>.makeStream()
        let transport = MockTransport(
            logger: Logger(label: "test.header-record") { _ in HeaderRecordLogHandler(client: client, sink: sink) })
        let connecting = Task { try await client.connect(transport: transport) }
        try await reply(transport, to: try await sent(transport, count: 1), discoverResult)
        _ = try await connecting.value

        let listing = Task { try await client.listTools() }
        // `bad` comes first, so `good` is unrecorded while it is reported
        // unless the record is replaced before the warning.
        try await reply(
            transport, to: try await sent(transport, count: 2),
            #""result":{"tools":[{"name":"bad","inputSchema":{"type":"object","properties":{"x":{"type":"array","x-mcp-header":"X"}}}},{"name":"good","inputSchema":{"type":"object","properties":{"r":{"type":"string","x-mcp-header":"R"}}}}]}"#
        )
        _ = try await listing.value
        #expect(await client.toolHeaderParameters.keys.sorted() == ["good"])
        await client.disconnect()
        sink.finish()

        var reported: [[String]] = []
        for await record in records { reported.append(record) }
        #expect(reported == [["good"]])
    }
}

/// A transport that wraps another one and records the headers the client
/// passes in `options.headers`, by method.
private actor HeaderForwardingTransport: TransportWrapper {
    nonisolated let wrapped: any Transport
    private(set) var headers: [String: [String: String]] = [:]

    init(_ wrapped: any Transport) {
        self.wrapped = wrapped
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        let method = try JSONDecoder().decode(Value.self, from: data).objectValue?["method"]?.stringValue
        if let method {
            headers[method] = options.headers
        }
        try await wrapped.send(data, options: options)
    }
}

@Suite("Client request headers on custom transports")
struct ClientCustomTransportHeaderTests {
    private func makeHeaderTestServer() async -> Server {
        let server = Server(
            info: .init(name: "headers", version: "1"),
            capabilities: .init(
                prompts: .init(),
                resources: .init(),
                tools: .init(),
                extensions: [ExtensionID.tasks: .object([:])],
                tasks: .init()),
            configuration: .init(protocolVersions: Version.stateless + Version.handshake))
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [
                Tool(
                    name: "route", description: nil,
                    inputSchema: [
                        "type": "object",
                        "properties": [
                            "region": ["type": "string", "x-mcp-header": "Region"],
                            "count": ["type": "integer", "x-mcp-header": "Count"],
                            "note": ["type": "string"],
                        ],
                    ])
            ])
        }
        await server.setHandler(for: CallTool.self) { _, _ in .init(content: []) }
        await server.setHandler(for: ReadResource.self) { _, _ in .init(contents: []) }
        await server.setHandler(for: GetPrompt.self) { _, _ in .init(messages: []) }
        await server.setHandler(for: GetTask.self) { params, _ in
            TaskSnapshot(taskID: params.taskID, status: .working, createdAt: Date(timeIntervalSince1970: 0))
        }
        return server
    }

    @Test("A custom transport receives SEP-2243 standard and parameter headers on a stateless connection")
    func wrapperReceivesStatelessHeaders() async throws {
        let server = await makeHeaderTestServer()
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let transport = HeaderForwardingTransport(clientTransport)
        let client = Client(info: .init(name: "probe", version: "1.0"), configuration: .init(protocolMode: .automatic, discoveryTimeout: nil))
        try await client.connect(transport: transport)
        #expect(await client.connectionInfo?.isStateless == true)

        _ = try await client.listTools()
        _ = try await client.callTool(name: "route", arguments: ["region": "Zürich", "count": 3, "note": "n"])
        _ = try await client.readResource(uri: "file:///docs/guide.md")
        _ = try await client.getPrompt(name: "summarize")
        _ = try await client.getTask(id: "task-42")
        try await client.notify(CancelledNotification.message(.init(requestID: .number(99), reason: "done")))
        await client.disconnect()
        await server.stop()

        #expect(await transport.headers["server/discover"] == [HTTPHeaderName.mcpMethod: "server/discover"])
        #expect(await transport.headers["tools/list"] == [HTTPHeaderName.mcpMethod: "tools/list"])
        #expect(
            await transport.headers["tools/call"] == [
                HTTPHeaderName.mcpMethod: "tools/call",
                HTTPHeaderName.mcpName: "route",
                "Mcp-Param-Region": "=?base64?WsO8cmljaA==?=",
                "Mcp-Param-Count": "3",
            ])
        #expect(
            await transport.headers["resources/read"] == [
                HTTPHeaderName.mcpMethod: "resources/read",
                HTTPHeaderName.mcpName: "file:///docs/guide.md",
            ])
        #expect(
            await transport.headers["prompts/get"] == [
                HTTPHeaderName.mcpMethod: "prompts/get",
                HTTPHeaderName.mcpName: "summarize",
            ])
        #expect(
            await transport.headers["tasks/get"] == [
                HTTPHeaderName.mcpMethod: "tasks/get",
                HTTPHeaderName.mcpName: "task-42",
            ])
        #expect(
            await transport.headers["notifications/cancelled"] == [
                HTTPHeaderName.mcpMethod: "notifications/cancelled"
            ])
    }

    @Test("A custom transport receives empty options.headers on a handshake connection")
    func wrapperReceivesNoHeadersOnHandshake() async throws {
        let server = await makeHeaderTestServer()
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let transport = HeaderForwardingTransport(clientTransport)
        let client = Client(info: .init(name: "probe", version: "1.0"), configuration: .init(protocolMode: .handshake))
        try await client.connect(transport: transport)
        #expect(await client.connectionInfo?.isStateless == false)

        _ = try await client.listTools()
        _ = try await client.callTool(name: "route", arguments: ["region": "Zürich", "count": 3, "note": "n"])
        _ = try await client.readResource(uri: "file:///docs/guide.md")
        _ = try await client.getPrompt(name: "summarize")
        _ = try await client.getTask(id: "task-42")
        try await client.notify(CancelledNotification.message(.init(requestID: .number(99), reason: "done")))
        await client.disconnect()
        await server.stop()

        for method in [
            "initialize", "notifications/initialized", "tools/list", "tools/call",
            "resources/read", "prompts/get", "tasks/get", "notifications/cancelled",
        ] {
            let sent = try #require(await transport.headers[method], "Missing recorded headers for \(method)")
            #expect(sent.isEmpty, "Expected empty headers for handshake \(method), got \(sent)")
        }
    }
}

@Suite("Client Discovery Negotiation Tests")
struct ClientDiscoveryNegotiationTests {
    @Test("-32022 is retried once with a listed stateless version")
    func testRetryOnUnsupportedVersion() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "probe", version: "1.0"), configuration: .init(protocolMode: .automatic, discoveryTimeout: nil))
        let connecting = Task { try await client.connect(transport: transport) }

        let first = try await sent(transport, count: 1)
        #expect(first["method"] == "server/discover")
        try await reply(
            transport, to: first,
            #""error":{"code":-32022,"message":"Unsupported","data":{"supported":["2026-07-28"],"requested":"2026-07-28"}}"#)

        let second = try await sent(transport, count: 2)
        #expect(second["method"] == "server/discover")
        #expect(second["id"] != first["id"])
        #expect(
            second["params"]?.objectValue?["_meta"]?.objectValue?[MetaKey.protocolVersion] == "2026-07-28")
        try await reply(transport, to: second, discoverResult)

        let result = try await connecting.value
        #expect(result.serverInfo?.name == "mock")
        #expect(await client.connectionInfo?.isStateless == true)
        await client.disconnect()
    }

    @Test("A server without serverInfo connects with nil serverInfo")
    func testDiscoverWithoutServerInfo() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "probe", version: "1.0"), configuration: .init(protocolMode: .automatic, discoveryTimeout: nil))
        let connecting = Task { try await client.connect(transport: transport) }
        let first = try await sent(transport, count: 1)
        try await reply(
            transport, to: first,
            #""result":{"supportedVersions":["2026-07-28"],"capabilities":{},"instructions":"Be brief","resultType":"complete"}"#)
        let connection = try await connecting.value
        #expect(connection.serverInfo == nil)
        #expect(await client.connectionInfo?.serverInfo == nil)
        #expect(connection.isStateless)
        #expect(connection.protocolVersion == "2026-07-28")
        #expect(connection.instructions == "Be brief")
        await client.disconnect()
    }

    @Test("Method not found on server/discover falls back to initialize")
    func testFallbackOnMethodNotFound() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "probe", version: "1.0"), configuration: .init(protocolMode: .automatic, discoveryTimeout: nil))
        let connecting = Task { try await client.connect(transport: transport) }

        let first = try await sent(transport, count: 1)
        try await reply(transport, to: first, #""error":{"code":-32601,"message":"Method not found"}"#)

        let initialize = try await sent(transport, count: 2)
        #expect(initialize["method"] == "initialize")
        try await reply(
            transport, to: initialize,
            #""result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"old","version":"0"}}"#)

        let result = try await connecting.value
        #expect(result.serverInfo?.name == "old")
        #expect(await client.connectionInfo?.isStateless == false)
        await client.disconnect()
    }

    @Test("-32022 listing only handshake versions falls back to initialize")
    func testFallbackOnHandshakeOnly() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "probe", version: "1.0"), configuration: .init(protocolMode: .automatic, discoveryTimeout: nil))
        let connecting = Task { try await client.connect(transport: transport) }

        let first = try await sent(transport, count: 1)
        try await reply(
            transport, to: first,
            #""error":{"code":-32022,"message":"Unsupported","data":{"supported":["2025-11-25"]}}"#)
        let initialize = try await sent(transport, count: 2)
        #expect(initialize["method"] == "initialize")
        try await reply(
            transport, to: initialize,
            #""result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"old","version":"0"}}"#)
        _ = try await connecting.value
        await client.disconnect()
    }
}

#if swift(>=6.1)
    // Shares MockURLProtocol's global handler, so it runs inside the
    // serialized HTTP client suite.
    extension HTTPClientTransportTests {
        var endpoint: URL { testEndpoint }

        @Test("Header follows the request _meta version; 4xx JSON-RPC errors are delivered", .httpClientTransportSetup)
        func testHeaderAndErrorBody() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
            try await transport.connect()

            let errorBody = Data(
                #"{"jsonrpc":"2.0","id":1,"error":{"code":-32022,"message":"Unsupported","data":{"supported":["2026-07-28"]}}}"#.utf8)
            await MockURLProtocol.requestHandlerStorage.setHandler { [endpoint] request in
                #expect(request.value(forHTTPHeaderField: "MCP-Protocol-Version") == "2099-01-01")
                let response = HTTPURLResponse(
                    url: endpoint, statusCode: 400, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!
                return (response, errorBody)
            }

            try await transport.send(
                Data(
                    #"{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2099-01-01"}}}"#.utf8))
            var iterator = await transport.receive().makeAsyncIterator()
            #expect(try await iterator.next() == errorBody)
            await transport.disconnect()
        }

        @Test("Stateless mode sends no session ID", .httpClientTransportSetup)
        func testNoSessionID() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
            try await transport.connect()
            await transport.didNegotiate(protocolVersion: "2026-07-28")

            await MockURLProtocol.requestHandlerStorage.setHandler { [endpoint] request in
                #expect(request.value(forHTTPHeaderField: "Mcp-Session-Id") == nil)
                #expect(request.value(forHTTPHeaderField: "MCP-Protocol-Version") == "2026-07-28")
                let response = HTTPURLResponse(
                    url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!
                return (response, Data())
            }
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled"}"#.utf8))
            #expect(await transport.protocolVersion == "2026-07-28")
            await transport.disconnect()
        }

        @Test("Stateless requests carry Mcp-Method, Mcp-Name and Mcp-Param headers", .httpClientTransportSetup)
        func testRequestHeaders() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
            let recorder = HeaderRecorder()

            await MockURLProtocol.requestHandlerStorage.setHandler { [endpoint] request in
                let message = try JSONDecoder().decode(Value.self, from: bodyData(of: request)).objectValue ?? [:]
                let method = message["method"]?.stringValue ?? ""
                await recorder.record(method, headers: request.allHTTPHeaderFields ?? [:])
                if message["id"] == nil {
                    let response = HTTPURLResponse(
                        url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!
                    return (response, Data())
                }
                let result: Value
                switch method {
                case "server/discover":
                    result = [
                        "supportedVersions": ["2026-07-28"],
                        "capabilities": [
                            "tools": [:],
                            "resources": [:],
                            "prompts": [:],
                            "extensions": [ExtensionID.tasks: [:]],
                        ],
                        "serverInfo": ["name": "mock", "version": "1"],
                    ]
                case "tools/list":
                    result = [
                        "tools": [
                            [
                                "name": "route", "inputSchema": [
                                    "type": "object",
                                    "properties": [
                                        "region": ["type": "string", "x-mcp-header": "Region"],
                                        "count": ["type": "integer", "x-mcp-header": "Count"],
                                        "note": ["type": "string"],
                                    ],
                                ],
                            ],
                            [
                                "name": "broken", "inputSchema": [
                                    "type": "object",
                                    "properties": ["data": ["type": "object", "x-mcp-header": "Data"]],
                                ],
                            ],
                        ]
                    ]
                case "resources/read":
                    result = ["contents": []]
                case "prompts/get":
                    result = ["messages": []]
                case "tasks/get":
                    result = [
                        "taskId": "task-42",
                        "status": "working",
                        "createdAt": "2026-07-28T00:00:00Z",
                    ]
                default:
                    result = ["content": []]
                }
                let body: Value = ["jsonrpc": "2.0", "id": message["id"] ?? .null, "result": result]
                let response = HTTPURLResponse(
                    url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!
                return (response, try JSONEncoder().encode(body))
            }

            let client = Client(info: .init(name: "probe", version: "1.0"), configuration: .init(protocolMode: .automatic, discoveryTimeout: nil))
            try await client.connect(transport: transport)
            #expect(try await client.listTools().tools.map(\.name) == ["route"])
            _ = try await client.callTool(name: "route", arguments: ["region": "Zürich", "count": 3, "note": "n"])
            _ = try await client.readResource(uri: "file:///docs/guide.md")
            _ = try await client.getPrompt(name: "summarize")
            _ = try await client.getTask(id: "task-42")
            try await client.notify(CancelledNotification.message(.init(requestID: .number(99), reason: "done")))
            await client.disconnect()

            let discover = try #require(await recorder.headers["server/discover"])
            #expect(discover["Mcp-Method"] == "server/discover")
            #expect(discover["Mcp-Name"] == nil)

            let list = try #require(await recorder.headers["tools/list"])
            #expect(list["Mcp-Method"] == "tools/list")
            #expect(list["Mcp-Name"] == nil)

            let call = try #require(await recorder.headers["tools/call"])
            #expect(call["Mcp-Method"] == "tools/call")
            #expect(call["Mcp-Name"] == "route")
            #expect(call["Mcp-Param-Region"] == "=?base64?WsO8cmljaA==?=")
            #expect(call["Mcp-Param-Count"] == "3")
            #expect(call.keys.filter { $0.hasPrefix("Mcp-Param-") }.count == 2)

            let read = try #require(await recorder.headers["resources/read"])
            #expect(read["Mcp-Method"] == "resources/read")
            #expect(read["Mcp-Name"] == "file:///docs/guide.md")

            let prompt = try #require(await recorder.headers["prompts/get"])
            #expect(prompt["Mcp-Method"] == "prompts/get")
            #expect(prompt["Mcp-Name"] == "summarize")

            let task = try #require(await recorder.headers["tasks/get"])
            #expect(task["Mcp-Method"] == "tasks/get")
            #expect(task["Mcp-Name"] == "task-42")

            let notification = try #require(await recorder.headers["notifications/cancelled"])
            #expect(notification["Mcp-Method"] == "notifications/cancelled")
            #expect(notification["Mcp-Name"] == nil)
        }

        @Test("Handshake requests through Client carry no SEP-2243 headers", .httpClientTransportSetup)
        func testNoHeadersOnHandshake() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
            let recorder = HeaderRecorder()

            await MockURLProtocol.requestHandlerStorage.setHandler { [endpoint] request in
                let message = try JSONDecoder().decode(Value.self, from: bodyData(of: request)).objectValue ?? [:]
                let method = message["method"]?.stringValue ?? ""
                await recorder.record(method, headers: request.allHTTPHeaderFields ?? [:])
                if message["id"] == nil {
                    let response = HTTPURLResponse(
                        url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!
                    return (response, Data())
                }
                let result: Value
                var responseHeaders = ["Content-Type": "application/json"]
                switch method {
                case "initialize":
                    responseHeaders[HTTPHeaderName.sessionID] = "handshake-session"
                    result = [
                        "protocolVersion": .string(Version.v2025_11_25),
                        "capabilities": [
                            "tools": [:],
                            "resources": [:],
                            "prompts": [:],
                            "tasks": [:],
                        ],
                        "serverInfo": ["name": "mock", "version": "1"],
                    ]
                case "tools/list":
                    result = [
                        "tools": [
                            [
                                "name": "route", "inputSchema": [
                                    "type": "object",
                                    "properties": [
                                        "region": ["type": "string", "x-mcp-header": "Region"],
                                    ],
                                ],
                            ],
                        ]
                    ]
                case "resources/read":
                    result = ["contents": []]
                case "prompts/get":
                    result = ["messages": []]
                case "tasks/get":
                    result = [
                        "taskId": "task-42",
                        "status": "working",
                        "createdAt": "2026-07-28T00:00:00Z",
                    ]
                default:
                    result = ["content": []]
                }
                let body: Value = ["jsonrpc": "2.0", "id": message["id"] ?? .null, "result": result]
                let response = HTTPURLResponse(
                    url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: responseHeaders)!
                return (response, try JSONEncoder().encode(body))
            }

            let client = Client(info: .init(name: "probe", version: "1.0"), configuration: .init(protocolMode: .handshake))
            try await client.connect(transport: transport)
            _ = try await client.listTools()
            _ = try await client.callTool(name: "route", arguments: ["region": "us"])
            _ = try await client.readResource(uri: "file:///docs/guide.md")
            _ = try await client.getPrompt(name: "summarize")
            _ = try await client.getTask(id: "task-42")
            try await client.notify(CancelledNotification.message(.init(requestID: .number(99), reason: "done")))
            await client.disconnect()

            for method in [
                "initialize", "notifications/initialized", "tools/list", "tools/call",
                "resources/read", "prompts/get", "tasks/get", "notifications/cancelled",
            ] {
                let headers = try #require(await recorder.headers[method], "Missing recorded headers for \(method)")
                let lowercasedKeys = Set(headers.keys.map { $0.lowercased() })
                #expect(!lowercasedKeys.contains("mcp-method"), "Unexpected Mcp-Method on handshake \(method)")
                #expect(!lowercasedKeys.contains("mcp-name"), "Unexpected Mcp-Name on handshake \(method)")
                #expect(
                    lowercasedKeys.filter { $0.hasPrefix("mcp-param-") }.isEmpty,
                    "Unexpected Mcp-Param-* on handshake \(method)")
            }
        }

        @Test("Raw HTTPClientTransport sends options.headers as given without computing Mcp-Method or Mcp-Name", .httpClientTransportSetup)
        func testRawTransportSendsOptionsHeadersAsGiven() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
            try await transport.connect()
            await transport.didNegotiate(protocolVersion: Version.v2026_07_28)

            let recorder = HeaderRecorder()
            await MockURLProtocol.requestHandlerStorage.setHandler { [endpoint] request in
                let message = try JSONDecoder().decode(Value.self, from: bodyData(of: request)).objectValue ?? [:]
                let id = message["id"]?.intValue ?? 0
                await recorder.record("req-\(id)", headers: request.allHTTPHeaderFields ?? [:])
                let response = HTTPURLResponse(
                    url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!
                return (response, Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"content":[]}}"#.utf8))
            }

            let rawWithoutOptions = Data(
                #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"route","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#
                    .utf8)
            try await transport.send(rawWithoutOptions)

            let rawWithOptions = Data(
                #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"route","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#
                    .utf8)
            try await transport.send(
                rawWithOptions,
                options: TransportSendOptions(headers: [
                    HTTPHeaderName.mcpMethod: "tools/call",
                    HTTPHeaderName.mcpName: "route",
                    "Mcp-Param-Region": "us",
                ]))
            await transport.disconnect()

            let first = try #require(await recorder.headers["req-1"])
            let firstLowerKeys = Set(first.keys.map { $0.lowercased() })
            #expect(!firstLowerKeys.contains("mcp-method"))
            #expect(!firstLowerKeys.contains("mcp-name"))
            #expect(firstLowerKeys.filter { $0.hasPrefix("mcp-param-") }.isEmpty)

            let second = try #require(await recorder.headers["req-2"])
            #expect(second["Mcp-Method"] == "tools/call")
            #expect(second["Mcp-Name"] == "route")
            #expect(second["Mcp-Param-Region"] == "us")
        }
    }

    private actor HeaderRecorder {
        var headers: [String: [String: String]] = [:]
        func record(_ method: String, headers: [String: String]) {
            self.headers[method] = headers
        }
    }

    private func bodyData(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
#endif
