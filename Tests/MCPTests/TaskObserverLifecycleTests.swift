import Testing

@testable import MCP

private actor TaskObserverGate {
    private(set) var waiting = false
    private var waiter: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            waiting = true
            waiter = continuation
        }
    }

    func open() {
        waiter?.resume()
        waiter = nil
    }
}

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
        let gate = TaskObserverGate()
        await server.setBeforeAddingTaskObserver { await gate.pause() }
        try await server.start(transport: MockTransport())

        let first = Task { await server.observeTasks(manager) }
        #expect(await eventually { await gate.waiting })
        let second = Task { await server.observeTasks(manager) }
        await second.value
        first.cancel()
        await gate.open()
        await first.value

        #expect(await server.taskObserver != nil)
        await server.stop()
        #expect(await server.taskObserver == nil)
    }

    @Test("A stopped registration cannot block an observer on the next connection")
    func restartRegistersObserver() async throws {
        let manager = TaskManager()
        let server = await makeServer(manager: manager)
        let gate = TaskObserverGate()
        await server.setBeforeAddingTaskObserver { await gate.pause() }
        try await server.start(transport: MockTransport())

        let old = Task { await server.observeTasks(manager) }
        #expect(await eventually { await gate.waiting })
        await server.stop()
        await server.setBeforeAddingTaskObserver(nil)
        try await server.start(transport: MockTransport())

        await server.observeTasks(manager)
        #expect(await server.taskObserver != nil)
        await gate.open()
        await old.value
        #expect(await server.taskObserver != nil)
        await server.stop()
        #expect(await server.taskObserver == nil)
    }
}
