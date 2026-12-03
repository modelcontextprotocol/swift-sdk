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
/// `@unchecked Sendable`: `NSObject` is not `Sendable` on Linux; `policy`
/// and `validator` are immutable `Sendable`, and `chains` is guarded by a `Mutex`.
final class OAuthRedirectGuard: NSObject, URLSessionTaskDelegate, HTTPRedirectDeciding, @unchecked Sendable {
    enum Policy: Sendable {
        /// Follow redirects that pass the URL checks.
        case validated
        /// Follow no redirect: the 3xx response is returned to the caller.
        case none
    }

    private let policy: Policy
    private let validator: OAuthURLValidator
    /// The redirect chain of each task it is the delegate of.
    private let chains = Mutex<[Int: HTTPRedirectChain]>([:])

    init(policy: Policy, validator: OAuthURLValidator = OAuthURLValidator()) {
        self.policy = policy
        self.validator = validator
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // The previous hop, not the first URL of the chain.
        let source = response.url ?? task.currentRequest?.url
        let next = chains.withLock { chains in
            var chain = chains[task.taskIdentifier, default: HTTPRedirectChain()]
            defer { chains[task.taskIdentifier] = chain }
            return self.request(redirectedTo: request, original: task.originalRequest, from: source, chain: &chain)
        }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        chains.withLock { $0[task.taskIdentifier] = nil }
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
        if OAuthURLValidator.isLoopbackHost(host),
            !(sourceComponents?.host.map { OAuthURLValidator.isLoopbackHost($0) } ?? false)
        {
            return false
        }
        if scheme == OAuthURLScheme.https { return true }
        return scheme == OAuthURLScheme.http && sourceComponents?.scheme?.lowercased() == OAuthURLScheme.http
            && OAuthLoopbackHost.isLoopback(host)
    }
}

extension URLSession {
    /// `data(for:)` with the redirect checks of ``OAuthRedirectGuard``.
    ///
    /// swift-corelibs-foundation has no per-task delegates: there the request
    /// runs in a session with this session's configuration, without its URL
    /// cache, and the guard as its delegate.
    func oauthData(
        for request: URLRequest, redirects policy: OAuthRedirectGuard.Policy,
        validator: OAuthURLValidator
    ) async throws -> (Data, URLResponse) {
        var request = request
        let (strippedConfiguration, credentials) = HTTPRedirect.separatingCredentials(of: configuration)
        HTTPRedirect.addingCredentials(credentials, to: &request)
        #if canImport(FoundationNetworking)
            let guarded = URLSession(
                configuration: strippedConfiguration.withoutURLCache(),
                delegate: OAuthRedirectGuard(policy: policy, validator: validator),
                delegateQueue: nil)
            defer { guarded.finishTasksAndInvalidate() }
            return try await guarded.data(for: request.addingAdditionalHeaders(of: strippedConfiguration))
        #else
            let guardDelegate = OAuthRedirectGuard(policy: policy, validator: validator)
            guard !credentials.isEmpty else {
                return try await data(for: request, delegate: guardDelegate)
            }
            let sessionDelegate = ForwardingSessionDelegate(forwardingTo: delegate)
            let fetchSession = URLSession(
                configuration: strippedConfiguration, delegate: sessionDelegate, delegateQueue: delegateQueue)
            let result: Result<(Data, URLResponse), any Error>
            do {
                result = .success(try await fetchSession.data(for: request, delegate: guardDelegate))
            } catch {
                result = .failure(error)
            }
            await sessionDelegate.invalidate(fetchSession)
            return try result.get()
        #endif
    }
}
