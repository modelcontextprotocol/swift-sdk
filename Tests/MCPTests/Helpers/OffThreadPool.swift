import Foundation

/// Runs `work` on a thread of its own instead of Swift's cooperative pool.
///
/// Use it for test code that blocks a thread or computes for a long time, such
/// as a blocking `read()` on a pipe or megabytes fed to a parser byte by byte.
/// On the pool such work holds one of its few threads (as few as one on a slow
/// simulator), and every other test running in parallel waits for it. Running
/// the tests with `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`, which gives the pool
/// a single thread, shows any test that still blocks it: that test never ends.
///
/// A Dispatch queue is no way around the pool on Linux: there the pool runs on
/// libdispatch's global queues, so a `read()` blocked on `DispatchQueue.global()`
/// holds one of the pool's threads all the same, and on two CPUs a few of them
/// stopped every test in the process until the reads returned.
func offThreadPool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        Thread { continuation.resume(with: Result { try work() }) }.start()
    }
}
