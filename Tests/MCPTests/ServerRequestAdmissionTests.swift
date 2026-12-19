import Foundation
import Logging
import Testing

@testable import MCP

private enum AdmissionCall: MCP.Method {
    static let name = "test/admission"
    typealias Parameters = Value
    typealias Result = Value
}

/// Intentionally ignores task cancellation to exercise capacity retained until real exit.
private actor AdmissionGate {
    private(set) var names: [String] = []
    private(set) var finished: Set<String> = []
    private var waiters: [String: CheckedContinuation<Void, Never>] = [:]
    private var released: Set<String> = []
    private var isOpen = false
    private var running = 0
    private(set) var peak = 0

    func call(_ name: String) async -> Value {
        names.append(name)
        running += 1
        peak = max(peak, running)
        if !isOpen && !released.contains(name) {
            await withCheckedContinuation { waiters[name] = $0 }
        }
        running -= 1
        finished.insert(name)
        return ["name": .string(name)]
    }

    func release(_ name: String) {
        released.insert(name)
        waiters.removeValue(forKey: name)?.resume()
    }

    func open() {
        isOpen = true
        let current = waiters.values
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

@Suite("Server request admission", .timeLimit(.minutes(2)))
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
        defer { Task { await gate.open(); await server.stop() } }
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
        defer { Task { await gate.open(); await server.stop() } }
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
        defer { Task { await gate.open(); await server.stop() } }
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
        defer { Task { await transport.unblock(); await gate.open(); await server.stop() } }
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
        defer { Task { await gate.open(); await server.stop() } }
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
        defer { Task { await transport.unblock(); await gate.open(); await server.stop() } }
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
        defer { Task { await gate.open(); await server.stop() } }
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
        defer { Task { await transport.unblock(); await gate.open(); await server.stop() } }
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

    @Test("EOF and stop discard queued work; old completion cannot release a restarted connection's slot",
          arguments: [false, true])
    func generationCleanup(eof: Bool) async throws {
        let (server, transport, gate) = try await fixture(queued: 1)
        defer { Task { await gate.open(); await server.stop() } }
        try await transport.feed(request("old")); try await transport.feed(request("never"))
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
        try await next.feed(request("new"))
        #expect(await eventually { await gate.names.contains("new") })
        await gate.release("old")
        #expect(await eventually { await gate.finished.contains("old") })
        #expect(await server.activeApplicationRequestCount == 1)
        #expect(await gate.names.contains("never") == false)
    }

    @Test("Elicitation responses bypass a full application queue and release capacity")
    func elicitationUnderSaturation() async throws {
        let (server, transport, gate) = try await fixture(queued: 1)
        let calls = Counter()
        defer { Task { await gate.open(); await server.stop() } }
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
        defer { Task { await gate.open(); await server.stop() } }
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
    }

    @Test("Queued cancellation churn releases payloads and bounds cleared FIFO storage")
    func queueCancellationStorage() async throws {
        let (server, transport, gate) = try await fixture(queued: 2)
        defer { Task { await gate.open(); await server.stop() } }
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
        defer { Task { await gate.open(); await server.stop() } }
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
        defer { Task { await transport.unblock(); await gate.open(); await server.stop() } }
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
        let pings = Counter()
        defer { Task { await gate.open(); await server.stop() } }
        await server.setHandler(for: Ping.self) { _, _ in await pings.increment(); return .init() }
        try await transport.feed(request("busy"))
        #expect(await eventually { await gate.names == ["busy"] })
        try await transport.feed(.array([request("p", method: Ping.name), request("cancelled")]))
        #expect(await eventually { await pings.value == 1 })
        #expect(await eventually { await server.activePingRequestCount == 0 })
        try await transport.feed(cancel("cancelled"))
        try await transport.feed(request("sync", method: Ping.name))
        _ = try await reply("sync", from: transport)
        await gate.release("busy")
        #expect(await eventually { await transport.batch()?.count == 1 })
        let response = try #require(await transport.batch())
        #expect(response.first?.objectValue?["id"] == "p")
        #expect(await gate.names == ["busy"])
    }


    @Test("Capacity is reserved before a suspending HTTP context lookup")
    func admissionBeforeContextLookup() async throws {
        let (server, transport, gate) = try await fixture(queued: 1)
        defer { Task { await transport.unblockContext(); await gate.open(); await server.stop() } }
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
        defer { Task { await gate.open(); await server.stop() } }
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
        defer { Task { await transport.unblock(); await gate.open(); await server.stop() } }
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
        let (server, transport, gate) = try await fixture(queued: 2)
        defer { Task { await gate.open(); await server.stop() } }
        try await transport.feed(request("busy"))
        #expect(await eventually { await gate.names == ["busy"] })
        let data = try JSONEncoder().encode(request("slow"))
        let escaped = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "method", with: "meth\\u006fd")
        await transport.feedRaw(Data(escaped.utf8))
        try await transport.feed(request("init", method: Initialize.name))
        #expect(await eventually { await server.queuedApplicationRequestCount == 2 })
        #expect(await server.queuedApplicationRequestRawByteCount == 0)
    }

    @Test("Saturated ping validates missing version and malformed progress tokens",
          arguments: [false, true])
    func saturatedPingValidation(malformedProgress: Bool) async throws {
        let server = Server(name: "stateless", version: "1", configuration: .init(
            protocolVersions: Version.stateless, maximumConcurrentRequests: 1))
        let transport = AdmissionTransport()
        try await server.start(transport: transport)
        defer { Task { await transport.unblock(); await server.stop() } }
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

}
