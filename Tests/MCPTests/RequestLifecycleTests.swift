import Foundation
import Logging
import Testing

@testable import MCP

// Regression tests for the request lifecycle: registration before send,
// handlers outside the receive loop, batches, and server error replies.

/// Records every message sent through a transport, in order.
private actor RecordingTransport: TransportWrapper {
    nonisolated let wrapped: any Transport
    private(set) var sent: [Value] = []

    init(_ wrapped: any Transport) { self.wrapped = wrapped }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        if let value = try? JSONDecoder().decode(Value.self, from: data) { sent.append(value) }
        try await wrapped.send(data, options: options)
    }

    /// Methods of the sent messages, `nil` for responses.
    var methods: [String?] { sent.map { $0.objectValue?["method"]?.stringValue } }
}

@available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
private func makeServer(configuration: Server.Configuration = .default) async -> Server {
    let server = Server(
        name: "fixes", version: "1.0",
        capabilities: .init(logging: .init(), tools: .init()), configuration: configuration)
    await server.withMethodHandler(ListTools.self) { _ in
        .init(tools: [Tool(name: "era", description: nil, inputSchema: ["type": "object"])])
    }
    await server.withMethodHandler(CallTool.self) { params in
        switch params.name {
        case "log":
            try await server.log(level: .info, data: "hello")
            return .init(content: [.text(text: "logged")])
        case "progress":
            if let token = params._meta?.progressToken {
                try await server.notify(ProgressNotification.message(.init(progressToken: token, progress: 1)))
            }
            return .init(content: [.text(text: "done")])
        case "sample":
            let result = try await server.requestSampling(
                messages: [.user(.text("Hi"))], maxTokens: 10)
            if case .text(let text)? = result.content.asArray.first {
                return .init(content: [.text(text: text)])
            }
            return .init(content: [])
        case "confirm":
            guard params.inputResponses?["ok"]?.elicitation?.action == .accept else {
                return .inputRequired(["ok": .elicitation(message: "Proceed?")])
            }
            return .init(content: [.text(text: "confirmed")])
        default:
            let stateless = Server.currentHandlerContext?.isStateless == true
            return .init(content: [.text(text: stateless ? "stateless" : "handshake")])
        }
    }
    return server
}

private func text(_ result: CallTool.Result) -> String? {
    if case .text(let text, _, _)? = result.content.first { return text }
    return nil
}

@Suite("Request lifecycle", .timeLimit(.minutes(2)))
struct RequestLifecycleTests {
    @Test("cancelRequest right after send always cancels, and never overtakes the request")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func cancelRightAfterSend() async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        let recorder = RecordingTransport(clientEnd)
        let client = Client(name: "c", version: "1", configuration: .handshake)
        try await client.connect(transport: recorder)

        for _ in 0..<20 {
            let context = try await client.send(Ping.request())
            try await client.cancelRequest(context.requestID)
            await #expect(throws: CancellationError.self) { _ = try await context.value }
        }
        // Every cancellation follows its request on the wire.
        let sent = await recorder.sent
        var seen: Set<String> = []
        for message in sent {
            let object = message.objectValue
            if let id = object?["id"], object?["method"]?.stringValue == Ping.name {
                seen.insert("\(id)")
            }
            if object?["method"]?.stringValue == CancelledNotification.name,
                let id = object?["params"]?.objectValue?["requestId"]
            {
                #expect(seen.contains("\(id)"))
            }
        }
        await client.disconnect()
        await server.stop()
    }

    @Test("A notification handler can wait for a request on the same client")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func notificationHandlerAwaitsRequest() async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        let client = Client(name: "c", version: "1", configuration: .handshake)
        let listed = Flag()
        await client.onNotification(LogMessageNotification.self) { _ in
            _ = try await client.listTools()
            await listed.set()
        }
        try await client.connect(transport: clientEnd)
        let content = try await client.callTool(name: "log").content
        #expect(content == [.text(text: "logged")])
        #expect(await eventually { await listed.isSet })
        await client.disconnect()
        await server.stop()
    }

    @Test("A server-to-client request handler can wait for a request on the same client")
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func requestHandlerAwaitsRequest() async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        let client = Client(
            name: "c", version: "1", capabilities: .init(sampling: .init()), configuration: .handshake)
        await client.withSamplingHandler { _ in
            let tools = try await client.listTools().tools
            return .init(model: "m", role: .assistant, content: .text("\(tools.count) tools"))
        }
        try await client.connect(transport: clientEnd)
        let content = try await client.callTool(name: "sample").content
        #expect(content == [.text(text: "1 tools")])
        await client.disconnect()
        await server.stop()
    }

    @Test("The server cancels its request: the client handler stops and does not answer")
    @available(*, deprecated, message: "Tests the deprecated roots API (SEP-2577)")
    func serverCancelsItsRequest() async throws {
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await serverEnd.connect()
        let replies = await serverEnd.receive()
        let client = Client(
            name: "c", version: "1", capabilities: .init(roots: .init()), configuration: .handshake)
        let started = Flag()
        let cancelled = Flag()
        await client.withRootsHandler {
            await started.set()
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                await cancelled.set()
            }
            return []
        }

        let connecting = Task { try await client.connect(transport: clientEnd) }
        var iterator = replies.makeAsyncIterator()
        // Answer initialize by hand.
        let initialize = try JSONDecoder().decode(Value.self, from: try #require(await iterator.next()))
        let id = try #require(initialize.objectValue?["id"])
        let result = Initialize.Result(
            protocolVersion: Version.v2025_11_25, capabilities: .init(),
            serverInfo: .init(name: "s", version: "1"), instructions: nil)
        let response: Value = ["jsonrpc": "2.0", "id": id, "result": try Value(result)]
        try await serverEnd.send(try JSONEncoder().encode(response))
        _ = try await connecting.value
        _ = try await iterator.next()  // notifications/initialized

        try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"r1","method":"roots/list"}"#.utf8))
        #expect(await eventually { await started.isSet })
        try await serverEnd.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"r1"}}"#.utf8))
        #expect(await eventually { await cancelled.isSet })

        // A ping still gets its answer, and it is the next message: no reply to r1.
        try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"p1","method":"ping"}"#.utf8))
        let next = try JSONDecoder().decode(Value.self, from: try #require(await iterator.next()))
        #expect(next.objectValue?["id"] == "p1")
        await client.disconnect()
    }

    @Test("Progress notifications of a request are handled before its response is delivered")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func progressBeforeResponse() async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        let client = Client(name: "c", version: "1", configuration: .handshake)
        let handled = Flag()
        await client.onNotification(ProgressNotification.self) { _ in
            try await Task.sleep(for: .milliseconds(50))
            await handled.set()
        }
        try await client.connect(transport: clientEnd)
        _ = try await client.callTool(name: "progress", meta: Metadata(progressToken: .unique()))
        #expect(await handled.isSet)
        await client.disconnect()
        await server.stop()
    }

    @Test("A response waits only for progress of its own token, not of a canonically equivalent one")
    func progressTokensMatchExactly() async throws {
        let server = Server(name: "s", version: "1", capabilities: .init(tools: .init()))
        await server.withMethodHandler(CallTool.self) { [weak server] params in
            if params.name == "b", let token = params._meta?.progressToken {
                try await server?.notify(ProgressNotification.message(.init(progressToken: token, progress: 1)))
            }
            return .init(content: [.text(text: params.name)])
        }
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        let client = Client(name: "c", version: "1", configuration: .handshake)
        let entered = Flag()
        let gate = AsyncStream<Void>.makeStream()
        await client.onNotification(ProgressNotification.self) { _ in
            await entered.set()
            for await _ in gate.stream { break }
        }
        try await client.connect(transport: clientEnd)

        // "K" and U+212A KELVIN SIGN: equal as Swift strings, different tokens.
        let b = try await client.startToolCall(name: "b", meta: Metadata(progressToken: .string("K")))
        #expect(await eventually { await entered.isSet })
        let a = try await client.startToolCall(name: "a", meta: Metadata(progressToken: .string("\u{212A}")))
        let first = await outcome(within: .seconds(5)) { try await a.value }
        guard case .returned(let result) = first else {
            Issue.record("The response to a waited for progress of another token: \(first)")
            gate.continuation.finish()
            await client.disconnect()
            await server.stop()
            return
        }
        #expect(result.content == [.text(text: "a")])

        gate.continuation.finish()
        #expect(try await b.value.content == [.text(text: "b")])
        await client.disconnect()
        await server.stop()
    }

    @Test("A notification handler can await a request started elsewhere")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func handlerAwaitsOtherRequest() async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        let client = Client(name: "c", version: "1", configuration: .handshake)
        let finished = Flag()
        let gate = AsyncStream<RequestContext<CallTool.Result>>.makeStream()
        await client.onNotification(LogMessageNotification.self) { _ in
            for await call in gate.stream {
                _ = try await call.value
                break
            }
            await finished.set()
        }
        try await client.connect(transport: clientEnd)
        // The handler for this log notification waits for a later call.
        _ = try await client.callTool(name: "log")
        let other = try await client.startToolCall(name: "era", meta: nil)
        gate.continuation.yield(other)
        #expect(await eventually { await finished.isSet })
        await client.disconnect()
        await server.stop()
    }

    @Test("Handlers registered for notifications/cancelled run outside the receive loop")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func cancelledHandlerMayAwait() async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        let client = Client(name: "c", version: "1", configuration: .handshake)
        let answered = Flag()
        await client.onNotification(CancelledNotification.self) { _ in
            _ = try await client.callTool(name: "era")
            await answered.set()
        }
        try await client.connect(transport: clientEnd)
        try await server.notify(CancelledNotification.message(.init(requestId: "unknown", reason: nil)))
        #expect(await eventually { await answered.isSet })
        await client.disconnect()
        await server.stop()
    }

    @Test("Cancelling the task that awaits a request cancels the request")
    func cancellingTheTaskCancels() async throws {
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await serverEnd.connect()
        var incoming = await serverEnd.receive().makeAsyncIterator()
        let client = Client(name: "c", version: "1", configuration: .handshake)
        let connecting = Task { try await client.connect(transport: clientEnd) }
        let initialize = try JSONDecoder().decode(Value.self, from: try #require(await incoming.next()))
        let id = try #require(initialize.objectValue?["id"])
        let result = Initialize.Result(
            protocolVersion: Version.v2025_11_25, capabilities: .init(tools: .init()),
            serverInfo: .init(name: "s", version: "1"), instructions: nil)
        try await serverEnd.send(try JSONEncoder().encode(["jsonrpc": "2.0", "id": id, "result": try Value(result)] as Value))
        _ = try await connecting.value
        _ = try await incoming.next()  // notifications/initialized

        let context = try await client.startToolCall(name: "slow")
        let call = try JSONDecoder().decode(Value.self, from: try #require(await incoming.next()))
        let waiter = Task { try await context.value }
        // The request is shared: another task that awaits it fails too.
        let other = Task { try await context.value }
        waiter.cancel()
        await #expect(throws: CancellationError.self) { _ = try await waiter.value }
        await #expect(throws: CancellationError.self) { _ = try await other.value }
        let cancel = try JSONDecoder().decode(Value.self, from: try #require(await incoming.next()))
        #expect(cancel.objectValue?["method"] == "notifications/cancelled")
        #expect(cancel.objectValue?["params"]?.objectValue?["requestId"] == call.objectValue?["id"])
        await client.disconnect()
    }

    @Test("cancelRequest during a later round of an exchange sends one notifications/cancelled")
    func cancelRoundOnce() async throws {
        let server = Server(name: "s", version: "1", capabilities: .init(tools: .init()))
        let retried = Flag()
        let retryCancelled = Flag()
        await server.withMethodHandler(CallTool.self) { params in
            guard params.inputResponses != nil else {
                return .inputRequired(["ok": .elicitation(message: "Proceed?")])
            }
            await retried.set()
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                await retryCancelled.set()
                throw error
            }
            return .init(content: [])
        }
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        let recorder = RecordingTransport(clientEnd)
        let client = Client(name: "c", version: "1", capabilities: .init(elicitation: .init()))
        await client.withElicitationHandler { _ in .init(action: .accept, content: [:]) }
        try await client.connect(transport: recorder)
        #expect(await client.isStateless)

        let context = try await client.send(CallTool.request(.init(name: "slow")))
        #expect(await eventually { await retried.isSet })
        try await client.cancelRequest(context.requestID)
        await #expect(throws: (any Error).self) { _ = try await context.value }
        #expect(await eventually { await retryCancelled.isSet })
        // A second cancellation would go out before this later request.
        try await client.ping()
        let cancellations = await recorder.sent.filter {
            $0.objectValue?["method"]?.stringValue == CancelledNotification.name
        }
        #expect(cancellations.count == 1)
        await client.disconnect()
        await server.stop()
    }

    @Test("A connect replaced during discovery does not initialize the new connection")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func connectReplacedDuringDiscovery() async throws {
        let (firstEnd, silentEnd) = await InMemoryTransport.createConnectedPair()
        try await silentEnd.connect()
        var probes = await silentEnd.receive().makeAsyncIterator()
        let client = Client(name: "c", version: "1")
        let connecting = Task { try await client.connect(transport: firstEnd) }
        let discover = try JSONDecoder().decode(Value.self, from: try #require(await probes.next()))
        #expect(discover.objectValue?["method"] == "server/discover")

        // The first discovery fails with the release of its connection.
        let server = await makeServer()
        let (secondEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        let recorder = RecordingTransport(secondEnd)
        try await client.connect(transport: recorder)
        await #expect(throws: MCPError.internalError("Client disconnected")) { try await connecting.value }
        #expect(await client.isStateless)
        #expect(await !recorder.methods.contains(Initialize.name))
        await client.disconnect()
        await server.stop()
        await silentEnd.disconnect()
    }
}

@Suite("Server-to-client request limits", .timeLimit(.minutes(2)))
struct ServerToClientLimitTests {
    /// A raw server end with an initialized handshake client.
    private func connected(
        configuration: Client.Configuration = .handshake, capabilities: Client.Capabilities = .init(roots: .init())
    ) async throws -> (Client, InMemoryTransport, AsyncThrowingStream<Data, Swift.Error>.Iterator) {
        let client = Client(name: "c", version: "1", capabilities: capabilities, configuration: configuration)
        let (serverEnd, incoming) = try await connect(client)
        return (client, serverEnd, incoming)
    }

    /// Connects `client`, again if it is connected, to a new raw server end.
    private func connect(
        _ client: Client
    ) async throws -> (InMemoryTransport, AsyncThrowingStream<Data, Swift.Error>.Iterator) {
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await serverEnd.connect()
        var incoming = await serverEnd.receive().makeAsyncIterator()
        let connecting = Task { try await client.connect(transport: clientEnd) }
        let initialize = try JSONDecoder().decode(Value.self, from: try #require(await incoming.next()))
        let id = try #require(initialize.objectValue?["id"])
        let result = Initialize.Result(
            protocolVersion: Version.v2025_11_25, capabilities: .init(),
            serverInfo: .init(name: "s", version: "1"), instructions: nil)
        try await serverEnd.send(try JSONEncoder().encode(["jsonrpc": "2.0", "id": id, "result": try Value(result)] as Value))
        _ = try await connecting.value
        _ = try await incoming.next()  // notifications/initialized
        return (serverEnd, incoming)
    }

    @Test("At most the configured number of handlers run at once; the rest wait")
    @available(*, deprecated, message: "Tests the deprecated roots API (SEP-2577)")
    func concurrencyLimit() async throws {
        var configuration = Client.Configuration.handshake
        configuration.maxConcurrentServerRequests = 2
        let (client, serverEnd, incoming) = try await connected(configuration: configuration)
        var replies = incoming
        let running = Counter()
        let (release, open) = AsyncStream<Void>.makeStream()
        await client.withRootsHandler {
            await running.increment()
            for await _ in release { break }
            return []
        }
        for index in 0..<5 {
            try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"r\#(index)","method":"roots/list"}"#.utf8))
        }
        // Two start; the other three wait while those two run.
        let deadline = ContinuousClock.now + .seconds(30)
        while await running.value < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await running.value == 2)
        for _ in 0..<5 { open.yield() }
        var answered: Set<String> = []
        while answered.count < 5 {
            let reply = try JSONDecoder().decode(Value.self, from: try #require(await replies.next()))
            if let id = reply.objectValue?["id"]?.stringValue { answered.insert(id) }
        }
        #expect(await running.value == 5)
        await client.disconnect()
    }

    @Test("A cancelled handler keeps its slot until it returns")
    @available(*, deprecated, message: "Tests the deprecated roots API (SEP-2577)")
    func cancelledHandlerKeepsSlot() async throws {
        var configuration = Client.Configuration.handshake
        configuration.maxConcurrentServerRequests = 1
        let (client, serverEnd, incoming) = try await connected(configuration: configuration)
        var replies = incoming
        let running = Counter()
        let (release, open) = AsyncStream<Void>.makeStream()
        await client.withRootsHandler {
            await running.increment()
            // Ignores cancellation until released.
            await Task { for await _ in release { break } }.value
            return []
        }
        try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"a","method":"roots/list"}"#.utf8))
        #expect(await eventually { await running.value == 1 })
        try await serverEnd.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"a"}}"#.utf8))
        try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"b","method":"roots/list"}"#.utf8))
        try await Task.sleep(for: .milliseconds(100))
        #expect(await running.value == 1)
        open.yield()
        open.yield()
        let answered = try JSONDecoder().decode(Value.self, from: try #require(await replies.next()))
        #expect(answered.objectValue?["id"] == "b")
        #expect(await running.value == 2)
        await client.disconnect()
    }

    @Test("A handler still running after a reconnect keeps its slot")
    @available(*, deprecated, message: "Tests the deprecated roots API (SEP-2577)")
    func reconnectKeepsDrainingSlot() async throws {
        var configuration = Client.Configuration.handshake
        configuration.maxConcurrentServerRequests = 1
        let (client, firstEnd, _) = try await connected(configuration: configuration)
        let running = Counter()
        let (release, open) = AsyncStream<Void>.makeStream()
        await client.withRootsHandler {
            await running.increment()
            // Ignores cancellation until released.
            await Task { for await _ in release { break } }.value
            return []
        }
        try await firstEnd.send(Data(#"{"jsonrpc":"2.0","id":"a","method":"roots/list"}"#.utf8))
        #expect(await eventually { await running.value == 1 })

        // The new connection cancels the old handler, which keeps running.
        let (secondEnd, incoming) = try await connect(client)
        var replies = incoming
        try await secondEnd.send(Data(#"{"jsonrpc":"2.0","id":"b","method":"roots/list"}"#.utf8))
        try await Task.sleep(for: .milliseconds(100))
        #expect(await running.value == 1)
        open.yield()
        open.yield()
        let answered = try JSONDecoder().decode(Value.self, from: try #require(await replies.next()))
        #expect(answered.objectValue?["id"] == "b")
        #expect(await running.value == 2)
        await client.disconnect()
    }

    @Test("A ping is answered while every handler slot is busy")
    @available(*, deprecated, message: "Tests the deprecated roots API (SEP-2577)")
    func pingWhileBusy() async throws {
        var configuration = Client.Configuration.handshake
        configuration.maxConcurrentServerRequests = 1
        let (client, serverEnd, incoming) = try await connected(configuration: configuration)
        var replies = incoming
        let (release, open) = AsyncStream<Void>.makeStream()
        await client.withRootsHandler {
            for await _ in release { break }
            return []
        }
        try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"busy","method":"roots/list"}"#.utf8))
        try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"p","method":"ping"}"#.utf8))
        let pong = try JSONDecoder().decode(Value.self, from: try #require(await replies.next()))
        #expect(pong.objectValue?["id"] == "p")
        #expect(pong.objectValue?["result"] == [:])
        open.yield()
        let answered = try JSONDecoder().decode(Value.self, from: try #require(await replies.next()))
        #expect(answered.objectValue?["id"] == "busy")
        await client.disconnect()
    }

    @Test("A request whose id is already running is refused")
    @available(*, deprecated, message: "Tests the deprecated roots API (SEP-2577)")
    func duplicateID() async throws {
        let (client, serverEnd, incoming) = try await connected()
        var replies = incoming
        let (release, open) = AsyncStream<Void>.makeStream()
        let running = Flag()
        await client.withRootsHandler {
            await running.set()
            for await _ in release { break }
            return []
        }
        try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"dup","method":"roots/list"}"#.utf8))
        #expect(await eventually { await running.isSet })
        try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"dup","method":"roots/list"}"#.utf8))
        let refused = try JSONDecoder().decode(Value.self, from: try #require(await replies.next()))
        #expect(refused.objectValue?["error"]?.objectValue?["code"] == -32600)
        open.yield()
        let answered = try JSONDecoder().decode(Value.self, from: try #require(await replies.next()))
        #expect(answered.objectValue?["result"] != nil)
        await client.disconnect()
    }
}

@Suite("Batches", .timeLimit(.minutes(2)))
struct BatchTests {
    @Test("Batched requests on a stateless connection carry _meta and run the round-trip loop")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func statelessBatch() async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        let client = Client(name: "c", version: "1", capabilities: .init(elicitation: .init()))
        await client.withElicitationHandler { _ in .init(action: .accept, content: [:]) }
        try await client.connect(transport: clientEnd)
        #expect(await client.isStateless)

        nonisolated(unsafe) var era: Task<CallTool.Result, Error>?
        nonisolated(unsafe) var confirm: Task<CallTool.Result, Error>?
        try await client.withBatch { batch in
            era = try await batch.addRequest(CallTool.request(.init(name: "era")))
            confirm = try await batch.addRequest(CallTool.request(.init(name: "confirm")))
        }
        #expect(text(try await #require(era).value) == "stateless")
        #expect(text(try await #require(confirm).value) == "confirmed")
        await client.disconnect()
        await server.stop()
    }

    @Test("A batch at 2025-11-25 is sent as one array and answered")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func handshakeBatch() async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        let recorder = RecordingTransport(clientEnd)
        let client = Client(name: "c", version: "1", configuration: .handshake)
        try await client.connect(transport: recorder)

        nonisolated(unsafe) var tasks: [Task<CallTool.Result, Error>] = []
        try await client.withBatch { batch in
            for _ in 0..<3 {
                tasks.append(try await batch.addRequest(CallTool.request(.init(name: "era"))))
            }
        }
        for task in tasks {
            #expect(text(try await task.value) == "handshake")
        }
        #expect(await recorder.sent.contains { $0.arrayValue?.count == 3 })
        await client.disconnect()
        await server.stop()
    }

    @Test("A batch whose body throws fails the requests it added")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func throwingBody() async throws {
        struct Stop: Error {}
        let server = await makeServer()
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        let client = Client(name: "c", version: "1", configuration: .handshake)
        try await client.connect(transport: clientEnd)

        nonisolated(unsafe) var added: Task<CallTool.Result, Error>?
        await #expect(throws: Stop.self) {
            try await client.withBatch { batch in
                added = try await batch.addRequest(CallTool.request(.init(name: "era")))
                throw Stop()
            }
        }
        await #expect(throws: Stop.self) { _ = try await #require(added).value }
        await client.disconnect()
        await server.stop()
    }

    @Test("A batch whose send fails rejects withBatch and the returned tasks")
    func sendFailure() async throws {
        let transport = MockTransport()
        let client = Client(name: "c", version: "1", configuration: .handshake)

        let answer = Task {
            try await transport.waitForSentMessages()
            let data = try #require(await transport.sentMessages.last?.data(using: .utf8))
            let request = try JSONDecoder().decode(Request<Initialize>.self, from: data)
            try await transport.queue(
                response: Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake, capabilities: .init(),
                        serverInfo: .init(name: "s", version: "1"), instructions: nil)))
        }

        try await client.connect(transport: transport)
        try await answer.value

        await transport.setFailSend(true)

        nonisolated(unsafe) var added: [Task<Ping.Result, Error>] = []
        await #expect(throws: MCPError.self) {
            try await client.withBatch { batch in
                added.append(try await batch.addRequest(Ping.request()))
                added.append(try await batch.addRequest(Ping.request()))
            }
        }

        #expect(added.count == 2)
        for task in added {
            // A request that is never failed does not respond to cancellation.
            let result = await outcome(within: .seconds(5)) { try await task.value }
            #expect(!result.didTimeOut, "A request of a batch whose send failed never completed")
            guard case .transportError = result.mcpError else {
                Issue.record("Expected the send's transport error, got \(result)")
                continue
            }
        }
        await client.disconnect()
    }
}

private let invalidStreamMessages: [(String, Int, Value)] = [
    (#"{"jsonrpc":"2.0","bogus":true}"#, -32600, .null),
    (#"{"not_a_valid_request":true}"#, -32600, .null),
    (#"{"jsonrpc":"2.0","id":7}"#, -32600, 7),
    // A request whose `params` hold a number no `Value` holds keeps its `id`.
    (#"{"jsonrpc":"2.0","id":7,"method":"ping","params":{"x":1e400}}"#, -32600, 7),
    // A response's `id` names a request of the server, not one of the peer.
    (#"{"id":5,"result":{}}"#, -32600, .null),
    (#"{"jsonrpc":"1.0","id":5,"error":{"code":-32603,"message":"failed"}}"#, -32600, .null),
    ("{}", -32600, .null),
    ("null", -32600, .null),
    ("true", -32600, .null),
    ("42", -32600, .null),
    (#""text""#, -32600, .null),
    ("not valid json{", -32700, .null),
    (#"{"jsonrpc":"2.0","id":7"#, -32700, .null),
    ("[1,", -32700, .null),
    ("true false", -32700, .null),
]

@Suite("Server replies", .timeLimit(.minutes(2)))
struct ServerReplyTests {
    private actor Inbox {
        var values: [Value] = []
        func add(_ value: Value) { values.append(value) }
    }

    /// Sends raw lines to a started server; returns what it sent back once
    /// a reply arrived and a short time after.
    private func exchange(_ server: Server, _ lines: [String]) async throws -> [Value] {
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        try await clientEnd.connect()
        let replies = await clientEnd.receive()
        let inbox = Inbox()
        let collected = Task {
            for try await data in replies {
                await inbox.add(try JSONDecoder().decode(Value.self, from: data))
            }
        }
        for line in lines { try await clientEnd.send(Data(line.utf8)) }
        let deadline = ContinuousClock.now + .seconds(30)
        while await inbox.values.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Time for a reply that should not come.
        try await Task.sleep(for: .milliseconds(200))
        await clientEnd.disconnect()
        await server.stop()
        _ = await collected.result
        return await inbox.values
    }

    @Test("A strict server ignores a notification before initialize")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func strictNotification() async throws {
        let server = await makeServer(configuration: .strict)
        let replies = try await exchange(server, [
            #"{"jsonrpc":"2.0","method":"notifications/roots/list_changed"}"#,
            #"{"jsonrpc":"2.0","id":7,"method":"tools/list"}"#,
        ])
        // Only the request is answered.
        #expect(replies.count == 1)
        #expect(replies.first?.objectValue?["id"] == 7)
        #expect(replies.first?.objectValue?["error"]?.objectValue?["code"] == -32600)
    }

    @Test("A strict server takes notifications/cancelled from a 2026-07-28 client")
    func strictStatelessCancel() async throws {
        let server = Server(
            name: "strict", version: "1", capabilities: .init(tools: .init()), configuration: .strict)
        let started = Flag()
        let cancelled = Flag()
        await server.withMethodHandler(CallTool.self) { _ in
            await started.set()
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                await cancelled.set()
                throw error
            }
            return .init(content: [])
        }
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        let client = Client(name: "c", version: "1", configuration: .init(protocolMode: .automatic))
        try await client.connect(transport: clientEnd)
        #expect(await client.isStateless)
        let context = try await client.startToolCall(name: "slow")
        #expect(await eventually { await started.isSet })
        try await client.cancelRequest(context.requestID)
        #expect(await eventually { await cancelled.isSet })
        await client.disconnect()
        await server.stop()
    }

    @Test("Invalid stream messages distinguish syntax from message errors", arguments: invalidStreamMessages)
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func unreadableMessage(_ body: String, _ expectedCode: Int, _ expectedID: Value) async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        let peer = RawPeer(clientEnd)
        try await server.start(transport: serverEnd)
        try await peer.start()
        try await peer.send(body)
        // Valid notifications and responses must still get no reply.
        try await peer.send(#"{"jsonrpc":"2.0","method":"notifications/vendor"}"#)
        try await peer.send(#"{"jsonrpc":"2.0","id":"response","result":{}}"#)
        try await peer.send(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}"#)
        try await peer.sync("sentinel")
        let replies = await peer.received.filter { $0.objectValue?["id"] != "sentinel" }
        await peer.stop()
        await server.stop()

        #expect(replies.count == 1)
        expectWire(
            try #require(replies.first),
            matches: ["jsonrpc": "2.0", "id": expectedID, "error": ["code": .int(expectedCode)]])
    }

    @Test("A result with a null id gets -32600, as over HTTP and in a batch")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func nullIDResult() async {
        await withKnownIssue("`Response` decodes a null id as \"\", so the message is read as a response") {
            try await unreadableMessage(#"{"jsonrpc":"2.0","id":null,"result":{}}"#, -32600, .null)
        }
    }

    @Test("An empty batch is answered with a null id")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func emptyBatch() async throws {
        let server = await makeServer()
        let replies = try await exchange(server, ["[]"])
        #expect(replies.first?.objectValue?["id"] == .null)
        #expect(replies.first?.objectValue?["error"]?.objectValue?["code"] == -32600)
    }

    @Test("Behind the stateless HTTP transport every initialize is answered")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func sessionlessInitialize() async throws {
        let server = await makeServer(configuration: .strict)
        let transport = StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        func post(_ body: String, version: String? = nil) async -> HTTPResponse {
            var headers = ["Content-Type": "application/json", "Accept": "application/json"]
            if let version { headers[HTTPHeaderName.protocolVersion] = version }
            return await transport.handleRequest(
                HTTPRequest(method: "POST", headers: headers, body: Data(body.utf8)))
        }
        let initialize =
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
        for _ in 0..<3 {
            let response = await post(initialize)
            let body = try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
            #expect(body.objectValue?["result"]?.objectValue?["protocolVersion"] == "2025-06-18")
        }
        // A strict server serves handshake requests without a session.
        let call = await post(
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"era"}}"#, version: "2025-06-18")
        let body = try JSONDecoder().decode(Value.self, from: try #require(call.bodyData))
        #expect(body.objectValue?["error"] == nil)

        // Without capabilities to check, a strict server lets the client
        // answer its requests: the sampling request goes out on the stream.
        var headers = ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"]
        headers[HTTPHeaderName.protocolVersion] = "2025-06-18"
        let sampling = Task {
            await transport.handleRequest(
                HTTPRequest(
                    method: "POST", headers: headers,
                    body: Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"sample"}}"#.utf8)))
        }
        let response = await sampling.value
        guard case .stream(let events, _) = response else {
            Issue.record("expected an SSE stream, got \(response.statusCode)")
            await server.stop()
            return
        }
        for try await chunk in events {
            #expect(String(decoding: chunk, as: UTF8.self).contains("sampling/createMessage"))
            break
        }
        await server.stop()
    }

    /// A POST to a sessionless transport at a handshake revision, without
    /// `_meta` version.
    private func sessionlessPost(
        _ transport: StatelessHTTPServerTransport, _ body: String, version: String? = "2025-11-25",
        accept: String = "application/json", headers extra: [String: String] = [:]
    ) async -> HTTPResponse {
        var headers = ["Content-Type": "application/json", "Accept": accept]
        if let version { headers[HTTPHeaderName.protocolVersion] = version }
        headers.merge(extra) { $1 }
        return await transport.handleRequest(HTTPRequest(method: "POST", headers: headers, body: Data(body.utf8)))
    }

    /// The JSON-RPC message of an SSE event.
    private func message(_ event: Data) throws -> Value {
        let text = String(decoding: event, as: UTF8.self)
        let data = text.split(separator: "\n").filter { $0.hasPrefix("data:") }
            .map { $0.dropFirst(5).drop(while: { $0 == " " }) }.joined(separator: "\n")
        return try JSONDecoder().decode(Value.self, from: Data(data.utf8))
    }

    @Test("Behind the stateless HTTP transport the round-trip bridge sends input requests")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func sessionlessBridge() async throws {
        let server = await makeServer()
        let transport = StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let response = await sessionlessPost(
            transport, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"confirm"}}"#,
            accept: "application/json, text/event-stream")
        guard case .stream(let events, _) = response else {
            Issue.record("expected an SSE stream, got \(response.statusCode): \(response.bodyData.map { String(decoding: $0, as: UTF8.self) } ?? "")")
            return
        }
        var iterator = events.makeAsyncIterator()
        let elicitation = try message(try #require(await iterator.next()))
        #expect(elicitation.objectValue?["method"] == "elicitation/create")
        let id = try #require(elicitation.objectValue?["id"])
        let answer: Value = ["jsonrpc": "2.0", "id": id, "result": ["action": "accept", "content": [:]]]
        let accepted = await sessionlessPost(
            transport, String(decoding: try JSONEncoder().encode(answer), as: UTF8.self))
        #expect(accepted.statusCode == 202)
        let result = try message(try #require(await iterator.next()))
        #expect(result.objectValue?["id"] == 1)
        let content = result.objectValue?["result"]?.objectValue?["content"]?.arrayValue
        #expect(content?.first?.objectValue?["text"] == "confirmed")
    }

    @Test("Behind the stateless HTTP transport an answer with a method completes the server's request")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func sessionlessAnswerWithMethod() async throws {
        let server = await makeServer()
        let transport = StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let response = await sessionlessPost(
            transport, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"confirm"}}"#,
            accept: "application/json, text/event-stream")
        guard case .stream(let events, _) = response else {
            Issue.record("expected an SSE stream, got \(response.statusCode)")
            return
        }
        // Without the answer the tool call waits until the transport stops.
        let exchange = await outcome(within: .seconds(10)) {
            var iterator = events.makeAsyncIterator()
            let elicitation = try message(try #require(await iterator.next()))
            let id = try #require(elicitation.objectValue?["id"])
            // The transport accepts the POST as a response, and the server
            // takes it as the answer.
            let answer: Value = [
                "jsonrpc": "2.0", "id": id, "method": "elicitation/create",
                "result": ["action": "accept", "content": [:]],
            ]
            let accepted = await sessionlessPost(
                transport, String(decoding: try JSONEncoder().encode(answer), as: UTF8.self))
            // Skips `: keep-alive` comments.
            while let event = try await iterator.next() {
                guard let result = try? message(event) else { continue }
                return (accepted.statusCode, accepted.bodyData, result)
            }
            throw MCPError.internalError("The stream ended without the result")
        }
        guard case .returned(let (status, body, result)) = exchange else {
            Issue.record("The tool call never completed: \(exchange)")
            return
        }
        #expect(status == 202)
        #expect(body == nil)
        #expect(result.objectValue?["id"] == 1)
        let content = result.objectValue?["result"]?.objectValue?["content"]?.arrayValue
        #expect(content?.first?.objectValue?["text"] == "confirmed")
    }

    @Test("Behind the stateless HTTP transport the hooks gate handshake requests")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func sessionlessHooks() async throws {
        let call = #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"era"}}"#
        let initialize =
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
        func error(_ response: HTTPResponse) throws -> Int? {
            let body = try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
            return body.objectValue?["error"]?.objectValue?["code"]?.intValue
        }

        // An initialize hook alone cannot gate requests without a session.
        let gated = await makeServer()
        let gatedTransport = StatelessHTTPServerTransport()
        try await gated.start(transport: gatedTransport, initializeHook: { _, _ in })
        #expect(try error(await sessionlessPost(gatedTransport, initialize, version: nil)) == nil)
        #expect(try error(await sessionlessPost(gatedTransport, call)) == -32600)
        await gated.stop()

        // The stateless hook runs before each of them, with the HTTP request.
        let hooked = await makeServer()
        let hookedTransport = StatelessHTTPServerTransport()
        try await hooked.start(
            transport: hookedTransport, initializeHook: { _, _ in },
            statelessRequestHook: { clientInfo, _ in
                #expect(clientInfo == nil)
                guard Server.currentHandlerContext?.httpContext?.header("Authorization") == "Bearer ok" else {
                    throw MCPError.invalidRequest("Not authorized")
                }
            })
        #expect(try error(await sessionlessPost(hookedTransport, initialize, version: nil)) == nil)
        #expect(try error(await sessionlessPost(hookedTransport, call)) == -32600)
        #expect(
            try error(await sessionlessPost(hookedTransport, call, headers: ["Authorization": "Bearer ok"])) == nil)
        await hooked.stop()
    }
}
