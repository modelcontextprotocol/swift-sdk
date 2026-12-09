import Foundation

/// Thread-blocking gate used exclusively on dedicated OS worker threads (never
/// on Swift cooperative threads) to hold a worker busy while tests inspect and
/// cancel queued jobs deterministically.
///
/// `@unchecked Sendable`: `NSCondition` is an `NSObject` (not `Sendable` on
/// Linux); all mutable state (`startedCount` and `released`) is read and
/// written exclusively while holding `condition`'s lock.
final class WorkerGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var startedCount = 0
    private var released = false

    var didStart: Bool {
        startedWorkerCount > 0
    }

    var startedWorkerCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return startedCount
    }

    func markStartedAndWait() {
        condition.lock()
        startedCount += 1
        condition.broadcast()
        while !released {
            condition.wait()
        }
        condition.unlock()
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}
