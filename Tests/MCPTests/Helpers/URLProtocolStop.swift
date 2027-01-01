#if HTTPClient
import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Keeps a mock `URLProtocol` from calling its client once `stopLoading()`
/// has been called, and, on swift-corelibs-foundation, makes each call where
/// corelibs makes its own protocols' calls.
///
/// swift-corelibs-foundation traps ("Trying to access a behaviour for a task
/// that in not in the registry") when a protocol calls its client for a task
/// that has left its session, and a cancelled task leaves it soon after
/// `stopLoading()` returns. A flag checked before each call is not enough: the
/// task can be cancelled between the check and the call. ``ifLoading(_:)``
/// holds a lock across both, and ``stop()``, called from `stopLoading()`, waits
/// for it.
///
/// The lock is recursive because corelibs can call `stopLoading()` on the
/// thread of a client call (`suspend()` from a 401 runs it with
/// `workQueue.sync`). A client call can also wait for the session's work
/// queue while `stopLoading()` runs there, on another thread, so ``stop()``
/// waits at most a second: by then the call is inside corelibs, past the
/// point where it looks the task up.
///
/// `@unchecked Sendable`: the locks guard `stopped`.
final class URLProtocolStop: @unchecked Sendable {
    private let callLock = NSRecursiveLock()
    private let flagLock = NSLock()
    private var stopped = false

    /// Whether ``stop()`` has been called.
    var isStopped: Bool { flagLock.withLock { stopped } }

    /// Runs `call`, a call to the client of `urlProtocol`, unless ``stop()``
    /// has been called by then.
    ///
    /// On swift-corelibs-foundation the call runs later, on the work queue of
    /// the protocol's task, after the calls before it. Every client method
    /// there reads the session's task registry on the calling thread, while
    /// the session's work queue adds and removes tasks, so a call from another
    /// thread races with the session's other tasks and can crash the process.
    /// corelibs makes its own protocols' calls on that queue, and runs
    /// `stopLoading()` there too.
    func ifLoading(_ urlProtocol: URLProtocol, _ call: @escaping () -> Void) {
        #if canImport(FoundationNetworking)
            // Only a shortcut: the check on the work queue decides.
            guard !isStopped else { return }
            // `nonisolated(unsafe)`: `call` runs once, on the task's serial work
            // queue, as corelibs runs the calls of its own protocols.
            nonisolated(unsafe) let call = call
            Self.workQueue(of: urlProtocol).async { [self] in ifLoading(call) }
        #else
            ifLoading(call)
        #endif
    }

    /// Runs `call`, a call to the protocol's client, unless ``stop()`` has
    /// been called.
    func ifLoading(_ call: () -> Void) {
        callLock.lock()
        defer { callLock.unlock() }
        guard !isStopped else { return }
        call()
    }

    /// Ends the client calls of ``ifLoading(_:)``, once a call in progress
    /// has returned.
    func stop() {
        let locked = callLock.lock(before: Date().addingTimeInterval(1))
        flagLock.withLock { stopped = true }
        if locked { callLock.unlock() }
    }

    #if canImport(FoundationNetworking)
        /// The serial queue swift-corelibs-foundation runs the task of
        /// `urlProtocol` on, its internal `URLSessionTask.workQueue`, which
        /// targets the session's work queue.
        static func workQueue(of urlProtocol: URLProtocol) -> DispatchQueue {
            guard let task = urlProtocol.task else { fatalError("The protocol has no task") }
            var mirror: Mirror? = Mirror(reflecting: task)
            while let current = mirror {
                if let queue = current.children.first(where: { $0.label == "workQueue" })?.value as? DispatchQueue {
                    return queue
                }
                mirror = current.superclassMirror
            }
            fatalError("URLSessionTask has no workQueue; swift-corelibs-foundation changed")
        }
    #endif
}
#endif
