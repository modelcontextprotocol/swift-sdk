#if HTTPClient
import Synchronization

/// Runs async operations one at a time, in arrival order.
///
/// A `Mutex` can't be held across `await`, so the gate holds its lock only to
/// change its state; the operation runs outside it. A waiting task that is
/// cancelled stops waiting and throws `CancellationError`, unless it waits
/// with `ignoringCancellation`.
///
/// Call `run(ignoringCancellation:_:)` from a nonisolated context: its
/// operation is not `Sendable`, so an actor-isolated caller can't pass one.
final class AsyncGate: Sendable {
    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var isBusy = false
        var nextWaiterID: UInt64 = 0
        var waiters: [Waiter] = []
    }

    private let state = Mutex(State())

    /// The number of tasks waiting for the gate.
    var waiterCount: Int { state.withLock { $0.waiters.count } }

    /// The total number of tasks that have queued behind a busy gate.
    var totalWaiters: UInt64 { state.withLock { $0.nextWaiterID } }

    /// Runs `body` once every earlier caller has finished.
    ///
    /// - Parameters:
    ///   - ignoringCancellation: Whether to keep waiting when the task is
    ///     cancelled. Use it for short operations that must not be skipped,
    ///     such as saving a token the authorization server has already issued.
    ///     The body itself still sees the cancellation.
    ///   - body: The operation to run while holding the gate.
    /// - Returns: The value `body` returns.
    /// - Throws: `CancellationError` when the task is cancelled while it
    ///   waits (unless `ignoringCancellation`), or the error of `body`.
    func run<T>(ignoringCancellation: Bool = false, _ body: () async throws -> T) async throws -> T {
        if ignoringCancellation {
            try await acquireIgnoringCancellation()
        } else {
            try await acquire()
        }
        defer { release() }
        return try await body()
    }

    /// Takes the gate when it is free, or returns an ID to wait under.
    private func enter() -> UInt64? {
        state.withLock { state in
            guard state.isBusy else {
                state.isBusy = true
                return nil
            }
            state.nextWaiterID += 1
            return state.nextWaiterID
        }
    }

    private func acquire() async throws {
        guard let id = enter() else { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let resumeNow: Result<Void, any Error>? = state.withLock { state in
                    // Checked under the lock: a cancellation either finds
                    // this waiter or is seen here.
                    if Task.isCancelled { return .failure(CancellationError()) }
                    guard state.isBusy else {
                        state.isBusy = true
                        return .success(())
                    }
                    state.waiters.append(Waiter(id: id, continuation: continuation))
                    return nil
                }
                if let resumeNow { continuation.resume(with: resumeNow) }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, any Error>? = state.withLock { state in
                guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return state.waiters.remove(at: index).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    /// Waits without a cancellation handler, so only `release()` resumes
    /// the waiter, and never with an error.
    private func acquireIgnoringCancellation() async throws {
        guard let id = enter() else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let isFree: Bool = state.withLock { state in
                guard state.isBusy else {
                    state.isBusy = true
                    return true
                }
                state.waiters.append(Waiter(id: id, continuation: continuation))
                return false
            }
            if isFree { continuation.resume() }
        }
    }

    private func release() {
        let next: CheckedContinuation<Void, any Error>? = state.withLock { state in
            if state.waiters.isEmpty {
                state.isBusy = false
                return nil
            }
            return state.waiters.removeFirst().continuation
        }
        next?.resume()
    }
}
#endif
