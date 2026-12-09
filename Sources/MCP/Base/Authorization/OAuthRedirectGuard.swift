import Foundation
import Synchronization

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Checks the HTTP redirects of OAuth and server card requests (SSRF
/// protection).
///
/// Discovery requests may follow a redirect to an `https` URL (or a loopback
/// `http` URL, when the previous hop was loopback `http`) whose host is not
/// a private IP literal, and to a loopback host only from a loopback host.
/// Token and registration requests carry credentials and follow no redirects.
/// A followed redirect keeps credentials as ``HTTPRedirect`` says.
struct OAuthRedirectGuard: HTTPRedirectDeciding {
    enum Policy: Sendable {
        /// Follow redirects that pass the URL checks.
        case validated
        /// Follow no redirect: the 3xx response is returned to the caller.
        case none
    }

    private let policy: Policy
    private let validator: OAuthURLPolicy

    init(policy: Policy, validator: OAuthURLPolicy = OAuthURLPolicy()) {
        self.policy = policy
        self.validator = validator
    }

    func request(
        redirectedTo proposed: URLRequest, by response: HTTPURLResponse, original: URLRequest?,
        chain: inout HTTPRedirectChain
    ) async -> URLRequest? {
        request(redirectedTo: proposed, original: original, from: response.url, chain: &chain)
    }

    /// The request to send for the redirect URLSession proposes, `proposed`,
    /// from the URL `source` that answered with it, in a chain that started
    /// with `original`: `proposed` with the credentials ``HTTPRedirect``
    /// keeps, or `nil` when the policy doesn't follow it.
    func request(
        redirectedTo proposed: URLRequest, original: URLRequest?, from source: URL?,
        chain: inout HTTPRedirectChain
    ) -> URLRequest? {
        guard allows(from: source, to: proposed.url) else { return nil }
        return HTTPRedirect.request(redirectedTo: proposed, original: original, from: source, chain: &chain).request
    }

    /// Whether a redirect from `source` to `target` may be followed.
    func allows(from source: URL?, to target: URL?) -> Bool {
        guard policy == .validated, let target,
            let components = URLComponents(url: target, resolvingAgainstBaseURL: false),
            let scheme = components.scheme?.lowercased(),
            let host = components.host?.lowercased(), !host.isEmpty
        else { return false }
        if validator.isPrivateIPHost(host) { return false }
        let sourceComponents = source.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        // A remote server must not send the client to services on this machine.
        if OAuthURLPolicy.isLoopbackHost(host),
            !(sourceComponents?.host.map { OAuthURLPolicy.isLoopbackHost($0) } ?? false)
        {
            return false
        }
        if scheme == OAuthURLScheme.https { return true }
        return scheme == OAuthURLScheme.http && sourceComponents?.scheme?.lowercased() == OAuthURLScheme.http
            && OAuthLoopbackHost.isLoopback(host)
    }
}

/// Bounds on each OAuth HTTP fetch (discovery, dynamic client registration,
/// headless authorization requests, token requests, and token exchange).
///
/// `@TaskLocal` storage lets tests override the defaults for one task tree
/// without interfering with concurrent suites.
enum OAuthFetchLimits {
    /// Default total wall-clock timeout for a single OAuth HTTP fetch,
    /// covering redirects, response headers, and response body.
    static let defaultTimeout: Duration = .seconds(30)

    /// Default total wall-clock timeout across a multi-candidate OAuth metadata
    /// discovery loop (all candidate URLs combined).
    static let defaultDiscoveryTimeout: Duration = .seconds(60)

    /// Default response body limit (1 MiB) for OAuth metadata, registration,
    /// and token responses.
    static let defaultMaximumResponseBytes = 1 << 20

    /// Maximum number of untrusted `authorization_servers` entries probed from
    /// a discovered protected resource metadata document.
    static let maxAuthorizationServerCandidates = 16

    @TaskLocal static var timeout: Duration = defaultTimeout
    @TaskLocal static var discoveryTimeout: Duration = defaultDiscoveryTimeout
    @TaskLocal static var maximumResponseBytes: Int = defaultMaximumResponseBytes

    static func timedOutError(after timeout: Duration) -> URLError {
        URLError(
            .timedOut,
            userInfo: [
                NSLocalizedDescriptionKey: "OAuth HTTP request timed out after \(timeout)"
            ]
        )
    }

    static func responseTooLargeError(limit: Int) -> URLError {
        URLError(
            .dataLengthExceedsMaximum,
            userInfo: [
                NSLocalizedDescriptionKey: "OAuth HTTP response body exceeded maximum size of \(limit) bytes"
            ]
        )
    }

    static func validateDeclaredResponseLength(_ response: URLResponse, maximumResponseBytes: Int) throws {
        let maxBytes = max(0, maximumResponseBytes)
        guard maxBytes < .max else { return }
        if response.expectedContentLength > Int64(maxBytes) {
            throw responseTooLargeError(limit: maxBytes)
        }
        if let http = response as? HTTPURLResponse,
            let contentLengthHeader = http.value(forHTTPHeaderField: "Content-Length"),
            let contentLength = Int64(contentLengthHeader.trimmingCharacters(in: .whitespaces)),
            contentLength > Int64(maxBytes)
        {
            throw responseTooLargeError(limit: maxBytes)
        }
    }
}

extension URLSession {
    /// Fetches `request` with the redirect checks of ``OAuthRedirectGuard``,
    /// a bounded total wall-clock `timeout`, and a bounded response body size
    /// (`maximumResponseBytes`).
    ///
    /// Aborts oversized responses while streaming instead of buffering
    /// unboundedly in memory, resolves declined `3xx` redirects on Apple
    /// platforms as soon as headers arrive without buffering their bodies,
    /// and races the entire fetch against `timeout` so a slowloris server
    /// trickling bytes cannot hang the authorizer indefinitely.
    ///
    /// On `swift-corelibs-foundation` (Linux), a `3xx` response body may be
    /// buffered until EOF before headers are delivered; `timeout` bounds that
    /// wait as well.
    func oauthData(
        for request: URLRequest,
        redirects policy: OAuthRedirectGuard.Policy,
        validator: OAuthURLPolicy,
        timeout: Duration = OAuthFetchLimits.timeout,
        maximumResponseBytes: Int = OAuthFetchLimits.maximumResponseBytes
    ) async throws -> (Data, URLResponse) {
        try await oauthPerform(
            for: request,
            redirects: policy,
            validator: validator,
            timeout: timeout,
            maximumResponseBytes: maximumResponseBytes
        )
    }

    /// Sends `request` with the redirect checks of ``OAuthRedirectGuard`` and a
    /// bounded total wall-clock `timeout`, returning the `URLResponse` as soon
    /// as response headers arrive (including declined `3xx` redirects on Apple
    /// platforms) and immediately cancelling the response body.
    ///
    /// On `swift-corelibs-foundation` (Linux), a `3xx` response body
    /// may be buffered until EOF before headers are delivered; `timeout` bounds
    /// that wait as well.
    func oauthResponse(
        for request: URLRequest,
        redirects policy: OAuthRedirectGuard.Policy,
        validator: OAuthURLPolicy,
        timeout: Duration = OAuthFetchLimits.timeout
    ) async throws -> URLResponse {
        let (_, response) = try await oauthPerform(
            for: request,
            redirects: policy,
            validator: validator,
            timeout: timeout,
            maximumResponseBytes: nil
        )
        return response
    }

    private func oauthPerform(
        for request: URLRequest,
        redirects policy: OAuthRedirectGuard.Policy,
        validator: OAuthURLPolicy,
        timeout: Duration,
        maximumResponseBytes: Int?
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        if timeout <= .zero {
            throw OAuthFetchLimits.timedOutError(after: timeout)
        }
        return try await withThrowingTaskGroup(of: (Data, URLResponse)?.self) { group in
            group.addTask {
                try await self.oauthDataStreamed(
                    for: request,
                    redirects: policy,
                    validator: validator,
                    maximumResponseBytes: maximumResponseBytes
                )
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            defer { group.cancelAll() }

            do {
                guard let first = try await group.next() else {
                    throw CancellationError()
                }
                if let result = first {
                    group.cancelAll()
                    return result
                }
                group.cancelAll()
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw OAuthFetchLimits.timedOutError(after: timeout)
            } catch {
                group.cancelAll()
                if Task.isCancelled, (error is CancellationError || (error as? URLError)?.code == .cancelled) {
                    throw CancellationError()
                }
                throw error
            }
        }
    }

    private func oauthDataStreamed(
        for request: URLRequest,
        redirects policy: OAuthRedirectGuard.Policy,
        validator: OAuthURLPolicy,
        maximumResponseBytes: Int?
    ) async throws -> (Data, URLResponse) {
        var request = request
        let (strippedConfiguration, credentials) = HTTPRedirect.separatingCredentials(of: configuration)
        HTTPRedirect.addingCredentials(credentials, to: &request)
        let guardDelegate = OAuthRedirectGuard(policy: policy, validator: validator)
        #if canImport(FoundationNetworking)
            return try await oauthLoad(
                request,
                using: self,
                configuration: strippedConfiguration,
                redirects: guardDelegate,
                maximumResponseBytes: maximumResponseBytes
            )
        #else
            guard !credentials.isEmpty else {
                return try await oauthLoad(
                    request,
                    using: self,
                    configuration: strippedConfiguration,
                    redirects: guardDelegate,
                    maximumResponseBytes: maximumResponseBytes
                )
            }
            let sessionDelegate = ForwardingSessionDelegate(forwardingTo: delegate)
            let fetchSession = URLSession(
                configuration: strippedConfiguration,
                delegate: sessionDelegate,
                delegateQueue: delegateQueue
            )
            let result: Result<(Data, URLResponse), any Error>
            do {
                result = .success(
                    try await oauthLoad(
                        request,
                        using: fetchSession,
                        configuration: strippedConfiguration,
                        redirects: guardDelegate,
                        maximumResponseBytes: maximumResponseBytes
                    )
                )
            } catch {
                result = .failure(error)
            }
            await sessionDelegate.invalidate(fetchSession)
            return try result.get()
        #endif
    }

    private func oauthLoad(
        _ request: URLRequest,
        using session: URLSession,
        configuration: URLSessionConfiguration,
        redirects: OAuthRedirectGuard,
        maximumResponseBytes: Int?
    ) async throws -> (Data, URLResponse) {
        #if !canImport(FoundationNetworking)
            let task = session.dataTask(with: request)
            let taskDelegate = OAuthTaskDelegate(
                redirects: redirects,
                maximumResponseBytes: maximumResponseBytes
            )
            task.delegate = taskDelegate
            return try await taskDelegate.start(task)
        #else
            let streaming = StreamingSession(configuration: configuration, redirects: redirects)
            defer { streaming.invalidate() }
            let (body, response) = try await session.responseBody(for: request, streaming: streaming)
            defer { body.cancel() }

            guard let maximumResponseBytes else {
                return (Data(), response)
            }

            let maxBytes = max(0, maximumResponseBytes)
            try OAuthFetchLimits.validateDeclaredResponseLength(response, maximumResponseBytes: maxBytes)

            let readLimit = maxBytes == .max ? .max : maxBytes + 1
            let data = try await body.collect(limit: readLimit)
            guard data.count <= maxBytes else {
                throw OAuthFetchLimits.responseTooLargeError(limit: maxBytes)
            }
            return (data, response)
        #endif
    }
}

#if !canImport(FoundationNetworking)
    /// Per-task delegate for ``URLSession/oauthData(for:redirects:validator:timeout:maximumResponseBytes:)``
    /// and ``URLSession/oauthResponse(for:redirects:validator:timeout:)`` on Apple platforms.
    ///
    /// When ``OAuthRedirectGuard`` declines a `3xx` redirect, CFNetwork buffers
    /// the entire `3xx` response body before invoking `didReceive response`.
    /// Resolving with `(Data(), response)` and cancelling the task directly from
    /// `willPerformHTTPRedirection` avoids buffering unbounded or slowloris `3xx`
    /// bodies while still enforcing `maximumResponseBytes` incrementally on
    /// non-redirect responses.
    private final class OAuthTaskDelegate: NSObject, URLSessionDataDelegate, Sendable {
        private struct State {
            var continuation: CheckedContinuation<(Data, URLResponse), any Error>?
            var resolved = false
            var earlyResult: Result<(Data, URLResponse), any Error>?
            var response: URLResponse?
            var body = Data()
            var chain = HTTPRedirectChain()
        }

        private let redirects: OAuthRedirectGuard
        /// `nil` for header-only `oauthResponse`; clamped non-negative byte cap for `oauthData`.
        private let maximumResponseBytes: Int?
        private let state = Mutex(State())

        init(redirects: OAuthRedirectGuard, maximumResponseBytes: Int?) {
            self.redirects = redirects
            self.maximumResponseBytes = maximumResponseBytes.map { max(0, $0) }
            super.init()
        }

        func start(_ task: URLSessionDataTask) async throws -> (Data, URLResponse) {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let early: Result<(Data, URLResponse), any Error>? = state.withLock { state in
                        if let result = state.earlyResult {
                            state.earlyResult = nil
                            return result
                        }
                        if Task.isCancelled {
                            state.resolved = true
                            return .failure(CancellationError())
                        }
                        state.continuation = continuation
                        return nil
                    }
                    if let early {
                        task.delegate = nil
                        task.cancel()
                        continuation.resume(with: early)
                        return
                    }
                    task.resume()
                }
            } onCancel: {
                let waiter = self.resolve(with: .failure(CancellationError()))
                task.cancel()
                waiter?.resume(throwing: CancellationError())
            }
        }

        private static func completeLocked(
            _ state: inout State,
            with result: Result<(Data, URLResponse), any Error>
        ) -> CheckedContinuation<(Data, URLResponse), any Error>? {
            state.resolved = true
            state.response = nil
            state.body = Data()
            if let waiter = state.continuation {
                state.continuation = nil
                return waiter
            }
            state.earlyResult = result
            return nil
        }

        private func resolve(
            with result: Result<(Data, URLResponse), any Error>
        ) -> CheckedContinuation<(Data, URLResponse), any Error>? {
            state.withLock { state in
                guard !state.resolved else { return nil }
                return Self.completeLocked(&state, with: result)
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            let source = response.url ?? task.currentRequest?.url
            let decision: (next: URLRequest?, waiter: CheckedContinuation<(Data, URLResponse), any Error>?) =
                state.withLock { state in
                    guard !state.resolved else { return (nil, nil) }
                    if let next = redirects.request(
                        redirectedTo: request,
                        original: task.originalRequest,
                        from: source,
                        chain: &state.chain
                    ) {
                        return (next, nil)
                    }
                    return (nil, Self.completeLocked(&state, with: .success((Data(), response))))
                }
            if let next = decision.next {
                completionHandler(next)
                return
            }
            task.cancel()
            completionHandler(nil)
            decision.waiter?.resume(returning: (Data(), response))
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            guard let maxBytes = maximumResponseBytes else {
                let waiter = resolve(with: .success((Data(), response)))
                completionHandler(.cancel)
                waiter?.resume(returning: (Data(), response))
                return
            }

            do {
                try OAuthFetchLimits.validateDeclaredResponseLength(response, maximumResponseBytes: maxBytes)
            } catch {
                let waiter = resolve(with: .failure(error))
                completionHandler(.cancel)
                waiter?.resume(throwing: error)
                return
            }

            let outcome: (
                disposition: URLSession.ResponseDisposition,
                waiter: CheckedContinuation<(Data, URLResponse), any Error>?,
                error: (any Error)?
            ) = state.withLock { state in
                guard !state.resolved else { return (.cancel, nil, nil) }
                if state.response != nil {
                    // A second response would append its body to the first one's.
                    let error = URLError(.badServerResponse)
                    return (.cancel, Self.completeLocked(&state, with: .failure(error)), error)
                }
                state.response = response
                return (.allow, nil, nil)
            }

            completionHandler(outcome.disposition)
            if let waiter = outcome.waiter, let error = outcome.error {
                waiter.resume(throwing: error)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard let maxBytes = maximumResponseBytes, !data.isEmpty else { return }

            let overflow: (waiter: CheckedContinuation<(Data, URLResponse), any Error>?, error: URLError)? =
                state.withLock { state in
                    guard !state.resolved else { return nil }
                    if data.count > maxBytes - state.body.count {
                        let error = OAuthFetchLimits.responseTooLargeError(limit: maxBytes)
                        return (Self.completeLocked(&state, with: .failure(error)), error)
                    }
                    if state.body.isEmpty {
                        state.body = data
                    } else {
                        state.body.append(data)
                    }
                    return nil
                }

            if let overflow {
                dataTask.cancel()
                overflow.waiter?.resume(throwing: overflow.error)
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: (any Error)?
        ) {
            let resolution: (
                waiter: CheckedContinuation<(Data, URLResponse), any Error>?,
                result: Result<(Data, URLResponse), any Error>
            )? = state.withLock { state in
                guard !state.resolved else { return nil }
                let result: Result<(Data, URLResponse), any Error>
                if let error {
                    result = .failure(error)
                } else if maximumResponseBytes != nil, let response = state.response {
                    result = .success((state.body, response))
                } else {
                    result = .failure(URLError(.badServerResponse))
                }
                return (Self.completeLocked(&state, with: result), result)
            }
            if let resolution {
                resolution.waiter?.resume(with: resolution.result)
            }
        }
    }
#endif
