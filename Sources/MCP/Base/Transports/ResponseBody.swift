import Foundation
import Synchronization

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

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
    let cancellation: Cancellation
    let backpressure: Backpressure?
    let owner: Owner

    init(
        chunks: AsyncThrowingStream<Data, Swift.Error>,
        task: URLSessionDataTask,
        cancellation: Cancellation,
        backpressure: Backpressure?
    ) {
        self.chunks = chunks
        self.cancellation = cancellation
        self.backpressure = backpressure
        self.owner = Owner(task: task, backpressure: backpressure)
    }

    /// Cancels the underlying `URLSessionDataTask` when the last copy of
    /// `ResponseBody` and its `AsyncIterator` are released, matching
    /// `URLSession.AsyncBytes` lifetime so unconsumed or truncated responses
    /// cannot strand a suspended task or HTTP connection slot.
    final class Owner: Sendable {
        let task: URLSessionDataTask
        let backpressure: Backpressure?

        init(task: URLSessionDataTask, backpressure: Backpressure?) {
            self.task = task
            self.backpressure = backpressure
        }

        func cancel() {
            if let backpressure {
                backpressure.cancel()
            } else {
                task.cancel()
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

    /// Bounds in-flight buffered bytes between `URLSessionDataDelegate` callbacks and
    /// `ResponseBody.AsyncIterator` by suspending the task above `highWaterMark` and
    /// resuming it once drained below `lowWaterMark`.
    ///
    /// On Apple platforms, `URLSessionDataTask.suspend()`/`resume()` applies TCP flow
    /// control mid-body without restarting a POST request. At most one `suspend()` is
    /// outstanding at a time under `state`, resumed once drained below `lowWaterMark`
    /// (or cleared without resuming on `markCompleted()`/`cancel()`). While suspended,
    /// `URLSession`'s own inactivity timeout is paused; caller-side Swift task
    /// cancellation (such as `Client`'s `requestTimeout`) still cancels the task via
    /// `onTermination` -> `cancel()` -> `task.cancel()`.
    final class Backpressure: Sendable {
        static let highWaterMark = 256 << 10
        static let lowWaterMark = 128 << 10

        private struct State {
            var bufferedBytes = 0
            var isSuspended = false
            var completed = false
            var suspendCount = 0
            var resumeCount = 0
        }

        private let state = Mutex(State())
        private let onSuspend: @Sendable () -> Void
        private let onResume: @Sendable () -> Void
        private let onCancel: @Sendable () -> Void

        var stats: (suspends: Int, resumes: Int) {
            state.withLock { ($0.suspendCount, $0.resumeCount) }
        }

        convenience init(task: URLSessionDataTask) {
            self.init(
                onSuspend: { task.suspend() },
                onResume: { task.resume() },
                onCancel: { task.cancel() })
        }

        init(
            onSuspend: @escaping @Sendable () -> Void,
            onResume: @escaping @Sendable () -> Void,
            onCancel: @escaping @Sendable () -> Void
        ) {
            self.onSuspend = onSuspend
            self.onResume = onResume
            self.onCancel = onCancel
        }

        func didBuffer(_ byteCount: Int) {
            guard byteCount > 0 else { return }
            state.withLock { state in
                guard !state.completed else { return }
                state.bufferedBytes += byteCount
                if !state.isSuspended && state.bufferedBytes >= Self.highWaterMark {
                    state.isSuspended = true
                    state.suspendCount += 1
                    onSuspend()
                }
            }
        }

        func didConsume(_ byteCount: Int) {
            guard byteCount > 0 else { return }
            state.withLock { state in
                state.bufferedBytes = Swift.max(0, state.bufferedBytes - byteCount)
                guard !state.completed, state.isSuspended, state.bufferedBytes < Self.lowWaterMark else {
                    return
                }
                state.isSuspended = false
                state.resumeCount += 1
                onResume()
            }
        }

        func markCompleted() {
            state.withLock { state in
                state.completed = true
                state.isSuspended = false
            }
        }

        func cancel() {
            state.withLock { state in
                state.completed = true
                state.isSuspended = false
                onCancel()
            }
        }
    }

    struct AsyncIterator: AsyncIteratorProtocol {
        var chunks: AsyncThrowingStream<Data, Swift.Error>.AsyncIterator
        let cancellation: Cancellation
        let backpressure: Backpressure?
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
                } catch _ where cancellation.isCancelled {
                    // A cancelled stream runs `onTermination` before it
                    // finishes, and the data task that handler cancels
                    // can finish the stream first with its own error.
                    throw CancellationError()
                }
                guard let next else {
                    // A cut body must not pass for a whole one; this
                    // throws where `URLSession.AsyncBytes` would.
                    if cancellation.isCancelled { throw CancellationError() }
                    return false
                }
                backpressure?.didConsume(next.count)
                chunk = next
                index = chunk.startIndex
            }
            return true
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(
            chunks: chunks.makeAsyncIterator(),
            cancellation: cancellation,
            backpressure: backpressure,
            owner: owner)
    }

    /// Stops reading: cancels the data task.
    func cancel() {
        owner.cancel()
    }

    /// The whole body, up to `limit` bytes.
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
            var responded = false
        }

        private struct State {
            var pending: [Int: Pending] = [:]
            /// Tasks that completed before ``start(_:body:)`` registered them, as
            /// one cancelled first does: their error, `nil` for success.
            var completedEarly: [Int: Swift.Error?] = [:]
        }

        private let state = Mutex(State())
        private let redirects: (any HTTPRedirectDeciding)?

        /// A delegate that leaves the redirects to
        /// ``URLSession/responseBody(for:streaming:)`` when there is a
        /// `redirects` policy, and follows every redirect otherwise.
        init(redirects: (any HTTPRedirectDeciding)? = nil) {
            self.redirects = redirects
            super.init()
        }

        /// Starts `task` and waits for its response. `resumed` runs once the
        /// task is resumed, or has failed.
        func start(
            _ task: URLSessionDataTask, body: AsyncThrowingStream<Data, Swift.Error>.Continuation,
            resumed: () -> Void = {}
        ) async throws -> URLResponse {
            let taskID = task.taskIdentifier
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let early = state.withLock { state -> Swift.Error?? in
                        if let error = state.completedEarly.removeValue(forKey: taskID) { return error }
                        state.pending[taskID] = Pending(response: continuation, body: body)
                        return nil
                    }
                    defer { resumed() }
                    if let error = early {
                        continuation.resume(throwing: error ?? URLError(.badServerResponse))
                        body.finish(throwing: error ?? URLError(.badServerResponse))
                        return
                    }
                    task.resume()
                }
            } onCancel: {
                task.cancel()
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
                completionHandler(.cancel)
                entry.body.finish(throwing: URLError(.badServerResponse))
                return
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
            // was cancelled: the 3xx is the response, and responseBody(for:
            // streaming:) sends the request the policy returns.
            completionHandler(redirects == nil ? request : nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let taskID = dataTask.taskIdentifier
            let body = state.withLock { $0.pending[taskID]?.body }
            body?.yield(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Swift.Error?) {
            let taskID = task.taskIdentifier
            let finished = state.withLock { state -> Pending? in
                guard let finished = state.pending.removeValue(forKey: taskID) else {
                    state.completedEarly[taskID] = .some(error)
                    return nil
                }
                return finished
            }
            guard let finished else { return }
            finished.response?.resume(throwing: error ?? URLError(.badServerResponse))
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
        private struct State {
            var response: CheckedContinuation<URLResponse, Swift.Error>?
            var responded = false
            var completed = false
            var earlyError: Swift.Error?
            var chain = HTTPRedirectChain()
            var redirectDecision: Task<(URLRequest?, HTTPRedirectChain), Never>?
            var redirectEnded = false
        }

        private let body: AsyncThrowingStream<Data, Swift.Error>.Continuation
        private let backpressure: ResponseBody.Backpressure
        private let policy: (any HTTPRedirectDeciding)?
        private let state = Mutex(State())

        init(
            body: AsyncThrowingStream<Data, Swift.Error>.Continuation,
            backpressure: ResponseBody.Backpressure,
            policy: (any HTTPRedirectDeciding)?
        ) {
            self.body = body
            self.backpressure = backpressure
            self.policy = policy
            super.init()
        }

        var chain: HTTPRedirectChain {
            state.withLock { $0.chain }
        }

        func start(_ task: URLSessionDataTask, resumed: () -> Void) async throws -> URLResponse {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let early: (completed: Bool, error: Swift.Error?) = state.withLock { state in
                        if state.completed {
                            return (true, state.earlyError)
                        }
                        state.response = continuation
                        return (false, nil)
                    }
                    defer { resumed() }
                    if early.completed {
                        let err = early.error ?? URLError(.badServerResponse)
                        continuation.resume(throwing: err)
                        body.finish(throwing: err)
                        return
                    }
                    task.resume()
                }
            } onCancel: {
                self.cancelRedirect()
                self.backpressure.markCompleted()
                task.cancel()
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
                let ended = self.state.withLock { state in
                    state.chain = chain
                    state.redirectDecision = nil
                    return state.redirectEnded
                }
                completionHandler((ended || decision.isCancelled) ? nil : next)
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
                return (waiter, already)
            }
            if alreadyResponded {
                completionHandler(.cancel)
                backpressure.markCompleted()
                body.finish(throwing: URLError(.badServerResponse))
                return
            }
            completionHandler(.allow)
            waiter?.resume(returning: response)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !data.isEmpty else { return }
            backpressure.didBuffer(data.count)
            body.yield(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Swift.Error?) {
            backpressure.markCompleted()
            let (waiter, decision) = state.withLock { state -> (CheckedContinuation<URLResponse, Swift.Error>?, Task<(URLRequest?, HTTPRedirectChain), Never>?) in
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
    func responseBody(
        for request: URLRequest, streaming: StreamingSession
    ) async throws -> (ResponseBody, URLResponse) {
        #if canImport(FoundationNetworking)
            let original = request.addingAdditionalHeaders(of: streaming.session.configuration)
            var current = original
            var redirects = 0
            var chain = HTTPRedirectChain()
            while true {
                var (body, response) = try await streamingResponseBody(for: current, streaming: streaming)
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
            guard streaming.lifetime.begin() else { throw MCPError.connectionClosed }
            let task = self.dataTask(with: request)
            let (chunks, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
            let cancellation = ResponseBody.Cancellation()
            let backpressure = ResponseBody.Backpressure(task: task)
            let delegate = DarwinStreamingTaskDelegate(
                body: continuation, backpressure: backpressure, policy: streaming.redirects)
            task.delegate = delegate
            continuation.onTermination = { termination in
                if case .cancelled = termination { cancellation.record() }
                backpressure.cancel()
            }
            let response: URLResponse
            do {
                response = try await delegate.start(task, resumed: streaming.lifetime.end)
            } catch {
                delegate.cancelRedirect()
                throw error
            }
            var body = ResponseBody(
                chunks: chunks, task: task, cancellation: cancellation, backpressure: backpressure)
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
            for request: URLRequest, streaming: StreamingSession
        ) async throws -> (ResponseBody, URLResponse) {
            // The lifetime ends at the transport's disconnect().
            guard streaming.lifetime.begin() else { throw MCPError.connectionClosed }
            let task = streaming.session.dataTask(with: request)
            let (chunks, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
            let cancellation = ResponseBody.Cancellation()
            // A body nobody reads any more stops its task. The handler runs
            // before a cancelled reader's `next()` returns `nil`.
            continuation.onTermination = { termination in
                if case .cancelled = termination { cancellation.record() }
                task.cancel()
            }
            let response = try await streaming.delegate.start(
                task, body: continuation, resumed: streaming.lifetime.end)
            return (
                ResponseBody(chunks: chunks, task: task, cancellation: cancellation, backpressure: nil),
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
    /// delegate. Later ``URLSession/responseBody(for:streaming:)`` calls
    /// throw.
    func invalidate(along others: URLSession...) {
        #if canImport(FoundationNetworking)
            lifetime.invalidate(others + [session])
        #else
            lifetime.invalidate(others)
        #endif
    }
}
