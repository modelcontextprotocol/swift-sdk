import Testing

@testable import MCP

@Suite("Task observer lifecycle", .timeLimit(.minutes(1)))
struct TaskObserverLifecycleTests {
    private func makeServer(manager: TaskManager) async -> Server {
        let server = Server(info: .init(name: "tasks", version: "1"), capabilities: .init())
        await server.serveTasks(with: manager)
        return server
    }

    @Test("Cancelling one registration keeps the shared observer for other requests")
    func cancellationKeepsObserver() async throws {
        let manager = TaskManager()
        let server = await makeServer(manager: manager)
        let gate = ValidationGate()
        defer { Task { await gate.open() } }
        await server.setBeforeAddingTaskObserver { await gate.wait() }
        try await server.start(transport: MockTransport())

        let first = Task { await server.observeTasks(manager) }
        #expect(await eventually { await gate.arrivals == 1 })
        let second = Task { await server.observeTasks(manager) }
        first.cancel()
        await gate.open()
        await first.value
        await second.value

        #expect(await server.taskObserver != nil)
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
        await server.observeTasks(newManager)
        let current = try #require(await server.taskObserver)

        await gate.open()
        await old.value
        #expect(await server.taskObserver == current)
        await server.observeTasks(oldManager)
        #expect(await server.taskObserver == current)
        await server.stop()
    }
}
