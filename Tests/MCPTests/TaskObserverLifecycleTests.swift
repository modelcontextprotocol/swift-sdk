import Foundation
import Testing

@testable import MCP

private actor ObserverProbe {
    private(set) var registrationCancelled: Bool?
    private(set) var secondCompleted = false
    private(set) var eventCount = 0

    func recordCancellation(_ cancelled: Bool) { registrationCancelled = cancelled }
    func markSecondCompleted() { secondCompleted = true }
    func recordEvent() { eventCount += 1 }
}

@Suite("Task observer lifecycle", .timeLimit(.minutes(2)))
struct TaskObserverLifecycleTests {
    private func makeServer(manager: TaskManager) async -> Server {
        let server = Server(info: .init(name: "tasks", version: "1"), capabilities: .init())
        await server.serveTasks(with: manager)
        return server
    }

    @Test("Cancelling one registration keeps the shared observer and concurrent callers wait")
    func cancellationKeepsObserver() async throws {
        let manager = TaskManager()
        let server = await makeServer(manager: manager)
        let gate = ValidationGate()
        let probe = ObserverProbe()
        defer { Task { await gate.open() } }
        await server.setBeforeAddingTaskObserver {
            await gate.wait()
            await probe.recordCancellation(Task.isCancelled)
        }
        try await server.start(transport: MockTransport())

        let first = Task { await server.observeTasks(manager) }
        #expect(await eventually { await gate.arrivals == 1 })
        let second = Task { () -> Int? in
            await server.observeTasks(manager)
            await probe.markSecondCompleted()
            return await server.taskObserver
        }
        #expect(await eventually { await server.taskObserverWaiters == 1 })
        first.cancel()
        #expect(await probe.secondCompleted == false)
        #expect(await server.taskObserver == nil)

        await gate.open()
        await first.value
        let secondToken = await second.value

        #expect(await probe.registrationCancelled == false)
        let active = try #require(await server.taskObserver)
        #expect(secondToken == active)
        await server.stop()
        #expect(await server.taskObserver == nil)
    }

    @Test("A stopped registration cannot block an observer on the next connection")
    func restartRegistersObserver() async throws {
        let manager = TaskManager()
        let server = await makeServer(manager: manager)
        let gate = ValidationGate()
        defer { Task { await gate.open() } }
        await server.setBeforeAddingTaskObserver { await gate.wait() }
        try await server.start(transport: MockTransport())

        let old = Task { await server.observeTasks(manager) }
        #expect(await eventually { await gate.arrivals == 1 })
        await server.stop()
        await server.setBeforeAddingTaskObserver(nil)
        try await server.start(transport: MockTransport())

        await server.observeTasks(manager)
        let current = try #require(await server.taskObserver)
        await gate.open()
        await old.value
        #expect(await server.taskObserver == current)
        await server.stop()
        #expect(await server.taskObserver == nil)
    }

    @Test("An old task manager cannot register on a restarted connection")
    func changedManagerDoesNotRegister() async throws {
        let oldManager = TaskManager()
        let server = await makeServer(manager: oldManager)
        let gate = ValidationGate()
        defer { Task { await gate.open() } }
        await server.setBeforeAddingTaskObserver { await gate.wait() }
        try await server.start(transport: MockTransport())

        let old = Task { await server.observeTasks(oldManager) }
        #expect(await eventually { await gate.arrivals == 1 })
        await server.stop()

        let newManager = TaskManager()
        let reserved = await newManager.addObserver { _ in }
        defer { Task { await newManager.removeObserver(reserved) } }
        await server.serveTasks(with: newManager)
        await server.setBeforeAddingTaskObserver(nil)
        try await server.start(transport: MockTransport())

        await server.observeTasks(oldManager)
        #expect(await server.taskObserver == nil)
        await server.observeTasks(newManager)
        let current = try #require(await server.taskObserver)

        await gate.open()
        await old.value
        #expect(await server.taskObserver == current)
        await server.stop()
    }

    @Test("Teardown removes the task observer from the manager that minted it after a post-EOF swap")
    func tearDownRemovesFromOriginalManagerAfterSwap() async throws {
        let oldManager = TaskManager()
        let server = await makeServer(manager: oldManager)
        let transport = MockTransport()
        try await server.start(transport: transport)

        await server.observeTasks(oldManager)
        let oldToken = try #require(await server.taskObserver)

        // End the transport without calling stop() so the server becomes non-running
        // while the previous connection's observer token is still registered.
        await transport.disconnect()
        try await server.waitUntilFinished()

        let newManager = TaskManager()
        let probe = ObserverProbe()
        let externalToken = await newManager.addObserver { _ in await probe.recordEvent() }
        defer { Task { await newManager.removeObserver(externalToken) } }
        #expect(externalToken == oldToken)

        await server.serveTasks(with: newManager)
        await server.stop()
        #expect(await server.taskObserver == nil)

        let context = Server.HandlerContext(requestID: 1, method: "tools/call", protocolVersion: "2026-07-28")
        let record = try #require(
            await newManager.create(
                context: context, method: "tools/call", protocolVersion: "2026-07-28",
                requestedTTL: nil, ttl: nil, pollInterval: nil))
        _ = try await newManager.cancel(id: record.id)
        #expect(await eventually { await probe.eventCount >= 1 })
    }

    @Test("Listening for only invisible task IDs omits taskIDs and does not observe tasks")
    func invisibleTaskIDsDoNotObserveTasks() async throws {
        let manager = TaskManager()
        let server = await makeServer(manager: manager)
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let listen = Data(
            #"{"jsonrpc":"2.0","id":1,"method":"subscriptions/listen","params":{"notifications":{"taskIDs":["missing-task"]},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{"extensions":{"io.modelcontextprotocol/tasks":{}}}}}}"#
                .utf8)
        await transport.queue(data: listen)
        #expect(
            await eventually {
                await transport.sentMessages.contains { $0.contains(SubscriptionsAcknowledgedNotification.name) }
            })

        let ackData = try #require(
            await transport.sentData.first {
                String(decoding: $0, as: UTF8.self).contains(SubscriptionsAcknowledgedNotification.name)
            })
        let ack = try JSONDecoder().decode(Value.self, from: ackData)
        let notifications = ack.objectValue?["params"]?.objectValue?["notifications"]?.objectValue
        #expect(notifications?["taskIDs"] == nil)
        #expect(await server.taskObserver == nil)
    }

    @Test("A superseded same-generation registration cannot overwrite or poison observation after manager swap")
    func sameGenerationManagerSwapBackPreservesObservation() async throws {
        let managerA = TaskManager()
        let managerB = TaskManager()
        let server = await makeServer(manager: managerA)
        let gateA = ValidationGate()
        defer { Task { await gateA.open() } }
        await server.setBeforeAddingTaskObserver { await gateA.wait() }
        let transport = MockTransport()
        try await server.start(transport: transport)

        let reg1 = Task { await server.observeTasks(managerA) }
        #expect(await eventually { await gateA.arrivals == 1 })

        // End the transport without stop() so connectionGeneration stays unchanged while !isRunning.
        await transport.disconnect()
        try await server.waitUntilFinished()

        let reservedB = await managerB.addObserver { _ in }
        defer { Task { await managerB.removeObserver(reservedB) } }
        await server.serveTasks(with: managerB)
        await server.setBeforeAddingTaskObserver(nil)
        await server.observeTasks(managerB)
        let tokenB = try #require(await server.taskObserver)
        #expect(tokenB != reservedB)

        // Swap back to managerA and let the superseded reg1 finish: it must not overwrite tokenB.
        await server.serveTasks(with: managerA)
        await gateA.open()
        await reg1.value
        #expect(await server.taskObserver == tokenB)

        // Now observing managerA detaches tokenB from managerB and registers a fresh observer on managerA.
        await server.observeTasks(managerA)
        let tokenA = try #require(await server.taskObserver)
        #expect(tokenA != tokenB)

        await server.stop()
        #expect(await server.taskObserver == nil)
    }

    @Test("A cancelled 2025-11-25 task from a stopped run does not leak status notifications to the next run")
    func cancelledV1TaskDoesNotLeakAcrossRestart() async throws {
        let gate = ValidationGate()
        let probe = ObserverProbe()
        defer { Task { await gate.open() } }
        let manager = TaskManager(
            configuration: .init(sendsStatusNotifications: true),
            principal: PrincipalResolver { _ in
                await gate.wait()
                return "alice"
            })
        let server = Server(info: .init(name: "tasks", version: "1"), capabilities: .init(tools: .init()))
        await server.serveTasks(with: manager)
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [
                Tool(
                    name: "slow", description: nil, inputSchema: .object(["type": .string("object")]),
                    execution: .init(taskSupport: .optional))
            ])
        }
        await server.setHandler(for: CallTool.self) { _, context in
            let result = try await context.runAsTask { _ in .init(content: [.text("done")]) }
            await probe.markSecondCompleted()
            return result
        }

        let initRequest = Data(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
                .utf8)
        let initialized = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
        let call = Data(
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"slow","arguments":{},"task":{}}}"#.utf8)

        let transport1 = MockTransport()
        try await server.start(transport: transport1)
        await transport1.queue(data: initRequest)
        #expect(await eventually { await transport1.sentMessages.contains { $0.contains("\"id\":1") } })
        await transport1.queue(data: initialized)
        await transport1.queue(data: call)
        #expect(await eventually { await gate.arrivals == 1 })

        await server.stop()

        let transport2 = MockTransport()
        try await server.start(transport: transport2)
        defer { Task { await server.stop() } }
        await transport2.queue(data: initRequest)
        await transport2.queue(data: initialized)
        #expect(await eventually { await transport2.sentMessages.contains { $0.contains("\"id\":1") } })

        await gate.open()
        #expect(await eventually { await probe.secondCompleted })
        await transport2.queue(data: Data(#"{"jsonrpc":"2.0","id":9,"method":"ping"}"#.utf8))
        #expect(await eventually { await transport2.sentMessages.contains { $0.contains("\"id\":9") } })

        #expect(await server.trackedTaskCount() == 0)
        #expect(await server.taskObserver == nil)
        #expect(!(await transport2.sentMessages.contains { $0.contains(TaskStatusNotification.name) }))
    }
}
