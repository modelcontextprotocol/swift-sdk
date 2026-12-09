import Foundation
import Logging
import Synchronization

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Decides the HTTP redirects of a request sent through ``StreamingSession``.
///
/// On Apple platforms a ``DarwinStreamingTaskDelegate`` asks the conformer for
/// each redirect of one request. On swift-corelibs-foundation
/// ``URLSession/responseBody(for:streaming:)`` follows each redirect itself
/// and asks the conformer: that platform sends no body after a redirect it
/// follows, and traps when a delegate answers after the task was cancelled.
protocol HTTPRedirectDeciding: Sendable {
    /// The request to send for the redirect `response` asks for, given the
    /// request URLSession proposes and the first request of the chain, or
    /// `nil` not to follow it: the 3xx response is then the response.
    /// `chain` records what the chain did with the credentials.
    func request(
        redirectedTo proposed: URLRequest, by response: HTTPURLResponse, original: URLRequest?,
        chain: inout HTTPRedirectChain
    ) async -> URLRequest?
}

/// What the redirects of one request did with its credentials.
struct HTTPRedirectChain: Sendable {
    /// The target of the first hop to another origin: from there on the
    /// chain carries no credentials, also on a hop back to the origin.
    var leftOrigin: URL?
    /// Why a redirect to the same origin was not followed: the error of the
    /// authorizer's headers for its target.
    var failure: (any Error)?
    /// The `Authorization` header of the last redirect hop the policy
    /// followed: `.some(nil)` when that hop carried none, `nil` when no
    /// redirect was followed.
    var sentAuthorization: String??
    /// The `Mcp-Session-Id` header of the last redirect hop the policy
    /// followed: `.some(nil)` when that hop carried none, `nil` when no
    /// redirect was followed.
    var sentSessionID: String??
}

/// The credentials of a request across an HTTP redirect, as the Fetch
/// standard, curl, Go and Python requests treat them.
///
/// While every hop stays on the origin of the first request (RFC 6454 §4:
/// scheme, host and port), a redirect keeps its `Authorization`,
/// `Proxy-Authorization`, `Cookie` and `Mcp-Session-Id`. A hop to another
/// origin, including from `https` to `http` on the same host, carries none
/// of them (RFC 9110 §15.4 asks a client that follows a redirect to consider
/// removing such fields), and neither does any later hop, back to the origin
/// included. `DPoP` is dropped on every redirect: a proof names the URL and
/// method it was made for (RFC 9449 §4.2, `htu` and `htm`).
///
/// URLSession on Apple platforms removes `Authorization` and
/// `Proxy-Authorization` from every redirect; swift-corelibs-foundation
/// keeps every header. Cookies URLSession takes from its cookie storage are
/// not headers of the request: the platform adds them to each hop for that
/// hop's URL.
enum HTTPRedirect {
    /// The headers that only the origin they were sent to may receive.
    static let credentialHeaders = [
        HTTPHeaderName.authorization, "Proxy-Authorization", "Cookie", HTTPHeaderName.sessionID,
    ]

    /// The credential headers, and `DPoP`, which no redirect carries.
    static let removedHeaders = credentialHeaders + [HTTPHeaderName.dpop]

    /// `proposed`, the request URLSession proposes for a redirect from
    /// `source`, with the credentials of `original`, the first request of
    /// the chain, while `chain` hasn't left its origin and `source` and the
    /// target are on it; without credentials otherwise, recording in `chain`
    /// where it left. Never with a `DPoP` header.
    static func request(
        redirectedTo proposed: URLRequest, original: URLRequest?, from source: URL?,
        chain: inout HTTPRedirectChain
    ) -> (request: URLRequest, isSameOrigin: Bool) {
        var request = proposed
        for name in removedHeaders {
            request.setValue(nil, forHTTPHeaderField: name)
        }
        guard chain.leftOrigin == nil, let original, let origin = original.url, let target = proposed.url,
            let source,
            DefaultOAuthMetadataDiscovery.haveSameOrigin(target, origin),
            DefaultOAuthMetadataDiscovery.haveSameOrigin(source, origin)
        else {
            if chain.leftOrigin == nil { chain.leftOrigin = proposed.url ?? source }
            return (request, false)
        }
        for name in credentialHeaders {
            request.setValue(original.value(forHTTPHeaderField: name), forHTTPHeaderField: name)
        }
        return (request, true)
    }

    /// Why a redirect from `source` to `target` is not followed at all, or
    /// `nil` when it may be:
    /// - a target that is not an `http` or `https` URL with a host (the Fetch
    ///   standard's HTTP-redirect fetch, step 6),
    /// - a target on a loopback or unspecified host
    ///   (``OAuthURLPolicy/isLoopbackOrUnspecifiedHost(_:)``, including
    ///   non-canonical IPv4 spellings and embedded IPv6 forms) when `source`
    ///   is not itself on one,
    /// - a hop from `https` to `http`, even on a loopback host, which would
    ///   resend the request and a 307 or 308 body without TLS, and
    /// - a hop from a loopback or unspecified host to `http` on a host that
    ///   is not a canonical loopback host (`localhost`, `127.0.0.1`, `::1`),
    ///   which would send them off the machine without TLS.
    static func refusal(of target: URL?, from source: URL?) -> String? {
        guard let target, let components = URLComponents(url: target, resolvingAgainstBaseURL: false),
            let scheme = components.scheme?.lowercased(),
            scheme == OAuthURLScheme.http || scheme == OAuthURLScheme.https,
            let targetHost = components.host?.lowercased(), !targetHost.isEmpty
        else { return "its target is not an http or https URL" }
        let sourceComponents = source.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        let sourceScheme = sourceComponents?.scheme?.lowercased()
        let sourceHost = sourceComponents?.host
        let sourceIsLoopback = sourceHost.map { OAuthURLPolicy.isLoopbackOrUnspecifiedHost($0) } ?? false
        if OAuthURLPolicy.isLoopbackOrUnspecifiedHost(targetHost), !sourceIsLoopback {
            return "it goes to a loopback host from a host that is not a loopback host"
        }
        guard scheme == OAuthURLScheme.http else { return nil }
        if sourceScheme == OAuthURLScheme.https {
            return "it goes from https to http"
        }
        if !OAuthLoopbackHost.isLoopback(targetHost) {
            // Already in clear text off the machine: follow only from non-loopback http.
            if sourceScheme == OAuthURLScheme.http, let sourceHost, !sourceHost.isEmpty, !sourceIsLoopback {
                return nil
            }
            return "it goes from a loopback host to http on a host that is not a loopback host"
        }
        return nil
    }

    /// A copy of `configuration` without the ``removedHeaders`` of its
    /// `httpAdditionalHeaders`, in any case, and those headers; `configuration`
    /// itself when it has none.
    ///
    /// URLSession adds the configuration's headers to every request it sends,
    /// each redirect included, so they would reach any origin. Set on the
    /// request instead (``addingCredentials(_:to:)``), they follow the rule
    /// of ``request(redirectedTo:original:from:chain:)``.
    static func separatingCredentials(
        of configuration: URLSessionConfiguration
    ) -> (configuration: URLSessionConfiguration, credentials: [String: String]) {
        guard let additional = configuration.httpAdditionalHeaders else { return (configuration, [:]) }
        let names = Set(removedHeaders.map { $0.lowercased() })
        var kept: [AnyHashable: Any] = [:]
        var credentials: [String: String] = [:]
        for (key, value) in additional {
            if let name = key as? String, names.contains(name.lowercased()), let value = value as? String {
                credentials[name] = value
            } else {
                kept[key] = value
            }
        }
        guard !credentials.isEmpty else { return (configuration, [:]) }
        let copy = configuration.copy() as! URLSessionConfiguration
        copy.httpAdditionalHeaders = kept
        return (copy, credentials)
    }

    /// Sets each of `credentials` that `request` doesn't set itself: as in
    /// URLSession, a request's header wins over the configuration's.
    static func addingCredentials(_ credentials: [String: String], to request: inout URLRequest) {
        for (name, value) in credentials where request.value(forHTTPHeaderField: name) == nil {
            request.setValue(value, forHTTPHeaderField: name)
        }
    }

    /// The request swift-corelibs-foundation proposes for the redirect
    /// `response` to `request` asks for, with the body of `request` for 307
    /// and 308 (RFC 9110 §15.4.8, §15.4.9), which that platform drops; `nil`
    /// for a response that is not a redirect (301, 302, 303, 307 or 308).
    static func proposedRequest(after request: URLRequest, response: HTTPURLResponse) -> URLRequest? {
        guard let location = response.value(forHTTPHeaderField: "Location"),
            let target = URL(string: location, relativeTo: response.url ?? request.url)?.absoluteURL
        else { return nil }
        var proposed = request
        let method = request.httpMethod?.uppercased() ?? "GET"
        switch response.statusCode {
        case 301...302 where method == "POST",
            303 where method != "GET" && method != "HEAD":
            // RFC 9110 §15.4.2-§15.4.4, Fetch HTTP-redirect fetch step 12.
            proposed.httpMethod = "GET"
            proposed.httpBody = nil
            for name in ["Content-Type", "Content-Length", "Content-Encoding", "Content-Language", "Content-Location"] {
                proposed.setValue(nil, forHTTPHeaderField: name)
            }
        case 301...303, 307...308:
            break
        default:
            return nil
        }
        proposed.setValue(nil, forHTTPHeaderField: "Host")
        proposed.url = target
        return proposed
    }
}

#if !canImport(FoundationNetworking)
    /// The delegate of a temporary `URLSession` made on Apple platforms to
    /// drop credential headers from `httpAdditionalHeaders`: it passes each
    /// call to the delegate of the caller's session, such as a server trust
    /// challenge or a task's metrics, except the end of the temporary session,
    /// which the caller didn't make.
    final class ForwardingSessionDelegate: NSObject, URLSessionDelegate, Sendable {
        private let target: (any URLSessionDelegate)?
        private let end = Mutex<(ended: Bool, waiter: CheckedContinuation<Void, Never>?)>((false, nil))

        init(forwardingTo target: (any URLSessionDelegate)?) {
            self.target = target
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || (target?.responds(to: selector) ?? false)
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            target?.responds(to: selector) == true ? target : nil
        }

        func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
            let waiter = end.withLock { state in
                state.ended = true
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume()
        }

        /// Cancels the tasks of `session`, whose delegate this is, and
        /// invalidates it; returns once its delegate calls have ended.
        func invalidate(_ session: URLSession) async {
            session.invalidateAndCancel()
            await withCheckedContinuation { continuation in
                let ended = end.withLock { state in
                    if !state.ended { state.waiter = continuation }
                    return state.ended
                }
                if ended { continuation.resume() }
            }
        }
    }
#endif

extension URLSession {
    /// Runs `operation` with credential headers separated from `configuration`
    /// onto `request`, so a redirect to another origin drops them.
    ///
    /// On Apple platforms, when `configuration.httpAdditionalHeaders` carries
    /// credential headers, creates a temporary `URLSession` with the stripped
    /// configuration and a ``ForwardingSessionDelegate`` and invalidates it
    /// before returning (even when `operation` throws or the task is
    /// cancelled). On `swift-corelibs-foundation`, the caller's
    /// ``StreamingSession`` uses the stripped `configuration` directly.
    private func withSeparatedCredentials<T>(
        for request: URLRequest,
        _ operation: (URLRequest, URLSession, URLSessionConfiguration) async throws -> T
    ) async throws -> T {
        var request = request
        let (strippedConfiguration, credentials) = HTTPRedirect.separatingCredentials(of: configuration)
        HTTPRedirect.addingCredentials(credentials, to: &request)
        #if canImport(FoundationNetworking)
            return try await operation(request, self, strippedConfiguration)
        #else
            guard !credentials.isEmpty else {
                return try await operation(request, self, strippedConfiguration)
            }
            let sessionDelegate = ForwardingSessionDelegate(forwardingTo: delegate)
            let fetchSession = URLSession(
                configuration: strippedConfiguration,
                delegate: sessionDelegate,
                delegateQueue: delegateQueue
            )
            let result: Result<T, any Error>
            do {
                result = .success(try await operation(request, fetchSession, strippedConfiguration))
            } catch {
                result = .failure(error)
            }
            await sessionDelegate.invalidate(fetchSession)
            return try result.get()
        #endif
    }

    #if !canImport(FoundationNetworking)
        /// Runs `operation` with credential headers separated from `configuration`
        /// onto `request`, passing a `URLSession` whose `httpAdditionalHeaders`
        /// carry no credential headers so a redirect to another origin drops them.
        ///
        /// When `configuration.httpAdditionalHeaders` carries credential headers,
        /// creates a temporary `URLSession` with the stripped configuration and a
        /// ``ForwardingSessionDelegate`` and invalidates it before returning (even
        /// when `operation` throws or the task is cancelled).
        func withSeparatedCredentials<T>(
            for request: URLRequest,
            _ operation: (URLRequest, URLSession) async throws -> T
        ) async throws -> T {
            try await withSeparatedCredentials(for: request) { request, session, _ in
                try await operation(request, session)
            }
        }
    #endif

    /// Streams `request` with credential separation, `redirects` validation,
    /// and deterministic ``StreamingSession`` and ``ResponseBody`` teardown,
    /// passing the opened `(ResponseBody, URLResponse)` to `bodyHandler`.
    func withStreamedResponse<T>(
        for request: URLRequest,
        redirects: any HTTPRedirectDeciding,
        _ bodyHandler: (ResponseBody, URLResponse) async throws -> T
    ) async throws -> T {
        try await withSeparatedCredentials(for: request) { request, session, configuration in
            let streaming = StreamingSession(configuration: configuration, redirects: redirects)
            defer { streaming.invalidate() }
            let (body, response) = try await session.responseBody(for: request, streaming: streaming)
            defer { body.cancel() }
            return try await bodyHandler(body, response)
        }
    }
}

/// The redirects of ``HTTPClientTransport``'s requests: every redirect to an
/// `http` or `https` URL is followed, except one to a loopback host from a
/// remote host, one from `https` to `http`, or one from a loopback host to
/// `http` on a host that is not a loopback host
/// (``HTTPRedirect/refusal(of:from:)``), with the credentials
/// ``HTTPRedirect`` keeps.
///
/// With an authorizer, a redirect to the same origin gets the headers the
/// transport would send to its target: `authorize` checks the URL and asks
/// the authorizer, which makes a DPoP proof for the target. Its headers
/// replace the first request's `Authorization`: when it has none for the
/// target, the hop has none, so a DPoP-bound token is never sent without a
/// proof (RFC 9449 §7.1). When it fails, the redirect is not followed, the
/// error is logged, and the chain records it for the transport to throw.
/// The authorizer is asked while the request is in flight, and cancelling
/// the request cancels the call.
final class HTTPClientRedirects: HTTPRedirectDeciding {
    /// The authorization headers of a request to a URL with a method.
    typealias Authorize = @Sendable (_ url: URL, _ method: String) async throws -> [String: String]

    private let authorize: Authorize?
    private let logger: Logger?

    /// A policy that asks `authorize` for the headers of a redirect to the
    /// same origin, and logs to `logger` the redirects it can't authorize;
    /// without `authorize`, the request's credentials are kept.
    init(authorize: Authorize?, logger: Logger? = nil) {
        self.authorize = authorize
        self.logger = logger
    }

    func request(
        redirectedTo proposed: URLRequest, by response: HTTPURLResponse, original: URLRequest?,
        chain: inout HTTPRedirectChain
    ) async -> URLRequest? {
        if let refusal = HTTPRedirect.refusal(of: proposed.url, from: response.url) {
            logger?.warning(
                "Redirect not followed: \(refusal)",
                metadata: ["target": "\(proposed.url.map { OAuthURLPolicy.redacted($0) } ?? "none")"])
            return nil
        }
        var (request, isSameOrigin) = HTTPRedirect.request(
            redirectedTo: proposed, original: original, from: response.url, chain: &chain)
        guard isSameOrigin, let authorize, let url = request.url else {
            chain.sentAuthorization = .some(request.value(forHTTPHeaderField: HTTPHeaderName.authorization))
            chain.sentSessionID = .some(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
            return request
        }
        // The authorizer's headers are the hop's authorization, none included.
        request.setValue(nil, forHTTPHeaderField: HTTPHeaderName.authorization)
        do {
            for (name, value) in try await authorize(url, request.httpMethod ?? "GET") {
                request.setValue(value, forHTTPHeaderField: name)
            }
        } catch {
            if !(error is CancellationError) {
                logger?.warning(
                    "Redirect not followed: no authorization headers for its target",
                    metadata: [
                        "target": "\(OAuthURLPolicy.redacted(url))",
                        "error": "\(error.localizedDescription)",
                    ])
            }
            chain.failure = error
            return nil
        }
        chain.sentAuthorization = .some(request.value(forHTTPHeaderField: HTTPHeaderName.authorization))
        chain.sentSessionID = .some(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
        return request
    }
}
