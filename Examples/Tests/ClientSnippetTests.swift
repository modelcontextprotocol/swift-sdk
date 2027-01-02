import Foundation
import Testing

#if HTTPClient && canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import ClientSnippets
@testable import MCP
@testable import ServerSnippets

// Runs the docs/client.md snippets against an in-process server.

// MARK: - Demo server

private let demoTools: [Tool] = [
    Tool(
        name: "echo", description: "Echoes text",
        inputSchema: ["type": "object", "properties": ["text": ["type": "string"]]]),
    Tool(
        name: "weather", description: "Current weather",
        inputSchema: ["type": "object", "properties": ["city": ["type": "string"]]],
        outputSchema: [
            "type": "object",
            "properties": ["temperature": ["type": "number"], "conditions": ["type": "string"]],
        ]),
    Tool(
        name: "search", description: "Searches one region",
        inputSchema: [
            "type": "object",
            "properties": [
                "region": ["type": "string", "x-mcp-header": "Region"],
                "query": ["type": "string"],
            ],
        ]),
    // An object cannot be mirrored into a header: dropped at 2026-07-28.
    Tool(
        name: "bad-header", description: "Invalid annotation",
        inputSchema: [
            "type": "object", "properties": ["filter": ["type": "object", "x-mcp-header": "Filter"]],
        ]),
    Tool(name: "deploy", description: "Deploys after a confirmation", inputSchema: ["type": "object"]),
    Tool(name: "summarize", description: "Asks the client's model", inputSchema: ["type": "object"]),
    Tool(name: "where", description: "Reports the client's roots", inputSchema: ["type": "object"]),
    Tool(name: "open-docs", description: "Asks the user to open a URL", inputSchema: ["type": "object"]),
    Tool(name: "connect-calendar", description: "Needs a URL elicitation", inputSchema: ["type": "object"]),
    Tool(name: "slow", description: "Sleeps", inputSchema: ["type": "object"]),
    Tool(name: "index", description: "Reports progress", inputSchema: ["type": "object"]),
]

private func texts(_ content: [ContentBlock]) -> [String] {
    content.compactMap(\.textValue)
}

private func makeDemoServer(
    capabilities: Server.Capabilities = [
        .completions, .logging, .prompts(listChanged: true),
        .resources(subscribe: true, listChanged: true), .tools(listChanged: true),
        .extension("com.example/audit"),
    ],
    configuration: Server.Configuration = .default
) async -> Server {
    let server = Server(
        name: "demo", version: "1.0", capabilities: capabilities, configuration: configuration)

    // Two pages of tools.
    await server.setHandler(for: ListTools.self) { params, _ in
        params.cursor == nil
            ? ListTools.Result(tools: Array(demoTools.prefix(4)), nextCursor: "page-2")
            : ListTools.Result(Array(demoTools.dropFirst(4)))
    }
    await server.setHandler(for: CallTool.self) { params, context in
        let responses = params.inputResponses ?? [:]
        switch params.name {
        case "echo":
            return .text(params.arguments?["text"]?.stringValue ?? "")
        case "weather":
            return try .structured(
                Weather(temperature: 21.5, conditions: "sunny"),
                content: [.text("21.5 C, sunny")])
        case "deploy":
            guard let answer = responses["confirm"]?.elicitation else {
                return .inputRequired(
                    .requests(
                        [
                            "confirm": .elicitation(
                                message: "Deploy to prod?",
                                requestedSchema: Elicitation.RequestedSchema(properties: ["confirm": ["type": "boolean"]]))
                        ],
                        requestState: "deploy"))
            }
            return .text(answer.action == .accept ? "deployed" : "not deployed")
        case "summarize":
            guard let completion = responses["summary"]?.sampling else {
                return .inputRequired(
                    .requests([
                        "summary": .sampling(
                            CreateSamplingMessage.Parameters(
                                messages: [.user(.text("Summarize this"))], maxTokens: 100))
                    ]))
            }
            return CallTool.Result(content: completion.content.blocks.compactMap(\.textValue).map { .text($0) })
        case "where":
            guard let roots = responses["roots"]?.roots else {
                return .inputRequired(.requests(["roots": .listRoots()]))
            }
            return CallTool.Result(content: roots.map { .text($0.uri) })
        case "open-docs":
            guard let answer = responses["open"]?.elicitation else {
                return .inputRequired(
                    .requests([
                        "open": .elicitation(
                            message: "Read the docs", url: "https://example.com/docs", elicitationID: "docs")
                    ]))
            }
            return .text(answer.action.rawValue)
        case "connect-calendar":
            throw MCPError.urlElicitationRequired(
                message: "Connect your calendar",
                elicitations: [
                    URLElicitationInfo(
                        elicitationID: "calendar", url: "https://example.com/connect", message: "Sign in")
                ])
        case "slow":
            try await Task.sleep(for: .seconds(30))
            return .text("done")
        case "index":
            for step in 1...2 {
                try await context.reportProgress(Double(step), total: 2)
            }
            return .text("indexed")
        default:
            throw MCPError.invalidParams("Unknown tool \(params.name)")
        }
    }
    await server.setHandler(for: ListPrompts.self) { _, _ in
        [
            Prompt(name: "greeting", arguments: [Prompt.Argument(name: "name", isRequired: true)]),
            Prompt(name: "review", arguments: [Prompt.Argument(name: "language")]),
        ]
    }
    await server.setHandler(for: GetPrompt.self) { params, _ in
        GetPrompt.Result(
            messages: [.user(.text("Hello, \(params.arguments?["name"] ?? "you")"))],
            description: "A greeting")
    }
    await server.setHandler(for: ListResources.self) { _, _ in
        [Resource(name: "notes", uri: "file:///notes.txt", mimeType: "text/plain")]
    }
    await server.setHandler(for: ListResourceTemplates.self) { _, _ in
        [Resource.Template(uriTemplate: "file:///logs/{date}", name: "logs")]
    }
    await server.setHandler(for: ReadResource.self) { params, _ in
        guard params.uri == "file:///notes.txt" else { throw MCPError.resourceNotFound(uri: params.uri) }
        return [.text("Buy milk", uri: params.uri)]
    }
    await server.setHandler(for: Complete.self) { params, _ in
        let languages = ["swift", "python", "go"]
        return Complete.Result(values: languages.filter { $0.hasPrefix(params.argument.value) })
    }
    // Methods that exist only before 2026-07-28.
    await server.setHandler(for: SetLoggingLevel.self) { _, _ in .init() }
    await server.setHandler(for: SubscribeToResource.self) { _, _ in .init() }
    await server.setHandler(for: UnsubscribeFromResource.self) { _, _ in .init() }
    return server
}

/// Starts `server` and returns the client end of an in-memory pair.
private func start(_ server: Server) async throws -> any Transport {
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)
    return clientTransport
}

/// A demo server and a client connected to it in `mode`.
private func connected(
    _ mode: Client.ProtocolMode, capabilities: Client.Capabilities = []
) async throws -> (Server, Client) {
    let server = await makeDemoServer()
    let client = Client(
        name: "test", version: "1.0", capabilities: capabilities,
        configuration: Client.Configuration(protocolMode: mode))
    try await client.connect(transport: try await start(server))
    return (server, client)
}

private actor Flag {
    private(set) var isSet = false
    func set() { isSet = true }
}

private let bothEras: [Client.ProtocolMode] = [.handshake, .automatic]

// MARK: - Tests

@Suite("Client snippets")
struct ClientSnippetTests {
    // MARK: Connecting

    @Test("connect discovers 2026-07-28 by default")
    func connect() async throws {
        let server = await makeDemoServer()
        let (client, result) = try await connectWithDefaults(transport: try await start(server))
        #expect(result.protocolVersion == Version.v2026_07_28)
        #expect(result.serverInfo?.name == "demo")
        #expect(await client.connectionInfo?.isStateless == true)
        try await pingAndDisconnect(client)
        await server.stop()
    }

    @Test("connect falls back to initialize by default")
    func connectDefaultFallback() async throws {
        let server = await makeDemoServer(configuration: .handshake)
        let (client, result) = try await connectWithDefaults(transport: try await start(server))
        #expect(result.protocolVersion == Version.v2025_11_25)
        #expect(await client.connectionInfo?.isStateless == false)
        await client.disconnect()
        await server.stop()
    }

    @Test("automatic mode discovers 2026-07-28")
    func connectAutomatic() async throws {
        let server = await makeDemoServer()
        let client = try await connectAutomatically(transport: try await start(server))
        let info = await client.connectionInfo
        #expect(info?.protocolVersion == Version.v2026_07_28)
        #expect(info?.isStateless == true)
        #expect(info?.serverInfo?.name == "demo")
        try await pingAndDisconnect(client)
        await server.stop()
    }

    @Test("automatic mode falls back to initialize")
    func connectAutomaticFallback() async throws {
        let server = await makeDemoServer(configuration: .handshake)
        let client = try await connectAutomatically(transport: try await start(server))
        let info = await client.connectionInfo
        #expect(info?.protocolVersion == Version.v2025_11_25)
        #expect(info?.isStateless == false)
        await client.disconnect()
        await server.stop()
    }

    @Test("stateless mode reports the versions a handshake-only server serves")
    func connectStateless() async throws {
        let server = await makeDemoServer(configuration: .handshake)
        do {
            _ = try await connectStatelessOnly(transport: try await start(server))
            Issue.record("connect should fail")
        } catch MCPError.unsupportedProtocolVersion(let supported, _) {
            #expect(supported == Version.handshake)
        }
        await server.stop()
    }

    @Test("strict mode checks capabilities before sending")
    func strict() async throws {
        let server = await makeDemoServer(capabilities: [.tools])
        let client = try await listPromptsStrictly(transport: try await start(server))
        await client.disconnect()
        await server.stop()
    }

    // MARK: Tools

    @Test("tools: pagination, content and structured content", arguments: bothEras)
    func tools(mode: Client.ProtocolMode) async throws {
        let (server, client) = try await connected(mode)
        let tools = try await listAllTools(client)
        // The server drops the invalid annotation at 2026-07-28.
        #expect(tools.contains { $0.name == "bad-header" } == (mode == .handshake))
        #expect(tools.count == demoTools.count - (mode == .handshake ? 0 : 1))
        #expect(try await callEchoTool(client) == "hello")
        #expect(try await callStructuredTool(client) == Weather(temperature: 21.5, conditions: "sunny"))
        await client.disconnect()
        await server.stop()
    }

    @Test("header parameters come from x-mcp-header annotations")
    func headerParameters() async throws {
        let (server, client) = try await connected(.automatic)
        let mirrored = try await describeHeaderParameters(client)
        #expect(mirrored["search"] == ["Mcp-Param-Region <- region"])
        #expect(mirrored["echo"] == [])
        #expect(mirrored["bad-header"] == nil)
        await client.disconnect()
        await server.stop()
    }

    @Test("prompts, resources and completions", arguments: bothEras)
    func promptsAndResources(mode: Client.ProtocolMode) async throws {
        let (server, client) = try await connected(mode)
        #expect(try await renderGreeting(client) == ["user: Hello, Ada"])
        #expect(try await readNotes(client) == "Buy milk")
        #expect(try await completeLanguage(client) == ["swift"])
        await client.disconnect()
        await server.stop()
    }

    // MARK: Client features

    @Test("elicitation form helpers: defaults and choices")
    func elicitationFormHelpers() {
        let schema = Elicitation.RequestedSchema(properties: [
            "title": ["type": "string", "default": "Quarterly report"],
            "pages": ["type": "integer", "default": 10],
            "note": ["type": "string", "default": .null],
            "empty": ["type": "string"],
        ])
        // A `null` default is not an answer, and a field without a default has none.
        #expect(answersWithDefaults(for: schema) == ["title": "Quarterly report", "pages": 10])
        #expect(
            answersWithDefaults(for: schema, userEdits: ["pages": 12, "empty": "Added"])
                == ["title": "Quarterly report", "pages": 12, "empty": "Added"]
        )

        let titled = choices(of: ["oneOf": [["const": "#FF0000", "title": "Red"], ["const": "#00FF00"]]])
        #expect(titled.map(\.value) == ["#FF0000", "#00FF00"])
        #expect(titled.map(\.title) == ["Red", "#00FF00"])

        let plain = choices(of: ["enum": ["r", "g"], "enumNames": ["Red"]])
        #expect(plain.map(\.title) == ["Red", "g"])

        // A title that is not a string must not shift the others onto the wrong values.
        let misaligned = choices(of: ["enum": ["r", "g", "b"], "enumNames": [.null, "Green", "Blue"]])
        #expect(misaligned.map(\.value) == ["r", "g", "b"])
        #expect(misaligned.map(\.title) == ["r", "Green", "Blue"])

        // A multi-select field lists its options under `items`.
        let plainMulti = choices(of: ["type": "array", "items": ["type": "string", "enum": ["a", "b"]]])
        #expect(plainMulti.map(\.title) == ["a", "b"])
        let titledMulti = choices(of: ["type": "array", "items": ["anyOf": [["const": "x", "title": "Ex"]]]])
        #expect(titledMulti.map(\.value) == ["x"])
        #expect(titledMulti.map(\.title) == ["Ex"])

        #expect(choices(of: "not-an-object").isEmpty)
    }

    @Test("roots at 2025-11-25: server request and list-changed notification")
    @available(*, deprecated, message: "Tests the deprecated roots API (SEP-2577)")
    func rootsHandshake() async throws {
        let server = await makeDemoServer(configuration: .handshake)
        let changed = Flag()
        await server.addNotificationHandler(for: RootsListChangedNotification.self) { _ in await changed.set() }
        let workspace = Workspace()
        let client = try await connectWithRoots(transport: try await start(server), workspace: workspace)
        #expect(await eventually { await changed.isSet })
        #expect(try await server.listRoots().map(\.uri) == ["file:///Users/me/project", "file:///Users/me/scratch"])
        await client.disconnect()
        await server.stop()
    }

    @Test("a tool that asks for roots")
    @available(*, deprecated, message: "Uses the deprecated roots API (SEP-2577)")
    func rootsInputRequired() async throws {
        let server = await makeDemoServer()
        let workspace = Workspace()
        let client = try await connectWithRoots(transport: try await start(server), workspace: workspace)
        let content = try await client.callTool(name: "where").content
        #expect(texts(content) == ["file:///Users/me/project", "file:///Users/me/scratch"])
        await client.disconnect()
        await server.stop()
    }

    @Test("sampling handler answers the server")
    @available(*, deprecated, message: "Uses the deprecated sampling API (SEP-2577)")
    func sampling() async throws {
        let server = await makeDemoServer()
        let client = try await connectWithSampling(transport: try await start(server))
        let content = try await client.callTool(name: "summarize").content
        #expect(texts(content) == ["Summary of 14 characters"])
        await client.disconnect()
        await server.stop()
    }

    @Test("elicitation handler answers form and URL requests")
    func elicitation() async throws {
        let server = await makeDemoServer()
        let client = try await connectWithElicitation(transport: try await start(server))
        let deployed = try await client.callTool(name: "deploy").content
        #expect(texts(deployed) == ["deployed"])
        let opened = try await client.callTool(name: "open-docs").content
        #expect(texts(opened) == ["accept"])
        #expect(try await callAfterURLElicitation(client).map(\.url) == ["https://example.com/connect"])
        await client.disconnect()
        await server.stop()
    }

    @Test("URL elicitation snippet handles metadata without losing the URL")
    func elicitationWithMetadata() async throws {
        let server = await makeDemoServer(configuration: .handshake)
        let data: Value = ["elicitations": [[
            "mode": "url", "elicitationId": "calendar", "url": "https://example.com/connect",
            "message": "Sign in", "_meta": [:],
        ]]]
        await server.setHandler(for: CallTool.self) { _, _ in
            throw MCPError.serverError(code: -32042, message: "Connect your calendar", data: data)
        }
        let client = try await connectWithElicitation(transport: try await start(server))
        #expect(try await callAfterURLElicitation(client).map(\.url) == ["https://example.com/connect"])
        #expect(describe(MCPError.serverError(code: -32042, message: "Connect your calendar", data: data))
                == "open [\"https://example.com/connect\"] first")
        await client.disconnect()
        await server.stop()
    }

    // MARK: Multi round-trip

    @Test("the automatic loop uses the same handlers at both eras", arguments: bothEras)
    func multiRoundTrip(mode: Client.ProtocolMode) async throws {
        let server = await makeDemoServer(configuration: mode == .handshake ? .handshake : .default)
        let (client, content) = try await deployWithConfirmation(transport: try await start(server))
        #expect(texts(content) == ["deployed"])
        #expect(await client.connectionInfo?.isStateless == (mode != .handshake))
        await client.disconnect()
        await server.stop()
    }

    @Test("the manual loop retries with responses and state")
    func multiRoundTripManual() async throws {
        let server = await makeDemoServer()
        let result = try await deployManually(transport: try await start(server))
        #expect(result.resultType == .complete)
        #expect(texts(result.content) == ["deployed"])
        await server.stop()
    }

    @Test("with the loop disabled, callTool throws for input-required results")
    func multiRoundTripDisabled() async throws {
        let server = await makeDemoServer()
        let client = Client(
            name: "test", version: "1.0", capabilities: [.elicitation],
            configuration: [.automatic, .multiRoundTrip(.disabled)])
        try await client.connect(transport: try await start(server))
        await #expect(throws: MCPError.self) {
            _ = try await client.callTool(name: "deploy")
        }
        await client.disconnect()
        await server.stop()
    }

    // MARK: Notifications and subscriptions

    @Test("list-changed handlers refetch at both eras", arguments: bothEras)
    func listChanged(mode: Client.ProtocolMode) async throws {
        let (server, client) = try await connected(mode)
        let cache = ToolCache()
        await watchToolList(client, cache: cache)
        if mode != .handshake {
            // The handler opened a listen stream in the background.
            #expect(await eventually { await server.openSubscriptionCount == 1 })
        }
        try await server.notify(ToolListChangedNotification.message())
        #expect(await eventually { await cache.refreshes == 1 })
        #expect(await cache.tools.contains { $0.name == "echo" })
        await client.disconnect()
        await server.stop()
    }

    @Test("prompt and resource list-changed handlers refetch at both eras", arguments: bothEras)
    func promptAndResourceListChanged(mode: Client.ProtocolMode) async throws {
        let server = await makeDemoServer()
        let client = Client(
            name: "test", version: "1.0",
            configuration: Client.Configuration(protocolMode: mode))
        let prompts = PromptCache()
        let resources = ResourceCache()
        await watchPromptsAndResources(client, prompts: prompts, resources: resources)
        try await client.connect(transport: try await start(server))
        if mode != .handshake {
            // The handlers opened a listen stream in the background.
            #expect(await eventually { await server.openSubscriptionCount == 1 })
        }
        try await server.notify(PromptListChangedNotification.message())
        try await server.notify(ResourceListChangedNotification.message())
        #expect(
            await eventually {
                let promptRefreshes = await prompts.refreshes
                let resourceRefreshes = await resources.refreshes
                return promptRefreshes == 1 && resourceRefreshes == 1
            })
        #expect(await prompts.prompts.contains { $0.name == "greeting" })
        #expect(await resources.resources.contains { $0.uri == "file:///notes.txt" })
        await client.disconnect()
        await server.stop()
    }

    @Test("listen returns the honored filter")
    func listen() async throws {
        let (server, client) = try await connected(.automatic)
        let honored = try await listenForChanges(client)
        #expect(honored == [.toolsListChanged, .resources(["file:///notes.txt"])])
        await client.disconnect()
        await server.stop()
    }

    @Test("listen requires 2026-07-28")
    func listenHandshake() async throws {
        let (server, client) = try await connected(.handshake)
        await #expect(throws: MCPError.self) { _ = try await listenForChanges(client) }
        await client.disconnect()
        await server.stop()
    }

    @Test("resource subscriptions at both eras", arguments: bothEras)
    func subscribeResource(mode: Client.ProtocolMode) async throws {
        let (server, client) = try await connected(mode)
        let subscribed = try await watchNotes(client)
        #expect(subscribed == ["file:///notes.txt"])
        #expect(await client.subscribedResourceURIs.isEmpty)
        await client.disconnect()
        await server.stop()
    }

    // MARK: Logging, cancellation, progress

    @Test("log messages reach the handler at 2025-11-25")
    @available(*, deprecated, message: "Tests the deprecated logging API (SEP-2577)")
    func logging() async throws {
        let (server, client) = try await connected(.handshake)
        let inbox = LogInbox()
        try await receiveLogs(client, into: inbox)
        try await server.log(level: .info, logger: "indexer", data: "started")
        #expect(await eventually { await inbox.lines.count == 1 })
        await client.disconnect()
        await server.stop()
    }

    @Test("setLoggingLevel changes the _meta level at 2026-07-28")
    @available(*, deprecated, message: "Uses the deprecated logging API (SEP-2577)")
    func loggingStateless() async throws {
        let (server, client) = try await connected(.automatic)
        try await receiveLogs(client, into: LogInbox())
        #expect(await client.logLevel == .info)
        #expect(client.configuration.logLevel == nil)
        await client.disconnect()
        await server.stop()
    }

    @Test("cancelRequest ends the call with CancellationError", arguments: bothEras)
    func cancel(mode: Client.ProtocolMode) async throws {
        let (server, client) = try await connected(mode)
        #expect(try await cancelLongCall(client, timeout: .milliseconds(100)))
        await client.disconnect()
        await server.stop()
    }

    @Test("progress notifications carry the request's token", arguments: bothEras)
    func progress(mode: Client.ProtocolMode) async throws {
        let (server, client) = try await connected(mode)
        let updates = ProgressInbox()
        let content = try await callWithProgress(client, into: updates)
        #expect(texts(content) == ["indexed"])
        #expect(await updates.values == [1, 2])
        await client.disconnect()
        await server.stop()
    }

    // MARK: Batching, capabilities, errors

    @Test("a batch of tool calls at 2025-11-25")
    func batch() async throws {
        let (server, client) = try await connected(.handshake)
        let results = try await callInBatch(client)
        #expect(results.map { texts($0.content) } == [["one"], ["two"], ["three"]])
        await client.disconnect()
        await server.stop()
    }

    @Test("capabilities and extensions")
    func capabilities() async throws {
        let server = await makeDemoServer()
        let (client, extensions) = try await connectWithCapabilities(transport: try await start(server))
        #expect(extensions?["com.example/audit"] != nil)
        #expect(await client.capabilities.extensions?["com.example/audit"] == ["level": "full"])
        await client.disconnect()
        await server.stop()
    }

    @Test("errors decode into MCPError cases", arguments: bothEras)
    func errors(mode: Client.ProtocolMode) async throws {
        let (server, client) = try await connected(mode)
        do {
            _ = try await client.readResource(uri: "file:///missing.txt")
            Issue.record("readResource should fail")
        } catch {
            #expect(describe(error) == "no resource at file:///missing.txt")
        }
        #expect(describe(CancellationError()).hasPrefix("not an MCP error"))
        await client.disconnect()
        await server.stop()
    }

    // MARK: Tasks

    @Test("tasks: callTool returns the task's result at both eras", arguments: bothEras)
    func tasks(mode: Client.ProtocolMode) async throws {
        let taskManager = TaskManager(configuration: [.pollInterval(.milliseconds(10))])
        let server: Server
        if mode == .handshake {
            let handshakeServer = Server(
                name: "reports", version: "1.0.0", capabilities: [.tools], configuration: .handshake)
            await handshakeServer.serveTasks(with: taskManager)
            await handshakeServer.setHandler(for: ListTools.self) { _, _ in
                [
                    Tool(
                        name: "report", description: "Builds a report", inputSchema: ["type": "object"],
                        execution: .taskOptional)
                ]
            }
            await handshakeServer.setHandler(for: CallTool.self) { params, context in
                guard params.name == "report" else { throw MCPError.invalidParams("Unknown tool: \(params.name)") }
                return try await context.runAsTask { task in
                    let answer = try await task.requestElicitation(
                        message: "Include drafts?",
                        requestedSchema: Elicitation.RequestedSchema(properties: ["drafts": ["type": "boolean"]], requiredProperties: ["drafts"]))
                    let drafts = answer.action == .accept && answer.content?["drafts"]?.boolValue == true
                    return .text(drafts ? "Report with drafts" : "Report")
                }
            }
            server = handshakeServer
        } else {
            server = await makeReportServer(tasks: taskManager)
        }
        let (client, content) = try await buildReport(transport: try await start(server))
        #expect(await client.connectionInfo?.isStateless == (mode != .handshake))
        #expect(texts(content) == ["Report with drafts"])
        let (id, result) = try await followReport(client: client)
        #expect(id != nil)
        #expect(texts(result.content) == ["Report with drafts"])
        await client.disconnect()
        await server.stop()
    }
}

@Suite("Client skill snippets")
struct ClientSkillSnippetTests {
    @Test("A skill loaded and its template read", arguments: bothEras)
    func refunds(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "billing", version: "1", capabilities: [.resources])
        await server.serveSkills(from: InMemorySkillCatalog([try makeRefundsSkill()]))
        let client = Client(name: "test", version: "1.0", configuration: Client.Configuration(protocolMode: mode))
        try await client.connect(transport: try await start(server))
        let answer = try #require(try await answerRefund(client))
        #expect(answer.contains("Answer with the template") && answer.contains("your refund is on its way"))
        await client.disconnect()
        await server.stop()
    }
}

@Suite("Client MCP Apps snippets")
struct ClientAppSnippetTests {
    @Test("The host gets the model's tools and the views", arguments: bothEras)
    func host(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "weather", version: "1", capabilities: [.tools])
        let view = try UIResource(
            uri: "ui://weather/view", name: "view", html: "<html>view</html>",
            ui: UIResourceMetadata(prefersBorder: true))
        await server.serveAppResources([view])
        var shown = Tool(name: "show", description: "Shows", inputSchema: ["type": "object"])
        shown.ui = UIToolMetadata(resourceURI: view.uri)
        var hidden = Tool(name: "hidden", description: "For the view", inputSchema: ["type": "object"])
        hidden.ui = UIToolMetadata(resourceURI: view.uri, visibility: [.app])
        let plain = Tool(name: "plain", description: "Text only", inputSchema: ["type": "object"])
        let tools = [shown, hidden, plain]
        await server.setHandler(for: ListTools.self) { _, context in
            // The host declares the extension in both eras.
            ListTools.Result(context.clientUISettings == UIExtensionSettings() ? tools : [])
        }
        let capabilities = await makeAppHost().capabilities
        let client = Client(
            name: "host", version: "1.0", capabilities: capabilities, configuration: Client.Configuration(protocolMode: mode))
        try await client.connect(transport: try await start(server))
        let (model, views) = try await appTools(client)
        #expect(model.map(\.name) == ["show", "plain"])
        #expect(views.keys.sorted() == ["hidden", "show"])
        #expect(views["show"]?.html == "<html>view</html>")
        #expect(views["show"]?.ui?.prefersBorder == true)
        await client.disconnect()
        await server.stop()
    }
}

#if HTTPClient
/// Answers every request with the same Server Card, or 404 for a path other
/// than /mcp/server-card.
private final class FixedCardProtocol: URLProtocol {
    static let card = ServerCard(
        name: "com.example/weather", version: "1.2.0", description: "Current weather for a city.",
        remotes: [
            ServerCard.Remote(
                type: .streamableHTTP, url: "https://{tenant}.example.com/mcp",
                variables: ["tenant": ServerCard.Input(isRequired: true)], supportedProtocolVersions: ["2026-07-28"])
        ])

    private let lock = NSLock()
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let found = request.url?.path == "/mcp/server-card"
        let body = found ? ((try? JSONEncoder().encode(Self.card)) ?? Data()) : Data()
        let response = HTTPURLResponse(
            url: request.url!, statusCode: found ? 200 : 404, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": ServerCard.mediaType])!
        // swift-corelibs-foundation traps when a stopped protocol calls its client.
        guard !lock.withLock({ stopped }) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { lock.withLock { stopped = true } }
}
#endif

@Suite("Client Server Card snippets")
struct ClientServerCardSnippetTests {
    #if HTTPClient
    @Test("Read a card, fill in its URL, and check it against the live server")
    func serverCard() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixedCardProtocol.self]
        let card = try await readCard(
            of: URL(string: "https://example.com/mcp")!, session: URLSession(configuration: configuration))
        #expect(card == FixedCardProtocol.card)
        #expect(try connectionURL(from: card, tenant: "acme")?.absoluteString == "https://acme.example.com/mcp")

        let (server, client) = try await connected(.automatic)
        defer { Task { await client.disconnect(); await server.stop() } }
        // The demo server has another name and version than the card.
        #expect(try await checkCard(card, with: client).map(\.field) == [.name, .version])
    }
    #endif

    @Test("Timeouts and retries client snippets")
    func timeoutsAndRetriesSnippets() async throws {
        let configured = makeResilientClient()
        #expect(configured.configuration.connectTimeout == .seconds(10))
        #expect(
            configured.configuration.requestTimeout
                == RequestTimeout(.seconds(30), resetsOnProgress: true, maximumTotalDuration: .seconds(120)))
        #expect(configured.configuration.retryPolicy == .exponentialBackoff(maximumAttempts: 3))

        let (server, client) = try await connected(.automatic)
        defer { Task { await client.disconnect(); await server.stop() } }
        let result = try await callWithTimeoutAndRetry(client, timeout: .seconds(30))
        #expect(texts(result.content) == ["again"])
    }
}
