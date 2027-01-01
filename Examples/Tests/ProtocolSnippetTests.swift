import Foundation

#if HTTPClient && canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import Testing

@testable import MCP
@testable import ProtocolSnippets

@Suite("Protocol snippets", .timeLimit(.minutes(2)))
struct ProtocolSnippetTests {
    @Test func configurableTransportLimits() async {
        #if HTTPClient
        let http = httpWithLargeMessages(endpoint: URL(string: "https://example.com/mcp")!)
        #expect(await http.maximumMessageLength == 64 << 20)
        #endif
        #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        let stdio = stdioWithLargeMessages()
        #expect(await stdio.maximumMessageLength == 64 << 20)
        #endif
    }

    #if HTTPClient
    @Test func directHTTPConfiguresHandshakeRevision() async {
        let modifier: (@Sendable (inout URLRequest) async throws -> Void)? = nil
        let transport = directHTTPTransport(endpoint: URL(string: "https://example.com/mcp")!,
            requestModifier: modifier)
        #expect(await transport.protocolVersion == Version.v2025_11_25)
        await transport.disconnect()
    }
    #endif

    @Test func handshakeNegotiatesLatestHandshakeRevision() async throws {
        let version = try await connectWithHandshake(server: await makeLifecycleServer())
        #expect(version == Version.v2025_11_25)
    }

    @Test func automaticModeDiscoversStatelessRevision() async throws {
        let version = try await connectAutomatically(server: await makeLifecycleServer())
        #expect(version == Version.v2026_07_28)
    }

    @Test func handlerContextReportsTheEra() async throws {
        let server = await makeLifecycleServer()
        let client = Client(name: "example-client", version: "1.0.0")
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)
        let content = try await client.callTool(name: "whoami").content
        #expect(content == [.text("example-client at 2026-07-28, stateless: true")])
        await client.disconnect()
        await server.stop()
    }

    @Test(arguments: [Client.ProtocolMode.handshake, .automatic])
    func admissionCheckRefusesClient(mode: Client.ProtocolMode) async throws {
        let server = makeAdmittingServer()
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(name: "blocked", version: "1.0.0", configuration: Client.Configuration(protocolMode: mode))
        await #expect(throws: MCPError.self) { try await client.connect(transport: clientTransport) }
        await client.disconnect()
        await server.stop()
    }

    @Test func unsupportedVersionListsServedVersions() async throws {
        #expect(try await connectToHandshakeOnlyServer() == Version.handshake)
    }

    @Test func metaKeysEncodeIntoParams() async throws {
        let data = try JSONEncoder().encode(statelessEnvelope())
        let json = try JSONDecoder().decode(Value.self, from: data)
        let meta = json.objectValue?["params"]?.objectValue?["_meta"]?.objectValue
        #expect(meta?[MetaKey.protocolVersion] == "2026-07-28")
        #expect(meta?[MetaKey.logLevel] == "info")
        #expect(meta?[MetaKey.clientInfo]?.objectValue?["name"] == "raw-client")
        #expect(narrowedServer().configuration.protocolVersions == ["2026-07-28", "2025-11-25"])
    }

    @Test func requestHeaderParameters() throws {
        let parameters = try toolHeaderParameters()
        #expect(parameters == [Tool.HeaderParameter(nameSuffix: "Region", path: ["region"], type: .string)])
        #expect(parameters.first?.headerName == "Mcp-Param-Region")
    }

    @Test func endpointRoutesStatelessRequests() async throws {
        let endpoint = MCPEndpoint()
        let response = await endpoint.handle(try statelessListToolsRequest())
        #expect(response.statusCode == 200)
        let body = try #require(response.bodyData)
        let json = try JSONDecoder().decode(Value.self, from: body)
        #expect(json.objectValue?["result"]?.objectValue?["tools"] == [])
        #expect(json.objectValue?["result"]?.objectValue?["resultType"] == "complete")
    }

    @Test func endpointStartsTheStatelessServerOnceForConcurrentRequests() async throws {
        let endpoint = MCPEndpoint()
        let request = try statelessListToolsRequest()
        let statuses = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<5 { group.addTask { await endpoint.handle(request).statusCode } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(statuses == [200, 200, 200, 200, 200])
    }

    @Test func endpointRoutesInitializeToASession() async throws {
        let endpoint = MCPEndpoint()
        let initialize = Initialize.request(
            Initialize.Parameters(
                capabilities: [], clientInfo: Implementation(name: "curl", version: "1"),
                protocolVersion: Version.v2025_11_25))
        let request = HTTPRequest(
            method: "POST",
            headers: ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"],
            body: try JSONEncoder().encode(initialize), path: "/mcp")
        let response = await endpoint.handle(request)
        #expect(response.headers[HTTPHeaderName.sessionID] != nil)
        guard case .stream(let stream) = response.body else {
            Issue.record("expected an SSE stream, got \(response.statusCode)")
            return
        }
        var text = ""
        for try await chunk in stream {
            text += String(decoding: chunk, as: UTF8.self)
            if text.contains("\"result\"") { break }
        }
        #expect(text.contains("\"protocolVersion\":\"2025-11-25\""))
    }

    @Test func customTransportCarriesAConnection() async throws {
        let (toServer, toServerContinuation) = AsyncStream<Data>.makeStream()
        let (toClient, toClientContinuation) = AsyncStream<Data>.makeStream()
        let serverTransport = StreamTransport(outgoing: toClientContinuation)
        let clientTransport = StreamTransport(outgoing: toServerContinuation)
        // The bridge: each side's outgoing messages reach the other side.
        let bridges = [
            Task { for await data in toServer { await serverTransport.deliver(data) } },
            Task { for await data in toClient { await clientTransport.deliver(data) } },
        ]
        defer { bridges.forEach { $0.cancel() } }
        let server = Server(name: "example", version: "1.0.0")
        let client = Client(name: "example-client", version: "1.0.0")
        try await server.start(transport: serverTransport)
        let result = try await client.connect(transport: clientTransport)
        #expect(result.serverInfo?.name == "example")
        try await pingServer(client)
        await client.disconnect()
        await server.stop()
    }

    @Test func listenStreamDeliversToolChanges() async throws {
        let honored = try await listenForToolChanges()
        #expect(honored == [.toolsListChanged])
    }

    @Test("The subscription authorizer narrows the filter")
    func listenAuthorizer() async throws {
        #expect(try await listenToPublicResources() == ["public://a"])
    }

    @Test(arguments: [Client.ProtocolMode.handshake, .automatic])
    func cancellationReachesTheHandler(mode: Client.ProtocolMode) async throws {
        let (client, server) = try await cancelSlowCall(protocolMode: mode)
        #expect(client == "cancelled")
        #expect(server == "tool cancelled")
    }

    @Test func progressNotificationsArriveBeforeTheResult() async throws {
        #expect(try await reportProgress() == ["step 1 1/3", "step 2 2/3", "step 3 3/3"])
    }

    @Test func resourceNotFoundIsMinus32602() async throws {
        let server = Server(name: "example", version: "1.0.0", capabilities: [.resources])
        await registerResourceNotFound(on: server)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(name: "example-client", version: "1.0.0")
        try await client.connect(transport: clientTransport)
        #expect(await classifyError(client) == -32602)
        await client.disconnect()
        await server.stop()
    }

    @Test func protectedValidatorsChallengeAndServeMetadata() async throws {
        let pipeline = StandardValidationPipeline(validators: protectedValidators())
        let post = HTTPRequest(
            method: "POST",
            headers: ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"],
            body: Data("{}".utf8), path: "/mcp")
        let context = HTTPValidationContext(
            method: "POST", sessionID: nil, isInitializeRequest: true)
        let challenge = try #require(await pipeline.validate(post, context: context))
        #expect(challenge.statusCode == 401)
        #expect(challenge.headers[HTTPHeaderName.wwwAuthenticate]?.contains("resource_metadata=") == true)

        var authorized = post.headers
        authorized["Authorization"] = "Bearer valid-token"
        authorized["Host"] = "mcp.example.com"
        let accepted = await pipeline.validate(
            HTTPRequest(method: "POST", headers: authorized, body: post.body, path: "/mcp"), context: context)
        #expect(accepted == nil)

        let get = HTTPRequest(method: "GET", path: "/.well-known/oauth-protected-resource")
        let getContext = HTTPValidationContext(
            method: "GET", sessionID: nil, isInitializeRequest: false)
        #expect(await pipeline.validate(get, context: getContext)?.statusCode == 200)

        // PRM discovery intentionally runs ahead of OriginValidator so public metadata stays discoverable.
        let crossOriginMetadataGet = HTTPRequest(
            method: "GET",
            headers: ["Host": "evil.example", "Origin": "https://other.example"],
            path: "/.well-known/oauth-protected-resource")
        #expect(await pipeline.validate(crossOriginMetadataGet, context: getContext)?.statusCode == 200)

        // Cheap synchronous Host/Origin validation runs before Bearer challenge and async token verification.
        for authHeader: String? in [nil, "Bearer unknown-token", "Bearer valid-token"] {
            var badHostHeaders = [
                "Host": "evil.example",
                "Content-Type": "application/json",
                "Accept": "application/json, text/event-stream",
            ]
            if let authHeader { badHostHeaders["Authorization"] = authHeader }
            let foreignHost = HTTPRequest(
                method: "POST", headers: badHostHeaders, body: post.body, path: "/mcp")
            #expect(await pipeline.validate(foreignHost, context: context)?.statusCode == 421)

            var badOriginHeaders = [
                "Host": "mcp.example.com",
                "Origin": "https://evil.example",
                "Content-Type": "application/json",
                "Accept": "application/json, text/event-stream",
            ]
            if let authHeader { badOriginHeaders["Authorization"] = authHeader }
            let foreignOrigin = HTTPRequest(
                method: "POST", headers: badOriginHeaders, body: post.body, path: "/mcp")
            #expect(await pipeline.validate(foreignOrigin, context: context)?.statusCode == 403)
        }
    }

    @Test func protectedTransportRejectsAnUnknownToken() async throws {
        let transport = protectedTransport()
        try await transport.connect()
        let initialize = HTTPRequest(
            method: "POST",
            headers: [
                "Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                "Host": "mcp.example.com", "Authorization": "Bearer unknown-token",
            ],
            body: Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8), path: "/mcp")
        let response = await transport.handleRequest(initialize)
        #expect(response.statusCode == 401)
        #expect(response.headers[HTTPHeaderName.wwwAuthenticate]?.contains("invalid_token") == true)
        await transport.disconnect()
    }

    #if HTTPClient
    @Test func authorizationLimitsConfiguration() {
        let configuration = authorizationLimitedConfiguration()
        #expect(configuration.authorizationLimits.maximumAuthorizationAttempts == 4)
        #expect(configuration.authorizationLimits.maximumScopeUpgradeAttempts == 2)
    }

    @Test func enterpriseAndWorkloadConfigurations() {
        let enterprise = enterpriseConfiguration { "id-token" }
        #expect(enterprise.grantType == .jwtBearer)
        #expect(enterprise.assertionProvider != nil)
        #expect(enterprise.endpointOverrides.authorizationServer == URL(string: "https://auth.example.com")!)
        let workload = workloadConfiguration { "workload-jwt" }
        #expect(workload.grantType == .jwtBearer)
        #expect(workload.authentication == .unauthenticated)
    }

    @Test func dpopConfigurationSignsProofs() throws {
        let configuration = dpopConfiguration { $0 }
        let dpop = try #require(configuration.dpop)
        #expect(dpop.keyThumbprint.count == 43)
    }
    #endif
}
