import Foundation
import Testing

@Suite("offThreadPool", .timeLimit(.minutes(2)))
struct OffThreadPoolTests {
    /// Work items that block until all of them have started, or a deadline.
    private final class Rendezvous: @unchecked Sendable {
        private let condition = NSCondition()
        private var started = 0
        private var released = false
        let count: Int

        init(count: Int) { self.count = count }

        /// Blocks the calling thread until every item has started and
        /// ``release()`` was called, or `deadline`; whether every item started.
        func arrive(deadline: Date) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            started += 1
            condition.broadcast()
            while !released, condition.wait(until: deadline) {}
            return started == count
        }

        var startedCount: Int {
            condition.lock()
            defer { condition.unlock() }
            return started
        }

        func release() {
            condition.lock()
            released = true
            condition.broadcast()
            condition.unlock()
        }
    }

    @Test("Many blocked work items run at once while async code keeps running")
    func blockedWorkRunsAtOnce() async throws {
        let rendezvous = Rendezvous(count: 24)
        let deadline = Date().addingTimeInterval(45)
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<rendezvous.count {
                group.addTask { try await offThreadPool { rendezvous.arrive(deadline: deadline) } }
            }
            // Async code on the pool: it runs only while the blocked work
            // leaves the pool's threads free.
            let waitLimit = ContinuousClock.now + .seconds(30)
            while rendezvous.startedCount < rendezvous.count, ContinuousClock.now < waitLimit {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(rendezvous.startedCount == rendezvous.count)
            rendezvous.release()
            for try await allStarted in group { #expect(allStarted) }
        }
    }
}
