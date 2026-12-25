import Foundation
import Testing

@testable import MCP
@testable import ServerSnippets

// Runs the snippets of docs/server.md against a client over an in-memory
// pair, in both protocol eras.

private let eras: [Client.ProtocolMode] = [.handshake, .automatic]

private func connect(
    _ server: Server,
    mode: Client.ProtocolMode,
    name: String = "probe",
    capabilities: Client.Capabilities = [],
    configuration: Client.Configuration? = nil,
    configure: (Client) async -> Void = { _ in }
) async throws -> Client {
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)
    var config = configuration ?? Client.Configuration()
    config.protocolMode = mode
    let client = Client(name: name, version: "1.0", capabilities: capabilities, configuration: config)
    await configure(client)
    try await client.connect(transport: clientTransport)
    return client
}

private func text(_ content: [ContentBlock]) -> String? {
    content.first?.textValue
}

private func code(of body: () async throws -> Void) async -> MCPError.Code? {
    do {
        try await body()
        return nil
    } catch let error as MCPError {
        return error.code
    } catch {
        return nil
    }
}

private actor Inbox<T: Sendable> {
    private(set) var items: [T] = []
    func add(_ item: T) { items.append(item) }
}

/// The answer a test client gives to the next elicitation.
private actor ElicitationAnswer {
    private(set) var result: CreateElicitation.Result = .decline
    func set(_ result: CreateElicitation.Result) { self.result = result }
}

@Suite("Server snippets")
struct ServerSnippetTests {
    @Test("Tools: list, call, isError, protocol errors and structured content", arguments: eras)
    func tools(mode: Client.ProtocolMode) async throws {
        let server = makeServer()
        await registerToolList(on: server)
        await registerToolCall(on: server)
        let client = try await connect(server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        let tools = try await client.listTools().tools
        #expect(tools.map(\.name) == ["get_weather", "get_forecast", "run_query"])

        let ok = try await client.callTool(name: "get_weather", arguments: ["city": "Paris"])
        #expect(text(ok.content) == "18 degrees (metric), clear, in Paris")
        #expect(!ok.isError)

        let failed = try await client.callTool(name: "get_weather")
        #expect(failed.isError)

        #expect(await code { _ = try await client.callTool(name: "nope") } == -32602)

        let forecast = try await client.perform(
            CallTool.request(CallTool.Parameters(name: "get_forecast", arguments: ["city": "Lyon"]))
        )
        #expect(forecast.structuredContent?.objectValue?["city"] == "Lyon")
        #expect(text(forecast.content)?.contains("\"celsius\"") == true)
    }

    @Test("High-level tools, prompts, and resources snippets", arguments: eras)
    func highLevelRegistration(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "high-level", version: "1.0")
        let forecastReg = await registerHighLevelTools(on: server)
        let promptReg = await registerHighLevelPrompt(on: server)
        try await registerHighLevelResources(on: server)

        let client = try await connect(server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        let weather = try await client.callTool(name: "get_weather", arguments: ["city": "Cork"])
        #expect(text(weather.content) == "18 degrees (metric), clear, in Cork")
        let forecast = try await client.callTool(name: "get_forecast", arguments: ["city": "Lyon"])
        #expect(forecast.structuredContent?.objectValue?["city"] == "Lyon")
        #expect(text(forecast.content)?.contains("\"celsius\"") == true)

        let prompt = try await client.getPrompt(name: "code_review", arguments: ["language": "Swift"])
        #expect(prompt.messages.first == .user(.text("Review this Swift change. Focus on correctness.")))

        let readme = try await client.readResource(uri: "file:///project/README.md")
        #expect(readme.contents.first?.body == .text("# Project\n"))
        let nested = try await client.readResource(uri: "file:///project/src/App.swift")
        #expect(nested.contents.first?.body == .text("Contents of src/App.swift"))

        await forecastReg.remove()
        await promptReg.remove()
        #expect(try await client.listTools().tools.map(\.name) == ["get_weather"])
        #expect(try await client.listPrompts().prompts.isEmpty)
    }

    @Test("Tools: content blocks and header annotations")
    func toolContentAndHeaders() async throws {
        let result = chartResult(png: Data([1, 2, 3]))
        #expect(result.content.count == 4)
        #expect(try headerFields(of: [weatherTool, queryTool]) == ["get_weather": [], "run_query": ["Mcp-Param-Region"]])

        let invalid = Tool(
            name: "bad",
            inputSchema: ["type": "object", "properties": ["x": ["type": "object", "x-mcp-header": "X"]]])
        #expect(throws: Tool.HeaderParameter.AnnotationError.self) { try headerFields(of: [invalid]) }

        // Stateless tools/list leaves the invalid tool out; handshake lists it.
        for (mode, count) in [(Client.ProtocolMode.handshake, 2), (.automatic, 1)] {
            let server = Server(name: "headers", version: "1.0", capabilities: [.tools])
            await server.setHandler(for: ListTools.self) { _, _ in [queryTool, invalid] }
            let client = try await connect(server, mode: mode)
            #expect(try await client.listTools().tools.count == count)
            await client.disconnect()
            await server.stop()
        }
    }

    @Test("Prompts: arguments and errors", arguments: eras)
    func prompts(mode: Client.ProtocolMode) async throws {
        let server = makeServer()
        await registerPrompts(on: server)
        let client = try await connect(server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        #expect(try await client.listPrompts().prompts == [reviewPrompt])
        let prompt = try await client.getPrompt(name: "code_review", arguments: ["language": "Swift"])
        #expect(prompt.description == "Review of a Swift change")
        #expect(prompt.messages.first == .user(.text("Review this Swift change. Focus on correctness.")))
        #expect(await code { _ = try await client.getPrompt(name: "code_review") } == -32602)
        #expect(reviewMessages(diff: "-a\n+b", screenshot: Data([1])).count == 4)
    }

    @Test("Resources: list, templates, text, binary and not found", arguments: eras)
    func resources(mode: Client.ProtocolMode) async throws {
        let server = makeServer()
        await registerResources(on: server)
        let client = try await connect(server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        #expect(try await client.listResources().resources.count == 2)
        #expect(try await client.listResourceTemplates().templates.first?.uriTemplate == "file:///project/{path}")
        let readme = try await client.readResource(uri: "file:///project/README.md").contents
        #expect(readme.first?.body == .text("# Project\n"))
        let logo = try await client.readResource(uri: "file:///project/logo.png").contents
        #expect(logo.first?.body == .blob(Data([0x89, 0x50, 0x4E, 0x47])))
        let file = try await client.readResource(uri: "file:///project/notes.txt").contents
        #expect(file.first?.body == .text("Contents of notes.txt"))
        do {
            _ = try await client.readResource(uri: "other://x")
            Issue.record("Expected resourceNotFound")
        } catch let error as MCPError {
            #expect(error.code == -32602)
            #expect(error.data == ["uri": "other://x"])
        }
    }

    @Test("Resources: subscriptions in both eras")
    func resourceSubscriptions() async throws {
        // Handshake: the handlers see resources/subscribe.
        let server = makeServer()
        let watched = WatchedResources()
        await registerSubscriptions(on: server, watched: watched)
        let legacy = try await connect(server, mode: .handshake)
        try await legacy.subscribeToResource(uri: "file:///project/README.md")
        #expect(await watched.uris == ["file:///project/README.md"])
        try await legacy.unsubscribeFromResource(uri: "file:///project/README.md")
        #expect(await watched.uris.isEmpty)
        await legacy.disconnect()
        await server.stop()

        // 2026-07-28: subscriptions/listen, served by the SDK.
        let stateless = makeServer()
        let inbox = Inbox<String>()
        let client = try await connect(stateless, mode: .automatic) { client in
            await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { await inbox.add($0.params.uri) }
        }
        defer { Task { await client.disconnect(); await stateless.stop() } }
        #expect(await client.connectionInfo?.isStateless == true)
        try await client.subscribeToResource(uri: "file:///project/README.md")
        try await resourceDidChange("file:///project/other.md", on: stateless)
        try await resourceDidChange("file:///project/README.md", on: stateless)
        #expect(await eventually { await inbox.items == ["file:///project/README.md"] })
    }

    @Test("List-changed notifications reach both eras")
    func listChanged() async throws {
        for mode in eras {
            let (server, catalog) = await makeDynamicServer()
            let inbox = Inbox<String>()
            let client = try await connect(server, mode: mode)
            await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in await inbox.add("tools") }
            if await client.connectionInfo?.isStateless == true {
                let subscription = try await client.listen(for: [.toolsListChanged])
                #expect(subscription.notifications.toolsListChanged)
            }
            try await catalog.add(weatherTool)
            #expect(await eventually { await !inbox.items.isEmpty })
            #expect(try await client.listTools().tools.map(\.name) == ["get_weather"])
            await client.disconnect()
            await server.stop()
        }
    }

    @Test("Prompt and resource list-changed notifications reach both eras")
    func promptAndResourceListChanged() async throws {
        for mode in eras {
            let server = makeDynamicContentServer()
            let inbox = Inbox<String>()
            let client = try await connect(server, mode: mode)
            await client.addNotificationHandler(for: PromptListChangedNotification.self) { _ in
                await inbox.add("prompts")
            }
            await client.addNotificationHandler(for: ResourceListChangedNotification.self) { _ in
                await inbox.add("resources")
            }
            if await client.connectionInfo?.isStateless == true {
                let subscription = try await client.listen(for: [.promptsListChanged, .resourcesListChanged])
                #expect(subscription.notifications.promptsListChanged)
                #expect(subscription.notifications.resourcesListChanged)
            }
            try await promptListDidChange(on: server)
            try await resourceListDidChange(on: server)
            #expect(await eventually { Set(await inbox.items) == ["prompts", "resources"] })
            await client.disconnect()
            await server.stop()
        }
    }

    @Test("Multi round-trip: one handler serves both eras", arguments: eras)
    func multiRoundTrip(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "deployer", version: "1.0", capabilities: [.tools])
        await registerDeployTool(on: server)
        let client = try await connect(server, mode: mode, capabilities: [.elicitation]) { client in
            await client.setElicitationHandler { _, _ in .accept(["confirm": true]) }
        }
        defer { Task { await client.disconnect(); await server.stop() } }

        let result = try await client.callTool(name: "deploy", arguments: ["environment": "production"])
        #expect(text(result.content) == "Deployed build-1234 to production")
    }

    @Test("Multi round-trip: several requests in one round", arguments: eras)
    @available(*, deprecated, message: "Tests the deprecated roots and sampling APIs (SEP-2577)")
    func multiRoundTripSeveral(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "workspace", version: "1.0", capabilities: [.tools])
        await server.setHandler(for: CallTool.self) { params, _ in summarizeWorkspace(params) }
        let client = try await connect(
            server, mode: mode, capabilities: [.sampling, .roots]
        ) { client in
            await client.withRootsHandler { [Root(uri: "file:///work", name: "work")] }
            await client.withSamplingHandler { _ in
                CreateSamplingMessage.Result(model: "test-model", role: .assistant, content: .text("ok"))
            }
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(text(try await client.callTool(name: "summarize").content) == "1 roots. Model: test-model")
    }

    @Test("Multi round-trip: sampling with tools", arguments: eras)
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func multiRoundTripSamplingTools(mode: Client.ProtocolMode) async throws {
        for maxRounds in [4, 1] {
            let server = Server(name: "travel", version: "1.0", capabilities: [.tools])
            await server.setHandler(for: CallTool.self) { params, _ in try adviseTravel(params, maxRounds: maxRounds) }
            let choices = Inbox<String>()
            let client = try await connect(
                server, mode: mode, capabilities: [.sampling(tools: true)]
            ) { client in
                await client.withSamplingHandler { params in
                    await choices.add(params.toolChoice?.mode.rawValue ?? "-")
                    // Call the tool first; answer once the result is there.
                    if case .toolResult(let result)? = params.messages.last?.content.blocks.first,
                        let weather = result.content.first?.textValue
                    {
                        return CreateSamplingMessage.Result(
                            model: "m", role: .assistant, content: .text("Go to \(weather)"), stopReason: .endTurn)
                    }
                    if params.toolChoice?.mode == CreateSamplingMessage.ToolChoice.Mode.none {
                        return CreateSamplingMessage.Result(
                            model: "m", role: .assistant, content: .text("Either"), stopReason: .endTurn)
                    }
                    return CreateSamplingMessage.Result(
                        model: "m", role: .assistant,
                        content: .single(
                            .toolUse(Sampling.ToolUseContent(id: "1", name: "get_weather", input: ["city": "Paris"]))),
                        stopReason: .toolUse)
                }
            }
            let answer = text(try await client.callTool(name: "advise").content)
            if maxRounds == 1 {
                #expect(answer == "Either")
                #expect(await choices.items == ["none"])
            } else {
                #expect(answer == "Go to Paris: 18°C, partly cloudy")
                #expect(await choices.items == ["-", "-"])
            }
            await client.disconnect()
            await server.stop()
        }
    }

    @Test("Multi round-trip: capability checks")
    func multiRoundTripCapabilities() async throws {
        let server = Server(name: "deployer", version: "1.0", capabilities: [.tools])
        await registerDeployTool(on: server)
        let client = try await connect(server, mode: .automatic)
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(await code { _ = try await client.callTool(name: "deploy") } == -32021)

        let checked = Server(name: "checked", version: "1.0", capabilities: [.tools])
        await checked.setHandler(for: CallTool.self) { _, context in confirmation("Proceed?", context: context) }
        let other = try await connect(checked, mode: .automatic)
        defer { Task { await other.disconnect(); await checked.stop() } }
        #expect(try await other.callTool(name: "x").isError)
    }

    @Test("Multi round-trip: state protection variants")
    func requestStateProtection() async throws {
        let key = { Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }) }
        let servers: [(Server, (String) -> Bool)] = [
            (try makeClusteredServer(currentKey: key(), previousKey: key(), authenticatedUser: { _ in nil }), { $0.hasPrefix("v1.") }),
            (makeServerWithStoredState(), { UUID(uuidString: $0) != nil }),
            (makeServerWithPlainState(), { $0 == "build-1234" }),
        ]
        for (server, expectedToken) in servers {
            await registerDeployTool(on: server)
            let client = try await connect(
                server, mode: .automatic, capabilities: [.elicitation],
                configuration: [.multiRoundTrip(.disabled)])
            let first = try await client.perform(CallTool.request(CallTool.Parameters(name: "deploy")))
            guard case .requests(_, let state) = first.inputRequirement else {
                Issue.record("Expected input-required requests, got \(String(describing: first.inputRequirement))")
                await client.disconnect()
                await server.stop()
                continue
            }
            let token = try #require(state)
            #expect(expectedToken(token))
            let second = try await client.perform(
                CallTool.request(
                    CallTool.Parameters(
                        name: "deploy",
                        inputResponses: ["confirm": .elicitation(.accept(["confirm": true]))],
                        requestState: token)))
            #expect(text(second.content) == "Deployed build-1234 to staging")
            await client.disconnect()
            await server.stop()
        }
    }

    @Test("Requests to the client work at handshake only", arguments: eras)
    func serverRequests(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "cleaner", version: "1.0", capabilities: [.tools])
        await registerCleanTool(on: server)
        let client = try await connect(server, mode: mode, capabilities: [.elicitation]) { client in
            await client.setElicitationHandler { _, _ in .accept(["confirm": true]) }
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        if await client.connectionInfo?.isStateless == true {
            #expect(await code { _ = try await client.callTool(name: "clean") } == -32600)
        } else {
            #expect(text(try await client.callTool(name: "clean").content) == "true")
        }
    }

    @Test("Form elicitation snippet checks the answer", arguments: eras)
    func reportToolElicitation(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "reports", version: "1.0", capabilities: [.tools])
        await registerReportTool(on: server)
        let answer = ElicitationAnswer()
        let client = try await connect(server, mode: mode, capabilities: [.elicitation]) { client in
            await client.setElicitationHandler { _, _ in await answer.result }
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        if await client.connectionInfo?.isStateless == true {
            #expect(await code { _ = try await client.callTool(name: "report") } == -32600)
            return
        }

        await answer.set(.accept(["title": "Q4 Report", "pages": 12]))
        #expect(text(try await client.callTool(name: "report").content) == "Q4 Report: 12 pages as pdf")
        await answer.set(.accept(["title": "Q4 Report", "pages": 12, "format": "html"]))
        #expect(text(try await client.callTool(name: "report").content) == "Q4 Report: 12 pages as html")

        let invalid: [[String: Value]] = [
            ["title": "Q", "pages": 12],  // shorter than `minLength`
            ["title": "Q4 Report", "pages": 99],  // above `maximum`
            ["title": "Q4 Report"],  // a required field is missing
            ["title": "Q4 Report", "pages": 12, "format": "docx"],  // not in `enum`
            ["title": "Q4 Report", "pages": 12, "format": 123],  // not a string
        ]
        for content in invalid {
            await answer.set(.accept(content))
            #expect(try await client.callTool(name: "report").isError, "\(content)")
        }

        await answer.set(.decline)
        #expect(text(try await client.callTool(name: "report").content) == "Cancelled")
    }

    @Test("A JSON Schema 2020-12 tool is listed unchanged", arguments: eras)
    func jsonSchemaTool(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "orders", version: "1.0", capabilities: [.tools])
        await server.setHandler(for: ListTools.self) { _, _ in [orderTool] }
        let client = try await connect(server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }
        let listed = try await client.listTools().tools
        #expect(listed.map(\.name) == ["create_order"])
        // `$schema`, `$defs` and `$ref` arrive as written.
        #expect(listed.first?.inputSchema == orderTool.inputSchema)
    }

    @Test("Schema validation snippet: invalid arguments become a tool error", arguments: eras)
    func schemaValidation(mode: Client.ProtocolMode) async throws {
        let server = await makeValidatingServer()
        let client = try await connect(server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }
        let valid = try await client.callTool(
            name: "create_order", arguments: ["shipping": ["street": "Main St 1", "city": "Berlin"]])
        #expect(!valid.isError)
        #expect(text(valid.content) == "Order created")
        let invalid = try await client.callTool(name: "create_order", arguments: [:])
        #expect(invalid.isError)
        #expect(text(invalid.content) == "Invalid arguments for tool 'create_order': /: missing shipping")
    }

    @Test("Roots are fetched once in a handler, and again after they changed")
    @available(*, deprecated, message: "Tests the deprecated roots API (SEP-2577)")
    func rootsInHandler() async throws {
        let server = Server(name: "cleaner", version: "1.0", capabilities: [.tools])
        let cache = RootsCache()
        await watchRoots(on: server, cache: cache)
        await registerRootsTool(on: server, roots: cache)
        let fetches = Inbox<Bool>()
        let client = try await connect(
            server, mode: .handshake, capabilities: [.roots(listChanged: true)]
        ) { client in
            await client.withRootsHandler {
                await fetches.add(true)
                return [Root(uri: "file:///work", name: "work")]
            }
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(text(try await client.callTool(name: "roots").content) == "1 roots")
        #expect(text(try await client.callTool(name: "roots").content) == "1 roots")
        #expect(await fetches.items.count == 1)
        try await client.notifyRootsChanged()
        #expect(
            await eventually {
                _ = try? await client.callTool(name: "roots")
                return await fetches.items.count == 2
            })
    }

    @Test("RootsCache keeps no roots fetched before an invalidation")
    @available(*, deprecated, message: "Tests the deprecated roots API (SEP-2577)")
    func rootsCacheInvalidation() async throws {
        let server = Server(name: "cleaner", version: "1.0", capabilities: [.tools])
        let cache = RootsCache()
        let fetches = Inbox<Bool>()
        let release = Inbox<Bool>()
        let client = try await connect(server, mode: .handshake, capabilities: [.roots]) { client in
            await client.withRootsHandler {
                await fetches.add(true)
                // The first fetch waits until the cache was invalidated.
                if await fetches.items.count == 1 {
                    _ = await eventually { await !release.items.isEmpty }
                }
                return [Root(uri: "file:///work", name: "work")]
            }
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        let first = Task { try await cache.roots(of: server) }
        #expect(await eventually { await fetches.items.count == 1 })
        await cache.invalidate()
        await release.add(true)
        _ = try await first.value
        _ = try await cache.roots(of: server)
        #expect(await fetches.items.count == 2)
    }

    @Test("Cacheable results: configuration and handler hints")
    func caching() async throws {
        for mode in eras {
            let server = makeCachingServer()
            await registerToolList(on: server)
            await registerCachedRead(on: server)
            let client = try await connect(server, mode: mode)
            let tools = try await client.perform(ListTools.request())
            let read = try await client.perform(ReadResource.request(ReadResource.Parameters(uri: "test://a")))
            if await client.connectionInfo?.isStateless == true {
                #expect(tools.timeToLive == .seconds(60) && tools.cacheScope == .public)
            } else {
                #expect(tools.timeToLive == nil && tools.cacheScope == nil)
            }
            // A handler's own hints are sent in both eras.
            #expect(read.timeToLive == .seconds(1) && read.cacheScope == .private)
            await client.disconnect()
            await server.stop()
        }
    }

    @Test("Completion", arguments: eras)
    func completion(mode: Client.ProtocolMode) async throws {
        let server = makeServerWithExtension()
        await registerCompletions(on: server)
        let client = try await connect(server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }
        let languages = try await client.complete(promptName: "code_review", argumentName: "language", argumentValue: "s")
        #expect(languages.completion.values == ["swift"])
        let files = try await client.complete(
            resourceURI: "file:///project/{path}", argumentName: "path", argumentValue: "p")
        #expect(files.completion.values == ["Package.swift"])
        #expect(await client.connectionInfo?.capabilities.extensions?[auditExtension] == ["retentionDays": 30])
    }

    @Test("High-level completion snippet", arguments: eras)
    func highLevelCompletion(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "completions", version: "1.0")
        await registerHighLevelCompletions(on: server)
        let client = try await connect(server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }
        let languages = try await client.complete(
            promptName: "code_review", argumentName: "language", argumentValue: "s")
        #expect(languages.completion.values == ["swift"])
        let files = try await client.complete(
            resourceURI: "file:///project/{path}", argumentName: "path", argumentValue: "p")
        #expect(files.completion.values == ["Package.swift"])
    }

    @Test("Logging honors the level of each era", arguments: eras)
    @available(*, deprecated, message: "Tests the deprecated logging API (SEP-2577)")
    func logging(mode: Client.ProtocolMode) async throws {
        let server = await makeLoggingServer()
        let inbox = Inbox<LogLevel>()
        let client = try await connect(server, mode: mode) { client in
            await client.addNotificationHandler(for: LogMessageNotification.self) { await inbox.add($0.params.level) }
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        try await client.setLoggingLevel(.warning)
        _ = try await client.callTool(name: "work")
        #expect(await eventually { await inbox.items == [.error] })
    }

    @Test("Handler context reports the era", arguments: eras)
    func handlerContext(mode: Client.ProtocolMode) async throws {
        let server = makeServer()
        await server.setHandler(for: CallTool.self) { _, context in
            .text(describeCaller(context))
        }
        let client = try await connect(server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }
        let description = try #require(text(try await client.callTool(name: "whoami").content))
        let expected = await client.connectionInfo?.isStateless == true ? "2026-07-28 (stateless)" : "2025-11-25 (handshake)"
        #expect(description.contains(expected))
        #expect(description.contains("client: probe"))
        let plain = Server.HandlerContext(requestID: 1, method: CallTool.name)
        #expect(bearerToken(from: plain) == nil)
    }

    @Test("Pagination", arguments: eras)
    func pagination(mode: Client.ProtocolMode) async throws {
        let server = makeServer()
        let tools = (0..<120).map { Tool(name: "tool\($0)") }
        await registerPagedTools(on: server, tools: tools)
        let client = try await connect(server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        var names: [String] = []
        var cursor: String?
        repeat {
            let page = try await client.listTools(cursor: cursor)
            names += page.tools.map(\.name)
            cursor = page.nextCursor
        } while cursor != nil
        #expect(names == tools.map(\.name))
        #expect(await code { _ = try await client.listTools(cursor: "bogus") } == -32602)
    }

    @Test("Lifecycle: admission check, cancelled serve, strict handshake-only server")
    func lifecycle() async throws {
        let blockedServer = makeAdmittedServer()
        let (blockedClientTransport, blockedServerTransport) = InMemoryTransport.makePair()
        let running = Task { try await serve(blockedServer, on: blockedServerTransport) }
        #expect(await eventually { await blockedServer.completionWaiterCount == 1 })
        let blocked = Client(name: "blocked-client", version: "1.0", configuration: .handshake)
        #expect(await code { _ = try await blocked.connect(transport: blockedClientTransport) } == -32600)
        running.cancel()
        _ = await running.result

        // Cancelling serve returns once the server is stopped: its transport is disconnected,
        // so the client's sends fail.
        let server = makeAdmittedServer()
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let serving = Task { try await serve(server, on: serverTransport) }
        #expect(await eventually { await server.completionWaiterCount == 1 })
        let connected = Client(name: "client", version: "1.0", configuration: .handshake)
        try await connected.connect(transport: clientTransport)
        serving.cancel()
        if case .failure(let error) = await serving.result {
            Issue.record("serve threw \(error)")
        }
        await #expect(throws: MCPError.connectionClosed) {
            try await clientTransport.send(Data("{}".utf8))
        }
        await connected.disconnect()

        // A handshake-only server: an automatic client falls back to initialize.
        let legacy = makeHandshakeOnlyServer()
        await registerToolList(on: legacy)
        let client = try await connect(legacy, mode: .automatic)
        defer { Task { await client.disconnect(); await legacy.stop() } }
        #expect(await client.connectionInfo?.isStateless == false)
        #expect(try await client.listTools().tools.count == 3)
    }

    // MARK: Tasks

    @Test("Tasks: the report tool runs as a task, and inline for a client without tasks", arguments: eras)
    func tasks(mode: Client.ProtocolMode) async throws {
        for configured in [true, false] {
            let server = await makeReportServer(tasks: TaskManager(configuration: [.pollInterval(.milliseconds(10))]))
            let client = try await connect(
                server, mode: mode, capabilities: [.elicitation],
                configuration: configured
                    ? [.tasks(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported)] : .default
            ) { client in
                await client.setElicitationHandler { _, _ in .accept(["drafts": true]) }
            }
            _ = try await client.listTools()
            if !configured, mode != .handshake {
                // Inline at 2026-07-28 the work cannot ask for input.
                #expect(await code { _ = try await client.callTool(name: "report") } == -32021)
            } else {
                let submission = try await client.submitToolCall(name: "report")
                let isTask: Bool = if case .task = submission { true } else { false }
                #expect(isTask == configured, "configured: \(configured)")
                #expect(text(try await client.callTool(name: "report").content) == "Report with drafts")
            }
            await client.disconnect()
            await server.stop()
        }
    }

    @Test("Tasks: a principal binds tasks to callers; an external job completes its task")
    func taskManagerAndExternalJob() async throws {
        let manager = makeTaskManager { request in request.value(forHeader: "Authorization") }
        #expect(manager.configuration.maximumActiveTasksPerPrincipal == 10)
        #expect(manager.bindsPrincipals)
        let context = Server.HandlerContext(
            requestID: 1, method: CallTool.name, httpRequest: HTTPRequest(method: "POST", headers: ["Authorization": "alice"]))
        #expect(await manager.owner(of: context) == "alice")

        let jobs = TaskManager()
        let server = Server(name: "jobs", version: "1", capabilities: [.tools])
        await server.serveTasks(with: jobs)
        await server.setHandler(for: ListTools.self) { _, _ in
            [Tool(name: "export", inputSchema: [:], execution: .taskRequired)]
        }
        await server.setHandler(for: CallTool.self) { params, context in
            try await startExternalJob(params.name, context: context, manager: jobs) { name, done in
                Task { await done("\(name) exported") }
            }
        }
        let client = try await connect(
            server, mode: .automatic,
            configuration: [.tasks(minimumPollInterval: .milliseconds(5))])
        #expect(text(try await client.callTool(name: "export").content) == "export exported")
        await client.disconnect()
        await server.stop()
    }
}

@Suite("Server Card snippets")
struct ServerCardSnippetTests {
    @Test("The card is answered before the MCP endpoint")
    func serverCard() async throws {
        let card = try makeServerCard()
        let mcp = StatelessHTTPServerTransport()
        let response = await route(
            HTTPRequest(method: "GET", headers: [:], body: nil, path: "/mcp/server-card"), card: card, mcp: mcp)
        #expect(response.statusCode == 200)
        let served = try JSONDecoder().decode(ServerCard.self, from: try #require(response.bodyData))
        #expect(served.name == "com.example/weather")
        #expect(served.remotes?.first?.url == "https://mcp.example.com/mcp")
        // Other requests go to the MCP endpoint, which serves only POST.
        let other = await route(HTTPRequest(method: "GET", headers: [:], body: nil, path: "/mcp"), card: card, mcp: mcp)
        #expect(other.statusCode == 405)
    }
}

@Suite("MCP Apps snippets")
struct AppSnippetTests {
    @Test("The view is listed and read; the tool refers to it; the result has text", arguments: eras)
    func weatherApp(mode: Client.ProtocolMode) async throws {
        let server = try await makeWeatherAppServer()
        let client = try await connect(server, mode: mode)
        let tools = try await client.listTools().tools
        #expect(tools.map(\.name) == ["get_weather", "refresh_dashboard"])
        #expect(tools.map(\.isVisibleToModel) == [true, false])
        let uri = try #require(tools.first?.ui?.resourceURI)
        #expect(try await client.listResources().resources.map(\.uri) == [uri])
        let view = try await client.readAppResource(uri: uri)
        #expect(view.html.hasPrefix("<!DOCTYPE html>"))
        #expect(view.contentSecurityPolicy.contains("connect-src 'self' https://api.weather.example"))
        let result = try await client.callTool(name: "get_weather", arguments: ["city": "Paris"])
        #expect(text(result.content) == "Paris: sunny, 21 °C")
        #expect(result.structuredContent?.objectValue?["celsius"] == 21)
        let capabilities = try #require(await client.connectionInfo?.capabilities)
        #expect(capabilities.extensions?[ExtensionID.ui] == [:])
        await client.disconnect()
        await server.stop()
    }
}

@Suite("Skill snippets")
struct SkillSnippetTests {
    @Test("Skills from a directory: listed, loaded and read", arguments: eras)
    func directory(mode: Client.ProtocolMode) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("skills-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let skill = root.appendingPathComponent("pdf-processing")
        try FileManager.default.createDirectory(
            at: skill.appendingPathComponent("references"), withIntermediateDirectories: true)
        try Data("---\nname: pdf-processing\ndescription: Fill PDF forms\n---\n".utf8)
            .write(to: skill.appendingPathComponent("SKILL.md"))
        try Data("Fields".utf8).write(to: skill.appendingPathComponent("references/FORMS.md"))
        try Data("not a skill".utf8).write(to: root.appendingPathComponent("README.md"))

        let server = try await makeSkillsServer(directory: root)
        let client = try await connect(server, mode: mode)
        let skills = try await client.listSkills().skills
        #expect(skills.map(\.uri) == ["skill://pdf-processing/SKILL.md"])
        let loaded = try await client.loadSkill(try #require(skills.first))
        #expect(try await loaded.read(path: "references/FORMS.md") == Data("Fields".utf8))
        let directory = try await client.readResourceDirectory(uri: "skill://pdf-processing")
        #expect(directory.resources.map(\.name) == ["SKILL.md", "references"])
        await client.disconnect()
        await server.stop()
    }

    @Test("A package in memory and a generated skill", arguments: eras)
    func packageAndCatalog(mode: Client.ProtocolMode) async throws {
        let refunds = try makeRefundsSkill()
        #expect(refunds.skill.uri == "skill://acme/billing/refunds/SKILL.md")

        let server = Server(name: "reports", version: "1", capabilities: [.resources])
        await server.serveSkills(from: DailyReportSkill())
        let client = try await connect(server, mode: mode)
        #expect(try await client.listSkills().skills.isEmpty)
        let entry = try await client.getSkill(uri: DailyReportSkill.uri).skill
        #expect(entry.resources == .dynamic)
        await #expect(throws: SkillVerificationError.self) { try await client.loadSkill(entry) }
        let loaded = try await client.loadSkill(entry, options: Client.SkillLoadingOptions(allowsDynamic: true))
        #expect(loaded.content.contains("Sales:"))
        await client.disconnect()
        await server.stop()
    }
}
