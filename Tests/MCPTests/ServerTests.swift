import Foundation
import Logging
import Testing

@testable import MCP

#if canImport(System)
    import System
#else
    @preconcurrency import SystemPackage
#endif

@Suite("Server Tests")
struct ServerTests {
    @Test("Start and stop server")
    func testServerStartAndStop() async throws {
        let transport = MockTransport()
        let server = Server(info: .init(name: "TestServer", version: "1.0"))

        #expect(await transport.isConnected == false)
        try await server.start(transport: transport)
        #expect(await transport.isConnected == true)
        await server.stop()
        #expect(await transport.isConnected == false)
    }

    @Test("Initialize request handling")
    func testServerHandleInitialize() async throws {
        let transport = MockTransport()

        // Queue an initialize request
        try await transport.queue(
            request: Initialize.request(
                .init(
                    capabilities: .init(),
                    clientInfo: .init(name: "TestClient", version: "1.0"),
                    protocolVersion: Version.latestHandshake
                )
            ))

        // Start the server
        let server: Server = Server(
            info: .init(
                name: "TestServer",
                version: "1.0"
            )
        )
        try await server.start(transport: transport)

        // Wait for message processing and response
        try await transport.waitForSentMessages()

        #expect(await transport.sentMessages.count == 1)

        let messages = await transport.sentMessages
        if let response = messages.first {
            #expect(response.contains("serverInfo"))
        }

        // Clean up
        await server.stop()
        await transport.disconnect()
    }

    @Test("Initialize response includes server metadata")
    func testServerInitializeMetadata() async throws {
        let transport = MockTransport()
        let icons = [
            Icon(
                src: "https://example.com/icon-light.png",
                mimeType: "image/png",
                sizes: ["48x48"],
                theme: .light
            ),
            Icon(
                src: "https://example.com/icon-dark.svg",
                mimeType: "image/svg+xml",
                sizes: ["any"],
                theme: .dark
            ),
        ]
        let server = Server(
            info: .init(
                name: "TestServer",
                version: "1.0",
                title: "Test Server",
                description: "A server used for testing",
                websiteURL: "https://example.com",
                icons: icons
            ),
            instructions: "Use this server for tests"
        )

        try await transport.queue(
            request: Initialize.request(
                .init(
                    capabilities: .init(),
                    clientInfo: .init(name: "TestClient", version: "1.0"),
                    protocolVersion: Version.latestHandshake
                )
            ))
        try await server.start(transport: transport)
        try await transport.waitForSentMessages()

        let response: Response<Initialize>? = await transport.decodeLastSentMessage()
        let result = try #require(response).result.get()
        #expect(result.serverInfo.name == "TestServer")
        #expect(result.serverInfo.version == "1.0")
        #expect(result.serverInfo.title == "Test Server")
        #expect(result.serverInfo.description == "A server used for testing")
        #expect(result.serverInfo.websiteURL == "https://example.com")
        #expect(result.serverInfo.icons == icons)
        #expect(result.instructions == "Use this server for tests")

        await server.stop()
        await transport.disconnect()
    }

    @Test("Initialize hook - successful")
    func testInitializeHookSuccess() async throws {
        let transport = MockTransport()

        actor TestState {
            var hookCalled = false
            func setHookCalled() { hookCalled = true }
            func wasHookCalled() -> Bool { hookCalled }
        }

        let state = TestState()
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            admissionCheck: { context in
                #expect(context.clientInfo?.name == "TestClient")
                #expect(context.clientInfo?.version == "1.0")
                await state.setHookCalled()
            }
        )

        try await server.start(transport: transport)

        // Queue an initialize request
        try await transport.queue(
            request: Initialize.request(
                .init(
                    capabilities: .init(),
                    clientInfo: .init(name: "TestClient", version: "1.0"),
                    protocolVersion: Version.latestHandshake
                )
            ))

        // Wait for message processing and hook execution
        try await transport.waitForSentMessages()

        #expect(await state.wasHookCalled() == true)
        #expect(await transport.sentMessages.count >= 1)

        let messages = await transport.sentMessages
        if let response = messages.first {
            #expect(response.contains("serverInfo"))
        }

        await server.stop()
        await transport.disconnect()
    }

    @Test("Initialize hook - rejection")
    func testInitializeHookRejection() async throws {
        let transport = MockTransport()

        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            admissionCheck: { context in
                if context.clientInfo?.name == "BlockedClient" {
                    throw MCPError.invalidRequest("Client not allowed")
                }
            }
        )

        try await server.start(transport: transport)

        // Queue an initialize request from blocked client
        try await transport.queue(
            request: Initialize.request(
                .init(
                    capabilities: .init(),
                    clientInfo: .init(name: "BlockedClient", version: "1.0"),
                    protocolVersion: Version.latestHandshake
                )
            ))

        // Wait for message processing
        try await transport.waitForSentMessages()

        #expect(await transport.sentMessages.count >= 1)

        let messages = await transport.sentMessages
        if let response = messages.first {
            #expect(response.contains("error"))
            #expect(response.contains("Client not allowed"))
        }

        await server.stop()
        await transport.disconnect()
    }

    @Test(
        "Initialize hook - gates clients in both protocol modes",
        arguments: [Client.ProtocolMode.handshake, .automatic])
    func testInitializeHookGatesClient(mode: Client.ProtocolMode) async throws {
        actor Seen {
            var names: [String] = []
            func add(_ name: String) { names.append(name) }
        }
        actor ServerList {
            var all: [Server] = []
            func add(_ server: Server) { all.append(server) }
        }
        let seen = Seen()
        let servers = ServerList()
        func connect(_ name: String) async throws -> Client {
            let server = Server(
                info: .init(name: "TestServer", version: "1.0"),
                admissionCheck: { context in
                    await seen.add(context.clientInfo?.name ?? "")
                    if context.clientInfo?.name == "BlockedClient" {
                        throw MCPError.invalidRequest("Client not allowed")
                    }
                }
            )
            await servers.add(server)
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            try await server.start(transport: serverTransport)
            let client = Client(info: .init(name: name, version: "1.0"), configuration: .init(protocolMode: mode))
            try await client.connect(transport: clientTransport)
            return client
        }

        let allowed = try await connect("AllowedClient")
        let expectedVersion = mode == .handshake ? Version.v2025_11_25 : Version.v2026_07_28
        #expect(await allowed.connectionInfo?.protocolVersion == expectedVersion)
        await allowed.disconnect()

        do {
            _ = try await connect("BlockedClient")
            Issue.record("Expected the initialize hook to refuse the client")
        } catch let error as MCPError {
            #expect(error.code == -32600)
            #expect(error.localizedDescription.contains("Client not allowed"))
        }
        let expectedSeen =
            mode == .handshake
            ? ["AllowedClient", "BlockedClient"]
            : ["AllowedClient", "BlockedClient", "BlockedClient"]
        #expect(await seen.names == expectedSeen)
        for server in await servers.all { await server.stop() }
    }

    @Test("JSON-RPC batch processing")
    func testJSONRPCBatchProcessing() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "TestServer", version: "1.0"))

        // Connect the client's end; server.start connects the server's.
        try await clientTransport.connect()

        // Start receiving messages on client side
        let received = Counter()
        let receiveTask = Task {
            var responses: [String] = []
            for try await data in await clientTransport.receive() {
                if let response = String(data: data, encoding: .utf8) {
                    responses.append(response)
                }
                await received.increment()
                // Stop after receiving 2 responses (initialize + batch)
                if responses.count == 2 {
                    break
                }
            }
            return responses
        }

        // Start the server
        try await server.start(transport: serverTransport)

        // Initialize the server first
        let initRequest = Initialize.request(
            .init(
                capabilities: .init(),
                clientInfo: .init(name: "TestClient", version: "1.0"),
                protocolVersion: Version.latestHandshake
            )
        )
        let initData = try JSONEncoder().encode(AnyRequest(initRequest))
        try await clientTransport.send(initData)

        // Wait for initialization
        #expect(await eventually { await received.value >= 1 })

        // Create a batch with multiple requests
        let batchJSON = """
            [
                {"jsonrpc":"2.0","id":1,"method":"ping","params":{}},
                {"jsonrpc":"2.0","id":2,"method":"ping","params":{}}
            ]
            """
        let batchData = batchJSON.data(using: .utf8)!
        try await clientTransport.send(batchData)

        // Get responses
        let responses = try await receiveTask.value
        #expect(responses.count == 2)

        // Verify the batch response (second response)
        if responses.count >= 2 {
            let batchResponse = responses[1]

            // Should be an array
            #expect(batchResponse.hasPrefix("["))
            #expect(batchResponse.hasSuffix("]"))

            // Should contain both request IDs
            #expect(batchResponse.contains("\"id\":1"))
            #expect(batchResponse.contains("\"id\":2"))
        }

        await server.stop()
        await clientTransport.disconnect()
        await serverTransport.disconnect()
    }

    @Test("Server capability flags default to false, omit false on the wire, and reject non-booleans")
    func testServerCapabilityFlagCodec() throws {
        let decoder = JSONDecoder()

        let emptyTools = try decoder.decode(Server.Capabilities.Tools.self, from: Data("{}".utf8))
        #expect(emptyTools.listChanged == false)
        let emptyPrompts = try decoder.decode(Server.Capabilities.Prompts.self, from: Data("{}".utf8))
        #expect(emptyPrompts.listChanged == false)
        let emptyResources = try decoder.decode(Server.Capabilities.Resources.self, from: Data("{}".utf8))
        #expect(emptyResources.subscribe == false)
        #expect(emptyResources.listChanged == false)

        let trueTools = try decoder.decode(
            Server.Capabilities.Tools.self, from: Data(#"{"listChanged":true}"#.utf8))
        #expect(trueTools.listChanged == true)
        let truePrompts = try decoder.decode(
            Server.Capabilities.Prompts.self, from: Data(#"{"listChanged":true}"#.utf8))
        #expect(truePrompts.listChanged == true)
        let trueResources = try decoder.decode(
            Server.Capabilities.Resources.self, from: Data(#"{"subscribe":true,"listChanged":true}"#.utf8))
        #expect(trueResources.subscribe == true)
        #expect(trueResources.listChanged == true)
        let subscribeOnly = try decoder.decode(
            Server.Capabilities.Resources.self, from: Data(#"{"subscribe":true}"#.utf8))
        #expect(subscribeOnly.subscribe == true)
        #expect(subscribeOnly.listChanged == false)
        let listChangedOnly = try decoder.decode(
            Server.Capabilities.Resources.self, from: Data(#"{"listChanged":true}"#.utf8))
        #expect(listChangedOnly.subscribe == false)
        #expect(listChangedOnly.listChanged == true)

        for json in [#"{"listChanged":false}"#, #"{"listChanged":null}"#] {
            let tools = try decoder.decode(Server.Capabilities.Tools.self, from: Data(json.utf8))
            #expect(tools.listChanged == false)
            let prompts = try decoder.decode(Server.Capabilities.Prompts.self, from: Data(json.utf8))
            #expect(prompts.listChanged == false)
            let resources = try decoder.decode(Server.Capabilities.Resources.self, from: Data(json.utf8))
            #expect(resources.listChanged == false)
            #expect(resources.subscribe == false)
        }
        for json in [#"{"subscribe":false}"#, #"{"subscribe":null}"#] {
            let resources = try decoder.decode(Server.Capabilities.Resources.self, from: Data(json.utf8))
            #expect(resources.subscribe == false)
            #expect(resources.listChanged == false)
        }

        for bad in [#"{"listChanged":"yes"}"#, #"{"listChanged":1}"#] {
            #expect(throws: DecodingError.self) {
                try decoder.decode(Server.Capabilities.Tools.self, from: Data(bad.utf8))
            }
            #expect(throws: DecodingError.self) {
                try decoder.decode(Server.Capabilities.Prompts.self, from: Data(bad.utf8))
            }
            #expect(throws: DecodingError.self) {
                try decoder.decode(Server.Capabilities.Resources.self, from: Data(bad.utf8))
            }
        }
        for bad in [#"{"subscribe":"yes"}"#, #"{"subscribe":1}"#] {
            #expect(throws: DecodingError.self) {
                try decoder.decode(Server.Capabilities.Resources.self, from: Data(bad.utf8))
            }
        }

        #expect(try wireString(Server.Capabilities.Tools()) == "{}")
        #expect(try wireString(Server.Capabilities.Tools(listChanged: false)) == "{}")
        #expect(try wireString(Server.Capabilities.Tools(listChanged: true)) == #"{"listChanged":true}"#)

        #expect(try wireString(Server.Capabilities.Prompts()) == "{}")
        #expect(try wireString(Server.Capabilities.Prompts(listChanged: false)) == "{}")
        #expect(try wireString(Server.Capabilities.Prompts(listChanged: true)) == #"{"listChanged":true}"#)

        #expect(try wireString(Server.Capabilities.Resources()) == "{}")
        #expect(try wireString(Server.Capabilities.Resources(subscribe: false, listChanged: false)) == "{}")
        #expect(try wireString(Server.Capabilities.Resources(subscribe: true)) == #"{"subscribe":true}"#)
        #expect(try wireString(Server.Capabilities.Resources(listChanged: true)) == #"{"listChanged":true}"#)
        #expect(
            try wireString(Server.Capabilities.Resources(subscribe: true, listChanged: true))
                == #"{"listChanged":true,"subscribe":true}"#)
    }
}

@Suite("Server default handlers")
struct ServerDefaultHandlerTests {
    @Test("a stopped server and client are released")
    func released() async throws {
        weak var weakServer: Server?
        weak var weakClient: Client?
        do {
            let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(logging: .init(), tools: .init()))
            await server.setHandler(for: ListTools.self) { _, _ in .init(tools: []) }
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            try await server.start(transport: serverTransport)
            let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
            try await client.connect(transport: clientTransport)
            _ = try await client.listTools()
            await client.disconnect()
            await server.stop()
            weakServer = server
            weakClient = client
        }
        // The receive loops end shortly after the transports close.
        let deadline = ContinuousClock.now + .seconds(30)
        while weakServer != nil || weakClient != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(weakServer == nil)
        #expect(weakClient == nil)
    }

    @Test("start keeps a handler registered before it")
    func startKeepsHandlers() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let pinged = AsyncStream<Void>.makeStream()
        await server.setHandler(for: Ping.self) { _, _ in
            pinged.continuation.yield()
            return Empty()
        }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await client.connect(transport: clientTransport)
        try await client.ping()
        // The handler ran before the response: without it, next() returns nil.
        pinged.continuation.finish()
        var iterator = pinged.stream.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        await client.disconnect()
        await server.stop()
    }

    @Test("logging/setLevel filters log messages on a handshake connection")
    @available(*, deprecated, message: "Tests the deprecated logging API (SEP-2577)")
    func setLevelFilters() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(logging: .init(), tools: .init()))
        await server.setHandler(for: CallTool.self) { _, context in
            try await context.log(level: .debug, data: "hidden")
            try await context.log(level: .warning, data: "shown")
            return .init(content: [])
        }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        let received = AsyncStream<String>.makeStream()
        await client.addNotificationHandler(for: LogMessageNotification.self) { message in
            received.continuation.yield(message.params.data.stringValue ?? "")
        }
        try await client.connect(transport: clientTransport)
        try await client.setLoggingLevel(.info)
        _ = try await client.callTool(name: "log")
        var iterator = received.stream.makeAsyncIterator()
        #expect(await iterator.next() == "shown")
        await client.disconnect()
        await server.stop()
    }

    // "Kelvin" and "\u{212A}elvin" (KELVIN SIGN): equal as Swift strings,
    // different method names on the wire.
    private enum KelvinRun: MCP.Method {
        static let name = "Kelvin/run"
    }

    private enum KelvinSignRun: MCP.Method {
        static let name = "\u{212A}elvin/run"
    }

    private struct KelvinNote: MCP.Notification {
        static let name = "notifications/Kelvin"
        struct Parameters: Hashable, Codable, Sendable { let tag: String }
    }

    private struct KelvinSignNote: MCP.Notification {
        static let name = "notifications/\u{212A}elvin"
        typealias Parameters = KelvinNote.Parameters
    }

    @Test("A handler answers only its method's exact name, not a canonically equivalent one")
    func handlersMatchMethodNamesExactly() async throws {
        #expect(KelvinRun.name == KelvinSignRun.name, "the names must be canonically equivalent")
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: KelvinRun.self) { _, _ in Empty() }
        let notes = AsyncStream<String>.makeStream()
        await server.addNotificationHandler(for: KelvinNote.self) { message in notes.continuation.yield(message.params.tag) }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await client.connect(transport: clientTransport)

        _ = try await client.send(KelvinRun.request(.init())).value
        do {
            _ = try await client.send(KelvinSignRun.request(.init())).value
            Issue.record("A canonically equivalent method name reached the handler")
        } catch {
            #expect((error as? MCPError)?.code == -32601, "\(error)")
        }

        // Notifications are handled in order, so the first one the handler
        // sees tells whether the other name reached it.
        try await client.notify(KelvinSignNote.message(.init(tag: "equivalent")))
        try await client.notify(KelvinNote.message(.init(tag: "exact")))
        var iterator = notes.stream.makeAsyncIterator()
        #expect(await iterator.next() == "exact")
        await client.disconnect()
        await server.stop()
    }
}

@Suite("Server lifecycle")
struct ServerLifecycleTests {
    @Test("restarting a server keeps one notifications/cancelled handler")
    func oneCancellationHandler() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let log = LogCollector()
        for round in 0..<3 {
            let (clientTransport, serverTransport) = InMemoryTransport.makePair(
                logger: Logger(label: "mcp.test.lifecycle") { _ in log })
            let peer = RawPeer(clientTransport)
            try await peer.start()
            try await server.start(transport: serverTransport)
            if round == 2 {
                try await peer.send(
                    #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"gone"}}"#)
                try await peer.sync("after")
            }
            await server.stop()
            await peer.stop()
        }
        #expect(log.count(of: "Received cancellation notification") == 1)
    }

    @Test("stop cancels the handlers still running")
    func stopCancelsHandlers() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let (started, startedSink) = AsyncStream<Void>.makeStream()
        let (ended, endedSink) = AsyncStream<Bool>.makeStream()
        await server.setHandler(for: CallTool.self) { _, _ in
            startedSink.yield()
            do {
                try await Task.sleep(for: .seconds(30))
                endedSink.yield(false)
            } catch {
                endedSink.yield(Task.isCancelled)
            }
            return .init(content: [])
        }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let peer = RawPeer(clientTransport)
        try await peer.start()
        try await server.start(transport: serverTransport)
        try await peer.send(
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"slow","arguments":{}}}"#)
        for await _ in started { break }
        await server.stop()
        let result = await outcome(within: .seconds(1)) { () -> Bool in
            for await cancelled in ended { return cancelled }
            return false
        }
        guard case .returned(let cancelled) = result else {
            Issue.record("the handler was still running 1 s after stop()")
            return
        }
        #expect(cancelled)
        await peer.stop()
    }

    @Test("a restarted server serves a new handshake client")
    func restartServesNewHandshake() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let (contexts, sink) = AsyncStream<Server.HandlerContext>.makeStream()
        await server.setHandler(for: ListTools.self) { _, context in
            sink.yield(context)
            return .init(tools: [])
        }
        var seen = contexts.makeAsyncIterator()
        let first = Client(
            info: .init(name: "first", version: "1"), capabilities: .init(sampling: .init()), configuration: .handshake)
        let second = Client(
            info: .init(name: "second", version: "2"), capabilities: .init(roots: .init(listChanged: true)),
            configuration: .handshake)
        for client in [first, second] {
            let isSecond = client === second
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            try await server.start(transport: serverTransport)
            // Before the fix the second `initialize` got -32600 "Server is
            // already initialized".
            let connection = try await client.connect(transport: clientTransport)
            #expect(!connection.isStateless)
            _ = try await client.listTools()
            let context = try #require(await seen.next())
            #expect(context.clientInfo?.name == (isSecond ? "second" : "first"))
            #expect((context.clientCapabilities?.roots != nil) == isSecond)
            #expect((context.clientCapabilities?.sampling != nil) == !isSecond)
            #expect(context.protocolVersion == connection.protocolVersion)
            await client.disconnect()
            await server.stop()
        }
    }

    @Test("a request received before stop() is not answered on the next connection")
    func staleRequestNotAnsweredAfterRestart() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, _ in
            .init(content: [.text(params.name)])
        }
        let first = ContextGatedTransport()
        try await server.start(transport: first)
        await first.deliver(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"old"}}"#)
        // The request waits for its HTTP context while the server restarts.
        try await first.waitUntilContextIsHeld()
        await server.stop()

        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let peer = RawPeer(clientTransport)
        try await peer.start()
        try await server.start(transport: serverTransport)
        // The same id on the next connection: before the fix its entry in
        // `startingRequests` replaced the one `stop()` marked cancelled.
        try await peer.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"new"}}"#)
        let answer = await peer.first { $0.objectValue?["id"] == 1 }
        #expect(answer?.objectValue?["result"]?.objectValue?["content"] == [["type": "text", "text": "new"]])

        await first.releaseContext()
        try await peer.sync("after")
        let late = await peer.first(within: .milliseconds(300)) {
            $0.objectValue?["id"] == 1 && $0 != answer
        }
        #expect(late == nil, "the request of the stopped connection was answered on the next one")
        #expect(await first.sentCount == 0)
        await server.stop()
        await peer.stop()
    }

    @Test("a batch finished while stop() disconnects is not sent")
    func staleBatchNotSent() async throws {
        let server = Server(
            info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()), configuration: .strict)
        let (started, startedSink) = AsyncStream<Void>.makeStream()
        await server.setHandler(for: CallTool.self) { params, _ in
            if params.name == "slow" {
                startedSink.yield()
                try await Task.sleep(for: .seconds(30))
            }
            return .init(content: [])
        }
        let transport = EndableTransport(mode: .shared)
        try await server.start(transport: transport)
        await transport.deliverFromServer(
            Data(
                #"{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"raw","version":"1"}}}"#
                    .utf8))
        try await transport.waitUntilSentResponse(to: "init")
        // The second call is handled after `stop()` reset `isInitialized`:
        // before the fix the strict check refused it, on the transport that
        // was disconnecting.
        await transport.deliverFromServer(
            Data(
                #"[{"jsonrpc":"2.0","id":"slow","method":"tools/call","params":{"name":"slow"}},{"jsonrpc":"2.0","id":"late","method":"tools/call","params":{"name":"x"}}]"#
                    .utf8))
        for await _ in started { break }

        await transport.holdNextDisconnect()
        let stopping = Task { await server.stop() }
        try await transport.waitUntilDisconnectIsHeld()
        let deadline = ContinuousClock.now + .milliseconds(300)
        while await transport.sentBatchCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await transport.sentBatchCount == 0)
        await transport.releaseHeldDisconnect()
        await stopping.value
    }

    @Test("a request to the client sent while stop() disconnects fails")
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func requestDuringStopFails() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let transport = EndableTransport(mode: .shared)
        try await server.start(transport: transport)
        await transport.holdNextDisconnect()
        let stopping = Task { await server.stop() }
        try await transport.waitUntilDisconnectIsHeld()

        // Before the fix it was sent on the disconnecting transport, and no
        // one resumed it.
        let result = await outcome(within: .seconds(2)) {
            try await server.requestSampling(messages: [.user("hi")], maxTokens: 1)
        }
        #expect(!result.didTimeOut)
        #expect(result.mcpError != nil)
        #expect(await !transport.sentMethods.contains(CreateSamplingMessage.name))
        await transport.releaseHeldDisconnect()
        await stopping.value
    }

    @Test("Starting an already started server throws alreadyConnected")
    func startTwiceThrowsAlreadyConnected() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let first = EndableTransport(mode: .shared)
        let second = EndableTransport(mode: .shared)
        try await server.start(transport: first)
        await #expect(throws: MCPError.alreadyConnected) {
            try await server.start(transport: second)
        }
        await server.stop()
    }

    @Test("Calling notify before start throws notConnected")
    func notifyBeforeStartThrowsNotConnected() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        await #expect(throws: MCPError.notConnected) {
            try await server.notify(ToolListChangedNotification.message())
        }
    }

    @Test("stop() while starting or connected fails waiters with connectionClosed")
    func stopFailsStartingAndPendingRequestsWithConnectionClosed() async throws {
        let server = Server(info: .init(name: "s", version: "1"))

        let first = EndableTransport(mode: .shared)
        await first.holdNextConnect()
        let starting = Task { try await server.start(transport: first) }
        #expect(await eventually { await first.isConnectHeld })
        let stoppingStart = Task { await server.stop() }
        #expect(await eventually { await first.disconnectCount == 1 })
        await first.releaseHeldConnect()
        await #expect(throws: MCPError.connectionClosed) {
            try await starting.value
        }
        await stoppingStart.value

        let second = EndableTransport(mode: .shared)
        try await server.start(transport: second)
        let ping = try await server.send(Ping.request())
        try await second.waitUntilSent(Ping.name)
        await server.stop()
        let pingOutcome = await outcome(within: .seconds(10)) { _ = try await ping.value }
        #expect(pingOutcome.mcpError == .connectionClosed, "Got \(pingOutcome)")
    }
}

/// A transport that delivers the messages a test gives it, counts what the
/// server sends, and holds every `httpRequest(for:)` call until the
/// test releases it.
private actor ContextGatedTransport: Transport {
    nonisolated let logger = Logger(label: "mcp.test.context-gated") { _ in SwiftLogNoOpLogHandler() }
    private let stream: AsyncThrowingStream<Data, Swift.Error>
    private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private var heldContext: CheckedContinuation<Void, Never>?
    private(set) var sentCount = 0

    init() {
        (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
    }

    func connect() async throws {}
    func disconnect() async { continuation.finish() }
    func send(_ data: Data, options: TransportSendOptions) async throws { sentCount += 1 }
    func receive() -> AsyncThrowingStream<Data, Swift.Error> { stream }

    func deliver(_ json: String) {
        continuation.yield(Data(json.utf8))
    }

    func httpRequest(for id: ID) async -> HTTPRequest? {
        await withCheckedContinuation { heldContext = $0 }
        return nil
    }

    func waitUntilContextIsHeld(timeout: Duration = .seconds(30)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while heldContext == nil {
            guard ContinuousClock.now < deadline else {
                throw MCPError.internalError("httpRequest(for:) was never called")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func releaseContext() {
        heldContext?.resume()
        heldContext = nil
    }
}

@Suite("Server completion")
struct ServerCompletionTests {
    /// The `Errno` in the ``MCPError/transportError(_:)`` a wait threw.
    private static func transportErrno(_ outcome: Outcome<Void>) -> Errno? {
        guard case .transportError(let error) = outcome.mcpError else { return nil }
        return error as? Errno
    }

    /// Whether a wait returned, rather than throwing or timing out.
    private static func returned(_ outcome: Outcome<Void>) -> Bool {
        if case .returned = outcome { return true }
        return false
    }

    @Test("A failed stdio read makes waitUntilFinished throw transportError with the errno")
    func failedStdioReadThrows() async throws {
        // A read from a directory fails with EISDIR on Darwin and Linux.
        let input = try FileDescriptor.open(FileManager.default.temporaryDirectory.path, .readOnly)
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? reader.close()
            try? output.close()
        }
        let server = Server(info: .init(name: "s", version: "1"))
        try await server.start(transport: StdioTransport(input: input, output: output, logger: nil))

        let outcome = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        // Before the change the wait returned as if standard input had ended.
        #expect(Self.transportErrno(outcome) == .isDirectory, "Got \(outcome)")
        await server.stop()
    }

    @Test("The end of standard input makes waitUntilFinished return")
    func endOfInputReturns() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? reader.close()
            try? output.close()
        }
        let server = Server(info: .init(name: "s", version: "1"))
        try await server.start(transport: StdioTransport(input: input, output: output, logger: nil))

        try writer.close()
        let outcome = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.returned(outcome), "Got \(outcome)")
        await server.stop()
    }

    @Test("stop() makes a waiter return, though the stream never ends, and so does a later call")
    func stopReturns() async throws {
        let transport = EndableTransport(mode: .shared, finishesStreamOnDisconnect: false)
        let server = Server(info: .init(name: "s", version: "1"))
        try await server.start(transport: transport)
        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })

        await server.stop()
        let result = await outcome(within: .seconds(30)) { try await waiting.value }
        #expect(Self.returned(result), "Got \(result)")
        let later = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.returned(later), "Got \(later)")
    }

    @Test("stop() over an InMemoryTransport makes a waiter return")
    func stopOverInMemoryReturns() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "s", version: "1"))
        try await server.start(transport: serverTransport)
        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })

        await server.stop()
        let outcome = await outcome(within: .seconds(30)) { try await waiting.value }
        #expect(Self.returned(outcome), "Got \(outcome)")
        await clientTransport.disconnect()
    }

    @Test("An InMemoryTransport's peer disconnecting makes waitUntilFinished return")
    func inMemoryPeerDisconnectReturns() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "s", version: "1"))
        try await server.start(transport: serverTransport)

        // The server's stream finishes with connectionClosed: the peer closed the connection.
        await clientTransport.disconnect()
        let result = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.returned(result), "Got \(result)")
        await server.stop()
    }

    @Test("A stream that throws connectionClosed makes waitUntilFinished return, for every waiter")
    func connectionClosedReturns() async throws {
        let transport = EndableTransport(mode: .shared)
        let server = Server(info: .init(name: "s", version: "1"))
        try await server.start(transport: transport)
        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })

        await transport.finishStream(throwing: MCPError.connectionClosed)
        let result = await outcome(within: .seconds(30)) { try await waiting.value }
        #expect(Self.returned(result), "Got \(result)")
        let later = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.returned(later), "Got \(later)")
        await server.stop()
    }

    @Test("A stream that throws another transport error makes waitUntilFinished throw it")
    func otherTransportErrorThrows() async throws {
        let transport = EndableTransport(mode: .shared)
        let server = Server(info: .init(name: "s", version: "1"))
        try await server.start(transport: transport)

        await transport.finishStream(throwing: MCPError.transportError(Errno.connectionReset))
        let result = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.transportErrno(result) == .connectionReset, "Got \(result)")
        await server.stop()
    }

    @Test("Every waiter gets the stream's error, and later calls throw it at once, also after stop()")
    func everyWaiterGetsTheError() async throws {
        let transport = EndableTransport(mode: .shared)
        let server = Server(info: .init(name: "s", version: "1"))
        try await server.start(transport: transport)
        let first = Task { try await server.waitUntilFinished() }
        let second = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 2 })

        await transport.finishStream(throwing: MCPError.internalError("boom"))
        for waiter in [first, second] {
            let outcome = await outcome(within: .seconds(30)) { try await waiter.value }
            #expect(outcome.mcpError == .internalError("boom"), "Got \(outcome)")
        }
        let later = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(later.mcpError == .internalError("boom"), "Got \(later)")

        await server.stop()
        let afterStop = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(afterStop.mcpError == .internalError("boom"), "Got \(afterStop)")
    }

    @Test("A cancelled waiter keeps waiting until the loop ends, and gets the loop's outcome")
    func cancelledWaiterKeepsWaiting() async throws {
        let transport = EndableTransport(mode: .shared)
        let server = Server(info: .init(name: "s", version: "1"))
        try await server.start(transport: transport)
        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })
        // A caller already cancelled when it calls waits too.
        let cancelledFirst = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await server.waitUntilFinished()
        }
        #expect(await eventually { await server.completionWaiterCount == 2 })

        waiting.cancel()
        // Before the change the cancelled waiter threw CancellationError at once.
        let early = await outcome(within: .milliseconds(250)) { try await waiting.value }
        #expect(early.didTimeOut, "Got \(early)")
        #expect(await server.completionWaiterCount == 2)

        await transport.finishStream(throwing: MCPError.internalError("later"))
        for waiter in [waiting, cancelledFirst] {
            let result = await outcome(within: .seconds(30)) { try await waiter.value }
            #expect(result.mcpError == .internalError("later"), "Got \(result)")
        }
        await server.stop()
    }

    @Test("The documented run pattern, cancelled, returns only once stop() has ended the listen streams and disconnected")
    func cancelledRunPatternWaitsForStop() async throws {
        let server = Server(
            info: .init(name: "s", version: "1"), capabilities: .init(tools: .init(listChanged: true)))
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: .automatic))
        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
        try await client.connect(transport: clientTransport)
        #expect(await eventually { await server.openSubscriptionCount == 1 })

        let running = Task {
            try await withTaskCancellationHandler {
                try await server.waitUntilFinished()
            } onCancel: {
                Task { await server.stop() }
            }
        }
        #expect(await eventually { await server.completionWaiterCount == 1 })
        running.cancel()
        let result = await outcome(within: .seconds(30)) { try await running.value }
        #expect(Self.returned(result), "Got \(result)")

        // The server is stopped by then: its listen stream ended and its transport is
        // disconnected, so the peer's sends fail. Before the change the wait returned
        // before stop() had disconnected.
        #expect(await server.openSubscriptionCount == 0)
        await #expect(throws: MCPError.connectionClosed) {
            try await clientTransport.send(Data("{}".utf8))
        }
        await client.disconnect()
    }

    @Test("A stop() during another waits for it; the waiter returns only once the transport is disconnected")
    func concurrentStopsWaitForDisconnect() async throws {
        let transport = EndableTransport(mode: .shared)
        let server = Server(info: .init(name: "s", version: "1"))
        try await server.start(transport: transport)
        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })

        // The first stop() waits in disconnect() until the gate opens.
        await transport.holdNextDisconnect()
        let firstDone = Flag()
        let secondDone = Flag()
        let first = Task {
            await server.stop()
            await firstDone.set()
        }
        #expect(await eventually { await transport.disconnectCount == 1 })
        let second = Task {
            await server.stop()
            await secondDone.set()
        }
        #expect(await eventually { await server.stopWaiterCount == 1 })

        // Before the change the second stop() found no connection and released the waiter
        // while the first one was still disconnecting.
        #expect(await server.completionWaiterCount == 1)
        #expect(await !firstDone.isSet)
        #expect(await !secondDone.isSet)

        await transport.releaseHeldDisconnect()
        let result = await outcome(within: .seconds(30)) { try await waiting.value }
        #expect(Self.returned(result), "Got \(result)")
        await first.value
        await second.value
        #expect(await server.stopWaiterCount == 0)

        // stop() stays idempotent: a later one has nothing to disconnect.
        await server.stop()
        #expect(await transport.disconnectCount == 1)
    }

    @Test("A wait begun while a restart connects throws start()'s error when connect() fails")
    func waitDuringFailedStartThrowsItsError() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let first = EndableTransport(mode: .shared)
        try await server.start(transport: first)
        await first.finishStream()
        let ended = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.returned(ended), "Got \(ended)")

        let second = EndableTransport(mode: .shared)
        await second.holdNextConnect()
        let starting = Task { try await server.start(transport: second) }
        #expect(await eventually { await second.isConnectHeld })
        // Before the change the wait returned at once with the previous run's outcome.
        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })

        await second.releaseHeldConnect(throwing: MCPError.internalError("refused"))
        let started = await outcome(within: .seconds(30)) { try await starting.value }
        #expect(started.mcpError == .internalError("refused"), "Got \(started)")
        let result = await outcome(within: .seconds(30)) { try await waiting.value }
        #expect(result.mcpError == .internalError("refused"), "Got \(result)")
        await server.stop()
    }

    @Test("A wait begun while a restart connects gets the new loop's outcome, not the previous error")
    func waitDuringStartGetsTheNewLoopsOutcome() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let first = EndableTransport(mode: .shared)
        try await server.start(transport: first)
        await first.finishStream(throwing: MCPError.internalError("old"))
        let failed = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(failed.mcpError == .internalError("old"), "Got \(failed)")
        await server.stop()

        let second = EndableTransport(mode: .shared)
        await second.holdNextConnect()
        let starting = Task { try await server.start(transport: second) }
        #expect(await eventually { await second.isConnectHeld })
        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })

        await second.releaseHeldConnect()
        let started = await outcome(within: .seconds(30)) { try await starting.value }
        #expect(Self.returned(started), "Got \(started)")
        #expect(await server.completionWaiterCount == 1)
        await second.finishStream()
        let result = await outcome(within: .seconds(30)) { try await waiting.value }
        #expect(Self.returned(result), "Got \(result)")
        await server.stop()
    }

    @Test("After a failed start(), a wait throws its error, not the previous run's, until the next start()")
    func waitAfterFailedStartThrowsItsError() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let first = EndableTransport(mode: .shared)
        try await server.start(transport: first)
        await first.finishStream(throwing: MCPError.internalError("old"))
        let failed = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(failed.mcpError == .internalError("old"), "Got \(failed)")
        await server.stop()

        let second = EndableTransport(mode: .shared)
        await second.holdNextConnect()
        let starting = Task { try await server.start(transport: second) }
        #expect(await eventually { await second.isConnectHeld })
        await second.releaseHeldConnect(throwing: MCPError.internalError("refused"))
        let started = await outcome(within: .seconds(30)) { try await starting.value }
        #expect(started.mcpError == .internalError("refused"), "Got \(started)")

        for _ in 0..<2 {
            let result = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
            #expect(result.mcpError == .internalError("refused"), "Got \(result)")
        }

        // The next start() begins a new run.
        let third = EndableTransport(mode: .shared)
        try await server.start(transport: third)
        await third.finishStream()
        let next = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.returned(next), "Got \(next)")
        await server.stop()
    }

    @Test("A stop() while start() connects ends the run normally once disconnected; start() throws")
    func stopDuringStartEndsTheRunNormally() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let transport = EndableTransport(mode: .shared)
        await transport.holdNextConnect()
        let starting = Task { try await server.start(transport: transport) }
        #expect(await eventually { await transport.isConnectHeld })
        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })

        // stop() waits in disconnect() while connect() is still pending.
        await transport.holdNextDisconnect()
        let stopping = Task { await server.stop() }
        #expect(await eventually { await transport.disconnectCount == 1 })

        // connect() succeeds after the stop: start() throws and runs no loop. The waiter
        // still waits for the stop() to finish disconnecting.
        await transport.releaseHeldConnect()
        let started = await outcome(within: .seconds(30)) { try await starting.value }
        #expect(started.mcpError == .connectionClosed, "Got \(started)")
        #expect(await server.completionWaiterCount == 1)
        #expect(await transport.receiveCallCount == 0)

        await transport.releaseHeldDisconnect()
        let result = await outcome(within: .seconds(30)) { try await waiting.value }
        #expect(Self.returned(result), "Got \(result)")
        await stopping.value
        let later = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.returned(later), "Got \(later)")
    }

    @Test("A start() during a stop() waits for it: the stopped run's waiter returns once disconnected")
    func startDuringStopWaitsForIt() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let first = EndableTransport(mode: .shared, finishesStreamOnDisconnect: false)
        try await server.start(transport: first)
        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })

        await first.holdNextDisconnect()
        let stopping = Task { await server.stop() }
        #expect(await eventually { await first.disconnectCount == 1 })
        let second = EndableTransport(mode: .shared)
        let starting = Task { try await server.start(transport: second) }
        // Before the change the restart began a new run, and the stopped run's waiter
        // waited for that one instead of returning.
        #expect(await eventually { await server.stopWaiterCount == 1 })
        #expect(await server.completionWaiterCount == 1)

        await first.releaseHeldDisconnect()
        let result = await outcome(within: .seconds(30)) { try await waiting.value }
        #expect(Self.returned(result), "Got \(result)")
        await stopping.value
        let started = await outcome(within: .seconds(30)) { try await starting.value }
        #expect(Self.returned(started), "Got \(started)")

        // The new run is waited for: it ends when its stream ends.
        let next = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })
        await second.finishStream()
        let nextResult = await outcome(within: .seconds(30)) { try await next.value }
        #expect(Self.returned(nextResult), "Got \(nextResult)")
        await server.stop()
    }

    /// A `subscriptions/listen` request at 2026-07-28, with id `listen-1`.
    private static let listenRequest = Data(
        #"{"jsonrpc":"2.0","id":"listen-1","method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
            .utf8)

    @Test("A stop() while start() connects ends the run normally when connect() fails")
    func stopDuringFailedStartEndsTheRunNormally() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let transport = EndableTransport(mode: .shared)
        await transport.holdNextConnect()
        let starting = Task { try await server.start(transport: transport) }
        #expect(await eventually { await transport.isConnectHeld })
        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })

        await transport.holdNextDisconnect()
        let stopping = Task { await server.stop() }
        #expect(await eventually { await transport.disconnectCount == 1 })

        await transport.releaseHeldConnect(throwing: MCPError.internalError("refused"))
        let started = await outcome(within: .seconds(30)) { try await starting.value }
        #expect(started.mcpError == .internalError("refused"), "Got \(started)")
        // Waiter still waits for stop() to finish disconnecting, and returns normally.
        #expect(await server.completionWaiterCount == 1)

        await transport.releaseHeldDisconnect()
        let result = await outcome(within: .seconds(30)) { try await waiting.value }
        #expect(Self.returned(result), "Got \(result)")
        await stopping.value
        let later = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.returned(later), "Got \(later)")
    }

    @Test("A stop() while prepare() is suspended skips connect() and ends the run normally")
    func stopDuringPrepareSkipsConnect() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let transport = EndableTransport(mode: .shared)
        let enteredPrepare = Flag()
        let (releasePrepareStream, releasePrepare) = AsyncStream<Void>.makeStream()
        await transport.setOnPrepare {
            await enteredPrepare.set()
            for await _ in releasePrepareStream { break }
        }

        let starting = Task { try await server.start(transport: transport) }
        #expect(await eventually { await enteredPrepare.isSet })
        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })

        await server.stop()
        #expect(await transport.disconnectCount == 1)
        let waited = await outcome(within: .seconds(30)) { try await waiting.value }
        #expect(Self.returned(waited), "Got \(waited)")

        releasePrepare.yield()
        releasePrepare.finish()
        let started = await outcome(within: .seconds(30)) { try await starting.value }
        #expect(started.mcpError == .connectionClosed, "Got \(started)")
        #expect(await transport.connectCallCount == 0)
        #expect(await transport.receiveCallCount == 0)
    }

    @Test("Restarting after a natural stream end tears down the previous connection before starting the next")
    func restartAfterNaturalStreamEndTearsDownPreviousConnection() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init(listChanged: true)))
        let handlerEntered = Flag()
        let handlerCancelled = Flag()
        let (releaseHandlerStream, releaseHandler) = AsyncStream<Void>.makeStream()
        await server.setHandler(for: ListTools.self) { _, _ in
            await handlerEntered.set()
            await withTaskCancellationHandler {
                for await _ in releaseHandlerStream { break }
            } onCancel: {
                Task { await handlerCancelled.set() }
            }
            return .init(tools: [])
        }

        let first = EndableTransport(mode: .shared)
        try await server.start(transport: first)

        // Start an unanswered server-to-client request, an open 2026-07-28 listen stream
        // (which also sets servedStatelessRequest), and an in-flight request handler on run 1.
        let outgoingPing = try await server.send(Ping.request())
        try await first.waitUntilSent(Ping.name)
        await first.deliverFromServer(Self.listenRequest)
        #expect(await eventually { await server.openSubscriptionCount == 1 })
        #expect(await eventually { await first.sentMethods.contains(SubscriptionsAcknowledgedNotification.name) })
        let listToolsRequest = Data(
            #"{"jsonrpc":"2.0","id":"req-1","method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
                .utf8)
        await first.deliverFromServer(listToolsRequest)
        #expect(await eventually { await handlerEntered.isSet })

        // End run 1's stream naturally without calling stop().
        await first.finishStream()
        let ended = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.returned(ended), "Got \(ended)")

        // Restart on a new transport without calling stop().
        let second = EndableTransport(mode: .shared)
        try await server.start(transport: second)

        // Run 1's listen stream closed on first (not second), first was disconnected,
        // old handler was cancelled, and old outgoing request failed.
        #expect(await server.openSubscriptionCount == 0)
        #expect(await first.sentResponseIDs.contains("listen-1"))
        #expect(await first.disconnectCount == 1)
        #expect(await eventually { await handlerCancelled.isSet })
        let pingOutcome = await outcome(within: .seconds(30)) { _ = try await outgoingPing.value }
        #expect(pingOutcome.mcpError == .connectionClosed, "Got \(pingOutcome)")

        // servedStatelessRequest was reset, so run 2 can send server-to-client requests again.
        let secondOutgoingPing = try await server.send(Ping.request())
        try await second.waitUntilSent(Ping.name)

        // Even after releasing the old handler, its response must not be sent on second.
        releaseHandler.yield()
        releaseHandler.finish()
        let secondPing = Data(#"{"jsonrpc":"2.0","id":"ping-2","method":"ping"}"#.utf8)
        await second.deliverFromServer(secondPing)
        try await second.waitUntilSentResponse(to: "ping-2")
        #expect(await second.sentResponseIDs == ["ping-2"])

        await server.stop()
        _ = await outcome(within: .seconds(5)) { _ = try await secondOutgoingPing.value }
    }

    @Test("Restarting after a natural stream end resets handshake state for strict mode")
    func restartAfterNaturalStreamEndResetsHandshakeState() async throws {
        let server = Server(
            info: .init(name: "s", version: "1"),
            capabilities: .init(tools: .init()),
            configuration: .strict
        )
        await server.setHandler(for: ListTools.self) { _, _ in .init(tools: []) }

        // Run 1: complete a handshake over InMemoryTransport, then close the client end.
        let (clientTransport1, serverTransport1) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport1)
        let client1 = Client(info: .init(name: "c1", version: "1"), configuration: .handshake)
        _ = try await client1.connect(transport: clientTransport1)
        _ = try await client1.listTools()
        await client1.disconnect()
        let ended = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.returned(ended), "Got \(ended)")

        // Run 2: restart without calling stop(). A handshake request before `initialize`
        // must be rejected rather than reusing run 1's initialized state.
        let (clientTransport2, serverTransport2) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport2)
        try await clientTransport2.connect()
        let responses = await clientTransport2.receive()
        var iterator = responses.makeAsyncIterator()
        try await clientTransport2.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8))
        let replyData = try #require(try await iterator.next())
        let reply = try JSONDecoder().decode(AnyResponse.self, from: replyData)
        guard case .failure(let error) = reply.result else {
            Issue.record("Expected strict-mode uninitialized error after restart, got \(reply)")
            await clientTransport2.disconnect()
            await server.stop()
            return
        }
        #expect(error.code == .invalidRequest)

        await clientTransport2.disconnect()
        await server.stop()
    }

    @Test("Concurrent start() and stop() queue behind teardown during a restart after natural stream end")
    func concurrentCallsQueueBehindRestartTeardown() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let first = EndableTransport(mode: .shared)
        try await server.start(transport: first)
        await first.finishStream()
        let ended = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.returned(ended), "Got \(ended)")

        await first.holdNextDisconnect()
        let second = EndableTransport(mode: .shared)
        await second.holdNextConnect()
        let startSecond = Task { try await server.start(transport: second) }
        #expect(await eventually { await first.disconnectCount == 1 })
        #expect(await second.connectCallCount == 0)

        let third = EndableTransport(mode: .shared)
        let startThird = Task { try await server.start(transport: third) }
        #expect(await eventually { await server.stopWaiterCount == 1 })
        let stopping = Task { await server.stop() }
        #expect(await eventually { await server.stopWaiterCount == 2 })

        await first.releaseHeldDisconnect()
        let thirdOutcome = await outcome(within: .seconds(30)) { try await startThird.value }
        #expect(thirdOutcome.mcpError == .alreadyConnected, "Got \(thirdOutcome)")
        #expect(await eventually { await second.disconnectCount >= 1 })

        await second.releaseHeldConnect()
        await stopping.value
        let secondOutcome = await outcome(within: .seconds(30)) { try await startSecond.value }
        #expect(secondOutcome.mcpError == .connectionClosed, "Got \(secondOutcome)")
        #expect(await second.receiveCallCount == 0)
        #expect(await third.connectCallCount == 0)
    }

    @Test("A receive stream ending while stop() tears down listen streams does not settle waitUntilFinished early")
    func streamEndingWhileStopSuspendsDoesNotSettleEarly() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init(listChanged: true)))
        let transport = EndableTransport(mode: .shared)
        try await server.start(transport: transport)
        await transport.deliverFromServer(Self.listenRequest)
        #expect(await eventually { await server.openSubscriptionCount == 1 })
        // Wait for the acknowledgement send to finish before holding the next send for stop().
        #expect(await eventually { await transport.sentMethods.contains(SubscriptionsAcknowledgedNotification.name) })
        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })

        // Hold stop() while it waits for the listen stream's result, before task?.cancel()
        // and disconnect().
        await transport.holdNextSend()
        let stopping = Task { await server.stop() }
        #expect(await eventually { await transport.isSendHeld })
        #expect(await transport.disconnectCount == 0)

        // End the stream with an error while stop() is suspended before cancelling the loop.
        await transport.finishStream(throwing: MCPError.internalError("mid-stop"))
        let early = await outcome(within: .milliseconds(150)) { try await waiting.value }
        #expect(early.didTimeOut, "Got \(early)")
        #expect(await server.completionWaiterCount == 1)

        // Waiter still waits through disconnect(), then returns normally (not throwing).
        await transport.holdNextDisconnect()
        await transport.releaseHeldSend()
        #expect(await eventually { await transport.disconnectCount == 1 })
        #expect(await server.completionWaiterCount == 1)

        await transport.releaseHeldDisconnect()
        let result = await outcome(within: .seconds(30)) { try await waiting.value }
        #expect(Self.returned(result), "Got \(result)")
        await stopping.value
        let later = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.returned(later), "Got \(later)")
    }

    @Test("Overlapping start() calls fail without disturbing the active run")
    func overlappingStartsThrowWithoutDisturbingActiveRun() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let first = EndableTransport(mode: .shared)
        await first.holdNextConnect()
        let starting = Task { try await server.start(transport: first) }
        #expect(await eventually { await first.isConnectHeld })

        // A second start() while the first is connecting is rejected.
        let second = EndableTransport(mode: .shared)
        let duringConnect = await outcome(within: .seconds(30)) { try await server.start(transport: second) }
        #expect(duringConnect.mcpError == .alreadyConnected, "Got \(duringConnect)")
        #expect(await second.receiveCallCount == 0)

        await first.releaseHeldConnect()
        let started = await outcome(within: .seconds(30)) { try await starting.value }
        #expect(Self.returned(started), "Got \(started)")

        // A start() while the server is already running is also rejected.
        let third = EndableTransport(mode: .shared)
        let whileRunning = await outcome(within: .seconds(30)) { try await server.start(transport: third) }
        #expect(whileRunning.mcpError == .alreadyConnected, "Got \(whileRunning)")
        #expect(await third.receiveCallCount == 0)

        // The active run is undisturbed.
        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })
        await first.finishStream()
        let result = await outcome(within: .seconds(30)) { try await waiting.value }
        #expect(Self.returned(result), "Got \(result)")
        await server.stop()
    }

    @Test("When two start() calls queue behind stop(), only one starts and the other throws")
    func twoStartsQueuedBehindStopOnlyOneRuns() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let first = EndableTransport(mode: .shared, finishesStreamOnDisconnect: false)
        try await server.start(transport: first)

        await first.holdNextDisconnect()
        let stopping = Task { await server.stop() }
        #expect(await eventually { await first.disconnectCount == 1 })

        let second = EndableTransport(mode: .shared)
        let third = EndableTransport(mode: .shared)
        let startA = Task { try await server.start(transport: second) }
        let startB = Task { try await server.start(transport: third) }
        #expect(await eventually { await server.stopWaiterCount == 2 })

        await first.releaseHeldDisconnect()
        await stopping.value

        let outcomeA = await outcome(within: .seconds(30)) { try await startA.value }
        let outcomeB = await outcome(within: .seconds(30)) { try await startB.value }
        let outcomes = [outcomeA, outcomeB]
        #expect(outcomes.filter(Self.returned).count == 1, "Got \(outcomes)")
        #expect(outcomes.filter { $0.mcpError == .alreadyConnected }.count == 1, "Got \(outcomes)")
        #expect(await eventually { await second.receiveCallCount + third.receiveCallCount == 1 })
        await server.stop()
    }

    @Test("A stop() queued behind a start() on an active stop() stops the new run before returning")
    func stopQueuedBehindStartStopsTheNewRun() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let first = EndableTransport(mode: .shared, finishesStreamOnDisconnect: false)
        try await server.start(transport: first)

        await first.holdNextDisconnect()
        let stopping1 = Task { await server.stop() }
        #expect(await eventually { await first.disconnectCount == 1 })

        // Queue a start() first, then a stop(), behind the stop() in progress.
        let second = EndableTransport(mode: .shared)
        await second.holdNextConnect()
        let starting = Task { try await server.start(transport: second) }
        #expect(await eventually { await server.stopWaiterCount == 1 })
        let stopping2 = Task { await server.stop() }
        #expect(await eventually { await server.stopWaiterCount == 2 })

        // Releasing the first stop() resumes starting first, which begins connecting second;
        // stopping2 sees the new loopRun and stops second instead of returning while it starts.
        await first.releaseHeldDisconnect()
        await stopping1.value
        #expect(await eventually { await second.isConnectHeld })
        #expect(await eventually { await second.disconnectCount == 1 })

        await second.releaseHeldConnect()
        let started = await outcome(within: .seconds(30)) { try await starting.value }
        #expect(started.mcpError == .connectionClosed, "Got \(started)")
        await stopping2.value
        #expect(await second.receiveCallCount == 0)
        let later = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.returned(later), "Got \(later)")
    }

    @Test("A stop() queued ahead of a start() on an active stop() returns first and lets the start() run")
    func stopQueuedAheadOfStartReturnsThenStartRuns() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let first = EndableTransport(mode: .shared, finishesStreamOnDisconnect: false)
        try await server.start(transport: first)

        await first.holdNextDisconnect()
        let stopping1 = Task { await server.stop() }
        #expect(await eventually { await first.disconnectCount == 1 })

        // Queue a stop() first, then a start(), behind the stop() in progress.
        let stopping2 = Task { await server.stop() }
        #expect(await eventually { await server.stopWaiterCount == 1 })
        let second = EndableTransport(mode: .shared)
        let starting = Task { try await server.start(transport: second) }
        #expect(await eventually { await server.stopWaiterCount == 2 })

        await first.releaseHeldDisconnect()
        await stopping1.value
        await stopping2.value
        let started = await outcome(within: .seconds(30)) { try await starting.value }
        #expect(Self.returned(started), "Got \(started)")
        #expect(await eventually { await second.receiveCallCount == 1 })
        await server.stop()
    }

    @Test("A fresh stop() queuing while start() waiters drain still stops the newly started run")
    func freshStopWhileStartWaitersDrainStopsNewRun() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let first = EndableTransport(mode: .shared, finishesStreamOnDisconnect: false)
        try await server.start(transport: first)

        await first.holdNextDisconnect()
        let stopping1 = Task { await server.stop() }
        #expect(await eventually { await first.disconnectCount == 1 })

        // Queue start1 followed by duplicate starts behind stopping1. Once stopping1 ends,
        // start1 begins run 2 (loopRun = 2) and hands off to the queued duplicates while
        // isDrainingStopWaiters stays true. Calling a fresh stop() right as start1 enters
        // prepare() enters the queue while loopRun is already 2.
        let second = EndableTransport(mode: .shared)
        await second.holdNextConnect()
        let freshStopDone = Flag()
        await second.setOnPrepare {
            Task {
                await server.stop()
                await freshStopDone.set()
            }
        }
        let start1 = Task { try await server.start(transport: second) }
        #expect(await eventually { await server.stopWaiterCount == 1 })

        let duplicateCount = 24
        let duplicates = (0..<duplicateCount).map { _ in
            Task { try await server.start(transport: EndableTransport(mode: .shared)) }
        }
        #expect(await eventually { await server.stopWaiterCount == 1 + duplicateCount })

        await first.releaseHeldDisconnect()
        await stopping1.value

        for duplicate in duplicates {
            let duplicateOutcome = await outcome(within: .seconds(30)) { try await duplicate.value }
            #expect(duplicateOutcome.mcpError == .alreadyConnected, "Got \(duplicateOutcome)")
        }

        // The fresh stop() must stop run 2 (disconnecting second) instead of returning early
        // with loopRun == runWhenWaited, whether it lands during prepare() or during connect().
        #expect(await eventually { await second.disconnectCount >= 1 })
        #expect(await eventually { await freshStopDone.isSet })

        await second.releaseHeldConnect()
        let started = await outcome(within: .seconds(30)) { try await start1.value }
        #expect(started.mcpError == .connectionClosed, "Got \(started)")
        #expect(await second.receiveCallCount == 0)
        let later = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.returned(later), "Got \(later)")
    }

    @Test("A failed start() clears connection so send fails and stop() does not disconnect it")
    func failedStartClearsConnection() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let transport = EndableTransport(mode: .shared)
        await transport.holdNextConnect()
        let starting = Task { try await server.start(transport: transport) }
        #expect(await eventually { await transport.isConnectHeld })
        await transport.releaseHeldConnect(throwing: MCPError.internalError("refused"))
        let started = await outcome(within: .seconds(30)) { try await starting.value }
        #expect(started.mcpError == .internalError("refused"), "Got \(started)")

        await #expect(throws: MCPError.notConnected) {
            try await server.sendResponse(Ping.response(id: 1, result: .init()))
        }
        await server.stop()
        #expect(await transport.disconnectCount == 0)
    }

    @Test("A CancellationError from the stream of a running server makes waitUntilFinished throw it")
    func streamCancellationErrorThrows() async throws {
        let transport = EndableTransport(mode: .shared)
        let server = Server(info: .init(name: "s", version: "1"))
        try await server.start(transport: transport)

        // Not a stop(): the loop isn't cancelled, so the stream failed.
        await transport.finishStream(throwing: CancellationError())
        let result = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(result.error is CancellationError, "Got \(result)")
        await server.stop()
    }

    @Test("A wait after a restart waits for the new loop, not the outcome of the one before")
    func restartWaitsForTheNewLoop() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let failing = EndableTransport(mode: .shared)
        try await server.start(transport: failing)
        await failing.finishStream(throwing: MCPError.internalError("boom"))
        let failed = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(failed.mcpError == .internalError("boom"), "Got \(failed)")
        await server.stop()

        let next = EndableTransport(mode: .shared)
        try await server.start(transport: next)
        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })
        await next.finishStream()
        let outcome = await outcome(within: .seconds(30)) { try await waiting.value }
        #expect(Self.returned(outcome), "Got \(outcome)")
        await server.stop()
    }

    @Test("Before the first start, waitUntilFinished returns at once")
    func waitBeforeStartReturns() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let outcome = await outcome(within: .seconds(30)) { try await server.waitUntilFinished() }
        #expect(Self.returned(outcome), "Got \(outcome)")
    }
}

/// Collects the messages logged through every logger it backs.
private final class LogCollector: LogHandler, @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []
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
        lock.withLock { messages.append(message.description) }
    }

    func count(of message: String) -> Int {
        lock.withLock { messages.filter { $0 == message }.count }
    }
}
