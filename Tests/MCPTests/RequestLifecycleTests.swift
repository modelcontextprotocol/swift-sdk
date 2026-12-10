import Foundation
import Logging
import Synchronization
import Testing

@testable import MCP

// Regression tests for the request lifecycle: registration before send,
// handlers outside the receive loop, batches, and server error replies.

/// Records every message sent through a transport, in order.
actor RecordingTransport: TransportWrapper {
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
private func makeServer(
    configuration: Server.Configuration = .default,
    admissionCheck: Server.AdmissionCheck? = nil
) async -> Server {
    let server = Server(
        info: .init(name: "fixes", version: "1.0"),
        capabilities: .init(logging: .init(), tools: .init()), configuration: configuration,
        admissionCheck: admissionCheck)
    await server.setHandler(for: ListTools.self) { _, _ in
        .init(tools: [Tool(name: "era", description: nil, inputSchema: ["type": "object"])])
    }
    await server.setHandler(for: CallTool.self) { params, context in
        switch params.name {
        case "log":
            try await context.log(level: .info, data: "hello")
            return .init(content: [.text("logged")])
        case "progress":
            try await context.reportProgress(1)
            return .init(content: [.text("done")])
        case "sample":
            let result = try await context.requestSampling(
                messages: [.user(.text("Hi"))], maxTokens: 10)
            if case .text(let text, _, _)? = result.content.blocks.first {
                return .init(content: [.text(text)])
            }
            return .init(content: [])
        case "confirm":
            guard params.inputResponses?["ok"]?.elicitation?.action == .accept else {
                return .inputRequired(.requests(["ok": .elicitation(message: "Proceed?")]))
            }
            return .init(content: [.text("confirmed")])
        default:
            return .init(content: [.text(context.isStateless ? "stateless" : "handshake")])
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
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let recorder = RecordingTransport(clientEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await client.connect(transport: recorder)

        for _ in 0..<20 {
            let context = try await client.send(Ping.request())
            try await client.cancelRequest(context.id)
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
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        let listed = Flag()
        await client.addNotificationHandler(for: LogMessageNotification.self) { _ in
            _ = try await client.listTools()
            await listed.set()
        }
        try await client.connect(transport: clientEnd)
        let content = try await client.callTool(name: "log").content
        #expect(content == [.text("logged")])
        #expect(await eventually { await listed.isSet })
        await client.disconnect()
        await server.stop()
    }

    @Test("A server-to-client request handler can wait for a request on the same client")
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func requestHandlerAwaitsRequest() async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(
            info: .init(name: "c", version: "1"), capabilities: .init(sampling: .init()), configuration: .handshake)
        await client.withSamplingHandler { _ in
            let tools = try await client.listTools().tools
            return .init(model: "m", role: .assistant, content: .text("\(tools.count) tools"))
        }
        try await client.connect(transport: clientEnd)
        let content = try await client.callTool(name: "sample").content
        #expect(content == [.text("1 tools")])
        await client.disconnect()
        await server.stop()
    }

    @Test("The server cancels its request: the client handler stops and does not answer")
    @available(*, deprecated, message: "Tests the deprecated roots API (SEP-2577)")
    func serverCancelsItsRequest() async throws {
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await serverEnd.connect()
        let replies = await serverEnd.receive()
        let client = Client(
            info: .init(name: "c", version: "1"), capabilities: .init(roots: .init()), configuration: .handshake)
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
        let response: Value = ["jsonrpc": "2.0", "id": id, "result": try Value(encoding: result)]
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
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        let handled = Flag()
        await client.addNotificationHandler(for: ProgressNotification.self) { _ in
            try await Task.sleep(for: .milliseconds(50))
            await handled.set()
        }
        try await client.connect(transport: clientEnd)
        _ = try await client.callTool(name: "progress", meta: Metadata(progressToken: .random))
        #expect(await handled.isSet)
        await client.disconnect()
        await server.stop()
    }

    @Test("A response waits only for progress of its own token, not of a canonically equivalent one")
    func progressTokensMatchExactly() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, context in
            if params.name == "b" {
                try await context.reportProgress(1)
            }
            return .init(content: [.text(params.name)])
        }
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        let entered = Flag()
        let gate = AsyncStream<Void>.makeStream()
        await client.addNotificationHandler(for: ProgressNotification.self) { _ in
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
        #expect(result.content == [.text("a")])

        gate.continuation.finish()
        #expect(try await b.value.content == [.text("b")])
        await client.disconnect()
        await server.stop()
    }

    @Test("A notification handler can await a request started elsewhere")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func handlerAwaitsOtherRequest() async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        let finished = Flag()
        let gate = AsyncStream<RequestHandle<CallTool.Result>>.makeStream()
        await client.addNotificationHandler(for: LogMessageNotification.self) { _ in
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
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        let answered = Flag()
        await client.addNotificationHandler(for: CancelledNotification.self) { _ in
            _ = try await client.callTool(name: "era")
            await answered.set()
        }
        try await client.connect(transport: clientEnd)
        try await server.notify(CancelledNotification.message(.init(requestID: "unknown", reason: nil)))
        #expect(await eventually { await answered.isSet })
        await client.disconnect()
        await server.stop()
    }

    @Test("Cancelling the task that awaits a request cancels the request")
    func cancellingTheTaskCancels() async throws {
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await serverEnd.connect()
        var incoming = await serverEnd.receive().makeAsyncIterator()
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        let connecting = Task { try await client.connect(transport: clientEnd) }
        let initialize = try JSONDecoder().decode(Value.self, from: try #require(await incoming.next()))
        let id = try #require(initialize.objectValue?["id"])
        let result = Initialize.Result(
            protocolVersion: Version.v2025_11_25, capabilities: .init(tools: .init()),
            serverInfo: .init(name: "s", version: "1"), instructions: nil)
        try await serverEnd.send(try JSONEncoder().encode(["jsonrpc": "2.0", "id": id, "result": try Value(encoding: result)] as Value))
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
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let retried = Flag()
        let retryCancelled = Flag()
        await server.setHandler(for: CallTool.self) { params, _ in
            guard params.inputResponses != nil else {
                return .inputRequired(.requests(["ok": .elicitation(message: "Proceed?")]))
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
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let recorder = RecordingTransport(clientEnd)
        let client = Client(info: .init(name: "c", version: "1"), capabilities: .init(elicitation: .init()))
        await client.setElicitationHandler { _, _ in .init(action: .accept, content: [:]) }
        try await client.connect(transport: recorder)
        #expect(await client.connectionInfo?.isStateless == true)

        let context = try await client.send(CallTool.request(.init(name: "slow")))
        #expect(await eventually { await retried.isSet })
        try await client.cancelRequest(context.id)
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
        let (firstEnd, silentEnd) = InMemoryTransport.makePair()
        try await silentEnd.connect()
        var probes = await silentEnd.receive().makeAsyncIterator()
        let client = Client(info: .init(name: "c", version: "1"))
        let connecting = Task { try await client.connect(transport: firstEnd) }
        let discover = try JSONDecoder().decode(Value.self, from: try #require(await probes.next()))
        #expect(discover.objectValue?["method"] == "server/discover")

        // The first discovery fails with the release of its connection.
        let server = await makeServer()
        let (secondEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let recorder = RecordingTransport(secondEnd)
        try await client.connect(transport: recorder)
        await #expect(throws: MCPError.connectionClosed) { try await connecting.value }
        #expect(await client.connectionInfo?.isStateless == true)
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
        let client = Client(info: .init(name: "c", version: "1"), capabilities: capabilities, configuration: configuration)
        let (serverEnd, incoming) = try await connect(client)
        return (client, serverEnd, incoming)
    }

    /// Connects `client`, again if it is connected, to a new raw server end.
    private func connect(
        _ client: Client
    ) async throws -> (InMemoryTransport, AsyncThrowingStream<Data, Swift.Error>.Iterator) {
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await serverEnd.connect()
        var incoming = await serverEnd.receive().makeAsyncIterator()
        let connecting = Task { try await client.connect(transport: clientEnd) }
        let initialize = try JSONDecoder().decode(Value.self, from: try #require(await incoming.next()))
        let id = try #require(initialize.objectValue?["id"])
        let result = Initialize.Result(
            protocolVersion: Version.v2025_11_25, capabilities: .init(),
            serverInfo: .init(name: "s", version: "1"), instructions: nil)
        try await serverEnd.send(try JSONEncoder().encode(["jsonrpc": "2.0", "id": id, "result": try Value(encoding: result)] as Value))
        _ = try await connecting.value
        _ = try await incoming.next()  // notifications/initialized
        return (serverEnd, incoming)
    }

    /// Captures warning log messages emitted through a transport's `Logger`.
    private final class WarningLogRecorder: Sendable {
        private let messages = Mutex<[String]>([])

        var warnings: [String] { messages.withLock { $0 } }

        func makeLogger(label: String = "mcp.test.limits") -> Logger {
            let recorder = self
            return Logger(label: label) { _ in Handler(recorder: recorder) }
        }

        private func record(_ message: String) {
            messages.withLock { $0.append(message) }
        }

        private struct Handler: LogHandler {
            let recorder: WarningLogRecorder
            var metadata: Logger.Metadata = [:]
            var logLevel: Logger.Level = .warning

            subscript(metadataKey key: String) -> Logger.Metadata.Value? {
                get { metadata[key] }
                set { metadata[key] = newValue }
            }

            func log(
                level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
                source: String, file: String, function: String, line: UInt
            ) {
                if level == .warning {
                    recorder.record(message.description)
                }
            }
        }
    }

    /// A transport wrapper whose `send` parks matching messages once `stall` is
    /// active, until unstalled, cancelled, or (when `unblockOnDisconnect` is
    /// true) disconnected. Tracks current and peak parked sends.
    private actor StallingSendTransport: TransportWrapper {
        nonisolated let wrapped: any Transport
        nonisolated let logger: Logger
        private let unblockOnDisconnect: Bool
        private var stallPredicate: (@Sendable (Data) -> Bool)?
        private(set) var inFlightSends = 0
        private(set) var peakInFlightSends = 0
        private var waiters: [UUID: CheckedContinuation<Bool, any Swift.Error>] = [:]

        init(_ wrapped: any Transport, logger: Logger? = nil, unblockOnDisconnect: Bool = true) {
            self.wrapped = wrapped
            self.logger = logger ?? wrapped.logger
            self.unblockOnDisconnect = unblockOnDisconnect
        }

        func stall(when predicate: @escaping @Sendable (Data) -> Bool = { _ in true }) {
            stallPredicate = predicate
        }

        func unstall() {
            stallPredicate = nil
            let pending = waiters
            waiters = [:]
            for continuation in pending.values {
                continuation.resume(returning: true)
            }
        }

        func releaseAll() {
            stallPredicate = nil
            let pending = waiters
            waiters = [:]
            for continuation in pending.values {
                continuation.resume(throwing: CancellationError())
            }
        }

        func send(_ data: Data, options: TransportSendOptions) async throws {
            guard let predicate = stallPredicate, predicate(data) else {
                try await wrapped.send(data, options: options)
                return
            }
            inFlightSends += 1
            peakInFlightSends = max(peakInFlightSends, inFlightSends)
            let id = UUID()
            let shouldForward: Bool
            do {
                shouldForward = try await withTaskCancellationHandler {
                    try await self.parkSend(id)
                } onCancel: {
                    Task { await self.cancelWaiter(id) }
                }
            } catch {
                inFlightSends -= 1
                waiters[id] = nil
                throw error
            }
            inFlightSends -= 1
            waiters[id] = nil
            if shouldForward {
                try await wrapped.send(data, options: options)
            }
        }

        private func parkSend(_ id: UUID) async throws -> Bool {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, any Swift.Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if stallPredicate == nil {
                    continuation.resume(returning: true)
                } else {
                    waiters[id] = continuation
                }
            }
        }

        func disconnect() async {
            if unblockOnDisconnect {
                stallPredicate = nil
                let pending = waiters
                waiters = [:]
                for continuation in pending.values {
                    continuation.resume(throwing: MCPError.connectionClosed)
                }
            }
            await wrapped.disconnect()
        }

        private func cancelWaiter(_ id: UUID) {
            waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
        }
    }

    /// Connects a handshake client through a `StallingSendTransport`.
    private func connectedStalling(
        configuration: Client.Configuration = .handshake, capabilities: Client.Capabilities = .init(roots: .init()),
        logger: Logger? = nil, unblockOnDisconnect: Bool = true
    ) async throws -> (Client, StallingSendTransport, InMemoryTransport, AsyncThrowingStream<Data, Swift.Error>.Iterator)
    {
        let client = Client(info: .init(name: "c", version: "1"), capabilities: capabilities, configuration: configuration)
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        let stalling = StallingSendTransport(clientEnd, logger: logger, unblockOnDisconnect: unblockOnDisconnect)
        try await serverEnd.connect()
        var incoming = await serverEnd.receive().makeAsyncIterator()
        let connecting = Task { try await client.connect(transport: stalling) }
        let initialize = try JSONDecoder().decode(Value.self, from: try #require(await incoming.next()))
        let id = try #require(initialize.objectValue?["id"])
        let result = Initialize.Result(
            protocolVersion: Version.v2025_11_25, capabilities: .init(),
            serverInfo: .init(name: "s", version: "1"), instructions: nil)
        try await serverEnd.send(try JSONEncoder().encode(["jsonrpc": "2.0", "id": id, "result": try Value(encoding: result)] as Value))
        _ = try await connecting.value
        _ = try await incoming.next()  // notifications/initialized
        return (client, stalling, serverEnd, incoming)
    }

    /// Connects a 2026-07-28 stateless client through a `StallingSendTransport`.
    private func connectedStatelessStalling() async throws -> (Client, StallingSendTransport, InMemoryTransport) {
        let client = Client(info: .init(name: "c", version: "1"))
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        let stalling = StallingSendTransport(clientEnd)
        try await serverEnd.connect()
        var incoming = await serverEnd.receive().makeAsyncIterator()
        let connecting = Task { try await client.connect(transport: stalling) }
        let discover = try JSONDecoder().decode(Value.self, from: try #require(await incoming.next()))
        let id = try #require(discover.objectValue?["id"])
        let result = DiscoverServer.Result(supportedVersions: [Version.v2026_07_28], capabilities: .init())
        try await serverEnd.send(try JSONEncoder().encode(["jsonrpc": "2.0", "id": id, "result": try Value(encoding: result)] as Value))
        _ = try await connecting.value
        return (client, stalling, serverEnd)
    }

    @Test("At most the configured number of handlers run at once; the rest wait")
    @available(*, deprecated, message: "Tests the deprecated roots API (SEP-2577)")
    func concurrencyLimit() async throws {
        var configuration = Client.Configuration.handshake
        configuration.maximumConcurrentServerRequests = 2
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
        configuration.maximumConcurrentServerRequests = 1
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
        configuration.maximumConcurrentServerRequests = 1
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
        configuration.maximumConcurrentServerRequests = 1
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

    @Test("Ping flood against a stalled peer caps in-flight sends and recovers after reconnect")
    func pingFloodBoundedAndRecovers() async throws {
        let (client, stalling, serverEnd, incoming) = try await connectedStalling()
        var replies = incoming

        // Control: a small burst against a reading peer is answered normally.
        for index in 0..<5 {
            try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"ok-\#(index)","method":"ping"}"#.utf8))
        }
        var answered: Set<String> = []
        while answered.count < 5 {
            let reply = try JSONDecoder().decode(Value.self, from: try #require(await replies.next()))
            if let id = reply.objectValue?["id"]?.stringValue { answered.insert(id) }
        }
        #expect(answered.count == 5)
        // Wait for Client to clear all 5 ping slots before stalling.
        #expect(await eventually { await client.inFlightPingResponseCount == 0 })

        // Flood 1000 pings while the peer stops reading.
        let drained = Flag()
        await client.addNotificationHandler(for: LogMessageNotification.self) { _ in await drained.set() }
        await stalling.stall()
        for index in 0..<1000 {
            try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"p-\#(index)","method":"ping"}"#.utf8))
        }
        try await serverEnd.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"done"}}"#.utf8))
        #expect(await eventually { await drained.isSet })
        #expect(await eventually { await stalling.inFlightSends >= Client.incomingPingLimit })
        #expect(await stalling.inFlightSends == Client.incomingPingLimit)
        #expect(await stalling.peakInFlightSends == Client.incomingPingLimit)
        #expect(await client.inFlightPingResponseCount == Client.incomingPingLimit)

        // Disconnect cancels parked immediate tasks and frees all draining slots for a fresh connection.
        await client.disconnect()
        #expect(await eventually { await stalling.inFlightSends == 0 })
        #expect(await eventually { await client.inFlightPingResponseCount == 0 })

        let (freshServer, freshIncoming) = try await connect(client)
        var freshReplies = freshIncoming
        try await freshServer.send(Data(#"{"jsonrpc":"2.0","id":"after","method":"ping"}"#.utf8))
        let pong = try JSONDecoder().decode(Value.self, from: try #require(await freshReplies.next()))
        #expect(pong.objectValue?["id"] == "after")
        #expect(pong.objectValue?["result"] == [:])
        await client.disconnect()
    }

    @Test("Backlog-full refusal flood against a stalled peer caps in-flight sends")
    func backlogRefusalFloodBounded() async throws {
        var configuration = Client.Configuration.handshake
        configuration.maximumConcurrentServerRequests = 1
        let (client, stalling, serverEnd, _) = try await connectedStalling(configuration: configuration)
        let drained = Flag()
        await client.addNotificationHandler(for: LogMessageNotification.self) { _ in await drained.set() }

        await stalling.stall()
        for index in 0..<1000 {
            try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"u-\#(index)","method":"unknown/method"}"#.utf8))
        }
        try await serverEnd.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"done"}}"#.utf8))
        #expect(await eventually { await drained.isSet })
        let expected = 1 + Client.incomingRefusalLimit
        #expect(await eventually { await stalling.inFlightSends >= expected })
        #expect(await stalling.inFlightSends == expected)
        #expect(await stalling.peakInFlightSends == expected)
        #expect(await client.inFlightRefusalResponseCount == Client.incomingRefusalLimit)

        await client.disconnect()
        #expect(await eventually { await stalling.inFlightSends == 0 })
        #expect(await eventually { await client.inFlightRefusalResponseCount == 0 })
    }

    @Test("Stateless incoming request flood against a stalled peer caps in-flight sends")
    func statelessRefusalFloodBounded() async throws {
        let (client, stalling, serverEnd) = try await connectedStatelessStalling()
        #expect(await client.connectionInfo?.isStateless == true)
        let drained = Flag()
        await client.addNotificationHandler(for: LogMessageNotification.self) { _ in await drained.set() }

        await stalling.stall()
        for index in 0..<1000 {
            try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"s-\#(index)","method":"ping"}"#.utf8))
        }
        try await serverEnd.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"done"}}"#.utf8))
        #expect(await eventually { await drained.isSet })
        #expect(await eventually { await stalling.inFlightSends >= Client.incomingRefusalLimit })
        #expect(await stalling.inFlightSends == Client.incomingRefusalLimit)
        #expect(await stalling.peakInFlightSends == Client.incomingRefusalLimit)

        await client.disconnect()
        #expect(await eventually { await stalling.inFlightSends == 0 })
        #expect(await eventually { await client.inFlightRefusalResponseCount == 0 })
    }

    @Test("Duplicate-ID refusal flood against a stalled peer caps in-flight sends")
    @available(*, deprecated, message: "Tests the deprecated roots API (SEP-2577)")
    func duplicateIDRefusalFloodBounded() async throws {
        let (client, stalling, serverEnd, _) = try await connectedStalling()
        let (release, open) = AsyncStream<Void>.makeStream()
        let running = Flag()
        await client.withRootsHandler {
            await running.set()
            for await _ in release { break }
            return []
        }
        try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"dup","method":"roots/list"}"#.utf8))
        #expect(await eventually { await running.isSet })

        let drained = Flag()
        await client.addNotificationHandler(for: LogMessageNotification.self) { _ in await drained.set() }
        await stalling.stall()
        for _ in 0..<1000 {
            try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"dup","method":"roots/list"}"#.utf8))
        }
        try await serverEnd.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"done"}}"#.utf8))
        #expect(await eventually { await drained.isSet })
        #expect(await eventually { await stalling.inFlightSends >= Client.incomingRefusalLimit })
        #expect(await stalling.inFlightSends == Client.incomingRefusalLimit)
        #expect(await stalling.peakInFlightSends == Client.incomingRefusalLimit)

        open.yield()
        await client.disconnect()
        #expect(await eventually { await stalling.inFlightSends == 0 })
        #expect(await eventually { await client.inFlightRefusalResponseCount == 0 })
    }

    @Test("A refusal burst saturating the refusal pool does not starve ping replies")
    @available(*, deprecated, message: "Tests the deprecated roots API (SEP-2577)")
    func refusalBurstDoesNotStarvePing() async throws {
        let (client, stalling, serverEnd, incoming) = try await connectedStalling()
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

        // Stall only error responses (refusals) so ping replies can still be delivered.
        await stalling.stall { data in
            (try? JSONDecoder().decode(Value.self, from: data))?.objectValue?["error"] != nil
        }
        let drained = Flag()
        await client.addNotificationHandler(for: LogMessageNotification.self) { _ in await drained.set() }
        for _ in 0..<(Client.incomingRefusalLimit + 20) {
            try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"dup","method":"roots/list"}"#.utf8))
        }
        try await serverEnd.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"done"}}"#.utf8))
        #expect(await eventually { await drained.isSet })
        #expect(await eventually { await stalling.inFlightSends == Client.incomingRefusalLimit })
        #expect(await client.inFlightRefusalResponseCount == Client.incomingRefusalLimit)

        // Ping still uses its own pool and answers promptly while refusals are saturated.
        try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"alive","method":"ping"}"#.utf8))
        let pong = try JSONDecoder().decode(Value.self, from: try #require(await replies.next()))
        #expect(pong.objectValue?["id"] == "alive")
        #expect(pong.objectValue?["result"] == [:])

        open.yield()
        await client.disconnect()
        #expect(await eventually { await client.inFlightRefusalResponseCount == 0 })
        #expect(await eventually { await client.inFlightPingResponseCount == 0 })
    }

    @Test("disconnect cancels parked immediate tasks even when transport.disconnect does not unblock send")
    func disconnectCancelsImmediateTasksWithoutTransportUnblock() async throws {
        let (client, stalling, serverEnd, _) = try await connectedStalling(unblockOnDisconnect: false)
        defer { Task { await stalling.releaseAll() } }

        await stalling.stall()
        for index in 0..<8 {
            try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"p-\#(index)","method":"ping"}"#.utf8))
        }
        #expect(await eventually { await stalling.inFlightSends == 8 })

        // StallingSendTransport.disconnect() leaves waiters parked; tasks exit only via task.cancel().
        await client.disconnect()
        #expect(await eventually { await stalling.inFlightSends == 0 })
        #expect(await eventually { await client.inFlightPingResponseCount == 0 })
    }

    @Test("Draining immediate ping tasks keep their slots across reconnect until they finish")
    func drainingImmediateTasksRetainSlotsAcrossReconnect() async throws {
        let (client, serverEnd, _) = try await connected()
        let started = Counter()
        let (release, open) = AsyncStream<Void>.makeStream()
        await client.setHandler(for: Ping.self) { _, _ in
            await started.increment()
            // Ignore cancellation until released so tasks remain draining after reconnect.
            await Task { for await _ in release { break } }.value
            return .init()
        }

        for index in 0..<Client.incomingPingLimit {
            try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"old-\#(index)","method":"ping"}"#.utf8))
        }
        #expect(await eventually { await started.value == Client.incomingPingLimit })

        // Reconnect while all old ping tasks are still draining: new connection has 0 free ping slots.
        let (secondServer, secondIncoming) = try await connect(client)
        var secondReplies = secondIncoming
        let drained = Flag()
        await client.addNotificationHandler(for: LogMessageNotification.self) { _ in await drained.set() }
        try await secondServer.send(Data(#"{"jsonrpc":"2.0","id":"dropped","method":"ping"}"#.utf8))
        try await secondServer.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"check"}}"#.utf8))
        #expect(await eventually { await drained.isSet })
        #expect(await client.inFlightPingResponseCount == Client.incomingPingLimit)
        #expect(await started.value == Client.incomingPingLimit)

        // Release all draining tasks; slots free up and a fresh ping succeeds.
        for _ in 0..<Client.incomingPingLimit { open.yield() }
        #expect(await eventually { await client.inFlightPingResponseCount == 0 })

        try await secondServer.send(Data(#"{"jsonrpc":"2.0","id":"fresh","method":"ping"}"#.utf8))
        #expect(await eventually { await started.value == Client.incomingPingLimit + 1 })
        open.yield()
        let pong = try JSONDecoder().decode(Value.self, from: try #require(await secondReplies.next()))
        #expect(pong.objectValue?["id"] == "fresh")
        #expect(pong.objectValue?["result"] == [:])
        await client.disconnect()
    }

    @Test("A custom Ping handler can reconnect without cancelling itself")
    func customPingHandlerCanReconnectWithoutSelfCancellation() async throws {
        let (client, firstServer, _) = try await connected()
        let (secondClientEnd, secondServer) = InMemoryTransport.makePair()
        try await secondServer.connect()
        let reconnected = Flag()
        let responder = Task<Value, any Swift.Error> {
            var secondIncoming = await secondServer.receive().makeAsyncIterator()
            let initialize = try JSONDecoder().decode(Value.self, from: try #require(await secondIncoming.next()))
            let id = try #require(initialize.objectValue?["id"])
            let result = Initialize.Result(
                protocolVersion: Version.v2025_11_25, capabilities: .init(),
                serverInfo: .init(name: "s2", version: "1"), instructions: nil)
            try await secondServer.send(
                try JSONEncoder().encode(["jsonrpc": "2.0", "id": id, "result": try Value(encoding: result)] as Value))
            _ = try await secondIncoming.next()  // notifications/initialized
            await reconnected.set()
            return try JSONDecoder().decode(Value.self, from: try #require(await secondIncoming.next()))
        }

        let wasCancelledAfterReconnect = Flag()
        let handlerCompleted = Flag()
        await client.setHandler(for: Ping.self) { _, _ in
            try await client.connect(transport: secondClientEnd)
            if Task.isCancelled { await wasCancelledAfterReconnect.set() }
            await handlerCompleted.set()
            return .init()
        }

        try await firstServer.send(Data(#"{"jsonrpc":"2.0","id":"reconn","method":"ping"}"#.utf8))
        #expect(await eventually { await reconnected.isSet })
        #expect(await eventually { await handlerCompleted.isSet })
        #expect(await !wasCancelledAfterReconnect.isSet)
        #expect(await eventually { await client.inFlightPingResponseCount == 0 })

        // Verify the new connection is active and answers pings normally.
        await client.setHandler(for: Ping.self) { _, _ in .init() }
        try await secondServer.send(Data(#"{"jsonrpc":"2.0","id":"on-second","method":"ping"}"#.utf8))
        let secondReply = try await responder.value
        #expect(secondReply.objectValue?["id"] == "on-second")
        #expect(secondReply.objectValue?["result"] == [:])
        await client.disconnect()
    }

    @Test("Same-connection unstall recovers slots and re-arms the drop warning even with an active ping task")
    func sameConnectionUnstallRecoversAndRearmsDropWarning() async throws {
        let recorder = WarningLogRecorder()
        let (client, stalling, serverEnd, incoming) = try await connectedStalling(logger: recorder.makeLogger())
        var replies = incoming

        // Hold one custom Ping task open for the duration of both bursts so inFlightPingResponseCount
        // never hits 0 between bursts (verifying hysteresis re-arming at <= limit / 2).
        let (releaseSlow, openSlow) = AsyncStream<Void>.makeStream()
        let slowStarted = Flag()
        let holdNextPing = Flag()
        await holdNextPing.set()
        await client.setHandler(for: Ping.self) { _, _ in
            if await holdNextPing.isSet {
                await slowStarted.set()
                for await _ in releaseSlow { break }
            }
            return .init()
        }
        try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"slow","method":"ping"}"#.utf8))
        #expect(await eventually { await slowStarted.isSet })
        // Reset handler to default fast ping for subsequent bursts while "slow" stays active.
        await client.setHandler(for: Ping.self) { _, _ in .init() }

        let burst1Drained = Flag()
        let burst2Drained = Flag()
        let burstCount = Counter()
        await client.addNotificationHandler(for: LogMessageNotification.self) { _ in
            await burstCount.increment()
            if await burstCount.value == 1 {
                await burst1Drained.set()
            } else {
                await burst2Drained.set()
            }
        }

        // Burst 1: 63 more pings fill the cap (with "slow" holding 1); excess are dropped with 1 warning.
        let remaining = Client.incomingPingLimit - 1
        await stalling.stall()
        for index in 0..<(remaining + 40) {
            try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"b1-\#(index)","method":"ping"}"#.utf8))
        }
        try await serverEnd.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"b1"}}"#.utf8))
        #expect(await eventually { await burst1Drained.isSet })
        #expect(await eventually { await stalling.inFlightSends == remaining })
        #expect(await client.inFlightPingResponseCount == Client.incomingPingLimit)
        #expect(recorder.warnings.count == 1)

        // Unstall on the same connection: the 63 parked pings complete and inFlightPingResponseCount drops to 1.
        await stalling.unstall()
        var burst1Replies = 0
        while burst1Replies < remaining {
            _ = try #require(await replies.next())
            burst1Replies += 1
        }
        #expect(await eventually { await client.inFlightPingResponseCount == 1 })

        // A fresh ping on the same connection succeeds after recovery.
        try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"mid","method":"ping"}"#.utf8))
        let midReply = try JSONDecoder().decode(Value.self, from: try #require(await replies.next()))
        #expect(midReply.objectValue?["id"] == "mid")
        #expect(await eventually { await client.inFlightPingResponseCount == 1 })

        // Burst 2: drop warning re-armed despite "slow" remaining active, so a 2nd warning logs once.
        await stalling.stall()
        for index in 0..<(remaining + 40) {
            try await serverEnd.send(Data(#"{"jsonrpc":"2.0","id":"b2-\#(index)","method":"ping"}"#.utf8))
        }
        try await serverEnd.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"b2"}}"#.utf8))
        #expect(await eventually { await burst2Drained.isSet })
        #expect(await eventually { await stalling.inFlightSends == remaining })
        #expect(recorder.warnings.count == 2)

        openSlow.yield()
        await client.disconnect()
        #expect(await eventually { await stalling.inFlightSends == 0 })
        #expect(await eventually { await client.inFlightPingResponseCount == 0 })
    }
}

@Suite("Batches", .timeLimit(.minutes(2)))
struct BatchTests {
    @Test("Batched requests on a stateless connection carry _meta and run the round-trip loop")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func statelessBatch() async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), capabilities: .init(elicitation: .init()))
        await client.setElicitationHandler { _, _ in .init(action: .accept, content: [:]) }
        try await client.connect(transport: clientEnd)
        #expect(await client.connectionInfo?.isStateless == true)

        var era: RequestHandle<CallTool.Result>?
        var confirm: RequestHandle<CallTool.Result>?
        try await client.withBatch { batch in
            era = try await batch.add(CallTool.request(.init(name: "era")))
            confirm = try await batch.add(CallTool.request(.init(name: "confirm")))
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
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let recorder = RecordingTransport(clientEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await client.connect(transport: recorder)

        var tasks: [RequestHandle<CallTool.Result>] = []
        try await client.withBatch { batch in
            for _ in 0..<3 {
                tasks.append(try await batch.add(CallTool.request(.init(name: "era"))))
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
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await client.connect(transport: clientEnd)

        var added: RequestHandle<CallTool.Result>?
        await #expect(throws: Stop.self) {
            try await client.withBatch { batch in
                added = try await batch.add(CallTool.request(.init(name: "era")))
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
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)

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

        var added: [RequestHandle<Ping.Result>] = []
        await #expect(throws: MCPError.self) {
            try await client.withBatch { batch in
                added.append(try await batch.add(Ping.request()))
                added.append(try await batch.add(Ping.request()))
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

    /// A handshake client connected to a server with a `square` tool and a
    /// `greeting` prompt, the ones the `withBatch` doc examples use.
    private func connectDocExampleServer() async throws -> (Client, Server) {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(prompts: .init(), tools: .init()))
        await server.setHandler(for: CallTool.self) { params, _ in
            let n = params.arguments?["n"]?.intValue ?? 0
            return .init(content: [.text("\(n * n)")])
        }
        await server.setHandler(for: GetPrompt.self) { _, _ in
            .init(messages: [.user("Hello")], description: "A greeting")
        }
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await client.connect(transport: clientEnd)
        return (client, server)
    }

    /// A handshake client on a `MockTransport` whose `initialize` is answered.
    private func connectMockClient() async throws -> (Client, MockTransport) {
        let transport = MockTransport()
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await connectAnsweringInitialize(client, over: transport)
        return (client, transport)
    }

    // Both examples are copied from the doc comment of `Client.withBatch` in
    // `Client.swift`; keep them in sync.
    @Test("The withBatch doc examples compile and run without nonisolated(unsafe)")
    func docExamples() async throws {
        let (client, server) = try await connectDocExampleServer()
        var output: [String] = []
        func print(_ line: String) { output.append(line) }

        // Example 1
        let tasks = try await client.withBatch { batch in
            var tasks: [RequestHandle<CallTool.Result>] = []
            for i in 0..<10 {
                tasks.append(try await batch.add(
                    CallTool.request(.init(name: "square", arguments: ["n": .int(i)]))))
            }
            return tasks
        }
        for (index, task) in tasks.enumerated() {
            do {
                print("\(index): \(try await task.value.content)")
            } catch {
                print("\(index) failed: \(error)")
            }
        }

        // Example 2
        var pingTask: RequestHandle<Ping.Result>?
        var promptTask: RequestHandle<GetPrompt.Result>?
        try await client.withBatch { batch in
            pingTask = try await batch.add(Ping.request())
            promptTask = try await batch.add(GetPrompt.request(.init(name: "greeting")))
        }
        _ = try await pingTask?.value
        if let prompt = try await promptTask?.value {
            print(prompt.description ?? "No description")
        }

        #expect(tasks.count == 10)
        #expect(output.count == 11)
        for (index, task) in tasks.enumerated() {
            #expect(text(try await task.value) == "\(index * index)")
            #expect(output[index].hasPrefix("\(index): "))
            #expect(output[index].contains("\(index * index)"))
        }
        #expect(output.last == "A greeting")
        #expect(try await #require(promptTask).value.description == "A greeting")
        await client.disconnect()
        await server.stop()
    }

    @Test("withBatch returns the value of its body")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func returnsBodyValue() async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await client.connect(transport: clientEnd)

        let tasks = try await client.withBatch { batch in
            [
                try await batch.add(CallTool.request(.init(name: "era"))),
                try await batch.add(CallTool.request(.init(name: "era"))),
            ]
        }
        #expect(tasks.count == 2)
        for task in tasks {
            #expect(text(try await task.value) == "handshake")
        }
        await client.disconnect()
        await server.stop()
    }

    @Test("The value of a single-expression body can be discarded")
    func discardedBodyValue() async throws {
        let (client, transport) = try await connectMockClient()

        // The body returns the handle; without `_ =` this compiles with no
        // "result unused" warning.
        try await client.withBatch { try await $0.add(Ping.request()) }

        // initialize, notifications/initialized, and the batch
        #expect(await transport.sentData.count == 3)
        let batch = try JSONDecoder().decode(Value.self, from: try #require(await transport.sentData.last))
        #expect(batch.arrayValue?.map { $0.objectValue?["method"] } == [.string(Ping.name)])
        await client.disconnect()
    }

    /// Adds requests to a batch from its own isolation.
    private actor BatchCaller {
        private(set) var added: [RequestHandle<Ping.Result>] = []

        func addPings(_ count: Int, to client: Client) async throws {
            try await client.withBatch { batch in
                for _ in 0..<count {
                    // No `await` on `added`: the body is isolated to this actor.
                    added.append(try await batch.add(Ping.request()))
                }
            }
        }
    }

    @Test("The body of withBatch runs on the calling actor")
    func bodyRunsOnCaller() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await client.connect(transport: clientEnd)

        let caller = BatchCaller()
        try await caller.addPings(3, to: client)
        let added = await caller.added
        #expect(added.count == 3)
        for task in added {
            _ = try await task.value
        }
        await client.disconnect()
        await server.stop()
    }

    @Test("A batch used after withBatch returns throws and sends nothing")
    func lateAdd() async throws {
        let (client, transport) = try await connectMockClient()

        let escaped = try await client.withBatch { $0 }
        // Bounded, so a request that is registered but never sent fails the
        // test instead of hanging it.
        let late = await outcome(within: .seconds(5)) {
            try await escaped.add(Ping.request()).value
        }
        #expect(!late.didTimeOut, "A request added after withBatch returned never completed")
        #expect(late.mcpError == .requestFinished)
        // initialize and notifications/initialized only.
        #expect(await transport.sentMessages.count == 2)
        await client.disconnect()
    }

    @Test("A batch that outlives its client's scope throws instead of crashing")
    func batchOutlivesClientScope() async throws {
        let escaped: Client.Batch
        do {
            let server = Server(info: .init(name: "s", version: "1"))
            let (clientEnd, serverEnd) = InMemoryTransport.makePair()
            try await server.start(transport: serverEnd)
            let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
            try await client.connect(transport: clientEnd)
            escaped = try await client.withBatch { $0 }
            await client.disconnect()
            await server.stop()
        }
        await #expect(throws: MCPError.requestFinished) {
            _ = try await escaped.add(Ping.request())
        }
    }

    @Test("Requests added from child tasks of the body are sent in one array")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func childTaskAdds() async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let recorder = RecordingTransport(clientEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await client.connect(transport: recorder)

        let tasks = try await client.withBatch { batch in
            try await withThrowingTaskGroup(of: RequestHandle<CallTool.Result>.self) { group in
                for _ in 0..<4 {
                    group.addTask { try await batch.add(CallTool.request(.init(name: "era"))) }
                }
                var tasks: [RequestHandle<CallTool.Result>] = []
                for try await task in group { tasks.append(task) }
                return tasks
            }
        }
        for task in tasks {
            #expect(text(try await task.value) == "handshake")
        }
        let arrays = await recorder.sent.compactMap(\.arrayValue)
        #expect(arrays.map(\.count) == [4])
        await client.disconnect()
        await server.stop()
    }

    @Test("A batch whose body returns normally after a reconnect fails with connectionClosed and sends nothing")
    func normalReturnAfterReconnect() async throws {
        let firstServer = Server(info: .init(name: "s1", version: "1"))
        let (firstClientEnd, firstServerEnd) = InMemoryTransport.makePair()
        try await firstServer.start(transport: firstServerEnd)
        let firstRecorder = RecordingTransport(firstClientEnd)

        let secondServer = Server(info: .init(name: "s2", version: "1"))
        let (secondClientEnd, secondServerEnd) = InMemoryTransport.makePair()
        try await secondServer.start(transport: secondServerEnd)
        let secondRecorder = RecordingTransport(secondClientEnd)

        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await client.connect(transport: firstRecorder)

        var added: RequestHandle<Ping.Result>?
        await #expect(throws: MCPError.connectionClosed) {
            try await client.withBatch { batch in
                added = try await batch.add(Ping.request())
                // Reconnect while the batch body is still open, then return normally.
                try await client.connect(transport: secondRecorder)
            }
        }

        let addedTask = try #require(added)
        let taskResult = await outcome(within: .seconds(5)) { try await addedTask.value }
        #expect(!taskResult.didTimeOut, "Request added before reconnect never completed")
        #expect(taskResult.mcpError == .connectionClosed)
        #expect(await firstRecorder.sent.compactMap(\.arrayValue).isEmpty)
        #expect(await secondRecorder.sent.compactMap(\.arrayValue).isEmpty)

        await client.disconnect()
        await firstServer.stop()
        await secondServer.stop()
    }

    @Test("Batch.add returns a RequestHandle whose value resolves and cancelling its waiter cancels the request")
    func batchAddReturnsRequestHandleAndCancels() async throws {
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await serverEnd.connect()
        var incoming = await serverEnd.receive().makeAsyncIterator()
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        let connecting = Task { try await client.connect(transport: clientEnd) }
        let initialize = try JSONDecoder().decode(Value.self, from: try #require(await incoming.next()))
        let initID = try #require(initialize.objectValue?["id"])
        let initResult = Initialize.Result(
            protocolVersion: Version.v2025_11_25, capabilities: .init(tools: .init()),
            serverInfo: .init(name: "s", version: "1"), instructions: nil)
        try await serverEnd.send(
            try JSONEncoder().encode(["jsonrpc": "2.0", "id": initID, "result": try Value(encoding: initResult)] as Value))
        _ = try await connecting.value
        _ = try await incoming.next()  // notifications/initialized

        let fastRequest = Ping.request()
        let slowRequest = CallTool.request(.init(name: "slow"))
        let (fast, slow): (RequestHandle<Ping.Result>, RequestHandle<CallTool.Result>) = try await client.withBatch {
            batch in
            let fast = try await batch.add(fastRequest)
            let slow = try await batch.add(slowRequest)
            return (fast, slow)
        }
        #expect(fast.id == fastRequest.id)
        #expect(slow.id == slowRequest.id)

        let batchMessage = try JSONDecoder().decode(Value.self, from: try #require(await incoming.next()))
        let batchItems = try #require(batchMessage.arrayValue)
        #expect(batchItems.count == 2)
        let slowWireID = try #require(batchItems.last?.objectValue?["id"])

        try await serverEnd.send(try JSONEncoder().encode(Ping.response(id: fastRequest.id)))
        #expect(try await fast.value == Ping.Result())

        let waiter = Task { try await slow.value }
        waiter.cancel()
        await #expect(throws: CancellationError.self) { _ = try await waiter.value }

        let cancel = try JSONDecoder().decode(Value.self, from: try #require(await incoming.next()))
        #expect(cancel.objectValue?["method"] == "notifications/cancelled")
        #expect(cancel.objectValue?["params"]?.objectValue?["requestId"] == slowWireID)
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
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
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
            info: .init(name: "strict", version: "1"), capabilities: .init(tools: .init()), configuration: .strict)
        let started = Flag()
        let cancelled = Flag()
        await server.setHandler(for: CallTool.self) { _, _ in
            await started.set()
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                await cancelled.set()
                throw error
            }
            return .init(content: [])
        }
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: .automatic))
        try await client.connect(transport: clientEnd)
        #expect(await client.connectionInfo?.isStateless == true)
        let context = try await client.startToolCall(name: "slow")
        #expect(await eventually { await started.isSet })
        try await client.cancelRequest(context.id)
        #expect(await eventually { await cancelled.isSet })
        await client.disconnect()
        await server.stop()
    }

    @Test("Invalid stream messages distinguish syntax from message errors", arguments: invalidStreamMessages)
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func unreadableMessage(_ body: String, _ expectedCode: Int, _ expectedID: Value) async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        let peer = RawPeer(clientEnd)
        try await server.start(transport: serverEnd)
        try await peer.start()
        try await peer.send(body)
        // Valid notifications and responses must still get no reply.
        try await peer.send(#"{"jsonrpc":"2.0","method":"notifications/vendor"}"#)
        try await peer.send(#"{"jsonrpc":"2.0","id":"response","result":{}}"#)
        try await peer.send(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}"#)
        // Error replies are sent off the receive loop, so wait for the error reply
        // before synchronizing with the ping sentinel.
        #expect(await peer.first { $0.objectValue?["id"] != "sentinel" } != nil)
        try await peer.sync("sentinel")
        #expect(await eventually { await server.inFlightErrorReplyCount == 0 })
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
    func nullIDResult() async throws {
        try await unreadableMessage(#"{"jsonrpc":"2.0","id":null,"result":{}}"#, -32600, .null)
    }

    @Test("A null-id error with a method gets -32600")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func nullIDErrorWithMethod() async throws {
        try await unreadableMessage(
            #"{"jsonrpc":"2.0","id":null,"method":"tools/list","error":{"code":-32603,"message":"x"}}"#,
            -32600, .null)
    }

    @Test(
        "A null-id message with both result and error gets -32600",
        arguments: [
            #"{"jsonrpc":"2.0","id":null,"result":{},"error":{"code":-32700,"message":"Parse error"}}"#,
            #"{"jsonrpc":"2.0","id":null,"result":1e400,"error":{"code":-32700,"message":"Parse error"}}"#,
        ])
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func nullIDResultAndError(_ body: String) async throws {
        try await unreadableMessage(body, -32600, .null)
    }

    @Test("An error response with a null id does not answer a pending Client request with id \"\"")
    func clientNullIDErrorDoesNotAnswerEmptyStringID() async throws {
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        let peer = RawPeer(serverEnd)
        try await peer.start()

        let client = Client(
            info: .init(name: "c", version: "1"),
            configuration: .handshake)
        let connectTask = Task { try await client.connect(transport: clientEnd) }

        #expect(await eventually { await peer.received.count >= 1 })
        let initRequest = try #require(await peer.received.first)
        let initID = try #require(initRequest.objectValue?["id"])
        let initIDJSON = String(decoding: try JSONEncoder().encode(initID), as: UTF8.self)
        try await peer.send(
            #"{"jsonrpc":"2.0","id":\#(initIDJSON),"result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"s","version":"1"}}}"#
        )
        _ = try await connectTask.value

        let emptyIDTask = Task { try await client.send(Ping.request(id: .string(""))) }
        #expect(await eventually {
            await peer.received.contains { $0.objectValue?["id"] == .string("") }
        })

        // Send an unattributed error with "id": null, followed by a normal request/response barrier.
        try await peer.send(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"unattributed"}}"#)
        let sentinelTask = Task { try await client.send(Ping.request(id: .string("sentinel"))) }
        #expect(await eventually {
            await peer.received.contains { $0.objectValue?["id"] == .string("sentinel") }
        })
        try await peer.send(#"{"jsonrpc":"2.0","id":"sentinel","result":{}}"#)
        _ = try await sentinelTask.value

        // Now answer the "" request; if "id": null had hijacked it, emptyIDTask would throw -32600.
        try await peer.send(#"{"jsonrpc":"2.0","id":"","result":{}}"#)
        _ = try await emptyIDTask.value

        await client.disconnect()
        await peer.stop()
    }

    @Test("An error response with a null id does not answer a pending Server request with id \"\"")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func serverNullIDErrorDoesNotAnswerEmptyStringID() async throws {
        let server = await makeServer()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        let peer = RawPeer(clientEnd)
        try await server.start(transport: serverEnd)
        try await peer.start()

        try await peer.send(
            #"{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
        )
        #expect(await eventually {
            await peer.received.contains { $0.objectValue?["id"] == .string("init") }
        })
        try await peer.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        try await peer.sync("after-init")

        let emptyIDTask = try await server.send(Ping.request(id: .string("")))
        #expect(await eventually {
            await peer.received.contains {
                $0.objectValue?["method"] == .string("ping") && $0.objectValue?["id"] == .string("")
            }
        })

        // Send an unattributed error with "id": null, then synchronize so Server.handleResponse processes it first.
        try await peer.send(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"unattributed"}}"#)
        try await peer.sync("sentinel")

        // Now answer the "" request; if "id": null had hijacked it, emptyIDTask would throw -32600.
        try await peer.send(#"{"jsonrpc":"2.0","id":"","result":{}}"#)
        _ = try await emptyIDTask.value

        await peer.stop()
        await server.stop()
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
        guard case .stream(let events) = response.body else {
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
        guard case .stream(let events) = response.body else {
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
        guard case .stream(let events) = response.body else {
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

    @Test("Behind the stateless HTTP transport the admission check gates handshake requests")
    @available(*, deprecated, message: "Uses the deprecated sampling and logging APIs (SEP-2577)")
    func sessionlessAdmissionCheck() async throws {
        let call = #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"era"}}"#
        let initialize =
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
        func error(_ response: HTTPResponse) throws -> Int? {
            let body = try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
            return body.objectValue?["error"]?.objectValue?["code"]?.intValue
        }

        // The admission check runs for `initialize` (with clientInfo from its params)
        // and for every other handshake request (with nil clientInfo/capabilities) with the HTTP request.
        let hooked = await makeServer { context in
            if context.method == Initialize.name {
                #expect(context.clientInfo?.name == "c")
                return
            }
            #expect(context.clientInfo == nil)
            #expect(context.clientCapabilities == nil)
            guard context.httpRequest?.value(forHeader: "Authorization") == "Bearer ok" else {
                throw MCPError.invalidRequest("Not authorized")
            }
        }
        let hookedTransport = StatelessHTTPServerTransport()
        try await hooked.start(transport: hookedTransport)
        #expect(try error(await sessionlessPost(hookedTransport, initialize, version: nil)) == nil)
        #expect(try error(await sessionlessPost(hookedTransport, call)) == -32600)
        #expect(
            try error(await sessionlessPost(hookedTransport, call, headers: ["Authorization": "Bearer ok"])) == nil)
        await hooked.stop()
    }
}
