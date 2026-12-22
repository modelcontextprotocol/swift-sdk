import Foundation
import Logging
import Testing

@testable import MCP

private enum AdmissionIntegerCall: MCP.Method {
    static let name = "test/integer"
    struct Parameters: Codable, Hashable, Sendable { let value: Int }
    typealias Result = Value
}

extension Server {
    fileprivate func pauseAdmissionDispatch(_ barrier: @escaping @Sendable () async -> Void) {
        admissionDispatchBarrier = barrier
    }
}

private enum AdmissionCall: MCP.Method {
    static let name = "test/admission"
    typealias Parameters = Value
    typealias Result = Value
}

private actor AdmissionCleanupActions {
    private var actions: [@Sendable () async -> Void] = []
    func append(_ action: @escaping @Sendable () async -> Void) { actions.append(action) }
    func finish() async {
        let pending = Array(actions.reversed())
        actions = []
        for action in pending { await action() }
    }
}

private struct AdmissionCleanup: TestTrait, SuiteTrait, TestScoping {
    @TaskLocal static var actions: AdmissionCleanupActions?
    var isRecursive: Bool { true }
    func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        let actions = AdmissionCleanupActions()
        try await Self.$actions.withValue(actions) {
            do { try await function() }
            catch { await actions.finish(); throw error }
            await actions.finish()
        }
    }
}

/// Intentionally ignores cancellation to exercise capacity retained until real exit.
private actor AdmissionGate {
    private(set) var names: [String] = []
    private(set) var finished: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var released: Set<String> = []
    private var isOpen = false
    private var running = 0
    private(set) var peak = 0

    func call(_ name: String) async -> Value {
        names.append(name)
        running += 1
        peak = max(peak, running)
        if !isOpen && !released.contains(name) {
            await withCheckedContinuation { waiters[name, default: []].append($0) }
        }
        running -= 1
        finished.insert(name)
        return ["name": .string(name)]
    }

    func release(_ name: String) {
        released.insert(name)
        for waiter in waiters.removeValue(forKey: name) ?? [] { waiter.resume() }
    }

    func open() {
        isOpen = true
        let current = waiters.values.flatMap { $0 }
        waiters = [:]
        for waiter in current { waiter.resume() }
    }
}

private actor AdmissionTransport: Transport {
    nonisolated let logger = Logger(label: "admission-tests", factory: { _ in SwiftLogNoOpLogHandler() })
    private let stream: AsyncThrowingStream<Data, any Error>
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation
    private var connected = false
    private var blockedIDs: Set<String> = []
    private var blockAllResponses = false
    private var blockBatches = false
    private var publishBeforeBlocking = false
    private var nextWaiter = 0
    private var waiters: [Int: CheckedContinuation<Void, any Error>] = [:]
    private(set) var messages: [Value] = []
    private var contextBlocked = false
    private var contextWaiters: [CheckedContinuation<HTTPRequest?, Never>] = []
    private(set) var contextLookups = 0
    var blockedSendCount: Int { waiters.count }

    init() { (stream, continuation) = AsyncThrowingStream.makeStream() }
    func connect() async throws { connected = true }
    func receive() -> AsyncThrowingStream<Data, any Error> { stream }
    func disconnect() async {
        connected = false
        unblockContext()
        let pending = waiters.values
        waiters = [:]
        for waiter in pending { waiter.resume(throwing: MCPError.connectionClosed) }
        continuation.finish()
    }
    func feed(_ value: Value) throws { continuation.yield(try JSONEncoder().encode(value)) }
    func feedRaw(_ data: Data) { continuation.yield(data) }
    func publishBeforeSendReturns() { publishBeforeBlocking = true }
    func finishInbound() { continuation.finish() }
    func blockContext() { contextBlocked = true }
    func unblockContext() {
        contextBlocked = false
        let pending = contextWaiters
        contextWaiters = []
        for waiter in pending { waiter.resume(returning: nil) }
    }
    func httpRequest(for id: ID) async -> HTTPRequest? {
        contextLookups += 1
        guard contextBlocked else { return nil }
        return await withCheckedContinuation { contextWaiters.append($0) }
    }
    func block(ids: Set<String> = [], allResponses: Bool = false, batches: Bool = false) {
        blockedIDs = ids; blockAllResponses = allResponses; blockBatches = batches
    }
    func unblock() {
        blockedIDs = []; blockAllResponses = false; blockBatches = false
        let pending = waiters.values
        waiters = [:]
        for waiter in pending { waiter.resume() }
    }
    private func cancel(_ token: Int) { waiters.removeValue(forKey: token)?.resume(throwing: CancellationError()) }
    func send(_ data: Data, options: TransportSendOptions) async throws {
        guard connected else { throw MCPError.connectionClosed }
        let value = try JSONDecoder().decode(Value.self, from: data)
        let object = value.objectValue
        let blocked = (blockBatches && value.arrayValue != nil)
            || (blockAllResponses && object?["method"] == nil)
            || object?["id"]?.stringValue.map { blockedIDs.contains($0) } == true
        if publishBeforeBlocking { messages.append(value) }
        if blocked {
            nextWaiter += 1
            let token = nextWaiter
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, any Error>) in
                    if Task.isCancelled { waiter.resume(throwing: CancellationError()) }
                    else { waiters[token] = waiter }
                }
            } onCancel: { Task { await self.cancel(token) } }
        }
        guard connected else { throw MCPError.connectionClosed }
        if !publishBeforeBlocking { messages.append(value) }
    }
    func reply(_ id: String) -> Value? {
        messages.first { $0.objectValue?["id"]?.stringValue == id && $0.objectValue?["method"] == nil }
    }
    func outgoing(_ method: String) -> Value? { messages.first { $0.objectValue?["method"]?.stringValue == method } }
    func batch() -> [Value]? { messages.compactMap(\.arrayValue).first }
}

@Suite("Server request admission", .timeLimit(.minutes(2)), AdmissionCleanup())
struct ServerRequestAdmissionTests {
    private func request(
        _ id: String, name: String? = nil, method: String = AdmissionCall.name, stateless: Bool = false
    ) -> Value {
        var params: [String: Value] = ["name": .string(name ?? id)]
        if stateless {
            params["_meta"] = .object([
                MetaKey.protocolVersion: "2026-07-28", MetaKey.clientCapabilities: [:],
            ])
        }
        return ["jsonrpc": "2.0", "id": .string(id), "method": .string(method), "params": .object(params)]
    }
    private func cancel(_ id: String) -> Value {
        ["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": .string(id)]]
    }
    private func fixture(
        limit: Int? = 1, queued: Int = 0, check: Server.AdmissionCheck? = nil
    ) async throws -> (Server, AdmissionTransport, AdmissionGate) {
        let server = Server(
            name: "admission", version: "1",
            configuration: .init(maximumConcurrentRequests: limit, maximumQueuedRequests: queued),
            admissionCheck: check)
        let gate = AdmissionGate()
        await server.setHandler(for: AdmissionCall.self) { params, _ in
            await gate.call(params.objectValue?["name"]?.stringValue ?? "missing")
        }
        let transport = AdmissionTransport()
        try await server.start(transport: transport)
        return (server, transport, gate)
    }
    private func reply(_ id: String, from transport: AdmissionTransport) async throws -> Value {
        #expect(await eventually { await transport.reply(id) != nil })
        return try #require(await transport.reply(id))
    }

    @Test("Admission configuration clamps, defaults, round-trips, and has option parity")
    func configuration() throws {
        #expect(Server.Configuration().maximumConcurrentRequests == nil)
        #expect(Server.Configuration().maximumQueuedRequests == 0)
        let legacyInitializer: (Bool, [String], [String: CacheHint], CacheHint, Int, Int, Int)
            -> Server.Configuration = Server.Configuration.init
        let legacy = legacyInitializer(false, Version.stateless + Version.handshake, [:], .uncached, 1000, 100, 256)
        #expect(legacy == Server.Configuration(maximumConcurrentRequests: nil))
        var config = Server.Configuration(maximumConcurrentRequests: 0, maximumQueuedRequests: -1)
        #expect(config.maximumConcurrentRequests == 1 && config.maximumQueuedRequests == 0)
        config.maximumConcurrentRequests = -99; config.maximumQueuedRequests = -99
        #expect(config.maximumConcurrentRequests == 1 && config.maximumQueuedRequests == 0)
        let options: Server.Configuration = [.maximumConcurrentRequests(4), .maximumQueuedRequests(8)]
        #expect(options == .init(maximumConcurrentRequests: 4, maximumQueuedRequests: 8))
        let unlimited: Server.Configuration = [.maximumConcurrentRequests(4), .maximumConcurrentRequests(nil)]
        #expect(unlimited.maximumConcurrentRequests == nil)
        let data = try JSONEncoder().encode(options)
        let wire = try JSONDecoder().decode(Value.self, from: data)
        #expect(wire.objectValue?["maximumConcurrentRequests"] == 4)
        #expect(wire.objectValue?["maximumQueuedRequests"] == 8)
        #expect(try JSONDecoder().decode(Server.Configuration.self, from: data) == options)
        #expect(try JSONDecoder().decode(Server.Configuration.self, from: Data("{}".utf8)) == .default)
        for (key, value) in [("maximumConcurrentRequests", 0), ("maximumConcurrentRequests", -1), ("maximumQueuedRequests", -1)] {
            do {
                _ = try JSONDecoder().decode(Server.Configuration.self, from: Data("{\"\(key)\":\(value)}".utf8))
                Issue.record("Invalid count decoded")
            } catch DecodingError.dataCorrupted(let context) {
                #expect(context.codingPath.last?.stringValue == key)
            }
        }
    }

    @Test("Four execute, eight wait without handler tasks, and the thirteenth gets -32603")
    func saturation() async throws {
        let (server, transport, gate) = try await fixture(limit: 4, queued: 8)
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        for i in 0..<13 { try await transport.feed(request("r\(i)")) }
        let error = try await reply("r12", from: transport)
        expectWire(error, matches: ["id": "r12", "error": ["code": -32603, "message": "Internal error: Server overloaded"]])
        #expect(await eventually { await gate.names.count == 4 })
        #expect(await server.activeApplicationRequestCount == 4)
        #expect(await server.queuedApplicationRequestCount == 8)
        #expect(await server.pendingRequestTaskCount <= 4)
        await gate.open()
        #expect(await eventually { await gate.names.count == 12 })
        #expect(await eventually { await server.activeApplicationRequestCount == 0 })
        #expect(await gate.peak <= 4)
    }

    @Test("A configured limit alone refuses at capacity; unlimited remains the default")
    func noImplicitQueue() async throws {
        for limit in [Int?.none, 1] {
            let (server, transport, gate) = try await fixture(limit: limit)
            await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
            try await transport.feed(request("a"))
            #expect(await eventually { await gate.names == ["a"] })
            try await transport.feed(request("b"))
            if limit != nil { _ = try await reply("b", from: transport); #expect(await gate.names == ["a"]) }
            else { #expect(await eventually { await gate.names.count == 2 }) }
            #expect(await server.queuedApplicationRequestCount == 0)
            await gate.open(); await server.stop()
        }
    }

    @Test("Queued work enters FIFO and queued cancellation never calls its handler")
    func fifoAndCancellation() async throws {
        let (server, transport, gate) = try await fixture(queued: 3)
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        try await transport.feed(request("a"))
        #expect(await eventually { await gate.names == ["a"] })
        for id in ["b", "cancelled", "c"] { try await transport.feed(request(id)) }
        #expect(await eventually { await server.queuedApplicationRequestCount == 3 })
        try await transport.feed(cancel("cancelled"))
        #expect(await eventually { await server.queuedApplicationRequestCount == 2 })
        await gate.release("a")
        #expect(await eventually { await gate.names == ["a", "b"] })
        await gate.release("b")
        #expect(await eventually { await gate.names == ["a", "b", "c"] })
        #expect(await transport.reply("cancelled") == nil)
    }

    @Test("Cancellation of an uncooperative active handler retains capacity until exit")
    func cancelledActiveRetainsSlot() async throws {
        let (server, transport, gate) = try await fixture(queued: 1)
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        try await transport.feed(request("active"))
        #expect(await eventually { await gate.names == ["active"] })
        try await transport.feed(cancel("active"))
        #expect(await eventually { await server.pendingRequestTaskCount == 0 })
        try await transport.feed(request("queued")); try await transport.feed(request("overload"))
        _ = try await reply("overload", from: transport)
        #expect(await server.activeApplicationRequestCount == 1)
        #expect(await gate.names == ["active"])
        await gate.release("active")
        #expect(await eventually { await gate.names == ["active", "queued"] })
        #expect(await transport.reply("active") == nil)
    }

    @Test("Application response backpressure keeps its slot without blocking ping or refusals")
    func blockedOutput() async throws {
        let (server, transport, gate) = try await fixture(queued: 1)
        await AdmissionCleanup.actions?.append { await transport.unblock(); await gate.open(); await server.stop() }
        await gate.open(); await transport.block(ids: ["a"])
        try await transport.feed(request("a"))
        #expect(await eventually { await transport.blockedSendCount == 1 })
        try await transport.feed(request("b")); try await transport.feed(request("refused"))
        try await transport.feed(request("ping", method: Ping.name))
        _ = try await reply("ping", from: transport); _ = try await reply("refused", from: transport)
        #expect(await gate.names == ["a"])
        #expect(await server.activeApplicationRequestCount == 1)
        await transport.unblock()
        _ = try await reply("b", from: transport)
    }

    @Test("Ping uses a separate bounded pool, preserving custom handlers and admission hooks")
    func pingSemantics() async throws {
        let checks = Counter(); let pings = Counter()
        let (server, transport, gate) = try await fixture(check: { _ in await checks.increment() })
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        await server.setHandler(for: Ping.self) { _, _ in await pings.increment(); return .init() }
        try await transport.feed(request("a"))
        #expect(await eventually { await gate.names.count == 1 })
        try await transport.feed(request("ping", method: Ping.name))
        _ = try await reply("ping", from: transport)
        #expect(await pings.value == 1)
        #expect(await checks.value == 2)
        try await transport.feed(request("removed-ping", method: Ping.name, stateless: true))
        let removed = try await reply("removed-ping", from: transport)
        #expect(removed.objectValue?["error"]?.objectValue?["code"] == -32601)
        #expect(await pings.value == 1)
    }

    @Test("A blocked refusal burst cannot starve the separately bounded ping pool or cancellation")
    func boundedControlResponses() async throws {
        let (server, transport, gate) = try await fixture()
        await AdmissionCleanup.actions?.append { await transport.unblock(); await gate.open(); await server.stop() }
        try await transport.feed(request("a"))
        #expect(await eventually { await gate.names.count == 1 })
        await transport.block(allResponses: true)
        for i in 0..<1100 { try await transport.feed(request("refusal-\(i)")) }
        for i in 0..<16 { try await transport.feed(request("ping-\(i)", method: Ping.name)) }
        try await transport.feed(cancel("a"))
        #expect(await eventually { await server.pendingRequestTaskCount == 0 })
        #expect(await server.activePingRequestCount == Server.maximumConcurrentPingRequests)
        #expect(await server.inFlightErrorReplyCount <= Server.errorReplyQueueCapacity)
        #expect(await server.inFlightErrorReplyBytes <= Server.defaultErrorReplyQueueByteCapacity)
        #expect(await server.activeApplicationRequestCount == 1)
        await transport.unblock(); await gate.open()
    }

    @Test("Single and batch requests share capacity; a larger batch completes through fewer slots")
    func batchAdmission() async throws {
        let (server, transport, gate) = try await fixture(limit: 2, queued: 8)
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        try await transport.feed(.array((0..<5).map { request("batch-\($0)") }))
        #expect(await eventually { await gate.names.count == 2 })
        try await transport.feed(request("outside"))
        #expect(await eventually { await server.queuedApplicationRequestCount == 4 })
        #expect(await server.pendingRequestTaskCount <= 2)
        await gate.open()
        #expect(await eventually { await transport.batch()?.count == 5 })
        _ = try await reply("outside", from: transport)
        let batch = try #require(await transport.batch())
        #expect(batch.compactMap { $0.objectValue?["id"]?.stringValue } == (0..<5).map { "batch-\($0)" })
        #expect(batch.allSatisfy { $0.objectValue?["result"] != nil })
        #expect(await gate.peak <= 2)
    }

    @Test("Final batch delivery retains capacity while releasing IDs before sending")
    func blockedBatchDelivery() async throws {
        let (server, transport, gate) = try await fixture(queued: 2)
        await AdmissionCleanup.actions?.append { await transport.unblock(); await gate.open(); await server.stop() }
        await gate.open(); await transport.block(batches: true)
        await transport.publishBeforeSendReturns()
        try await transport.feed(.array([request("b1"), request("b2")]))
        #expect(await eventually { await transport.blockedSendCount == 1 })
        #expect(await transport.batch()?.count == 2)
        #expect(await server.activeApplicationRequestCount == 1)
        try await transport.feed(request("b1"))
        try await transport.feed(request("outside"))
        #expect(await eventually { await server.queuedApplicationRequestCount == 2 })
        #expect(await gate.names == ["b1", "b2"])
        await transport.unblock()
        _ = try await reply("outside", from: transport)
    }

    private func finishInputDuringSend(_ transport: AdmissionTransport, server: Server) async throws {
        await transport.finishInbound()
        // Observe EOF before releasing any writes. A premature loop exit is a failure too.
        try #require(await eventually {
            if await server.isEndingLoop { return true }
            return await !server.isRunning
        })
        #expect(await server.isEndingLoop)
    }

    @Test("Graceful EOF drains admitted replies but discards queued requests", arguments: [false, true])
    func eofDrainsAdmittedReplies(stateless: Bool) async throws {
        let (server, transport, gate) = try await fixture(limit: 2, queued: 1)
        await AdmissionCleanup.actions?.append { await transport.unblock(); await gate.open(); await server.stop() }
        await server.setErrorReplyDrainTimeout(.seconds(60))
        await gate.open()
        await transport.block(allResponses: true)
        try await transport.feed(request("ordinary", stateless: stateless))
        try await transport.feed(request("unknown", method: "unknown/method", stateless: stateless))
        try await transport.feed(request("queued", stateless: stateless))
        try #require(await eventually { await transport.blockedSendCount == 2 })
        try #require(await eventually { await server.queuedApplicationRequestCount == 1 })

        try await finishInputDuringSend(transport, server: server)
        await transport.unblock()
        try await server.waitUntilFinished()

        #expect(await gate.names == ["ordinary"])
        #expect(await transport.messages.count == 2)
        expectWire(try #require(await transport.reply("ordinary")), matches: ["result": ["name": "ordinary"]])
        expectWire(try #require(await transport.reply("unknown")), matches: ["error": ["code": -32601]])
        #expect(await server.queuedApplicationRequestCount == 0)
    }

    @Test("Graceful EOF drains a batch and a standalone ping already being sent")
    func eofDrainsBatchAndPing() async throws {
        let (server, transport, gate) = try await fixture(queued: 1)
        await AdmissionCleanup.actions?.append { await transport.unblock(); await gate.open(); await server.stop() }
        await server.setErrorReplyDrainTimeout(.seconds(60))
        await gate.open()
        await transport.block(allResponses: true)
        try await transport.feed(.array([request("a"), request("b")]))
        try await transport.feed(request("ping", method: Ping.name))
        try #require(await eventually { await transport.blockedSendCount == 2 })

        try await finishInputDuringSend(transport, server: server)
        await transport.unblock()
        try await server.waitUntilFinished()

        let batch = try #require(await transport.batch())
        #expect(batch.compactMap { $0.objectValue?["id"]?.stringValue } == ["a", "b"])
        #expect(batch.allSatisfy { $0.objectValue?["result"] != nil })
        #expect(await transport.reply("ping")?.objectValue?["result"] != nil)
    }

    @Test("Timeout or concurrent stop cancels a stalled admitted send on EOF", arguments: [false, true])
    func eofCancelsStalledReply(stop: Bool) async throws {
        let (server, transport, gate) = try await fixture()
        await AdmissionCleanup.actions?.append { await transport.unblock(); await gate.open(); await server.stop() }
        await server.setErrorReplyDrainTimeout(stop ? .seconds(60) : .zero)
        await gate.open()
        await transport.block(allResponses: true)
        try await transport.feed(request("blocked"))
        try #require(await eventually { await transport.blockedSendCount == 1 })

        if stop {
            try await finishInputDuringSend(transport, server: server)
            await server.stop()
        } else {
            await transport.finishInbound()
        }
        try #require(await eventually { await !server.isRunning })
        try await server.waitUntilFinished()
        #expect(await eventually { await transport.blockedSendCount == 0 })
        #expect(await transport.messages.isEmpty)
    }

    @Test("EOF and stop discard queued work; old completion cannot release a restarted connection's slot",
          arguments: [false, true])
    func generationCleanup(eof: Bool) async throws {
        let (server, transport, gate) = try await fixture(queued: 1)
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        try await transport.feed(request("same", name: "old")); try await transport.feed(request("never"))
        #expect(await eventually {
            let names = await gate.names
            let queued = await server.queuedApplicationRequestCount
            return names == ["old"] && queued == 1
        })
        if eof {
            await transport.finishInbound(); try await server.waitUntilFinished()
            #expect(await server.startingRequestCount == 0)
        }
        else { await server.stop() }
        let next = AdmissionTransport()
        try await server.start(transport: next)
        let completions = await server.completedAdmissionDispatchCount
        try await next.feed(request("same", name: "new"))
        #expect(await eventually { await gate.names.contains("new") })
        await gate.release("old")
        #expect(await eventually { await server.completedAdmissionDispatchCount > completions })
        try await next.feed(request("probe", method: Ping.name))
        _ = try await reply("probe", from: next)
        try await next.feed(request("capacity-probe"))
        #expect(await eventually { await server.queuedApplicationRequestCount == 1 })
        #expect(await server.activeApplicationRequestCount == 1)
        #expect(await gate.names.contains("never") == false)
    }

    @Test("Elicitation responses bypass a full application queue and release capacity")
    func elicitationUnderSaturation() async throws {
        let (server, transport, gate) = try await fixture(queued: 1)
        let calls = Counter()
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        await server.setHandler(for: AdmissionCall.self) { params, context in
            await calls.increment()
            if params.objectValue?["name"] == "waiting" {
                _ = try await context.requestElicitation(message: "Proceed?", requestedSchema: .init())
            }
            return ["done": true]
        }
        try await transport.feed([
            "jsonrpc": "2.0", "id": "init", "method": "initialize",
            "params": ["protocolVersion": "2025-11-25", "capabilities": ["elicitation": [:]],
                       "clientInfo": ["name": "raw", "version": "1"]],
        ])
        _ = try await reply("init", from: transport)
        try await transport.feed(["jsonrpc": "2.0", "method": "notifications/initialized"])
        try await transport.feed(request("waiting"))
        #expect(await eventually { await transport.outgoing(CreateElicitation.name) != nil })
        let elicitation = try #require(await transport.outgoing(CreateElicitation.name))
        let id = try #require(elicitation.objectValue?["id"])
        try await transport.feed(request("queued")); try await transport.feed(request("overload"))
        _ = try await reply("overload", from: transport)
        #expect(await calls.value == 1)
        try await transport.feed(["jsonrpc": "2.0", "id": id, "result": ["action": "accept"]])
        _ = try await reply("waiting", from: transport)
        _ = try await reply("queued", from: transport)
        #expect(await calls.value == 2)
    }

    @Test("Open subscription streams release application capacity and retain their own stream limit")
    func subscriptionsReleaseCapacity() async throws {
        let server = Server(
            name: "streams", version: "1", capabilities: [.tools(listChanged: true)],
            configuration: .init(maximumSubscriptionStreams: 1, maximumConcurrentRequests: 1))
        let transport = AdmissionTransport(); let gate = AdmissionGate()
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        await server.setHandler(for: AdmissionCall.self) { _, _ in await gate.call("regular") }
        try await server.start(transport: transport)
        let params: Value = ["notifications": ["toolsListChanged": true], "_meta": [
            MetaKey.protocolVersion: "2026-07-28", MetaKey.clientCapabilities: [:],
        ]]
        try await transport.feed(["jsonrpc": "2.0", "id": "listen", "method": "subscriptions/listen", "params": params])
        #expect(await eventually { await transport.outgoing(SubscriptionsAcknowledgedNotification.name) != nil })
        #expect(await server.activeApplicationRequestCount == 0)
        #expect(await server.listenRequestCount == 1)
        try await transport.feed(request("ordinary", stateless: true))
        #expect(await eventually { await gate.names == ["regular"] })
        #expect(await server.listenRequestCount == 1)
        await gate.open(); _ = try await reply("ordinary", from: transport)
        #expect(await eventually { await server.activeApplicationRequestCount == 0 })
        try await transport.feed(["jsonrpc": "2.0", "id": "second", "method": "subscriptions/listen", "params": params])
        let second = try await reply("second", from: transport)
        #expect(second.objectValue?["error"]?.objectValue?["code"] == -32600)
        #expect(await server.listenRequestCount == 1)
        await server.stop()
        let closing = try #require(await transport.reply("listen"))
        #expect(closing.objectValue?["result"] != nil)
    }

    @Test("Queued cancellation churn releases payloads and bounds cleared FIFO storage")
    func queueCancellationStorage() async throws {
        let (server, transport, gate) = try await fixture(queued: 2)
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        try await transport.feed(request("busy"))
        #expect(await eventually { await gate.names == ["busy"] })
        try await transport.feed(request("anchor"))
        for i in 0..<160 {
            let id = "cancel-\(i)"
            try await transport.feed(request(id)); try await transport.feed(cancel(id))
        }
        try await transport.feed(request("sync", method: Ping.name))
        _ = try await reply("sync", from: transport)
        #expect(await server.queuedApplicationRequestCount == 1)
        #expect(await server.queuedApplicationRequestStorageCount <= 130)
        #expect(await gate.names == ["busy"])
        try await transport.feed(cancel("anchor"))
        try await transport.feed(request("sync2", method: Ping.name))
        _ = try await reply("sync2", from: transport)
        #expect(await server.queuedApplicationRequestStorageCount == 0)
    }


    @Test("Cancelled IDs may be reused without releasing the replacement's execution slot")
    func cancelledIDReuse() async throws {
        let (server, transport, gate) = try await fixture(queued: 1)
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        try await transport.feed(request("same", name: "old"))
        #expect(await eventually { await gate.names == ["old"] })
        try await transport.feed(cancel("same"))
        #expect(await eventually { await server.pendingRequestTaskCount == 0 })
        try await transport.feed(request("same", name: "new"))
        #expect(await eventually { await server.queuedApplicationRequestCount == 1 })
        await gate.release("old")
        #expect(await eventually { await gate.names == ["old", "new"] })
        #expect(await server.activeApplicationRequestCount == 1)
        await gate.release("new")
        let response = try await reply("same", from: transport)
        #expect(response.objectValue?["result"]?.objectValue?["name"] == "new")
    }

    @Test("A full ping pool still rejects stateless ping with -32601")
    func saturatedStatelessPing() async throws {
        let (server, transport, gate) = try await fixture()
        await AdmissionCleanup.actions?.append { await transport.unblock(); await gate.open(); await server.stop() }
        await transport.block(allResponses: true)
        for i in 0..<Server.maximumConcurrentPingRequests {
            try await transport.feed(request("p-\(i)", method: Ping.name))
        }
        #expect(await eventually { await server.activePingRequestCount == Server.maximumConcurrentPingRequests })
        try await transport.feed(request("removed", method: Ping.name, stateless: true))
        #expect(await eventually { await server.inFlightErrorReplyCount == 1 })
        await transport.unblock()
        let response = try await reply("removed", from: transport)
        #expect(response.objectValue?["error"]?.objectValue?["code"] == -32601)
    }

    @Test("Cancellation of a batch's last queued item preserves earlier replies for bounded delivery")
    func cancelledBatchDelivery() async throws {
        let (server, transport, gate) = try await fixture(queued: 1)
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        try await transport.feed(request("busy"))
        #expect(await eventually { await gate.names == ["busy"] })
        try await transport.feed(.array([
            ["jsonrpc": "2.0", "id": "p", "method": 7], request("cancelled"),
        ]))
        #expect(await eventually { await server.queuedApplicationRequestCount == 1 })
        try await transport.feed(cancel("cancelled"))
        try await transport.feed(request("sync", method: Ping.name))
        _ = try await reply("sync", from: transport)
        #expect(await server.queuedApplicationRequestCount == 1)
        #expect(await transport.batch() == nil)
        await gate.release("busy")
        #expect(await eventually { await transport.batch()?.count == 1 })
        let response = try #require(await transport.batch())
        #expect(response.first?.objectValue?["id"] == "p")
        #expect(response.first?.objectValue?["error"]?.objectValue?["code"] == -32600)
        #expect(await gate.names == ["busy"])
    }


    @Test("Capacity is reserved before a suspending HTTP context lookup")
    func admissionBeforeContextLookup() async throws {
        let (server, transport, gate) = try await fixture(queued: 1)
        await AdmissionCleanup.actions?.append { await transport.unblockContext(); await gate.open(); await server.stop() }
        await gate.open(); await transport.blockContext()
        try await transport.feed(request("a"))
        #expect(await eventually { await transport.contextLookups == 1 })
        try await transport.feed(request("b")); try await transport.feed(request("refused"))
        _ = try await reply("refused", from: transport)
        #expect(await transport.contextLookups == 1)
        #expect(await server.pendingRequestTaskCount == 0)
        #expect(await server.activeApplicationRequestCount == 1)
        #expect(await server.queuedApplicationRequestCount == 1)
        await transport.unblockContext()
        _ = try await reply("b", from: transport)
    }

    @Test("Stateless HTTP routes overload and success to the correct exchange even when client IDs match")
    func statelessHTTPRouting() async throws {
        let gate = AdmissionGate()
        let server = Server(name: "http", version: "1", configuration: .init(maximumConcurrentRequests: 1))
        let transport = StatelessHTTPServerTransport()
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        await server.setHandler(for: AdmissionCall.self) { params, _ in
            await gate.call(params.objectValue?["name"]?.stringValue ?? "missing")
        }
        try await server.start(transport: transport)
        func http(_ name: String) throws -> HTTPRequest {
            HTTPRequest(
                method: "POST", headers: [
                    "Content-Type": "application/json", "Accept": "application/json",
                    "MCP-Protocol-Version": "2026-07-28", MCPRequestHeaders.method: AdmissionCall.name,
                ], body: try JSONEncoder().encode(request("same", name: name, stateless: true)), path: "/mcp")
        }
        let firstRequest = try http("first")
        let first = Task { await transport.handleRequest(firstRequest) }
        #expect(await eventually { await gate.names == ["first"] })
        let refused = await transport.handleRequest(try http("second"))
        let error = try JSONDecoder().decode(Value.self, from: #require(refused.bodyData))
        #expect(error.objectValue?["id"] == "same")
        #expect(error.objectValue?["error"]?.objectValue?["code"] == -32603)
        #expect(await gate.names == ["first"])
        await gate.release("first")
        let response = await first.value
        let success = try JSONDecoder().decode(Value.self, from: #require(response.bodyData))
        #expect(success.objectValue?["id"] == "same")
        #expect(success.objectValue?["result"]?.objectValue?["name"] == "first")
    }

    @Test("Response IDs can be reused before send returns, without releasing execution capacity",
          arguments: ["normal", "early", "overload"])
    func reuseAfterDelivery(kind: String) async throws {
        let (server, transport, gate) = try await fixture(limit: 2, queued: 2)
        await AdmissionCleanup.actions?.append { await transport.unblock(); await gate.open(); await server.stop() }
        await transport.publishBeforeSendReturns()
        await transport.block(ids: ["reuse"])
        if kind == "overload" {
            for id in ["busy1", "busy2", "queued1", "queued2"] { try await transport.feed(request(id)) }
            #expect(await eventually { await server.queuedApplicationRequestCount == 2 })
        } else { await gate.open() }
        try await transport.feed(request("reuse", method: kind == "early" ? "unknown/method" : AdmissionCall.name))
        _ = try await reply("reuse", from: transport)
        #expect(await eventually { await transport.blockedSendCount == 1 })
        if kind == "normal" { #expect(await server.activeApplicationRequestCount == 1) }
        try await transport.feed(request("reuse", method: Ping.name))
        #expect(await eventually { await transport.blockedSendCount == 2 })
        let replies = await transport.messages.filter { $0.objectValue?["id"]?.stringValue == "reuse" }
        #expect(replies.count == 2)
        #expect(replies.last?.objectValue?["result"] != nil)
    }

    @Test("Queued slow-path and initialize requests retain no raw frames")
    func queuedRawFrames() async throws {
        let (server, transport, gate) = try await fixture(queued: 3)
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        try await transport.feed(request("busy"))
        #expect(await eventually { await gate.names == ["busy"] })
        let fast = try JSONEncoder().encode(request("fast"))
        await transport.feedRaw(fast)
        #expect(await eventually { await server.queuedApplicationRequestCount == 1 })
        #expect(await server.queuedApplicationRequestRawByteCount == fast.count)
        let data = try JSONEncoder().encode(request("slow"))
        let escaped = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "method", with: "meth\\u006fd")
        await transport.feedRaw(Data(escaped.utf8))
        try await transport.feed(request("init", method: Initialize.name))
        #expect(await eventually { await server.queuedApplicationRequestCount == 3 })
        #expect(await server.queuedApplicationRequestRawByteCount == fast.count)
        await gate.open()
        let slow = try await reply("slow", from: transport)
        #expect(slow.objectValue?["result"] != nil)
    }

    @Test("Saturated ping validates missing version and malformed progress tokens",
          arguments: [false, true])
    func saturatedPingValidation(malformedProgress: Bool) async throws {
        let server = Server(name: "stateless", version: "1", configuration: .init(
            protocolVersions: Version.stateless, maximumConcurrentRequests: 1))
        let transport = AdmissionTransport()
        try await server.start(transport: transport)
        await AdmissionCleanup.actions?.append { await transport.unblock(); await server.stop() }
        await transport.block(ids: Set((0..<4).map { "held-\($0)" }))
        for i in 0..<4 { try await transport.feed(request("held-\(i)", method: Ping.name)) }
        #expect(await eventually { await transport.blockedSendCount == 4 })
        var probe = request("probe", method: Ping.name)
        if malformedProgress {
            probe = ["jsonrpc": "2.0", "id": "probe", "method": "ping",
                     "params": ["_meta": [MetaKey.protocolVersion: "2026-07-28",
                                          MetaKey.clientCapabilities: [:], "progressToken": []]]]
        }
        try await transport.feed(probe)
        let response = try await reply("probe", from: transport)
        #expect(response.objectValue?["error"]?.objectValue?["code"] == -32602)
    }

    @Test("Mixed batches cannot consume standalone ping delivery slots")
    func mixedBatchPingIsolation() async throws {
        let (server, transport, gate) = try await fixture(queued: 1)
        await AdmissionCleanup.actions?.append { await transport.unblock(); await gate.open(); await server.stop() }
        await gate.open(); await transport.block(batches: true)
        try await transport.feed(.array([request("app"), request("batch-ping", method: Ping.name)]))
        #expect(await eventually { await transport.blockedSendCount == 1 })
        #expect(await server.activeApplicationRequestCount == 1)
        #expect(await server.activePingRequestCount == 0)
        try await transport.feed(request("health", method: Ping.name))
        let health = try await reply("health", from: transport)
        #expect(health.objectValue?["result"] != nil)
    }

    @Test("Mixed and all-refused batches complete and release refused IDs", arguments: [false, true])
    func refusedBatches(allRefused: Bool) async throws {
        let (server, transport, gate) = try await fixture()
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        if allRefused {
            try await transport.feed(request("busy"))
            #expect(await eventually { await gate.names == ["busy"] })
        }
        try await transport.feed(.array([request("one"), request("two")]))
        if !allRefused {
            #expect(await eventually { await gate.names == ["one"] })
            await gate.open()
        }
        #expect(await eventually { await transport.batch()?.count == 2 })
        let response = try #require(await transport.batch())
        #expect(response[1].objectValue?["error"]?.objectValue?["code"] == -32603)
        if allRefused { #expect(response[0].objectValue?["error"]?.objectValue?["code"] == -32603) }
        else { #expect(response[0].objectValue?["result"] != nil) }
        try await transport.feed(request("two", method: Ping.name))
        let reused = try await reply("two", from: transport)
        #expect(reused.objectValue?["result"] != nil)
    }

    @Test("Queued and completed batch IDs remain protected before aggregate delivery", arguments: [false, true])
    func duplicateAdmissionIDs(batch: Bool) async throws {
        let (server, transport, gate) = try await fixture(limit: batch ? 2 : 1, queued: 1)
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        if batch {
            try await transport.feed(.array([request("owned"), request("busy")]))
            #expect(await eventually { await gate.names.count == 2 })
            await gate.release("owned")
            #expect(await eventually { await server.completedAdmissionDispatchCount == 1 })
        } else {
            try await transport.feed(request("busy")); try await transport.feed(request("owned"))
            #expect(await eventually { await server.queuedApplicationRequestCount == 1 })
        }
        try await transport.feed(request("owned", method: Ping.name))
        let duplicate = try await reply("owned", from: transport)
        #expect(duplicate.objectValue?["error"]?.objectValue?["code"] == -32600)
    }

    @Test("IDs queued behind a blocked refusal remain protected")
    func duplicateRefusalID() async throws {
        let (server, transport, gate) = try await fixture()
        await AdmissionCleanup.actions?.append { await transport.unblock(); await gate.open(); await server.stop() }
        try await transport.feed(request("busy"))
        #expect(await eventually { await gate.names == ["busy"] })
        await transport.block(ids: ["blocked"])
        try await transport.feed(request("blocked"))
        #expect(await eventually { await transport.blockedSendCount == 1 })
        try await transport.feed(request("owned")); try await transport.feed(request("owned"))
        try await transport.feed(request("sync", method: Ping.name)); _ = try await reply("sync", from: transport)
        await transport.unblock()
        #expect(await eventually {
            await transport.messages.filter { $0.objectValue?["id"] == "owned" }.count == 2
        })
        let codes = await transport.messages.filter { $0.objectValue?["id"] == "owned" }
            .compactMap { $0.objectValue?["error"]?.objectValue?["code"]?.intValue }
        #expect(codes == [-32603, -32600])
    }

    @Test("Dropping an overload reply at queue capacity releases its ID")
    func droppedRefusalID() async throws {
        let (server, transport, gate) = try await fixture()
        await AdmissionCleanup.actions?.append { await transport.unblock(); await gate.open(); await server.stop() }
        try await transport.feed(request("busy"))
        #expect(await eventually { await gate.names == ["busy"] })
        await transport.block(ids: ["fill-0"])
        for i in 0..<Server.errorReplyQueueCapacity { try await transport.feed(request("fill-\(i)")) }
        #expect(await eventually { await server.inFlightErrorReplyCount == Server.errorReplyQueueCapacity })
        try await transport.feed(request("dropped"))
        try await transport.feed(request("sync", method: Ping.name)); _ = try await reply("sync", from: transport)
        await transport.unblock()
        #expect(await eventually { await server.inFlightErrorReplyCount == 0 })
        try await transport.feed(request("dropped", method: Ping.name))
        let reused = try await reply("dropped", from: transport)
        #expect(reused.objectValue?["result"] != nil)
    }

    @Test("All-cancelled batches emit no empty reply and free IDs", arguments: [false, true])
    func cancelledEntireBatch(sameBatch: Bool) async throws {
        let (server, transport, gate) = try await fixture(queued: 2)
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        if sameBatch {
            try await transport.feed(.array([request("one"), cancel("one")]))
        } else {
            try await transport.feed(request("busy"))
            #expect(await eventually { await gate.names == ["busy"] })
            try await transport.feed(.array([request("one"), request("two")]))
            #expect(await eventually { await server.queuedApplicationRequestCount == 2 })
            try await transport.feed(cancel("one")); try await transport.feed(cancel("two"))
        }
        try await transport.feed(request("sync", method: Ping.name)); _ = try await reply("sync", from: transport)
        #expect(await server.queuedApplicationRequestCount == 0)
        #expect(await transport.batch() == nil)
        try await transport.feed(request("one", method: Ping.name))
        let reused = try await reply("one", from: transport)
        #expect(reused.objectValue?["result"] != nil)
    }

    @Test("A cancelled pre-handler batch item releases its ID before its sibling finishes")
    func cancelledStartingBatchItem() async throws {
        let (server, transport, gate) = try await fixture(limit: 2)
        await AdmissionCleanup.actions?.append { await transport.unblockContext(); await gate.open(); await server.stop() }
        await transport.blockContext()
        try await transport.feed(.array([request("cancelled"), request("sibling")]))
        #expect(await eventually { await transport.contextLookups == 2 })
        try await transport.feed(cancel("cancelled"))
        // This unknown method's early rejection synchronizes past cancellation without a context lookup.
        try await transport.feed(request("sync", method: "unknown")); _ = try await reply("sync", from: transport)
        await transport.unblockContext()
        #expect(await eventually { await server.completedAdmissionDispatchCount >= 1 })
        try await transport.feed(request("cancelled", method: Ping.name))
        let reused = try await reply("cancelled", from: transport)
        #expect(reused.objectValue?["result"] != nil)
        #expect(await eventually { await gate.names == ["sibling"] })
    }

    @Test("Handshake ping overflow returns -32603")
    func saturatedHandshakePing() async throws {
        let (server, transport, gate) = try await fixture()
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        await server.setHandler(for: Ping.self) { _, context in
            _ = await gate.call("ping-\(context.requestID)"); return .init()
        }
        for i in 0..<4 { try await transport.feed(request("ping-\(i)", method: Ping.name)) }
        #expect(await eventually { await server.activePingRequestCount == 4 })
        try await transport.feed(request("overflow", method: Ping.name))
        let overflow = try await reply("overflow", from: transport)
        #expect(overflow.objectValue?["error"]?.objectValue?["code"] == -32603)
    }

    @Test("EOF before dispatch enters the handler clears starting IDs and unopened listen tasks")
    func eofBeforeDispatch() async throws {
        let (server, transport, gate) = try await fixture(limit: 2)
        let dispatch = AdmissionGate()
        await AdmissionCleanup.actions?.append { await dispatch.open(); await gate.open(); await server.stop() }
        await server.pauseAdmissionDispatch { _ = await dispatch.call("paused") }
        try await transport.feed(request("ordinary"))
        try await transport.feed(request("listen", method: OpenSubscriptionStream.name))
        #expect(await eventually { await dispatch.names.count == 2 })
        await transport.finishInbound(); try await server.waitUntilFinished()
        await dispatch.open()
        #expect(await eventually { await server.completedAdmissionDispatchCount == 2 })
        #expect(await server.startingRequestCount == 0)
        #expect(await server.listenRequestCount == 0)
    }

    @Test("Batched subscriptions/listen is rejected with -32600 and releases application capacity")
    func batchedListenCapacity() async throws {
        let server = Server(name: "batch-listen", version: "1", capabilities: [.tools(listChanged: true)],
                            configuration: .init(maximumSubscriptionStreams: 1, maximumConcurrentRequests: 1))
        let transport = AdmissionTransport()
        await AdmissionCleanup.actions?.append { await server.stop() }
        await server.setHandler(for: AdmissionCall.self) { _, _ in .null }
        try await server.start(transport: transport)
        let params: Value = ["notifications": ["toolsListChanged": true], "_meta": [
            MetaKey.protocolVersion: "2026-07-28", MetaKey.clientCapabilities: [:],
        ]]
        try await transport.feed(.array([["jsonrpc": "2.0", "id": "listen", "method": "subscriptions/listen", "params": params]]))
        #expect(await eventually {
            await transport.messages.contains {
                $0.arrayValue?.first?.objectValue?["id"] == "listen"
                    && $0.arrayValue?.first?.objectValue?["error"]?.objectValue?["code"] == -32600
            }
        })
        #expect(await eventually { await server.activeApplicationRequestCount == 0 })
        #expect(await server.openSubscriptionCount == 0)
        try await transport.feed(request("ordinary", stateless: true))
        let ordinary = try await reply("ordinary", from: transport)
        #expect(ordinary.objectValue?["result"] != nil)
        #expect(await eventually { await server.activeApplicationRequestCount == 0 })
        try await transport.feed(["jsonrpc": "2.0", "id": "second", "method": "subscriptions/listen", "params": params])
        #expect(await eventually { await transport.outgoing(SubscriptionsAcknowledgedNotification.name) != nil })
        #expect(await eventually { await server.activeApplicationRequestCount == 0 })
        #expect(await server.openSubscriptionCount == 1)
    }

    @Test("Malformed fast-path parameters are decoded only after queued work is admitted")
    func queuedMalformedParameters() async throws {
        let (server, transport, gate) = try await fixture(queued: 1)
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        await server.setHandler(for: AdmissionIntegerCall.self) { _, _ in .null }
        try await transport.feed(request("busy"))
        #expect(await eventually { await gate.names == ["busy"] })
        try await transport.feed(request("malformed", method: AdmissionIntegerCall.name))
        #expect(await eventually { await server.queuedApplicationRequestCount == 1 })
        #expect(await server.queuedApplicationRequestRawByteCount > 0)
        #expect(await transport.reply("malformed") == nil)
        await gate.open()
        let malformed = try await reply("malformed", from: transport)
        #expect(malformed.objectValue?["error"] != nil)
        #expect(await server.queuedApplicationRequestCount == 0)
        #expect(await eventually { await server.activeApplicationRequestCount == 0 })
        let completions = await server.completedAdmissionDispatchCount
        try await transport.feed(request("malformed", method: Ping.name))
        #expect(await eventually { await server.completedAdmissionDispatchCount > completions })
        let replies = await transport.messages.filter { $0.objectValue?["id"] == "malformed" }
        #expect(replies.last?.objectValue?["result"] != nil)
    }

    @Test("Indexed cancellation preserves FIFO order through compaction and unknown-ID bursts")
    func indexedCancellation() async throws {
        let (server, transport, gate) = try await fixture(queued: 160)
        await AdmissionCleanup.actions?.append { await gate.open(); await server.stop() }
        try await transport.feed(request("busy"))
        #expect(await eventually { await gate.names == ["busy"] })
        for i in 0..<160 { try await transport.feed(request("q-\(i)")) }
        #expect(await eventually { await server.queuedApplicationRequestCount == 160 })
        for i in 0..<160 {
            try await transport.feed(cancel("missing-\(i)"))
            if i % 2 == 0 { try await transport.feed(cancel("q-\(i)")) }
        }
        try await transport.feed(request("sync", method: Ping.name)); _ = try await reply("sync", from: transport)
        #expect(await server.queuedApplicationRequestCount == 80)
        await gate.open()
        _ = try await reply("q-159", from: transport)
        #expect(await gate.names == ["busy"] + stride(from: 1, to: 160, by: 2).map { "q-\($0)" })
    }

}
