import Foundation
import Testing

@testable import GuidesSnippets
@testable import MCP

// Runs the snippets of docs/protocol_versions.md, migration.md, testing.md,
// troubleshooting.md and rough_edges.md, and checks the behavior those
// guides describe. Regions marked `snippet:` are woven into docs/testing.md.

// MARK: - Helpers

/// A server with the era tool and the given configuration.
private func eraServer(_ configuration: Server.Configuration = .init()) async -> Server {
    let server = Server(
        info: .init(name: "eras", version: "1.0.0"), capabilities: .init(tools: .init()),
        configuration: configuration)
    await registerEraTool(on: server)
    return server
}

private func firstText(_ content: [ContentBlock]) -> String? {
    guard case .text(let text, _, _)? = content.first else { return nil }
    return text
}

/// Sends one raw JSON-RPC message to `server` and returns the first message
/// it sends back.
private func rawExchange(_ server: Server, _ json: String) async throws -> Value {
    let (clientEnd, serverEnd) = InMemoryTransport.makePair()
    try await server.start(transport: serverEnd)
    try await clientEnd.connect()
    let replies = await clientEnd.receive()
    try await clientEnd.send(Data(json.utf8))
    for try await data in replies {
        return try JSONDecoder().decode(Value.self, from: data)
    }
    throw MCPError.connectionClosed
}

private func errorCode(_ reply: Value) -> Int? {
    reply.objectValue?["error"]?.objectValue?["code"]?.intValue
}

private func body(_ response: HTTPResponse) throws -> Value {
    try JSONDecoder().decode(Value.self, from: #require(response.bodyData))
}

private let statelessMeta =
    #"{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#

@Suite("Guide snippets")
struct GuidesSnippetTests {
    // MARK: protocol_versions.md

    @Test("Version lists have the documented values")
    func versionListValues() {
        let lists = versionLists()
        #expect(lists.handshake == ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"])
        #expect(lists.stateless == ["2026-07-28"])
        #expect(lists.supported == Set(Version.handshake + Version.stateless))
        #expect(lists.latest == "2025-11-25")
        #expect(Server.Configuration().protocolVersions == Version.stateless + Version.handshake)
        #expect(Client.Configuration().protocolMode == .automatic)
    }

    @Test("Profiles flip at 2026-07-28")
    func profiles() {
        let stateless = Version.profile(for: Version.v2026_07_28)
        #expect(stateless.usesRequestMeta && stateless.usesResultType && stateless.usesSubscriptionsListen)
        #expect(stateless.usesStandardHeaders)
        #expect(!stateless.usesInitializeHandshake && !stateless.usesSessions)
        #expect(!stateless.allowsServerRequests && !stateless.allowsPrimingEvents)
        let handshake = Version.profile(for: Version.v2025_11_25)
        #expect(handshake.usesInitializeHandshake && handshake.usesSessions)
        #expect(handshake.allowsServerRequests && handshake.allowsPrimingEvents)
        #expect(!handshake.usesRequestMeta && !handshake.usesStandardHeaders)
        #expect(!Version.profile(for: Version.v2024_11_05).allowsPrimingEvents)
        // Unknown later versions get the newest profile before them.
        #expect(Version.profile(for: "2099-01-01").usesRequestMeta)
    }

    @Test("Handlers see the era", arguments: [
        (Client.ProtocolMode.handshake, "2025-11-25 (handshake)"),
        (Client.ProtocolMode.automatic, "2026-07-28 (stateless)"),
    ])
    func handlerEra(mode: Client.ProtocolMode, expected: String) async throws {
        let server = await eraServer()
        let client = try await connectInMemory(to: server, mode: mode)
        let content = try await client.callTool(name: "era").content
        #expect(firstText(content) == expected)
        await client.disconnect()
        await server.stop()
    }

    @Test("Server requests are allowed only in the handshake era", arguments: [
        (Client.ProtocolMode.handshake, "true"), (Client.ProtocolMode.automatic, "false"),
    ])
    func serverRequestsAllowed(mode: Client.ProtocolMode, expected: String) async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, context in
            .init(content: [.text("\(canSendServerRequests(context))")])
        }
        let client = try await connectInMemory(to: server, mode: mode)
        #expect(firstText(try await client.callTool(name: "x").content) == expected)
        await client.disconnect()
        await server.stop()
    }

    @Test("Automatic mode connects statelessly to a default server")
    func automaticConnects() async throws {
        let server = await eraServer(bothEras)
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let (client, version, stateless) = try await connectAutomatically(over: clientEnd)
        #expect(version == Version.v2026_07_28)
        #expect(stateless)
        #expect(await client.connectionInfo?.protocolVersion == version)
        await client.disconnect()
        await server.stop()
    }

    @Test("Automatic mode falls back to initialize on a handshake-only server")
    func automaticFallsBack() async throws {
        let server = await eraServer(handshakeOnly)
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let (client, version, stateless) = try await connectAutomatically(over: clientEnd)
        #expect(version == Version.v2025_11_25)
        #expect(!stateless)
        await client.disconnect()
        await server.stop()
    }

    @Test("Pinned mode fails on a handshake-only server")
    func pinnedFails() async throws {
        let server = await eraServer(handshakeOnly)
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: pinnedMode)
        await #expect(throws: MCPError.unsupportedProtocolVersion(
            supported: Version.handshake, requested: Version.v2026_07_28)
        ) {
            try await client.connect(transport: clientEnd)
        }
        await server.stop()
    }

    @Test("Pinned mode fails when the server does not serve the version")
    func pinnedDoesNotRetry() async throws {
        let server = await eraServer()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: .stateless(version: "2099-01-01")))
        do {
            try await client.connect(transport: clientEnd)
            Issue.record("connect should fail")
        } catch MCPError.unsupportedProtocolVersion(let supported, let requested) {
            #expect(requested == "2099-01-01")
            #expect(supported.contains(Version.v2026_07_28))
        }
        await client.disconnect()
        await server.stop()
    }


    @Test("Handshake mode stays on initialize with any server")
    func handshakeModeStays() async throws {
        let server = await eraServer()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: handshakeMode)
        #expect(try await client.connect(transport: clientEnd).protocolVersion == Version.v2025_11_25)
        await client.disconnect()
        await server.stop()
    }

    @Test("server/discover lists the configured versions")
    func discoverLists() async throws {
        let server = await eraServer(recentOnly)
        let client = try await connectInMemory(to: server, mode: .automatic)
        let discovered = try await client.send(DiscoverServer.request(.init())).value
        #expect(discovered.supportedVersions == ["2026-07-28", "2025-11-25", "2025-06-18"])
        await client.disconnect()
        await server.stop()
    }

    @Test("A stateless-only server refuses initialize")
    func statelessOnlyServer() async throws {
        let refusing = await eraServer(statelessOnly)
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await refusing.start(transport: serverEnd)
        let legacy = Client(info: .init(name: "c", version: "1"), configuration: handshakeMode)
        await #expect(throws: MCPError.unsupportedProtocolVersion(
            supported: Version.stateless, requested: Version.v2025_11_25)
        ) {
            try await legacy.connect(transport: clientEnd)
        }
        await refusing.stop()

        // A request that names no version is missing a required `_meta`
        // field: -32602, not -32022.
        let strict = await eraServer(statelessOnly)
        let reply = try await rawExchange(strict, #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        #expect(errorCode(reply) == -32602)

        let modern = await eraServer(statelessOnly)
        let client = try await connectInMemory(to: modern, mode: .automatic)
        #expect(await client.connectionInfo?.protocolVersion == Version.v2026_07_28)
        await client.disconnect()
        await modern.stop()
    }

    @Test("Stateless requests to a handshake-only server get -32022")
    func handshakeOnlyRejectsStateless() async throws {
        let reply = try await rawExchange(
            await eraServer(handshakeOnly),
            #"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":\#(statelessMeta)}}"#)
        #expect(errorCode(reply) == -32022)
        let data = reply.objectValue?["error"]?.objectValue?["data"]?.objectValue
        #expect(data?["supported"] == .array(Version.handshake.map(Value.string)))
    }

    // MARK: migration.md

    @Test("Migrated error handling")
    func migratedErrors() throws {
        #expect(describeError(.serverError(code: -32050, message: "Busy", data: nil)) == "-32050 Busy ")
        #expect(describeError(.resourceNotFound(uri: "file:///x")) == "No resource at file:///x")
        #expect(throws: MCPError.serverError(code: -32050, message: "Quota exceeded", data: ["retryAfterSeconds": 30])) {
            try throwQuotaExceeded()
        }
        let wire = try JSONEncoder().encode(
            MCPError.serverError(code: -32050, message: "Quota exceeded", data: ["retryAfterSeconds": 30]))
        let decoded = try JSONDecoder().decode(Value.self, from: wire)
        #expect(decoded.objectValue?["data"]?.objectValue?["retryAfterSeconds"] == 30)

        // Codes the previous release decoded differently.
        let closed = try JSONDecoder().decode(MCPError.self, from: Data(#"{"code":-32000,"message":"closed"}"#.utf8))
        #expect(closed == .serverError(code: -32000, message: "closed", data: nil))
        let missing = try JSONDecoder().decode(
            MCPError.self, from: Data(#"{"code":-32602,"message":"Gone","data":{"uri":"file:///x"}}"#.utf8))
        #expect(missing == .resourceNotFound(uri: "file:///x", message: "Gone"))
    }

    @Test("Migrated capabilities, responses and configuration")
    func migratedTypes() throws {
        #expect(migratedCapabilities.experimental?["com.example/feature"]?.objectValue?["level"] == 2)
        #expect(responseBody(.data(Data("x".utf8))) == Data("x".utf8))
        #expect(responseBody(.accepted()) == nil)
        let errorData = try #require(responseBody(.error(statusCode: 404, .methodNotFound(nil))))
        let errorJSON = try JSONDecoder().decode(Value.self, from: errorData)
        #expect(errorJSON.objectValue?["error"]?.objectValue?["code"] == -32601)

        let saved = try JSONDecoder().decode(Server.Configuration.self, from: Data(#"{"strict":true}"#.utf8))
        #expect(saved.isStrict)
        #expect(saved.protocolVersions == Version.stateless + Version.handshake)
        let client = try JSONDecoder().decode(Client.Configuration.self, from: Data(#"{"strict":true}"#.utf8))
        #expect(client.isStrict)
    }

    @Test("Migrated data: URL handling")
    func migratedDataURLs() throws {
        let image = try #require(imageBytes(["image": "data:image/png;base64,iVBORw=="]))
        #expect(image.mimeType == "image/png")
        #expect(image.data == Data([0x89, 0x50, 0x4E, 0x47]))
        #expect(imageBytes(["image": "data: 3 rows"]) == nil)
        #expect(imageBytes(nil) == nil)
        #expect(dataURLString(Data("hi".utf8), mimeType: "TEXT/plain") == "data:text/plain;base64,aGk=")
    }

    @Test("Migrated servers and clients")
    func migratedEndpoints() async throws {
        let server = makeHandshakeOnlyServer()
        await server.setHandler(for: ListTools.self) { _, _ in .init(tools: []) }
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = makeHandshakeClient()
        #expect(try await client.connect(transport: clientEnd).protocolVersion == Version.v2025_11_25)
        await client.disconnect()
        await server.stop()

        let both = await eraServer()
        let (bothClientEnd, bothServerEnd) = InMemoryTransport.makePair()
        try await both.start(transport: bothServerEnd)
        let handshake = makeHandshakeClient()
        #expect(try await handshake.connect(transport: bothClientEnd).protocolVersion == Version.v2025_11_25)
        #expect(await handshake.connectionInfo?.isStateless == false)
        await handshake.disconnect()
        await both.stop()
    }

    @Test("Invalid params now fail with -32602")
    func invalidParams() async throws {
        let server = await eraServer()
        let reply = try await rawExchange(
            server, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"arguments":{}}}"#)
        #expect(errorCode(reply) == -32602)
    }

    @Test("Migrated OAuth error descriptions and grant types")
    func migratedOAuthErrorsAndGrants() {
        #expect(describeAuthorizationError(OAuthAuthorizationError.dpopRequired) == "Set OAuthConfiguration.dpop")
        let tokenError = OAuthAuthorizationError(
            code: .tokenRequestFailed, statusCode: 400, oauthError: "invalid_grant")
        #expect(describeAuthorizationError(tokenError) == "Token request failed: 400 invalid_grant")
        #expect(describeAuthorizationError(MCPError.connectionClosed) == MCPError.connectionClosed.localizedDescription)

        #expect(describeGrant(.authorizationCode) == "interactive")
        #expect(describeGrant(.clientCredentials) == "machine to machine")
        #expect(describeGrant(.jwtBearer) == "machine to machine")
    }

    @Test("Migrated client results, connection info, content, and HTTP errors")
    func migratedClientResultsAndFailures() async throws {
        let server = Server(
            info: Implementation(name: "echo-server", version: "1.0.0"),
            capabilities: .init(tools: .init()))
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(
                tools: [Tool(name: "echo", description: "Echoes text", inputSchema: ["type": "object"])],
                nextCursor: "next-page")
        }
        await server.setHandler(for: CallTool.self) { params, _ in
            let text = params.arguments?["text"]?.stringValue ?? ""
            return .init(content: [.text(text)])
        }
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)

        let client = Client(info: Implementation(name: "c", version: "1.0.0"))
        let summary = try await describeServer(client, transport: clientEnd)
        #expect(summary == "echo-server at \(Version.v2026_07_28)")

        let (text, nextCursor) = try await callAndList(client)
        #expect(text == ["hi"])
        #expect(nextCursor == "next-page")

        await client.disconnect()
        await server.stop()

        #expect(greeting.count == 2)
        #expect(textContent(of: greeting[0]) == "Hello")
        #expect(textContent(of: greeting[1]) == nil)

        #expect(
            describeFailure(MCPError.transportError(HTTPStatusError(statusCode: 404, isSessionExpired: true)))
                == "The session expired; connect again")
        #expect(
            describeFailure(
                MCPError.transportError(HTTPStatusError(statusCode: 429, headers: ["Retry-After": "30"])))
                == "HTTP 429, retry after 30")
        #expect(
            describeFailure(MCPError.transportError(OAuthAuthorizationError.dpopRequired))
                == "Authorization failed: dpopRequired")
        #expect(describeFailure(MCPError.connectionClosed) == MCPError.connectionClosed.localizedDescription)
    }

    @Test("Migrated handler context reports progress")
    func migratedHandlerContext() async throws {
        let server = Server(
            info: Implementation(name: "progress", version: "1.0.0"),
            capabilities: .init(tools: .init()))
        await registerProgressTool(on: server)
        let client = try await connectInMemory(to: server)

        let request = CallTool.request(.init(name: "build"), meta: Metadata(progressToken: "p-1"))
        let handle = try await client.send(request)
        let result = try await handle.value
        #expect(firstText(result.content) == "Done: build")

        var updates: [ProgressNotification.Parameters] = []
        for await update in handle.progress {
            updates.append(update)
        }
        #expect(updates.count == 1)
        #expect(updates.first?.progress == 1)
        #expect(updates.first?.total == 2)
        #expect(updates.first?.message == "Working on build")

        await client.disconnect()
        await server.stop()
    }

    @Test("Migrated notification registration stops delivery after remove()")
    func migratedNotificationRegistration() async throws {
        actor Counter {
            var count = 0
            private var waiter: CheckedContinuation<Void, Never>?
            func increment() {
                count += 1
                waiter?.resume()
                waiter = nil
            }
            func waitForIncrement() async {
                if count > 0 { return }
                await withCheckedContinuation { waiter = $0 }
            }
        }

        let server = Server(
            info: Implementation(name: "notifier", version: "1.0.0"),
            capabilities: .init(tools: .init(listChanged: true)))
        let client = try await connectInMemory(to: server, mode: .handshake)

        let first = Counter()
        try await observingToolListChanges(
            on: client,
            onChange: { await first.increment() },
            during: {
                try await server.notify(ToolListChangedNotification.message())
                await first.waitForIncrement()
            })
        #expect(await first.count == 1)

        // Register a second handler to observe when a subsequent notification is dispatched.
        let second = Counter()
        let registration = await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
            await second.increment()
        }
        try await server.notify(ToolListChangedNotification.message())
        await second.waitForIncrement()
        await registration.remove()

        #expect(await first.count == 1)
        #expect(await second.count == 1)

        await client.disconnect()
        await server.stop()
    }

    @Test("Migrated request handle cancellation and passive wait")
    func migratedRequestHandle() async throws {
        let (startedStream, startedContinuation) = AsyncStream<Void>.makeStream()
        let server = Server(
            info: Implementation(name: "handles", version: "1.0.0"),
            capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, _ in
            if params.name == "fast" {
                return .init(content: [.text("fast-ok")])
            }
            startedContinuation.yield()
            try await Task.sleep(for: .seconds(60))
            return .init(content: [.text("late")])
        }
        let client = try await connectInMemory(to: server)

        var started = startedStream.makeAsyncIterator()
        let waiter = Task { try await sendToolCall(client, name: "slow") }
        _ = await started.next()
        waiter.cancel()
        await #expect(throws: CancellationError.self) {
            try await waiter.value
        }

        let explicitHandle = try await client.send(CallTool.request(.init(name: "slow")))
        _ = await started.next()
        await cancelToolCall(explicitHandle)
        await #expect(throws: CancellationError.self) {
            try await explicitHandle.value
        }

        let fastHandle = try await client.send(CallTool.request(.init(name: "fast")))
        let fastResult = try await waitWithoutCancelling(fastHandle)
        #expect(firstText(fastResult.content) == "fast-ok")

        await client.disconnect()
        await server.stop()
    }

    @Test("Migrated error code literal, range, and unknown code")
    func migratedErrorCode() {
        #expect(classifyErrorCode(.invalidRequest(nil)) == "invalid request")
        #expect(classifyErrorCode(makeCustomServerError(status: -32042, message: "elicitation")) == "server error (-32042)")
        #expect(classifyErrorCode(makeCustomServerError(status: -32000, message: "edge")) == "server error (-32000)")
        #expect(classifyErrorCode(makeCustomServerError(status: -32099, message: "edge")) == "server error (-32099)")
        #expect(classifyErrorCode(makeCustomServerError(status: 42, message: "custom")) == "code 42")
    }

    @Test("Migrated capability flags default to false and encode absent")
    func migratedCapabilityFlags() throws {
        #expect(defaultToolsCapability.listChanged == false)
        #expect(supportsToolListChanged(Server.Capabilities(tools: .init(listChanged: true))) == true)
        #expect(supportsToolListChanged(Server.Capabilities(tools: .init(listChanged: false))) == false)
        #expect(supportsToolListChanged(Server.Capabilities()) == false)

        let falseJSON = try JSONEncoder().encode(Server.Capabilities.Tools(listChanged: false))
        #expect(String(decoding: falseJSON, as: UTF8.self) == "{}")

        let trueJSON = try JSONEncoder().encode(Server.Capabilities.Tools(listChanged: true))
        let decoded = try JSONDecoder().decode(Value.self, from: trueJSON)
        #expect(decoded == ["listChanged": true])
    }

    @Test("Migrated ContentBlock construction and extraction")
    func migratedContentBlocks() {
        let blocks = makeContentBlocks(imageData: Data([0x89, 0x50, 0x4E, 0x47]))
        #expect(blocks.count == 2)
        #expect(textContent(of: blocks[0]) == "Hello")
        #expect(textContent(of: blocks[1]) == nil)
    }

    @Test("Migrated Implementation connects server and client")
    func migratedImplementation() async throws {
        let (server, client) = makeImplementedEndpoints()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let info = try await client.connect(transport: clientEnd)
        #expect(info.serverInfo?.name == "docs-server")
        #expect(info.serverInfo?.websiteURL == "https://example.com/server")
        #expect(client.info.name == "docs-client")
        await client.disconnect()
        await server.stop()
    }

    @Test("Migrated admission check refuses disallowed client and admits allowed client")
    func migratedAdmissionCheck() async throws {
        let blockedServer = makeRestrictedServer(allowedClientName: "allowed")
        await blockedServer.setHandler(for: ListTools.self) { _, _ in .init(tools: []) }
        let (blockedClientEnd, blockedServerEnd) = InMemoryTransport.makePair()
        try await blockedServer.start(transport: blockedServerEnd)
        let blockedClient = Client(info: Implementation(name: "other", version: "1.0.0"))
        await #expect(throws: MCPError.invalidRequest("Client not permitted")) {
            try await blockedClient.connect(transport: blockedClientEnd)
        }
        await blockedServer.stop()

        let allowedServer = makeRestrictedServer(allowedClientName: "allowed")
        await allowedServer.setHandler(for: ListTools.self) { _, _ in .init(tools: []) }
        let (allowedClientEnd, allowedServerEnd) = InMemoryTransport.makePair()
        try await allowedServer.start(transport: allowedServerEnd)
        let allowedClient = Client(info: Implementation(name: "allowed", version: "1.0.0"))
        _ = try await allowedClient.connect(transport: allowedClientEnd)
        #expect(try await allowedClient.listTools().tools.isEmpty)
        await allowedClient.disconnect()
        await allowedServer.stop()
    }

    @Test("Migrated HTTPResponse struct handles data and stream bodies")
    func migratedHTTPServerResponse() async throws {
        let dataResponse = HTTPResponse.data(
            Data("hello".utf8), statusCode: 201, headers: ["Content-Type": "application/json"])
        let collectedData = try await collectHTTPResponse(dataResponse)
        #expect(collectedData.statusCode == 201)
        #expect(collectedData.headers["Content-Type"] == "application/json")
        #expect(collectedData.payload == Data("hello".utf8))

        let sseStream = AsyncThrowingStream<Data, any Error> { continuation in
            continuation.yield(Data("data: one\n\n".utf8))
            continuation.yield(Data("data: two\n\n".utf8))
            continuation.finish()
        }
        let streamResponse = HTTPResponse.stream(sseStream, headers: ["Content-Type": "text/event-stream"])
        let collectedStream = try await collectHTTPResponse(streamResponse)
        #expect(collectedStream.statusCode == 200)
        #expect(collectedStream.headers["Content-Type"] == "text/event-stream")
        #expect(collectedStream.payload == Data("data: one\n\ndata: two\n\n".utf8))
    }

    @Test("Migrated OAuth configuration factories and Duration windows")
    func migratedOAuthConfiguration() throws {
        struct StubDelegate: OAuthAuthorizationDelegate {
            func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
                redirectURI
            }
        }
        let redirect = try #require(URL(string: "http://127.0.0.1:8080/callback"))
        let (interactive, machine) = makeOAuthConfigurations(redirectURI: redirect, delegate: StubDelegate())

        #expect(interactive.grantType == .authorizationCode)
        #expect(interactive.authentication == .dynamicRegistration)
        #expect(interactive.authorizationRedirectURI == redirect)
        #expect(interactive.proactiveRefreshWindow == .seconds(60))

        #expect(machine.grantType == .clientCredentials)
        #expect(machine.authentication == .publicClient(clientID: "my-client"))
        #expect(machine.proactiveRefreshWindow == .seconds(90))
    }

    @Test("Migrated renamed APIs")
    func migratedRenamedAPIs() async throws {
        let (value, meta, isStrict) = try await runRenamedExamples()
        #expect(value == ["answer": 42])
        #expect(meta["vendor.example/trace"] == .string("abc"))
        #expect(!isStrict)
    }

    // MARK: testing.md

    // snippet: testing-in-memory-test
    @Test("The calculator adds")
    func calculatorAdds() async throws {
        let server = await makeCalculatorServer()
        let client = try await connectInMemory(to: server)

        let result = try await client.callTool(name: "add", arguments: ["a": 2, "b": 3])
        #expect(!result.isError)
        #expect(result.content == [.text("5")])

        await client.disconnect()
        await server.stop()
    }
    // endsnippet

    // snippet: testing-context-test
    @Test("A handler that reads its context")
    func contextHandler() async throws {
        let context = Server.HandlerContext(
            requestID: 1, method: CallTool.name, protocolVersion: Version.v2026_07_28,
            clientInfo: .init(name: "tester", version: "1"), isStateless: true)
        let result = try await whoAmI(.init(name: "whoami"), context: context)
        #expect(result.content == [.text("tester")])
    }
    // endsnippet

    // snippet: testing-handler-test
    @Test("The add handler, called directly")
    func addHandler() async throws {
        let result = try await addNumbers(.init(name: "add", arguments: ["a": 2, "b": 3]))
        #expect(result.structuredContent == ["sum": 5])

        let invalid = try await addNumbers(.init(name: "add", arguments: ["a": "two"]))
        #expect(invalid.isError)

        await #expect(throws: MCPError.self) {
            try await addNumbers(.init(name: "subtract"))
        }
    }
    // endsnippet

    // snippet: testing-both-eras
    @Test("The calculator works in both eras", arguments: [
        Client.ProtocolMode.handshake, .automatic,
    ])
    func calculatorEras(mode: Client.ProtocolMode) async throws {
        let server = await makeCalculatorServer()
        let client = try await connectInMemory(to: server, mode: mode)
        #expect(await client.connectionInfo?.isStateless == (mode == .automatic))

        let content = try await client.callTool(name: "add", arguments: ["a": 1, "b": 1]).content
        #expect(content == [.text("2")])

        await client.disconnect()
        await server.stop()
    }
    // endsnippet

    // snippet: testing-http-test
    @Test("The calculator over stateless HTTP")
    func calculatorOverHTTP() async throws {
        let server = await makeCalculatorServer()
        let transport = StatelessHTTPServerTransport()
        try await server.start(transport: transport)

        let call = try statelessPOST(
            id: 1, method: "tools/call", params: ["name": "add", "arguments": ["a": 2, "b": 2]])
        let response = await transport.handleRequest(call)
        #expect(response.statusCode == 200)
        let reply = try JSONDecoder().decode(Value.self, from: #require(response.bodyData))
        #expect(reply.objectValue?["result"]?.objectValue?["structuredContent"] == ["sum": 4])

        // Methods of undeclared capabilities are -32601, sent as HTTP 404.
        let prompts = await transport.handleRequest(try statelessPOST(id: 2, method: "prompts/list"))
        #expect(prompts.statusCode == 404)

        await server.stop()
    }
    // endsnippet

    // MARK: troubleshooting.md

    @Test("WireLog records the discovery")
    func wireLog() async throws {
        let server = await makeCalculatorServer()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let log = WireLog(clientEnd, logger: makeDebugLogger())
        let client = Client(info: .init(name: "c", version: "1"))
        try await client.connect(transport: log)
        let lines = await log.lines
        #expect(lines.first?.hasPrefix("send: ") == true)
        #expect(lines.first?.contains(#"discover""#) == true)
        #expect(lines.contains { $0.hasPrefix("receive: ") && $0.contains("supportedVersions") })
        await client.disconnect()
        await server.stop()
        _ = makeLoggedTransports()
    }

    @Test("WireLog's receive() returns one stream")
    func wireLogReceivesOnce() async throws {
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        let log = WireLog(clientEnd, logger: makeDebugLogger())
        let first = await log.receive()
        _ = await log.receive()
        try await log.connect()
        try await serverEnd.connect()
        try await serverEnd.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))

        // The message reaches the stream of the first call, and is recorded once.
        var messages = first.makeAsyncIterator()
        let message = try #require(try await messages.next())
        #expect(String(decoding: message, as: UTF8.self).contains("notifications/initialized"))
        #expect(await log.lines.filter { $0.hasPrefix("receive: ") }.count == 1)

        await log.disconnect()
        #expect(try await messages.next() == nil)
        await serverEnd.disconnect()
    }

    @Test("Undeclared capabilities give -32601 in both eras", arguments: [
        (Client.ProtocolMode.handshake, "Unknown method: prompts/list"),
        (Client.ProtocolMode.automatic, "capability not declared by the server"),
    ])
    func undeclared(mode: Client.ProtocolMode, detail: String) async throws {
        let server = await makeCalculatorServer()
        let client = try await connectInMemory(to: server, mode: mode)
        let report = await listPromptsReportingErrors(client)
        #expect(report.hasPrefix("[-32601]"))
        #expect(report.contains(detail))
        await client.disconnect()
        await server.stop()
    }

    @Test("Methods removed at 2026-07-28 are -32601", arguments: ["ping", "logging/setLevel", "initialize", "resources/subscribe"])
    func removedMethods(method: String) async throws {
        let reply = try await rawExchange(
            await eraServer(),
            #"{"jsonrpc":"2.0","id":1,"method":"\#(method)","params":{"_meta":\#(statelessMeta)}}"#)
        #expect(errorCode(reply) == -32601)
    }

    @Test("Stateless-only methods are -32601 in the handshake era")
    func statelessOnlyMethods() async throws {
        let reply = try await rawExchange(
            await eraServer(), #"{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{}}"#)
        #expect(errorCode(reply) == -32601)
    }

    @Test("Malformed stateless _meta is -32602")
    func malformedMeta() async throws {
        let reply = try await rawExchange(
            await eraServer(),
            #"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#)
        #expect(errorCode(reply) == -32602)
    }

    @Test("A slow call times out")
    func timeout() async throws {
        let server = Server(info: .init(name: "slow", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, _ in
            try await Task.sleep(for: .seconds(30))
            return .init(content: [])
        }
        let client = try await connectInMemory(to: server)
        await #expect(throws: CancellationError.self) {
            try await callTool("slow", on: client, timeout: .milliseconds(100))
        }
        await client.disconnect()
        await server.stop()
    }

    @Test("Input requests work in both eras", arguments: [Client.ProtocolMode.handshake, .automatic])
    func eraNeutralInput(mode: Client.ProtocolMode) async throws {
        let server = Server(info: .init(name: "files", version: "1"), capabilities: .init(tools: .init()))
        await registerConfirmTool(on: server)
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(
            info: .init(name: "c", version: "1"), capabilities: .init(elicitation: .init()),
            configuration: .init(protocolMode: mode))
        await client.setElicitationHandler { _, _ in .init(action: .accept) }
        try await client.connect(transport: clientEnd)
        #expect(firstText(try await client.callTool(name: "delete").content) == "Deleted")
        await client.disconnect()
        await server.stop()
    }

    @Test("Missing client capabilities at 2026-07-28 are -32021")
    func missingCapabilities() async throws {
        let server = Server(info: .init(name: "files", version: "1"), capabilities: .init(tools: .init()))
        await registerConfirmTool(on: server)
        let client = try await connectInMemory(to: server, mode: .automatic)
        await #expect(throws: MCPError.missingRequiredClientCapabilities(
            .init(elicitation: .init(form: .init())),
            message: "tools/call needs client capabilities for elicitation/create")
        ) {
            try await client.callTool(name: "delete")
        }
        await client.disconnect()
        await server.stop()
    }

    @Test("A handshake client without the elicitation capability gets -32021")
    func missingCapabilityAtHandshake() async throws {
        let server = Server(info: .init(name: "files", version: "1"), capabilities: .init(tools: .init()))
        await registerConfirmTool(on: server)
        let client = try await connectInMemory(to: server)
        do {
            _ = try await client.callTool(name: "delete")
            Issue.record("expected an error")
        } catch let error as MCPError {
            #expect(error.code == -32021)
        }
        await client.disconnect()
        await server.stop()
    }

    @Test("Server requests at 2026-07-28 are -32600")
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func serverRequestAtStateless() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, context in
            _ = try await context.requestSampling(messages: [], maxTokens: 10)
            return .init(content: [])
        }
        let client = try await connectInMemory(to: server, mode: .automatic)
        do {
            _ = try await client.callTool(name: "x")
            Issue.record("expected an error")
        } catch let error as MCPError {
            #expect(error.code == -32600)
        }
        await client.disconnect()
        await server.stop()
    }

    @Test("A forged requestState is -32602")
    func forgedState() async throws {
        let server = Server(info: .init(name: "files", version: "1"), capabilities: .init(tools: .init()))
        await registerConfirmTool(on: server)
        let client = try await connectInMemory(to: server, mode: .automatic)
        await #expect(throws: MCPError.invalidParams("Invalid or expired requestState")) {
            try await client.send(CallTool.request(.init(name: "delete", requestState: "forged"))).value
        }
        await client.disconnect()
        await server.stop()
    }

    @Test("HTTP status codes of the stateless transport")
    func httpStatus() async throws {
        let server = await makeCalculatorServer()
        let transport = StatelessHTTPServerTransport()
        try await server.start(transport: transport)

        var wrongMethod = try statelessPOST(id: 1, method: "tools/list")
        var headers = wrongMethod.headers
        headers[HTTPHeaderName.mcpMethod] = "tools/call"
        wrongMethod = HTTPRequest(method: "POST", headers: headers, body: wrongMethod.body)
        let mismatch = await transport.handleRequest(wrongMethod)
        #expect(mismatch.statusCode == 400)
        #expect(errorCode(try body(mismatch)) == -32020)

        headers = try statelessPOST(id: 2, method: "tools/list").headers
        headers["MCP-Protocol-Version"] = "2099-01-01"
        let unsupported = await transport.handleRequest(
            HTTPRequest(method: "POST", headers: headers, body: try statelessPOST(id: 2, method: "tools/list").body))
        #expect(unsupported.statusCode == 400)
        #expect(errorCode(try body(unsupported)) == -32022)

        let get = await transport.handleRequest(HTTPRequest(method: "GET"))
        #expect(get.statusCode == 405)
        #expect(get.headers["Allow"] == "POST")

        var jsonOnly = try statelessPOST(id: 3, method: "tools/list").headers
        jsonOnly["Accept"] = "text/html"
        let notAcceptable = await transport.handleRequest(
            HTTPRequest(method: "POST", headers: jsonOnly, body: try statelessPOST(id: 3, method: "tools/list").body))
        #expect(notAcceptable.statusCode == 406)

        await server.stop()
    }

    @Test("The stateful transport answers stateless requests with 400 and -32022")
    func statefulRejectsStateless() async throws {
        let server = await makeCalculatorServer()
        let transport = StatefulHTTPServerTransport()
        try await server.start(transport: transport)
        let response = await transport.handleRequest(try statelessPOST(id: 1, method: "tools/list"))
        #expect(response.statusCode == 400)
        #expect(errorCode(try body(response)) == -32022)
        await server.stop()
    }

    // MARK: rough_edges.md

    @Test("Cache hints are filled at 2026-07-28 only", arguments: [
        (Client.ProtocolMode.handshake, false), (Client.ProtocolMode.automatic, true),
    ])
    func cacheHints(mode: Client.ProtocolMode, filled: Bool) async throws {
        let server = await makeCalculatorServer()
        await server.setHandler(for: ListTools.self) { _, _ in .init(tools: []) }
        let client = try await connectInMemory(to: server, mode: mode)
        let result = try await client.listTools()
        #expect((result.timeToLive == .zero) == filled)
        #expect((result.cacheScope == .private) == filled)
        #expect((result.meta?.serverInfo?.name == "calculator") == filled)
        await client.disconnect()
        await server.stop()
    }

    @Test("Rough edges in errors and the stateless transport")
    func roughErrors() async throws {

        // -32603 keeps the message of a peer that sends no `data.detail`.
        let decodedInternal = try JSONDecoder().decode(
            MCPError.self, from: Data(#"{"code":-32603,"message":"boom"}"#.utf8))
        #expect(decodedInternal == .internalError("boom"))

        // One server behind the stateless transport answers every initialize.
        let server = await makeCalculatorServer()
        let transport = StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        let initialize = HTTPRequest(
            method: "POST",
            headers: ["Content-Type": "application/json", "Accept": "application/json"],
            body: Data(
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
                    .utf8))
        #expect(await transport.handleRequest(initialize).statusCode == 200)
        let second = await transport.handleRequest(initialize)
        #expect(second.statusCode == 200)
        #expect(errorCode(try body(second)) == nil)
        await server.stop()
    }
}
