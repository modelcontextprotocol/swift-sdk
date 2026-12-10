import Foundation
import Logging
import Testing

@testable import MCP

private func makeListenServer(
    capabilities: Server.Capabilities = .init(
        prompts: .init(listChanged: true), resources: .init(subscribe: true, listChanged: true),
        tools: .init(listChanged: true))
) -> Server {
    Server(info: .init(name: "listen", version: "1.0"), capabilities: capabilities)
}

/// Connects a stateless client to `server` over an in-memory pair.
private func connect(
    _ server: Server, mode: Client.ProtocolMode = .automatic
) async throws -> Client {
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)
    let client = Client(info: .init(name: "probe", version: "1.0"), configuration: .init(protocolMode: mode))
    try await client.connect(transport: clientTransport)
    return client
}

/// Collects notifications of one type with their subscription id.
private actor Inbox {
    var received: [(method: String, subscriptionID: ID?)] = []
    func add(_ method: String, _ id: ID?) { received.append((method, id)) }
    var methods: [String] { received.map(\.method) }
}

/// Holds callers of ``wait()`` until ``open()``.
private actor Gate {
    private(set) var isWaiting = false
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        isWaiting = true
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

private struct TimedOut: Error {}

/// Runs `body`, throwing ``TimedOut`` when it has not finished after
/// `limit`; a body that never returns is abandoned.
private func within<T: Sendable>(
    _ limit: Duration = .seconds(5), _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    let (outcomes, outcome) = AsyncStream<Result<T, Swift.Error>>.makeStream()
    let work = Task {
        do { outcome.yield(.success(try await body())) } catch { outcome.yield(.failure(error)) }
    }
    let timer = Task {
        try? await Task.sleep(for: limit)
        outcome.yield(.failure(TimedOut()))
    }
    defer {
        work.cancel()
        timer.cancel()
    }
    for await result in outcomes { return try result.get() }
    throw TimedOut()
}

/// Connects a stateless client through `transport`, answering
/// `server/discover` with `capabilities`.
private func connect(_ transport: ListenScript, capabilities: String) async throws -> Client {
    let client = Client(info: .init(name: "probe", version: "1.0"), configuration: .init(protocolMode: .automatic))
    let connecting = Task { try await client.connect(transport: transport) }
    let discover = try await transport.message(1)
    try await transport.reply(
        to: discover,
        #""result":{"supportedVersions":["2026-07-28"],"capabilities":\#(capabilities),"resultType":"complete"}"#)
    _ = try await within { try await connecting.value }
    return client
}

private func resourceSubscriptions(of listen: [String: Value]) -> Value? {
    listen["params"]?.objectValue?["notifications"]?.objectValue?["resourceSubscriptions"]
}

@Suite("Subscription Tests", .timeLimit(.minutes(2)))
struct SubscriptionTests {
    @Test("listen is acknowledged with the subset the server supports")
    func testAcknowledgement() async throws {
        let server = makeListenServer(capabilities: .init(tools: .init(listChanged: true)))
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        let subscription = try await client.listen(
            for: .init(
                toolsListChanged: true, promptsListChanged: true, resourcesListChanged: true,
                resourceSubscriptions: ["test://a"]))
        #expect(subscription.notifications == SubscriptionFilter(toolsListChanged: true))
        await subscription.cancel()
    }

    @Test("Notifications reach listen streams that requested them, tagged with the stream id")
    func testDelivery() async throws {
        let server = makeListenServer()
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        let inbox = Inbox()
        await client.addNotificationHandler(for: ToolListChangedNotification.self) { message in
            await inbox.add(ToolListChangedNotification.name, message.meta?.subscriptionID)
        }
        await client.addNotificationHandler(for: PromptListChangedNotification.self) { message in
            await inbox.add(PromptListChangedNotification.name, message.meta?.subscriptionID)
        }
        await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { message in
            await inbox.add(message.params.uri, message.meta?.subscriptionID)
        }

        let subscription = try await client.listen(
            for: .init(toolsListChanged: true, resourceSubscriptions: ["test://watched"]))
        try await server.notify(PromptListChangedNotification.message())
        try await server.notify(ResourceUpdatedNotification.message(.init(uri: "test://other")))
        try await server.notify(ResourceUpdatedNotification.message(.init(uri: "test://watched")))
        try await server.notify(ToolListChangedNotification.message())

        // The handlers also open the automatic list-change stream; look at this one only.
        @Sendable func onStream() async -> [String] {
            await inbox.received.filter { $0.subscriptionID == subscription.id }.map(\.method)
        }
        #expect(await eventually { await onStream().count == 2 })
        #expect(await onStream() == ["test://watched", ToolListChangedNotification.name])
        await subscription.cancel()
    }

    @Test("Cancelling a subscription ends the server's stream")
    func testCancel() async throws {
        let server = makeListenServer()
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        let subscription = try await client.listen(for: .init(toolsListChanged: true))
        #expect(await server.openSubscriptionCount == 1)
        await subscription.cancel()
        #expect(await eventually { await server.openSubscriptionCount == 0 })
        await #expect(throws: CancellationError.self) { try await subscription.waitUntilFinished() }
    }

    @Test("closeSubscriptions ends streams with the listen result")
    func testGracefulClose() async throws {
        let server = makeListenServer()
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        let subscription = try await client.listen(for: .init(toolsListChanged: true))
        await server.closeSubscriptions()
        try await subscription.waitUntilFinished()
        #expect(await server.openSubscriptionCount == 0)
    }

    @Test("stop() ends listen streams with their result before it closes the transport")
    func testStopSendsResults() async throws {
        let server = makeListenServer()
        let client = try await connect(server)
        defer { Task { await client.disconnect() } }

        let subscription = try await client.listen(for: .init(toolsListChanged: true))
        await server.stop()
        try await within(.seconds(2)) { try await subscription.waitUntilFinished() }
        #expect(await server.openSubscriptionCount == 0)
    }

    @Test("A listen stream still being authorized when the server stops is refused")
    func testStopRefusesPendingListen() async throws {
        let gate = Gate()
        let server = makeListenServer()
        await server.setSubscriptionAuthorizer { filter, _ in
            await gate.wait()
            return filter
        }
        let transport = MockTransport()
        try await server.start(transport: transport)
        await transport.queue(
            data: Data(
                #"{"jsonrpc":"2.0","id":1,"method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
                    .utf8))
        #expect(await eventually { await gate.isWaiting })

        // stop() does not wait for the authorizer, and the stream does not
        // open on the stopped server once it returns.
        try await within(.seconds(2)) { await server.stop() }
        await gate.open()
        #expect(await eventually { await server.listenRequestCount == 0 })
        #expect(await server.openSubscriptionCount == 0)
        #expect(!(await transport.sentMessages.contains { $0.contains("notifications/subscriptions/acknowledged") }))
    }

    @Test("Restarting a server clears stale listenRequests and guards removal by connectionGeneration")
    func testRestartClearsStaleListenRequestsAndGuardsRemoval() async throws {
        actor AuthorizerTracker {
            private var callCount = 0
            private(set) var firstFinished = false
            func nextCall() -> Int {
                callCount += 1
                return callCount
            }
            func markFirstFinished() { firstFinished = true }
        }

        let gate = Gate()
        defer { Task { await gate.open() } }
        let tracker = AuthorizerTracker()
        let server = makeListenServer()
        defer { Task { await server.stop() } }
        await server.setSubscriptionAuthorizer { filter, _ in
            if await tracker.nextCall() == 1 {
                await gate.wait()
                await tracker.markFirstFinished()
            }
            return filter
        }

        // First connection: queue listen request with id 1 and stop while its authorizer is blocked.
        let transport1 = MockTransport()
        try await server.start(transport: transport1)
        await transport1.queue(
            data: Data(
                #"{"jsonrpc":"2.0","id":1,"method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
                    .utf8))
        #expect(await eventually { await gate.isWaiting })
        let oldListenTask = try #require(await server.listenRequestTask(for: 1))

        try await within(.seconds(30)) { await server.stop() }
        // Stale listenRequests entry must be cleared on teardown even before the old authorizer resumes.
        #expect(await server.listenRequestCount == 0)

        // Second connection on the same restarted server reuses id 1.
        let (peer2, serverEnd2) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd2)
        try await peer2.connect()
        defer { Task { await peer2.disconnect() } }
        var messages2 = await peer2.receive().makeAsyncIterator()
        try await peer2.send(
            Data(
                #"{"jsonrpc":"2.0","id":1,"method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
                    .utf8))
        let ack = try JSONDecoder().decode(Value.self, from: try #require(try await messages2.next()))
        #expect(ack.objectValue?["method"] == .string(SubscriptionsAcknowledgedNotification.name))
        #expect(await server.listenRequestCount == 1)
        #expect(await server.openSubscriptionCount == 1)

        // Release the first connection's blocked authorizer and wait for its handleRequest task to finish.
        await gate.open()
        try await within(.seconds(30)) { await oldListenTask.value }
        #expect(await tracker.firstFinished)
        #expect(await server.listenRequestCount == 1)
        #expect(await server.openSubscriptionCount == 1)

        // Stopping the second connection must still await listenRequests[1] and deliver its result.
        try await within(.seconds(30)) { await server.stop() }
        let result = try JSONDecoder().decode(Value.self, from: try #require(try await messages2.next()))
        #expect(result.objectValue?["id"] == 1)
        #expect(result.objectValue?["result"] != nil)
        #expect(await server.listenRequestCount == 0)
        await peer2.disconnect()
    }

    @Test("Restarting a server guards untrackStarting() removal of stale listenRequests")
    func testRestartGuardsUntrackStartingListenRequests() async throws {
        actor GatedHTTPContextTransport: Transport {
            nonisolated let logger = Logger(label: "mcp.test.listen-context-gated") { _ in SwiftLogNoOpLogHandler() }
            private let stream: AsyncThrowingStream<Data, Swift.Error>
            private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
            private let gate: Gate

            init(gate: Gate) {
                self.gate = gate
                (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
            }

            func connect() async throws {}
            func disconnect() async { continuation.finish() }
            func send(_ data: Data, options: TransportSendOptions) async throws {}
            func receive() -> AsyncThrowingStream<Data, Swift.Error> { stream }

            func queue(_ json: String) {
                continuation.yield(Data(json.utf8))
            }

            func httpRequest(for id: ID) async -> HTTPRequest? {
                await gate.wait()
                return nil
            }
        }

        let gate = Gate()
        defer { Task { await gate.open() } }
        let server = makeListenServer()
        defer { Task { await server.stop() } }

        // First connection: suspend inside handleRequest before handlerTask registration via httpRequest(for:).
        let transport1 = GatedHTTPContextTransport(gate: gate)
        try await server.start(transport: transport1)
        await transport1.queue(
            #"{"jsonrpc":"2.0","id":1,"method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#)
        #expect(await eventually { await gate.isWaiting })
        let oldListenTask = try #require(await server.listenRequestTask(for: 1))

        try await within(.seconds(30)) { await server.stop() }
        #expect(await server.listenRequestCount == 0)

        // Second connection on the same restarted server reuses id 1.
        let (peer2, serverEnd2) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd2)
        try await peer2.connect()
        defer { Task { await peer2.disconnect() } }
        var messages2 = await peer2.receive().makeAsyncIterator()
        try await peer2.send(
            Data(
                #"{"jsonrpc":"2.0","id":1,"method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
                    .utf8))
        let ack = try JSONDecoder().decode(Value.self, from: try #require(try await messages2.next()))
        #expect(ack.objectValue?["method"] == .string(SubscriptionsAcknowledgedNotification.name))
        #expect(await server.listenRequestCount == 1)

        // Releasing httpRequest(for:) causes connection 1's handleRequest to exit through untrackStarting().
        await gate.open()
        try await within(.seconds(30)) { await oldListenTask.value }
        #expect(await server.listenRequestCount == 1)
        #expect(await server.openSubscriptionCount == 1)

        // Stopping connection 2 must still await listenRequests[1] and deliver its result.
        try await within(.seconds(30)) { await server.stop() }
        let result = try JSONDecoder().decode(Value.self, from: try #require(try await messages2.next()))
        #expect(result.objectValue?["id"] == 1)
        #expect(result.objectValue?["result"] != nil)
        #expect(await server.listenRequestCount == 0)
        await peer2.disconnect()
    }

    /// Opens a listen stream with id `listen-1` from a raw peer; returns
    /// the peer's transport and an iterator of what the server sends.
    private func rawListen(_ server: Server) async throws -> (
        InMemoryTransport, AsyncThrowingStream<Data, Swift.Error>.AsyncIterator
    ) {
        let (peer, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        try await peer.connect()
        var messages = await peer.receive().makeAsyncIterator()
        try await peer.send(
            Data(
                #"{"jsonrpc":"2.0","id":"listen-1","method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
                    .utf8))
        let ack = try JSONDecoder().decode(Value.self, from: try #require(try await messages.next()))
        #expect(ack.objectValue?["method"] == .string(SubscriptionsAcknowledgedNotification.name))
        return (peer, messages)
    }

    @Test("A stream the server closes gets its result, then notifications/cancelled for the listen id")
    func testGracefulCloseSendsCancelled() async throws {
        let server = makeListenServer()
        var (peer, messages) = try await rawListen(server)
        await server.closeSubscriptions()

        let result = try JSONDecoder().decode(Value.self, from: try #require(try await messages.next()))
        #expect(result.objectValue?["id"] == "listen-1")
        #expect(result.objectValue?["result"] != nil)
        let cancelled = try JSONDecoder().decode(Value.self, from: try #require(try await messages.next()))
        #expect(cancelled.objectValue?["method"] == .string(CancelledNotification.name))
        #expect(cancelled.objectValue?["params"]?.objectValue?["requestId"] == "listen-1")

        // Nothing else follows: the next message answers a later request.
        try await peer.send(Data(#"{"jsonrpc":"2.0","id":"after","method":"ping"}"#.utf8))
        let next = try JSONDecoder().decode(Value.self, from: try #require(try await messages.next()))
        #expect(next.objectValue?["id"] == "after")
        await peer.disconnect()
        await server.stop()
    }

    @Test("A stream the client cancels gets no result and no notifications/cancelled")
    func testClientCancelSendsNothing() async throws {
        let server = makeListenServer()
        var (peer, messages) = try await rawListen(server)
        try await peer.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"listen-1"}}"#.utf8))
        #expect(await eventually { await server.openSubscriptionCount == 0 })

        try await peer.send(Data(#"{"jsonrpc":"2.0","id":"after","method":"ping"}"#.utf8))
        let next = try JSONDecoder().decode(Value.self, from: try #require(try await messages.next()))
        #expect(next.objectValue?["id"] == "after")
        await peer.disconnect()
        await server.stop()
    }

    @Test("Over the stateless HTTP transport the end of the response is the teardown")
    func testGracefulCloseOverHTTPSendsNoCancelled() async throws {
        let server = makeListenServer()
        let transport = StatelessHTTPServerTransport(keepAliveInterval: nil)
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let response = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                    HTTPHeaderName.protocolVersion: "2026-07-28", MCPRequestHeaders.method: "subscriptions/listen",
                ],
                body: Data(
                    #"{"jsonrpc":"2.0","id":"listen-1","method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
                        .utf8)))
        guard case .stream(let events) = response.body else {
            Issue.record("expected an SSE stream, got \(response.statusCode)")
            return
        }
        var text = ""
        for try await chunk in events {
            text += String(decoding: chunk, as: UTF8.self)
            if text.contains(SubscriptionsAcknowledgedNotification.name) { await server.closeSubscriptions() }
        }
        #expect(text.contains(#""result""#))
        #expect(!text.contains(CancelledNotification.name))
    }

    @Test("listen requires a stateless connection")
    func testHandshakeRejected() async throws {
        let server = makeListenServer()
        let client = try await connect(server, mode: .handshake)
        defer { Task { await client.disconnect(); await server.stop() } }

        await #expect(throws: MCPError.self) { try await client.listen(for: .init(toolsListChanged: true)) }
    }

    @Test("List changes are sent on the connection only to handshake sessions")
    func testNotifyByEra() async throws {
        for (mode, expected) in [(Client.ProtocolMode.handshake, 1), (.automatic, 0)] {
            let server = makeListenServer()
            let client = try await connect(server, mode: mode)
            let inbox = Inbox()
            await client.addNotificationHandler(for: ToolListChangedNotification.self) { message in
                await inbox.add(ToolListChangedNotification.name, message.meta?.subscriptionID)
            }
            try await server.notify(ToolListChangedNotification.message())
            // A later request flushes any notification sent before it.
            try await client.ping()
            #expect(await inbox.received.filter { $0.subscriptionID == nil }.count == expected)
            await client.disconnect()
            await server.stop()
        }
    }

    @Test("Filter and acknowledgement encode with spec member names")
    func testWire() throws {
        let filter = SubscriptionFilter(toolsListChanged: true, resourceSubscriptions: ["test://a"])
        expectWire(
            try Value(encoding: filter),
            matches: try wireJSON(#"{"toolsListChanged":true,"resourceSubscriptions":["test://a"]}"#))
        var meta = Metadata()
        meta.subscriptionID = .number(7)
        let ack = Message<SubscriptionsAcknowledgedNotification>(
            .init(notifications: filter),
            meta: meta)
        expectWire(
            try Value(encoding: ack),
            matches: try wireJSON(
                #"{"method":"notifications/subscriptions/acknowledged","params":{"notifications":{"toolsListChanged":true,"resourceSubscriptions":["test://a"]},"_meta":{"io.modelcontextprotocol/subscriptionId":7}}}"#
            ))
    }

    @Test("SubscriptionFilter omits false flags on the wire, defaults missing/null to false, and rejects non-booleans")
    func testFilterFlagCodec() throws {
        let decoder = JSONDecoder()

        #expect(try wireString(SubscriptionFilter()) == "{}")
        #expect(
            try wireString(
                SubscriptionFilter(
                    toolsListChanged: false,
                    promptsListChanged: false,
                    resourcesListChanged: false)) == "{}")
        #expect(
            try wireString(
                SubscriptionFilter(
                    toolsListChanged: true,
                    promptsListChanged: false,
                    resourcesListChanged: true))
                == #"{"resourcesListChanged":true,"toolsListChanged":true}"#)
        #expect(
            try wireString(SubscriptionFilter(promptsListChanged: true))
                == #"{"promptsListChanged":true}"#)

        for json in [
            "{}",
            #"{"toolsListChanged":false,"promptsListChanged":false,"resourcesListChanged":false}"#,
            #"{"toolsListChanged":null,"promptsListChanged":null,"resourcesListChanged":null}"#,
        ] {
            let decoded = try decoder.decode(SubscriptionFilter.self, from: Data(json.utf8))
            #expect(decoded.toolsListChanged == false)
            #expect(decoded.promptsListChanged == false)
            #expect(decoded.resourcesListChanged == false)
        }

        let allTrue = try decoder.decode(
            SubscriptionFilter.self,
            from: Data(#"{"toolsListChanged":true,"promptsListChanged":true,"resourcesListChanged":true}"#.utf8))
        #expect(allTrue.toolsListChanged == true)
        #expect(allTrue.promptsListChanged == true)
        #expect(allTrue.resourcesListChanged == true)

        for key in ["toolsListChanged", "promptsListChanged", "resourcesListChanged"] {
            for bad in [#""yes""#, "1"] {
                let json = #"{"\#(key)":\#(bad)}"#
                #expect(throws: DecodingError.self) {
                    try decoder.decode(SubscriptionFilter.self, from: Data(json.utf8))
                }
            }
        }
    }

    @Test("A stream receives a resource or task event only for the same code points")
    func testEventsMatchExactly() {
        // U+00C5, and A with U+030A: equal as Swift strings, different on the wire.
        let (precomposed, decomposed) = ("test://\u{C5}", "test://A\u{30A}")
        let (kelvin, kelvinSign) = ("task-K", "task-\u{212A}")
        let filter = SubscriptionFilter(resourceSubscriptions: [precomposed], taskIDs: [kelvin])
        #expect(SubscriptionEvent.resourceUpdated(uri: precomposed).matches(filter))
        #expect(!SubscriptionEvent.resourceUpdated(uri: decomposed).matches(filter))
        #expect(SubscriptionEvent.task(id: kelvin, snapshot: [:]).matches(filter))
        #expect(!SubscriptionEvent.task(id: kelvinSign, snapshot: [:]).matches(filter))

        let resources: Set = [ExactString(precomposed)]
        let tasks: Set = [ExactString(kelvin)]
        #expect(SubscriptionEvent.resourceUpdated(uri: precomposed).matches(filter, resources: resources, tasks: tasks))
        #expect(!SubscriptionEvent.resourceUpdated(uri: decomposed).matches(filter, resources: resources, tasks: tasks))
        #expect(SubscriptionEvent.task(id: kelvin, snapshot: [:]).matches(filter, resources: resources, tasks: tasks))
        #expect(!SubscriptionEvent.task(id: kelvinSign, snapshot: [:]).matches(filter, resources: resources, tasks: tasks))
    }

    @Test("subscriptions/listen keeps canonically equivalent resource URIs and task IDs")
    func testCheckedDeduplicatesByExactCodePoints() async throws {
        let manager = TaskManager()
        let (kelvinTask, signTask) = ("task-K", "task-\u{212A}")
        for id in [signTask, kelvinTask] {
            try await manager.store.insert(
                TaskRecord(
                    id: id, owner: nil, protocolVersion: Version.v2026_07_28, method: CallTool.name,
                    createdAt: Date(), timeToLive: nil, pollInterval: .milliseconds(10), status: .working))
        }
        let server = makeListenServer()
        await server.serveTasks(with: manager)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(
            info: .init(name: "probe", version: "1.0"),
            capabilities: .init(extensions: [ExtensionID.tasks: [:]]),
            configuration: .init(protocolMode: .automatic))
        defer { Task { await client.disconnect(); await server.stop() } }

        let inbox = Inbox()
        await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { message in
            await inbox.add(message.params.uri, message.meta?.subscriptionID)
        }
        try await client.connect(transport: clientTransport)

        let (precomposed, decomposed) = ("file:///caf\u{E9}", "file:///cafe\u{301}")
        let subscription = try await client.listen(
            for: .init(resourceSubscriptions: [precomposed, decomposed], taskIDs: [signTask, kelvinTask]))
        let honoredURIs = try #require(subscription.notifications.resourceSubscriptions)
        #expect(honoredURIs.map(ExactString.init) == [ExactString(precomposed), ExactString(decomposed)])
        let honoredTasks = try #require(subscription.notifications.taskIDs)
        #expect(honoredTasks.map(ExactString.init) == [ExactString(signTask), ExactString(kelvinTask)])

        try await server.notify(ResourceUpdatedNotification.message(.init(uri: precomposed)))
        try await server.notify(ResourceUpdatedNotification.message(.init(uri: decomposed)))
        #expect(
            await eventually {
                let uris = await inbox.received.filter { $0.subscriptionID == subscription.id }.map(\.method)
                return uris.map(ExactString.init) == [ExactString(precomposed), ExactString(decomposed)]
            })
        await subscription.cancel()
    }

    @Test("Client 2026-07-28 resource subscriptions track canonically equivalent URIs separately")
    func testClientResourceSubscriptionsMatchExactly() async throws {
        let server = makeListenServer()
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "probe", version: "1.0"), configuration: .init(protocolMode: .automatic))
        defer { Task { await client.disconnect(); await server.stop() } }

        let inbox = Inbox()
        await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { message in
            await inbox.add(message.params.uri, message.meta?.subscriptionID)
        }
        try await client.connect(transport: clientTransport)

        let (precomposed, decomposed) = ("test://\u{C5}", "test://A\u{30A}")
        try await client.subscribeToResource(uri: precomposed)
        try await client.subscribeToResource(uri: decomposed)
        #expect(await client.subscribedResources.map(ExactString.init) == [ExactString(precomposed), ExactString(decomposed)])

        try await server.notify(ResourceUpdatedNotification.message(.init(uri: precomposed)))
        try await server.notify(ResourceUpdatedNotification.message(.init(uri: decomposed)))
        #expect(
            await eventually {
                let uris = await inbox.methods.map(ExactString.init)
                return uris.contains(ExactString(precomposed)) && uris.contains(ExactString(decomposed))
            })

        // Unsubscribing one spelling keeps the other subscribed.
        try await client.unsubscribeFromResource(uri: precomposed)
        #expect(await client.subscribedResources.map(ExactString.init) == [ExactString(decomposed)])
        #expect(
            await eventually {
                await client.notificationStream?.notifications.resourceSubscriptions?.map(ExactString.init)
                    == [ExactString(decomposed)]
            })
        #expect(await eventually { await server.openSubscriptionCount == 1 })
        let countBefore = await inbox.methods.count
        try await server.notify(ResourceUpdatedNotification.message(.init(uri: precomposed)))
        try await server.notify(ResourceUpdatedNotification.message(.init(uri: decomposed)))
        #expect(
            await eventually {
                let added = await inbox.methods.dropFirst(countBefore).map(ExactString.init)
                return added.contains(ExactString(decomposed))
            })
        let addedAfterUnsubscribe = await inbox.methods.dropFirst(countBefore).map(ExactString.init)
        #expect(!addedAfterUnsubscribe.contains(ExactString(precomposed)))

        // Replacing one spelling with a canonically equivalent one reopens the stream.
        try await client.unsubscribeFromResource(uri: decomposed)
        try await client.subscribeToResource(uri: precomposed)
        #expect(await client.subscribedResources.map(ExactString.init) == [ExactString(precomposed)])
        let countBeforeSwap = await inbox.methods.count
        try await server.notify(ResourceUpdatedNotification.message(.init(uri: precomposed)))
        #expect(
            await eventually {
                let added = await inbox.methods.dropFirst(countBeforeSwap).map(ExactString.init)
                return added.contains(ExactString(precomposed))
            })
    }

    // MARK: Automatic streams

    @Test("Handlers for list changes open a background listen stream")
    func testAutomaticListChangeStream() async throws {
        let server = makeListenServer()
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "probe", version: "1.0"), configuration: .init(protocolMode: .automatic))
        defer { Task { await client.disconnect(); await server.stop() } }

        let inbox = Inbox()
        await client.addNotificationHandler(for: ToolListChangedNotification.self) { message in
            await inbox.add(ToolListChangedNotification.name, message.meta?.subscriptionID)
        }
        try await client.connect(transport: clientTransport)
        #expect(await eventually { await server.openSubscriptionCount == 1 })
        try await server.notify(ToolListChangedNotification.message())
        #expect(await eventually { await inbox.methods == [ToolListChangedNotification.name] })
        #expect(await inbox.received.first?.subscriptionID != nil)

        // A new handler widens the stream; the old one is closed.
        await client.addNotificationHandler(for: PromptListChangedNotification.self) { message in
            await inbox.add(PromptListChangedNotification.name, message.meta?.subscriptionID)
        }
        #expect(
            await eventually {
                try? await server.notify(PromptListChangedNotification.message())
                return await inbox.methods.contains(PromptListChangedNotification.name)
            })
        #expect(await eventually { await server.openSubscriptionCount == 1 })

        await client.disconnect()
        #expect(await eventually { await server.openSubscriptionCount == 0 })
    }

    @Test("No automatic stream when the server does not send list changes")
    func testNoAutomaticStreamWithoutCapability() async throws {
        let server = makeListenServer(capabilities: .init(tools: .init()))
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }
        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
        try await client.ping()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await server.openSubscriptionCount == 0)
    }

    @Test("Resource subscriptions share one background stream at 2026-07-28")
    func testResourceSubscriptions() async throws {
        let server = makeListenServer()
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        let inbox = Inbox()
        await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { message in
            await inbox.add(message.params.uri, message.meta?.subscriptionID)
        }
        try await client.subscribeToResource(uri: "test://a")
        try await client.subscribeToResource(uri: "test://a")
        try await client.subscribeToResource(uri: "test://b")
        #expect(await client.subscribedResourceURIs == ["test://a", "test://b"])
        #expect(await eventually { await server.openSubscriptionCount == 1 })

        try await server.notify(ResourceUpdatedNotification.message(.init(uri: "test://a")))
        try await server.notify(ResourceUpdatedNotification.message(.init(uri: "test://c")))
        #expect(await eventually { await inbox.methods == ["test://a"] })
        try await Task.sleep(for: .milliseconds(50))
        #expect(await inbox.methods == ["test://a"])

        try await client.unsubscribeFromResource(uri: "test://a")
        try await client.unsubscribeFromResource(uri: "test://a")
        #expect(await eventually {
            await client.notificationStream?.notifications.resourceSubscriptions == ["test://b"]
        })
        #expect(await client.subscribedResourceURIs == ["test://b"])
        #expect(await eventually { await server.openSubscriptionCount == 1 })

        // A stream the server ends is forgotten; subscribing reopens it before the retry does.
        await server.closeSubscriptions()
        #expect(await eventually { await client.subscribedResourceURIs.isEmpty })
        try await client.subscribeToResource(uri: "test://b")
        #expect(await client.subscribedResourceURIs == ["test://b"])
        #expect(await eventually { await server.openSubscriptionCount == 1 })
    }

    @Test("subscribeToResource fails when the server does not send resource updates")
    func testResourceSubscriptionUnsupported() async throws {
        let server = makeListenServer(capabilities: .init(resources: .init(listChanged: true)))
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }
        await #expect(throws: MCPError.self) { try await client.subscribeToResource(uri: "test://a") }
        #expect(await client.subscribedResourceURIs.isEmpty)
        #expect(await eventually { await server.openSubscriptionCount == 0 })
    }

    @Test("subscribedResourceURIs lists handshake subscriptions until unsubscribe or disconnect")
    func testHandshakeSubscribedResourceURIs() async throws {
        let server = makeListenServer()
        await server.setHandler(for: SubscribeToResource.self) { _, _ in .init() }
        await server.setHandler(for: UnsubscribeFromResource.self) { _, _ in .init() }
        let client = try await connect(server, mode: .handshake)
        defer { Task { await server.stop() } }

        try await client.subscribeToResource(uri: "test://a")
        #expect(await client.subscribedResourceURIs == ["test://a"])
        try await client.unsubscribeFromResource(uri: "test://a")
        #expect(await client.subscribedResourceURIs.isEmpty)

        try await client.subscribeToResource(uri: "test://a")
        #expect(await client.subscribedResourceURIs == ["test://a"])
        await client.disconnect()
        #expect(await client.subscribedResourceURIs.isEmpty)
    }

    @Test("Handshake subscriptions keep canonically equivalent URIs distinct")
    func testHandshakeSubscriptionsMatchExactScalars() async throws {
        let server = makeListenServer()
        await server.setHandler(for: SubscribeToResource.self) { _, _ in .init() }
        await server.setHandler(for: UnsubscribeFromResource.self) { _, _ in .init() }
        let client = try await connect(server, mode: .handshake)
        defer { Task { await client.disconnect(); await server.stop() } }

        let precomposed = "test://caf\u{E9}"
        let decomposed = "test://cafe\u{301}"
        #expect(precomposed == decomposed)
        #expect(!precomposed.isExactly(decomposed))

        try await client.subscribeToResource(uri: precomposed)
        try await client.subscribeToResource(uri: decomposed)
        // Set<String> merges canonically equivalent spellings into one entry while both stay subscribed.
        #expect(await client.subscribedResourceURIs.count == 1)
        // Unsubscribing the decomposed spelling must leave the precomposed subscription listed.
        try await client.unsubscribeFromResource(uri: decomposed)
        let remaining = try #require(await client.subscribedResourceURIs.first)
        #expect(await client.subscribedResourceURIs.count == 1)
        #expect(remaining.isExactly(precomposed))

        // Unsubscribing a non-matching canonical spelling again still leaves precomposed listed.
        try await client.unsubscribeFromResource(uri: decomposed)
        #expect(await client.subscribedResourceURIs.count == 1)

        try await client.unsubscribeFromResource(uri: precomposed)
        #expect(await client.subscribedResourceURIs.isEmpty)
    }

    @Test("A refused resources/subscribe isn't listed, and a refused resources/unsubscribe keeps its URI")
    func testHandshakeRefusedSubscription() async throws {
        let server = makeListenServer()
        await server.setHandler(for: SubscribeToResource.self) { params, _ in
            guard params.uri == "test://a" else { throw MCPError.invalidParams("No resource at \(params.uri)") }
            return .init()
        }
        await server.setHandler(for: UnsubscribeFromResource.self) { _, _ in
            throw MCPError.internalError("Unsubscribe failed")
        }
        let client = try await connect(server, mode: .handshake)
        defer { Task { await client.disconnect(); await server.stop() } }

        await #expect(throws: MCPError.self) { try await client.subscribeToResource(uri: "test://b") }
        #expect(await client.subscribedResourceURIs.isEmpty)

        try await client.subscribeToResource(uri: "test://a")
        // The server still sends updates for a URI it failed to unsubscribe.
        await #expect(throws: MCPError.self) { try await client.unsubscribeFromResource(uri: "test://a") }
        #expect(await client.subscribedResourceURIs == ["test://a"])
    }

    @Test("A replacement stream that fails to open leaves the working stream open")
    func testFailedReplacementKeepsStream() async throws {
        let server = makeListenServer()
        await server.setSubscriptionAuthorizer { filter, _ in
            if filter.promptsListChanged { throw MCPError.invalidRequest("no prompts") }
            return filter
        }
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        let inbox = Inbox()
        await client.addNotificationHandler(for: ToolListChangedNotification.self) { message in
            await inbox.add(message.method, message.meta?.subscriptionID)
        }
        #expect(await eventually { await server.openSubscriptionCount == 1 })
        await client.addNotificationHandler(for: PromptListChangedNotification.self) { _ in }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await server.openSubscriptionCount == 1)

        try await server.notify(ToolListChangedNotification.message())
        #expect(await eventually { await inbox.methods == [ToolListChangedNotification.name] })
    }

    @Test("The reopen delay doubles from one second up to a minute")
    func testReopenDelay() {
        #expect(Client.notificationStreamDelay(failures: 1) == .seconds(1))
        #expect(Client.notificationStreamDelay(failures: 2) == .seconds(2))
        #expect(Client.notificationStreamDelay(failures: 4) == .seconds(8))
        #expect(Client.notificationStreamDelay(failures: 7) == .seconds(60))
        #expect(Client.notificationStreamDelay(failures: 1000) == .seconds(60))
    }

    @Test("A background stream that fails is reopened after a delay")
    func testFailedStreamReopens() async throws {
        let transport = ListenScript()
        let client = Client(info: .init(name: "probe", version: "1.0"), configuration: .init(protocolMode: .automatic))
        let connecting = Task { try await client.connect(transport: transport) }
        let discover = try await transport.message(1)
        try await transport.reply(
            to: discover,
            #""result":{"supportedVersions":["2026-07-28"],"capabilities":{"tools":{"listChanged":true}},"resultType":"complete"}"#)
        _ = try await connecting.value
        defer { Task { await client.disconnect() } }

        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
        let listen = try await transport.message(2)
        #expect(listen["method"] == "subscriptions/listen")
        try await transport.acknowledge(listen)
        try await transport.reply(to: listen, #""error":{"code":-32603,"message":"stream reset"}"#)

        let reopened = try await transport.message(3)
        #expect(reopened["method"] == "subscriptions/listen")
        #expect(reopened["id"] != listen["id"])
    }

    @Test("A background stream the server ends with its result is reopened after a delay")
    func testGracefullyClosedStreamReopens() async throws {
        let transport = ListenScript()
        let client = try await connect(transport, capabilities: #"{"tools":{"listChanged":true}}"#)
        defer { Task { await client.disconnect() } }

        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
        let listen = try await transport.message(2)
        #expect(listen["method"] == "subscriptions/listen")
        try await transport.acknowledge(listen)
        // The server stops for a restart: the stream ends with its result.
        try await transport.reply(to: listen, #""result":{"resultType":"complete"}"#)

        let reopened = try await transport.message(3)
        #expect(reopened["method"] == "subscriptions/listen")
        #expect(reopened["id"] != listen["id"])
        #expect(await client.notificationStreamFailures == 1)
    }

    @Test("Cancelling subscribeToResource before the acknowledgement ends the call and drops the URI")
    func testSubscribeCancelled() async throws {
        let transport = ListenScript()
        let client = try await connect(transport, capabilities: #"{"resources":{"subscribe":true}}"#)
        defer { Task { await client.disconnect() } }

        let subscribing = Task { try await client.subscribeToResource(uri: "test://a") }
        let listen = try await transport.message(2)
        #expect(listen["method"] == "subscriptions/listen")
        subscribing.cancel()
        await #expect(throws: CancellationError.self) {
            try await within(.seconds(2)) { try await subscribing.value }
        }

        // Nothing wants the stream any more: its late acknowledgement closes it.
        try await transport.acknowledge(listen, #"{"resourceSubscriptions":["test://a"]}"#)
        let cancel = try await transport.message(3)
        #expect(cancel["method"] == "notifications/cancelled")
        #expect(await client.subscribedResourceURIs.isEmpty)
    }

    @Test("Cancelling every subscribeToResource call waiting for a URI drops it")
    func testConcurrentSubscribesCancelled() async throws {
        let transport = ListenScript()
        let client = try await connect(transport, capabilities: #"{"resources":{"subscribe":true}}"#)
        defer { Task { await client.disconnect() } }

        let first = Task { try await client.subscribeToResource(uri: "test://a") }
        let listen = try await transport.message(2)
        let second = Task { try await client.subscribeToResource(uri: "test://a") }
        #expect(await eventually { await client.resourceWaiters.count == 2 })

        first.cancel()
        await #expect(throws: CancellationError.self) { try await within(.seconds(2)) { try await first.value } }
        #expect(await client.subscribedResources == ["test://a"])
        second.cancel()
        await #expect(throws: CancellationError.self) { try await within(.seconds(2)) { try await second.value } }
        #expect(await client.subscribedResources.isEmpty)

        // Nothing wants the stream any more: its late acknowledgement closes it.
        try await transport.acknowledge(listen, #"{"resourceSubscriptions":["test://a"]}"#)
        let cancel = try await transport.message(3)
        #expect(cancel["method"] == "notifications/cancelled")
        #expect(await client.subscribedResourceURIs.isEmpty)
    }

    @Test("Cancelling a second subscribeToResource call keeps an established URI")
    func testResubscribeCancelledKeepsURI() async throws {
        let transport = ListenScript()
        let client = try await connect(transport, capabilities: #"{"resources":{"subscribe":true}}"#)
        defer { Task { await client.disconnect() } }

        let subscribing = Task { try await client.subscribeToResource(uri: "test://a") }
        let first = try await transport.message(2)
        try await transport.acknowledge(first, #"{"resourceSubscriptions":["test://a"]}"#)
        try await within { try await subscribing.value }

        // The stream drops; a call made before it is reopened waits, and is cancelled.
        try await transport.reply(to: first, #""error":{"code":-32603,"message":"stream reset"}"#)
        #expect(await eventually { await client.notificationStream == nil })
        let again = Task { try await client.subscribeToResource(uri: "test://a") }
        #expect(await eventually { await client.resourceWaiters.count == 1 })
        again.cancel()
        await #expect(throws: CancellationError.self) { try await within(.seconds(2)) { try await again.value } }
        #expect(await client.subscribedResources == ["test://a"])
        let reopened = try await transport.message(3)
        #expect(resourceSubscriptions(of: reopened) == ["test://a"])
    }

    @Test("subscribeToResource from a cancelled task throws without opening a stream")
    func testSubscribeFromCancelledTask() async throws {
        let transport = ListenScript()
        let client = try await connect(transport, capabilities: #"{"resources":{"subscribe":true}}"#)
        defer { Task { await client.disconnect() } }

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await client.subscribeToResource(uri: "test://a")
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(await client.subscribedResources.isEmpty)

        // The next stream names only the URI of the call that was not cancelled.
        let subscribing = Task { try await client.subscribeToResource(uri: "test://b") }
        let listen = try await transport.message(2)
        #expect(resourceSubscriptions(of: listen) == ["test://b"])
        subscribing.cancel()
    }

    @Test("A replacement acknowledged after its predecessor ended is kept")
    func testReplacementOutlivesPredecessor() async throws {
        let transport = ListenScript()
        let client = try await connect(
            transport, capabilities: #"{"tools":{"listChanged":true},"resources":{"subscribe":true}}"#)
        defer { Task { await client.disconnect() } }

        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
        let first = try await transport.message(2)
        try await transport.acknowledge(first)
        #expect(await eventually { await client.notificationStream != nil })

        // The first stream ends while its replacement waits for the acknowledgement.
        let subscribing = Task { try await client.subscribeToResource(uri: "test://a") }
        let second = try await transport.message(3)
        try await transport.reply(to: first, #""result":{"resultType":"complete"}"#)
        #expect(await eventually { await client.notificationStreamFailures == 1 })
        try await transport.acknowledge(second, #"{"toolsListChanged":true,"resourceSubscriptions":["test://a"]}"#)
        try await within { try await subscribing.value }

        // The replacement serves what is wanted: the same filter opens nothing.
        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
        try await client.unsubscribeFromResource(uri: "test://a")
        let third = try await transport.message(4)
        #expect(third["method"] == "subscriptions/listen")
        #expect(resourceSubscriptions(of: third) == nil)
    }

    @Test("The reopen delay keeps growing while acknowledged streams fail at once")
    func testReopenBackoffGrows() async throws {
        let transport = ListenScript()
        let client = try await connect(transport, capabilities: #"{"tools":{"listChanged":true}}"#)
        defer { Task { await client.disconnect() } }

        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
        for (count, failures) in [(2, 1), (3, 2), (4, 3)] {
            let listen = try await transport.message(count)
            #expect(listen["method"] == "subscriptions/listen")
            try await transport.acknowledge(listen)
            try await transport.reply(to: listen, #""error":{"code":-32603,"message":"stream reset"}"#)
            #expect(await eventually { await client.notificationStreamFailures == failures })
        }
        #expect(Client.notificationStreamDelay(failures: await client.notificationStreamFailures) == .seconds(4))
    }

    @Test("A failed reopen keeps the subscribed resources and retries")
    func testFailedReopenKeepsSubscriptions() async throws {
        let transport = ListenScript()
        let client = try await connect(transport, capabilities: #"{"resources":{"subscribe":true}}"#)
        defer { Task { await client.disconnect() } }

        let subscribing = Task { try await client.subscribeToResource(uri: "test://a") }
        let first = try await transport.message(2)
        try await transport.acknowledge(first, #"{"resourceSubscriptions":["test://a"]}"#)
        try await within { try await subscribing.value }

        // The stream fails, and so does its first reopening.
        try await transport.reply(to: first, #""error":{"code":-32603,"message":"stream reset"}"#)
        let second = try await transport.message(3)
        #expect(resourceSubscriptions(of: second) == ["test://a"])
        try await transport.reply(to: second, #""error":{"code":-32603,"message":"restarting"}"#)

        let third = try await transport.message(4)
        #expect(third["method"] == "subscriptions/listen")
        #expect(resourceSubscriptions(of: third) == ["test://a"])
        try await transport.acknowledge(third, #"{"resourceSubscriptions":["test://a"]}"#)
        #expect(await eventually { await client.subscribedResourceURIs == ["test://a"] })
    }

    @Test("A replaced stream delivers the notifications the client still wants")
    func testReplacedStreamDelivers() async throws {
        let transport = ListenScript()
        let client = try await connect(transport, capabilities: #"{"resources":{"subscribe":true}}"#)
        defer { Task { await transport.releaseCancellations(); await client.disconnect() } }

        let inbox = Inbox()
        await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { message in
            await inbox.add(message.params.uri, message.meta?.subscriptionID)
        }
        let subscribingA = Task { try await client.subscribeToResource(uri: "test://a") }
        let first = try await transport.message(2)
        try await transport.acknowledge(first, #"{"resourceSubscriptions":["test://a"]}"#)
        try await within { try await subscribingA.value }

        // The replaced stream stays open while its cancellation is held.
        await transport.holdCancellations()
        let subscribingB = Task { try await client.subscribeToResource(uri: "test://b") }
        let second = try await transport.message(3)
        try await transport.acknowledge(second, #"{"resourceSubscriptions":["test://a","test://b"]}"#)
        try await within { try await subscribingB.value }
        let cancel = try await transport.message(4)
        #expect(cancel["method"] == "notifications/cancelled")

        // Published before the server registered the successor, so only
        // the replaced stream carries them.
        try await transport.resourceUpdated("test://c", on: first)
        try await transport.resourceUpdated("test://a", on: first)
        try await transport.resourceUpdated("test://b", on: second)
        #expect(await eventually { await inbox.methods.contains("test://b") })
        #expect(await inbox.methods == ["test://a", "test://b"])
    }

    @Test("subscribeToResource fails during and after disconnect")
    func testSubscribeAroundDisconnect() async throws {
        let transport = ListenScript()
        let client = try await connect(transport, capabilities: #"{"resources":{"subscribe":true}}"#)
        defer { Task { await transport.releaseCancellations(); await client.disconnect() } }
        await client.setDisconnectStreamCancelTimeout(.seconds(30))

        let subscribing = Task { try await client.subscribeToResource(uri: "test://a") }
        let first = try await transport.message(2)
        try await transport.acknowledge(first, #"{"resourceSubscriptions":["test://a"]}"#)
        try await within { try await subscribing.value }

        // (1) A subscription already waiting (unacknowledged) before disconnect() fails with connectionClosed.
        let waiting = Task { try await client.subscribeToResource(uri: "test://pending") }
        _ = try await transport.message(3)

        // disconnect() detaches synchronously, then waits while it closes the open stream.
        await transport.holdCancellations()
        let closing = Task { await client.disconnect() }
        let cancel = try await transport.message(4)
        #expect(cancel["method"] == "notifications/cancelled")
        await #expect(throws: MCPError.connectionClosed) { try await within(.seconds(30)) { try await waiting.value } }

        // (2) A subscription started during held cancellation fails immediately with notConnected
        // without sending another message on the closing transport.
        await #expect(throws: MCPError.notConnected) {
            try await within(.seconds(30)) { try await client.subscribeToResource(uri: "test://b") }
        }
        #expect(await transport.sent.count == 4)

        await transport.releaseCancellations()
        try await within(.seconds(30)) { await closing.value }

        // (3) A call after disconnect() fails with notConnected.
        await #expect(throws: MCPError.notConnected) {
            try await within(.seconds(30)) { try await client.subscribeToResource(uri: "test://c") }
        }
    }

    @Test("Zero global stream limit refuses every listen", arguments: [0, -1])
    func zeroGlobalStreamLimit(limit: Int) async throws {
        let server = Server(info: .init(name: "listen", version: "1"),
            capabilities: .init(tools: .init(listChanged: true)),
            configuration: .init(maximumSubscriptionStreams: limit))
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }
        await #expect(throws: MCPError.invalidRequest("Too many open subscriptions/listen streams")) {
            _ = try await client.listen(for: .init(toolsListChanged: true))
        }
        #expect(await server.openSubscriptionCount == 0)
    }

    @Test("Zero per-stream subscriptions permit list changes but no resource or task IDs", arguments: [0, -1])
    func zeroSubscriptionsPerStream(limit: Int) async throws {
        let server = Server(info: .init(name: "listen", version: "1"),
            capabilities: .init(resources: .init(subscribe: true), tools: .init(listChanged: true)),
            configuration: .init(maximumSubscriptionsPerStream: limit))
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }
        await #expect(throws: MCPError.invalidParams("A listen stream may name at most 0 resources")) {
            _ = try await client.listen(for: .init(resourceSubscriptions: ["test://a"]))
        }
        await #expect(throws: MCPError.invalidParams("A listen stream may name at most 0 tasks")) {
            _ = try await client.listen(for: .init(taskIDs: ["t1"]))
        }
        _ = try await client.listen(for: .init(toolsListChanged: true))
        #expect(await server.openSubscriptionCount == 1)
    }

    @Test("Server caps listen streams and resource URIs, and removes duplicates")
    func testServerLimits() async throws {
        let server = Server(
            info: .init(name: "listen", version: "1.0"),
            capabilities: .init(resources: .init(subscribe: true), tools: .init(listChanged: true)),
            configuration: .init(maximumSubscriptionStreams: 1, maximumSubscriptionsPerStream: 2))
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        let first = try await client.listen(for: .init(resourceSubscriptions: ["test://a", "test://a", "test://b"]))
        #expect(first.notifications.resourceSubscriptions == ["test://a", "test://b"])
        await #expect {
            _ = try await client.listen(for: .init(toolsListChanged: true))
        } throws: { error in
            (error as? MCPError)?.code == -32600
        }
        await first.cancel()
        #expect(await eventually { await server.openSubscriptionCount == 0 })
        await #expect {
            _ = try await client.listen(for: .init(resourceSubscriptions: ["test://a", "test://b", "test://c"]))
        } throws: { error in
            (error as? MCPError)?.code == -32602
        }
        // The same limit applies to task IDs, separately.
        await #expect {
            _ = try await client.listen(for: .init(taskIDs: ["t1", "t2", "t3"]))
        } throws: { error in
            (error as? MCPError)?.code == -32602
        }
        let long = "test://" + String(repeating: "x", count: Server.maxSubscriptionURILength)
        await #expect(throws: MCPError.self) { _ = try await client.listen(for: .init(resourceSubscriptions: [long])) }
    }

    @Test("The subscription authorizer narrows the filter with the caller's context")
    func testAuthorizerNarrows() async throws {
        let server = makeListenServer()
        await server.setSubscriptionAuthorizer { filter, context in
            var narrowed = filter
            narrowed.resourceSubscriptions = filter.resourceSubscriptions?.filter { $0.hasPrefix("public://") }
            #expect(context.isStateless)
            return narrowed
        }
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        let subscription = try await client.listen(for: .init(resourceSubscriptions: ["public://a", "private://b"]))
        #expect(subscription.notifications.resourceSubscriptions == ["public://a"])
        await #expect(throws: MCPError.self) { try await client.subscribeToResource(uri: "private://c") }
        await subscription.cancel()
    }

    @Test("subscriptions/listen preserves custom notification _meta and stamps the stream subscriptionId")
    func testListenPreservesNotificationMeta() async throws {
        let server = makeListenServer()
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        actor MetaInbox {
            var toolMetas: [Metadata] = []
            var resourceMetas: [Metadata] = []
            func recordTool(_ meta: Metadata?) {
                if let meta { toolMetas.append(meta) }
            }
            func recordResource(_ meta: Metadata?) {
                if let meta { resourceMetas.append(meta) }
            }
            func toolMeta(for id: ID) -> Metadata? {
                toolMetas.first { $0.subscriptionID == id }
            }
            func resourceMeta(for id: ID) -> Metadata? {
                resourceMetas.first { $0.subscriptionID == id }
            }
            func hasBoth(for id: ID) -> Bool {
                toolMeta(for: id) != nil && resourceMeta(for: id) != nil
            }
        }
        let inbox = MetaInbox()
        await client.addNotificationHandler(for: ToolListChangedNotification.self) { message in
            await inbox.recordTool(message.meta)
        }
        await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { message in
            await inbox.recordResource(message.meta)
        }

        let subscription = try await client.listen(
            for: .init(toolsListChanged: true, resourceSubscriptions: ["test://meta"]))
        let customMeta: Metadata = [
            "vendor.example/trace": .object(["id": .string("n-1")]),
            MetaKey.subscriptionID: .string("spoofed"),
            "progressToken": .string("tok-1"),
            MetaKey.protocolVersion: .string(Version.v2026_07_28),
            MetaKey.clientCapabilities: .object([:]),
            MetaKey.clientInfo: .object(["name": .string("caller"), "version": .string("1")]),
            MetaKey.logLevel: .string("debug"),
        ]
        try await server.notify(ToolListChangedNotification.message(meta: customMeta))
        try await server.notify(ResourceUpdatedNotification.message(uri: "test://meta", meta: customMeta))

        #expect(await eventually { await inbox.hasBoth(for: subscription.id) })
        let toolMeta = try #require(await inbox.toolMeta(for: subscription.id))
        let resourceMeta = try #require(await inbox.resourceMeta(for: subscription.id))
        for received in [toolMeta, resourceMeta] {
            #expect(received["vendor.example/trace"] == .object(["id": .string("n-1")]))
            #expect(received.subscriptionID == subscription.id)
            #expect(received["progressToken"] == nil)
            #expect(received[MetaKey.protocolVersion] == nil)
            #expect(received[MetaKey.clientCapabilities] == nil)
            #expect(received[MetaKey.clientInfo] == nil)
            #expect(received[MetaKey.logLevel] == nil)
        }
        #expect(await inbox.toolMetas.allSatisfy { $0.subscriptionID != .string("spoofed") })
        #expect(await inbox.resourceMetas.allSatisfy { $0.subscriptionID != .string("spoofed") })
        await subscription.cancel()
    }

    @Test("SubscriptionEvent merges custom params._meta and stamps subscriptionId over task snapshot _meta")
    func testSubscriptionEventTaskAndCustomParamsMeta() throws {
        // F1: .task snapshot _meta cannot override the stream's subscriptionId.
        let snapshot: Value = [
            "taskId": "task-1",
            "status": "working",
            "_meta": [
                "vendor.example/taskTag": "alpha",
                MetaKey.subscriptionID: "spoofed-stream",
                MetaKey.clientInfo: ["name": "leak", "version": "1"],
            ],
        ]
        let taskEvent = SubscriptionEvent.task(id: "task-1", snapshot: snapshot)
        let taskMessage = taskEvent.message(subscriptionID: .string("real-stream"))
        let encodedTask = try JSONDecoder().decode(Value.self, from: try JSONEncoder().encode(taskMessage))
        let taskParamsMeta = try #require(encodedTask.objectValue?["params"]?.objectValue?["_meta"]?.objectValue)
        #expect(taskParamsMeta["vendor.example/taskTag"] == .string("alpha"))
        #expect(taskParamsMeta[MetaKey.subscriptionID] == .string("real-stream"))
        #expect(taskParamsMeta[MetaKey.clientInfo] == nil)

        // F2: custom Notification types carrying _meta inside Parameters preserve and merge it over Message.meta.
        enum CustomResourceUpdated: MCP.Notification {
            static let name = ResourceUpdatedNotification.name
            struct Parameters: Hashable, Codable, Sendable {
                let uri: String
                let meta: Metadata?
                private enum CodingKeys: String, CodingKey {
                    case uri
                    case meta = "_meta"
                }
            }
        }
        enum CustomToolsChanged: MCP.Notification {
            static let name = ToolListChangedNotification.name
            struct Parameters: Hashable, Codable, Sendable {
                let meta: Metadata?
                private enum CodingKeys: String, CodingKey {
                    case meta = "_meta"
                }
            }
        }

        let resourceNotif = CustomResourceUpdated.message(
            .init(uri: "test://custom", meta: ["vendor.example/a": "from-params", "vendor.example/shared": "params-wins"]),
            meta: ["vendor.example/b": "from-envelope", "vendor.example/shared": "envelope-loses"]
        )
        let resourceEvent = try #require(SubscriptionEvent(resourceNotif))
        let resourceMsg = resourceEvent.message(subscriptionID: .number(7))
        #expect(resourceMsg.meta?["vendor.example/a"] == .string("from-params"))
        #expect(resourceMsg.meta?["vendor.example/b"] == .string("from-envelope"))
        #expect(resourceMsg.meta?["vendor.example/shared"] == .string("params-wins"))
        #expect(resourceMsg.meta?.subscriptionID == .number(7))

        let toolsNotif = CustomToolsChanged.message(
            .init(meta: ["vendor.example/origin": "params"]),
            meta: nil
        )
        let toolsEvent = try #require(SubscriptionEvent(toolsNotif))
        let toolsMsg = toolsEvent.message(subscriptionID: .number(8))
        #expect(toolsMsg.meta?["vendor.example/origin"] == .string("params"))
        #expect(toolsMsg.meta?.subscriptionID == .number(8))
    }

    @Test("notify(_:where:) reaches only the streams of matching callers")
    func testTargetedNotify() async throws {
        let server = makeListenServer()
        let first = try await connect(server)
        defer { Task { await first.disconnect(); await server.stop() } }

        let inbox = Inbox()
        await first.addNotificationHandler(for: ResourceUpdatedNotification.self) { message in
            await inbox.add(message.params.uri, message.meta?.subscriptionID)
        }
        let subscription = try await first.listen(for: .init(resourceSubscriptions: ["test://a"]))
        try await server.notify(ResourceUpdatedNotification.message(.init(uri: "test://a")), where: { _ in false })
        try await server.notify(ResourceUpdatedNotification.message(.init(uri: "test://a")), where: { $0.clientInfo?.name == "probe" })
        #expect(await eventually { await inbox.received.count == 1 })
        try await Task.sleep(for: .milliseconds(30))
        #expect(await inbox.received.count == 1)
        #expect(await inbox.received.first?.subscriptionID == subscription.id)
        await subscription.cancel()
    }
}

/// A transport that records what the client sends and replies by script.
private actor ListenScript: Transport {
    nonisolated let logger = Logger(label: "listen-script", factory: { _ in SwiftLogNoOpLogHandler() })
    private(set) var sent: [[String: Value]] = []
    private let stream: AsyncThrowingStream<Data, Swift.Error>
    private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private var holdingCancellations = false
    private var heldCancellations: [CheckedContinuation<Void, Never>] = []

    init() { (stream, continuation) = AsyncThrowingStream.makeStream() }

    func connect() async throws {}
    func disconnect() async {
        releaseCancellations()
        continuation.finish()
    }
    func receive() -> AsyncThrowingStream<Data, Swift.Error> { stream }
    func send(_ data: Data, options: TransportSendOptions) async throws {
        let message = try JSONDecoder().decode(Value.self, from: data).objectValue ?? [:]
        sent.append(message)
        if holdingCancellations, message["method"] == "notifications/cancelled" {
            await withCheckedContinuation { heldCancellations.append($0) }
        }
    }

    /// Makes sending `notifications/cancelled` wait until
    /// ``releaseCancellations()``.
    func holdCancellations() { holdingCancellations = true }

    func releaseCancellations() {
        holdingCancellations = false
        for held in heldCancellations { held.resume() }
        heldCancellations = []
    }

    /// Waits until `count` messages were sent and returns the last one.
    func message(_ count: Int, timeout: Duration = .seconds(30)) async throws -> [String: Value] {
        let deadline = ContinuousClock.now + timeout
        while sent.count < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        return try #require(sent.dropFirst(count - 1).first)
    }

    func reply(to message: [String: Value], _ body: String) throws {
        let id = String(decoding: try JSONEncoder().encode(try #require(message["id"])), as: UTF8.self)
        continuation.yield(Data(#"{"jsonrpc":"2.0","id":\#(id),\#(body)}"#.utf8))
    }

    func acknowledge(_ listen: [String: Value], _ notifications: String = #"{"toolsListChanged":true}"#) throws {
        let id = String(decoding: try JSONEncoder().encode(try #require(listen["id"])), as: UTF8.self)
        continuation.yield(
            Data(
                #"{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"notifications":\#(notifications),"_meta":{"io.modelcontextprotocol/subscriptionId":\#(id)}}}"#
                    .utf8))
    }

    /// Sends `notifications/resources/updated` for `uri` on the stream of `listen`.
    func resourceUpdated(_ uri: String, on listen: [String: Value]) throws {
        let id = String(decoding: try JSONEncoder().encode(try #require(listen["id"])), as: UTF8.self)
        continuation.yield(
            Data(
                #"{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"uri":"\#(uri)","_meta":{"io.modelcontextprotocol/subscriptionId":\#(id)}}}"#
                    .utf8))
    }
}
