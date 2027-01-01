#if HTTPClient
import Foundation
import Synchronization

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Value-type watermark hysteresis and transition-serialization state machine
/// used by ``DarwinStreamingTaskDelegate`` to bound in-flight buffered bytes
/// between `URLSessionDataDelegate` callbacks and ``ResponseBody/AsyncIterator``.
///
/// On Apple platforms, ``DarwinStreamingTaskDelegate`` embeds `BackpressureState`
/// inside its single `Mutex<State>` and drives `URLSessionDataTask.suspend()` /
/// `resume()` through the shared ``Mutex`` backpressure helpers
/// (`backpressureDidBuffer`, `backpressureDidConsume`, `backpressureReconcile`,
/// `backpressureCancel`). At most one `suspend()` is outstanding at a time,
/// resumed once drained strictly below ``lowWaterMark`` (or cleared without
/// resuming on ``markCompleted()`` / ``cancel()``). While suspended,
/// `URLSession`'s own inactivity timeout is paused; caller-side Swift task
/// cancellation (such as `Client`'s `requestTimeout`) still cancels the task via
/// `onTermination` -> `recordReaderCancellationAndCancel` -> `task.cancel()`.
///
/// On Linux (`swift-corelibs-foundation`, verified on `swift:6.2-rhel-ubi9` / libcurl 7.76
/// and `swift:6.2-noble` / libcurl 8.5), `URLSessionDataTask.suspend()` tears down the
/// active libcurl transfer (`ECONNRESET`) and `resume()` re-sends the entire HTTP request
/// (including non-idempotent POSTs) from byte 0 on a new connection while concatenating
/// the second response body onto the first. Linux therefore uses
/// ``StreamingSessionDelegate`` and ``ResponseBody/Completion`` without
/// `BackpressureState`, relying on `StreamingSessionDelegate`'s `maximumBytes` /
/// `maximumBytesForResponse` caps, immediate `cancel()` in ``ResponseBody/collect(limit:)``,
/// and immediate task cancellation in ``ChunkedServerSentEvents`` when an SSE frame
/// exceeds its limit.
///
/// Concurrency invariant: the enclosing `Mutex` lock is never held across any
/// `URLSessionDataTask` call (`suspend`, `resume`, `cancel`), preventing
/// same-thread reentrancy deadlocks (for example `task.cancel()` ->
/// `URLProtocol.stopLoading()` -> `didCompleteWithError` -> `markCompleted()`)
/// and A-B/B-A lock-order inversions with `URLSession`. `suspend()` and
/// `resume()` are strictly serialized outside the lock via the
/// `applyingTransition` flag and `backpressureReconcile` loop so an out-of-order
/// `suspend()` cannot execute after a subsequent `resume()` and leave the task
/// permanently stalled.
struct BackpressureState {
    static let highWaterMark = 256 << 10
    static let lowWaterMark = 128 << 10

    var bufferedBytes = 0
    /// Desired suspended state based on the hysteresis watermarks.
    var wantSuspended = false
    /// Last suspended state actually applied to the underlying task.
    var appliedSuspended = false
    /// True while one thread is actively reconciling `appliedSuspended` toward
    /// `wantSuspended` outside the lock.
    var applyingTransition = false
    var completed = false
    var cancelled = false
    var suspendCount = 0
    var resumeCount = 0

    var stats: (suspends: Int, resumes: Int) {
        (suspendCount, resumeCount)
    }

    mutating func didBuffer(_ byteCount: Int) -> Bool {
        guard byteCount > 0, !completed else { return false }
        bufferedBytes += byteCount
        guard !wantSuspended, bufferedBytes >= Self.highWaterMark else {
            return false
        }
        wantSuspended = true
        guard !applyingTransition else { return false }
        applyingTransition = true
        return true
    }

    mutating func didConsume(_ byteCount: Int) -> Bool {
        guard byteCount > 0 else { return false }
        bufferedBytes = Swift.max(0, bufferedBytes - byteCount)
        guard !completed, wantSuspended, bufferedBytes < Self.lowWaterMark else {
            return false
        }
        wantSuspended = false
        guard !applyingTransition else { return false }
        applyingTransition = true
        return true
    }

    mutating func nextTransition() -> Bool? {
        guard !completed else {
            applyingTransition = false
            return nil
        }
        if wantSuspended == appliedSuspended {
            applyingTransition = false
            return nil
        }
        appliedSuspended = wantSuspended
        if appliedSuspended {
            suspendCount += 1
        } else {
            resumeCount += 1
        }
        return appliedSuspended
    }

    mutating func markCompleted() {
        completed = true
        wantSuspended = false
    }

    mutating func cancel() -> Bool {
        let alreadyDone = completed || cancelled
        completed = true
        wantSuspended = false
        cancelled = true
        return !alreadyDone
    }
}

/// A mutex-protected state struct that embeds a ``BackpressureState`` so
/// production delegates and unit tests share one reconcile driver with zero
/// extra allocations or locks.
protocol BackpressureHosting {
    var backpressure: BackpressureState { get set }
}

extension Mutex where Value: BackpressureHosting {
    func backpressureDidBuffer(
        _ byteCount: Int,
        onSuspend: () -> Void,
        onResume: () -> Void
    ) {
        guard byteCount > 0 else { return }
        if withLock({ $0.backpressure.didBuffer(byteCount) }) {
            backpressureReconcile(onSuspend: onSuspend, onResume: onResume)
        }
    }

    func backpressureDidConsume(
        _ byteCount: Int,
        onSuspend: () -> Void,
        onResume: () -> Void
    ) {
        guard byteCount > 0 else { return }
        if withLock({ $0.backpressure.didConsume(byteCount) }) {
            backpressureReconcile(onSuspend: onSuspend, onResume: onResume)
        }
    }

    func backpressureReconcile(
        onSuspend: () -> Void,
        onResume: () -> Void
    ) {
        while let shouldSuspend = withLock({ $0.backpressure.nextTransition() }) {
            if shouldSuspend {
                onSuspend()
            } else {
                onResume()
            }
        }
    }

    func backpressureCancel(onCancel: () -> Void) {
        if withLock({ $0.backpressure.cancel() }) {
            onCancel()
        }
    }
}

/// The body of an HTTP response, read as it arrives in `Data` chunks.
///
/// On Apple platforms a per-task ``DarwinStreamingTaskDelegate`` delivers `URLSessionDataTask`
/// chunks directly with bounded backpressure; on swift-corelibs-foundation a session-level
/// ``StreamingSessionDelegate`` feeds chunks the same way.
struct ResponseBody: AsyncSequence, Sendable {
    typealias Element = UInt8

    /// What the redirects before this response did with the request's
    /// credentials.
    var redirectChain = HTTPRedirectChain()

    let chunks: AsyncThrowingStream<Data, Swift.Error>
    let owner: Owner

    /// Whether the underlying `URLSessionDataTask` has already finished or been cancelled.
    var isCompleted: Bool { owner.isCompleted }

    /// Backpressure suspend/resume counts, or `nil` when backpressure is not active.
    var backpressureStats: (suspends: Int, resumes: Int)? { owner.backpressureStats }

    init(
        chunks: AsyncThrowingStream<Data, Swift.Error>,
        task: URLSessionDataTask,
        cancellation: Cancellation,
        completion: Completion = Completion()
    ) {
        self.chunks = chunks
        self.owner = Owner(
            task: task,
            cancellation: cancellation,
            completion: completion)
    }

    #if !canImport(FoundationNetworking)
        init(
            chunks: AsyncThrowingStream<Data, Swift.Error>,
            task: URLSessionDataTask,
            delegate: DarwinStreamingTaskDelegate
        ) {
            self.chunks = chunks
            self.owner = Owner(task: task, control: .darwin(delegate))
        }
    #endif

    /// Tracks whether the underlying `URLSessionDataTask` has already finished
    /// or been cancelled, so redundant `task.cancel()` calls (which can trigger
    /// a duplicate `didCompleteWithError` callback on swift-corelibs-foundation)
    /// are suppressed.
    final class Completion: Sendable {
        private let finished = Mutex(false)

        var isCompleted: Bool { finished.withLock { $0 } }

        /// Claims cancellation rights once. Returns `true` only on the first
        /// call before ``markCompleted()``, ensuring `task.cancel()` runs at most once.
        func claim() -> Bool {
            finished.withLock { finished in
                guard !finished else { return false }
                finished = true
                return true
            }
        }

        /// Records that the task already completed naturally and needs no `cancel()`.
        func markCompleted() {
            finished.withLock { $0 = true }
        }
    }

    /// Cancels the underlying `URLSessionDataTask` when the last copy of
    /// `ResponseBody` and its `AsyncIterator` are released, matching
    /// `URLSession.AsyncBytes` lifetime so unconsumed or truncated responses
    /// cannot strand a suspended task or HTTP connection slot.
    final class Owner: Sendable {
        enum Control: Sendable {
            #if !canImport(FoundationNetworking)
                case darwin(DarwinStreamingTaskDelegate)
            #endif
            case completion(
                cancellation: Cancellation,
                completion: Completion
            )
        }

        let task: URLSessionDataTask
        let control: Control

        init(task: URLSessionDataTask, control: Control) {
            self.task = task
            self.control = control
        }

        convenience init(
            task: URLSessionDataTask,
            cancellation: Cancellation = Cancellation(),
            completion: Completion = Completion()
        ) {
            self.init(
                task: task,
                control: .completion(
                    cancellation: cancellation,
                    completion: completion))
        }

        var isCompleted: Bool {
            switch control {
            #if !canImport(FoundationNetworking)
                case .darwin(let delegate):
                    delegate.isCompleted
            #endif
            case .completion(_, let completion):
                completion.isCompleted
            }
        }

        var isReaderCancelled: Bool {
            switch control {
            #if !canImport(FoundationNetworking)
                case .darwin(let delegate):
                    delegate.isReaderCancelled
            #endif
            case .completion(let cancellation, _):
                cancellation.isCancelled
            }
        }

        var backpressureStats: (suspends: Int, resumes: Int)? {
            switch control {
            #if !canImport(FoundationNetworking)
                case .darwin(let delegate):
                    delegate.backpressureStats
            #endif
            case .completion:
                nil
            }
        }

        func didConsume(_ byteCount: Int) {
            switch control {
            #if !canImport(FoundationNetworking)
                case .darwin(let delegate):
                    delegate.didConsume(byteCount, task: task)
            #endif
            case .completion:
                break
            }
        }

        func cancel() {
            switch control {
            #if !canImport(FoundationNetworking)
                case .darwin(let delegate):
                    delegate.cancelTask(task)
            #endif
            case .completion(_, let completion):
                if completion.claim() {
                    task.cancel()
                }
            }
        }

        deinit {
            cancel()
        }
    }

    /// Whether `chunks` ended because its reader's task was cancelled:
    /// the stream's iterator then returns `nil`, as at the end of the
    /// body, or throws the error of the data task it cancelled. A body
    /// that ended before its reader was cancelled is whole.
    final class Cancellation: Sendable {
        private let cancelled = Mutex(false)

        var isCancelled: Bool { cancelled.withLock { $0 } }

        func record() { cancelled.withLock { $0 = true } }
    }

    struct AsyncIterator: AsyncIteratorProtocol {
        var chunks: AsyncThrowingStream<Data, Swift.Error>.AsyncIterator
        let owner: Owner
        var chunk = Data()
        var index = 0

        mutating func next() async throws -> UInt8? {
            // `fill()` only once the chunk is used up, so reading a byte
            // costs one comparison.
            if index >= chunk.endIndex {
                guard try await fill() else { return nil }
            }
            defer { index += 1 }
            return chunk[index]
        }

        /// The bytes of the current chunk not read yet, or of the next one.
        mutating func nextChunk() async throws -> Data? {
            guard try await fill() else { return nil }
            // Drop the chunk here instead of holding it through the next
            // `fill()`'s wait: the returned slice keeps the bytes the caller needs.
            defer {
                chunk = Data()
                index = 0
            }
            return index == chunk.startIndex ? chunk : chunk[index...]
        }

        /// Makes `chunk` hold a byte not read yet. Returns `false` at the
        /// end of the body.
        private mutating func fill() async throws -> Bool {
            while index >= chunk.endIndex {
                let next: Data?
                do {
                    next = try await chunks.next()
                } catch _ where owner.isReaderCancelled {
                    // A cancelled stream runs `onTermination` before it
                    // finishes, and the data task that handler cancels
                    // can finish the stream first with its own error.
                    throw CancellationError()
                }
                guard let next else {
                    // A cut body must not pass for a whole one; this
                    // throws where `URLSession.AsyncBytes` would.
                    if owner.isReaderCancelled { throw CancellationError() }
                    return false
                }
                owner.didConsume(next.count)
                chunk = next
                index = chunk.startIndex
            }
            return true
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(chunks: chunks.makeAsyncIterator(), owner: owner)
    }

    /// Stops reading: cancels the data task.
    func cancel() {
        owner.cancel()
    }

    /// The `maximumBytes` cap to pass to
    /// ``URLSession/responseBody(for:streaming:maximumBytes:maximumBytesForResponse:onResumed:)`` when a caller
    /// enforces `limit` bytes via ``collect(limit:)``.
    ///
    /// Adds one sentinel byte past `limit` so exact-limit bodies complete
    /// naturally (preserving any trailing transport error) while oversized
    /// bodies still exceed `limit` in the caller's check; returns `nil` when
    /// `limit == .max`.
    static func streamByteCap(forLimit limit: Int) -> Int? {
        let clamped = Swift.max(0, limit)
        return clamped == .max ? nil : clamped + 1
    }

    /// The whole body, up to `limit` bytes. Cancels the underlying data task
    /// immediately once `limit` bytes have been collected so oversized responses
    /// stop buffering right away on platforms without `URLSessionDataTask.suspend()`.
    func collect(limit: Int = .max) async throws -> Data {
        var body = Data()
        var iterator = makeAsyncIterator()
        while body.count < limit, let chunk = try await iterator.nextChunk() {
            if body.isEmpty && chunk.count <= limit {
                // Single-chunk fast path: adopt the first chunk without copying.
                body = chunk
            } else {
                body.append(chunk.prefix(limit - body.count))
            }
        }
        if body.count >= limit {
            cancel()
        }
        return body
    }
}

#if canImport(FoundationNetworking)
    /// The delegate of a session whose data tasks stream their bodies: it
    /// hands each task's response to the caller waiting for it, then the
    /// body's chunks to that task's stream.
    ///
    /// `@unchecked Sendable`: `NSObject` is not `Sendable` in
    /// swift-corelibs-foundation; `redirects` is immutable `Sendable`, and all
    /// mutable per-task state is guarded by `state` (`Mutex`).
    final class StreamingSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private struct Pending: Sendable {
            var response: CheckedContinuation<URLResponse, Swift.Error>?
            let body: AsyncThrowingStream<Data, Swift.Error>.Continuation
            let completion: ResponseBody.Completion?
            /// Maximum bytes yielded into `body` before the delegate stops
            /// buffering and cancels the underlying data task on libcurl's
            /// queue (`nil` for unbounded streams such as SSE).
            var maximumBytes: Int?
            /// Optional response-header-driven cap resolved in `didReceive response:`
            /// when `maximumBytes` was not fixed upfront (for example, MCP POSTs that
            /// may return either a bounded JSON body or an unbounded SSE stream).
            let maximumBytesForResponse: (@Sendable (URLResponse) -> Int?)?
            var receivedBytes = 0
            var truncated = false
            var responded = false
        }

        private struct State {
            var pending: [Int: Pending] = [:]
            /// Tasks that completed while ``start(_:body:completion:maximumBytes:maximumBytesForResponse:beforeRegistration:resumed:)``
            /// was registering them (before `pending` was installed), as one cancelled first
            /// does: their error, `nil` for success.
            var completedEarly: [Int: Swift.Error?] = [:]
            /// Task identifiers inside ``start(_:body:completion:maximumBytes:maximumBytesForResponse:beforeRegistration:resumed:)``
            /// awaiting installation into `pending`. Any `didCompleteWithError` for a task neither
            /// in `pending` nor in this set is a late/duplicate callback and is ignored.
            var awaitingRegistration: Set<Int> = []
        }

        private let state = Mutex(State())
        private let redirects: (any HTTPRedirectDeciding)?

        /// Number of tasks recorded in `completedEarly`. Exposed internally for tests.
        var completedEarlyCount: Int {
            state.withLock { $0.completedEarly.count }
        }

        /// A delegate that leaves the redirects to
        /// ``URLSession/responseBody(for:streaming:maximumBytes:maximumBytesForResponse:onResumed:)`` when there is a
        /// `redirects` policy, and follows every redirect otherwise.
        init(redirects: (any HTTPRedirectDeciding)? = nil) {
            self.redirects = redirects
            super.init()
        }

        /// Starts `task` and waits for its response. `resumed` runs once the
        /// task is resumed, or has failed. `beforeRegistration` is an internal
        /// test hook invoked after recording `awaitingRegistration` and before
        /// installing `pending`. When `maximumBytes` is non-nil,
        /// ``urlSession(_:dataTask:didReceive:)`` yields at most that many
        /// bytes before finishing `body` and cancelling `task` directly on the
        /// delegate queue so a fast sender cannot grow the stream unboundedly
        /// while the cooperative pool is busy.
        func start(
            _ task: URLSessionDataTask, body: AsyncThrowingStream<Data, Swift.Error>.Continuation,
            completion: ResponseBody.Completion? = nil,
            maximumBytes: Int? = nil,
            maximumBytesForResponse: (@Sendable (URLResponse) -> Int?)? = nil,
            beforeRegistration: () -> Void = {},
            resumed: () -> Void = {}
        ) async throws -> URLResponse {
            let taskID = task.taskIdentifier
            state.withLock { _ = $0.awaitingRegistration.insert(taskID) }
            defer {
                state.withLock { state in
                    state.awaitingRegistration.remove(taskID)
                    _ = state.completedEarly.removeValue(forKey: taskID)
                }
            }
            beforeRegistration()
            enum StartAction {
                case resumeTask
                case completedEarly(Swift.Error?)
                case cancelledBeforeStart
            }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let action = state.withLock { state -> StartAction in
                        state.awaitingRegistration.remove(taskID)
                        if let error = state.completedEarly.removeValue(forKey: taskID) {
                            return .completedEarly(error)
                        }
                        if Task.isCancelled {
                            return .cancelledBeforeStart
                        }
                        state.pending[taskID] = Pending(
                            response: continuation, body: body, completion: completion,
                            maximumBytes: maximumBytes,
                            maximumBytesForResponse: maximumBytesForResponse)
                        return .resumeTask
                    }
                    defer { resumed() }
                    switch action {
                    case .completedEarly(let error):
                        completion?.markCompleted()
                        let resolved = error ?? URLError(.badServerResponse)
                        continuation.resume(throwing: resolved)
                        body.finish(throwing: resolved)
                    case .cancelledBeforeStart:
                        if completion?.claim() ?? true {
                            task.cancel()
                        }
                        continuation.resume(throwing: CancellationError())
                        body.finish(throwing: CancellationError())
                    case .resumeTask:
                        task.resume()
                    }
                }
            } onCancel: {
                if completion?.claim() ?? true {
                    task.cancel()
                }
            }
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            let taskID = dataTask.taskIdentifier
            let entry = state.withLock { state -> Pending? in
                guard var entry = state.pending[taskID] else { return nil }
                defer {
                    entry.response = nil
                    entry.responded = true
                    state.pending[taskID] = entry
                }
                return entry
            }
            let waiter = entry?.response
            // A second response would append its body to the first one's.
            if let entry, entry.responded {
                entry.completion?.markCompleted()
                completionHandler(.cancel)
                entry.body.finish(throwing: URLError(.badServerResponse))
                return
            }
            if let entry, entry.maximumBytes == nil, let resolveLimit = entry.maximumBytesForResponse {
                if let resolved = resolveLimit(response) {
                    state.withLock { state in
                        state.pending[taskID]?.maximumBytes = resolved
                    }
                }
            }
            completionHandler(.allow)
            waiter?.resume(returning: response)
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // swift-corelibs-foundation sends no body after a redirect it
            // follows, and traps when the handler is called after the task
            // was cancelled: the 3xx is the response, and
            // `responseBody(for:streaming:maximumBytes:maximumBytesForResponse:onResumed:)` sends the request the
            // policy returns.
            completionHandler(redirects == nil ? request : nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !data.isEmpty else { return }
            let taskID = dataTask.taskIdentifier
            enum ReceiveAction {
                case ignore
                case yield(AsyncThrowingStream<Data, Swift.Error>.Continuation, Data)
                case truncate(
                    AsyncThrowingStream<Data, Swift.Error>.Continuation,
                    Data?,
                    ResponseBody.Completion?
                )
            }
            let action = state.withLock { state -> ReceiveAction in
                guard var entry = state.pending[taskID], !entry.truncated else { return .ignore }
                guard let limit = entry.maximumBytes else {
                    return .yield(entry.body, data)
                }
                let remaining = max(0, limit - entry.receivedBytes)
                if data.count >= remaining {
                    let prefix = remaining > 0 ? Data(data.prefix(remaining)) : nil
                    entry.receivedBytes = limit
                    entry.truncated = true
                    state.pending[taskID] = entry
                    return .truncate(entry.body, prefix, entry.completion)
                }
                entry.receivedBytes += data.count
                state.pending[taskID] = entry
                return .yield(entry.body, data)
            }
            switch action {
            case .ignore:
                return
            case .yield(let body, let chunk):
                body.yield(chunk)
            case .truncate(let body, let prefix, let completion):
                if let prefix {
                    body.yield(prefix)
                }
                // Claim cancellation before `body.finish()` because `finish()`
                // invokes `onTermination(.finished)` synchronously, which marks
                // `completion` completed and would prevent cancelling the task.
                let shouldCancel = completion?.claim() ?? true
                body.finish()
                if shouldCancel {
                    dataTask.cancel()
                }
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Swift.Error?) {
            let taskID = task.taskIdentifier
            let finished = state.withLock { state -> Pending? in
                guard let finished = state.pending.removeValue(forKey: taskID) else {
                    if state.awaitingRegistration.contains(taskID) {
                        state.completedEarly[taskID] = .some(error)
                    }
                    return nil
                }
                finished.completion?.markCompleted()
                return finished
            }
            guard let finished else { return }
            finished.response?.resume(throwing: error ?? URLError(.badServerResponse))
            guard !finished.truncated else { return }
            if let error {
                finished.body.finish(throwing: error)
            } else {
                finished.body.finish()
            }
        }
    }

    extension URLRequest {
        /// The request with the headers of `configuration.httpAdditionalHeaders`
        /// it does not set itself.
        ///
        /// swift-corelibs-foundation adds these headers only while it sends
        /// the request, so a `URLProtocol` would not see them.
        func addingAdditionalHeaders(of configuration: URLSessionConfiguration) -> URLRequest {
            guard let additional = configuration.httpAdditionalHeaders, !additional.isEmpty else { return self }
            var request = self
            for (name, value) in additional {
                guard let name = name as? String, let value = value as? String,
                    request.value(forHTTPHeaderField: name) == nil
                else { continue }
                request.setValue(value, forHTTPHeaderField: name)
            }
            return request
        }
    }

    extension URLSessionConfiguration {
        /// A copy of the configuration with no URL cache.
        ///
        /// With a cache, swift-corelibs-foundation looks each request up in it
        /// before the request starts, and a task cancelled during that lookup
        /// can be failed after it has left the session's registry, which traps
        /// ("a task that in not in the registry"). The sessions the SDK makes
        /// on Linux use this copy.
        func withoutURLCache() -> URLSessionConfiguration {
            let configuration = copy() as! URLSessionConfiguration
            configuration.urlCache = nil
            return configuration
        }
    }
#else
    /// Per-task delegate on Apple platforms that streams `URLSessionDataTask` chunks directly
    /// with bounded backpressure and per-request redirect policy handling.
    final class DarwinStreamingTaskDelegate: NSObject, URLSessionDataDelegate, Sendable {
        private struct State: BackpressureHosting {
            var response: CheckedContinuation<URLResponse, Swift.Error>?
            var responded = false
            var completed = false
            var readerCancelled = false
            var earlyError: Swift.Error?
            var chain = HTTPRedirectChain()
            var redirectDecision: Task<(URLRequest?, HTTPRedirectChain), Never>?
            var redirectEnded = false
            var backpressure = BackpressureState()
        }

        private let body: AsyncThrowingStream<Data, Swift.Error>.Continuation
        private let policy: (any HTTPRedirectDeciding)?
        private let state = Mutex(State())

        init(
            body: AsyncThrowingStream<Data, Swift.Error>.Continuation,
            policy: (any HTTPRedirectDeciding)?
        ) {
            self.body = body
            self.policy = policy
            super.init()
        }

        var chain: HTTPRedirectChain {
            state.withLock { $0.chain }
        }

        var isCompleted: Bool {
            state.withLock { $0.completed || $0.backpressure.completed }
        }

        var isReaderCancelled: Bool {
            state.withLock { $0.readerCancelled }
        }

        var backpressureStats: (suspends: Int, resumes: Int) {
            state.withLock { $0.backpressure.stats }
        }

        func didConsume(_ byteCount: Int, task: URLSessionDataTask) {
            state.backpressureDidConsume(
                byteCount,
                onSuspend: { task.suspend() },
                onResume: { task.resume() })
        }

        func cancelTask(_ task: URLSessionDataTask) {
            state.backpressureCancel { task.cancel() }
        }

        func recordReaderCancellationAndCancel(_ task: URLSessionDataTask) {
            let shouldCancel = state.withLock { state -> Bool in
                state.readerCancelled = true
                return state.backpressure.cancel()
            }
            if shouldCancel {
                task.cancel()
            }
        }

        func markBackpressureCompleted() {
            state.withLock { $0.backpressure.markCompleted() }
        }

        func start(_ task: URLSessionDataTask, resumed: () -> Void) async throws -> URLResponse {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let early: (completed: Bool, shouldCancelTask: Bool, error: Swift.Error?) = state.withLock { state in
                        if state.completed {
                            return (true, false, state.earlyError)
                        }
                        if Task.isCancelled {
                            state.completed = true
                            state.redirectEnded = true
                            return (true, state.backpressure.cancel(), CancellationError())
                        }
                        state.response = continuation
                        return (false, false, nil)
                    }
                    defer { resumed() }
                    if early.completed {
                        let err = early.error ?? URLError(.badServerResponse)
                        if early.shouldCancelTask {
                            task.cancel()
                        }
                        continuation.resume(throwing: err)
                        body.finish(throwing: err)
                        return
                    }
                    task.resume()
                }
            } onCancel: {
                self.cancelRedirect()
                self.cancelTask(task)
            }
        }

        func cancelRedirect() {
            let decision = state.withLock { state -> Task<(URLRequest?, HTTPRedirectChain), Never>? in
                state.redirectEnded = true
                return state.redirectDecision
            }
            decision?.cancel()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let policy else {
                completionHandler(request)
                return
            }
            let original = task.originalRequest
            let decision = state.withLock { state -> Task<(URLRequest?, HTTPRedirectChain), Never>? in
                guard !state.redirectEnded else { return nil }
                let chain = state.chain
                let decision = Task {
                    var chain = chain
                    let next = await policy.request(
                        redirectedTo: request, by: response, original: original, chain: &chain)
                    return (next, chain)
                }
                state.redirectDecision = decision
                return decision
            }
            guard let decision else {
                completionHandler(nil)
                return
            }
            Task {
                let (next, chain) = await decision.value
                let outcome: (allow: URLRequest?, declinedWaiter: CheckedContinuation<URLResponse, Swift.Error>?) =
                    self.state.withLock { state in
                        state.chain = chain
                        state.redirectDecision = nil
                        if state.redirectEnded || decision.isCancelled {
                            return (nil, nil)
                        }
                        if let next {
                            return (next, nil)
                        }
                        // Redirect declined: resolve immediately with the 3xx response and
                        // cancel the task so CFNetwork does not buffer an oversized or
                        // trickling 3xx body before `didReceive response`.
                        state.redirectEnded = true
                        if !state.responded && !state.completed {
                            state.responded = true
                            state.completed = true
                            state.backpressure.markCompleted()
                            let waiter = state.response
                            state.response = nil
                            return (nil, waiter)
                        }
                        return (nil, nil)
                    }
                if let next = outcome.allow {
                    completionHandler(next)
                    return
                }
                if let waiter = outcome.declinedWaiter {
                    self.body.finish()
                    task.cancel()
                    completionHandler(nil)
                    waiter.resume(returning: response)
                    return
                }
                completionHandler(nil)
            }
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            let (waiter, alreadyResponded) = state.withLock { state -> (CheckedContinuation<URLResponse, Swift.Error>?, Bool) in
                let waiter = state.response
                let already = state.responded
                state.response = nil
                state.responded = true
                if already {
                    state.backpressure.markCompleted()
                }
                return (waiter, already)
            }
            if alreadyResponded {
                completionHandler(.cancel)
                body.finish(throwing: URLError(.badServerResponse))
                return
            }
            completionHandler(.allow)
            waiter?.resume(returning: response)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !data.isEmpty else { return }
            state.backpressureDidBuffer(
                data.count,
                onSuspend: { dataTask.suspend() },
                onResume: { dataTask.resume() })
            body.yield(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Swift.Error?) {
            let (waiter, decision) = state.withLock { state -> (CheckedContinuation<URLResponse, Swift.Error>?, Task<(URLRequest?, HTTPRedirectChain), Never>?) in
                state.backpressure.markCompleted()
                state.completed = true
                state.earlyError = error
                state.redirectEnded = true
                let waiter = state.response
                state.response = nil
                let decision = state.redirectDecision
                state.redirectDecision = nil
                return (waiter, decision)
            }
            decision?.cancel()
            waiter?.resume(throwing: error ?? URLError(.badServerResponse))
            if let error {
                body.finish(throwing: error)
            } else {
                body.finish()
            }
        }
    }
#endif

extension URLSession {
    /// The response to `request` and its body, read as it arrives, after the
    /// redirects `streaming.redirects` follows.
    ///
    /// On swift-corelibs-foundation, `streaming` is a session with this
    /// session's configuration and a ``StreamingSessionDelegate``, and this
    /// method follows the redirects: that platform sends no body after a
    /// redirect it follows.
    ///
    /// When `maximumBytes` (or the cap returned by `maximumBytesForResponse`) is
    /// non-nil, the Linux streaming delegate stops buffering and cancels the
    /// underlying task once that many body bytes have been received. Apple
    /// platforms ignore both because ``DarwinStreamingTaskDelegate`` embeds
    /// ``BackpressureState`` to bound buffering; callers must still enforce body
    /// size limits when reading (for example via ``ResponseBody/collect(limit:)``).
    ///
    /// When `onResumed` is provided, it runs synchronously right after the
    /// initial request's underlying `URLSessionDataTask` is resumed (or fails
    /// before resuming), before response headers arrive.
    func responseBody(
        for request: URLRequest,
        streaming: StreamingSession,
        maximumBytes: Int? = nil,
        maximumBytesForResponse: (@Sendable (URLResponse) -> Int?)? = nil,
        onResumed: (@Sendable () -> Void)? = nil
    ) async throws -> (ResponseBody, URLResponse) {
        #if canImport(FoundationNetworking)
            let original = request.addingAdditionalHeaders(of: streaming.session.configuration)
            var current = original
            var redirects = 0
            var chain = HTTPRedirectChain()
            while true {
                var (body, response) = try await streamingResponseBody(
                    for: current,
                    streaming: streaming,
                    maximumBytes: maximumBytes,
                    maximumBytesForResponse: maximumBytesForResponse,
                    onResumed: redirects == 0 ? onResumed : nil)
                guard let policy = streaming.redirects, let response = response as? HTTPURLResponse,
                    let proposed = HTTPRedirect.proposedRequest(after: current, response: response)
                else {
                    body.redirectChain = chain
                    return (body, response)
                }
                // As URLSession on Apple platforms, which stops after 20.
                redirects += 1
                guard redirects <= 20 else {
                    body.cancel()
                    throw URLError(.httpTooManyRedirects)
                }
                let next = await policy.request(
                    redirectedTo: proposed, by: response, original: original, chain: &chain)
                if Task.isCancelled {
                    body.cancel()
                    throw CancellationError()
                }
                guard let next else {
                    body.redirectChain = chain
                    return (body, response)
                }
                body.cancel()
                current = next
            }
        #else
            // The lifetime ends at the transport's disconnect().
            guard streaming.lifetime.begin() else {
                onResumed?()
                throw MCPError.connectionClosed
            }
            let task = self.dataTask(with: request)
            let (chunks, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
            let delegate = DarwinStreamingTaskDelegate(body: continuation, policy: streaming.redirects)
            task.delegate = delegate
            continuation.onTermination = { termination in
                switch termination {
                case .cancelled:
                    delegate.recordReaderCancellationAndCancel(task)
                case .finished:
                    delegate.markBackpressureCompleted()
                @unknown default:
                    delegate.cancelTask(task)
                }
            }
            let response: URLResponse
            do {
                response = try await delegate.start(task) {
                    streaming.lifetime.end()
                    onResumed?()
                }
            } catch {
                delegate.cancelRedirect()
                throw error
            }
            var body = ResponseBody(chunks: chunks, task: task, delegate: delegate)
            if Task.isCancelled {
                body.cancel()
                throw CancellationError()
            }
            body.redirectChain = delegate.chain
            return (body, response)
        #endif
    }

    #if canImport(FoundationNetworking)
        /// The response to `request` and its body, without following redirects.
        private func streamingResponseBody(
            for request: URLRequest,
            streaming: StreamingSession,
            maximumBytes: Int? = nil,
            maximumBytesForResponse: (@Sendable (URLResponse) -> Int?)? = nil,
            onResumed: (@Sendable () -> Void)? = nil
        ) async throws -> (ResponseBody, URLResponse) {
            // The lifetime ends at the transport's disconnect().
            guard streaming.lifetime.begin() else {
                onResumed?()
                throw MCPError.connectionClosed
            }
            let task = streaming.session.dataTask(with: request)
            let (chunks, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
            let cancellation = ResponseBody.Cancellation()
            let completion = ResponseBody.Completion()
            // A body nobody reads any more stops its task. The handler runs
            // before a cancelled reader's `next()` returns `nil`. On `.finished`,
            // either `didCompleteWithError` has already completed the task or
            // the delegate finished `body` directly (for example on
            // `maximumBytes` truncation or pre-start cancellation) after
            // claiming `completion` and cancelling the task if needed, so we
            // only mark `completion` completed rather than cancelling again.
            continuation.onTermination = { termination in
                switch termination {
                case .cancelled:
                    cancellation.record()
                    if completion.claim() {
                        task.cancel()
                    }
                case .finished:
                    completion.markCompleted()
                @unknown default:
                    if completion.claim() {
                        task.cancel()
                    }
                }
            }
            // Note: swift-corelibs-foundation does not use `BackpressureState`
            // (`suspend()`/`resume()`) because `URLSessionDataTask.suspend()`/`resume()`
            // tears down the libcurl transfer and replays the full HTTP request
            // (including POSTs) from byte 0 on a new connection (verified on
            // swift:6.2-rhel-ubi9 and swift:6.2-noble). Linux uses `ResponseBody.Completion`
            // and per-response byte caps instead.
            let response = try await streaming.delegate.start(
                task, body: continuation, completion: completion,
                maximumBytes: maximumBytes,
                maximumBytesForResponse: maximumBytesForResponse)
            {
                streaming.lifetime.end()
                onResumed?()
            }
            return (
                ResponseBody(
                    chunks: chunks, task: task, cancellation: cancellation,
                    completion: completion),
                response)
        }
    #endif
}

/// The session that streams response bodies on swift-corelibs-foundation; on
/// Apple platforms the transport's own session does.
struct StreamingSession: Sendable {
    #if canImport(FoundationNetworking)
        let session: URLSession
        let delegate: StreamingSessionDelegate
    #endif
    /// The policy that decides the redirects, if any: on Apple platforms
    /// through ``DarwinStreamingTaskDelegate`` for each request.
    let redirects: (any HTTPRedirectDeciding)?
    let lifetime = Lifetime()

    /// Orders the creation of tasks against invalidation: a session
    /// traps (swift-corelibs-foundation) or raises (Apple platforms) when a
    /// task is created after it was invalidated.
    final class Lifetime: Sendable {
        private struct State {
            var invalidated = false
            var starting = 0
            var deferred: [URLSession] = []
        }

        private let state = Mutex(State())

        var isInvalidated: Bool { state.withLock { $0.invalidated } }

        /// Marks the lifetime invalidated so off-actor tasks immediately observe
        /// disconnection before ``invalidate(_:)`` cancels underlying `URLSession`s.
        func markInvalidated() {
            state.withLock { $0.invalidated = true }
        }

        /// Whether a task may be created; when it may, ``end()`` follows
        /// once it exists and is resumed.
        func begin() -> Bool {
            state.withLock { state in
                guard !state.invalidated else { return false }
                state.starting += 1
                return true
            }
        }

        func end() {
            let sessions = state.withLock { state -> [URLSession] in
                state.starting -= 1
                guard state.starting == 0, state.invalidated else { return [] }
                defer { state.deferred = [] }
                return state.deferred
            }
            for session in sessions { session.invalidateAndCancel() }
        }

        /// Invalidates `sessions` now, or once the tasks being created exist.
        func invalidate(_ sessions: [URLSession]) {
            let now = state.withLock { state -> [URLSession] in
                state.invalidated = true
                guard state.starting > 0 else { return sessions }
                state.deferred += sessions
                return []
            }
            for session in now { session.invalidateAndCancel() }
        }
    }

    /// A session with `configuration` that follows the redirects
    /// `redirects` allows, or every redirect.
    init(configuration: URLSessionConfiguration, redirects: (any HTTPRedirectDeciding)? = nil) {
        self.redirects = redirects
        #if canImport(FoundationNetworking)
            let delegate = StreamingSessionDelegate(redirects: redirects)
            self.delegate = delegate
            // The session carries MCP requests, which are not cached, and
            // server card fetches, which revalidate with their own ETag.
            self.session = URLSession(
                configuration: configuration.withoutURLCache(), delegate: delegate, delegateQueue: nil)
        #endif
    }

    /// Cancels the session's tasks, and those of `others`, and releases its
    /// delegate. Later ``URLSession/responseBody(for:streaming:maximumBytes:maximumBytesForResponse:onResumed:)`` calls
    /// throw.
    func invalidate(along others: URLSession...) {
        #if canImport(FoundationNetworking)
            lifetime.invalidate(others + [session])
        #else
            lifetime.invalidate(others)
        #endif
    }
}
#endif
