import Foundation
import Logging
import Testing

@testable import MCP

/// A deterministic N-party barrier that only releases once `target` callers have entered concurrently.
private actor ConcurrencyBarrier {
    private let target: Int
    private var arrived = 0
    private(set) var peakArrived = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(target: Int) {
        self.target = target
    }

    func arriveAndWait() async {
        arrived += 1
        if arrived > peakArrived {
            peakArrived = arrived
        }
        if released || arrived >= target {
            let toResume = waiters
            waiters = []
            for waiter in toResume {
                waiter.resume()
            }
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func releaseAll() {
        released = true
        let toResume = waiters
        waiters = []
        for waiter in toResume {
            waiter.resume()
        }
    }
}

private actor StringRecorder {
    private(set) var values: [String] = []
    func append(_ value: String) { values.append(value) }
}

private actor TaskHolder {
    private var task: Task<Void, Never>?

    func set(_ task: Task<Void, Never>) {
        self.task = task
    }

    func cancelAndWait() async {
        guard let task else { return }
        self.task = nil
        task.cancel()
        await task.value
    }
}

private actor ConcurrencyTracker {
    private var active = 0
    private(set) var peakActive = 0

    func enter() {
        active += 1
        if active > peakActive {
            peakActive = active
        }
    }

    func leave() {
        active -= 1
    }
}

/// A transport that stalls sends matching a predicate until cancelled, disconnected (optionally),
/// or explicitly released, while forwarding all other sends to `sentMessages`.
private actor SelectiveStallingTransport: Transport {
    nonisolated let logger: Logger
    private let stream: AsyncThrowingStream<Data, Swift.Error>
    private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private let shouldStall: @Sendable (Data, TransportSendOptions) -> Bool
    private let honorCancellation: Bool
    private let releaseOnDisconnect: Bool
    private var isStalling = true
    private var releasedResult: Result<Void, any Swift.Error>?
    private var nextWaiterID: UInt64 = 0
    private var stalledWaiters: [UInt64: (data: Data, continuation: CheckedContinuation<Void, any Swift.Error>)] = [:]
    private var stallCountWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private(set) var inFlightStalledSends = 0
    private(set) var peakStalledSends = 0
    private(set) var totalStalledSends = 0
    private(set) var disconnectCount = 0
    private(set) var sentMessages: [Value] = []

    init(
        honorCancellation: Bool = true,
        releaseOnDisconnect: Bool = true,
        logger: Logger? = nil,
        stalling shouldStall: @escaping @Sendable (Data, TransportSendOptions) -> Bool
    ) {
        self.logger = logger ?? Logger(label: "mcp.test.selective-stalling") { _ in SwiftLogNoOpLogHandler() }
        (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        self.honorCancellation = honorCancellation
        self.releaseOnDisconnect = releaseOnDisconnect
        self.shouldStall = shouldStall
    }

    func connect() async throws {}

    func disconnect() async {
        disconnectCount += 1
        continuation.finish()
        if releaseOnDisconnect {
            releaseAll(throwing: MCPError.connectionClosed)
        }
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        if isStalling && shouldStall(data, options) {
            totalStalledSends += 1
            if let result = releasedResult {
                try result.get()
            } else {
                inFlightStalledSends += 1
                if inFlightStalledSends > peakStalledSends {
                    peakStalledSends = inFlightStalledSends
                }
                notifyStallCountWaiters()
                defer { inFlightStalledSends -= 1 }

                if honorCancellation {
                    let id = nextWaiterID
                    nextWaiterID &+= 1
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation {
                            (waiter: CheckedContinuation<Void, any Swift.Error>) in
                            if let result = releasedResult {
                                waiter.resume(with: result)
                            } else if Task.isCancelled {
                                waiter.resume(throwing: CancellationError())
                            } else {
                                stalledWaiters[id] = (data: data, continuation: waiter)
                            }
                        }
                    } onCancel: {
                        Task { await self.cancelWaiter(id) }
                    }
                } else {
                    let id = nextWaiterID
                    nextWaiterID &+= 1
                    try await withCheckedThrowingContinuation {
                        (waiter: CheckedContinuation<Void, any Swift.Error>) in
                        if let result = releasedResult {
                            waiter.resume(with: result)
                        } else {
                            stalledWaiters[id] = (data: data, continuation: waiter)
                        }
                    }
                }
            }
        }
        if let decoded = try? JSONDecoder().decode(Value.self, from: data) {
            sentMessages.append(decoded)
        }
    }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> { stream }

    func deliver(_ text: String) {
        continuation.yield(Data(text.utf8))
    }

    func finishInput(throwing error: (any Swift.Error)? = nil) {
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
    }

    func setStalling(_ enabled: Bool) {
        isStalling = enabled
        if !enabled {
            let waiters = stalledWaiters.values
            stalledWaiters = [:]
            for waiter in waiters {
                waiter.continuation.resume()
            }
        }
    }

    func releaseOne(throwing error: (any Swift.Error)? = nil) {
        guard let oldestID = stalledWaiters.keys.min(),
            let waiter = stalledWaiters.removeValue(forKey: oldestID)
        else { return }
        if let error {
            waiter.continuation.resume(throwing: error)
        } else {
            waiter.continuation.resume()
        }
    }

    func releaseMatching(
        _ predicate: @Sendable (Data) -> Bool,
        throwing error: (any Swift.Error)? = nil
    ) {
        let matchingIDs = stalledWaiters.keys.sorted().filter { id in
            guard let entry = stalledWaiters[id] else { return false }
            return predicate(entry.data)
        }
        for id in matchingIDs {
            guard let waiter = stalledWaiters.removeValue(forKey: id) else { continue }
            if let error {
                waiter.continuation.resume(throwing: error)
            } else {
                waiter.continuation.resume()
            }
        }
    }

    func waitForStalledSends(atLeast target: Int) async {
        if inFlightStalledSends >= target || releasedResult != nil { return }
        await withCheckedContinuation { continuation in
            stallCountWaiters.append((target: target, continuation: continuation))
        }
    }

    private func notifyStallCountWaiters(force: Bool = false) {
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for entry in stallCountWaiters {
            if force || inFlightStalledSends >= entry.target {
                entry.continuation.resume()
            } else {
                remaining.append(entry)
            }
        }
        stallCountWaiters = remaining
    }

    private func cancelWaiter(_ id: UInt64) {
        stalledWaiters.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
    }

    func releaseAll(throwing error: (any Swift.Error)? = nil) {
        let result: Result<Void, any Swift.Error> = error.map { .failure($0) } ?? .success(())
        releasedResult = result
        notifyStallCountWaiters(force: true)
        let waiters = stalledWaiters.values
        stalledWaiters = [:]
        for waiter in waiters {
            waiter.continuation.resume(with: result)
        }
    }
}

@Suite("Server batch concurrency, non-blocking error replies, and context send isolation", .serialized, .timeLimit(.minutes(2)))
struct ServerBatchAndErrorTests {
    // MARK: - Concurrent JSON-RPC batch execution

    @Test("JSON-RPC batch executes independent requests concurrently and preserves reply order")
    func batchExecutesRequestsConcurrently() async throws {
        let count = 5
        let barrier = ConcurrencyBarrier(target: count)
        defer { Task { await barrier.releaseAll() } }

        let server = Server(info: .init(name: "batch-concurrent", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, _ in
            await barrier.arriveAndWait()
            return CallTool.Result(content: [.text("ok:\(params.name)", annotations: nil, meta: nil)])
        }

        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let peer = RawPeer(clientEnd)
        try await peer.start()
        try await peer.initialize()

        let requests = (0..<count).map { index in
            #"{"jsonrpc":"2.0","id":"b-\#(index)","method":"tools/call","params":{"name":"t-\#(index)"}}"#
        }.joined(separator: ",")
        try await peer.send("[\(requests)]")

        let reply = try #require(await peer.first { $0.arrayValue != nil }?.arrayValue)
        #expect(await barrier.peakArrived == count)
        #expect(reply.count == count)
        let ids = reply.compactMap { $0.objectValue?["id"]?.stringValue }
        #expect(ids == (0..<count).map { "b-\($0)" })
        for index in 0..<count {
            let text = reply[index].objectValue?["result"]?.objectValue?["content"]?.arrayValue?.first?
                .objectValue?["text"]?.stringValue
            #expect(text == "ok:t-\(index)")
        }

        await peer.stop()
        await server.stop()
    }

    @Test("Mixed batch preserves notification FIFO order, invalid item errors, and concurrent requests")
    func mixedBatchPreservesOrderNotificationsAndErrors() async throws {
        let barrier = ConcurrencyBarrier(target: 2)
        defer { Task { await barrier.releaseAll() } }
        let notificationOrder = StringRecorder()

        let server = Server(info: .init(name: "batch-mixed", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, _ in
            await barrier.arriveAndWait()
            return CallTool.Result(content: [.text(params.name, annotations: nil, meta: nil)])
        }
        await server.addNotificationHandler(for: ProgressNotification.self) { message in
            await notificationOrder.append("\(Int(message.params.progress))")
        }

        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let peer = RawPeer(clientEnd)
        try await peer.start()
        try await peer.initialize()

        let batch = """
            [
                {"jsonrpc":"1.0","id":"bad-ver","method":"ping"},
                {"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok","progress":1}},
                {"jsonrpc":"2.0","id":"req-1","method":"tools/call","params":{"name":"one"}},
                {"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok","progress":2}},
                123,
                {"jsonrpc":"2.0","id":"req-2","method":"tools/call","params":{"name":"two"}},
                {"jsonrpc":"2.0","id":"req-1","method":"tools/call","params":{"name":"dup"}}
            ]
            """
        try await peer.send(batch)

        let reply = try #require(await peer.first { $0.arrayValue != nil }?.arrayValue)
        #expect(await barrier.peakArrived == 2)
        #expect(reply.count == 5)

        // Reply 0: invalid jsonrpc version keeps id "bad-ver" with -32600
        #expect(reply[0].objectValue?["id"] == "bad-ver")
        #expect(reply[0].objectValue?["error"]?.objectValue?["code"] == -32600)
        // Reply 1: req-1 succeeded
        #expect(reply[1].objectValue?["id"] == "req-1")
        #expect(reply[1].objectValue?["result"]?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"] == "one")
        // Reply 2: primitive 123 gets unattributed -32600 with null id
        #expect(reply[2].objectValue?["id"] == .null)
        #expect(reply[2].objectValue?["error"]?.objectValue?["code"] == -32600)
        // Reply 3: req-2 succeeded
        #expect(reply[3].objectValue?["id"] == "req-2")
        #expect(reply[3].objectValue?["result"]?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"] == "two")
        // Reply 4: duplicate req-1 refused with -32600
        #expect(reply[4].objectValue?["id"] == "req-1")
        #expect(reply[4].objectValue?["error"]?.objectValue?["code"] == -32600)

        #expect(await eventually { await notificationOrder.values == ["1", "2"] })

        await peer.stop()
        await server.stop()
    }

    @Test("Large batch caps concurrent handlers at maxBatchConcurrency and preserves reply order")
    func largeBatchCapsConcurrencyAndPreservesOrder() async throws {
        let count = Server.maxBatchConcurrency + 36
        let barrier = ConcurrencyBarrier(target: Server.maxBatchConcurrency)
        let tracker = ConcurrencyTracker()
        defer { Task { await barrier.releaseAll() } }

        let server = Server(info: .init(name: "batch-bounded", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, _ in
            await tracker.enter()
            await barrier.arriveAndWait()
            await tracker.leave()
            return CallTool.Result(content: [.text("ok:\(params.name)", annotations: nil, meta: nil)])
        }

        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let peer = RawPeer(clientEnd)
        try await peer.start()
        try await peer.initialize()

        let requests = (0..<count).map { index in
            #"{"jsonrpc":"2.0","id":"b-\#(index)","method":"tools/call","params":{"name":"t-\#(index)"}}"#
        }.joined(separator: ",")
        try await peer.send("[\(requests)]")

        let reply = try #require(await peer.first { $0.arrayValue != nil }?.arrayValue)
        #expect(reply.count == count)
        #expect(await barrier.peakArrived >= Server.maxBatchConcurrency)
        #expect(await tracker.peakActive == Server.maxBatchConcurrency)
        let ids = reply.compactMap { $0.objectValue?["id"]?.stringValue }
        #expect(ids == (0..<count).map { "b-\($0)" })
        for index in 0..<count {
            let text = reply[index].objectValue?["result"]?.objectValue?["content"]?.arrayValue?.first?
                .objectValue?["text"]?.stringValue
            #expect(text == "ok:t-\(index)")
        }

        await peer.stop()
        await server.stop()
    }

    @Test("Cancelling a batched request queued past maxBatchConcurrency prevents its handler and omits its reply")
    func cancellingQueuedBatchRequestPastConcurrencyCapSkipsHandlerAndOmitsReply() async throws {
        let count = Server.maxBatchConcurrency + 6
        let cancelledIndex = Server.maxBatchConcurrency
        let gate = ValidationGate()
        defer { Task { await gate.open() } }
        let ranTools = StringRecorder()

        let server = Server(info: .init(name: "batch-cancel-queued", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, _ in
            await ranTools.append(params.name)
            await gate.wait()
            return CallTool.Result(content: [.text("ok:\(params.name)", annotations: nil, meta: nil)])
        }

        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let peer = RawPeer(clientEnd)
        try await peer.start()
        try await peer.initialize()

        let requests = (0..<count).map { index in
            #"{"jsonrpc":"2.0","id":"b-\#(index)","method":"tools/call","params":{"name":"t-\#(index)"}}"#
        }.joined(separator: ",")
        try await peer.send("[\(requests)]")

        // Park all 64 active slots on the gate while items 64..<count stay queued outside the window.
        #expect(await eventually { await gate.arrivals == Server.maxBatchConcurrency })
        #expect(await server.startingRequestCount == count - Server.maxBatchConcurrency)

        try await peer.send(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"b-\#(cancelledIndex)"}}"#)
        try await peer.sync("after-cancel")
        #expect(await gate.arrivals == Server.maxBatchConcurrency)

        await gate.open()

        let reply = try #require(await peer.first { $0.arrayValue != nil }?.arrayValue)
        let expectedIndices = (0..<count).filter { $0 != cancelledIndex }
        #expect(reply.count == expectedIndices.count)
        let ids = reply.compactMap { $0.objectValue?["id"]?.stringValue }
        #expect(ids == expectedIndices.map { "b-\($0)" })
        for (replyItem, index) in zip(reply, expectedIndices) {
            let text = replyItem.objectValue?["result"]?.objectValue?["content"]?.arrayValue?.first?
                .objectValue?["text"]?.stringValue
            #expect(text == "ok:t-\(index)")
        }
        let ran = await ranTools.values
        #expect(!ran.contains("t-\(cancelledIndex)"))
        #expect(ran.count == expectedIndices.count)
        #expect(await server.startingRequestCount == 0)

        await peer.stop()
        await server.stop()
    }

    @Test("Cancelling a queued unknown-method batch item past maxBatchConcurrency omits its error reply")
    func cancellingQueuedUnknownMethodBatchItemOmitsErrorReply() async throws {
        let count = Server.maxBatchConcurrency + 3
        let cancelledIndex = Server.maxBatchConcurrency
        let uncancelledUnknownIndex = Server.maxBatchConcurrency + 1
        let gate = ValidationGate()
        defer { Task { await gate.open() } }

        let server = Server(
            info: .init(name: "batch-cancel-queued-unknown", version: "1.0"),
            capabilities: .init(tools: .init())
        )
        await server.setHandler(for: CallTool.self) { params, _ in
            await gate.wait()
            return CallTool.Result(content: [.text("ok:\(params.name)", annotations: nil, meta: nil)])
        }

        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let peer = RawPeer(clientEnd)
        try await peer.start()
        try await peer.initialize()

        let requests = (0..<count).map { index in
            if index == cancelledIndex || index == uncancelledUnknownIndex {
                return #"{"jsonrpc":"2.0","id":"b-\#(index)","method":"unknown/method"}"#
            }
            return #"{"jsonrpc":"2.0","id":"b-\#(index)","method":"tools/call","params":{"name":"t-\#(index)"}}"#
        }.joined(separator: ",")
        try await peer.send("[\(requests)]")

        // Park all 64 active slots on the gate while the unknown-method items stay queued outside the window.
        #expect(await eventually { await gate.arrivals == Server.maxBatchConcurrency })
        #expect(await server.startingRequestCount == count - Server.maxBatchConcurrency)

        try await peer.send(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"b-\#(cancelledIndex)"}}"#)
        try await peer.sync("after-cancel")
        #expect(await gate.arrivals == Server.maxBatchConcurrency)

        await gate.open()

        let reply = try #require(await peer.first { $0.arrayValue != nil }?.arrayValue)
        let expectedIndices = (0..<count).filter { $0 != cancelledIndex }
        #expect(reply.count == expectedIndices.count)
        let ids = reply.compactMap { $0.objectValue?["id"]?.stringValue }
        #expect(ids == expectedIndices.map { "b-\($0)" })
        #expect(!ids.contains("b-\(cancelledIndex)"))
        for (replyItem, index) in zip(reply, expectedIndices) {
            if index == uncancelledUnknownIndex {
                #expect(replyItem.objectValue?["error"]?.objectValue?["code"] == -32601)
            } else {
                let text = replyItem.objectValue?["result"]?.objectValue?["content"]?.arrayValue?.first?
                    .objectValue?["text"]?.stringValue
                #expect(text == "ok:t-\(index)")
            }
        }
        #expect(await server.startingRequestCount == 0)

        await peer.stop()
        await server.stop()
    }

    @Test("Natural EOF mid-batch cleans up unstarted startingRequests and sends no batch reply")
    func naturalEOFMidLargeBatchCleansUpUnstartedStartingRequestsWithoutReply() async throws {
        let count = Server.maxBatchConcurrency + 6
        let started = Counter()
        let transport = SelectiveStallingTransport { _, _ in false }

        let server = Server(info: .init(name: "batch-eof-queued", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, _ in
            await started.increment()
            try await Task.sleep(for: .seconds(60))
            return CallTool.Result(content: [.text("ok:\(params.name)", annotations: nil, meta: nil)])
        }

        try await server.start(transport: transport)

        let requests = (0..<count).map { index in
            #"{"jsonrpc":"2.0","id":"b-\#(index)","method":"tools/call","params":{"name":"t-\#(index)"}}"#
        }.joined(separator: ",")
        await transport.deliver("[\(requests)]")

        #expect(await eventually { await started.value == Server.maxBatchConcurrency })
        #expect(await server.startingRequestCount == count - Server.maxBatchConcurrency)

        // End the input stream while items outside the 64-slot window have never started.
        await transport.finishInput()
        try await server.waitUntilFinished()

        // handleBatch's defer must remove all unstarted entries from startingRequests
        // before stop() is called, without starting them or emitting a batch reply.
        #expect(await eventually { await server.startingRequestCount == 0 })
        #expect(await started.value == Server.maxBatchConcurrency)
        #expect(await transport.sentMessages.isEmpty)

        await server.stop()
    }

    @Test("Batched subscriptions/listen is rejected with -32600 without hanging sibling requests")
    func batchedSubscriptionsListenRejectedImmediately() async throws {
        let (peerTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(
            info: .init(name: "batch-listen", version: "1.0"),
            capabilities: .init(tools: .init(listChanged: true)))
        await server.setHandler(for: CallTool.self) { params, _ in
            .init(content: [.text("ok:\(params.name)")])
        }
        try await server.start(transport: serverTransport)
        let peer = RawPeer(peerTransport)
        try await peer.start()
        defer {
            Task {
                await peer.stop()
                await server.stop()
            }
        }

        let meta = #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
        let batch = """
        [
          {"jsonrpc":"2.0","id":"l-1","method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},\(meta)}},
          {"jsonrpc":"2.0","id":"t-1","method":"tools/call","params":{"name":"echo",\(meta)}}
        ]
        """
        try await peer.send(batch)

        let decoded = try #require(await peer.first { $0.arrayValue != nil }?.arrayValue)
        try #require(decoded.count == 2)
        #expect(decoded[0].objectValue?["id"] == "l-1")
        #expect(decoded[0].objectValue?["error"]?.objectValue?["code"] == -32600)
        #expect(decoded[1].objectValue?["id"] == "t-1")
        #expect(decoded[1].objectValue?["result"] != nil)
        #expect(await server.openSubscriptionCount == 0)
        #expect(await server.listenRequestCount == 0)
    }

    // MARK: - Non-blocking receive-loop error replies

    @Test("Stalled -32700 parse error send does not block subsequent ping replies")
    func stalledParseErrorDoesNotBlockPing() async throws {
        let transport = SelectiveStallingTransport { data, _ in
            String(decoding: data, as: UTF8.self).contains("-32700")
        }
        let server = Server(info: .init(name: "error-parse", version: "1.0"))
        try await server.start(transport: transport)

        await transport.deliver("not valid json{")
        await transport.deliver(#"{"jsonrpc":"2.0","id":"alive","method":"ping"}"#)

        // Both the stalled -32700 send and the prompt ping reply must occur concurrently.
        #expect(await eventually { await transport.inFlightStalledSends == 1 })
        #expect(await eventually {
            await transport.sentMessages.contains {
                $0.objectValue?["id"] == "alive" && $0.objectValue?["result"] != nil
            }
        })
        // Confirm the -32700 send was genuinely still stalled when ping completed.
        #expect(await transport.inFlightStalledSends == 1)

        await server.stop()
        #expect(await eventually { await server.inFlightErrorReplyCount == 0 })
        #expect(await eventually { await transport.inFlightStalledSends == 0 })
    }

    @Test("Malformed-frame flood against a stalled peer caps queued error replies and keeps ping responsive")
    func malformedFloodCapsInFlightErrorReplies() async throws {
        let transport = SelectiveStallingTransport { data, _ in
            (try? JSONDecoder().decode(Value.self, from: data))?.objectValue?["error"] != nil
        }
        let server = Server(info: .init(name: "error-flood", version: "1.0"))
        try await server.start(transport: transport)

        let floodCount = Server.errorReplyQueueCapacity + 200
        for _ in 0..<floodCount {
            await transport.deliver("{broken json")
        }
        await transport.deliver(#"{"jsonrpc":"2.0","id":"after-flood","method":"ping"}"#)

        // Valid ping must still be answered promptly while the error reply queue is saturated.
        #expect(await eventually {
            await transport.sentMessages.contains {
                $0.objectValue?["id"] == "after-flood" && $0.objectValue?["result"] != nil
            }
        })
        #expect(await eventually { await transport.inFlightStalledSends == 1 })
        #expect(await transport.peakStalledSends == 1)
        #expect(await server.inFlightErrorReplyCount == Server.errorReplyQueueCapacity)
        #expect(await server.errorReplyEncodeCount == Server.errorReplyQueueCapacity)

        await server.stop()
        #expect(await eventually { await server.inFlightErrorReplyCount == 0 })
        #expect(await eventually { await server.inFlightErrorReplyBytes == 0 })
        #expect(await eventually { await transport.inFlightStalledSends == 0 })
    }

    @Test("Error-reply queue enforces total byte capacity and recovers after draining")
    func errorReplyQueueEnforcesByteCapacityAndRecoversAfterDrain() async throws {
        let log = CapturingLogHandler(minimumLevel: .warning)
        let transport = SelectiveStallingTransport(
            logger: Logger(label: "mcp.test.error-byte-cap") { _ in log }
        ) { data, _ in
            (try? JSONDecoder().decode(Value.self, from: data))?.objectValue?["error"] != nil
        }
        let server = Server(info: .init(name: "error-byte-cap", version: "1.0"))
        await server.setErrorReplyQueueByteCapacity(600)
        try await server.start(transport: transport)

        let oversizedWarnings: @Sendable () -> Int = {
            log.messages.filter { $0.contains("Dropping oversized error reply") }.count
        }
        let saturationWarnings: @Sendable () -> Int = {
            log.messages.filter { $0.contains("error reply queue is full") }.count
        }

        // A single reply larger than byteCapacity on an empty queue is dropped before encoding
        // with its own warning, without latching queue-saturation logging or blocking smaller replies.
        let oversizedID = String(repeating: "x", count: 650)
        await transport.deliver(#"{"jsonrpc":"1.0","id":"\#(oversizedID)","method":"ping"}"#)
        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-oversized","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "ping-oversized" }
        })
        #expect(await server.inFlightErrorReplyCount == 0)
        #expect(await server.inFlightErrorReplyBytes == 0)
        #expect(await server.errorReplyEncodeCount == 0)
        #expect(oversizedWarnings() == 1)
        #expect(saturationWarnings() == 0)

        // Deliver ~240-byte error replies against a 600-byte budget; at most 2 fit before byte saturation drops the rest.
        let pad = String(repeating: "a", count: 100)
        for index in 0..<10 {
            await transport.deliver(#"{"jsonrpc":"1.0","id":"b-\#(index)-\#(pad)","method":"ping"}"#)
        }
        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-saturated","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "ping-saturated" }
        })
        #expect(await eventually { await transport.inFlightStalledSends == 1 })
        let queuedCount = await server.inFlightErrorReplyCount
        let queuedBytes = await server.inFlightErrorReplyBytes
        #expect(queuedCount == 2)
        #expect(queuedBytes > 0 && queuedBytes <= 600)
        #expect(saturationWarnings() == 1)

        // Unstall and drain to empty: byte accounting returns to 0 and subsequent replies succeed.
        await transport.setStalling(false)
        #expect(await eventually { await server.inFlightErrorReplyCount == 0 })
        #expect(await server.inFlightErrorReplyBytes == 0)

        await transport.deliver(#"{"jsonrpc":"1.0","id":"after-drain","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "after-drain" }
        })

        await server.stop()
    }

    @Test("Saturated error-reply queue short-circuits before JSON encoding dropped replies")
    func saturatedErrorReplyQueueSkipsEncodingDroppedReplies() async throws {
        let transport = SelectiveStallingTransport { data, _ in
            (try? JSONDecoder().decode(Value.self, from: data))?.objectValue?["error"] != nil
        }
        let server = Server(info: .init(name: "error-pre-encode", version: "1.0"))
        await server.setErrorReplyQueueByteCapacity(550)
        try await server.start(transport: transport)

        // Fill byte budget with 2 replies (~220 bytes each) and trigger byte saturation with a 3rd.
        let pad = String(repeating: "z", count: 80)
        for index in 0..<3 {
            await transport.deliver(#"{"jsonrpc":"1.0","id":"fill-\#(index)-\#(pad)","method":"ping"}"#)
        }
        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-filled","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "ping-filled" }
        })
        #expect(await eventually { await transport.inFlightStalledSends == 1 })
        let encodesAtSaturation = await server.errorReplyEncodeCount

        // Deliver 50 more invalid frames while byte-saturated; none should be JSON-encoded.
        for index in 0..<50 {
            await transport.deliver(#"{"jsonrpc":"1.0","id":"drop-\#(index)-\#(pad)","method":"ping"}"#)
        }
        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-after-drops","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "ping-after-drops" }
        })
        #expect(await server.errorReplyEncodeCount == encodesAtSaturation)

        // Draining one reply clears byte saturation so new replies encode and enqueue again.
        await transport.releaseOne()
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"]?.stringValue?.hasPrefix("fill-0-") == true }
        })
        #expect(await eventually { await transport.totalStalledSends == 2 })
        await transport.deliver(#"{"jsonrpc":"1.0","id":"post-release","method":"ping"}"#)
        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-post-release","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "ping-post-release" }
        })
        #expect(await server.errorReplyEncodeCount == encodesAtSaturation + 1)

        await server.stop()
        #expect(await eventually { await server.inFlightErrorReplyCount == 0 })
    }

    @Test("Single near-cap error reply does not starve subsequent small error replies")
    func nearCapErrorReplyDoesNotStarveSubsequentSmallReplies() async throws {
        let transport = SelectiveStallingTransport { data, _ in
            (try? JSONDecoder().decode(Value.self, from: data))?.objectValue?["error"] != nil
        }
        let server = Server(info: .init(name: "error-no-starve", version: "1.0"))
        await server.setErrorReplyQueueByteCapacity(600)
        try await server.start(transport: transport)

        // Enqueue one small error reply (~150 bytes); ~450 bytes remain in the 600-byte budget.
        await transport.deliver(#"{"jsonrpc":"1.0","id":"small-1","method":"ping"}"#)
        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-1","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "ping-1" }
        })
        #expect(await eventually { await transport.inFlightStalledSends == 1 })
        #expect(await server.inFlightErrorReplyCount == 1)
        let encodesAfterFirst = await server.errorReplyEncodeCount

        // Deliver a near-cap reply (~500 bytes <= 600 cap, > remaining ~450) that fails pre-encode.
        let nearCapID = String(repeating: "n", count: 350)
        await transport.deliver(#"{"jsonrpc":"1.0","id":"\#(nearCapID)","method":"ping"}"#)

        // Also deliver an escaping-expanded reply whose unescaped lower bound fits in remaining (~450),
        // but whose JSON-escaped form exceeds remaining (~450 < actual <= 600) so it fails post-encode.
        let escapedID = String(repeating: "\\\"", count: 160) // 160 raw quotes -> 320 escaped bytes
        await transport.deliver(#"{"jsonrpc":"1.0","id":"\#(escapedID)","method":"ping"}"#)

        // Deliver a small error reply (~150 bytes); it MUST still enqueue and not be starved.
        await transport.deliver(#"{"jsonrpc":"1.0","id":"small-2","method":"ping"}"#)
        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-2","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "ping-2" }
        })
        #expect(await server.inFlightErrorReplyCount == 2)
        // Near-cap reply skipped encoding, while escaped reply + small-2 encoded (at most +2).
        #expect(await server.errorReplyEncodeCount <= encodesAfterFirst + 2)

        await transport.setStalling(false)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "small-2" }
        })
        #expect(await eventually { await server.inFlightErrorReplyCount == 0 })
        await server.stop()
    }

    @Test("Oversized invalid-only batch and huge duplicate request ID are rejected before JSON encoding")
    func oversizedInvalidBatchAndHugeDuplicateIDRejectedBeforeEncoding() async throws {
        let transport = SelectiveStallingTransport { _, _ in false }
        let gate = ValidationGate()
        defer { Task { await gate.open() } }

        let server = Server(info: .init(name: "error-pre-encode-oversized", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setErrorReplyQueueByteCapacity(1024)
        await server.setHandler(for: CallTool.self) { _, _ in
            await gate.wait()
            return CallTool.Result(content: [.text("done", annotations: nil, meta: nil)])
        }
        try await server.start(transport: transport)

        // 1. Huge invalid-only batch exceeding O(1) element-count bound (50 > 1024 / 36).
        let hugeCountBatch = "[" + Array(repeating: "1", count: 50).joined(separator: ",") + "]"
        await transport.deliver(hugeCountBatch)

        // 2. Smaller invalid-only batch (15 <= 1024 / 36) exceeding budget via element-wise lower bound.
        let elementSumBatch = "[" + Array(repeating: "1", count: 15).joined(separator: ",") + "]"
        await transport.deliver(elementSumBatch)

        // 3. Duplicate request reusing a huge ID (> 1024 bytes when echoed in id + error detail).
        let hugeID = String(repeating: "d", count: 800)
        await transport.deliver(#"{"jsonrpc":"2.0","id":"\#(hugeID)","method":"tools/call","params":{"name":"hold"}}"#)
        #expect(await eventually { await gate.arrivals == 1 })
        await transport.deliver(#"{"jsonrpc":"2.0","id":"\#(hugeID)","method":"tools/call","params":{"name":"dup"}}"#)

        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-check","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "ping-check" }
        })
        // None of the three oversized error replies should have been JSON-encoded.
        #expect(await server.errorReplyEncodeCount == 0)
        #expect(await server.inFlightErrorReplyCount == 0)

        await gate.open()
        #expect(await eventually {
            await transport.sentMessages.contains {
                $0.objectValue?["id"] == .string(hugeID) && $0.objectValue?["result"] != nil
            }
        })
        await server.stop()
    }

    @Test("BatchReply minimum encoded byte lower bound never overestimates actual JSON length")
    func batchReplyMinimumEncodedBytesNeverOverestimates() throws {
        let encoder = MCPJSON.makeEncoder()
        let errors: [MCPError] = [
            .parseError(nil),
            .parseError(""),
            .parseError("bad json \"/\\"),
            .invalidRequest(nil),
            .invalidRequest("detail"),
            .methodNotFound(nil),
            .methodNotFound("tools/missing"),
            .invalidParams(nil),
            .invalidParams("missing field"),
            .internalError(nil),
            .internalError("boom"),
            .headerMismatch(nil),
            .headerMismatch("mismatch"),
            .serverError(code: 0, message: "", data: nil),
            .serverError(code: -32000, message: "msg", data: .null),
            .serverError(code: .init(rawValue: Int.min), message: "min", data: .int(0)),
            .serverError(code: .init(rawValue: Int.max), message: "max", data: .object([:])),
            .resourceNotFound(uri: "file:///a", message: nil),
            .resourceNotFound(uri: "", message: ""),
            .missingRequiredClientCapabilities(.init(), message: nil),
            .missingRequiredClientCapabilities(.init(), message: ""),
            .unsupportedProtocolVersion(supported: [], requested: nil),
            .unsupportedProtocolVersion(supported: ["2025-11-25"], requested: "2024-01-01"),
            .urlElicitationRequired(message: "", elicitations: []),
            .connectionClosed,
            .transportError(CancellationError()),
            .notConnected,
            .alreadyConnected,
            .requestFinished,
        ]
        let ids: [ID?] = [nil, .number(0), .number(9), .number(10), .number(-1), .number(Int.min), .number(Int.max), .string(""), .string("a"), .string("a\"\\/\u{0000}\u{1F600}")]

        var replies: [Server.BatchReply] = [
            .response(Response(id: .number(0), result: .success(.int(0)))),
            .response(Response(id: .string(""), result: .success(.string("")))),
            .response(Response(id: .number(Int.min), result: .success(.null))),
        ]
        for error in errors {
            replies.append(.unattributedError(error))
            for id in ids {
                replies.append(.response(AnyMethod.response(id: id, error: error)))
            }
        }

        for reply in replies {
            let encoded = try encoder.encode(reply)
            #expect(reply.minimumEncodedByteCount >= Server.BatchReply.minimumPossibleEncodedBytes)
            #expect(reply.minimumEncodedByteCount <= encoded.count)
            #expect(!reply.minimumEncodedBytes(exceeding: encoded.count))
            #expect(reply.minimumEncodedBytes(exceeding: reply.minimumEncodedByteCount - 1))
        }

        for count in [0, 1, 2, 10] {
            let batch = Array(replies.prefix(count))
            let encoded = try encoder.encode(batch)
            #expect(!batch.minimumEncodedBytes(exceeding: encoded.count))
            #expect(batch.minimumEncodedBytes(exceeding: 0))
            let minTotal = count == 0 ? 2 : 1 + count + batch.reduce(0) { $0 + $1.minimumEncodedByteCount }
            #expect(minTotal <= encoded.count)
            #expect(!batch.minimumEncodedBytes(exceeding: minTotal))
            #expect(batch.minimumEncodedBytes(exceeding: minTotal - 1))
        }
    }

    @Test("Dequeued error-reply slots are cleared immediately and backing storage shrinks after bursts")
    func dequeuedErrorReplySlotsAreClearedAndBufferShrinksAfterBurst() async throws {
        let transport = SelectiveStallingTransport { data, _ in
            (try? JSONDecoder().decode(Value.self, from: data))?.objectValue?["error"] != nil
        }
        let server = Server(info: .init(name: "error-slot-clear", version: "1.0"))
        try await server.start(transport: transport)

        let burstCount = 200
        for index in 0..<burstCount {
            await transport.deliver(#"{"jsonrpc":"1.0","id":"slot-\#(index)","method":"ping"}"#)
        }
        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-queued","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "ping-queued" }
        })
        #expect(await eventually { await transport.inFlightStalledSends == 1 })
        #expect(await server.inFlightErrorReplyCount == burstCount)
        #expect(await server.errorReplyBufferCapacity >= burstCount)
        let initialRetainedBytes = await server.retainedErrorReplyBufferBytes
        #expect(initialRetainedBytes > 0)

        // Release 10 replies (below the 64-slot compaction threshold) and verify retained
        // buffer bytes drop immediately because dequeued slots are cleared to nil.
        for expected in 1...10 {
            await transport.releaseOne()
            #expect(await eventually { await transport.totalStalledSends == expected + 1 })
        }
        let afterTenRetainedBytes = await server.retainedErrorReplyBufferBytes
        #expect(afterTenRetainedBytes < initialRetainedBytes)

        // Drain the rest to empty; backing storage must shrink because peak capacity exceeded 128.
        await transport.setStalling(false)
        #expect(await eventually { await server.inFlightErrorReplyCount == 0 })
        #expect(await server.retainedErrorReplyBufferBytes == 0)
        #expect(await server.inFlightErrorReplyBytes == 0)
        #expect(await server.errorReplyBufferCapacity <= 128)

        await server.stop()
    }

    @Test("Buffered burst of 128 invalid frames on a healthy transport delivers all replies in FIFO order")
    func bufferedErrorBurstDeliversAllRepliesInOrder() async throws {
        let burstCount = 128
        let transport = SelectiveStallingTransport { _, _ in false }
        // Pre-buffer all frames before starting the server so the receive loop drains
        // the entire burst in a single actor turn.
        for index in 0..<burstCount {
            await transport.deliver(#"{"jsonrpc":"1.0","id":"burst-\#(index)","method":"ping"}"#)
        }

        let server = Server(info: .init(name: "error-burst", version: "1.0"))
        try await server.start(transport: transport)

        #expect(await eventually { await transport.sentMessages.count == burstCount })
        let sent = await transport.sentMessages
        #expect(sent.count == burstCount)
        let ids = sent.compactMap { $0.objectValue?["id"]?.stringValue }
        #expect(ids == (0..<burstCount).map { "burst-\($0)" })
        for message in sent {
            #expect(message.objectValue?["error"]?.objectValue?["code"] == -32600)
        }

        await server.stop()
    }

    @Test("Graceful EOF flushes queued -32700, empty-batch, and invalid-batch error replies before finishing")
    func gracefulEOFDrainsQueuedErrorRepliesBeforeFinishing() async throws {
        let transport = SelectiveStallingTransport { _, _ in false }
        await transport.deliver("{broken json")
        await transport.deliver("[]")
        await transport.deliver("[123]")
        await transport.finishInput()

        let server = Server(info: .init(name: "error-eof-flush", version: "1.0"))
        await server.setErrorReplyDrainTimeout(.seconds(30))
        try await server.start(transport: transport)
        try await server.waitUntilFinished()

        // All three replies must already be written before waitUntilFinished() settles.
        let sent = await transport.sentMessages
        #expect(sent.count == 3)
        #expect(sent[0].objectValue?["id"] == .null)
        #expect(sent[0].objectValue?["error"]?.objectValue?["code"] == -32700)
        #expect(sent[1].objectValue?["id"] == .null)
        #expect(sent[1].objectValue?["error"]?.objectValue?["code"] == -32600)
        let invalidBatch = try #require(sent[2].arrayValue)
        #expect(invalidBatch.count == 1)
        #expect(invalidBatch[0].objectValue?["id"] == .null)
        #expect(invalidBatch[0].objectValue?["error"]?.objectValue?["code"] == -32600)

        await server.stop()
    }

    @Test("Error-reply queue drop-warning hysteresis logs once per saturation and recovers after draining")
    func errorReplyQueueDropWarningHysteresisAndRecovery() async throws {
        let log = CapturingLogHandler(minimumLevel: .warning)
        let transport = SelectiveStallingTransport(
            logger: Logger(label: "mcp.test.hysteresis") { _ in log }
        ) { data, _ in
            (try? JSONDecoder().decode(Value.self, from: data))?.objectValue?["error"] != nil
        }
        let server = Server(info: .init(name: "error-hysteresis", version: "1.0"))
        try await server.start(transport: transport)

        let dropWarnings: @Sendable () -> Int = {
            log.messages.filter { $0.contains("Dropping error reply") }.count
        }

        // Phase 1: saturate queue and trigger initial drop warning.
        for index in 0..<(Server.errorReplyQueueCapacity + 20) {
            await transport.deliver(#"{"jsonrpc":"1.0","id":"sat1-\#(index)","method":"ping"}"#)
        }
        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-1","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "ping-1" }
        })
        #expect(await server.inFlightErrorReplyCount == Server.errorReplyQueueCapacity)
        #expect(dropWarnings() == 1)

        // Phase 2: drain a single item (still well above capacity/2) and overflow again;
        // hysteresis must keep didLogDrop latched so no duplicate warning is emitted.
        #expect(await eventually { await transport.inFlightStalledSends == 1 })
        await transport.releaseOne()
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "sat1-0" }
        })
        #expect(await eventually { await transport.totalStalledSends == 2 })
        for index in 0..<5 {
            await transport.deliver(#"{"jsonrpc":"1.0","id":"sat1-extra-\#(index)","method":"ping"}"#)
        }
        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-2","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "ping-2" }
        })
        #expect(dropWarnings() == 1)

        // Phase 3: drain past capacity/2 to empty; queue accepts new replies and resets hysteresis.
        await transport.setStalling(false)
        #expect(await eventually { await server.inFlightErrorReplyCount == 0 })
        await transport.deliver(#"{"jsonrpc":"1.0","id":"recovered","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "recovered" }
        })

        // Phase 4: stall again and overflow a second time; warning must be emitted a second time.
        await transport.setStalling(true)
        for index in 0..<(Server.errorReplyQueueCapacity + 20) {
            await transport.deliver(#"{"jsonrpc":"1.0","id":"sat2-\#(index)","method":"ping"}"#)
        }
        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-3","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "ping-3" }
        })
        #expect(dropWarnings() == 2)

        await server.stop()
        #expect(await eventually { await server.inFlightErrorReplyCount == 0 })
    }

    @Test("Wedged error-reply drain on generation N does not starve restarted generation N+1")
    func stalledErrorReplyDrainDoesNotStarveRestartedConnection() async throws {
        let transport1 = SelectiveStallingTransport(
            honorCancellation: false,
            releaseOnDisconnect: false
        ) { data, _ in
            (try? JSONDecoder().decode(Value.self, from: data))?.objectValue?["error"] != nil
        }
        defer { Task { await transport1.releaseAll(throwing: MCPError.connectionClosed) } }

        let server = Server(info: .init(name: "error-restart", version: "1.0"))
        try await server.start(transport: transport1)

        for index in 0..<(Server.errorReplyQueueCapacity + 50) {
            await transport1.deliver(#"{"jsonrpc":"1.0","id":"g0-\#(index)","method":"ping"}"#)
        }
        await transport1.deliver(#"{"jsonrpc":"2.0","id":"g0-ping","method":"ping"}"#)
        #expect(await eventually {
            await transport1.sentMessages.contains { $0.objectValue?["id"] == "g0-ping" }
        })
        #expect(await eventually { await transport1.inFlightStalledSends == 1 })
        #expect(await server.inFlightErrorReplyCount == Server.errorReplyQueueCapacity)

        // Stop generation 0 while transport1's send remains wedged.
        await server.stop()
        #expect(await transport1.inFlightStalledSends == 1)

        // Restart on a healthy transport; generation 1 must have full error-reply capacity.
        let transport2 = SelectiveStallingTransport { _, _ in false }
        try await server.start(transport: transport2)
        #expect(await server.inFlightErrorReplyCount == 0)

        let count = 20
        for index in 0..<count {
            await transport2.deliver(#"{"jsonrpc":"1.0","id":"g1-\#(index)","method":"ping"}"#)
        }
        #expect(await eventually { await transport2.sentMessages.count == count })
        // Generation 0's send is still wedged on transport1, proving complete restart isolation.
        #expect(await transport1.inFlightStalledSends == 1)

        await server.stop()
        await transport1.releaseAll(throwing: MCPError.connectionClosed)
        #expect(await eventually { await transport1.inFlightStalledSends == 0 })
    }

    @Test("Stalled empty-batch flood stays bounded and keeps ping responsive")
    func stalledEmptyBatchFloodStaysBoundedAndKeepsPingResponsive() async throws {
        let transport = SelectiveStallingTransport { data, _ in
            (try? JSONDecoder().decode(Value.self, from: data))?.objectValue?["error"] != nil
        }
        let server = Server(info: .init(name: "error-empty-batch", version: "1.0"))
        try await server.start(transport: transport)

        for _ in 0..<(Server.errorReplyQueueCapacity + 100) {
            await transport.deliver("[]")
        }
        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-empty-batch","method":"ping"}"#)

        #expect(await eventually {
            await transport.sentMessages.contains {
                $0.objectValue?["id"] == "ping-empty-batch" && $0.objectValue?["result"] != nil
            }
        })
        #expect(await eventually { await transport.inFlightStalledSends == 1 })
        #expect(await transport.peakStalledSends == 1)
        #expect(await server.inFlightErrorReplyCount == Server.errorReplyQueueCapacity)

        await server.stop()
        #expect(await eventually { await server.inFlightErrorReplyCount == 0 })
        #expect(await eventually { await transport.inFlightStalledSends == 0 })
    }

    @Test("Stalled invalid-only batch flood routes through error-reply queue and keeps ping responsive")
    func stalledInvalidOnlyBatchFloodStaysBoundedAndKeepsPingResponsive() async throws {
        let transport = SelectiveStallingTransport { data, _ in
            let decoded = try? JSONDecoder().decode(Value.self, from: data)
            return decoded?.objectValue?["error"] != nil
                || decoded?.arrayValue?.first?.objectValue?["error"] != nil
        }
        let server = Server(info: .init(name: "error-invalid-batch", version: "1.0"))
        try await server.start(transport: transport)

        for _ in 0..<(Server.errorReplyQueueCapacity + 100) {
            await transport.deliver("[123]")
        }
        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-invalid-batch","method":"ping"}"#)

        #expect(await eventually {
            await transport.sentMessages.contains {
                $0.objectValue?["id"] == "ping-invalid-batch" && $0.objectValue?["result"] != nil
            }
        })
        #expect(await eventually { await transport.inFlightStalledSends == 1 })
        #expect(await transport.peakStalledSends == 1)
        #expect(await server.inFlightErrorReplyCount == Server.errorReplyQueueCapacity)

        await server.stop()
        #expect(await eventually { await server.inFlightErrorReplyCount == 0 })
        #expect(await eventually { await transport.inFlightStalledSends == 0 })
    }

    @Test("Natural EOF teardown cleans up stalled error replies, logs timeout warning, and clears drainContextSends waiters")
    func naturalEOFCleansUpStalledErrorReplyAndContextSendWaiters() async throws {
        let handlerReturning = Flag()
        let bgNotifyHolder = TaskHolder()
        let log = CapturingLogHandler(minimumLevel: .warning)
        let transport = SelectiveStallingTransport(
            logger: Logger(label: "mcp.test.eof-cleanup") { _ in log }
        ) { data, _ in
            let text = String(decoding: data, as: UTF8.self)
            return text.contains("-32700") || text.contains("notifications/progress")
        }
        defer {
            Task {
                await transport.releaseAll(throwing: MCPError.connectionClosed)
                await bgNotifyHolder.cancelAndWait()
            }
        }

        let server = Server(info: .init(name: "error-eof-cleanup", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setErrorReplyDrainTimeout(.milliseconds(100))
        await server.setHandler(for: CallTool.self) { _, context in
            let bgNotify = Task<Void, Never> {
                _ = try? await context.notify(
                    ProgressNotification.message(.init(progressToken: .string("eof-p"), progress: 1)))
            }
            await bgNotifyHolder.set(bgNotify)
            await transport.waitForStalledSends(atLeast: 2)
            await handlerReturning.set()
            return CallTool.Result(content: [.text("done", annotations: nil, meta: nil)])
        }

        try await server.start(transport: transport)

        // Start one stalled error reply and one request that parks in drainContextSends.
        await transport.deliver("{broken json")
        #expect(await eventually { await transport.inFlightStalledSends == 1 })

        await transport.deliver(#"{"jsonrpc":"2.0","id":"ctx-req","method":"tools/call","params":{"name":"work"}}"#)
        #expect(await eventually { await handlerReturning.isSet })
        #expect(await eventually { await server.contextSendWaiterCount == 1 })
        #expect(await server.activeContextSendCount == 1)
        #expect(await server.activeContextSendDrainCount == 1)
        #expect(await transport.inFlightStalledSends == 2)

        // Trigger natural stream EOF without calling stop().
        await transport.finishInput()
        try await server.waitUntilFinished()

        // Both stalled error reply and drainContextSends waiter must be torn down cleanly
        // by natural EOF BEFORE releaseAll() unblocks the stalled background context send,
        // and the timed-out error-reply drain must emit a warning.
        #expect(await server.inFlightErrorReplyCount == 0)
        #expect(await server.inFlightErrorReplyBytes == 0)
        #expect(await server.contextSendWaiterCount == 0)
        #expect(await server.activeContextSendCount == 0)
        #expect(await eventually { await server.activeContextSendDrainCount == 0 })
        #expect(await eventually { await transport.inFlightStalledSends == 1 })
        #expect(await !transport.sentMessages.contains { $0.objectValue?["id"] == "ctx-req" })
        #expect(log.messages.contains { $0.contains("Timed out draining queued error replies on EOF") })

        await transport.releaseAll(throwing: MCPError.connectionClosed)
        await bgNotifyHolder.cancelAndWait()
        await server.stop()
        #expect(await eventually { await transport.inFlightStalledSends == 0 })
    }

    @Test("Fatal receive-stream error skips errorReplyDrainTimeout and surfaces failure immediately")
    func fatalReceiveErrorSkipsErrorReplyDrainTimeout() async throws {
        struct FatalReceiveFailure: Swift.Error, Equatable {}

        let transport = SelectiveStallingTransport { data, _ in
            String(decoding: data, as: UTF8.self).contains("-32700")
        }
        defer { Task { await transport.releaseAll(throwing: MCPError.connectionClosed) } }

        let server = Server(info: .init(name: "error-fatal-eof", version: "1.0"))
        await server.setErrorReplyDrainTimeout(.seconds(60))
        try await server.start(transport: transport)

        await transport.deliver("{broken json")
        #expect(await eventually { await transport.inFlightStalledSends == 1 })
        #expect(await server.inFlightErrorReplyCount == 1)

        await transport.finishInput(throwing: FatalReceiveFailure())
        // Must skip the 60-second errorReplyDrainTimeout and surface the fatal error promptly.
        let result = await outcome(within: .seconds(30)) {
            try await server.waitUntilFinished()
        }
        #expect(result.error as? FatalReceiveFailure == FatalReceiveFailure())
        #expect(await server.inFlightErrorReplyCount == 0)
        #expect(await eventually { await transport.inFlightStalledSends == 0 })

        await server.stop()
    }

    @Test("Concurrent stop() cancels cleanUpAfterLoopEnd error-reply drain without waiting for errorReplyDrainTimeout")
    func concurrentStopCancelsLoopEndErrorReplyDrainPromptly() async throws {
        let transport = SelectiveStallingTransport(
            honorCancellation: false,
            releaseOnDisconnect: false
        ) { data, _ in
            String(decoding: data, as: UTF8.self).contains("-32700")
        }
        defer { Task { await transport.releaseAll(throwing: MCPError.connectionClosed) } }

        let server = Server(info: .init(name: "error-stop-cancels-drain", version: "1.0"))
        await server.setErrorReplyDrainTimeout(.seconds(60))
        try await server.start(transport: transport)

        await transport.deliver("{broken json")
        #expect(await eventually { await transport.inFlightStalledSends == 1 })
        #expect(await server.inFlightErrorReplyCount == 1)

        // Graceful EOF enters cleanUpAfterLoopEnd and parks in waitForTaskDrain on the 60s timeout.
        await transport.finishInput()
        #expect(await eventually { await server.isEndingLoop })
        #expect(await server.completedLoopEndCleanups == 0)
        #expect(await transport.inFlightStalledSends == 1)

        // Concurrent stop() cancels the receive-loop task while transport.send remains wedged;
        // waitForTaskDrain must observe cancellation and let cleanUpAfterLoopEnd finish promptly.
        await server.stop()
        #expect(await eventually { await server.completedLoopEndCleanups == 1 })
        #expect(await transport.inFlightStalledSends == 1)

        await transport.releaseAll(throwing: MCPError.connectionClosed)
        #expect(await eventually { await transport.inFlightStalledSends == 0 })
    }

    @Test("Stalled duplicate-ID refusal does not block cancellation of the active request")
    func stalledDuplicateRefusalDoesNotBlockCancellation() async throws {
        let started = Flag()
        let cancelled = Flag()
        let server = Server(info: .init(name: "error-dup", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, _ in
            await started.set()
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                await cancelled.set()
                throw error
            }
            return .init(content: [])
        }

        let transport = SelectiveStallingTransport { data, _ in
            String(decoding: data, as: UTF8.self).contains("already in progress")
        }
        try await server.start(transport: transport)

        await transport.deliver(#"{"jsonrpc":"2.0","id":"r1","method":"tools/call","params":{"name":"slow"}}"#)
        #expect(await eventually { await started.isSet })

        // Duplicate ID triggers a -32600 refusal that stalls on the transport.
        await transport.deliver(#"{"jsonrpc":"2.0","id":"r1","method":"tools/call","params":{"name":"dup"}}"#)
        await transport.deliver(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"r1"}}"#)

        #expect(await eventually { await transport.inFlightStalledSends == 1 })
        #expect(await eventually { await cancelled.isSet })
        #expect(await transport.inFlightStalledSends == 1)

        await server.stop()
        #expect(await eventually { await server.inFlightErrorReplyCount == 0 })
    }

    // MARK: - Generation- and lifetime-keyed activeContextSends & contextSendWaiters

    @Test("Stalled context send from generation 1 does not block reused request ID on generation 2")
    func stalledContextSendDoesNotBlockReusedIDOnNewGeneration() async throws {
        // Transport 1 holds context sends without honoring cancellation or disconnect, simulating
        // a stalled transport write that outlives server.stop().
        let transport1 = SelectiveStallingTransport(
            honorCancellation: false,
            releaseOnDisconnect: false
        ) { _, options in
            options.relatedRequestID == .string("shared-id")
        }
        defer { Task { await transport1.releaseAll(throwing: MCPError.connectionClosed) } }

        let gen1NotifyFinished = Flag()
        let server = Server(info: .init(name: "context-send-gen", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, context in
            if params.name == "gen1" {
                // Starts an in-flight context send for "shared-id" on generation 0 that stalls on transport1.
                try? await context.notify(
                    ProgressNotification.message(.init(progressToken: .string("p"), progress: 1)))
                await gen1NotifyFinished.set()
                return CallTool.Result(content: [.text("gen1", annotations: nil, meta: nil)])
            }
            return CallTool.Result(content: [.text("gen2:\(params.name)", annotations: nil, meta: nil)])
        }

        try await server.start(transport: transport1)
        await transport1.deliver(
            #"{"jsonrpc":"2.0","id":"shared-id","method":"tools/call","params":{"name":"gen1"}}"#)
        #expect(await eventually { await transport1.inFlightStalledSends == 1 })

        // Stop generation 0 while transport1's context send is still stalled in flight.
        await server.stop()
        #expect(await transport1.inFlightStalledSends == 1)

        // Start generation 1 on a second selective-stalling transport and reuse the exact same
        // request ID "shared-id". Launch a background context send that stalls on transport2 so
        // generation 1's handler returns into `drainContextSends`, then release generation 0's
        // stale send CONCURRENTLY to prove generation 0's `endContextSend` cannot decrement or
        // prematurely wake generation 1's waiter.
        let transport2 = SelectiveStallingTransport(
            honorCancellation: true,
            releaseOnDisconnect: true
        ) { data, options in
            guard options.relatedRequestID == .string("shared-id") else { return false }
            return String(decoding: data, as: UTF8.self).contains("notifications/progress")
        }
        let gen2HandlerReturning = Flag()
        let bgNotifyHolder = TaskHolder()
        defer {
            Task {
                await transport2.releaseAll(throwing: MCPError.connectionClosed)
                await bgNotifyHolder.cancelAndWait()
            }
        }

        await server.setHandler(for: CallTool.self) { params, context in
            if params.name == "gen2-overlapping" {
                let bgNotify = Task<Void, Never> {
                    _ = try? await context.notify(
                        ProgressNotification.message(.init(progressToken: .string("p2"), progress: 2)))
                }
                await bgNotifyHolder.set(bgNotify)
                await transport2.waitForStalledSends(atLeast: 1)
                await gen2HandlerReturning.set()
                return CallTool.Result(content: [.text("gen2:overlapping", annotations: nil, meta: nil)])
            }
            return CallTool.Result(content: [.text("gen2:\(params.name)", annotations: nil, meta: nil)])
        }

        try await server.start(transport: transport2)
        await transport2.deliver(
            #"{"jsonrpc":"2.0","id":"shared-id","method":"tools/call","params":{"name":"gen2-overlapping"}}"#)
        #expect(await eventually { await transport2.inFlightStalledSends == 1 })
        #expect(await eventually { await gen2HandlerReturning.isSet })

        // Wait until Server has processed handlerTask.value returning and parked handleRequest
        // inside drainContextSends before releasing transport1.
        #expect(await eventually { await server.contextSendWaiterCount == 1 })
        #expect(await server.activeContextSendDrainCount == 1)
        // Verify generation 0's send is genuinely still stalled while generation 1 is parked.
        #expect(await transport1.inFlightStalledSends == 1)

        // Release generation 0's stale send while generation 1 is parked in `drainContextSends`.
        // Without generation-keyed `ContextSendKey`, generation 0's `endContextSend` would
        // decrement generation 1's count to 0 and flush generation 1's response prematurely!
        await transport1.releaseAll(throwing: MCPError.connectionClosed)
        #expect(await eventually { await transport1.inFlightStalledSends == 0 })
        #expect(await eventually { await gen1NotifyFinished.isSet })

        // Give the Server actor turns to process generation 0's cleanup and verify generation 1's
        // response has NOT been sent yet while transport2's progress notification is still stalled.
        await transport2.deliver(#"{"jsonrpc":"2.0","id":"ping-sync","method":"ping"}"#)
        #expect(await eventually {
            await transport2.sentMessages.contains { $0.objectValue?["id"] == "ping-sync" }
        })
        let sentBeforeGen2Release = await transport2.sentMessages
        #expect(!sentBeforeGen2Release.contains { $0.objectValue?["id"] == "shared-id" })

        // Now release generation 1's own progress notification; the response must follow.
        await transport2.releaseAll()
        #expect(await eventually {
            await transport2.sentMessages.contains { $0.objectValue?["id"] == "shared-id" }
        })

        await bgNotifyHolder.cancelAndWait()
        await server.stop()
    }

    @Test("Intra-generation ID reuse after cancellation isolates late endContextSend by RequestLifetime")
    func intraGenerationIDReuseAfterCancellationDoesNotBlockOnStalledContextSend() async throws {
        let transport = SelectiveStallingTransport(
            honorCancellation: false,
            releaseOnDisconnect: true
        ) { data, _ in
            let text = String(decoding: data, as: UTF8.self)
            return text.contains("stale-r1") || text.contains("live-r2")
        }
        let firstCancelled = Flag()
        let firstNotifyFinished = Flag()
        let secondReturning = Flag()
        let bgNotify1Holder = TaskHolder()
        let bgNotify2Holder = TaskHolder()
        defer {
            Task {
                await transport.releaseAll(throwing: MCPError.connectionClosed)
                await bgNotify1Holder.cancelAndWait()
                await bgNotify2Holder.cancelAndWait()
            }
        }

        let server = Server(info: .init(name: "context-send-intra-gen", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, context in
            if params.name == "first" {
                let bgNotify = Task<Void, Never> {
                    _ = try? await context.notify(
                        ProgressNotification.message(.init(progressToken: .string("stale-r1"), progress: 1)))
                    await firstNotifyFinished.set()
                }
                await bgNotify1Holder.set(bgNotify)
                await transport.waitForStalledSends(atLeast: 1)
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    await firstCancelled.set()
                    throw error
                }
                return CallTool.Result(content: [.text("first", annotations: nil, meta: nil)])
            }
            let bgNotify2 = Task<Void, Never> {
                _ = try? await context.notify(
                    ProgressNotification.message(.init(progressToken: .string("live-r2"), progress: 2)))
            }
            await bgNotify2Holder.set(bgNotify2)
            await transport.waitForStalledSends(atLeast: 2)
            await secondReturning.set()
            return CallTool.Result(content: [.text("second-ok", annotations: nil, meta: nil)])
        }

        try await server.start(transport: transport)

        // Start request 1 with id "reuse-id" and stall its background context send.
        await transport.deliver(#"{"jsonrpc":"2.0","id":"reuse-id","method":"tools/call","params":{"name":"first"}}"#)
        #expect(await eventually { await transport.inFlightStalledSends == 1 })

        // Cancel request 1 while its context send remains stalled on the transport.
        await transport.deliver(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"reuse-id"}}"#)
        #expect(await eventually { await firstCancelled.isSet })
        #expect(await transport.inFlightStalledSends == 1)

        // Reuse "reuse-id" on the SAME connection generation. Request 2 starts its own stalled
        // context send and parks in drainContextSends.
        await transport.deliver(#"{"jsonrpc":"2.0","id":"reuse-id","method":"tools/call","params":{"name":"second"}}"#)
        #expect(await eventually { await secondReturning.isSet })
        #expect(await eventually { await server.contextSendWaiterCount == 1 })
        #expect(await server.activeContextSendDrainCount == 1)
        #expect(await transport.inFlightStalledSends == 2)

        // Release ONLY request 1's stalled send and wait for its `endContextSend` to finish on Server.
        // Without RequestLifetime keying, request 1's late `endContextSend` would decrement request 2's
        // counter to 0 and flush request 2's response while "live-r2" is still stalled.
        await transport.releaseMatching(
            { String(decoding: $0, as: UTF8.self).contains("stale-r1") },
            throwing: MCPError.connectionClosed)
        #expect(await eventually { await firstNotifyFinished.isSet })
        #expect(await eventually { await transport.inFlightStalledSends == 1 })

        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-after-r1","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "ping-after-r1" }
        })
        #expect(await !transport.sentMessages.contains { $0.objectValue?["id"] == "reuse-id" })
        #expect(await server.contextSendWaiterCount == 1)

        // Now release request 2's stalled context send; request 2's response must follow.
        await transport.releaseAll()
        #expect(await eventually {
            await transport.sentMessages.contains {
                $0.objectValue?["id"] == "reuse-id"
                    && $0.objectValue?["result"]?.objectValue?["content"]?.arrayValue?.first?
                        .objectValue?["text"] == "second-ok"
            }
        })

        await bgNotify1Holder.cancelAndWait()
        await bgNotify2Holder.cancelAndWait()
        await server.stop()
        #expect(await eventually { await transport.inFlightStalledSends == 0 })
    }

    @Test("Cancelling a batched request parked in drainContextSends wakes the waiter and finishes the batch without it")
    func cancellingBatchedRequestParkedInDrainContextSendsFinishesBatchPromptly() async throws {
        let handlerReturning = Flag()
        let bgNotifyHolder = TaskHolder()
        let transport = SelectiveStallingTransport(
            honorCancellation: false,
            releaseOnDisconnect: true
        ) { data, _ in
            String(decoding: data, as: UTF8.self).contains("batch-drain-p")
        }
        defer {
            Task {
                await transport.releaseAll(throwing: MCPError.connectionClosed)
                await bgNotifyHolder.cancelAndWait()
            }
        }

        let server = Server(
            info: .init(name: "context-send-cancel-drain", version: "1.0"),
            capabilities: .init(tools: .init())
        )
        await server.setHandler(for: CallTool.self) { params, context in
            if params.name == "stalled" {
                let bgNotify = Task<Void, Never> {
                    _ = try? await context.notify(
                        ProgressNotification.message(
                            .init(progressToken: .string("batch-drain-p"), progress: 1)))
                }
                await bgNotifyHolder.set(bgNotify)
                await transport.waitForStalledSends(atLeast: 1)
                await handlerReturning.set()
                return CallTool.Result(content: [.text("stalled-done", annotations: nil, meta: nil)])
            }
            return CallTool.Result(content: [.text("ok:\(params.name)", annotations: nil, meta: nil)])
        }

        try await server.start(transport: transport)

        let batch = """
            [
                {"jsonrpc":"2.0","id":"b-stalled","method":"tools/call","params":{"name":"stalled"}},
                {"jsonrpc":"2.0","id":"b-ok","method":"tools/call","params":{"name":"ok"}}
            ]
            """
        await transport.deliver(batch)

        // Wait until b-stalled's handler returns and handleRequest parks in drainContextSends.
        #expect(await eventually { await handlerReturning.isSet })
        #expect(await eventually { await server.contextSendWaiterCount == 1 })
        #expect(await server.activeContextSendCount == 1)
        #expect(await server.activeContextSendDrainCount == 1)
        #expect(await transport.inFlightStalledSends == 1)
        #expect(await !transport.sentMessages.contains { $0.arrayValue != nil })

        // Cancel b-stalled while its context send remains blocked on the transport.
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"b-stalled"}}"#)

        // The batch must complete promptly without b-stalled, even while its stalled context send is still blocked.
        #expect(await eventually {
            await transport.sentMessages.contains { $0.arrayValue != nil }
        })
        let sent = await transport.sentMessages
        let reply = try #require(sent.first { $0.arrayValue != nil }?.arrayValue)
        #expect(reply.count == 1)
        #expect(reply[0].objectValue?["id"] == "b-ok")
        #expect(
            reply[0].objectValue?["result"]?.objectValue?["content"]?.arrayValue?.first?
                .objectValue?["text"] == "ok:ok")
        #expect(await transport.inFlightStalledSends == 1)
        #expect(await server.contextSendWaiterCount == 0)
        #expect(await server.activeContextSendCount == 0)
        #expect(await eventually { await server.activeContextSendDrainCount == 0 })

        await transport.releaseAll(throwing: MCPError.connectionClosed)
        await bgNotifyHolder.cancelAndWait()
        await server.stop()
        #expect(await eventually { await transport.inFlightStalledSends == 0 })
    }

    // MARK: - Shutdown drain, cancellation races, and server-request context-send isolation

    @Test("Server.stop() called from an already-cancelled task still drains open subscriptions/listen streams")
    func cancelledStopStillDrainsOpenListenStream() async throws {
        let transport = SelectiveStallingTransport(
            honorCancellation: true,
            releaseOnDisconnect: false
        ) { data, _ in
            let text = String(decoding: data, as: UTF8.self)
            return text.contains(#""id":"listen-cancel-stop""#) && text.contains(#""result""#)
        }
        defer { Task { await transport.releaseAll(throwing: MCPError.connectionClosed) } }

        let server = Server(
            info: .init(name: "cancelled-stop-listen", version: "1.0"),
            capabilities: .init(tools: .init(listChanged: true))
        )
        await server.setListenDrainTimeout(.seconds(30))
        try await server.start(transport: transport)

        await transport.deliver(
            #"{"jsonrpc":"2.0","id":"listen-cancel-stop","method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
        )
        #expect(await eventually { await server.openSubscriptionCount == 1 })
        #expect(await eventually {
            await transport.sentMessages.contains {
                $0.objectValue?["method"] == .string(SubscriptionsAcknowledgedNotification.name)
            }
        })

        // Invoke stop() from an already-cancelled task; tearDownConnection must NOT abort
        // listen-stream drain on caller cancellation.
        let cancelledStop = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await server.stop()
        }

        // Wait until the listen stream's closing result reaches transport.send and stalls;
        // the transport must still be connected while stop() waits for it.
        #expect(await eventually { await transport.inFlightStalledSends == 1 })
        #expect(await transport.disconnectCount == 0)
        #expect(await server.listenRequestCount == 1)

        await transport.releaseAll()
        await cancelledStop.value

        #expect(await transport.disconnectCount == 1)
        #expect(await transport.sentMessages.contains {
            $0.objectValue?["id"] == "listen-cancel-stop" && $0.objectValue?["result"] != nil
        })
    }

    @Test("Standalone request completing during stop() listen-drain window does not transmit response ahead of stalled context send")
    func standaloneRequestCompletingDuringStopListenDrainDoesNotSendResponseAheadOfContextSend() async throws {
        let transport = SelectiveStallingTransport(
            honorCancellation: false,
            releaseOnDisconnect: false
        ) { data, _ in
            let text = String(decoding: data, as: UTF8.self)
            return text.contains("stop-window-progress")
                || (text.contains(#""id":"listen-hold""#) && text.contains(#""result""#))
        }
        let handlerGate = ValidationGate()
        let handlerReturned = Flag()
        let bgNotifyHolder = TaskHolder()
        defer {
            Task {
                await handlerGate.open()
                await transport.releaseAll(throwing: MCPError.connectionClosed)
                await bgNotifyHolder.cancelAndWait()
            }
        }

        let server = Server(
            info: .init(name: "stop-window-response", version: "1.0"),
            capabilities: .init(tools: .init(listChanged: true))
        )
        await server.setListenDrainTimeout(.seconds(30))
        await server.setHandler(for: CallTool.self) { _, context in
            let bgNotify = Task<Void, Never> {
                _ = try? await context.notify(
                    ProgressNotification.message(
                        .init(progressToken: .string("stop-window-progress"), progress: 1)))
            }
            await bgNotifyHolder.set(bgNotify)
            await transport.waitForStalledSends(atLeast: 1)
            await handlerGate.wait()
            await handlerReturned.set()
            return CallTool.Result(content: [.text("must-not-send", annotations: nil, meta: nil)])
        }

        try await server.start(transport: transport)

        // Open a listen stream so stop() suspends inside tearDownConnection's listen-drain window.
        await transport.deliver(
            #"{"jsonrpc":"2.0","id":"listen-hold","method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
        )
        #expect(await eventually { await server.openSubscriptionCount == 1 })
        #expect(await eventually {
            await transport.sentMessages.contains {
                $0.objectValue?["method"] == .string(SubscriptionsAcknowledgedNotification.name)
            }
        })

        // Start a standalone request with an in-flight stalled context send, paused on handlerGate.
        await transport.deliver(#"{"jsonrpc":"2.0","id":"req-stop-window","method":"tools/call","params":{"name":"work"}}"#)
        #expect(await eventually { await handlerGate.arrivals == 1 })
        #expect(await transport.inFlightStalledSends == 1)

        // Begin stop(): isStopping becomes true and tearDownConnection waits for listen-hold's stalled closing response.
        let stopTask = Task { await server.stop() }
        #expect(await eventually { await transport.inFlightStalledSends == 2 })

        // Let the standalone request return while stop() is paused in listen-drain with isStopping == true
        // and the context send still stalled. handleRequest must suppress the response instead of writing it.
        await handlerGate.open()
        #expect(await eventually { await handlerReturned.isSet })
        // Wait until req-stop-window's handleRequest has exited through the activeConnection guard
        // (leaving only listen-hold in pendingRequestTasks) BEFORE releasing listen-hold.
        #expect(await eventually { await server.pendingRequestTaskCount == 1 })

        // Release listen-hold so stop() completes cleanly, while stop-window-progress stays stalled.
        await transport.releaseMatching { String(decoding: $0, as: UTF8.self).contains(#""id":"listen-hold""#) }
        await stopTask.value

        #expect(await !transport.sentMessages.contains { $0.objectValue?["id"] == "req-stop-window" })
        #expect(await transport.sentMessages.contains {
            $0.objectValue?["id"] == "listen-hold" && $0.objectValue?["result"] != nil
        })

        await transport.releaseAll(throwing: MCPError.connectionClosed)
        await bgNotifyHolder.cancelAndWait()
        #expect(await eventually { await transport.inFlightStalledSends == 0 })
    }

    @Test("Non-listen requests arriving during stop() listen-drain window exit without launching handlers or sending replies")
    func nonListenRequestsArrivingDuringStopListenDrainAreSuppressed() async throws {
        let transport = SelectiveStallingTransport(
            honorCancellation: false,
            releaseOnDisconnect: false
        ) { data, _ in
            let text = String(decoding: data, as: UTF8.self)
            return text.contains(#""id":"listen-hold""#) && text.contains(#""result""#)
        }
        let toolInvoked = Flag()
        defer {
            Task { await transport.releaseAll(throwing: MCPError.connectionClosed) }
        }

        let server = Server(
            info: .init(name: "stop-window-entry", version: "1.0"),
            capabilities: .init(tools: .init(listChanged: true))
        )
        await server.setListenDrainTimeout(.seconds(30))
        await server.setHandler(for: CallTool.self) { _, _ in
            await toolInvoked.set()
            return CallTool.Result(content: [.text("must-not-run", annotations: nil, meta: nil)])
        }

        try await server.start(transport: transport)

        // Open a listen stream so stop() suspends inside tearDownConnection's listen-drain window.
        await transport.deliver(
            #"{"jsonrpc":"2.0","id":"listen-hold","method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
        )
        #expect(await eventually { await server.openSubscriptionCount == 1 })
        #expect(await eventually {
            await transport.sentMessages.contains {
                $0.objectValue?["method"] == .string(SubscriptionsAcknowledgedNotification.name)
            }
        })

        // Begin stop(): isStopping == true, activeConnection == nil, connection != nil.
        let stopTask = Task { await server.stop() }
        #expect(await eventually { await transport.inFlightStalledSends == 1 })

        // Deliver both an unknown-method request (would hit reject(_:)) and a registered tool call,
        // followed by a malformed listen request whose error reply confirms the receive loop
        // dispatched the preceding frames while stop() is still paused in listen-drain.
        await transport.deliver(#"{"jsonrpc":"2.0","id":"unknown-during-stop","method":"no/suchMethod"}"#)
        await transport.deliver(#"{"jsonrpc":"2.0","id":"tool-during-stop","method":"tools/call","params":{"name":"x"}}"#)
        await transport.deliver(#"{"jsonrpc":"2.0","id":"listen-marker","method":"subscriptions/listen","params":{"notifications":{}}}"#)

        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "listen-marker" }
        })
        #expect(await eventually { await server.startingRequestCount == 0 })
        #expect(await server.pendingRequestTaskCount == 1)
        #expect(await !toolInvoked.isSet)

        // Release listen-hold and finish stop().
        await transport.releaseMatching { String(decoding: $0, as: UTF8.self).contains(#""id":"listen-hold""#) }
        await stopTask.value

        #expect(await !toolInvoked.isSet)
        #expect(await !transport.sentMessages.contains { $0.objectValue?["id"] == "unknown-during-stop" })
        #expect(await !transport.sentMessages.contains { $0.objectValue?["id"] == "tool-during-stop" })
        #expect(await transport.sentMessages.contains {
            $0.objectValue?["id"] == "listen-hold" && $0.objectValue?["result"] != nil
        })
    }

    @Test("Cancelled batched handler with racing server-request withdrawal does not re-park drainContextSends")
    func cancelledHandlerWithRacingWithdrawalDoesNotReParkDrainContextSends() async throws {
        let transport = SelectiveStallingTransport(
            honorCancellation: false,
            releaseOnDisconnect: true
        ) { data, _ in
            let text = String(decoding: data, as: UTF8.self)
            return text.contains(#""method":"elicitation/create""#)
                || text.contains(#""method":"notifications/cancelled""#)
        }
        let handlerReturning = Flag()
        let bgRequestHolder = TaskHolder()
        defer {
            Task {
                await transport.releaseAll(throwing: MCPError.connectionClosed)
                await bgRequestHolder.cancelAndWait()
            }
        }

        let server = Server(
            info: .init(name: "cancel-withdrawal-race", version: "1.0"),
            capabilities: .init(tools: .init())
        )
        await server.setHandler(for: CallTool.self) { params, context in
            if params.name == "withdrawn" {
                let bgRequest = Task<Void, Never> {
                    _ = try? await context.requestElicitation(message: "prompt")
                }
                await bgRequestHolder.set(bgRequest)
                await transport.waitForStalledSends(atLeast: 1)
                // Withdraw while initial send is in flight, then return so handleRequest parks in drainContextSends.
                bgRequest.cancel()
                await handlerReturning.set()
                return CallTool.Result(content: [.text("withdrawn-done", annotations: nil, meta: nil)])
            }
            return CallTool.Result(content: [.text("ok:\(params.name)", annotations: nil, meta: nil)])
        }

        try await server.start(transport: transport)
        // Handshake initialize (2025-11-25) with form elicitation capability.
        await transport.deliver(
            #"{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"elicitation":{"form":{}}},"clientInfo":{"name":"test","version":"1.0"}}}"#
        )
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "init" }
        })
        await transport.deliver(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)

        let batch = """
            [
                {"jsonrpc":"2.0","id":"b-withdrawn","method":"tools/call","params":{"name":"withdrawn"}},
                {"jsonrpc":"2.0","id":"b-ok","method":"tools/call","params":{"name":"ok"}}
            ]
            """
        await transport.deliver(batch)

        // Wait until the handler returned, withdrawal was recorded as `.withdrawnWhileSending`,
        // and handleRequest parked in `drainContextSends`.
        #expect(await eventually { await handlerReturning.isSet })
        #expect(await eventually { await server.pendingWithdrawalCount == 1 })
        #expect(await eventually { await server.contextSendWaiterCount == 1 })
        #expect(await transport.inFlightStalledSends == 1)

        // Cancel b-withdrawn AND release the initial `elicitation/create` send so `sendWithdrawal`
        // runs and calls `beginContextSend` while stalling on `notifications/cancelled`.
        // Because `drainContextSends` checks `handlerTask.isCancelled`, it must exit cleanly
        // rather than re-parking on the stalled withdrawal send.
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"b-withdrawn"}}"#)
        await transport.releaseMatching {
            String(decoding: $0, as: UTF8.self).contains(#""method":"elicitation/create""#)
        }

        // Prove `sendWithdrawal` actually ran and stalled on `notifications/cancelled`.
        #expect(await eventually { await transport.totalStalledSends == 2 })
        #expect(await eventually {
            await transport.sentMessages.contains { $0.arrayValue != nil }
        })
        let reply = try #require(await transport.sentMessages.first { $0.arrayValue != nil }?.arrayValue)
        #expect(reply.count == 1)
        #expect(reply[0].objectValue?["id"] == "b-ok")
        #expect(await eventually { await server.activeContextSendDrainCount == 0 })

        await transport.releaseAll(throwing: MCPError.connectionClosed)
        await bgRequestHolder.cancelAndWait()
        await server.stop()
        #expect(await eventually { await transport.inFlightStalledSends == 0 })
    }

    @Test("drainContextSends exits on !isCancelled() even when activeContextSends is re-incremented before waking")
    func drainContextSendsExitsWhenCancelledEvenIfReIncrementedBeforeWaking() async throws {
        let transport = SelectiveStallingTransport { _, _ in false }
        let server = Server(info: .init(name: "drain-cancel-guard", version: "1.0"))
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let lifetime = RequestLifetime()
        let fakeHandlerTask = Task<Void, any Error> {
            try await Task.sleep(for: .seconds(60))
        }
        defer { fakeHandlerTask.cancel() }

        await server.beginContextSendForTesting(lifetime: lifetime)
        let drainTask = Task {
            await server.drainContextSendsForTesting(
                lifetime: lifetime,
                isCancelled: { fakeHandlerTask.isCancelled })
        }
        #expect(await eventually { await server.contextSendWaiterCount == 1 })
        #expect(await server.activeContextSendDrainCount == 1)

        // Positive control: while not cancelled, clearing and immediately re-incrementing
        // in the same actor turn must cause `drainContextSends` to re-park.
        await server.clearAndReIncrementContextSendForTesting(lifetime: lifetime)
        #expect(await eventually { await server.contextSendWaiterCount == 1 })
        #expect(await server.activeContextSendDrainCount == 1)
        #expect(await server.activeContextSendCount == 1)

        // Now cancel `fakeHandlerTask` (leaving `drainTask` itself uncancelled, matching
        // `handleRequest` after `cancelRequestHandler`) and perform the exact same
        // clear-and-re-increment in one actor turn. Every loop guard EXCEPT `!isCancelled()`
        // stays true, so `drainContextSends` exits solely because of `!isCancelled()`.
        fakeHandlerTask.cancel()
        await server.clearAndReIncrementContextSendForTesting(lifetime: lifetime)

        await drainTask.value
        #expect(await server.activeContextSendDrainCount == 0)
        #expect(await server.contextSendWaiterCount == 0)
        #expect(await server.activeContextSendCount == 1)
    }

    @Test("Cancelling a task suspended inside drainContextSends wakes and cleans up its waiter immediately")
    func drainContextSendsWakesImmediatelyWhenParkedTaskIsCancelled() async throws {
        let transport = SelectiveStallingTransport { _, _ in false }
        let server = Server(info: .init(name: "drain-direct-cancel", version: "1.0"))
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let lifetime = RequestLifetime()
        await server.beginContextSendForTesting(lifetime: lifetime)

        let drainTask = Task {
            await server.drainContextSendsForTesting(
                lifetime: lifetime,
                isCancelled: { false })
        }
        #expect(await eventually { await server.contextSendWaiterCount == 1 })
        #expect(await server.activeContextSendDrainCount == 1)

        // Cancel the parked drain task directly without calling endContextSend or clearContextSends.
        drainTask.cancel()
        await drainTask.value

        #expect(await server.activeContextSendDrainCount == 0)
        #expect(await server.contextSendWaiterCount == 0)
        #expect(await server.activeContextSendCount == 1)
    }

    @Test("Server-to-client request and deferred withdrawal context sends are isolated across intra-generation ID reuse")
    func serverRequestAndWithdrawalContextSendsAreIsolatedAcrossIntraGenerationIDReuse() async throws {
        let transport = SelectiveStallingTransport(
            honorCancellation: false,
            releaseOnDisconnect: true
        ) { data, _ in
            let text = String(decoding: data, as: UTF8.self)
            return text.contains(#""method":"elicitation/create""#)
                || text.contains(#""method":"notifications/cancelled""#)
        }
        let firstCancelled = Flag()
        let firstBgFinished = Flag()
        let secondReturning = Flag()
        let bgReq1Holder = TaskHolder()
        let bgReq2Holder = TaskHolder()
        defer {
            Task {
                await transport.releaseAll(throwing: MCPError.connectionClosed)
                await bgReq1Holder.cancelAndWait()
                await bgReq2Holder.cancelAndWait()
            }
        }

        let server = Server(info: .init(name: "srv-req-intra-gen", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, context in
            if params.name == "first" {
                let bgReq = Task<Void, Never> {
                    _ = try? await context.requestElicitation(message: "elicit-r1")
                    await firstBgFinished.set()
                }
                await bgReq1Holder.set(bgReq)
                await transport.waitForStalledSends(atLeast: 1)
                // Withdraw request 1's server-to-client request while its send is stalled.
                bgReq.cancel()
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    await firstCancelled.set()
                    throw error
                }
                return CallTool.Result(content: [.text("first", annotations: nil, meta: nil)])
            }
            let bgReq2 = Task<Void, Never> {
                _ = try? await context.requestElicitation(message: "elicit-r2")
            }
            await bgReq2Holder.set(bgReq2)
            await transport.waitForStalledSends(atLeast: 2)
            await secondReturning.set()
            return CallTool.Result(content: [.text("second-ok", annotations: nil, meta: nil)])
        }

        try await server.start(transport: transport)
        await transport.deliver(
            #"{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"elicitation":{"form":{}}},"clientInfo":{"name":"test","version":"1.0"}}}"#
        )
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "init" }
        })
        await transport.deliver(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)

        // Start request 1 with id "srv-reuse" and stall its elicitation request send, then cancel request 1.
        await transport.deliver(#"{"jsonrpc":"2.0","id":"srv-reuse","method":"tools/call","params":{"name":"first"}}"#)
        #expect(await eventually { await server.pendingWithdrawalCount == 1 })
        await transport.deliver(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"srv-reuse"}}"#)
        #expect(await eventually { await firstCancelled.isSet })

        // Reuse "srv-reuse" on the same generation; request 2 starts its own stalled elicitation send
        // and parks in drainContextSends.
        await transport.deliver(#"{"jsonrpc":"2.0","id":"srv-reuse","method":"tools/call","params":{"name":"second"}}"#)
        #expect(await eventually { await secondReturning.isSet })
        #expect(await eventually { await server.contextSendWaiterCount == 1 })
        #expect(await transport.inFlightStalledSends == 2)

        // Release request 1's initial elicitation send (triggering deferred `sendWithdrawal` on
        // request 1's lifetime), wait for its withdrawal notification to stall, then release the
        // withdrawal notification too so both `endContextSend` calls for request 1 complete on Server.
        await transport.releaseMatching { String(decoding: $0, as: UTF8.self).contains("elicit-r1") }
        #expect(await eventually { await transport.totalStalledSends == 3 })
        await transport.releaseMatching {
            String(decoding: $0, as: UTF8.self).contains(#""method":"notifications/cancelled""#)
        }
        #expect(await eventually { await firstBgFinished.isSet })
        #expect(await eventually { await transport.inFlightStalledSends == 1 })

        // Request 1's initial send + withdrawal `endContextSend` calls must NOT have woken request 2.
        await transport.deliver(#"{"jsonrpc":"2.0","id":"ping-after-r1-withdraw","method":"ping"}"#)
        #expect(await eventually {
            await transport.sentMessages.contains { $0.objectValue?["id"] == "ping-after-r1-withdraw" }
        })
        #expect(await !transport.sentMessages.contains { $0.objectValue?["id"] == "srv-reuse" })
        #expect(await server.contextSendWaiterCount == 1)

        // Now release request 2's elicitation send; request 2's response must follow.
        await transport.releaseAll()
        #expect(await eventually {
            await transport.sentMessages.contains {
                $0.objectValue?["id"] == "srv-reuse"
                    && $0.objectValue?["result"]?.objectValue?["content"]?.arrayValue?.first?
                        .objectValue?["text"] == "second-ok"
            }
        })

        await bgReq1Holder.cancelAndWait()
        await bgReq2Holder.cancelAndWait()
        await server.stop()
        #expect(await eventually { await transport.inFlightStalledSends == 0 })
    }

    @Test("Server-to-client request context send is isolated across server restarts reusing the same request ID")
    func serverRequestContextSendIsIsolatedAcrossServerRestart() async throws {
        let transport1 = SelectiveStallingTransport(
            honorCancellation: false,
            releaseOnDisconnect: false
        ) { data, _ in
            String(decoding: data, as: UTF8.self).contains(#""method":"elicitation/create""#)
        }
        defer { Task { await transport1.releaseAll(throwing: MCPError.connectionClosed) } }

        let server = Server(info: .init(name: "srv-req-restart", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, context in
            _ = try? await context.requestElicitation(message: "gen0-elicit")
            return CallTool.Result(content: [.text("gen0", annotations: nil, meta: nil)])
        }

        try await server.start(transport: transport1)
        await transport1.deliver(
            #"{"jsonrpc":"2.0","id":"init-0","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"elicitation":{"form":{}}},"clientInfo":{"name":"test","version":"1.0"}}}"#
        )
        #expect(await eventually {
            await transport1.sentMessages.contains { $0.objectValue?["id"] == "init-0" }
        })
        await transport1.deliver(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)

        await transport1.deliver(#"{"jsonrpc":"2.0","id":"shared-srv-req","method":"tools/call","params":{"name":"g0"}}"#)
        #expect(await eventually { await transport1.inFlightStalledSends == 1 })

        // Stop generation 0 while its server-to-client request send remains wedged on transport1.
        await server.stop()
        #expect(await transport1.inFlightStalledSends == 1)

        // Restart generation 1 on transport2 and reuse "shared-srv-req".
        let transport2 = SelectiveStallingTransport(
            honorCancellation: true,
            releaseOnDisconnect: true
        ) { data, _ in
            String(decoding: data, as: UTF8.self).contains(#""method":"elicitation/create""#)
        }
        let gen1Returning = Flag()
        let bgReqHolder = TaskHolder()
        defer {
            Task {
                await transport2.releaseAll(throwing: MCPError.connectionClosed)
                await bgReqHolder.cancelAndWait()
            }
        }

        await server.setHandler(for: CallTool.self) { _, context in
            let bgReq = Task<Void, Never> {
                _ = try? await context.requestElicitation(message: "gen1-elicit")
            }
            await bgReqHolder.set(bgReq)
            await transport2.waitForStalledSends(atLeast: 1)
            await gen1Returning.set()
            return CallTool.Result(content: [.text("gen1-ok", annotations: nil, meta: nil)])
        }

        try await server.start(transport: transport2)
        await transport2.deliver(
            #"{"jsonrpc":"2.0","id":"init-1","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"elicitation":{"form":{}}},"clientInfo":{"name":"test","version":"1.0"}}}"#
        )
        #expect(await eventually {
            await transport2.sentMessages.contains { $0.objectValue?["id"] == "init-1" }
        })
        await transport2.deliver(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)

        await transport2.deliver(#"{"jsonrpc":"2.0","id":"shared-srv-req","method":"tools/call","params":{"name":"g1"}}"#)
        #expect(await eventually { await gen1Returning.isSet })
        #expect(await eventually { await server.contextSendWaiterCount == 1 })
        #expect(await transport1.inFlightStalledSends == 1)

        // Release generation 0's stalled send and wait for its `endContextSend` and send task cleanup
        // to complete on Server before probing generation 1.
        #expect(await server.inFlightSendCount == 2)
        await transport1.releaseAll(throwing: MCPError.connectionClosed)
        #expect(await eventually { await transport1.inFlightStalledSends == 0 })
        #expect(await eventually { await server.inFlightSendCount == 1 })

        // Verify generation 1's response has NOT been flushed prematurely.
        await transport2.deliver(#"{"jsonrpc":"2.0","id":"ping-gen1","method":"ping"}"#)
        #expect(await eventually {
            await transport2.sentMessages.contains { $0.objectValue?["id"] == "ping-gen1" }
        })
        #expect(await !transport2.sentMessages.contains { $0.objectValue?["id"] == "shared-srv-req" })
        #expect(await server.contextSendWaiterCount == 1)

        // Release generation 1's elicitation send; generation 1's response must follow.
        await transport2.releaseAll()
        #expect(await eventually {
            await transport2.sentMessages.contains {
                $0.objectValue?["id"] == "shared-srv-req"
                    && $0.objectValue?["result"]?.objectValue?["content"]?.arrayValue?.first?
                        .objectValue?["text"] == "gen1-ok"
            }
        })

        await bgReqHolder.cancelAndWait()
        await server.stop()
    }

    @Test("Stale drainErrorReplies task throwing connectionClosed does not reset restarted connection's errorReplyQueue")
    func staleDrainErrorRepliesDoesNotResetRestartedConnectionQueue() async throws {
        let server = Server(info: .init(name: "stale-error-drain", version: "1.0"))
        let transport1 = SelectiveStallingTransport(
            honorCancellation: false,
            releaseOnDisconnect: false
        ) { _, _ in true }
        defer { Task { await transport1.releaseAll(throwing: MCPError.connectionClosed) } }

        try await server.start(transport: transport1)
        await transport1.deliver("not-json")
        #expect(await eventually { await transport1.inFlightStalledSends == 1 })

        // Stop the server while transport1's error reply send remains suspended.
        await server.stop()

        // Restart on transport2, stall only the first error reply, and enqueue a second one behind it.
        let stalledFirst = Locked(false)
        let transport2 = SelectiveStallingTransport(
            honorCancellation: false,
            releaseOnDisconnect: false
        ) { _, _ in
            stalledFirst.withLock { already in
                if already { return false }
                already = true
                return true
            }
        }
        defer { Task { await transport2.releaseAll(throwing: MCPError.connectionClosed) } }
        try await server.start(transport: transport2)
        defer { Task { await server.stop() } }

        await transport2.deliver("bad-1")
        #expect(await eventually { await transport2.inFlightStalledSends == 1 })
        await transport2.deliver("bad-2")
        #expect(await eventually { await server.inFlightErrorReplyCount == 2 })

        // Release transport1's stale drain send with connectionClosed; it must NOT reset
        // transport2's live errorReplyQueue or drop the queued second error reply.
        await transport1.releaseAll(throwing: MCPError.connectionClosed)
        #expect(await eventually { await transport1.inFlightStalledSends == 0 })

        // Verify transport2's live queue still holds both error replies (1 in send + 1 queued).
        #expect(await server.inFlightErrorReplyCount == 2)

        // Release transport2's stalled first send; the second error reply must drain through too.
        await transport2.releaseAll()
        #expect(await eventually { await transport2.sentMessages.count == 2 })
        #expect(await eventually { await server.inFlightErrorReplyCount == 0 })
    }
}
