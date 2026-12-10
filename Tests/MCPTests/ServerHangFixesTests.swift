import Foundation
import Logging
import Testing

#if canImport(System)
    import System
#else
    @preconcurrency import SystemPackage
#endif

@testable import MCP

/// A transport whose `send` can be stalled indefinitely until `disconnect()` (or explicit release),
/// used to verify that `Server.stop()` cannot deadlock on a stalled `subscriptions/listen` send.
private actor StalledListenSendTransport: Transport {
    nonisolated let logger = Logger(label: "mcp.test.stalled-listen-send") { _ in SwiftLogNoOpLogHandler() }
    private let stream: AsyncThrowingStream<Data, Swift.Error>
    private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private var stallNextSend = false
    private var releaseOnDisconnect = false
    private var stalledSends: [CheckedContinuation<Void, any Swift.Error>] = []
    private(set) var stalledSendCount = 0
    private(set) var disconnectCount = 0
    private(set) var sentData: [Data] = []

    init() {
        (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
    }

    func connect() async throws {}

    func disconnect() async {
        disconnectCount += 1
        continuation.finish()
        if releaseOnDisconnect {
            let waiting = stalledSends
            stalledSends = []
            for waiter in waiting {
                waiter.resume(throwing: MCPError.connectionClosed)
            }
        }
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        if stallNextSend {
            stallNextSend = false
            stalledSendCount += 1
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Swift.Error>) in
                stalledSends.append(continuation)
            }
        }
        sentData.append(data)
    }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> { stream }

    func deliver(_ json: String) {
        continuation.yield(Data(json.utf8))
    }

    func finishStream(throwing error: (any Swift.Error)? = nil) {
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
    }

    func armStallNextSend(releaseOnDisconnect: Bool) {
        stallNextSend = true
        self.releaseOnDisconnect = releaseOnDisconnect
    }

    func releaseStalledSends(throwing error: (any Swift.Error)? = nil) {
        let waiting = stalledSends
        stalledSends = []
        for waiter in waiting {
            if let error {
                waiter.resume(throwing: error)
            } else {
                waiter.resume()
            }
        }
    }

    var sentMessages: [String] {
        sentData.map { String(decoding: $0, as: UTF8.self) }
    }
}

/// A `TaskStore` wrapper that can hold `update` for a specific task ID on a gate
/// and observe/cancel operations for testing per-task persistence concurrency and cancellation.
private actor GatedTaskStore: TaskStore {
    private let base = InMemoryTaskStore()
    private var blockedUpdateTaskID: String?
    private var updateGate: ValidationGate?
    private var updateGatesByStatusMessage: [String: ValidationGate] = [:]
    private var recordedUpdateMessagesByTaskID: [String: [String?]] = [:]
    private var updateCallCountByTaskID: [String: Int] = [:]
    private var suspendUpdateUntilCancelledTaskID: String?
    private var updateStartedForCancellable: ValidationGate?
    private(set) var listPageCalls = 0
    private var onListPageCall: (@Sendable (Int) async -> Void)?

    func blockUpdates(for taskID: String, on gate: ValidationGate) {
        blockedUpdateTaskID = taskID
        updateGate = gate
    }

    func blockUpdate(forStatusMessage message: String, on gate: ValidationGate) {
        updateGatesByStatusMessage[message] = gate
    }

    func recordedUpdateMessages(for taskID: String) -> [String?] {
        recordedUpdateMessagesByTaskID[taskID] ?? []
    }

    func updateCallCount(for taskID: String) -> Int {
        updateCallCountByTaskID[taskID] ?? 0
    }

    func suspendUpdatesUntilCancelled(for taskID: String, entered: ValidationGate) {
        suspendUpdateUntilCancelledTaskID = taskID
        updateStartedForCancellable = entered
    }

    func setOnListPageCall(_ hook: (@Sendable (Int) async -> Void)?) {
        onListPageCall = hook
    }

    func record(id: String) async throws -> TaskRecord? {
        await base.record(id: id)
    }

    func insert(_ record: TaskRecord) async throws {
        await base.insert(record)
    }

    func update(_ record: TaskRecord) async throws {
        await base.update(record)
    }

    func remove(id: String) async throws {
        await base.remove(id: id)
    }

    func records(owner: String?) async throws -> [TaskRecord] {
        await base.records(owner: owner)
    }

    func records(owner: String?, startingAt cursor: String?, limit: Int) async throws -> [TaskRecord] {
        listPageCalls += 1
        let callNumber = listPageCalls
        if let hook = onListPageCall {
            await hook(callNumber)
        }
        return try await base.records(owner: owner, startingAt: cursor, limit: limit)
    }

    func update(_ record: TaskRecord, ifUnchangedFrom expected: TaskRecord) async throws -> Bool {
        updateCallCountByTaskID[record.id, default: 0] += 1
        recordedUpdateMessagesByTaskID[record.id, default: []].append(record.statusMessage)
        if let message = record.statusMessage, let gate = updateGatesByStatusMessage[message] {
            await gate.wait()
        }
        if record.id == blockedUpdateTaskID, let gate = updateGate {
            await gate.wait()
        }
        if record.id == suspendUpdateUntilCancelledTaskID {
            if let entered = updateStartedForCancellable {
                await entered.open()
            }
            try await Task.sleep(for: .seconds(60))
        }
        return try await base.update(record, ifUnchangedFrom: expected)
    }

    func removeExpired(asOf date: Date) async throws -> [String] {
        await base.removeExpired(asOf: date)
    }
}

private actor StringLog {
    private(set) var entries: [String] = []
    func append(_ entry: String) { entries.append(entry) }
}

private actor IntLog {
    private(set) var entries: [Int] = []
    func append(_ entry: Int) { entries.append(entry) }
}

private actor RootsCollector {
    private(set) var roots: [Root]?
    func set(_ value: [Root]) { roots = value }
}

@Suite("Server, TaskManager, and SkillPackage hang fixes", .timeLimit(.minutes(2)))
struct ServerHangFixesTests {
    private static let listenRequest = Data(
        #"{"jsonrpc":"2.0","id":"listen-1","method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
            .utf8)

    // MARK: - S1: Server notification handlers off receive loop

    @Test("S1: Server notification handler can await listRoots() without deadlocking the receive loop")
    @available(*, deprecated, message: "Tests deprecated roots API (SEP-2577)")
    func notificationHandlerCanAwaitListRootsWithoutDeadlock() async throws {
        let server = Server(info: .init(name: "s1-server", version: "1.0"), capabilities: .init())
        let collector = RootsCollector()
        await server.addNotificationHandler(for: RootsListChangedNotification.self) { _ in
            let roots = try await server.listRoots()
            await collector.set(roots)
        }

        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)

        let expectedRoots = [Root(uri: "file:///workspace", name: "workspace")]
        let client = Client(
            info: .init(name: "s1-client", version: "1.0"),
            capabilities: .init(roots: .init(listChanged: true)),
            configuration: .handshake
        )
        await client.withRootsHandler { expectedRoots }
        try await client.connect(transport: clientTransport)

        try await client.notify(RootsListChangedNotification.message())
        #expect(await eventually { await collector.roots == expectedRoots })

        await client.disconnect()
        await server.stop()
    }

    @Test("S1: Built-in notifications/cancelled runs immediately even when a user notification handler blocks, while user handlers stay FIFO")
    func builtInCancellationBypassesBlockedUserNotificationAndUserHandlersStayFIFO() async throws {
        let server = Server(info: .init(name: "s1-fifo", version: "1.0"), capabilities: .init(tools: .init()))
        let toolStarted = Flag()
        let toolCancelled = Flag()
        let (holdToolStream, holdTool) = AsyncStream<Void>.makeStream()
        defer { holdTool.finish() }

        await server.setHandler(for: CallTool.self) { _, _ in
            await toolStarted.set()
            await withTaskCancellationHandler {
                for await _ in holdToolStream { break }
            } onCancel: {
                Task { await toolCancelled.set() }
            }
            return .init(content: [.text("done")])
        }

        let gate = ValidationGate()
        defer { Task { await gate.open() } }
        let order = StringLog()

        await server.addNotificationHandler(for: RootsListChangedNotification.self) { _ in
            await order.append("roots:start")
            await gate.wait()
            await order.append("roots:end")
        }
        await server.addNotificationHandler(for: CancelledNotification.self) { message in
            await order.append("user-cancel:\(message.params.requestID.map { "\($0)" } ?? "nil")")
        }

        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let peer = RawPeer(clientTransport)
        try await peer.start()

        // Start a slow tool call.
        try await peer.send(
            #"{"jsonrpc":"2.0","id":"slow-1","method":"tools/call","params":{"name":"slow","arguments":{}}}"#)
        #expect(await eventually { await toolStarted.isSet })

        // Send a notification whose user handler blocks on `gate`.
        try await peer.send(#"{"jsonrpc":"2.0","method":"notifications/roots/list_changed"}"#)
        #expect(await eventually { await gate.arrivals == 1 })

        // Send notifications/cancelled while the user notification handler is still blocked.
        // Built-in cancellation must cancel `slow-1` immediately without waiting for `gate`.
        try await peer.send(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"slow-1"}}"#)
        #expect(await eventually { await toolCancelled.isSet })

        // User-registered CancelledNotification handler must wait behind the blocked roots handler (FIFO).
        #expect(await order.entries == ["roots:start"])

        await gate.open()
        #expect(
            await eventually {
                await order.entries == ["roots:start", "roots:end", "user-cancel:slow-1"]
            })

        await peer.stop()
        await server.stop()
    }

    @Test("S1: Queueing >1024 notifications keeps the receive loop responsive and delivers the oldest 1024 in FIFO order")
    func notificationQueueOverflowKeepsReceiveLoopResponsiveAndDeliversOldestFIFO() async throws {
        let server = Server(info: .init(name: "s1-overflow", version: "1.0"))
        let gate = ValidationGate()
        defer { Task { await gate.open() } }
        let delivered = IntLog()

        await server.addNotificationHandler(for: ProgressNotification.self) { message in
            let index = Int(message.params.progress)
            if index == 0 {
                await gate.wait()
            }
            await delivered.append(index)
        }

        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let peer = RawPeer(clientTransport)
        try await peer.start()

        // First notification enters the handler and blocks on `gate`.
        try await peer.send(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"p","progress":0}}"#)
        #expect(await eventually { await gate.arrivals == 1 })

        // Enqueue 1050 more notifications (> 1024 queue capacity) while handler 0 is blocked.
        for i in 1...1050 {
            try await peer.send(
                #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"p","progress":\#(i)}}"#
            )
        }

        // Receive loop must stay responsive despite overflow; ping also proves all 1050
        // notifications have been read and routed through notificationQueue before opening `gate`.
        try await peer.sync("ping-overflow")

        await gate.open()
        #expect(await eventually { await delivered.entries.count == 1025 })

        // Send a post-overflow sentinel to prove no dropped notifications (1025...1050) arrive later.
        try await peer.send(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"p","progress":9999}}"#)
        #expect(await eventually { await delivered.entries.last == 9999 })

        #expect(await delivered.entries == Array(0...1024) + [9999])

        await peer.stop()
        await server.stop()
    }

    // MARK: - S2: Receive loop end teardown without stop()

    @Test("S2: Natural stream end without stop() fails pending requests, closes subscriptions, cancels handlers, and detaches task observer")
    func naturalStreamEndTearsDownWithoutStop() async throws {
        let manager = TaskManager()
        let server = Server(
            info: .init(name: "s2-eof", version: "1.0"),
            capabilities: .init(tools: .init(listChanged: true))
        )
        await server.setListenDrainTimeout(.seconds(30))
        await server.serveTasks(with: manager)

        let handlerEntered = Flag()
        let handlerCancelled = Flag()
        let (holdStream, holdSink) = AsyncStream<Void>.makeStream()
        defer { holdSink.finish() }

        await server.setHandler(for: ListTools.self) { _, _ in
            await handlerEntered.set()
            await withTaskCancellationHandler {
                for await _ in holdStream { break }
            } onCancel: {
                Task { await handlerCancelled.set() }
            }
            return .init(tools: [])
        }

        let transport = EndableTransport(mode: .shared)
        try await server.start(transport: transport)

        // Register a task observer, an outgoing request, an open listen stream, and an in-flight handler.
        await server.observeTasks(manager)
        #expect(await server.taskObserver != nil)

        let outgoingPing = try await server.send(Ping.request())
        try await transport.waitUntilSent(Ping.name)

        await transport.deliverFromServer(Self.listenRequest)
        #expect(await eventually { await server.openSubscriptionCount == 1 })
        #expect(await eventually { await transport.sentMethods.contains(SubscriptionsAcknowledgedNotification.name) })

        await transport.deliverFromServer(
            Data(
                #"{"jsonrpc":"2.0","id":"list-1","method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
                    .utf8))
        #expect(await eventually { await handlerEntered.isSet })

        // End stream naturally WITHOUT calling server.stop().
        await transport.finishStream()
        try await server.waitUntilFinished()

        // All connection resources must settle immediately without calling stop().
        let pingOutcome = await outcome(within: .seconds(30)) { _ = try await outgoingPing.value }
        #expect(pingOutcome.mcpError == .connectionClosed, "Got \(pingOutcome)")
        #expect(await eventually { await server.openSubscriptionCount == 0 })
        #expect(await eventually { await handlerCancelled.isSet })
        #expect(await server.taskObserver == nil)

        // Sending a new server-to-client request after EOF must not hang.
        await #expect(throws: MCPError.notConnected) {
            _ = try await server.send(Ping.request())
        }

        // Subsequent stop() remains idempotent and disconnects cleanly.
        await server.stop()
        #expect(await transport.disconnectCount == 1)
    }

    @Test("S2: Natural stream end clears an in-flight registering task observer without leaking it")
    func naturalStreamEndClearsRegisteringTaskObserver() async throws {
        let manager = TaskManager()
        let server = Server(info: .init(name: "s2-reg", version: "1.0"))
        await server.serveTasks(with: manager)
        let gate = ValidationGate()
        defer { Task { await gate.open() } }
        await server.setBeforeAddingTaskObserver { await gate.wait() }

        let transport = EndableTransport(mode: .shared)
        try await server.start(transport: transport)

        let registering = Task { await server.observeTasks(manager) }
        #expect(await eventually { await gate.arrivals == 1 })

        await transport.finishStream()
        try await server.waitUntilFinished()

        await gate.open()
        await registering.value
        #expect(await server.taskObserver == nil)

        await server.stop()
    }

    @Test("S2: Fatal stream error without stop() fails pending requests with that transport error")
    func fatalStreamErrorFailsPendingRequestsWithoutStop() async throws {
        let server = Server(info: .init(name: "s2-err", version: "1.0"))
        let transport = EndableTransport(mode: .shared)
        try await server.start(transport: transport)

        let outgoingPing = try await server.send(Ping.request())
        try await transport.waitUntilSent(Ping.name)

        await transport.finishStream(throwing: MCPError.transportError(Errno.connectionReset))

        let pingOutcome = await outcome(within: .seconds(30)) { _ = try await outgoingPing.value }
        guard case .transportError(let inner) = pingOutcome.mcpError else {
            Issue.record("Expected transportError(connectionReset), got \(pingOutcome)")
            await server.stop()
            return
        }
        #expect(inner as? Errno == .connectionReset)

        await server.stop()
    }

    @Test("S2: Receive-loop EOF cancels a blocked notification handler, drops queued notifications, and rejects post-EOF outbound calls")
    @available(*, deprecated, message: "Tests post-EOF rejection on deprecated listRoots API (SEP-2577)")
    func naturalStreamEndCancelsNotificationHandlerAndDropsQueuedNotifications() async throws {
        let server = Server(
            info: .init(name: "s2-notif-eof", version: "1.0"),
            capabilities: .init(tools: .init(listChanged: true)),
            configuration: .strict
        )

        let firstEntered = ValidationGate()
        defer { Task { await firstEntered.open() } }
        let firstCancelled = Flag()
        let secondRan = Flag()

        await server.addNotificationHandler(for: ProgressNotification.self) { message in
            let index = Int(message.params.progress)
            if index == 0 {
                await firstEntered.open()
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    await firstCancelled.set()
                    throw error
                }
            } else {
                await secondRan.set()
            }
        }

        let transport = EndableTransport(mode: .shared)
        try await server.start(transport: transport)

        // Complete initialize so strict mode accepts notifications and capabilities are active.
        await transport.deliverFromServer(
            Data(
                #"{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
                    .utf8))
        try await transport.waitUntilSentResponse(to: .string("init"))
        await transport.deliverFromServer(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))

        // First notification blocks inside the user handler.
        await transport.deliverFromServer(
            Data(
                #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"p","progress":0}}"#
                    .utf8))
        await firstEntered.wait()

        // Second notification buffers in notificationQueue behind the blocked handler.
        await transport.deliverFromServer(
            Data(
                #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"p","progress":1}}"#
                    .utf8))
        // Sync with ping so we know notification 1 has been enqueued before EOF.
        await transport.deliverFromServer(Data(#"{"jsonrpc":"2.0","id":"sync","method":"ping"}"#.utf8))
        try await transport.waitUntilSentResponse(to: .string("sync"))

        // End stream naturally WITHOUT calling stop().
        await transport.finishStream()
        try await server.waitUntilFinished()

        #expect(await eventually { await firstCancelled.isSet })
        #expect(await secondRan.isSet == false)

        // Post-EOF outbound paths must fail with notConnected rather than writing to the dead
        // transport or failing with capability errors.
        await #expect(throws: MCPError.notConnected) {
            try await server.notify(ToolListChangedNotification.message())
        }
        await #expect(throws: MCPError.notConnected) {
            _ = try await server.listRoots()
        }
        await #expect(throws: MCPError.notConnected) {
            _ = try await server.requestSampling(messages: [.user("hi")], maxTokens: 16)
        }
        await #expect(throws: MCPError.notConnected) {
            _ = try await server.requestElicitation(message: "hi")
        }
        let exampleURL = try #require(URL(string: "https://example.com"))
        await #expect(throws: MCPError.notConnected) {
            _ = try await server.requestElicitation(message: "hi", url: exampleURL, elicitationID: "e1")
        }

        await server.stop()
    }

    @Test("S2: Outbound send/notify/listChanged and queued unsent sends are rejected during cleanUpAfterLoopEnd observer removal")
    func loopEndObserverRemovalWindowRejectsConcurrentOutboundAndFailsQueuedUnsent() async throws {
        let manager = TaskManager()
        let server = Server(
            info: .init(name: "s2-ending-window", version: "1.0"),
            capabilities: .init(tools: .init(listChanged: true))
        )
        await server.serveTasks(with: manager)

        let transport = EndableTransport(mode: .shared)
        try await server.start(transport: transport)

        // Complete initialize so emitListChanged would send on a live handshake connection.
        await transport.deliverFromServer(
            Data(
                #"{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
                    .utf8))
        try await transport.waitUntilSentResponse(to: .string("init"))
        await transport.deliverFromServer(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        await transport.deliverFromServer(Data(#"{"jsonrpc":"2.0","id":"sync","method":"ping"}"#.utf8))
        try await transport.waitUntilSentResponse(to: .string("sync"))

        // Register a task observer so cleanUpAfterLoopEnd enters the observer-removal suspension.
        await server.observeTasks(manager)
        #expect(await server.taskObserver != nil)

        // Queue an outgoing request paused in `.unsent` before registration.
        let unsentGate = ValidationGate()
        defer { Task { await unsentGate.open() } }
        await server.setBeforeRegisteringOutgoingRequest {
            await unsentGate.wait()
        }
        let queuedPing = try await server.send(Ping.request())
        #expect(await eventually { await unsentGate.arrivals == 1 })
        #expect(await server.unsentRequestCount == 1)

        // Hold cleanUpAfterLoopEnd inside the observer-removal suspension before loopDidEnd.
        let removeEntered = ValidationGate()
        let removeRelease = ValidationGate()
        defer {
            Task {
                await removeEntered.open()
                await removeRelease.open()
            }
        }
        await server.setBeforeRemovingTaskObserver {
            await removeEntered.open()
            await removeRelease.wait()
        }

        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })

        let sentMethodsBeforeEOF = await transport.sentMethods
        await transport.finishStream()
        await removeEntered.wait()

        // cleanUpAfterLoopEnd is suspended before loopDidEnd, so loopOutcome is still nil.
        #expect(await server.isRunning == true)

        // 1. Releasing the queued `.unsent` request during observer removal must fail with
        //    connectionClosed (not CancellationError) and must not write to the dead transport.
        await unsentGate.open()
        let queuedOutcome = await outcome(within: .seconds(30)) {
            _ = try await queuedPing.value
        }
        #expect(queuedOutcome.mcpError == .connectionClosed, "Expected connectionClosed, got \(queuedOutcome)")
        #expect(await eventually { await server.inFlightSendCount == 0 })

        // 2. Concurrent outbound send, notify, emitListChanged, and observeTasks during the
        //    teardown window must fail/no-op without writing to the dead transport or hanging.
        await #expect(throws: MCPError.notConnected) {
            _ = try await server.send(Ping.request())
        }
        await #expect(throws: MCPError.notConnected) {
            try await server.notify(ToolListChangedNotification.message())
        }
        await server.emitListChanged(ToolListChangedNotification.message())
        await server.flushHandshakeListChanged()
        await server.observeTasks(manager)
        #expect(await server.taskObserver == nil)
        #expect(await transport.sentMethods == sentMethodsBeforeEOF)

        // 3. Releasing observer removal settles waitUntilFinished() cleanly.
        await removeRelease.open()
        let waitOutcome = await outcome(within: .seconds(30)) {
            try await waiting.value
        }
        guard case .returned = waitOutcome else {
            Issue.record("Expected waitUntilFinished() to return cleanly, got \(waitOutcome)")
            await server.stop()
            return
        }

        #expect(await server.isRunning == false)
        #expect(await server.taskObserver == nil)
        #expect(await server.trackedTaskCount() == 0)
        #expect(await transport.sentMethods == sentMethodsBeforeEOF)

        await server.stop()
        #expect(await transport.disconnectCount == 1)
    }

    @Test("S2: stop() and restart during cleanUpAfterLoopEnd observer removal does not clobber the restarted run")
    func stopAndRestartDuringLoopEndObserverRemovalIsGenerationSafe() async throws {
        let manager = TaskManager()
        let server = Server(info: .init(name: "s2-ending-restart", version: "1.0"))
        await server.serveTasks(with: manager)

        let transport1 = EndableTransport(mode: .shared)
        try await server.start(transport: transport1)
        await server.observeTasks(manager)
        #expect(await server.taskObserver != nil)

        let removeEntered = ValidationGate()
        let removeRelease = ValidationGate()
        defer {
            Task {
                await removeEntered.open()
                await removeRelease.open()
            }
        }
        await server.setBeforeRemovingTaskObserver {
            await removeEntered.open()
            await removeRelease.wait()
        }

        await transport1.finishStream()
        await removeEntered.wait()

        // Stop run 1 and immediately start run 2 while run 1's cleanUpAfterLoopEnd is still parked.
        let stopOutcome = await outcome(within: .seconds(30)) {
            await server.stop()
        }
        guard case .returned = stopOutcome else {
            Issue.record("Expected stop() to complete while prior cleanUpAfterLoopEnd is parked, got \(stopOutcome)")
            return
        }

        await server.setBeforeRemovingTaskObserver(nil)
        let transport2 = EndableTransport(mode: .shared)
        try await server.start(transport: transport2)

        // Outbound notifications on run 2 must succeed even before run 1's stale defer runs.
        try await server.notify(ProgressNotification.message(.init(progressToken: .string("p1"), progress: 1)))
        #expect(await transport2.sentMethods == [ProgressNotification.name])

        // Resume run 1's stale cleanUpAfterLoopEnd and wait until its defer has actually finished;
        // it must not disturb run 2.
        let cleanupsBefore = await server.completedLoopEndCleanups
        #expect(cleanupsBefore == 0)
        await removeRelease.open()
        #expect(await eventually { await server.completedLoopEndCleanups == cleanupsBefore + 1 })
        try await server.notify(ProgressNotification.message(.init(progressToken: .string("p2"), progress: 2)))
        #expect(await server.isRunning == true)
        #expect(await transport2.sentMethods == [ProgressNotification.name, ProgressNotification.name])

        await server.stop()
        #expect(await transport2.disconnectCount == 1)
    }

    @Test("S2: Early return from cleanUpAfterLoopEnd during stop() listen drain does not reopen activeConnection")
    func earlyReturnFromLoopEndDuringStopListenDrainDoesNotReopenActiveConnection() async throws {
        let manager = TaskManager()
        let server = Server(
            info: .init(name: "s2-stop-drain", version: "1.0"),
            capabilities: .init(tools: .init(listChanged: true))
        )
        await server.serveTasks(with: manager)
        await server.setListenDrainTimeout(.seconds(30))

        let transport = StalledListenSendTransport()
        try await server.start(transport: transport)

        // Queue an outgoing request paused in `.unsent` before opening the 2026-07-28 listen stream
        // (once a stateless request is served, new server-to-client requests are refused).
        let unsentGate = ValidationGate()
        let removeEntered = ValidationGate()
        let removeRelease = ValidationGate()
        defer {
            Task {
                await unsentGate.open()
                await removeEntered.open()
                await removeRelease.open()
                await transport.releaseStalledSends(throwing: MCPError.connectionClosed)
            }
        }
        await server.setBeforeRegisteringOutgoingRequest {
            await unsentGate.wait()
        }
        let queuedPing = try await server.send(Ping.request())
        #expect(await eventually { await unsentGate.arrivals == 1 })

        // Open a subscriptions/listen stream so stop() must pause in waitForListenDrain.
        await transport.deliver(String(decoding: Self.listenRequest, as: UTF8.self))
        #expect(await eventually { await server.openSubscriptionCount == 1 })
        #expect(await eventually {
            await transport.sentMessages.contains { $0.contains(SubscriptionsAcknowledgedNotification.name) }
        })

        // Register a task observer so cleanUpAfterLoopEnd suspends in removeObserver.
        await server.observeTasks(manager)
        #expect(await server.taskObserver != nil)

        await server.setBeforeRemovingTaskObserver {
            await removeEntered.open()
            await removeRelease.wait()
        }

        // Stall the closing listen response send, then end the receive loop with a fatal error.
        await transport.armStallNextSend(releaseOnDisconnect: false)
        await transport.finishStream(throwing: MCPError.transportError(Errno.connectionReset))
        await removeEntered.wait()
        #expect(await eventually { await transport.stalledSendCount == 1 })

        // Start stop() (plus a queued second stop() to observe entry into tearDownConnection)
        // so stop() sets isStopping = true and parks in waitForListenDrain.
        let stopping = Task { await server.stop() }
        let queuedStop = Task { await server.stop() }
        #expect(await eventually { await server.stopWaiterCount == 1 })
        #expect(await transport.disconnectCount == 0)

        // Resume cleanUpAfterLoopEnd so it takes its early return under isStopping and runs its defer
        // while stop() is still draining the stalled listen response.
        let cleanupsBefore = await server.completedLoopEndCleanups
        #expect(cleanupsBefore == 0)
        await removeRelease.open()
        #expect(await eventually { await server.completedLoopEndCleanups == cleanupsBefore + 1 })
        #expect(await transport.disconnectCount == 0)
        #expect(await server.stopWaiterCount == 1)

        // Outbound calls and queued unsent requests must remain rejected while stop() is still draining.
        let sentCountDuringDrain = await transport.sentMessages.count
        await #expect(throws: MCPError.notConnected) {
            _ = try await server.send(Ping.request())
        }
        await #expect(throws: MCPError.notConnected) {
            try await server.notify(ProgressNotification.message(.init(progressToken: .string("p"), progress: 1)))
        }

        await unsentGate.open()
        let queuedOutcome = await outcome(within: .seconds(30)) {
            _ = try await queuedPing.value
        }
        guard case .transportError(let inner) = queuedOutcome.mcpError else {
            Issue.record("Expected transportError(connectionReset), got \(queuedOutcome)")
            await transport.releaseStalledSends()
            await stopping.value
            await queuedStop.value
            return
        }
        #expect(inner as? Errno == .connectionReset)
        #expect(await eventually { await server.inFlightSendCount == 0 })
        #expect(await transport.sentMessages.count == sentCountDuringDrain)

        // Release the stalled listen response and confirm stop() finishes cleanly after delivering it.
        await transport.releaseStalledSends()
        await stopping.value
        await queuedStop.value
        #expect(await transport.disconnectCount == 1)
        #expect(await transport.sentMessages.contains { $0.contains(#""id":"listen-1""#) })
    }

    // MARK: - S3: 2025-11-25 serveTaskPayload withdrawn input request

    @Test("S3: 2025-11-25 serveTaskPayload cancels withdrawn input request and advances to next requestInput")
    func taskPayloadAdvancesAfterWithdrawnInputRequest() async throws {
        let manager = TaskManager(configuration: .init(pollInterval: .milliseconds(10)))
        let server = Server(info: .init(name: "s3-task", version: "1.0"), capabilities: .init(tools: .init()))
        await server.serveTasks(with: manager)

        let firstReceived = ValidationGate()
        defer { Task { await firstReceived.open() } }
        let firstCancelled = Flag()

        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [
                Tool(
                    name: "two-step",
                    description: nil,
                    inputSchema: .object(["type": .string("object")]),
                    execution: .init(taskSupport: .required)
                )
            ])
        }
        await server.setHandler(for: CallTool.self) { _, context in
            try await context.runAsTask { task in
                // Launch ask1 in a subtask, wait until the client has received it, then withdraw it
                // by cancelling the subtask without terminating the task itself.
                let ask1 = Task {
                    try await task.requestInput(["ask1": .elicitation(message: "First?")])
                }
                await firstReceived.wait()
                ask1.cancel()
                _ = try? await ask1.value

                // Immediately ask a second input request; serveTaskPayload must deliver it.
                let second = try await task.requestInput(["ask2": .elicitation(message: "Second?")])
                let answer = second["ask2"]?.elicitation?.content?["reply"]?.stringValue ?? "missing"
                return .init(content: [.text("got:\(answer)")])
            }
        }

        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)

        let client = Client(
            info: .init(name: "s3-client", version: "1.0"),
            capabilities: .init(elicitation: .init()),
            configuration: Client.Configuration(
                protocolMode: .handshake,
                tasks: .init(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported)
            )
        )
        await client.setElicitationHandler { params, _ in
            let message: String = switch params {
            case .form(let form): form.message
            case .url(let url): url.message
            case .unknown: ""
            }
            if message == "First?" {
                await firstReceived.open()
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    await firstCancelled.set()
                    throw error
                }
                return .init(action: .decline)
            }
            return .init(action: .accept, content: ["reply": .string("ok")])
        }
        try await client.connect(transport: clientTransport)
        _ = try await client.listTools()

        let result = try await client.callTool(name: "two-step")
        #expect(result.content == [.text("got:ok")])
        #expect(await eventually { await firstCancelled.isSet })

        await client.disconnect()
        await server.stop()
    }

    @Test("S3: Withdrawing one concurrent task input request does not cancel, discard, or re-send sibling input requests")
    func withdrawingOneConcurrentInputDoesNotCancelOrDiscardSibling() async throws {
        let manager = TaskManager(configuration: .init(pollInterval: .milliseconds(10)))
        let server = Server(info: .init(name: "s3-concurrent", version: "1.0"), capabilities: .init(tools: .init()))
        await server.serveTasks(with: manager)

        let withdrawAsk1Gate = ValidationGate()
        defer { Task { await withdrawAsk1Gate.open() } }

        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [
                Tool(
                    name: "withdraw-first",
                    description: nil,
                    inputSchema: .object(["type": .string("object")]),
                    execution: .init(taskSupport: .required)
                ),
                Tool(
                    name: "answer-first",
                    description: nil,
                    inputSchema: .object(["type": .string("object")]),
                    execution: .init(taskSupport: .required)
                ),
            ])
        }
        await server.setHandler(for: CallTool.self) { params, context in
            try await context.runAsTask { task in
                if params.name == "withdraw-first" {
                    let ask1 = Task {
                        try await task.requestInput(["ask1": .elicitation(message: "Ask 1")])
                    }
                    let ask2 = Task {
                        try await task.requestInput(["ask2": .elicitation(message: "Ask 2")])
                    }
                    await withdrawAsk1Gate.wait()
                    ask1.cancel()
                    _ = try? await ask1.value

                    let result2 = try await ask2.value
                    let reply = result2["ask2"]?.elicitation?.content?["reply"]?.stringValue ?? "missing"
                    return .init(content: [.text("got:\(reply)")])
                } else {
                    let ask3 = Task {
                        try await task.requestInput(["ask3": .elicitation(message: "Ask 3")])
                    }
                    let ask4 = Task {
                        try await task.requestInput(["ask4": .elicitation(message: "Ask 4")])
                    }
                    // Await ask4 FIRST while ask3 is still pending, then withdraw ask3.
                    let result4 = try await ask4.value
                    ask3.cancel()
                    _ = try? await ask3.value
                    let reply = result4["ask4"]?.elicitation?.content?["reply"]?.stringValue ?? "missing"
                    return .init(content: [.text("got:\(reply)")])
                }
            }
        }

        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let peer = RawPeer(clientTransport)
        try await peer.start()
        try await peer.initialize(capabilities: #"{"elicitation":{}}"#)

        // Phase 1: ask1 and ask2 claimed together; withdraw ask1 while ask2 is still in flight.
        try await peer.send(
            #"{"jsonrpc":"2.0","id":"call-1","method":"tools/call","params":{"name":"withdraw-first","arguments":{},"task":{}}}"#
        )
        let call1Reply = try #require(await peer.first { $0.objectValue?["id"] == "call-1" })
        let taskID1 = try #require(
            call1Reply.objectValue?["result"]?.objectValue?["task"]?.objectValue?["taskId"]?.stringValue)
        #expect(await eventually { (try? await manager.record(id: taskID1)?.inputRequests.count) == 2 })

        try await peer.send(
            #"{"jsonrpc":"2.0","id":"res-1","method":"tasks/result","params":{"taskId":"\#(taskID1)"}}"#)

        let req1 = try #require(
            await peer.first {
                $0.objectValue?["method"] == "elicitation/create"
                    && $0.objectValue?["params"]?.objectValue?["message"] == "Ask 1"
            })
        let req2 = try #require(
            await peer.first {
                $0.objectValue?["method"] == "elicitation/create"
                    && $0.objectValue?["params"]?.objectValue?["message"] == "Ask 2"
            })
        let req1ID = try #require(req1.objectValue?["id"])
        let req2ID = try #require(req2.objectValue?["id"])

        await withdrawAsk1Gate.open()
        let cancel1 = await peer.first {
            $0.objectValue?["method"] == "notifications/cancelled"
                && $0.objectValue?["params"]?.objectValue?["requestId"] == req1ID
        }
        #expect(cancel1 != nil)

        // Answer ask2; it must NOT have been cancelled or re-sent when ask1 was withdrawn.
        let reply2: Value = [
            "jsonrpc": "2.0", "id": req2ID,
            "result": ["action": "accept", "content": ["reply": "kept"]],
        ]
        try await peer.send(String(decoding: try JSONEncoder().encode(reply2), as: UTF8.self))

        let res1 = try #require(await peer.first { $0.objectValue?["id"] == "res-1" })
        #expect(res1.objectValue?["result"]?.objectValue?["content"] == [["type": "text", "text": "got:kept"]])

        let received1 = await peer.received
        let ask2Requests = received1.filter {
            $0.objectValue?["method"] == "elicitation/create"
                && $0.objectValue?["params"]?.objectValue?["message"] == "Ask 2"
        }
        #expect(ask2Requests.count == 1)
        let cancelledReq2 = received1.contains {
            $0.objectValue?["method"] == "notifications/cancelled"
                && $0.objectValue?["params"]?.objectValue?["requestId"] == req2ID
        }
        #expect(!cancelledReq2)

        // Phase 2: ask3 and ask4 claimed together; answer ask4 BEFORE withdrawing ask3.
        try await peer.send(
            #"{"jsonrpc":"2.0","id":"call-2","method":"tools/call","params":{"name":"answer-first","arguments":{},"task":{}}}"#
        )
        let call2Reply = try #require(await peer.first { $0.objectValue?["id"] == "call-2" })
        let taskID2 = try #require(
            call2Reply.objectValue?["result"]?.objectValue?["task"]?.objectValue?["taskId"]?.stringValue)
        #expect(await eventually { (try? await manager.record(id: taskID2)?.inputRequests.count) == 2 })

        try await peer.send(
            #"{"jsonrpc":"2.0","id":"res-2","method":"tasks/result","params":{"taskId":"\#(taskID2)"}}"#)

        let req3 = try #require(
            await peer.first {
                $0.objectValue?["method"] == "elicitation/create"
                    && $0.objectValue?["params"]?.objectValue?["message"] == "Ask 3"
            })
        let req4 = try #require(
            await peer.first {
                $0.objectValue?["method"] == "elicitation/create"
                    && $0.objectValue?["params"]?.objectValue?["message"] == "Ask 4"
            })
        let req3ID = try #require(req3.objectValue?["id"])
        let req4ID = try #require(req4.objectValue?["id"])

        let reply4: Value = [
            "jsonrpc": "2.0", "id": req4ID,
            "result": ["action": "accept", "content": ["reply": "early"]],
        ]
        try await peer.send(String(decoding: try JSONEncoder().encode(reply4), as: UTF8.self))

        let res2 = try #require(await peer.first { $0.objectValue?["id"] == "res-2" })
        #expect(res2.objectValue?["result"]?.objectValue?["content"] == [["type": "text", "text": "got:early"]])
        let cancel3 = await peer.first {
            $0.objectValue?["method"] == "notifications/cancelled"
                && $0.objectValue?["params"]?.objectValue?["requestId"] == req3ID
        }
        #expect(cancel3 != nil)

        let received2 = await peer.received
        let ask4Requests = received2.filter {
            $0.objectValue?["method"] == "elicitation/create"
                && $0.objectValue?["params"]?.objectValue?["message"] == "Ask 4"
        }
        #expect(ask4Requests.count == 1)

        await peer.stop()
        await server.stop()
    }

    // MARK: - S4: Server.stop() teardown ordering with stalled serveListen sends

    @Test("S4: Server.stop() does not deadlock when a subscriptions/listen send stalls on a dead peer")
    func stopDoesNotDeadlockWhenListenSendStalls() async throws {
        let server = Server(
            info: .init(name: "s4-stall", version: "1.0"),
            capabilities: .init(tools: .init(listChanged: true))
        )
        await server.setListenDrainTimeout(.milliseconds(200))
        let transport = StalledListenSendTransport()
        try await server.start(transport: transport)

        await transport.deliver(String(decoding: Self.listenRequest, as: UTF8.self))
        #expect(await eventually { await server.openSubscriptionCount == 1 })
        #expect(await eventually { await transport.sentMessages.contains { $0.contains(SubscriptionsAcknowledgedNotification.name) } })

        // Arm a stalled send that only unblocks when disconnect() is called, and wait
        // for the listen response to reach send() before starting the 200ms drain timer.
        await transport.armStallNextSend(releaseOnDisconnect: true)
        await server.closeSubscriptions()
        #expect(await eventually { await transport.stalledSendCount == 1 })

        let waiting = Task { try await server.waitUntilFinished() }
        #expect(await eventually { await server.completionWaiterCount == 1 })

        // stop() must bound its wait for the stalled listen result, cancel it, and disconnect.
        let stopOutcome = await outcome(within: .seconds(30)) {
            await server.stop()
        }
        guard case .returned = stopOutcome else {
            Issue.record("Expected server.stop() to finish without deadlocking, got \(stopOutcome)")
            await transport.releaseStalledSends(throwing: MCPError.connectionClosed)
            return
        }
        let waitOutcome = await outcome(within: .seconds(30)) {
            try await waiting.value
        }
        guard case .returned = waitOutcome else {
            Issue.record("Expected waitUntilFinished() to return after stop(), got \(waitOutcome)")
            return
        }
        #expect(await transport.stalledSendCount == 1)
        #expect(await transport.disconnectCount == 1)
        #expect(await server.openSubscriptionCount == 0)
        #expect(await server.listenRequestCount == 0)
    }

    @Test("S4: tearDownConnection clears listeners after listenDrainTimeout so restart reclaims subscription slots")
    func stopClearsListenersWhenStalledListenerNeverUnwindsBeforeRestart() async throws {
        let server = Server(
            info: .init(name: "s4-clear-listeners", version: "1.0"),
            capabilities: .init(tools: .init(listChanged: true)),
            configuration: .init(maximumSubscriptionStreams: 1)
        )
        await server.setListenDrainTimeout(.milliseconds(100))
        let transport1 = StalledListenSendTransport()
        try await server.start(transport: transport1)

        await transport1.deliver(String(decoding: Self.listenRequest, as: UTF8.self))
        #expect(await eventually { await server.openSubscriptionCount == 1 })
        #expect(
            await eventually {
                await transport1.sentMessages.contains { $0.contains(SubscriptionsAcknowledgedNotification.name) }
            }
        )

        // Stall the listener inside serveListen while sending a list_changed notification
        // (releaseOnDisconnect: false) so its defer { listeners[token] = nil } cannot run during stop().
        await transport1.armStallNextSend(releaseOnDisconnect: false)
        defer { Task { await transport1.releaseStalledSends(throwing: MCPError.connectionClosed) } }
        try await server.notify(ToolListChangedNotification.message())
        #expect(await eventually { await transport1.stalledSendCount == 1 })

        await server.stop()
        #expect(await server.openSubscriptionCount == 0)

        // Restarting with maximumSubscriptionStreams == 1 must immediately admit a fresh listener.
        let transport2 = StalledListenSendTransport()
        try await server.start(transport: transport2)
        await transport2.deliver(String(decoding: Self.listenRequest, as: UTF8.self))
        #expect(await eventually { await server.openSubscriptionCount == 1 })
        #expect(
            await eventually {
                await transport2.sentMessages.contains { $0.contains(SubscriptionsAcknowledgedNotification.name) }
            }
        )

        await transport1.releaseStalledSends(throwing: MCPError.connectionClosed)
        await server.stop()
    }

    @Test("S4: Server.stop() still waits for an in-flight listen response started by closeSubscriptions()")
    func stopWaitsForListenResponseAfterCloseSubscriptions() async throws {
        let server = Server(
            info: .init(name: "s4-race", version: "1.0"),
            capabilities: .init(tools: .init(listChanged: true))
        )
        await server.setListenDrainTimeout(.seconds(30))
        let transport = StalledListenSendTransport()
        try await server.start(transport: transport)

        await transport.deliver(String(decoding: Self.listenRequest, as: UTF8.self))
        #expect(await eventually { await server.openSubscriptionCount == 1 })
        #expect(await eventually { await transport.sentMessages.contains { $0.contains(SubscriptionsAcknowledgedNotification.name) } })

        // Hold the final listen response send, then call closeSubscriptions() BEFORE stop().
        // serveListen exits `listeners` while its response send is still in flight.
        await transport.armStallNextSend(releaseOnDisconnect: false)
        defer { Task { await transport.releaseStalledSends() } }
        await server.closeSubscriptions()
        #expect(await eventually { await transport.stalledSendCount == 1 })
        #expect(await server.openSubscriptionCount == 0)

        let stopping = Task { await server.stop() }
        let queuedStop = Task { await server.stop() }
        // A second stop() only queues once the first has entered tearDownConnection and is
        // parked waiting for the in-flight listen send rather than disconnecting immediately.
        #expect(await eventually { await server.stopWaiterCount == 1 })
        #expect(await transport.disconnectCount == 0)

        await transport.releaseStalledSends()
        await stopping.value
        await queuedStop.value
        #expect(await transport.disconnectCount == 1)
        #expect(await transport.sentMessages.contains { $0.contains(#""id":"listen-1""#) })
    }

    // MARK: - B2: Per-task TaskManager.persist queue & cancellation propagation

    @Test("B2: A slow TaskStore write for task A does not block writes for unrelated task B")
    func slowPersistOnTaskADoesNotBlockTaskB() async throws {
        let store = GatedTaskStore()
        let manager = TaskManager(store: store, configuration: .init(pollInterval: .milliseconds(10)))
        let context = Server.HandlerContext(
            requestID: 1, method: CallTool.name, protocolVersion: Version.v2026_07_28)

        let taskA = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let taskB = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))

        let gateA = ValidationGate()
        defer { Task { await gateA.open() } }
        await store.blockUpdates(for: taskA.id, on: gateA)

        // Start a blocked persist on taskA.
        let slowA = Task { await manager.setStatusMessage(taskA.id, "slow-a") }
        #expect(await eventually { await gateA.arrivals == 1 })

        // Task B writes must complete immediately while task A's persist is still blocked on gateA.
        let taskBOutcome = await outcome(within: .seconds(30)) {
            await manager.setStatusMessage(taskB.id, "fast-b")
            try await manager.complete(id: taskB.id, with: .init(content: [.text("b-done")]))
        }
        guard case .returned = taskBOutcome else {
            Issue.record("Expected task B persist to complete without waiting for task A, got \(taskBOutcome)")
            return
        }

        let storedB = try #require(try await store.record(id: taskB.id))
        #expect(storedB.status == .completed)
        #expect(storedB.statusMessage == "fast-b")
        // Verify task A was genuinely still blocked while B finished.
        #expect(try await store.record(id: taskA.id)?.statusMessage == nil)

        await gateA.open()
        await slowA.value
        #expect(try await store.record(id: taskA.id)?.statusMessage == "slow-a")
    }

    @Test("B2: TaskManager.listPage and requestInput respect Task cancellation")
    func listPageAndRequestInputRespectCancellation() async throws {
        let store = GatedTaskStore()
        let manager = TaskManager(store: store, configuration: .init(pollInterval: .milliseconds(10)))
        let context = Server.HandlerContext(
            requestID: 1, method: CallTool.name, protocolVersion: Version.v2025_11_25)

        // 1. listPage stops paginating when cancelled.
        for i in 0..<5 {
            let expired = TaskRecord(
                id: "expired-\(i)",
                owner: nil,
                protocolVersion: Version.v2025_11_25,
                method: CallTool.name,
                createdAt: Date(timeIntervalSinceNow: -120),
                timeToLive: .seconds(1),
                pollInterval: nil,
                status: .working
            )
            try await store.insert(expired)
        }

        let listGate = ValidationGate()
        defer { Task { await listGate.open() } }
        await store.setOnListPageCall { callNumber in
            if callNumber == 1 {
                await listGate.wait()
            }
        }

        let listing = Task {
            try await manager.listPage(context: context, generation: .v1, cursor: nil, limit: 1)
        }
        #expect(await eventually { await listGate.arrivals == 1 })
        listing.cancel()
        await listGate.open()

        await #expect(throws: CancellationError.self) {
            _ = try await listing.value
        }
        #expect(await store.listPageCalls == 1)

        // 2. requestInput cancels an in-flight cancellable store.update cleanly without hanging.
        await store.setOnListPageCall(nil)
        let record = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2025_11_25,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let enteredUpdate = ValidationGate()
        await store.suspendUpdatesUntilCancelled(for: record.id, entered: enteredUpdate)

        let requesting = Task {
            try await manager.requestInput(record.id, ["ask": .elicitation(message: "Wait?")])
        }
        await enteredUpdate.wait()
        requesting.cancel()

        let requestOutcome = await outcome(within: .seconds(30)) {
            _ = try await requesting.value
        }
        guard case .threw(let error) = requestOutcome else {
            Issue.record("Expected CancellationError from cancelled requestInput, got \(requestOutcome)")
            return
        }
        #expect(error is CancellationError)
        let after = try #require(try await manager.record(id: record.id))
        #expect(after.inputRequests.isEmpty)
        #expect(after.status == .working)
    }

    @Test("B2: Concurrent persists for the same task serialize in strict FIFO order without clearing a queued sentinel")
    func concurrentPersistsForSameTaskExecuteInFIFOOrder() async throws {
        let store = GatedTaskStore()
        let manager = TaskManager(store: store, configuration: .init(pollInterval: .milliseconds(10)))
        let context = Server.HandlerContext(
            requestID: 1, method: CallTool.name, protocolVersion: Version.v2026_07_28)

        let taskA = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))

        let gate1 = ValidationGate()
        let gate2 = ValidationGate()
        defer {
            Task {
                await gate1.open()
                await gate2.open()
            }
        }
        await store.blockUpdate(forStatusMessage: "first", on: gate1)
        await store.blockUpdate(forStatusMessage: "second", on: gate2)

        // Start write1 and wait until it is actively inside store.update.
        let write1 = Task { await manager.setStatusMessage(taskA.id, "first") }
        #expect(await eventually { await gate1.arrivals == 1 })

        // Queue write2 and write3 behind write1 on the same task ID.
        let write2 = Task { await manager.setStatusMessage(taskA.id, "second") }
        #expect(await eventually { (try? await manager.record(id: taskA.id)?.statusMessage) == "second" })
        let write3 = Task { await manager.setStatusMessage(taskA.id, "third") }
        #expect(await eventually { (try? await manager.record(id: taskA.id)?.statusMessage) == "third" })

        // Neither write2 nor write3 may enter store.update while write1 is still blocked.
        #expect(await store.updateCallCount(for: taskA.id) == 1)
        #expect(await store.recordedUpdateMessages(for: taskA.id) == ["first"])

        // Release write1; write1's clearPersistSentinel must leave write2/write3's chain intact.
        await gate1.open()
        await write1.value
        #expect(await eventually { await gate2.arrivals == 1 })
        // write3 must still wait behind write2.
        #expect(await store.updateCallCount(for: taskA.id) == 2)
        #expect(await store.recordedUpdateMessages(for: taskA.id) == ["first", "second"])

        // Release write2 so write2 and write3 complete in strict FIFO order.
        await gate2.open()
        await write2.value
        await write3.value

        #expect(await store.recordedUpdateMessages(for: taskA.id) == ["first", "second", "third"])
        #expect(try await store.record(id: taskA.id)?.statusMessage == "third")
    }

    @Test("B2: Cancelling requestInput while queued behind an earlier persist skips store.update")
    func cancellingQueuedRequestInputSkipsStoreUpdate() async throws {
        let store = GatedTaskStore()
        let manager = TaskManager(store: store, configuration: .init(pollInterval: .milliseconds(10)))
        let context = Server.HandlerContext(
            requestID: 1, method: CallTool.name, protocolVersion: Version.v2025_11_25)

        let record = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2025_11_25,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))

        let gate1 = ValidationGate()
        defer { Task { await gate1.open() } }
        await store.blockUpdate(forStatusMessage: "blocking", on: gate1)

        // Start an earlier persist on the same task and block it in store.update.
        let blockingWrite = Task { await manager.setStatusMessage(record.id, "blocking") }
        #expect(await eventually { await gate1.arrivals == 1 })

        // Queue requestInput behind the blocked persist, wait until it is queued, then cancel it.
        let queuedInput = Task {
            try await manager.requestInput(record.id, ["ask": .elicitation(message: "Queued?")])
        }
        #expect(await eventually { (try? await manager.record(id: record.id)?.inputRequests["ask"]) != nil })

        queuedInput.cancel()
        await gate1.open()
        await blockingWrite.value

        let inputOutcome = await outcome(within: .seconds(30)) {
            _ = try await queuedInput.value
        }
        guard case .threw(let error) = inputOutcome else {
            Issue.record("Expected CancellationError from cancelled queued requestInput, got \(inputOutcome)")
            return
        }
        #expect(error is CancellationError)

        // store.update was only called once (for the earlier status message), never for the cancelled requestInput.
        #expect(await store.updateCallCount(for: record.id) == 1)
        let after = try #require(try await manager.record(id: record.id))
        #expect(after.inputRequests.isEmpty)
        #expect(after.status == .working)
        #expect(try await store.record(id: record.id)?.statusMessage == "blocking")
    }

    // MARK: - B5 (S6): SkillPackage skips hidden directories without descending

    @Test("B5: SkillPackage skips .git and hidden directory trees without traversing them")
    func skillPackageSkipsHiddenDirectoriesWithoutDescending() async throws {
        let (readKeys, visitedCount, packageKeys, missingThrewValidationError, missingSucceeded) =
            try await offThreadPool { () -> ([String], Int, [String], Bool, Bool) in
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("skill-b5-\(UUID().uuidString)")
                let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-b5-\(UUID().uuidString)")
                let manager = FileManager.default
                let skill = root.appendingPathComponent("my-skill")
                let gitDir = skill.appendingPathComponent(".git")
                let lockedHiddenDir = skill.appendingPathComponent(".locked-hidden")
                defer {
                    // Restore permissions before cleanup so removeItem succeeds.
                    try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedHiddenDir.path)
                    try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: gitDir.path)
                    try? manager.removeItem(at: root)
                    try? manager.removeItem(at: outside)
                }

                try manager.createDirectory(at: skill.appendingPathComponent("docs/.nested-hidden"), withIntermediateDirectories: true)
                try manager.createDirectory(at: gitDir.appendingPathComponent("objects/aa"), withIntermediateDirectories: true)
                try manager.createDirectory(at: lockedHiddenDir, withIntermediateDirectories: true)
                try manager.createDirectory(at: outside, withIntermediateDirectories: true)

                let manifest = Data("---\nname: my-skill\ndescription: Test skill\n---\n\n# my-skill\n".utf8)
                try manifest.write(to: skill.appendingPathComponent("SKILL.md"))
                try Data("ds".utf8).write(to: skill.appendingPathComponent(".DS_Store"))
                try Data("guide".utf8).write(to: skill.appendingPathComponent("docs/guide.md"))
                try Data("hidden".utf8).write(to: skill.appendingPathComponent("docs/.nested-hidden/secret.md"))
                try Data("ref: refs/heads/main\n".utf8).write(to: gitDir.appendingPathComponent("HEAD"))
                try Data("secret".utf8).write(to: lockedHiddenDir.appendingPathComponent("secret.txt"))
                try Data("outside".utf8).write(to: outside.appendingPathComponent("secret.txt"))

                // Populate .git/objects/aa with > Skill.maximumResourceCount files so any eager traversal
                // fails the `visitedCount < 20` bound, and chmod 000 on .locked-hidden to verify an
                // unreadable hidden directory does not interfere with enumeration on non-root systems.
                for i in 0..<600 {
                    try Data("obj-\(i)".utf8).write(to: gitDir.appendingPathComponent("objects/aa/obj-\(i)"))
                }
                try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: lockedHiddenDir.path)

                try manager.createSymbolicLink(
                    atPath: skill.appendingPathComponent("good-link.md").path,
                    withDestinationPath: "docs/guide.md"
                )
                try manager.createSymbolicLink(
                    atPath: skill.appendingPathComponent("bad-link").path,
                    withDestinationPath: ".git/HEAD"
                )
                try manager.createSymbolicLink(
                    atPath: skill.appendingPathComponent("escape.txt").path,
                    withDestinationPath: outside.appendingPathComponent("secret.txt").path
                )

                var visited = 0
                let read = try SkillPackage.readFiles(
                    in: skill, path: "my-skill", enforcesLimits: true, visitedCount: &visited)
                let package = try SkillPackage(path: "my-skill", directory: skill)

                // Non-existent root must still throw an OS/Cocoa error rather than ValidationError("no SKILL.md").
                let missing = root.appendingPathComponent("does-not-exist")
                var threwValidationError = false
                var succeeded = false
                do {
                    _ = try SkillPackage(path: "my-skill", directory: missing)
                    succeeded = true
                } catch is SkillPackage.ValidationError {
                    threwValidationError = true
                } catch {
                    // Expected filesystem error.
                }
                return (read.keys.sorted(), visited, package.files.keys.sorted(), threwValidationError, succeeded)
            }

        #expect(readKeys == ["SKILL.md", "docs/guide.md", "good-link.md"])
        #expect(visitedCount > 0)
        #expect(visitedCount < 20, "Expected enumerator.skipDescendants() to avoid traversing 600 hidden files, visited \(visitedCount)")
        #expect(packageKeys == ["SKILL.md", "docs/guide.md", "good-link.md"])
        #expect(!missingSucceeded, "Expected error for missing skill directory")
        #expect(!missingThrewValidationError, "Expected filesystem error for missing directory, got ValidationError")
    }
}
