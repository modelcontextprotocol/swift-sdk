#if HTTPClient
import Foundation
import Synchronization

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// MARK: - HTTPClientAuthorizer Protocol

/// The authorization that ``HTTPClientTransport`` applies to its requests.
///
/// Use the built-in ``OAuthAuthorizer`` for MCP authorization (OAuth 2.1), or
/// implement this protocol for another token source. A class, a struct or an actor
/// can conform; an actor declares ``maximumAuthorizationAttempts`` `nonisolated`.
///
/// For each POST and each GET stream, the transport requires its endpoint to be
/// `https`, or `http` on a loopback host, without a fragment, and otherwise fails
/// the request with ``MCPError/transportError(_:)`` wrapping
/// ``OAuthAuthorizationError/insecureEndpoint``
/// (``OAuthAuthorizationError/invalidResourceURI`` for a fragment) before it
/// calls the authorizer. Then it calls ``prepare(for:session:)``, builds the
/// request, runs its `requestModifier`, checks the final URL in the same way, and
/// sets the headers of
/// ``authorizationHeaders(for:method:)``. It passes the headers of every response to
/// ``didReceiveResponse(headers:for:)``. On a `401` or `403` it calls
/// ``handleChallenge(_:session:)`` and retries the request while the result says
/// so, up to ``maximumAuthorizationAttempts`` total attempts (the initial request plus
/// up to `maximumAuthorizationAttempts - 1` retries).
///
/// The transport follows redirects. For a redirect to the same origin (scheme, host
/// and port) it calls ``authorizationHeaders(for:method:)`` again, with the target URL
/// and the method of the redirected request, while the request is in flight; the
/// redirected request has no `Authorization` when that call returns none. That call
/// is part of the request: its time counts against
/// ``Client/Configuration/discoveryTimeout``, ``Client/Configuration/connectTimeout``,
/// ``Client/Configuration/requestTimeout``, and `RequestHandle.value(timeout:)`, and
/// cancelling the request cancels it.
/// An error it throws stops the redirect and fails the request like any other error
/// of the authorizer. A redirect to another origin gets no credentials, and neither
/// does any later hop, one back to the origin included; a `401` or `403` it leads to
/// is not passed to ``handleChallenge(_:session:)``: the request fails with
/// ``OAuthAuthorizationError/protectedResourceMismatch``.
///
/// The ``Client`` timeouts of a request do not count these calls, except during a
/// redirect. A request sent on the `session` they get has the idle timeout of the
/// transport's configuration, 3600 seconds by default: set its `timeoutInterval` to
/// end it sooner.
///
/// Requests of one transport run concurrently, so these methods are called from
/// several tasks at once. An error thrown by any of them fails the request with
/// ``MCPError/transportError(_:)``; a `CancellationError` is thrown as is.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization
public protocol HTTPClientAuthorizer: Sendable {
    /// The maximum number of total attempts ``HTTPClientTransport`` makes for one
    /// request, including the initial attempt (`1` allows no non-nonce retry; `3`
    /// allows the initial attempt plus up to `2` retries).
    ///
    /// A retry that ``HTTPChallengeResult/isDPoPNonceRetry`` marks is not counted.
    var maximumAuthorizationAttempts: Int { get }

    /// Prepares the authorization of a request to `endpoint`, before the request is built.
    ///
    /// Renew a token here that is about to expire. The request fails with an error
    /// thrown here; an implementation that renews ahead of time ignores a failed
    /// renewal, and the `401` path recovers.
    ///
    /// The transport checks `endpoint` first: it refuses to authorize requests to an
    /// endpoint that is neither `https` nor `http` on a loopback host, or that has a
    /// fragment, and fails them without calling this method, so an implementation
    /// doesn't repeat the check. The default does nothing.
    ///
    /// - Parameters:
    ///   - endpoint: The MCP endpoint the request goes to.
    ///   - session: The `URLSession` for token requests.
    /// - Throws: An error of the implementation, which fails the request.
    func prepare(for endpoint: URL, session: URLSession) async throws

    /// Returns the headers that authorize a request, empty when no valid token is available.
    ///
    /// Called for every request, after the `requestModifier`, with the final URL and
    /// method, and for each redirect of it to the same origin, with the target URL and
    /// the method of the redirected request. The returned headers replace any of the
    /// same name.
    ///
    /// - Parameters:
    ///   - url: The request URL.
    ///   - method: The HTTP method, such as `POST` or `GET`.
    /// - Returns: `Authorization` (`Bearer <token>` or `DPoP <token>`) and, for a
    ///   DPoP-bound token, a `DPoP` proof (RFC 9449 §4, §7.1).
    /// - Throws: An error of the implementation, such as one of its token storage or
    ///   its signing key, which fails the request.
    func authorizationHeaders(for url: URL, method: String) async throws -> [String: String]

    /// Answers an authorization challenge, and says whether to send the request again.
    ///
    /// Obtain a token here so that the next ``authorizationHeaders(for:method:)``
    /// returns it. Compare ``HTTPAuthorizationChallenge/sentAuthorization`` with the
    /// current token: when another challenge has replaced the token meanwhile, return
    /// ``HTTPChallengeResult/retry`` without another flow. Return
    /// ``HTTPChallengeResult/retryWithDPoPNonce`` for a `use_dpop_nonce` challenge
    /// that only needs the server's nonce (RFC 9449 §9), and
    /// ``HTTPChallengeResult/unhandled`` for a challenge you don't answer.
    ///
    /// - Parameters:
    ///   - challenge: The `401` or `403` response.
    ///   - session: The `URLSession` for discovery and token requests.
    /// - Returns: Whether to send the request again.
    /// - Throws: An error of the implementation, such as a refused grant or a user
    ///   who cancelled the sign-in, which fails the request instead of the challenge's
    ///   ``HTTPStatusError``.
    func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
        -> HTTPChallengeResult

    /// Inspects the headers of a response, before any challenge handling.
    ///
    /// ``OAuthAuthorizer`` records a `DPoP-Nonce` here (RFC 9449 §8). The default does nothing.
    ///
    /// - Parameters:
    ///   - headers: The response headers.
    ///   - url: The URL that answered, after any redirects.
    func didReceiveResponse(headers: [String: String], for url: URL) async
}

extension HTTPClientAuthorizer {
    /// Does nothing.
    ///
    /// ``HTTPClientTransport`` has already refused an endpoint that is neither
    /// `https` nor `http` on a loopback host.
    ///
    /// - Parameters:
    ///   - endpoint: The MCP endpoint the request goes to.
    ///   - session: Not used.
    /// - Throws: Does not throw in the default implementation.
    public func prepare(for endpoint: URL, session: URLSession) async throws {}

    /// Does nothing.
    ///
    /// - Parameters:
    ///   - headers: The response headers.
    ///   - url: The URL that answered, after any redirects.
    public func didReceiveResponse(headers: [String: String], for url: URL) async {}

    /// Renamed to ``maximumAuthorizationAttempts``.
    @available(*, unavailable, renamed: "maximumAuthorizationAttempts")
    public var maxAuthorizationAttempts: Int { fatalError() }

    /// Removed in 1.0: ``HTTPClientTransport`` validates endpoint security automatically.
    @available(*, unavailable, message: "HTTPClientTransport validates endpoint security automatically before calling the authorizer")
    public func validateEndpointSecurity(for endpoint: URL) throws {
        fatalError()
    }

    /// Renamed to ``prepare(for:session:)``.
    @available(*, unavailable, renamed: "prepare(for:session:)")
    public func prepareAuthorization(for endpoint: URL, session: URLSession) async throws {
        fatalError()
    }

    /// Replaced by ``authorizationHeaders(for:method:)``.
    @available(*, unavailable, message: "Use authorizationHeaders(for:method:) instead")
    public func authorizationHeader(for endpoint: URL) -> String? {
        fatalError()
    }

    /// Replaced by ``handleChallenge(_:session:)``.
    @available(
        *, unavailable,
        message: "Use handleChallenge(_:session:) with HTTPAuthorizationChallenge and HTTPChallengeResult instead"
    )
    public func handleChallenge(
        statusCode: Int,
        headers: [String: String],
        endpoint: URL,
        operationKey: String?,
        session: URLSession
    ) async throws -> Bool {
        fatalError()
    }
}

// MARK: - OAuthAuthorizer

/// Full OAuth 2.1 implementation of ``HTTPClientAuthorizer``.
///
/// `OAuthAuthorizer` orchestrates the complete MCP authorization flow on behalf of an HTTP client:
///
/// 1. **Protected Resource Metadata discovery** (RFC 9728) — fetches
///    `/.well-known/oauth-protected-resource` to locate the authorization server.
/// 2. **Authorization Server Metadata discovery** (RFC 8414 / OIDC Discovery 1.0) — fetches
///    `/.well-known/oauth-authorization-server` or `/.well-known/openid-configuration`.
/// 3. **Dynamic Client Registration** (RFC 7591) — registers the client if no credentials are
///    pre-configured and the AS advertises a registration endpoint.
/// 4. **Token acquisition** — performs the configured grant flow (`authorization_code` with PKCE,
///    or `client_credentials`, RFC 6749), binding tokens to the resource indicator (RFC 8707).
/// 5. **Token refresh** — attempts a `refresh_token` grant before a full re-authorization.
/// 6. **Scope step-up** — handles `403 insufficient_scope` challenges by re-requesting with
///    the union of existing and required scopes.
/// 7. **DPoP** (RFC 9449) — with ``OAuthConfiguration/dpop``, signs a proof for every token
///    and MCP request, presents bound tokens with the `DPoP` scheme, and retries
///    `use_dpop_nonce` errors with the server's nonce.
///
/// Pass an instance to `HTTPClientTransport(authorizer:)` to enable automatic authorization:
///
/// ```swift
/// let config = OAuthConfiguration.clientCredentials(
///     authentication: .clientSecretBasic(clientID: "my-app", clientSecret: "s3cr3t")
/// )
/// let authorizer = OAuthAuthorizer(configuration: config)
/// let transport = HTTPClientTransport(endpoint: serverURL, authorizer: authorizer)
/// ```
///
/// - Important: Requests of one transport run concurrently. Challenges and
///   proactive renewals run one at a time: a challenge that arrives while
///   another is handled waits for it, and retries with the token it obtained
///   instead of starting another flow. Storage writes run one at a time too,
///   and a token is cleared only while it is still the stored one. Tokens are
///   kept per resource (see ``OAuthTokenStorage``), so one storage can serve
///   authorizers for several servers. One authorizer serves one MCP server: use
///   one per server, and the same one for every transport to that server.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#authorization-flow-steps
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#token-handling
/// - SeeAlso: [RFC 6749](https://www.rfc-editor.org/rfc/rfc6749.html)
/// - SeeAlso: [RFC 8707](https://www.rfc-editor.org/rfc/rfc8707.html)
public final class OAuthAuthorizer: HTTPClientAuthorizer, Sendable {

    // MARK: - Mutable State

    /// The authorizer's mutable state. Each access takes the lock once; a
    /// read-modify-write that must be atomic uses one `withLock`.
    private struct State {
        var configuration: OAuthConfiguration
        var selectedAuthorizationServer: URL?
        var protectedResourceMetadata: DiscoveredProtectedResourceMetadata?
        var authorizationServerMetadata: OAuthAuthorizationServerMetadata?
        var cachedProtectedResourceMetadataURL: URL?
        var stepUpAttempts: [String: Int] = [:]
        var clientRegistrationAttempted = false
        var clientSecretExpiresAt: Date?
        /// The authorization server that issued registered credentials (SEP-2352).
        var registrationIssuer: URL?
        /// The authorization server of the last registration attempt.
        var registrationAttemptIssuer: URL?
        /// A rejected 2xx registration response (where the server issued a non-empty `client_id`)
        /// cached per issuer until `expiresAt` so repeated challenges do not create orphaned
        /// clients while still allowing recovery once the cooldown elapses.
        var rejectedRegistration: (issuer: URL, error: OAuthAuthorizationError, expiresAt: ContinuousClock.Instant)?
        struct RefreshedEmptyGrant {
            static let maxConfirmedRejectedScopeSets = 64
            static let maxTrackedResources = 4

            let tokenValue: String
            let isDPoPBound: Bool
            let authorizationServer: URL?
            let keyThumbprint: String?
            /// Monotonic deadline until which an explicit-scope 401 rejecting
            /// `tokenValue` itself skips another refresh (preventing immediate
            /// refresh loops on empty-scoped grants without blocking later
            /// silent refreshes of tokens that omit `expires_in`). `nil` when
            /// only carrying forward `confirmedRejectedScopes` from a scopeless
            /// or proactive refresh of the same grant.
            let immediateRetryDeadline: ContinuousClock.Instant?
            /// Bounded minimal antichain of resource scope sets for which the
            /// resource server has already rejected this empty-scoped grant,
            /// consulted for the lifetime of the grant until replaced by a new
            /// authorization grant (RFC 6749 §6).
            var confirmedRejectedScopes: [Set<String>] = []

            func matches(_ token: OAuthAccessToken) -> Bool {
                tokenValue == token.value
                    && isDPoPBound == token.isDPoPBound
                    && keyThumbprint == token.keyThumbprint
                    && Self.issuersMatch(authorizationServer, token.authorizationServer)
            }

            static func issuersMatch(_ lhs: URL?, _ rhs: URL?) -> Bool {
                switch (lhs, rhs) {
                case (nil, nil):
                    true
                case let (left?, right?):
                    OAuthAuthorizer.authorizationServersMatch(left, right)
                default:
                    false
                }
            }
        }
        var refreshedTokenValue: String?
        /// Tracks empty-scoped access tokens per canonical resource key in
        /// recency order (bounded to `maxTrackedResources`, always protecting
        /// live and pending-superseded keys) so explicit-scope 401/403
        /// rejections break refresh loops without cross-key clobbering, while
        /// later expiry still refreshes silently.
        var refreshedEmptyGrants: [(resource: URL, grant: RefreshedEmptyGrant)] = []

        func refreshedEmptyGrant(for resource: URL) -> RefreshedEmptyGrant? {
            refreshedEmptyGrants.first(where: { $0.resource == resource })?.grant
        }

        mutating func setRefreshedEmptyGrant(
            _ grant: RefreshedEmptyGrant?, for resource: URL, preserving activeResource: URL? = nil
        ) {
            refreshedEmptyGrants.removeAll { $0.resource == resource }
            guard let grant else { return }
            if refreshedEmptyGrants.count >= RefreshedEmptyGrant.maxTrackedResources {
                let protected = Set(
                    [pendingSuperseded?.key, pendingKeyChangeResource, activeResource].compactMap { $0 })
                if let index = refreshedEmptyGrants.firstIndex(where: { !protected.contains($0.resource) }) {
                    refreshedEmptyGrants.remove(at: index)
                } else {
                    refreshedEmptyGrants.removeFirst()
                }
            }
            refreshedEmptyGrants.append((resource: resource, grant: grant))
        }

        mutating func removeRefreshedEmptyGrant(matching token: OAuthAccessToken, for resource: URL) {
            refreshedEmptyGrants.removeAll { entry in
                entry.resource == resource && entry.grant.matches(token)
            }
        }
        var completedChallenges = 0
        var lastChallengeError: (any Error)?
        /// Whether the leader wave's `lastChallengeError` came from a scope-upgrade
        /// acquisition (`403 insufficient_scope` or a `401` that skipped refresh for
        /// `.insufficientScope`) without a subsequent token replacement or thrown
        /// transient refresh error.
        var lastChallengeFailureWasScopeUpgradeOnly = false
        /// Whether queued 401 waiters may still attempt a silent refresh behind
        /// `lastChallengeError`; cleared once a waiter's refresh succeeds, fails,
        /// or throws.
        var lastChallengeAllowsWaiterRefresh = false
        /// Coalesces callers that arrive while a waiter's silent `POST /token`
        /// throws a transient error (e.g. 503/429) without altering `lastChallengeError`
        /// for waiters from the leader's wave.
        var waiterRefreshFailures = 0
        var lastWaiterRefreshError: (any Error)?
        var storedTokenLifetime: (value: String, lifetime: Duration)?
        var proactivelyRenewedToken: String?
        /// The MCP endpoint of the last `prepare(for:session:)` or challenge.
        var servedEndpoint: URL?
        /// A token left under a previous storage key when a resource key change
        /// failed transiently before migration completed.
        var pendingSuperseded: (key: URL, token: OAuthAccessToken)?
        /// The newly discovered resource key whose pre-existing token has not
        /// yet been validated or replaced after a resource key change.
        var pendingKeyChangeResource: URL?
    }

    private let state: Mutex<State>
    /// Runs challenges and proactive renewals one at a time.
    let gate = AsyncGate()
    /// The token storage; its writes run one at a time (see `TokenStore`).
    let tokens: TokenStore

    private var configuration: OAuthConfiguration {
        get { state.withLock { $0.configuration } }
        set { state.withLock { $0.configuration = newValue } }
    }
    private var selectedAuthorizationServer: URL? {
        get { state.withLock { $0.selectedAuthorizationServer } }
        set { state.withLock { $0.selectedAuthorizationServer = newValue } }
    }
    private var protectedResourceMetadata: DiscoveredProtectedResourceMetadata? {
        get { state.withLock { $0.protectedResourceMetadata } }
        set { state.withLock { $0.protectedResourceMetadata = newValue } }
    }
    private var authorizationServerMetadata: OAuthAuthorizationServerMetadata? {
        get { state.withLock { $0.authorizationServerMetadata } }
        set { state.withLock { $0.authorizationServerMetadata = newValue } }
    }
    private var cachedProtectedResourceMetadataURL: URL? {
        get { state.withLock { $0.cachedProtectedResourceMetadataURL } }
        set { state.withLock { $0.cachedProtectedResourceMetadataURL = newValue } }
    }
    /// The access token the last refresh returned. When the resource rejects
    /// it, the next challenge reads the resource metadata again before
    /// refreshing at the same server.
    private var refreshedTokenValue: String? {
        state.withLock { $0.refreshedTokenValue }
    }
    /// Snapshot of challenge completion and waiter-coalescing state. `count`
    /// counts completed leader challenges and waiter silent-refresh outcomes
    /// (cancelled challenges are not counted). `error` is the leader error
    /// (`nil` on leader success), preserved when a waiter's silent refresh
    /// increments `count` on `.refreshed` or `.failed` so co-queued wider
    /// waiters still inherit it. `scopeUpgradeOnly` and `allowsWaiterRefresh`
    /// track whether a failed leader preserved a narrower token for sibling
    /// rejection recording and single-shot silent waiter refresh.
    /// `waiterRefreshFailures` and `waiterRefreshError` coalesce transient
    /// thrown errors from a waiter's silent refresh for wave-1 callers without
    /// altering `count` or `error`.
    private var lastChallenge: (
        count: Int, error: (any Error)?, scopeUpgradeOnly: Bool, allowsWaiterRefresh: Bool,
        waiterRefreshFailures: Int, waiterRefreshError: (any Error)?
    ) {
        state.withLock {
            (
                $0.completedChallenges,
                $0.lastChallengeError,
                $0.lastChallengeFailureWasScopeUpgradeOnly,
                $0.lastChallengeAllowsWaiterRefresh,
                $0.waiterRefreshFailures,
                $0.lastWaiterRefreshError
            )
        }
    }
    private func recordChallenge(
        error: (any Error)?,
        scopeUpgradeOnly: Bool = false,
        allowsWaiterRefresh: Bool? = nil
    ) {
        state.withLock {
            $0.completedChallenges += 1
            $0.lastChallengeError = error
            $0.lastChallengeFailureWasScopeUpgradeOnly = error != nil && scopeUpgradeOnly
            $0.lastChallengeAllowsWaiterRefresh = error != nil && (allowsWaiterRefresh ?? scopeUpgradeOnly)
            $0.lastWaiterRefreshError = nil
        }
    }
    /// The `expires_in` of the token this authorizer stored last.
    private var storedTokenLifetime: (value: String, lifetime: Duration)? {
        get { state.withLock { $0.storedTokenLifetime } }
        set { state.withLock { $0.storedTokenLifetime = newValue } }
    }
    /// The MCP endpoint the authorizer serves: the resource when neither the
    /// configuration nor the metadata names one.
    private var servedEndpoint: URL? {
        get { state.withLock { $0.servedEndpoint } }
        set { state.withLock { $0.servedEndpoint = newValue } }
    }
    private var pendingSuperseded: (key: URL, token: OAuthAccessToken)? {
        get { state.withLock { $0.pendingSuperseded } }
        set { state.withLock { $0.pendingSuperseded = newValue } }
    }
    private var pendingKeyChangeResource: URL? {
        get { state.withLock { $0.pendingKeyChangeResource } }
        set { state.withLock { $0.pendingKeyChangeResource = newValue } }
    }
    /// The access token `prepare(for:session:)` last tried to replace. It is
    /// tried once: a failed renewal is left to the 401 path.
    private var proactivelyRenewedToken: String? {
        get { state.withLock { $0.proactivelyRenewedToken } }
        set { state.withLock { $0.proactivelyRenewedToken = newValue } }
    }

    /// The authentication configured at creation, restored when registered
    /// credentials no longer apply.
    private let configuredAuthentication: OAuthConfiguration.TokenEndpointAuthentication

    // MARK: - Composable Dependencies

    private let scopeSelector: any OAuthScopeSelecting
    private let challengeParser: any WWWAuthenticateParsing
    private let urlValidator: any OAuthURLValidating
    private let discoveryClient: any OAuthDiscoveryFetching
    private let tokenEndpointClient: any OAuthTokenRequesting
    private let clientRegistrar: any OAuthClientRegistering
    private let authCodeFlow: any OAuthAuthorizationCodeFlowing
    /// Signs DPoP proofs when ``OAuthConfiguration/dpop`` is set.
    private let dpopSigner: DPoPProofSigner?
    /// Monotonic clock for bounding cached registration rejections and
    /// unconfirmed empty-grant explicit-scope 401 loop detection.
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant
    /// How long a post-creation 2xx registration rejection is remembered before refreshing
    /// authorization server metadata and retrying registration.
    private let rejectedRegistrationCooldown: Duration
    /// Retry window bounding unconfirmed empty-grant explicit-scope 401 loop detection.
    private let emptyGrantRetryWindow: Duration

    static let defaultRejectedRegistrationCooldown: Duration = .seconds(60)

    /// Creates an `OAuthAuthorizer` with the given configuration and optional injectable dependencies.
    ///
    /// - Parameters:
    ///   - configuration: OAuth 2.1 configuration controlling the grant type, authentication method,
    ///     endpoint discovery overrides, and authorization limits.
    ///   - tokenStorage: Stores acquired access tokens, one per resource. Defaults to
    ///     ``InMemoryOAuthTokenStorage``, which loses tokens when the process exits. On Apple
    ///     platforms, pass `KeychainOAuthTokenStorage` (or another persistent ``OAuthTokenStorage``)
    ///     to persist tokens across sessions.
    ///   - scopeSelector: Strategy for selecting OAuth scopes from challenge and metadata hints.
    ///     Defaults to ``DefaultOAuthScopeSelector``.
    ///   - metadataDiscovery: Constructs well-known discovery URLs and validates resource URI matching.
    ///     Defaults to ``DefaultOAuthMetadataDiscovery``.
    public convenience init(
        configuration: OAuthConfiguration,
        tokenStorage: any OAuthTokenStorage = InMemoryOAuthTokenStorage(),
        scopeSelector: any OAuthScopeSelecting = DefaultOAuthScopeSelector(),
        metadataDiscovery: any OAuthMetadataDiscovering = DefaultOAuthMetadataDiscovery()
    ) {
        let urlValidator = OAuthURLPolicy(
            allowLoopbackHTTPForAuthorizationServer:
                configuration.allowLoopbackHTTPAuthorizationServerEndpoints
        )
        self.init(
            configuration: configuration,
            tokenStorage: tokenStorage,
            scopeSelector: scopeSelector,
            challengeParser: WWWAuthenticateParser(),
            urlValidator: urlValidator,
            discoveryClient: OAuthDiscoveryClient(
                metadataDiscovery: metadataDiscovery,
                urlValidator: urlValidator
            ),
            tokenEndpointClient: OAuthTokenEndpointClient(urlValidator: urlValidator),
            clientRegistrar: OAuthClientRegistrar(urlValidator: urlValidator),
            authCodeFlow: AuthorizationCodeFlow()
        )
    }

    /// Removed in 1.0: `OAuthAuthorizer` parses `WWW-Authenticate` itself.
    @available(*, unavailable, message: "Remove challengeParser:; the authorizer parses WWW-Authenticate itself")
    public convenience init(
        configuration: OAuthConfiguration,
        tokenStorage: any OAuthTokenStorage = InMemoryOAuthTokenStorage(),
        scopeSelector: any OAuthScopeSelecting = DefaultOAuthScopeSelector(),
        challengeParser: any OAuthWWWAuthenticateParsing,
        metadataDiscovery: any OAuthMetadataDiscovering = DefaultOAuthMetadataDiscovery()
    ) { fatalError() }

    init(
        configuration: OAuthConfiguration,
        tokenStorage: any OAuthTokenStorage = InMemoryOAuthTokenStorage(),
        scopeSelector: any OAuthScopeSelecting = DefaultOAuthScopeSelector(),
        challengeParser: any WWWAuthenticateParsing = WWWAuthenticateParser(),
        urlValidator: any OAuthURLValidating,
        discoveryClient: any OAuthDiscoveryFetching,
        tokenEndpointClient: any OAuthTokenRequesting,
        clientRegistrar: any OAuthClientRegistering,
        authCodeFlow: any OAuthAuthorizationCodeFlowing,
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        rejectedRegistrationCooldown: Duration = OAuthAuthorizer.defaultRejectedRegistrationCooldown,
        emptyGrantRetryWindow: Duration = .seconds(30)
    ) {
        self.state = Mutex(State(configuration: configuration))
        self.configuredAuthentication = configuration.authentication
        self.tokens = TokenStore(storage: tokenStorage)
        self.scopeSelector = scopeSelector
        self.challengeParser = challengeParser
        self.urlValidator = urlValidator
        self.discoveryClient = discoveryClient
        self.tokenEndpointClient = tokenEndpointClient
        self.clientRegistrar = clientRegistrar
        self.authCodeFlow = authCodeFlow
        self.dpopSigner = configuration.dpop.map(DPoPProofSigner.init)
        self.monotonicNow = monotonicNow
        self.rejectedRegistrationCooldown = rejectedRegistrationCooldown
        self.emptyGrantRetryWindow = emptyGrantRetryWindow
    }

    // MARK: - HTTPClientAuthorizer

    /// The `maximumAuthorizationAttempts` of the configuration's ``OAuthConfiguration/authorizationLimits``.
    public var maximumAuthorizationAttempts: Int {
        configuration.authorizationLimits.maximumAuthorizationAttempts
    }

    /// Requires the MCP endpoint to use HTTPS, or HTTP on a loopback host, without a fragment.
    private func validateEndpoint(_ endpoint: URL) throws {
        try urlValidator.validateHTTPSOrLoopback(endpoint, context: "MCP endpoint")
    }

    /// Returns the `Authorization` header for the token stored for the
    /// resource of `url`, with a `DPoP` proof when the token is DPoP-bound.
    ///
    /// Returns no headers when the token has expired. A token from another
    /// authorization server than the selected one, or bound to another DPoP
    /// key, is cleared.
    ///
    /// - Parameters:
    ///   - url: The request URL.
    ///   - method: The HTTP method, such as `POST` or `GET`.
    /// - Returns: The headers, or none without a valid token.
    /// - Throws: ``OAuthAuthorizationError/protectedResourceMismatch``
    ///   for a URL the named resource doesn't cover, or, when nothing names a
    ///   resource, a URL on another origin than the endpoint, once the metadata
    ///   has been read; an error of the token storage; or an error of the DPoP key.
    public func authorizationHeaders(for url: URL, method: String) async throws -> [String: String] {
        // Snapshot metadata and pending key-change state together before
        // awaiting tokens.load(for:) so a pre-existing unvalidated token loaded
        // while a migration finishes cannot slip through once the migration
        // clears pendingKeyChangeResource.
        let (metadata, pendingResource) = state.withLock {
            ($0.protectedResourceMetadata, $0.pendingKeyChangeResource)
        }
        let resource = try canonicalResource(for: url, using: metadata)
        guard let accessToken = try await tokens.load(for: resource) else { return [:] }
        // A DPoP-bound token, expired or not, is usable only with the key it
        // is bound to, and so is its refresh token (RFC 9449 §5).
        if isFromAnotherAuthorizationServer(accessToken) || isBoundToAnotherKey(accessToken) {
            let cleared = try await tokens.clear(accessToken, for: resource) { [self] current in
                isFromAnotherAuthorizationServer(current) || isBoundToAnotherKey(current)
            }
            if cleared {
                let wrongKey = isBoundToAnotherKey(accessToken)
                state.withLock { state in
                    if wrongKey || Self.isFromAnotherAuthorizationServer(accessToken, in: state) {
                        state.removeRefreshedEmptyGrant(matching: accessToken, for: resource)
                    }
                }
            }
            return [:]
        }
        let unvalidatedBeforeLoad =
            pendingResource == resource
            && (metadata.map { !isUsableAfterKeyChange(accessToken, metadata: $0) } ?? false)
        if unvalidatedBeforeLoad || isUnvalidatedAfterKeyChange(accessToken, for: resource) {
            return [:]
        }
        if accessToken.isExpired() {
            return [:]
        }
        // RFC 9449 §5.2: do not send a Bearer token to a resource requiring
        // DPoP-bound tokens, while keeping any refresh token for the 401 path.
        if protectedResourceMetadata?.dpopBoundAccessTokensRequired == true, !accessToken.isDPoPBound {
            return [:]
        }
        guard let dpopSigner, accessToken.isDPoPBound else {
            return [HTTPHeaderName.authorization: "\(OAuthTokenType.bearer) \(accessToken.value)"]
        }
        return [
            HTTPHeaderName.authorization: "\(OAuthTokenType.dpop) \(accessToken.value)",
            HTTPHeaderName.dpop: try await dpopSigner.proof(
                method: method, url: url, accessToken: accessToken.value, server: .resourceServer),
        ]
    }

    /// Whether `token` records another authorization server than the active
    /// constraint (selected server, configured override, or discovered
    /// protected resource metadata).
    private func isFromAnotherAuthorizationServer(_ token: OAuthAccessToken) -> Bool {
        state.withLock { Self.isFromAnotherAuthorizationServer(token, in: $0) }
    }

    private static func isFromAnotherAuthorizationServer(_ token: OAuthAccessToken, in state: State) -> Bool {
        guard let issuer = token.authorizationServer else { return false }
        if let selected = state.selectedAuthorizationServer {
            return !authorizationServersMatch(issuer, selected)
        }
        if let configured = state.configuration.endpointOverrides.authorizationServer {
            return !authorizationServersMatch(issuer, configured)
        }
        if let metadata = state.protectedResourceMetadata {
            return !metadata.authorizationServers.contains { authorizationServersMatch(issuer, $0) }
        }
        return false
    }

    /// Whether a server that `metadata` lists issued `token`, or, with
    /// `endpointOverrides.authorizationServer`, the configured server. A
    /// token that records no server was issued by none.
    private func isIssued(_ token: OAuthAccessToken, byServerOf metadata: DiscoveredProtectedResourceMetadata) -> Bool {
        guard let issuer = token.authorizationServer else { return false }
        if let configured = configuration.endpointOverrides.authorizationServer {
            return authorizationServersMatch(issuer, configured)
        }
        return metadata.authorizationServers.contains { authorizationServersMatch(issuer, $0) }
    }

    /// Whether `token`, found under the key the resource metadata names, may be
    /// used: a server the metadata lists issued it, it is not from another
    /// server than the active constraint, it is not bound to another DPoP key,
    /// and it is DPoP-bound when the resource requires DPoP.
    private func isUsableAfterKeyChange(_ token: OAuthAccessToken, metadata: DiscoveredProtectedResourceMetadata) -> Bool {
        isIssued(token, byServerOf: metadata) && !isFromAnotherAuthorizationServer(token)
            && !isBoundToAnotherKey(token)
            && (metadata.dpopBoundAccessTokensRequired != true || token.isDPoPBound)
    }

    /// Whether `token` can be sent as-is given the authorizer's current state.
    private func isUsableToken(_ token: OAuthAccessToken) -> Bool {
        let requiresDPoP = state.withLock { $0.protectedResourceMetadata?.dpopBoundAccessTokensRequired == true }
        return !isFromAnotherAuthorizationServer(token) && !isBoundToAnotherKey(token)
            && (!requiresDPoP || token.isDPoPBound)
    }

    /// Whether a token stored under a superseded key may be kept for refresh
    /// or scope union after a resource key change.
    private func isEligibleSuperseded(_ token: OAuthAccessToken) -> Bool {
        !isFromAnotherAuthorizationServer(token) && !isBoundToAnotherKey(token)
    }

    /// Whether `token` loaded under `resource` must be ignored because a
    /// resource key change to `resource` has not yet validated or replaced
    /// pre-existing tokens under that key.
    func isUnvalidatedAfterKeyChange(_ token: OAuthAccessToken, for resource: URL) -> Bool {
        let (pendingResource, metadata) = state.withLock {
            ($0.pendingKeyChangeResource, $0.protectedResourceMetadata)
        }
        guard pendingResource == resource, let metadata else { return false }
        return !isUsableAfterKeyChange(token, metadata: metadata)
    }

    /// Whether `token` loaded under `resource` has not been issued by a server
    /// listed in the newly discovered metadata during a pending key change
    /// (without rejecting Bearer tokens solely because DPoP just flipped on).
    private func isUnissuedAfterKeyChange(_ token: OAuthAccessToken, for resource: URL) -> Bool {
        let (pendingResource, metadata) = state.withLock {
            ($0.pendingKeyChangeResource, $0.protectedResourceMetadata)
        }
        guard pendingResource == resource, let metadata else { return false }
        return !isIssued(token, byServerOf: metadata)
    }

    /// Whether `token` matches both the opaque value and auth scheme (Bearer vs.
    /// DPoP) carried by the rejected request.
    private static func matchesSent(
        _ token: OAuthAccessToken, sentToken: String?, sentDPoP: Bool
    ) -> Bool {
        token.value == sentToken && token.isDPoPBound == sentDPoP
    }

    /// Marks any unfinished resource key migration to `resource` complete.
    private func clearPendingKeyChange(for resource: URL) {
        state.withLock { state in
            if state.pendingKeyChangeResource == resource {
                state.pendingKeyChangeResource = nil
            }
        }
    }

    /// Reloads the pending superseded token recorded before a transient
    /// failure, if its key differs from `resource`, it is still stored, and it
    /// remains eligible for the current authorization server and DPoP key.
    ///
    /// Best effort, like ``clearSuperseded(_:for:)``: a non-cancellation
    /// storage error reading the old key drops the pending record and returns
    /// `nil` instead of failing every later challenge.
    private func loadPendingSuperseded(excluding resource: URL) async throws -> (key: URL, token: OAuthAccessToken)? {
        guard let pending = pendingSuperseded, pending.key != resource else { return nil }
        let stillStored: OAuthAccessToken?
        do {
            stillStored = try await tokens.load(for: pending.key)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A storage error on the old key must not break every later challenge,
            // while leaving any live empty-grant tracking intact until storage is cleared.
            state.withLock { state in
                if state.pendingSuperseded?.key == pending.key,
                    state.pendingSuperseded?.token.value == pending.token.value
                {
                    state.pendingSuperseded = nil
                }
            }
            return nil
        }
        if let stillStored, stillStored.value == pending.token.value, isEligibleSuperseded(stillStored) {
            return (pending.key, stillStored)
        }
        state.withLock { state in
            if state.pendingSuperseded?.key == pending.key,
                state.pendingSuperseded?.token.value == pending.token.value
            {
                state.pendingSuperseded = nil
                state.removeRefreshedEmptyGrant(matching: pending.token, for: pending.key)
            }
        }
        return nil
    }

    /// Clears `token` under `resource`, the key it was stored under before the
    /// resource metadata named another resource, if it is still stored there.
    ///
    /// Best effort: no request reads the old key any more, so a storage error
    /// here must not fail a request that has a usable token. The token stays
    /// behind until a challenge after the next launch, which starts from the
    /// old key again, clears it.
    private func clearSuperseded(_ token: OAuthAccessToken?, for resource: URL) async {
        guard let token else { return }
        let value = token.value
        state.withLock { state in
            if state.pendingSuperseded?.key == resource, state.pendingSuperseded?.token.value == value {
                state.pendingSuperseded = nil
            }
        }
        do {
            let cleared = try await tokens.clear(token, for: resource) { $0.value == value }
            if cleared {
                state.withLock { state in
                    state.removeRefreshedEmptyGrant(matching: token, for: resource)
                }
            }
        } catch {
            // Left for a later challenge; see above.
        }
    }

    /// Clears any pending superseded token stored under a different key than
    /// `resource`.
    private func clearPendingSuperseded(excluding resource: URL) async {
        if let pending = pendingSuperseded, pending.key != resource {
            await clearSuperseded(pending.token, for: pending.key)
        }
    }

    /// Resolves the superseded token after protected resource metadata discovery,
    /// recording `pendingKeyChangeResource` and `pendingSuperseded` on a key change
    /// or reloading an existing `pendingSuperseded` token otherwise.
    private func resolveSuperseded(
        keyBefore: URL,
        resource: URL,
        previousToken: () async throws -> OAuthAccessToken?
    ) async throws -> (key: URL, token: OAuthAccessToken)? {
        if resource != keyBefore {
            pendingKeyChangeResource = resource
            if let previous = try await previousToken(), isEligibleSuperseded(previous) {
                pendingSuperseded = (keyBefore, previous)
                return (keyBefore, previous)
            }
            state.withLock { state in
                if state.pendingSuperseded?.key == resource {
                    state.pendingSuperseded = nil
                }
            }
            return try await loadPendingSuperseded(excluding: resource)
        }
        return try await loadPendingSuperseded(excluding: resource)
    }

    /// Records confirmed empty-grant rejections for an explicit
    /// `403 insufficient_scope` challenge (RFC 6750 §3.1) against the active
    /// resource token first (synchronously) and then any superseded token
    /// independently so both keys retain per-resource rejections without
    /// clobbering each other or losing `storedToken` on cancellation.
    private func recordExplicit403EmptyGrantRejections(
        _ explicit403Scopes: Set<String>,
        storedToken: OAuthAccessToken?,
        storedTokenAllowed: Bool,
        superseded: () async throws -> (key: URL, token: OAuthAccessToken)?,
        resource: URL,
        sentToken: String?,
        sentDPoP: Bool
    ) async throws {
        if let storedToken, storedTokenAllowed,
            Self.matchesSent(storedToken, sentToken: sentToken, sentDPoP: sentDPoP),
            isEligibleSuperseded(storedToken)
        {
            recordConfirmedRejectedEmptyGrantScopes(
                explicit403Scopes, for: storedToken, resource: resource, createIfMissing: true)
        }
        if let superseded = try await superseded(),
            Self.matchesSent(superseded.token, sentToken: sentToken, sentDPoP: sentDPoP),
            isEligibleSuperseded(superseded.token)
        {
            recordConfirmedRejectedEmptyGrantScopes(
                explicit403Scopes, for: superseded.token, resource: superseded.key,
                preserving: resource, createIfMissing: true)
        }
    }

    /// Whether `token` is DPoP-bound to another key than the configured one,
    /// or DPoP-bound while ``OAuthConfiguration/dpop`` is not set.
    private func isBoundToAnotherKey(_ token: OAuthAccessToken) -> Bool {
        guard token.isDPoPBound else { return false }
        guard let dpopSigner else { return true }
        return token.keyThumbprint != dpopSigner.thumbprint
    }

    /// Records the `DPoP-Nonce` of a resource server response (RFC 9449 §8)
    /// when ``OAuthConfiguration/dpop`` is set.
    ///
    /// - Parameters:
    ///   - headers: The response headers.
    ///   - url: The URL that answered, after any redirects.
    public func didReceiveResponse(headers: [String: String], for url: URL) async {
        dpopSigner?.recordNonce(from: headers, for: url, server: .resourceServer)
    }

    /// Extracts the auth scheme and credential token from an `Authorization` header.
    private static func parseAuthorizationHeader(_ value: String?) -> (scheme: String, token: String)? {
        value.map { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard let space = trimmed.firstIndex(of: " ") else { return ("", trimmed) }
            return (String(trimmed[..<space]), trimmed[space...].trimmingCharacters(in: .whitespaces))
        }
    }

    /// Answers a `401` by refreshing or acquiring an access token, and a `403`
    /// `insufficient_scope` by requesting the union of the granted and required
    /// scopes.
    ///
    /// A challenge for a token that another challenge has already replaced
    /// retries with the new token. The result is
    /// ``HTTPChallengeResult/retryWithDPoPNonce`` when the `DPoP` challenge is
    /// a `401` with a `use_dpop_nonce` error and a `DPoP-Nonce` header, and a
    /// valid token bound to the configured DPoP key is stored (RFC 9449 §9). Of a
    /// `Bearer` and a `DPoP` challenge, the one for the scheme of
    /// ``HTTPAuthorizationChallenge/sentAuthorization`` is answered (RFC 9449 §7.2).
    ///
    /// Step-up attempts per resource, operation and scope set are limited by
    /// ``OAuthConfiguration/AuthorizationLimits/maximumScopeUpgradeAttempts``.
    ///
    /// - Parameters:
    ///   - challenge: The `401` or `403` response.
    ///   - session: The `URLSession` for discovery and token requests.
    /// - Returns: Whether to send the request again, and whether that retry only
    ///   answers a DPoP nonce challenge; ``HTTPChallengeResult/unhandled`` for any
    ///   other challenge.
    /// - Throws: An ``OAuthAuthorizationError``, an error of the token storage or
    ///   of the authorization delegate, or `CancellationError`.
    public func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
        -> HTTPChallengeResult
    {
        try await handleChallenge(
            statusCode: challenge.statusCode, headers: challenge.headers, endpoint: challenge.endpoint,
            operationKey: challenge.operationKey, sentAuthorization: challenge.sentAuthorization, session: session)
    }

    /// Handles a challenge, taking the stored token as the one the request sent.
    func handleChallenge(
        statusCode: Int,
        headers: [String: String],
        endpoint: URL,
        operationKey: String? = nil,
        session: URLSession
    ) async throws -> Bool {
        // The sent token is not known: take the stored one, before waiting
        // for a challenge in progress.
        let stored = try await tokens.load(for: canonicalResource(for: endpoint))
        return try await handleChallenge(
            statusCode: statusCode, headers: headers, endpoint: endpoint, operationKey: operationKey,
            sentToken: stored?.value, sentDPoP: stored?.isDPoPBound == true, session: session
        ).shouldRetry
    }

    /// Handles a challenge for the request that carried `sentAuthorization`.
    func handleChallenge(
        statusCode: Int,
        headers: [String: String],
        endpoint: URL,
        operationKey: String? = nil,
        sentAuthorization: String?,
        session: URLSession
    ) async throws -> HTTPChallengeResult {
        let sent = Self.parseAuthorizationHeader(sentAuthorization)
        return try await handleChallenge(
            statusCode: statusCode, headers: headers, endpoint: endpoint, operationKey: operationKey,
            sentToken: sent?.token,
            sentDPoP: sent?.scheme.caseInsensitiveCompare(OAuthTokenType.dpop) == .orderedSame,
            session: session)
    }

    private func handleChallenge(
        statusCode: Int,
        headers: [String: String],
        endpoint: URL,
        operationKey: String?,
        sentToken: String?,
        sentDPoP: Bool,
        session: URLSession
    ) async throws -> HTTPChallengeResult {
        try validateEndpoint(endpoint)
        servedEndpoint = endpoint
        let before = lastChallenge
        return try await gate.run {
            let (selectedChallenge, dpopChallenge) = resolveChallenges(from: headers, sentDPoP: sentDPoP)
            if let dpopSigner {
                let nonce = dpopSigner.recordNonce(from: headers, for: endpoint, server: .resourceServer)
                // RFC 9449 §9: the token is valid; retry with the server's nonce
                // without inheriting an unrelated prior challenge failure.
                if statusCode == 401, dpopChallenge?.error == OAuthErrorCode.useDPoPNonce, nonce != nil {
                    let resource = try canonicalResource(for: endpoint)
                    if let token = try await tokens.load(for: resource), token.isDPoPBound,
                        token.keyThumbprint == dpopSigner.thumbprint, !token.isExpired(),
                        !isFromAnotherAuthorizationServer(token), !isUnvalidatedAfterKeyChange(token, for: resource)
                    {
                        return .retryWithDPoPNonce
                    }
                }
            }
            // Non-OAuth challenges (e.g. plain 403 Forbidden) stay unhandled
            // rather than inheriting an unrelated OAuth failure.
            guard statusCode == 401
                || (statusCode == 403 && selectedChallenge?.error?.lowercased() == "insufficient_scope")
            else {
                return .unhandled
            }

            // A challenge that ended while this one waited failed (a user who
            // cancelled the authorization, a refused grant, or a waiter's
            // silent refresh that threw) and left no usable token covering this
            // request: fail with it instead of starting the same flow again.
            let last = lastChallenge
            let inheritedError: (any Error)?
            let inheritedScopeUpgradeOnly: Bool
            if last.count > before.count, let error = last.error {
                inheritedError = error
                inheritedScopeUpgradeOnly = last.scopeUpgradeOnly
            } else if last.waiterRefreshFailures > before.waiterRefreshFailures,
                let error = last.waiterRefreshError
            {
                inheritedError = error
                inheritedScopeUpgradeOnly = false
            } else {
                inheritedError = nil
                inheritedScopeUpgradeOnly = false
            }
            if let error = inheritedError {
                let resource = try canonicalResource(for: endpoint)
                let required401Scopes: Set<String>? =
                    statusCode == 401
                    ? requiredRefreshScopes(
                        for: selectedChallenge, scopesSupported: protectedResourceMetadata?.scopesSupported)
                    : nil
                let required403Scopes: Set<String>? =
                    statusCode == 403
                    ? (selectScopes(for: selectedChallenge, scopesSupported: protectedResourceMetadata?.scopesSupported)
                        ?? [])
                    : nil
                let movedMetadata =
                    selectedChallenge?.resourceMetadataURL.map { $0 != cachedProtectedResourceMetadataURL } ?? false
                let storedToken = try await tokens.load(for: resource)
                let canReuseStored = !movedMetadata
                    && (storedToken.map { token in
                        !token.isExpired()
                            && !Self.matchesSent(token, sentToken: sentToken, sentDPoP: sentDPoP)
                            && isUsableToken(token)
                            && !isUnvalidatedAfterKeyChange(token, for: resource)
                            && !lacksRequiredScopes(
                                token, for: resource, requiredScopes: required401Scopes,
                                emptyGrantCheck: .confirmedRejectedOnly)
                            && !lacks403Scopes(token, requiredScopes: required403Scopes)
                    } ?? false)
                if canReuseStored {
                    // Recover this waiter without calling `recordChallenge(error: nil)`,
                    // so any wider waiters still queued behind the same failure inherit `error`.
                    clearPendingKeyChange(for: resource)
                    await clearPendingSuperseded(excluding: resource)
                    return .retry
                }
                // Inside a scope-upgrade leader wave, record confirmed empty-grant
                // rejections for this `sentToken` even if an earlier waiter already
                // cleared `allowsWaiterRefresh`, so stale-token siblings see the
                // rejection via `.confirmedRejectedOnly`.
                if statusCode == 401, inheritedScopeUpgradeOnly, !movedMetadata,
                    let storedToken, Self.matchesSent(storedToken, sentToken: sentToken, sentDPoP: sentDPoP),
                    lacksRequiredScopes(
                        storedToken, for: resource, requiredScopes: required401Scopes,
                        emptyGrantCheck: .refreshOrConfirmedRejected)
                {
                    recordConfirmedRejectedEmptyGrantScopes(required401Scopes, for: storedToken, resource: resource)
                } else if statusCode == 403, !movedMetadata,
                    let explicit403Scopes = requiredRefreshScopes(
                        for: selectedChallenge, scopesSupported: protectedResourceMetadata?.scopesSupported)
                {
                    try await recordExplicit403EmptyGrantRejections(
                        explicit403Scopes,
                        storedToken: storedToken,
                        storedTokenAllowed: storedToken.map { !isUnissuedAfterKeyChange($0, for: resource) } ?? false,
                        superseded: { try await loadPendingSuperseded(excluding: resource) },
                        resource: resource,
                        sentToken: sentToken,
                        sentDPoP: sentDPoP)
                }
                if statusCode == 401, last.allowsWaiterRefresh, !movedMetadata,
                    let asMetadata = authorizationServerMetadata
                {
                    let refreshCandidate: (token: OAuthAccessToken, supersededKey: URL?)?
                    if let storedToken, storedToken.refreshToken != nil,
                        isEligibleSuperseded(storedToken),
                        !isUnvalidatedAfterKeyChange(storedToken, for: resource),
                        resolveRefreshAuthentication(for: storedToken, asMetadata: asMetadata) != nil
                    {
                        refreshCandidate = (storedToken, nil)
                    } else if let pending = try await loadPendingSuperseded(excluding: resource),
                        pending.token.refreshToken != nil,
                        resolveRefreshAuthentication(for: pending.token, asMetadata: asMetadata) != nil
                    {
                        refreshCandidate = (pending.token, pending.key)
                    } else {
                        refreshCandidate = nil
                    }
                    if let (candidate, supersededKey) = refreshCandidate,
                        let refreshToken = candidate.refreshToken
                    {
                        // Perform only a silent refresh here (never falling through to
                        // `acquireToken`), and keep `lastChallengeError` intact for any
                        // co-queued wider waiters from the same wave. `refreshAccessToken`
                        // checks eligibility and scopes before making any network call and
                        // records `confirmedRejectedScopes` when an empty-scoped `sentToken`
                        // is rejected.
                        let outcome: RefreshResult
                        do {
                            outcome = try await refreshAccessToken(
                                candidate, refreshToken: refreshToken, resource: resource,
                                sourceResource: supersededKey,
                                requiredScopes: required401Scopes, sentToken: sentToken,
                                sentDPoP: sentDPoP, asMetadata: asMetadata, session: session)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch let refreshError {
                            state.withLock {
                                $0.lastChallengeFailureWasScopeUpgradeOnly = false
                                $0.lastChallengeAllowsWaiterRefresh = false
                                $0.waiterRefreshFailures += 1
                                $0.lastWaiterRefreshError = refreshError
                            }
                            throw refreshError
                        }
                        switch outcome {
                        case .refreshed:
                            // Coalesce both sibling waiters and wave-1 callers arriving during
                            // this refresh: covered callers recover via `canReuseStored`, while
                            // short-TTL (`<= 30s`), idempotent same-value, and wider-scope
                            // callers avoid amplification, scope poisoning, or re-prompting.
                            state.withLock {
                                $0.completedChallenges += 1
                                $0.lastChallengeFailureWasScopeUpgradeOnly = false
                                $0.lastChallengeAllowsWaiterRefresh = false
                            }
                            if let supersededKey {
                                await clearSuperseded(candidate, for: supersededKey)
                            } else {
                                await clearPendingSuperseded(excluding: resource)
                            }
                            return .retry
                        case .failed:
                            // Coalesce both sibling waiters and callers arriving during
                            // this refresh without clearing `lastChallengeError`. Leave
                            // `lastChallengeFailureWasScopeUpgradeOnly` intact because the
                            // unexpired token was not replaced, so siblings rejecting it
                            // still record `confirmedRejectedScopes` for stale-token peers.
                            state.withLock {
                                $0.completedChallenges += 1
                                $0.lastChallengeAllowsWaiterRefresh = false
                            }
                        case .ineligible, .insufficientScope:
                            break
                        }
                    }
                }
                throw error
            }
            var scopeUpgradeFailure = false
            var allowsWaiterRefresh = false
            do {
                let handled = try await answerChallenge(
                    statusCode: statusCode, challenge: selectedChallenge, endpoint: endpoint,
                    operationKey: operationKey, sentToken: sentToken, sentDPoP: sentDPoP,
                    scopeUpgradeFailure: &scopeUpgradeFailure,
                    allowsWaiterRefresh: &allowsWaiterRefresh,
                    session: session)
                recordChallenge(error: nil)
                return handled ? .retry : .unhandled
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                recordChallenge(
                    error: error,
                    scopeUpgradeOnly: scopeUpgradeFailure,
                    allowsWaiterRefresh: allowsWaiterRefresh)
                throw error
            }
        }
    }

    private func resolveChallenges(
        from headers: [String: String],
        sentDPoP: Bool
    ) -> (selected: OAuthChallenge?, dpop: OAuthChallenge?) {
        let bearerChallenge = challengeParser.parseBearer(from: headers)
        let dpopChallenge = challengeParser.parseChallenge(scheme: OAuthTokenType.dpop, from: headers)
        // RFC 9449 §7.2: a resource that offers both schemes reports the error
        // in the challenge of the scheme the request used.
        let selected = Self.challenge(
            preferring: sentDPoP ? dpopChallenge : bearerChallenge,
            other: sentDPoP ? bearerChallenge : dpopChallenge)
        return (selected, dpopChallenge)
    }

    /// The `preferred` challenge, or `other` when there is none. The
    /// `resource_metadata` of `other` fills in a missing one: it names the
    /// resource's metadata (RFC 9728 §5.1), whichever the scheme.
    private static func challenge(
        preferring preferred: OAuthChallenge?, other: OAuthChallenge?
    ) -> OAuthChallenge? {
        guard let preferred else { return other }
        guard preferred.parameters["resource_metadata"] == nil,
            let resourceMetadata = other?.parameters["resource_metadata"]
        else { return preferred }
        var parameters = preferred.parameters
        parameters["resource_metadata"] = resourceMetadata
        return OAuthChallenge(parameters: parameters)
    }

    /// Answers a challenge that a DPoP nonce alone does not: returns whether
    /// to retry with a new or refreshed token.
    private func answerChallenge(
        statusCode: Int,
        challenge: OAuthChallenge?,
        endpoint: URL,
        operationKey: String?,
        sentToken: String?,
        sentDPoP: Bool,
        scopeUpgradeFailure: inout Bool,
        allowsWaiterRefresh: inout Bool,
        session: URLSession
    ) async throws -> Bool {
        switch statusCode {
        case 401:
            let keyBefore = try canonicalResource(for: endpoint)
            let movedMetadata =
                challenge?.resourceMetadataURL.map { $0 != cachedProtectedResourceMetadataURL } ?? false
            let cachedRequiredScopes = requiredRefreshScopes(
                for: challenge, scopesSupported: protectedResourceMetadata?.scopesSupported)
            // Another challenge replaced the token meanwhile: retry with it
            // (unless `resource_metadata` moved, which must be fetched first).
            if !movedMetadata, let current = try await tokens.load(for: keyBefore),
                !Self.matchesSent(current, sentToken: sentToken, sentDPoP: sentDPoP),
                !current.isExpired(),
                isUsableToken(current), !isUnvalidatedAfterKeyChange(current, for: keyBefore),
                !lacksRequiredScopes(current, for: keyBefore, requiredScopes: cachedRequiredScopes)
            {
                clearPendingKeyChange(for: keyBefore)
                await clearPendingSuperseded(excluding: keyBefore)
                return true
            }
            // The token and resource whose refresh this challenge has tried.
            var triedRefresh: (value: String, resource: URL)?
            if let rejected = try await tokens.load(for: keyBefore), let refreshToken = rejected.refreshToken,
                !movedMetadata, rejected.value != refreshedTokenValue,
                !isUnvalidatedAfterKeyChange(rejected, for: keyBefore),
                let asMetadata = authorizationServerMetadata
            {
                // Refresh first, at the server that issued the token; read the
                // resource metadata again only when that does not help.
                let outcome = try await refreshAccessToken(
                    rejected, refreshToken: refreshToken, resource: keyBefore,
                    requiredScopes: cachedRequiredScopes, sentToken: sentToken,
                    sentDPoP: sentDPoP, asMetadata: asMetadata, session: session)
                switch outcome {
                case .refreshed:
                    await clearPendingSuperseded(excluding: keyBefore)
                    return true
                case .failed:
                    triedRefresh = (rejected.value, keyBefore)
                case .insufficientScope, .ineligible:
                    // Do not latch `triedRefresh`: fresh PRM metadata fetched below
                    // may change the selected scopes, DPoP requirement, or authorization server.
                    break
                }
            }
            // A rejected token: the resource may have moved to another
            // authorization server, so read its metadata again (SEP-2352).
            // A failed read falls back to the cached copy; with none, it
            // throws and the token is kept. A refreshed token is refreshed
            // again only after this read.
            var rejected = try await tokens.load(for: keyBefore)
            let hasPendingSuperseded = state.withLock { $0.pendingSuperseded != nil }
            let current = try await discoverProtectedResourceMetadata(
                endpoint: endpoint, challenge: challenge,
                refresh: rejected != nil || shouldRefreshPRMForRegistrationState || hasPendingSuperseded,
                session: session)
            // Reload after discovery so a SEP-2352 server-switch clear (or an
            // external token update) is reflected before reuse or refresh.
            rejected = try await tokens.load(for: keyBefore)
            // The metadata can name another resource than the endpoint, and so
            // another storage key: a token saved under it, for example in an
            // earlier launch, is used before a new sign-in, if a server the
            // metadata lists issued it. The token under the old key, which no
            // request reads any more, is cleared once the challenge is
            // answered; its refresh token is tried when the new key has none.
            let resource = try canonicalResource(for: endpoint)
            let resolvedSuperseded = try await resolveSuperseded(
                keyBefore: keyBefore, resource: resource, previousToken: { rejected })
            let supersededKey = resolvedSuperseded?.key ?? keyBefore
            let superseded = resolvedSuperseded?.token
            let discoveredRequiredScopes = requiredRefreshScopes(
                for: challenge, scopesSupported: current.scopesSupported)
            var rejectedIsUnderResource = true
            let usableTokenUnderResource: OAuthAccessToken?
            if resource != keyBefore || superseded != nil || pendingKeyChangeResource == resource {
                let stored = try await tokens.load(for: resource)
                let usableStored = stored.flatMap { isUsableAfterKeyChange($0, metadata: current) ? $0 : nil }
                usableTokenUnderResource = usableStored
                if let usableStored, !Self.matchesSent(usableStored, sentToken: sentToken, sentDPoP: sentDPoP),
                    !usableStored.isExpired(),
                    !lacksRequiredScopes(usableStored, for: resource, requiredScopes: discoveredRequiredScopes)
                {
                    clearPendingKeyChange(for: resource)
                    await clearSuperseded(superseded, for: supersededKey)
                    return true
                }
                // Refresh the usable token under the new key, or the superseded one
                // when only it has a refresh token; either is saved under the
                // new key.
                let usingSuperseded = usableStored?.refreshToken == nil && superseded?.refreshToken != nil
                rejected = usingSuperseded ? superseded : usableStored
                rejectedIsUnderResource = !usingSuperseded
            } else {
                usableTokenUnderResource = rejected.flatMap { isUsableToken($0) ? $0 : nil }
                if let usable = usableTokenUnderResource,
                    !Self.matchesSent(usable, sentToken: sentToken, sentDPoP: sentDPoP),
                    !usable.isExpired(),
                    !lacksRequiredScopes(usable, for: resource, requiredScopes: discoveredRequiredScopes)
                {
                    return true
                }
            }
            // A refresh this challenge tried already for the same resource is
            // not tried again; a different token or a newly discovered resource
            // is tried.
            var preserveResourceToken = false
            var preserveSupersededToken = false
            var refreshSkippedForInsufficientScope = false
            var preservedUnexpiredForScopeUpgrade = false
            if let rejected,
                triedRefresh.map({ $0.value != rejected.value || $0.resource != resource }) ?? true,
                let refreshToken = rejected.refreshToken
            {
                let asMetadata: OAuthAuthorizationServerMetadata?
                do {
                    asMetadata = try await resolveAuthorizationServerMetadata(
                        metadata: current, endpoint: endpoint, session: session)
                } catch let error
                    where (error as? OAuthAuthorizationError)?.code == .metadataUnavailable
                        || error is CancellationError
                {
                    // Says nothing about the server: keep the token.
                    throw error
                } catch {
                    asMetadata = nil
                }
                if let asMetadata {
                    let outcome = try await refreshAccessToken(
                        rejected, refreshToken: refreshToken, resource: resource,
                        sourceResource: rejectedIsUnderResource ? nil : supersededKey,
                        requiredScopes: discoveredRequiredScopes, sentToken: sentToken,
                        sentDPoP: sentDPoP, asMetadata: asMetadata, session: session)
                    switch outcome {
                    case .refreshed:
                        await clearSuperseded(superseded, for: supersededKey)
                        return true
                    case .insufficientScope:
                        refreshSkippedForInsufficientScope = true
                        if rejectedIsUnderResource {
                            preserveResourceToken = true
                        } else {
                            preserveSupersededToken = true
                        }
                    case .failed, .ineligible:
                        break
                    }
                }
            }
            // Keep an unexpired, usable token under `resource` until acquisition
            // succeeds when it only lacks explicit 401 scopes, even without a
            // usable refresh token (e.g. default authorization_code without
            // offline_access, or a key-change where `resource` holds an access
            // token without a refresh token).
            if !preserveResourceToken,
                let usable = usableTokenUnderResource,
                !usable.isExpired(),
                isUsableToken(usable),
                lacksRequiredScopes(
                    usable, for: resource, requiredScopes: discoveredRequiredScopes,
                    emptyGrantCheck: Self.matchesSent(usable, sentToken: sentToken, sentDPoP: sentDPoP)
                        ? .refreshOrConfirmedRejected : .confirmedRejectedOnly)
            {
                if Self.matchesSent(usable, sentToken: sentToken, sentDPoP: sentDPoP) {
                    recordConfirmedRejectedEmptyGrantScopes(discoveredRequiredScopes, for: usable, resource: resource)
                }
                preserveResourceToken = true
                preservedUnexpiredForScopeUpgrade = true
            }
            if !preserveSupersededToken {
                await clearSuperseded(superseded, for: supersededKey)
            }
            if !preserveResourceToken {
                try await tokens.clear(for: resource)
                state.withLock { state in
                    state.setRefreshedEmptyGrant(nil, for: resource)
                }
            }
            scopeUpgradeFailure = refreshSkippedForInsufficientScope || preservedUnexpiredForScopeUpgrade
            allowsWaiterRefresh = refreshSkippedForInsufficientScope

            let metadata = try await discoverProtectedResourceMetadata(
                endpoint: endpoint,
                challenge: challenge,
                session: session
            )
            let requestedScopes = selectScopes(
                for: challenge,
                scopesSupported: metadata.scopesSupported
            )

            let providerContext = try await makeAccessTokenProviderContext(
                statusCode: statusCode,
                endpoint: endpoint,
                challenge: challenge,
                metadata: metadata,
                requestedScopes: requestedScopes,
                session: session
            )
            if let externalToken = try await fetchAccessTokenFromProvider(
                context: providerContext,
                session: session
            ) {
                try await storeExternalAccessToken(
                    externalToken,
                    requestedScopes: providerContext.requestedScopes,
                    authorizationServer: providerContext.authorizationServer,
                    for: providerContext.resource
                )
                if preserveSupersededToken {
                    await clearSuperseded(superseded, for: supersededKey)
                }
                return true
            }

            try await acquireToken(
                endpoint: endpoint,
                metadata: metadata,
                requestedScopes: requestedScopes,
                session: session
            )
            if preserveSupersededToken {
                await clearSuperseded(superseded, for: supersededKey)
            }
            return true

        case 403:
            guard challenge?.error?.lowercased() == "insufficient_scope" else { return false }

            let keyBefore = try canonicalResource(for: endpoint)
            let metadata = try await discoverProtectedResourceMetadata(
                endpoint: endpoint,
                challenge: challenge,
                refresh: shouldRefreshPRMForRegistrationState,
                session: session
            )
            let requiredScopes =
                selectScopes(
                    for: challenge,
                    scopesSupported: metadata.scopesSupported
                ) ?? []

            // As for a 401: when the metadata, read for the first time, names
            // another resource, a token under the new key is used only if a
            // server the metadata lists issued it, and the token under the old
            // key gives its scopes to the step-up and is then cleared.
            let resource = try canonicalResource(for: endpoint)
            let keyChanged = resource != keyBefore
            let resolvedSuperseded = try await resolveSuperseded(
                keyBefore: keyBefore, resource: resource,
                previousToken: { try await tokens.load(for: keyBefore) })
            let supersededKey = resolvedSuperseded?.key ?? keyBefore
            let superseded = resolvedSuperseded?.token
            let pendingKeyChange = keyChanged || superseded != nil || pendingKeyChangeResource == resource
            let rawStored = try await tokens.load(for: resource)
            let stored = rawStored.flatMap { token in
                if pendingKeyChange {
                    return isUsableAfterKeyChange(token, metadata: metadata) ? token : nil
                }
                return isFromAnotherAuthorizationServer(token) || isBoundToAnotherKey(token) ? nil : token
            }

            // Another challenge obtained a token with these scopes meanwhile: retry with it.
            if let current = stored, !Self.matchesSent(current, sentToken: sentToken, sentDPoP: sentDPoP),
                !current.isExpired(),
                !lacks403Scopes(current, requiredScopes: requiredScopes),
                isUsableToken(current)
            {
                clearPendingKeyChange(for: resource)
                await clearSuperseded(superseded, for: supersededKey)
                return true
            }

            // RFC 6750 §3.1: record explicit `403 insufficient_scope` rejections
            // on the sent empty-scoped token (even if step-up attempt budget is
            // exhausted or PRM just changed `resource` / `dpop_bound_access_tokens_required`)
            // so concurrent/subsequent 401s neither retry nor burn its refresh token.
            if let explicit403Scopes = requiredRefreshScopes(
                for: challenge, scopesSupported: metadata.scopesSupported)
            {
                try await recordExplicit403EmptyGrantRejections(
                    explicit403Scopes,
                    storedToken: rawStored,
                    storedTokenAllowed: rawStored.map { !pendingKeyChange || isIssued($0, byServerOf: metadata) }
                        ?? false,
                    superseded: { resolvedSuperseded },
                    resource: resource,
                    sentToken: sentToken,
                    sentDPoP: sentDPoP)
            }

            let existingScopes = Set(((stored ?? superseded)?.scopes ?? []).flatMap(scopeSelector.parseScopeString))
            let upgradedScopes = existingScopes.union(requiredScopes)
            let resourceKey = try discoveryClient.metadataDiscovery.canonicalResourceURI(
                from: endpoint
            ).absoluteString
            let operationAttemptKey = normalizedOperationKey(operationKey)
            // `offline_access` added by the SDK (SEP-2207) is not part of
            // the upgrade, so it does not start a new count of attempts.
            let attemptScopes =
                requestsOfflineAccess && !requiredScopes.contains(OAuthScopeValue.offlineAccess)
                ? upgradedScopes.subtracting([OAuthScopeValue.offlineAccess]) : upgradedScopes
            let attemptKey =
                "\(resourceKey)|\(operationAttemptKey)|\(attemptScopes.sorted().joined(separator: " "))"
            let allowed = state.withLock { state in
                let attempts = state.stepUpAttempts[attemptKey, default: 0]
                guard attempts < state.configuration.authorizationLimits.maximumScopeUpgradeAttempts else { return false }
                state.stepUpAttempts[attemptKey] = attempts + 1
                return true
            }
            guard allowed else { return false }

            let providerRequestedScopes = upgradedScopes.isEmpty ? nil : upgradedScopes
            scopeUpgradeFailure = true
            allowsWaiterRefresh = true
            let providerContext = try await makeAccessTokenProviderContext(
                statusCode: statusCode,
                endpoint: endpoint,
                challenge: challenge,
                metadata: metadata,
                requestedScopes: providerRequestedScopes,
                session: session
            )
            if let externalToken = try await fetchAccessTokenFromProvider(
                context: providerContext,
                session: session
            ) {
                try await storeExternalAccessToken(
                    externalToken,
                    requestedScopes: providerContext.requestedScopes,
                    authorizationServer: providerContext.authorizationServer,
                    for: providerContext.resource
                )
                await clearSuperseded(superseded, for: supersededKey)
                return true
            }

            try await acquireToken(
                endpoint: endpoint,
                metadata: metadata,
                requestedScopes: upgradedScopes,
                session: session
            )
            await clearSuperseded(superseded, for: supersededKey)
            return true

        default:
            return false
        }
    }

    /// Requires the MCP endpoint to use HTTPS, or HTTP on a loopback host,
    /// without a fragment, then renews the access token when it expires
    /// within ``OAuthConfiguration/proactiveRefreshWindow``: with its
    /// refresh token, or with a new `client_credentials` or `jwt-bearer` grant.
    ///
    /// A failed renewal is ignored; the `401` path recovers.
    ///
    /// - Parameters:
    ///   - endpoint: The MCP endpoint the request goes to.
    ///   - session: The `URLSession` for token requests.
    /// - Throws: ``OAuthAuthorizationError/insecureEndpoint`` for an
    ///   insecure endpoint, ``OAuthAuthorizationError/invalidResourceURI`` for a
    ///   URL with a fragment or missing host, an error of the token storage when
    ///   it can't load the token, or `CancellationError`.
    public func prepare(for endpoint: URL, session: URLSession) async throws {
        try validateEndpoint(endpoint)
        servedEndpoint = endpoint
        guard configuration.proactiveRefreshWindow > .zero else { return }
        // A resource the endpoint doesn't match has no token to renew; the
        // request reports the mismatch.
        guard let resource = try? canonicalResource(for: endpoint) else { return }
        guard let token = try await tokens.load(for: resource), !isUnvalidatedAfterKeyChange(token, for: resource),
            isDueForRenewal(token)
        else { return }
        try await gate.run {
            // Read again: a challenge may have changed the resource or refreshed the token while this one waited.
            guard let resource = try? canonicalResource(for: endpoint) else { return }
            guard let token = try await tokens.load(for: resource), !isUnvalidatedAfterKeyChange(token, for: resource),
                isDueForRenewal(token)
            else { return }
            if configuration.accessTokenProvider != nil, let metadata = protectedResourceMetadata {
                proactivelyRenewedToken = token.value
                var shouldFallThrough = false
                try await ignoringRenewalFailure {
                    let providerContext = try await makeAccessTokenProviderContext(
                        statusCode: 0,
                        endpoint: endpoint,
                        challenge: nil,
                        metadata: metadata,
                        requestedScopes: token.scopes.isEmpty ? nil : token.scopes,
                        session: session
                    )
                    if let externalToken = try await fetchAccessTokenFromProvider(
                        context: providerContext,
                        session: session
                    ) {
                        try await storeExternalAccessToken(
                            externalToken,
                            requestedScopes: providerContext.requestedScopes,
                            authorizationServer: providerContext.authorizationServer,
                            for: providerContext.resource
                        )
                        await clearPendingSuperseded(excluding: providerContext.resource)
                    } else {
                        shouldFallThrough = true
                    }
                }
                guard shouldFallThrough else { return }
            }
            guard let asMeta = authorizationServerMetadata,
                configuration.endpointOverrides.tokenEndpoint != nil || asMeta.tokenEndpoint != nil
            else { return }
            guard let refreshToken = token.refreshToken else {
                // Grants without user interaction get a new token before
                // this one expires; a failure leaves the 401 path to recover.
                guard configuration.grantType == .jwtBearer || configuration.grantType == .clientCredentials,
                    let metadata = protectedResourceMetadata
                else { return }
                proactivelyRenewedToken = token.value
                try await ignoringRenewalFailure {
                    try await acquireToken(
                        endpoint: endpoint, metadata: metadata,
                        requestedScopes: token.scopes.isEmpty ? nil : token.scopes, session: session)
                    await clearPendingSuperseded(excluding: resource)
                }
                return
            }

            proactivelyRenewedToken = token.value
            try await ignoringRenewalFailure {
                if case .refreshed = try await refreshAccessToken(
                    token,
                    refreshToken: refreshToken,
                    resource: resource,
                    asMetadata: asMeta,
                    session: session
                ) {
                    await clearPendingSuperseded(excluding: resource)
                }
            }
        }
    }

    /// Runs a proactive renewal, ignoring its failure: the `401` path
    /// recovers. A renewal that fails because the task is cancelled is not a
    /// try, so the next request makes it, and the cancellation is thrown.
    private func ignoringRenewalFailure(_ renewal: () async throws -> Void) async throws {
        do {
            try await renewal()
        } catch {
            guard error is CancellationError || Task.isCancelled else { return }
            proactivelyRenewedToken = nil
            throw CancellationError()
        }
    }

    /// Whether `prepare(for:session:)` replaces `token`: it expires within
    /// ``OAuthConfiguration/proactiveRefreshWindow``, and it was not tried already. For a
    /// token this authorizer stored with a lifetime shorter than the window,
    /// the window shrinks to half the time the token is sent (until
    /// 30 seconds before it expires), so it is
    /// not replaced on every request; a token that is never sent is left to
    /// the 401 path.
    private func isDueForRenewal(_ token: OAuthAccessToken) -> Bool {
        guard token.value != proactivelyRenewedToken else { return false }
        var window = configuration.proactiveRefreshWindow
        if let stored = storedTokenLifetime, stored.value == token.value {
            let lifetime = stored.lifetime
            if lifetime < window {
                let skew = OAuthAccessToken.defaultExpirySkew
                guard lifetime > skew else { return false }
                window = skew + (lifetime - skew) / 2
            }
        }
        return token.isExpired(skew: window)
    }

    // MARK: - Discovery

    /// The resource's metadata: the cached copy, or a fetched one when there
    /// is none, when the challenge names another metadata URL, or when
    /// `refresh` is set. A failed or synthesized refetch keeps a fetched
    /// copy. When the selected authorization server is no longer listed, the
    /// selection and the stored token are dropped, unless
    /// `endpointOverrides.authorizationServer` configures the server.
    private func discoverProtectedResourceMetadata(
        endpoint: URL,
        challenge: OAuthChallenge?,
        refresh: Bool = false,
        session: URLSession
    ) async throws -> DiscoveredProtectedResourceMetadata {
        let cached = protectedResourceMetadata
        let moved = challenge?.resourceMetadataURL.map { $0 != cachedProtectedResourceMetadataURL } ?? false
        if let cached, !moved, !refresh { return cached }

        var candidates: [URL] = []

        if let challengeURL = challenge?.resourceMetadataURL {
            try urlValidator.validateHTTPSOrLoopback(
                challengeURL, context: "Protected resource metadata URL")
            try urlValidator.rejectPrivateIP(
                challengeURL, context: "Protected resource metadata URL",
                allowingLoopback: OAuthURLPolicy.isLoopback(endpoint))
            candidates.append(challengeURL)
        }
        if let configuredURL = configuration.endpointOverrides.protectedResourceMetadataURL,
            !candidates.contains(configuredURL)
        {
            try urlValidator.validateHTTPSOrLoopback(
                configuredURL,
                context: "Configured protected resource metadata URL"
            )
            candidates.append(configuredURL)
        }

        for fallback in discoveryClient.metadataDiscovery.protectedResourceMetadataURLs(
            for: endpoint)
        where !candidates.contains(fallback) {
            candidates.append(fallback)
        }

        // Synthesized metadata only on first discovery, never in place of a
        // fetched copy.
        let fallbackIssuer =
            cached.map { $0.isFallback } ?? true
            ? try? discoveryClient.metadataDiscovery.authorizationServerFallbackIssuer(from: endpoint) : nil
        let metadata: DiscoveredProtectedResourceMetadata
        do {
            metadata = try await discoveryClient.fetchProtectedResourceMetadata(
                candidates: candidates, fallbackIssuer: fallbackIssuer, session: session)
        } catch let error where !moved && !(error is CancellationError) {
            guard let cached else { throw error }
            return cached
        }
        try validateProtectedResource(metadata: metadata, endpoint: endpoint)

        let resourceBefore = try canonicalResource(for: endpoint)
        let resourceAfter = try canonicalResource(for: endpoint, using: metadata)

        // A configured authorization server is used whatever the resource
        // lists, so the resource cannot move away from it.
        var switchedServer = false
        if configuration.endpointOverrides.authorizationServer == nil,
            let selected = selectedAuthorizationServer,
            !metadata.authorizationServers.contains(where: { authorizationServersMatch($0, selected) })
        {
            // Another server: the token, and its refresh token, belong to the
            // old one. Cleared under the key in use before the metadata
            // changes, and before the selection is dropped: until the clear
            // has finished, authorizationHeaders still checks tokens against
            // the old server, and a clear that fails leaves the state as it
            // was, so the next challenge makes the switch again.
            try await tokens.clear(for: resourceBefore)
            await clearPendingSuperseded(excluding: resourceBefore)
            switchedServer = true
        }
        // Publish metadata and any resource-key change atomically so no
        // concurrent authorizationHeaders(for:method:) call can resolve to
        // resourceAfter before pendingKeyChangeResource guards it.
        state.withLock { state in
            if switchedServer {
                state.pendingSuperseded = nil
                state.selectedAuthorizationServer = nil
                state.authorizationServerMetadata = nil
                state.refreshedTokenValue = nil
                state.refreshedEmptyGrants.removeAll()
                resetDynamicRegistrationLocked(&state)
            }
            state.protectedResourceMetadata = metadata
            state.cachedProtectedResourceMetadataURL = candidates.first
            if resourceAfter != resourceBefore {
                state.pendingKeyChangeResource = resourceAfter
            }
        }
        return metadata
    }

    private func validateProtectedResource(
        metadata: DiscoveredProtectedResourceMetadata, endpoint: URL
    ) throws {
        guard let resource = metadata.resource?.trimmingCharacters(in: .whitespacesAndNewlines),
            !resource.isEmpty
        else {
            return
        }

        guard let resourceURL = URL(string: resource) else {
            throw OAuthAuthorizationError.makeInvalidResourceURI(
                "Protected resource metadata contains an invalid resource URI"
            )
        }

        let expected = try discoveryClient.metadataDiscovery.canonicalResourceURI(from: endpoint)
        let actual = try discoveryClient.metadataDiscovery.canonicalResourceURI(from: resourceURL)
        guard discoveryClient.metadataDiscovery.protectedResourceMatches(
            resource: actual, endpoint: expected)
        else {
            throw OAuthAuthorizationError.makeProtectedResourceMismatch(
                expected: expected.absoluteString,
                actual: actual.absoluteString
            )
        }
    }

    private func resolveAuthorizationServerMetadata(
        metadata: DiscoveredProtectedResourceMetadata,
        endpoint: URL,
        session: URLSession
    ) async throws -> OAuthAuthorizationServerMetadata {
        let now = monotonicNow()
        let cached: OAuthAuthorizationServerMetadata? = state.withLock { state in
            if let rejected = state.rejectedRegistration, now >= rejected.expiresAt {
                // Cooldown elapsed: clear both the cached rejection and AS metadata so the retry
                // observes any server-side metadata or registration endpoint fixes.
                state.rejectedRegistration = nil
                state.authorizationServerMetadata = nil
                return nil
            }
            return state.authorizationServerMetadata
        }
        if let cached {
            return cached
        }

        let candidates: [URL]
        if let override = configuration.endpointOverrides.authorizationServer {
            try urlValidator.validateAuthorizationServer(
                override, context: "Authorization server issuer")
            candidates = [override]
        } else if let selected = selectedAuthorizationServer {
            candidates = [selected]
        } else {
            // A jwt-bearer assertion goes to a server the MCP server names
            // only after the opt-in: fail before any request to one.
            if configuration.grantType == .jwtBearer, configuration.endpointOverrides.tokenEndpoint == nil,
                !configuration.allowsDiscoveredAuthorizationServer
            {
                throw OAuthAuthorizationError.authorizationServerNotConfigured
            }
            guard !metadata.authorizationServers.isEmpty else {
                throw OAuthAuthorizationError.missingAuthorizationServer
            }
            candidates = Array(
                metadata.authorizationServers.prefix(OAuthFetchLimits.maxAuthorizationServerCandidates)
            )
        }
        // A server the resource names is on loopback only when the resource
        // is; one the application configures may be.
        let allowsLoopback =
            configuration.endpointOverrides.authorizationServer != nil || OAuthURLPolicy.isLoopback(endpoint)

        // The issuer of a jwt-bearer server is checked even when configured:
        // it is the audience of the assertion (RFC 7523 §3), and the ID-JAG
        // draft (§9.5) forbids metadata whose issuer differs (RFC 8414 §3.3).
        let trustedIssuer =
            configuration.grantType == .jwtBearer ? nil : configuration.endpointOverrides.authorizationServer
        let usesDefaultEndpointsFallback =
            metadata.isFallback && configuration.endpointOverrides.authorizationServer == nil
            // The jwt-bearer grant postdates 2025-03-26.
            && configuration.grantType != .jwtBearer
        let server: URL
        let asMetadata: OAuthAuthorizationServerMetadata
        do {
            (server, asMetadata) = try await discoveryClient.fetchAuthorizationServerMetadata(
                candidates: candidates, trustedIssuer: trustedIssuer,
                reportRefused: !usesDefaultEndpointsFallback, allowingLoopback: allowsLoopback, session: session)
        } catch OAuthAuthorizationError.authorizationServerMetadataDiscoveryFailed
            where usesDefaultEndpointsFallback
        {
            // 2025-03-26: a server without metadata serves the endpoints at its root.
            guard let origin = candidates.first else { throw OAuthAuthorizationError.missingAuthorizationServer }
            (server, asMetadata) = (origin, .defaultEndpoints(issuer: origin))
        }
        let switchedServer: Bool
        if let previous = selectedAuthorizationServer, !authorizationServersMatch(previous, server) {
            let resource = try canonicalResource(for: endpoint)
            try await tokens.clear(for: resource)
            await clearPendingSuperseded(excluding: resource)
            switchedServer = true
        } else {
            switchedServer = false
        }
        state.withLock { state in
            if switchedServer {
                state.pendingSuperseded = nil
                state.refreshedTokenValue = nil
                state.refreshedEmptyGrants.removeAll()
                resetDynamicRegistrationLocked(&state)
            } else if state.selectedAuthorizationServer == nil {
                state.refreshedEmptyGrants.removeAll { entry in
                    entry.grant.authorizationServer.map { !Self.authorizationServersMatch($0, server) } ?? false
                }
            }
            state.selectedAuthorizationServer = server
            state.authorizationServerMetadata = asMetadata
        }
        return asMetadata
    }

    /// Whether the selected authorization server is on a loopback host: only
    /// then may the endpoints its metadata names be on one.
    private var authorizationServerIsLoopback: Bool {
        OAuthURLPolicy.isLoopback(selectedAuthorizationServer)
    }

    // MARK: - Token Acquisition

    private func acquireToken(
        endpoint: URL,
        metadata: DiscoveredProtectedResourceMetadata,
        requestedScopes: Set<String>?,
        session: URLSession
    ) async throws {
        let asMetadata = try await resolveAuthorizationServerMetadata(
            metadata: metadata, endpoint: endpoint, session: session)
        try checkDPoPSupport(metadata: metadata, asMetadata: asMetadata)
        try await maybeRegisterClient(asMetadata: asMetadata, session: session)
        let resource = try canonicalResource(for: endpoint)

        switch configuration.grantType {
        case .clientCredentials:
            try await acquireTokenViaClientCredentials(
                resource: resource,
                requestedScopes: requestedScopes,
                asMetadata: asMetadata,
                session: session
            )
        case .authorizationCode:
            try await acquireTokenViaAuthorizationCode(
                resource: resource,
                requestedScopes: requestedScopes,
                asMetadata: asMetadata,
                session: session
            )
        case .jwtBearer:
            try await acquireTokenViaJWTBearer(
                resource: resource,
                requestedScopes: requestedScopes,
                asMetadata: asMetadata,
                session: session
            )
        default:
            // Every grant type the SDK defines is handled above.
            preconditionFailure("Unhandled grant type \(configuration.grantType)")
        }
    }

    /// RFC 7523 §2.1: presents the provider's JWT. A failed request throws:
    /// the grant is not retried and no other grant is tried.
    private func acquireTokenViaJWTBearer(
        resource: URL,
        requestedScopes: Set<String>?,
        asMetadata: OAuthAuthorizationServerMetadata,
        session: URLSession
    ) async throws {
        guard let assertionProvider = configuration.assertionProvider else {
            throw OAuthAuthorizationError.assertionProviderMissing
        }
        let overrides = configuration.endpointOverrides
        let pinned = overrides.authorizationServer != nil || overrides.tokenEndpoint != nil
        guard pinned || configuration.allowsDiscoveredAuthorizationServer else {
            throw OAuthAuthorizationError.authorizationServerNotConfigured
        }
        let tokenEndpoint = try resolveTokenEndpoint(asMetadata: asMetadata)
        guard let audience = asMetadata.issuer ?? selectedAuthorizationServer else {
            throw OAuthAuthorizationError.missingAuthorizationServer
        }
        let assertion = try await assertionProvider(
            OAuthConfiguration.AssertionContext(
                audience: audience.absoluteString, resource: resource, tokenEndpoint: tokenEndpoint,
                requestedScopes: requestedScopes),
            session)
        // A server the MCP server chose gets only an assertion meant for it,
        // which it can tell only from a readable `aud`.
        if !pinned {
            let claimed = Self.audiences(of: assertion) ?? []
            let expected = [audience.absoluteString, tokenEndpoint.absoluteString]
            guard claimed.contains(where: { claim in expected.contains { OAuthIssuer.matches(claim, $0) } }) else {
                throw OAuthAuthorizationError.makeAssertionAudienceMismatch(expected: expected, actual: claimed)
            }
        }

        var bodyParameters: [String: String] = configuration.additionalTokenRequestParameters
        bodyParameters[OAuthParameterName.grantType] = OAuthGrantTypeValue.jwtBearer
        bodyParameters[OAuthParameterName.assertion] = assertion
        bodyParameters[OAuthParameterName.resource] = resource.absoluteString
        if let scope = requestedScopes.flatMap(scopeSelector.serialize) {
            bodyParameters[OAuthParameterName.scope] = scope
        }
        let decoded = try await tokenEndpointClient.request(
            parameters: &bodyParameters,
            endpoint: tokenEndpoint,
            issuer: audience.absoluteString,
            authentication: configuration.authentication,
            dpop: dpopSigner,
            session: session
        )
        try await storeTokenResponse(decoded, requestedScopes: requestedScopes, for: resource)
    }

    /// The `aud` claim of a JWT (the strings of an array), or `nil` when
    /// `token` is not a JWT with one. A padded payload is read too.
    static func audiences(of token: String) -> [String]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var encoded = String(parts[1])
        while encoded.hasSuffix("=") { encoded.removeLast() }
        guard let payload = Data(base64URLEncoded: encoded),
            let claims = MCPJSON.jsonObject(with: payload)
        else { return nil }
        if let single = claims["aud"] as? String { return [single] }
        let strings = (claims["aud"] as? [Any])?.compactMap { $0 as? String } ?? []
        return strings.isEmpty ? nil : strings
    }

    private func acquireTokenViaClientCredentials(
        resource: URL,
        requestedScopes: Set<String>?,
        asMetadata: OAuthAuthorizationServerMetadata,
        session: URLSession
    ) async throws {
        let tokenEndpoint = try resolveTokenEndpoint(asMetadata: asMetadata)
        var bodyParameters: [String: String] = configuration.additionalTokenRequestParameters
        bodyParameters[OAuthParameterName.grantType] = OAuthGrantTypeValue.clientCredentials
        bodyParameters[OAuthParameterName.resource] = resource.absoluteString
        if let scope = requestedScopes.flatMap(scopeSelector.serialize) {
            bodyParameters[OAuthParameterName.scope] = scope
        }
        let decoded = try await tokenEndpointClient.request(
            parameters: &bodyParameters,
            endpoint: tokenEndpoint,
            issuer: (asMetadata.issuer ?? selectedAuthorizationServer)?.absoluteString,
            authentication: configuration.authentication,
            dpop: dpopSigner,
            session: session
        )
        try await storeTokenResponse(decoded, requestedScopes: requestedScopes, for: resource)
    }

    private func acquireTokenViaAuthorizationCode(
        resource: URL,
        requestedScopes: Set<String>?,
        asMetadata: OAuthAuthorizationServerMetadata,
        session: URLSession
    ) async throws {
        guard let authorizationEndpoint = asMetadata.authorizationEndpoint else {
            throw OAuthAuthorizationError.authorizationEndpointMissing
        }
        try urlValidator.validateAuthorizationServerAndHost(
            authorizationEndpoint, context: "Authorization endpoint", allowingLoopback: authorizationServerIsLoopback)
        guard let redirectURI = configuration.authorizationRedirectURI else {
            throw OAuthAuthorizationError.makeInvalidRedirectURI("")
        }
        try urlValidator.validateRedirectURI(redirectURI)
        try OAuthPKCE.checkSupport(in: asMetadata)

        guard !configuration.authentication.clientID.isEmpty else {
            throw OAuthAuthorizationError.registrationInformationRequired
        }

        let requestedScopes = Self.addingOfflineAccess(
            to: requestedScopes, if: requestsOfflineAccess, asMetadata: asMetadata)
        let verifier = OAuthPKCE.makeVerifier()
        let challenge = try OAuthPKCE.makeChallenge(from: verifier)
        let state = UUID().uuidString

        let authorizationURL = try authCodeFlow.buildURL(
            authorizationEndpoint: authorizationEndpoint,
            resource: resource,
            redirectURI: redirectURI,
            clientID: configuration.authentication.clientID,
            codeChallenge: challenge,
            scopes: requestedScopes,
            state: state,
            scopeSerializer: scopeSelector
        )

        let issuer = (asMetadata.issuer ?? selectedAuthorizationServer).map {
            AuthorizationCodeFlow.ExpectedIssuer(
                issuer: $0.absoluteString,
                isRequired: asMetadata.authorizationResponseIssParameterSupported == true)
        }
        let authorizationCode = try await authCodeFlow.perform(
            authorizationURL: authorizationURL,
            redirectURI: redirectURI,
            state: state,
            issuer: issuer,
            delegate: configuration.authorizationDelegate,
            session: session
        )

        let tokenEndpoint = try resolveTokenEndpoint(asMetadata: asMetadata)
        var bodyParameters: [String: String] = configuration.additionalTokenRequestParameters
        bodyParameters[OAuthParameterName.grantType] = OAuthGrantTypeValue.authorizationCode
        bodyParameters[OAuthParameterName.code] = authorizationCode
        bodyParameters[OAuthParameterName.codeVerifier] = verifier
        bodyParameters[OAuthParameterName.redirectURI] = redirectURI.absoluteString
        bodyParameters[OAuthParameterName.resource] = resource.absoluteString
        if let scope = requestedScopes.flatMap(scopeSelector.serialize) {
            bodyParameters[OAuthParameterName.scope] = scope
        }

        let decoded = try await tokenEndpointClient.request(
            parameters: &bodyParameters,
            endpoint: tokenEndpoint,
            issuer: (asMetadata.issuer ?? selectedAuthorizationServer)?.absoluteString,
            authentication: configuration.authentication,
            dpop: dpopSigner,
            session: session
        )
        try await storeTokenResponse(decoded, requestedScopes: requestedScopes, for: resource)
    }

    /// SEP-2207: whether authorization code requests add `offline_access`.
    private var requestsOfflineAccess: Bool {
        let configuration = configuration
        return configuration.requestsOfflineAccess && configuration.grantType == .authorizationCode
    }

    /// SEP-2207: `scopes` with `offline_access` added when `enabled`, the
    /// authorization server lists it in `scopes_supported`, and `scopes` is
    /// not empty. `nil` or empty scopes stay as they are, so a request that
    /// omits `scope` keeps the authorization server's default scopes.
    static func addingOfflineAccess(
        to scopes: Set<String>?,
        if enabled: Bool,
        asMetadata: OAuthAuthorizationServerMetadata
    ) -> Set<String>? {
        guard enabled, var scopes, !scopes.isEmpty,
            asMetadata.scopesSupported?.contains(OAuthScopeValue.offlineAccess) == true
        else { return scopes }
        scopes.insert(OAuthScopeValue.offlineAccess)
        return scopes
    }

    /// RFC 9449 §5.1, §5.2: the resource may require DPoP, and the
    /// authorization server must accept ES256 proofs.
    private func checkDPoPSupport(
        metadata: DiscoveredProtectedResourceMetadata,
        asMetadata: OAuthAuthorizationServerMetadata
    ) throws {
        guard dpopSigner != nil else {
            if metadata.dpopBoundAccessTokensRequired == true {
                throw OAuthAuthorizationError.dpopRequired
            }
            return
        }
        if let algorithms = asMetadata.dpopSigningAlgValuesSupported,
            !algorithms.contains(DPoPProofSigner.algorithm)
        {
            throw OAuthAuthorizationError.makeDPoPAlgorithmUnsupported(supported: algorithms)
        }
    }

    // MARK: - Token Refresh

    private enum RefreshResult {
        case refreshed
        case insufficientScope
        case ineligible
        case failed
    }

    /// Returns the token-endpoint authentication and issuer eligibility for
    /// refreshing `token` at `asMetadata`, or `nil` when refresh cannot run
    /// (DPoP key mismatch, DPoP-required resource without a signer, unsupported
    /// DPoP proof algorithm, expired/foreign DCR credentials, issuer mismatch,
    /// missing stored `client_id` after relaunch, or unresolvable token endpoint).
    private func resolveRefreshAuthentication(
        for token: OAuthAccessToken,
        asMetadata: OAuthAuthorizationServerMetadata
    ) -> (authentication: OAuthConfiguration.TokenEndpointAuthentication, tokenEndpoint: URL, selectedServer: URL?)? {
        // RFC 9449 §5: a public client presents a DPoP proof of the key the
        // refresh token was obtained with; the authorizer does not hold it.
        guard !isBoundToAnotherKey(token) else { return nil }
        // RFC 9449 §5.1 & RFC 9728 §2: do not spend a refresh token when DPoP
        // is required without a signer or the server rejects our proof algorithm.
        let (requiresDPoP, secretExpiry, registrationIssuer, auth, selectedServer) = state.withLock {
            (
                $0.protectedResourceMetadata?.dpopBoundAccessTokensRequired == true,
                $0.clientSecretExpiresAt,
                $0.registrationIssuer,
                $0.configuration.authentication,
                $0.selectedAuthorizationServer
            )
        }
        if requiresDPoP, dpopSigner == nil {
            return nil
        }
        if dpopSigner != nil,
            let algorithms = asMetadata.dpopSigningAlgValuesSupported,
            !algorithms.contains(DPoPProofSigner.algorithm)
        {
            return nil
        }
        if let secretExpiry, Date() >= secretExpiry {
            return nil
        }
        if let registrationIssuer,
            selectedServer.map({ !authorizationServersMatch(registrationIssuer, $0) }) ?? true
        {
            return nil
        }
        if let issuer = token.authorizationServer {
            guard let selectedServer, authorizationServersMatch(issuer, selectedServer)
            else { return nil }
        } else {
            let overrides = configuration.endpointOverrides
            guard overrides.authorizationServer != nil || overrides.tokenEndpoint != nil else { return nil }
        }
        // After a relaunch, dynamically registered credentials are not in memory;
        // refresh as a public client using the stored client_id (issuer or endpoint
        // override trust was already verified above) unless the AS explicitly excludes
        // `"none"`, and skip refresh otherwise.
        let refreshAuthentication: OAuthConfiguration.TokenEndpointAuthentication
        switch auth.method {
        case .dynamicRegistration,
            .publicClient where auth.clientID.isEmpty,
            .clientIDMetadataDocument where asMetadata.clientIDMetadataDocumentSupported != true:
            guard let storedClientID = token.clientID, !storedClientID.isEmpty else { return nil }
            if let supported = asMetadata.tokenEndpointAuthMethodsSupported, !supported.isEmpty,
                !supported.contains(OAuthTokenEndpointAuthMethod.none)
            {
                return nil
            }
            refreshAuthentication = .publicClient(clientID: storedClientID)
        default:
            refreshAuthentication = auth
        }
        let tokenEndpoint: URL
        do {
            tokenEndpoint = try resolveTokenEndpoint(asMetadata: asMetadata)
        } catch {
            return nil
        }
        return (refreshAuthentication, tokenEndpoint, selectedServer)
    }

    /// Refreshes `token` at the selected server, only if that server issued
    /// it. A token without a recorded server is refreshed only at a
    /// configured server or token endpoint. Returns `.insufficientScope` when
    /// `requiredScopes` names resource scopes absent from a known grant or
    /// re-challenges an empty-scoped grant inside its immediate retry window
    /// or confirmed-rejected scope set (RFC 6749 §6) without calling the token
    /// endpoint, `.ineligible` when local credential/issuer/DPoP prechecks
    /// prevent refreshing without contacting the token endpoint, and `.failed`
    /// when the server refuses the refresh with a 4xx or answers with a
    /// `Bearer` token for a resource that requires DPoP-bound tokens, which is
    /// not stored: the challenge goes on to a full grant.
    private func refreshAccessToken(
        _ token: OAuthAccessToken,
        refreshToken: String,
        resource: URL,
        sourceResource: URL? = nil,
        requiredScopes: Set<String>? = nil,
        sentToken: String? = nil,
        sentDPoP: Bool = false,
        asMetadata: OAuthAuthorizationServerMetadata,
        session: URLSession
    ) async throws -> RefreshResult {
        guard let resolved = resolveRefreshAuthentication(for: token, asMetadata: asMetadata) else {
            return .ineligible
        }
        let refreshAuthentication = resolved.authentication
        let tokenEndpoint = resolved.tokenEndpoint
        let selectedServer = resolved.selectedServer

        // Normalize stored scopes so untrimmed, multi-token, or whitespace-only
        // entries neither trigger false subset mismatches nor serialize illegal
        // whitespace scope parameters on the wire.
        let grantedScopes = Set(token.scopes.flatMap(scopeSelector.parseScopeString))
        let requiredResourceScopes: Set<String> =
            requiredScopes.map(normalizedResourceScopes) ?? []
        // RFC 6749 §6: a refresh request MUST NOT include any scope not
        // originally granted. When a 401 explicitly requires resource scopes
        // outside a known grant (or re-challenges an empty-scoped token whose
        // grant was confirmed rejected or is inside its immediate post-refresh
        // retry window), skip refresh without calling the token endpoint so the
        // challenge acquires a new token while keeping the working refresh
        // token until acquisition succeeds.
        let matchesSentToken = Self.matchesSent(token, sentToken: sentToken, sentDPoP: sentDPoP)
        let emptyGrantCheck: EmptyGrantScopeCheck =
            matchesSentToken ? .refreshOrConfirmedRejected : .confirmedRejectedOnly
        if lacksRequiredScopes(
            token, for: resource, sourceResource: sourceResource, requiredScopes: requiredScopes,
            emptyGrantCheck: emptyGrantCheck)
        {
            if matchesSentToken {
                recordConfirmedRejectedEmptyGrantScopes(
                    requiredScopes, for: token, resource: sourceResource ?? resource)
            }
            return .insufficientScope
        }

        // RFC 6749 §6 & SEP-2207: refresh with the scopes originally granted to
        // `token` (omitting `scope` when none were recorded), so reactive 401
        // and proactive renewals keep stepped-up scopes and granted
        // `offline_access` without ever requesting an ungranted scope.
        let requestedScopes = grantedScopes.isEmpty ? nil : grantedScopes
        var bodyParameters: [String: String] = configuration.additionalTokenRequestParameters
        bodyParameters[OAuthParameterName.grantType] = OAuthGrantTypeValue.refreshToken
        bodyParameters[OAuthParameterName.refreshToken] = refreshToken
        bodyParameters[OAuthParameterName.resource] = resource.absoluteString
        let sentScopes: Set<String>?
        if let scope = requestedScopes.flatMap(scopeSelector.serialize),
            !scope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            bodyParameters[OAuthParameterName.scope] = scope
            sentScopes = requestedScopes
        } else {
            bodyParameters.removeValue(forKey: OAuthParameterName.scope)
            // Pass normalized `grantedScopes` when `token.scopes` was non-empty
            // so omitted response scopes keep granted scopes (including
            // `offline_access`) while cleaning untrimmed or whitespace entries.
            sentScopes = token.scopes.isEmpty ? nil : grantedScopes
        }

        do {
            let decoded = try await tokenEndpointClient.request(
                parameters: &bodyParameters,
                endpoint: tokenEndpoint,
                issuer: (asMetadata.issuer ?? selectedServer)?.absoluteString,
                authentication: refreshAuthentication,
                dpop: dpopSigner,
                session: session
            )
            let refreshClientID = refreshAuthentication.clientID.isEmpty ? nil : refreshAuthentication.clientID
            guard
                try await storeTokenResponse(
                    decoded, requestedScopes: sentScopes, refreshing: token,
                    sourceResource: sourceResource,
                    markExplicitScope401Refresh: !requiredResourceScopes.isEmpty,
                    clientID: refreshClientID, for: resource)
            else {
                return .failed
            }
            return .refreshed
        } catch let error as OAuthAuthorizationError {
            if error.code == .tokenRequestFailed, let statusCode = error.statusCode,
                (400..<500).contains(statusCode),
                // Timed out or rate limited: the refresh token may still be good.
                statusCode != 408, statusCode != 429
            {
                return .failed
            }
            throw error
        }
    }

    // MARK: - Client Registration

    /// Whether a 401/403 challenge should refresh Protected Resource Metadata because an unpinned
    /// authorization server has a cached registration rejection or missing AS metadata after a
    /// prior PRM fetch (for example after a metadata-driven registration refusal or a failed
    /// post-cooldown AS metadata refetch), so a server switch can recover even with empty storage.
    private var shouldRefreshPRMForRegistrationState: Bool {
        state.withLock {
            guard $0.configuration.endpointOverrides.authorizationServer == nil else { return false }
            return $0.rejectedRegistration != nil
                || ($0.protectedResourceMetadata != nil && $0.authorizationServerMetadata == nil)
        }
    }

    /// Resets dynamically registered credentials and attempt tracking to
    /// `configuredAuthentication` when switching authorization servers.
    private func resetDynamicRegistrationLocked(_ state: inout State) {
        guard state.registrationIssuer != nil
            || state.clientRegistrationAttempted
            || state.rejectedRegistration != nil
        else { return }
        state.configuration.authentication = configuredAuthentication
        state.registrationIssuer = nil
        state.clientSecretExpiresAt = nil
        state.clientRegistrationAttempted = false
        state.registrationAttemptIssuer = nil
        state.rejectedRegistration = nil
    }

    private func maybeRegisterClient(
        asMetadata: OAuthAuthorizationServerMetadata,
        session: URLSession
    ) async throws {
        enum RegistrationDecision {
            case skip
            case reject(OAuthAuthorizationError)
            case register(configuration: OAuthConfiguration, needsReset: Bool)
        }

        let configuredAuthentication = configuredAuthentication
        let decision: RegistrationDecision = state.withLock { state in
            // Cooldown expiry is handled in `resolveAuthorizationServerMetadata`, which runs
            // immediately before this method inside the same gate.
            if let rejected = state.rejectedRegistration,
                let selected = state.selectedAuthorizationServer,
                authorizationServersMatch(rejected.issuer, selected)
            {
                return .reject(rejected.error)
            }

            let isExpired = state.clientSecretExpiresAt.map { Date() >= $0 } ?? false
            // Defensive: server switches reset registration eagerly in discovery/metadata
            // resolution, but guard against any issuer mismatch here too (SEP-2352).
            let isForeignIssuer =
                if let registrationIssuer = state.registrationIssuer,
                    let selected = state.selectedAuthorizationServer
                {
                    !authorizationServersMatch(registrationIssuer, selected)
                } else {
                    false
                }
            let needsReset = isExpired || isForeignIssuer

            var registrationConfig = state.configuration
            if needsReset {
                // Register again from the configured authentication without clearing state
                // until `clientRegistrar.registerOutcome` returns `.registered` or `.notNeeded`,
                // so a failed, rejected, or cancelled attempt still blocks `refreshAccessToken`
                // from reusing an expired secret.
                registrationConfig.authentication = configuredAuthentication
            } else {
                if state.clientRegistrationAttempted, state.registrationIssuer == nil,
                    let selected = state.selectedAuthorizationServer,
                    let attempted = state.registrationAttemptIssuer,
                    !authorizationServersMatch(attempted, selected)
                {
                    // Registration was not possible at the previous server; try the new one.
                    state.clientRegistrationAttempted = false
                }
                guard !state.clientRegistrationAttempted else { return .skip }
            }

            switch registrationConfig.authentication.method {
            case .publicClient, .dynamicRegistration, .clientIDMetadataDocument: break
            case .clientSecretBasic, .clientSecretPost, .privateKeyJWT, .unauthenticated: return .skip
            }
            // The assertion identifies the client: nothing to register.
            guard registrationConfig.grantType != .jwtBearer else { return .skip }

            state.clientRegistrationAttempted = true
            state.registrationAttemptIssuer = state.selectedAuthorizationServer
            return .register(configuration: registrationConfig, needsReset: needsReset)
        }
        let registrationConfig: OAuthConfiguration
        let needsReset: Bool
        switch decision {
        case .skip:
            return
        case .reject(let error):
            throw error
        case .register(let config, let reset):
            registrationConfig = config
            needsReset = reset
        }

        let outcome: OAuthClientRegistrationOutcome
        do {
            outcome = try await clientRegistrar.registerOutcome(
                configuration: registrationConfig,
                asMetadata: asMetadata,
                allowingLoopback: authorizationServerIsLoopback,
                session: session
            )
        } catch {
            // Transient failures, 2xx decode failures, empty `client_id` responses, and missing
            // registration capability are retried on the next flow.
            // Clear cached AS metadata when registration was refused from metadata so the next
            // flow checks fresh AS metadata (and unpinned PRM) instead of wedging on stale metadata.
            // Preserve any expired secret state so `refreshAccessToken` remains guarded.
            state.withLock { state in
                state.clientRegistrationAttempted = false
                state.registrationAttemptIssuer = nil
                if let oauthError = error as? OAuthAuthorizationError {
                    switch oauthError.code {
                    case .registrationInformationRequired,
                        .clientIDMetadataDocumentNotSupported,
                        .privateIPAddressBlocked,
                        .insecureAuthorizationServerEndpoint,
                        .invalidResourceURI:
                        state.authorizationServerMetadata = nil
                    default:
                        break
                    }
                }
            }
            throw error
        }
        switch outcome {
        case .registered(let registration, let updatedAuth):
            state.withLock { state in
                state.configuration.authentication = updatedAuth
                state.registrationIssuer = state.selectedAuthorizationServer
                state.rejectedRegistration = nil
                if updatedAuth.usesClientSecret, let expiresAt = registration.clientSecretExpiresAt {
                    if expiresAt == 0 {
                        state.clientSecretExpiresAt = nil
                    } else if expiresAt < 0 {
                        // RFC 7591 §3.2.1: 0 means non-expiring; negative timestamps fail closed.
                        state.clientSecretExpiresAt = .distantPast
                    } else {
                        state.clientSecretExpiresAt = Date(timeIntervalSince1970: Double(expiresAt))
                    }
                } else {
                    state.clientSecretExpiresAt = nil
                }
            }
        case .rejectedClient(let error):
            // The server returned a 2xx response with a non-empty `client_id` (so a client record
            // may have been created), but with an unsupported auth method or missing secret.
            // Cache the rejection per issuer for a cooldown window to avoid creating orphaned
            // clients on repeated challenges while allowing recovery after server fixes.
            let expiresAt = AsyncSleeper.advance(monotonicNow(), by: rejectedRegistrationCooldown)
            state.withLock { state in
                state.clientRegistrationAttempted = false
                state.registrationAttemptIssuer = nil
                if let selected = state.selectedAuthorizationServer {
                    state.rejectedRegistration = (issuer: selected, error: error, expiresAt: expiresAt)
                }
            }
            throw error
        case .notNeeded:
            if needsReset {
                state.withLock { state in
                    state.configuration.authentication = configuredAuthentication
                    state.registrationIssuer = nil
                    state.clientSecretExpiresAt = nil
                    state.rejectedRegistration = nil
                }
            }
        }
    }

    // MARK: - State Helpers

    /// Stores a token response under `resource`, the `resource` the token
    /// request named. `previous` is the token a refresh replaces.
    /// A Bearer token for a resource whose metadata requires DPoP-bound tokens
    /// returns `false` during a refresh (so a full grant can try) and throws
    /// `dpopRequired` otherwise, as the resource would reject it.
    @discardableResult
    private func storeTokenResponse(
        _ decoded: OAuthTokenResponse,
        requestedScopes: Set<String>?,
        refreshing previous: OAuthAccessToken? = nil,
        sourceResource: URL? = nil,
        markExplicitScope401Refresh: Bool = false,
        clientID: String? = nil,
        for resource: URL
    ) async throws -> Bool {
        // A Bearer answer to a DPoP request is a downgrade (RFC 9449 §5): use it as Bearer.
        let boundKey =
            decoded.tokenType.caseInsensitiveCompare(OAuthTokenType.dpop) == .orderedSame
            ? dpopSigner?.thumbprint : nil
        // RFC 9728 §2: such a resource always requires DPoP-bound tokens.
        if boundKey == nil, protectedResourceMetadata?.dpopBoundAccessTokensRequired == true {
            guard previous == nil else { return false }
            throw OAuthAuthorizationError.dpopRequired
        }
        let scopeSet: Set<String>
        if let scope = decoded.scope {
            scopeSet = scopeSelector.parseScopeString(scope)
        } else {
            // RFC 6749 §5.1, §6: an omitted scope is the one requested, or
            // the one granted before when the refresh named none.
            scopeSet = requestedScopes ?? previous?.scopes ?? []
        }
        let expiresAt = decoded.expiresIn.map { Date().addingTimeInterval(TimeInterval($0)) }
        let token = OAuthAccessToken(
            value: decoded.accessToken,
            tokenType: boundKey == nil ? .bearer : .dpop,
            expiresAt: expiresAt,
            scopes: scopeSet,
            authorizationServer: selectedAuthorizationServer,
            // RFC 6749 §6: without a new refresh token, the old one stays valid.
            refreshToken: decoded.refreshToken ?? previous?.refreshToken,
            clientID: clientID ?? nonEmptyClientID() ?? previous?.clientID,
            keyThumbprint: boundKey
        )
        try await tokens.save(token, for: resource)
        let immediateRetryDeadline = AsyncSleeper.advance(monotonicNow(), by: emptyGrantRetryWindow)
        state.withLock { state in
            state.storedTokenLifetime = decoded.expiresIn.map { (decoded.accessToken, Duration.seconds($0)) }
            state.refreshedTokenValue = previous != nil ? decoded.accessToken : nil
            // RFC 6749 §6: a refresh of the same empty-scoped grant cannot widen
            // scopes, so carry forward any confirmed rejections across silent or
            // proactive refreshes until a new authorization grant replaces it.
            let inheritedConfirmed: [Set<String>]
            let previousResource = sourceResource ?? resource
            if scopeSet.isEmpty, let previous, let existing = state.refreshedEmptyGrant(for: previousResource),
                existing.matches(previous)
            {
                inheritedConfirmed = existing.confirmedRejectedScopes
            } else {
                inheritedConfirmed = []
            }
            state.setRefreshedEmptyGrant(
                scopeSet.isEmpty && (markExplicitScope401Refresh || !inheritedConfirmed.isEmpty)
                    ? State.RefreshedEmptyGrant(
                        tokenValue: decoded.accessToken,
                        isDPoPBound: token.isDPoPBound,
                        authorizationServer: token.authorizationServer,
                        keyThumbprint: boundKey,
                        immediateRetryDeadline: markExplicitScope401Refresh ? immediateRetryDeadline : nil,
                        confirmedRejectedScopes: inheritedConfirmed)
                    : nil,
                for: resource,
                preserving: resource)
            // A freshly stored token supersedes any earlier scope-upgrade wave flags
            // (including proactive renewals running ahead of queued 401 waiters).
            state.lastChallengeFailureWasScopeUpgradeOnly = false
            state.lastChallengeAllowsWaiterRefresh = false
            // A stored token is new, even with the value of the one tried.
            state.proactivelyRenewedToken = nil
            if state.pendingKeyChangeResource == resource {
                state.pendingKeyChangeResource = nil
            }
        }
        return true
    }

    /// Returns the configured `client_id` or `nil` if the authorizer has not yet been assigned one.
    private func nonEmptyClientID() -> String? {
        let id = configuration.authentication.clientID
        return id.isEmpty ? nil : id
    }

    private func resolveTokenEndpoint(
        asMetadata: OAuthAuthorizationServerMetadata
    ) throws -> URL {
        if let configuredEndpoint = configuration.endpointOverrides.tokenEndpoint {
            try urlValidator.validateAuthorizationServer(
                configuredEndpoint, context: "Configured token endpoint")
            return configuredEndpoint
        }

        guard let tokenEndpoint = asMetadata.tokenEndpoint else {
            throw OAuthAuthorizationError.tokenEndpointMissing
        }
        try urlValidator.validateAuthorizationServerAndHost(
            tokenEndpoint, context: "Token endpoint", allowingLoopback: authorizationServerIsLoopback)
        return tokenEndpoint
    }

    private func canonicalResource(for endpoint: URL) throws -> URL {
        try canonicalResource(for: endpoint, using: protectedResourceMetadata)
    }

    private func canonicalResource(
        for endpoint: URL, using metadata: DiscoveredProtectedResourceMetadata?
    ) throws -> URL {
        let endpointCanonical = try discoveryClient.metadataDiscovery.canonicalResourceURI(
            from: endpoint)

        if let configuredResource = configuration.endpointOverrides.resource {
            let configuredCanonical = try discoveryClient.metadataDiscovery.canonicalResourceURI(
                from: configuredResource)
            guard discoveryClient.metadataDiscovery.protectedResourceMatches(
                resource: configuredCanonical, endpoint: endpointCanonical)
            else {
                throw OAuthAuthorizationError.makeProtectedResourceMismatch(
                    expected: endpointCanonical.absoluteString,
                    actual: configuredCanonical.absoluteString
                )
            }
            return configuredCanonical
        }

        if let prmResourceString = metadata?.resource?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !prmResourceString.isEmpty,
            let prmResourceURL = URL(string: prmResourceString)
        {
            let prmCanonical = try discoveryClient.metadataDiscovery.canonicalResourceURI(
                from: prmResourceURL)
            guard discoveryClient.metadataDiscovery.protectedResourceMatches(
                resource: prmCanonical, endpoint: endpointCanonical)
            else {
                throw OAuthAuthorizationError.makeProtectedResourceMismatch(
                    expected: endpointCanonical.absoluteString,
                    actual: prmCanonical.absoluteString
                )
            }
            return prmCanonical
        }

        // Nothing names a resource: the resource is the endpoint the
        // authorizer serves, the `resource` its token requests sent
        // (RFC 8707 §2), so a request that the requestModifier moves to
        // another path of that origin finds the token saved for it. A URL
        // on another origin is another server: after discovery it fails as
        // a URL outside a named resource does, before it has no token.
        guard let servedEndpoint else { return endpointCanonical }
        let servedCanonical = try discoveryClient.metadataDiscovery.canonicalResourceURI(from: servedEndpoint)
        if DefaultOAuthMetadataDiscovery.haveSameOrigin(servedCanonical, endpointCanonical) {
            return servedCanonical
        }
        guard metadata == nil else {
            throw OAuthAuthorizationError.makeProtectedResourceMismatch(
                expected: endpointCanonical.absoluteString,
                actual: servedCanonical.absoluteString
            )
        }
        return endpointCanonical
    }

    private func authorizationServersMatch(_ lhs: URL, _ rhs: URL) -> Bool {
        Self.authorizationServersMatch(lhs, rhs)
    }

    private static func authorizationServersMatch(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let lhs = normalizedAuthorizationServer(lhs),
            let rhs = normalizedAuthorizationServer(rhs)
        else {
            return false
        }
        return lhs == rhs
    }

    private static func normalizedAuthorizationServer(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let scheme = components.scheme?.lowercased(),
            let host = components.host?.lowercased(),
            !host.isEmpty,
            scheme == OAuthURLScheme.http || scheme == OAuthURLScheme.https
        else {
            return nil
        }
        components.scheme = scheme
        components.host = host
        components.query = nil
        components.fragment = nil
        if components.path == "/" { components.path = "" }
        return components.url
    }

    // MARK: - External Token Provider

    private func fetchAccessTokenFromProvider(
        context: OAuthConfiguration.AccessTokenProviderContext,
        session: URLSession
    ) async throws -> OAuthAccessToken? {
        guard let provider = configuration.accessTokenProvider else { return nil }
        guard let token = try await provider(context, session), !token.value.isEmpty else { return nil }
        return token
    }

    private func storeExternalAccessToken(
        _ token: OAuthAccessToken,
        requestedScopes: Set<String>?,
        authorizationServer: URL?,
        for resource: URL
    ) async throws {
        // Tokens from `accessTokenProvider` are always used as Bearer tokens.
        let accessToken = OAuthAccessToken(
            value: token.value,
            tokenType: .bearer,
            expiresAt: token.expiresAt,
            scopes: token.scopes.isEmpty ? (requestedScopes ?? []) : token.scopes,
            authorizationServer: token.authorizationServer ?? authorizationServer,
            refreshToken: token.refreshToken,
            clientID: token.clientID ?? nonEmptyClientID(),
            keyThumbprint: nil
        )
        try await tokens.save(accessToken, for: resource)
        state.withLock { state in
            state.storedTokenLifetime = nil
            state.refreshedTokenValue = nil
            state.setRefreshedEmptyGrant(nil, for: resource)
            state.lastChallengeFailureWasScopeUpgradeOnly = false
            state.lastChallengeAllowsWaiterRefresh = false
            if state.proactivelyRenewedToken != accessToken.value {
                state.proactivelyRenewedToken = nil
            }
            if state.pendingKeyChangeResource == resource {
                state.pendingKeyChangeResource = nil
            }
        }
    }

    private func makeAccessTokenProviderContext(
        statusCode: Int,
        endpoint: URL,
        challenge: OAuthChallenge?,
        metadata: DiscoveredProtectedResourceMetadata,
        requestedScopes: Set<String>?,
        session: URLSession
    ) async throws -> OAuthConfiguration.AccessTokenProviderContext {
        // A grant that cannot run fails before the authorization server is asked.
        if configuration.grantType == .jwtBearer, configuration.assertionProvider == nil,
            configuration.accessTokenProvider == nil
        {
            throw OAuthAuthorizationError.assertionProviderMissing
        }
        let asMetadata = try await resolveAuthorizationServerMetadata(
            metadata: metadata, endpoint: endpoint, session: session)
        let resource = try canonicalResource(for: endpoint)
        let authorizationServer = configuration.endpointOverrides.authorizationServer
            ?? selectedAuthorizationServer
            ?? metadata.authorizationServers.first
        let tokenEndpoint = configuration.endpointOverrides.tokenEndpoint ?? asMetadata.tokenEndpoint

        return OAuthConfiguration.AccessTokenProviderContext(
            statusCode: statusCode,
            endpoint: endpoint,
            resource: resource,
            authorizationServer: authorizationServer,
            authorizationEndpoint: asMetadata.authorizationEndpoint,
            tokenEndpoint: tokenEndpoint,
            registrationEndpoint: asMetadata.registrationEndpoint,
            challengedScopes: parsedChallengeScopes(for: challenge),
            scopesSupported: metadata.scopesSupported,
            requestedScopes: requestedScopes
        )
    }

    /// Parses the challenge's `scope` parameter via `scopeSelector`, preserving
    /// `nil` (absent) vs. `[]` (explicit empty `scope=""`).
    private func parsedChallengeScopes(for challenge: OAuthChallenge?) -> Set<String>? {
        challenge?.parameters["scope"].map(scopeSelector.parseScopeString)
    }

    private enum EmptyGrantScopeCheck {
        case confirmedRejectedOnly
        case refreshOrConfirmedRejected
    }

    private func normalizedResourceScopes(_ scopes: Set<String>) -> Set<String> {
        Set(scopes.flatMap(scopeSelector.parseScopeString)).subtracting([OAuthScopeValue.offlineAccess])
    }

    /// Whether `token`'s normalized grant lacks any resource scope named by a
    /// `403 insufficient_scope` challenge (excluding `offline_access`).
    private func lacks403Scopes(
        _ token: OAuthAccessToken,
        requiredScopes: Set<String>?
    ) -> Bool {
        guard let requiredScopes else { return false }
        let requiredResourceScopes = normalizedResourceScopes(requiredScopes)
        guard !requiredResourceScopes.isEmpty else { return false }
        let grantedResourceScopes = normalizedResourceScopes(token.scopes)
        return !requiredResourceScopes.isSubset(of: grantedResourceScopes)
    }

    /// Records `requiredScopes` as confirmed rejected for an active empty-scoped
    /// grant matching `token` and `resource`, keeping a bounded minimal antichain.
    /// Pass `createIfMissing: true` when a `403 insufficient_scope` directly
    /// confirms an initial empty-scoped token lacks those scopes.
    private func recordConfirmedRejectedEmptyGrantScopes(
        _ requiredScopes: Set<String>?,
        for token: OAuthAccessToken,
        resource: URL,
        preserving activeResource: URL? = nil,
        createIfMissing: Bool = false
    ) {
        guard let requiredScopes else { return }
        let requiredResourceScopes = normalizedResourceScopes(requiredScopes)
        guard !requiredResourceScopes.isEmpty else { return }
        let grantedScopes = Set(token.scopes.flatMap(scopeSelector.parseScopeString))
        guard grantedScopes.isEmpty else { return }
        state.withLock { state in
            if var existing = state.refreshedEmptyGrant(for: resource),
                existing.matches(token)
            {
                guard !existing.confirmedRejectedScopes.contains(where: { $0.isSubset(of: requiredResourceScopes) })
                else { return }
                var pruned = existing.confirmedRejectedScopes.filter {
                    !requiredResourceScopes.isSubset(of: $0)
                }
                if pruned.count >= State.RefreshedEmptyGrant.maxConfirmedRejectedScopeSets {
                    pruned.removeFirst(
                        pruned.count - State.RefreshedEmptyGrant.maxConfirmedRejectedScopeSets + 1)
                }
                pruned.append(requiredResourceScopes)
                existing.confirmedRejectedScopes = pruned
                state.setRefreshedEmptyGrant(existing, for: resource, preserving: activeResource ?? resource)
            } else if createIfMissing {
                state.setRefreshedEmptyGrant(
                    State.RefreshedEmptyGrant(
                        tokenValue: token.value,
                        isDPoPBound: token.isDPoPBound,
                        authorizationServer: token.authorizationServer,
                        keyThumbprint: token.keyThumbprint,
                        immediateRetryDeadline: nil,
                        confirmedRejectedScopes: [requiredResourceScopes]),
                    for: resource,
                    preserving: activeResource ?? resource)
            }
        }
    }

    /// Whether `token`'s normalized grant lacks any resource scope named by
    /// `requiredScopes` (excluding `offline_access`) for `resource`.
    ///
    /// When `token` recorded no scopes, returns `false` unless `token` is a
    /// usable empty-scoped token under `resource` whose `confirmedRejectedScopes`
    /// includes a subset of the required resource scopes (for the lifetime of
    /// the grant, matching non-empty grants under RFC 6749 §6), or (under
    /// `.refreshOrConfirmedRejected`) the token is not actually expired
    /// (`!isExpired(skew: .zero)`) and its immediate post-refresh retry window
    /// has not yet elapsed.
    private func lacksRequiredScopes(
        _ token: OAuthAccessToken,
        for resource: URL,
        sourceResource: URL? = nil,
        requiredScopes: Set<String>?,
        emptyGrantCheck: EmptyGrantScopeCheck = .confirmedRejectedOnly
    ) -> Bool {
        guard let requiredScopes else { return false }
        let requiredResourceScopes = normalizedResourceScopes(requiredScopes)
        guard !requiredResourceScopes.isEmpty else { return false }
        let grantedScopes = Set(token.scopes.flatMap(scopeSelector.parseScopeString))
        if grantedScopes.isEmpty {
            let tokenResource = sourceResource ?? resource
            guard let refreshed = state.withLock({ $0.refreshedEmptyGrant(for: tokenResource) }),
                refreshed.matches(token),
                isEligibleSuperseded(token)
            else { return false }
            if refreshed.confirmedRejectedScopes.contains(where: { $0.isSubset(of: requiredResourceScopes) }) {
                return true
            }
            switch emptyGrantCheck {
            case .confirmedRejectedOnly:
                return false
            case .refreshOrConfirmedRejected:
                guard tokenResource == resource,
                    isUsableToken(token),
                    !token.isExpired(skew: .zero),
                    let deadline = refreshed.immediateRetryDeadline
                else { return false }
                return monotonicNow() < deadline
            }
        }
        return !requiredResourceScopes.isSubset(of: grantedScopes)
    }

    /// Resolves explicit 401 challenge scopes through `scopeSelector` without
    /// falling back to Protected Resource Metadata `scopes_supported` when the
    /// challenge omits `scope` or specifies an explicit empty `scope=""`.
    private func requiredRefreshScopes(
        for challenge: OAuthChallenge?,
        scopesSupported: [String]?
    ) -> Set<String>? {
        guard let challenged = parsedChallengeScopes(for: challenge), !challenged.isEmpty else {
            return nil
        }
        return scopeSelector.selectScopes(
            challengeScopes: challenged,
            scopesSupported: scopesSupported
        )
    }

    /// Selects scopes from `challenge` (preserving an explicit empty `scope`
    /// parameter so it does not fall back to `scopesSupported`) and honors custom
    /// ``OAuthScopeSelecting/parseScopeString(_:)`` implementations.
    private func selectScopes(
        for challenge: OAuthChallenge?,
        scopesSupported: [String]?
    ) -> Set<String>? {
        scopeSelector.selectScopes(
            challengeScopes: parsedChallengeScopes(for: challenge),
            scopesSupported: scopesSupported
        )
    }

    private func normalizedOperationKey(_ operationKey: String?) -> String {
        guard let operationKey else { return "<unknown>" }
        let normalized = operationKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? "<unknown>" : normalized
    }
}

// MARK: - Token Store

/// The authorizer's access to its ``OAuthTokenStorage``: loads run concurrently,
/// writes one at a time.
///
/// Lock order: `OAuthAuthorizer.gate` may be held while waiting for `writes`,
/// never the reverse, and a `writes` body only calls the storage. So the two
/// gates can't deadlock. Internal, not private, so tests can read `writes`.
struct TokenStore: Sendable {
    let storage: any OAuthTokenStorage
    let writes = AsyncGate()

    func load(for resource: URL) async throws -> OAuthAccessToken? {
        try await storage.load(for: resource)
    }

    /// Saves `token`. Waits for the gate even when the task is cancelled: the
    /// token endpoint has issued the token, and may have rotated the refresh
    /// token it replaces (OAuth 2.1 §4.3.1).
    func save(_ token: OAuthAccessToken, for resource: URL) async throws {
        try await writes.run(ignoringCancellation: true) {
            try await storage.save(token, for: resource)
        }
    }

    func clear(for resource: URL) async throws {
        try await writes.run { try await storage.clear(for: resource) }
    }

    /// Clears the token stored for `resource` if it is still `token` and
    /// `shouldClear` still holds for it: compare-then-clear, with no write
    /// between the compare and the clear.
    @discardableResult
    func clear(
        _ token: OAuthAccessToken, for resource: URL,
        if shouldClear: @Sendable (OAuthAccessToken) -> Bool
    ) async throws -> Bool {
        try await writes.run {
            guard let current = try await storage.load(for: resource),
                current.value == token.value, shouldClear(current)
            else { return false }
            try await storage.clear(for: resource)
            return true
        }
    }
}
#endif
