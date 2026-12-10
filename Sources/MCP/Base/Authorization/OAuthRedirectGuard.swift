import Foundation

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
                try await Task.sleep(for: AsyncSleeper.clamp(timeout))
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
        let guardDelegate = OAuthRedirectGuard(policy: policy, validator: validator)
        let streamByteCap: Int?
        if let maximumResponseBytes {
            let maxBytes = max(0, maximumResponseBytes)
            streamByteCap = maxBytes == .max ? nil : maxBytes + 1
        } else {
            streamByteCap = 0
        }
        return try await withStreamedResponse(
            for: request, redirects: guardDelegate, maximumBytes: streamByteCap
        ) { body, response in
            guard let maximumResponseBytes else {
                return (Data(), response)
            }
            if let http = response as? HTTPURLResponse, (300..<400).contains(http.statusCode) {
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
        }
    }
}
