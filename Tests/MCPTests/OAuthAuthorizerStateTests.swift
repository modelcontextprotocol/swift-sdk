#if HTTPClient
@preconcurrency import Foundation
import Synchronization
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// Shared authorizer state: transient discovery failures, the binding of
// refresh tokens to their server, and concurrent challenges.

/// Records token requests and answers them with numbered tokens.
final class RecordingTokenClient: OAuthTokenRequesting, @unchecked Sendable {
    struct Call {
        let endpoint: URL
        let grantType: String?
        let refreshToken: String?
        let scope: String?
        /// The `resource` parameter (RFC 8707 §2).
        let resource: String?
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    private var issued = 0
    /// The tokens are `<prefix>-1`, `<prefix>-2`, ...
    let prefix: String
    /// Grant types answered with HTTP 400 `invalid_grant`.
    var refusedGrants: Set<String> = []
    /// An HTTP status, without an `error` member, that refresh requests get.
    var refreshStatus: Int?
    /// Refuses refresh requests whose `resource` equals this string with HTTP 400 `invalid_target`.
    var refusedRefreshResource: String?
    /// Token type returned in responses (default `"Bearer"`).
    var tokenType = "Bearer"
    var expiresIn = 3600
    var delay: Duration = .zero
    /// Answers without `refresh_token`, as RFC 6749 §6 allows.
    var omitsRefreshToken = false
    /// Awaited before each answer, after the call is recorded.
    var beforeAnswer: (@Sendable () async -> Void)?

    var calls: [Call] { lock.withLock { recorded } }

    init(prefix: String = "token") {
        self.prefix = prefix
    }

    func request(
        parameters: inout [String: String],
        endpoint: URL,
        issuer: String?,
        authentication: OAuthConfiguration.TokenEndpointAuthentication,
        dpop: DPoPProofSigner?,
        session: URLSession
    ) async throws -> OAuthTokenResponse {
        let grant = parameters[OAuthParameterName.grantType]
        let number: Int = lock.withLock {
            recorded.append(
                Call(
                    endpoint: endpoint, grantType: grant, refreshToken: parameters[OAuthParameterName.refreshToken],
                    scope: parameters[OAuthParameterName.scope], resource: parameters[OAuthParameterName.resource]))
            issued += 1
            return issued
        }
        if delay > .zero { try await Task.sleep(for: delay) }
        if let beforeAnswer { await beforeAnswer() }
        if grant == "refresh_token", let refreshStatus {
            throw OAuthAuthorizationError.makeTokenRequestFailed(statusCode: refreshStatus, oauthError: nil)
        }
        if grant == "refresh_token", let refusedRefreshResource,
            parameters[OAuthParameterName.resource] == refusedRefreshResource
        {
            throw OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 400, oauthError: "invalid_target")
        }
        if let grant, refusedGrants.contains(grant) {
            throw OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 400, oauthError: "invalid_grant")
        }
        return OAuthTokenResponse(
            accessToken: "\(prefix)-\(number)", tokenType: tokenType, expiresIn: expiresIn, scope: nil,
            refreshToken: omitsRefreshToken ? nil : "refresh-\(number)")
    }
}

/// An authorization code flow that waits for `release()` and then returns
/// a code, or throws `error` when set.
final class GatedAuthCodeFlow: OAuthAuthorizationCodeFlowing, @unchecked Sendable {
    private let lock = NSLock()
    private var performs = 0
    private let (released, releaseSink) = AsyncStream<Void>.makeStream()
    private let enteredSink: AsyncStream<Void>.Continuation
    /// Yields when a flow starts.
    let entered: AsyncStream<Void>
    var error: (any Error)?

    init() {
        (entered, enteredSink) = AsyncStream<Void>.makeStream()
    }

    var performCount: Int { lock.withLock { performs } }

    func release() { releaseSink.finish() }

    func buildURL(
        authorizationEndpoint: URL, resource: URL, redirectURI: URL, clientID: String, codeChallenge: String,
        scopes: Set<String>?, state: String, scopeSerializer: any OAuthScopeSelecting
    ) throws -> URL {
        authorizationEndpoint
    }

    func perform(
        authorizationURL: URL, redirectURI: URL, state: String, issuer: AuthorizationCodeFlow.ExpectedIssuer?,
        delegate: (any OAuthAuthorizationDelegate)?, session: URLSession
    ) async throws -> String {
        lock.withLock { performs += 1 }
        enteredSink.yield()
        for await _ in released {}
        if let error { throw error }
        return "code"
    }
}

/// Counts the endpoint checks each challenge starts with.
final class CountingURLValidator: OAuthURLValidating, @unchecked Sendable {
    private let lock = NSLock()
    private var checks = 0

    var endpointChecks: Int { lock.withLock { checks } }

    func validateHTTPSOrLoopback(_ url: URL, context: String) throws { lock.withLock { checks += 1 } }
    func validateAuthorizationServer(_ url: URL, context: String) throws {}
    func validateRedirectURI(_ url: URL) throws {}
    func isPrivateIPHost(_ host: String) -> Bool { false }
}

/// Fails the first registration, then registers `registered`.
final class FlakyClientRegistrar: OAuthClientRegistering, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    var registerCallCount: Int { lock.withLock { calls } }

    func registerOutcome(
        configuration: OAuthConfiguration, asMetadata: OAuthAuthorizationServerMetadata, allowingLoopback: Bool,
        session: URLSession
    ) async throws -> OAuthClientRegistrationOutcome {
        let call: Int = lock.withLock {
            calls += 1
            return calls
        }
        if call == 1 { throw URLError(.timedOut) }
        return .registered(
            response: OAuthClientRegistrationResponse(
                clientID: "registered", clientSecret: "secret", tokenEndpointAuthMethod: "client_secret_basic",
                clientSecretExpiresAt: nil),
            updatedAuthentication: .clientSecretBasic(clientID: "registered", clientSecret: "secret")
        )
    }
}

struct UserCancelledAuthorization: Error {}

/// A token storage that is an actor, as one backed by the Keychain may be.
/// One `load(for:)` can be held after it has read the token, the next
/// `clear(for:)` can be held before it clears, and the operations named in
/// `failing` throw.
actor ControllableTokenStorage: OAuthTokenStorage {
    struct Failure: Error, Equatable {
        let operation: String
    }

    private var tokens: [URL: OAuthAccessToken] = [:]
    private var loads = 0
    private var heldLoad: Int?
    private var heldContinuation: CheckedContinuation<Void, Never>?
    private var failing: Set<String> = []
    private var failingLoadResources: Set<URL> = []
    private var holdsNextClear = false
    private var heldClear: CheckedContinuation<Void, Never>?

    /// Whether a `clear(for:)` is held, waiting for `releaseClear()`.
    var isHoldingClear: Bool { heldClear != nil }

    /// Holds the next `clear(for:)`, before it clears.
    func holdNextClear() { holdsNextClear = true }

    /// Lets the held `clear(for:)` clear.
    func releaseClear() {
        heldClear?.resume()
        heldClear = nil
    }

    /// Whether a `load(for:)` is held, waiting for `releaseLoad()`.
    var isHoldingLoad: Bool { heldContinuation != nil }

    /// Holds the `number`th `load(for:)` from now, after it has read the token.
    func holdLoad(_ number: Int) { heldLoad = loads + number }

    /// Lets the held `load(for:)` return the token it read.
    func releaseLoad() {
        heldContinuation?.resume()
        heldContinuation = nil
    }

    /// Makes the named operations (`load`, `save`, `clear`) throw ``Failure``.
    func fail(_ operations: Set<String>) { failing = operations }

    /// Makes `load(for:)` throw ``Failure`` for the given resources only.
    func failLoad(for resources: Set<URL>) { failingLoadResources = resources }

    /// The stored token, read without counting as a `load(for:)`.
    func token(for resource: URL) -> OAuthAccessToken? { tokens[resource] }

    func load(for resource: URL) async throws -> OAuthAccessToken? {
        if failing.contains("load") || failingLoadResources.contains(resource) {
            throw Failure(operation: "load")
        }
        loads += 1
        let token = tokens[resource]
        if loads == heldLoad {
            await withCheckedContinuation { heldContinuation = $0 }
        }
        return token
    }

    func save(_ token: OAuthAccessToken, for resource: URL) throws {
        if failing.contains("save") { throw Failure(operation: "save") }
        tokens[resource] = token
    }

    func clear(for resource: URL) async throws {
        if failing.contains("clear") { throw Failure(operation: "clear") }
        if holdsNextClear {
            holdsNextClear = false
            await withCheckedContinuation { heldClear = $0 }
        }
        tokens[resource] = nil
    }
}

/// Waits until `condition` holds, for at most `limit`.
private func waitUntil(within limit: Duration = .seconds(5), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + limit
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("Condition not met within \(limit)")
            return
        }
        try await Task.sleep(for: .milliseconds(1))
    }
}

private func asMetadata(_ issuer: URL) -> (server: URL, metadata: OAuthAuthorizationServerMetadata) {
    (
        issuer,
        OAuthAuthorizationServerMetadata(
            issuer: issuer,
            authorizationEndpoint: issuer.appendingPathComponent("authorize"),
            tokenEndpoint: issuer.appendingPathComponent("token"),
            registrationEndpoint: nil,
            codeChallengeMethodsSupported: ["S256"],
            tokenEndpointAuthMethodsSupported: nil,
            clientIDMetadataDocumentSupported: nil)
    )
}

@Suite("OAuthAuthorizer state")
struct OAuthAuthorizerStateTests {
    let endpoint = URL(string: "https://mcp.example.com/mcp")!
    let serverA = URL(string: "https://a.example.com")!
    let serverB = URL(string: "https://b.example.com")!
    let challenge = ["WWW-Authenticate": "Bearer"]

    func makeAuthorizer(
        discovery: MockDiscoveryClient, tokens: RecordingTokenClient,
        storage: any OAuthTokenStorage = InMemoryOAuthTokenStorage(),
        overrides: OAuthConfiguration.EndpointOverrides = .discovered,
        grantType: OAuthConfiguration.GrantType = .clientCredentials,
        authentication: OAuthConfiguration.TokenEndpointAuthentication = .clientSecretBasic(
            clientID: "client", clientSecret: "secret"),
        urlValidator: any OAuthURLValidating = MockURLValidator(),
        registrar: any OAuthClientRegistering = MockClientRegistrar(),
        authCodeFlow: any OAuthAuthorizationCodeFlowing = MockAuthCodeFlow()
    ) -> OAuthAuthorizer {
        OAuthAuthorizer(
            configuration: OAuthConfiguration(
                grantType: grantType,
                authentication: authentication,
                endpointOverrides: overrides,
                authorizationRedirectURI: grantType == .authorizationCode
                    ? URL(string: "http://127.0.0.1:3000/callback")! : nil),
            tokenStorage: storage,
            urlValidator: urlValidator,
            discoveryClient: discovery,
            tokenEndpointClient: tokens,
            clientRegistrar: registrar,
            authCodeFlow: authCodeFlow)
    }

    func discovery(listing server: URL) -> MockDiscoveryClient {
        let discovery = MockDiscoveryClient(authorizationServer: server, tokenEndpoint: server.appendingPathComponent("token"))
        discovery.authorizationServerMetadataResult = asMetadata(server)
        return discovery
    }

    func challenge(
        _ authorizer: OAuthAuthorizer, status: Int = 401, headers: [String: String]? = nil, endpoint: URL? = nil
    ) async throws -> Bool {
        try await authorizer.handleChallenge(
            statusCode: status, headers: headers ?? challenge, endpoint: endpoint ?? self.endpoint,
            operationKey: "tools/call", session: .shared)
    }

    /// A challenge for a request sent with `sent` as its `Authorization` value.
    func challenge(
        _ authorizer: OAuthAuthorizer, sent: String?, status: Int = 401, headers: [String: String]? = nil,
        endpoint: URL? = nil
    ) async throws -> Bool {
        try await authorizer.handleChallenge(
            statusCode: status, headers: headers ?? challenge, endpoint: endpoint ?? self.endpoint,
            operationKey: "tools/call", sentAuthorization: sent, session: .shared
        ).shouldRetry
    }

    @Test("A 401 for a token another challenge already refreshed retries with the new token")
    func lateChallengeKeepsRefreshedToken() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer, sent: nil))
        #expect(try await challenge(authorizer, sent: "Bearer token-1"))  // refresh

        // A request sent with token-1 before the refresh gets its 401 now.
        #expect(try await challenge(authorizer, sent: "Bearer token-1"))
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token"])
        #expect(storage.load(for: endpoint)?.value == "token-2")
        #expect(storage.load(for: endpoint)?.refreshToken == "refresh-2")
    }

    @Test("A refreshed token rejected later is refreshed again after the resource metadata is read")
    func refreshedTokenIsRefreshedAgain() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let discovery = discovery(listing: serverA)
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery, tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer, sent: nil))
        #expect(try await challenge(authorizer, sent: "Bearer token-1"))  // refresh
        let fetches = discovery.fetchProtectedResourceMetadataCallCount

        #expect(try await challenge(authorizer, sent: "Bearer token-2"))
        #expect(discovery.fetchProtectedResourceMetadataCallCount == fetches + 1)
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token", "refresh_token"])
        #expect(tokens.calls.last?.refreshToken == "refresh-2")
        #expect(storage.load(for: endpoint)?.value == "token-3")
    }

    @Test("A refresh response without a refresh token keeps the previous one (RFC 6749 section 6)")
    func refreshWithoutRefreshTokenKeepsIt() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer, sent: nil, headers: ["WWW-Authenticate": #"Bearer scope="files:read""#]))
        let previous = try #require(storage.load(for: endpoint))
        #expect(previous.scopes == ["files:read"])
        tokens.omitsRefreshToken = true
        #expect(try await challenge(authorizer, sent: "Bearer token-1"))  // refresh
        #expect(storage.load(for: endpoint)?.value == "token-2")
        #expect(storage.load(for: endpoint)?.refreshToken == "refresh-1")
        // The refresh request carries the previously granted scopes and the
        // response omits `scope`: the token keeps the scopes granted before.
        #expect(storage.load(for: endpoint)?.scopes == previous.scopes)

        // The kept refresh token refreshes again instead of a new grant.
        #expect(try await challenge(authorizer, sent: "Bearer token-2"))
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token", "refresh_token"])
        #expect(tokens.calls.last?.refreshToken == "refresh-1")
    }

    @Test("A transient failure to read the authorization server metadata keeps the stored tokens")
    func transientServerMetadataFailureKeepsToken() async throws {
        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "persisted", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(-60), scopes: [],
                authorizationServer: serverA, refreshToken: "persisted-refresh"), for: endpoint)
        let discovery = discovery(listing: serverA)
        discovery.authorizationServerMetadataError = OAuthAuthorizationError.makeMetadataUnavailable(
            url: serverA, reason: "HTTP 503")
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery, tokens: tokens, storage: storage)

        let error = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await challenge(authorizer, sent: "Bearer persisted")
        }
        #expect(error?.code == .metadataUnavailable)
        #expect(storage.load(for: endpoint)?.value == "persisted")
        #expect(storage.load(for: endpoint)?.refreshToken == "persisted-refresh")
        #expect(tokens.calls.isEmpty)

        // Once the server answers, the token is refreshed.
        discovery.authorizationServerMetadataError = nil
        #expect(try await challenge(authorizer, sent: "Bearer persisted"))
        #expect(tokens.calls.map(\.refreshToken) == ["persisted-refresh"])
    }

    @Test("A timed-out or rate-limited refresh keeps the stored tokens", arguments: [408, 429])
    func throttledRefreshKeepsTokens(status: Int) async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer, sent: nil))
        tokens.refreshStatus = status
        await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await challenge(authorizer, sent: "Bearer token-1")
        }
        #expect(storage.load(for: endpoint)?.refreshToken == "refresh-1")
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token"])
    }

    @Test("Challenges waiting for an authorization that fails fail with its error", .timeLimit(.minutes(2)))
    func waitersShareFailedAuthorization() async throws {
        let flow = GatedAuthCodeFlow()
        flow.error = UserCancelledAuthorization()
        let validator = CountingURLValidator()
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA), tokens: RecordingTokenClient(), grantType: .authorizationCode,
            urlValidator: validator, authCodeFlow: flow)
        var entered = flow.entered.makeAsyncIterator()

        let first = Task { try await challenge(authorizer, sent: nil) }
        await entered.next()
        let waiting = (0..<2).map { _ in Task { try await challenge(authorizer, sent: nil) } }
        try await waitUntil { validator.endpointChecks == 3 && authorizer.gate.waiterCount == 2 }
        flow.release()

        for task in [first] + waiting {
            await #expect(throws: UserCancelledAuthorization.self) { _ = try await task.value }
        }
        #expect(flow.performCount == 1)

        // A later challenge starts a new flow.
        flow.error = nil
        #expect(try await challenge(authorizer, sent: nil))
        #expect(flow.performCount == 2)
    }

    @Test(
        "Concurrent 403 step-ups for a token whose step-up the user cancelled ask once and fail",
        .timeLimit(.minutes(2)))
    func waitersShareCancelledStepUp() async throws {
        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "narrow", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(3600), scopes: ["read"],
                authorizationServer: nil, refreshToken: nil), for: endpoint)
        let flow = GatedAuthCodeFlow()
        flow.error = UserCancelledAuthorization()
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA), tokens: RecordingTokenClient(), storage: storage,
            grantType: .authorizationCode, authCodeFlow: flow)
        let insufficient = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin""#]
        var entered = flow.entered.makeAsyncIterator()

        let first = Task { try await challenge(authorizer, sent: "Bearer narrow", status: 403, headers: insufficient) }
        await entered.next()
        let waiting = Task {
            try await challenge(authorizer, sent: "Bearer narrow", status: 403, headers: insufficient)
        }
        try await waitUntil { authorizer.gate.waiterCount == 1 }
        flow.release()

        // The narrower token is still stored and valid, but it is the one
        // the waiting request carried.
        for task in [first, waiting] {
            await #expect(throws: UserCancelledAuthorization.self) { _ = try await task.value }
        }
        #expect(flow.performCount == 1)
        #expect(storage.load(for: endpoint)?.value == "narrow")
    }

    @Test("Concurrent 403 step-ups for the same scopes run one token request", .timeLimit(.minutes(2)))
    func concurrentStepUps() async throws {
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens)
        #expect(try await challenge(authorizer, sent: nil))
        tokens.delay = .milliseconds(50)
        let insufficient = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin""#]
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    try await challenge(authorizer, sent: "Bearer token-1", status: 403, headers: insufficient)
                }
            }
            for try await handled in group { #expect(handled) }
        }
        #expect(tokens.calls.count == 2)
        #expect(try await authorizer.authorizationHeaders(for: endpoint, method: "POST")["Authorization"] == "Bearer token-2")
    }

    @Test("A registration that failed is tried again by the next challenge")
    func failedRegistrationIsRetried() async throws {
        let registrar = FlakyClientRegistrar()
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA), tokens: tokens, authentication: .dynamicRegistration,
            registrar: registrar)
        await #expect(throws: URLError.self) { _ = try await challenge(authorizer, sent: nil) }
        #expect(tokens.calls.isEmpty)

        #expect(try await challenge(authorizer, sent: nil))
        #expect(registrar.registerCallCount == 2)
        #expect(tokens.calls.count == 1)
    }

    @Test("A challenge waiting for another one stops waiting when cancelled", .timeLimit(.minutes(2)))
    func waitingChallengeIsCancellable() async throws {
        let flow = GatedAuthCodeFlow()
        let validator = CountingURLValidator()
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA), tokens: RecordingTokenClient(), grantType: .authorizationCode,
            urlValidator: validator, authCodeFlow: flow)
        var entered = flow.entered.makeAsyncIterator()

        let first = Task { try await challenge(authorizer, sent: nil) }
        await entered.next()
        let waiting = Task { try await challenge(authorizer, sent: nil) }
        try await waitUntil { validator.endpointChecks == 2 && authorizer.gate.waiterCount == 1 }
        waiting.cancel()

        // The cancelled challenge returns while the first still holds the gate.
        let (outcomes, sink) = AsyncStream<String>.makeStream()
        let observer = Task {
            do {
                _ = try await waiting.value
                sink.yield("returned")
            } catch is CancellationError {
                sink.yield("cancelled")
            } catch {
                sink.yield("\(error)")
            }
        }
        let timer = Task {
            try? await Task.sleep(for: .seconds(5))
            sink.yield("timed out")
        }
        var iterator = outcomes.makeAsyncIterator()
        let outcome = await iterator.next()
        timer.cancel()
        flow.release()
        #expect(outcome == "cancelled")

        #expect(try await first.value)
        await observer.value
        #expect(flow.performCount == 1)
        #expect(try await authorizer.authorizationHeaders(for: endpoint, method: "POST")["Authorization"] == "Bearer token-1")
    }

    @Test("A 401 refreshes at the token's server before reading the resource metadata again")
    func refreshesFirst() async throws {
        let discovery = discovery(listing: serverA)
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery, tokens: tokens)
        #expect(try await challenge(authorizer))
        let fetches = discovery.fetchProtectedResourceMetadataCallCount

        #expect(try await challenge(authorizer))
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token"])
        #expect(discovery.fetchProtectedResourceMetadataCallCount == fetches)
        #expect(try await authorizer.authorizationHeaders(for: endpoint, method: "POST")["Authorization"] == "Bearer token-2")
    }

    @Test("A transient failure to read the metadata keeps the token's server; nothing goes to the MCP origin")
    func transientFailureKeepsServer() async throws {
        let discovery = discovery(listing: serverA)
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery, tokens: tokens)
        #expect(try await challenge(authorizer))

        // The refresh is refused, so the metadata is read again; that fails.
        tokens.refusedGrants = ["refresh_token"]
        discovery.protectedResourceMetadataError = OAuthAuthorizationError.makeMetadataUnavailable(
            url: endpoint, reason: "HTTP 503")
        #expect(try await challenge(authorizer))
        #expect(tokens.calls.allSatisfy { $0.endpoint.host == serverA.host })
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token", "client_credentials"])
    }

    @Test("A token rejected right after its refresh makes the next challenge read the metadata again")
    func rejectedRefreshRereadsMetadata() async throws {
        let discovery = discovery(listing: serverA)
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery, tokens: tokens)
        #expect(try await challenge(authorizer))
        #expect(try await challenge(authorizer))  // refresh
        let fetches = discovery.fetchProtectedResourceMetadataCallCount

        // The resource moved to B (SEP-2352) and rejects the refreshed token.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil, authorizationServers: [serverB], scopesSupported: nil)
        discovery.authorizationServerMetadataResult = asMetadata(serverB)
        #expect(try await challenge(authorizer))
        #expect(discovery.fetchProtectedResourceMetadataCallCount == fetches + 1)
        #expect(tokens.calls.last?.endpoint.host == serverB.host)
        #expect(tokens.calls.last?.grantType == "client_credentials")
    }

    @Test("With a configured authorization server, a 401 keeps the token when the resource lists another server")
    func configuredServerKeepsTokenOn401() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let discovery = discovery(listing: serverA)
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(
            discovery: discovery, tokens: tokens, storage: storage, overrides: .init(authorizationServer: serverA))
        #expect(try await challenge(authorizer, sent: nil))
        #expect(try await challenge(authorizer, sent: "Bearer token-1"))  // refresh

        // The refreshed token is rejected, so the resource metadata is read
        // again; it lists B. The server metadata cannot be read again now.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil, authorizationServers: [serverB], scopesSupported: nil)
        discovery.authorizationServerMetadataError = OAuthAuthorizationError.makeMetadataUnavailable(
            url: serverA, reason: "HTTP 503")
        #expect(try await challenge(authorizer, sent: "Bearer token-2"))
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token", "refresh_token"])
        #expect(tokens.calls.allSatisfy { $0.endpoint.host == serverA.host })
        #expect(storage.load(for: endpoint)?.value == "token-3")
    }

    @Test("With a configured authorization server, a 403 step-up keeps the token and its scopes")
    func configuredServerKeepsTokenOnStepUp() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let discovery = discovery(listing: serverA)
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(
            discovery: discovery, tokens: tokens, storage: storage, overrides: .init(authorizationServer: serverA))
        #expect(try await challenge(authorizer, sent: nil, headers: ["WWW-Authenticate": #"Bearer scope="read""#]))

        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil, authorizationServers: [serverB], scopesSupported: nil)
        let moved = [
            "WWW-Authenticate":
                #"Bearer error="insufficient_scope", scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/other""#
        ]
        tokens.refusedGrants = ["client_credentials"]
        await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await challenge(authorizer, sent: "Bearer token-1", status: 403, headers: moved)
        }
        let requested = tokens.calls.last?.scope?.split(separator: " ").map(String.init) ?? []
        #expect(Set(requested) == ["read", "admin"])
        #expect(tokens.calls.last?.endpoint.host == serverA.host)
        #expect(storage.load(for: endpoint)?.value == "token-1")
    }

    @Test("A new authorization server drops the stored token, so its refresh token never reaches that server")
    func newServerDropsToken() async throws {
        let discovery = discovery(listing: serverA)
        let tokens = RecordingTokenClient()
        tokens.expiresIn = 30  // inside the proactive refresh window
        let authorizer = makeAuthorizer(discovery: discovery, tokens: tokens)
        #expect(try await challenge(authorizer))

        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil, authorizationServers: [serverB], scopesSupported: nil)
        discovery.authorizationServerMetadataResult = asMetadata(serverB)
        let moved = [
            "WWW-Authenticate":
                #"Bearer error="insufficient_scope", scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/other""#
        ]
        tokens.refusedGrants = ["client_credentials"]
        await #expect(throws: (any Error).self) { _ = try await challenge(authorizer, status: 403, headers: moved) }
        #expect(try await authorizer.authorizationHeaders(for: endpoint, method: "POST")["Authorization"] == nil)

        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(!tokens.calls.contains { $0.grantType == "refresh_token" })
    }

    @Test("A token without a recorded server is not refreshed at a discovered one")
    func unboundTokenIsNotRefreshed() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let discovery = discovery(listing: serverA)
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery, tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer))
        storage.save(
            OAuthAccessToken(
                value: "old", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(10), scopes: [],
                authorizationServer: nil, refreshToken: "old-refresh"), for: endpoint)
        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(tokens.calls.map(\.grantType) == ["client_credentials"])

        // With a configured server, the token belongs to it.
        let configured = makeAuthorizer(
            discovery: discovery, tokens: tokens, storage: storage,
            overrides: .init(authorizationServer: serverA))
        #expect(try await challenge(configured))
        storage.save(
            OAuthAccessToken(
                value: "old", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(10), scopes: [],
                authorizationServer: nil, refreshToken: "old-refresh"), for: endpoint)
        try await configured.prepare(for: endpoint, session: .shared)
        #expect(tokens.calls.last?.grantType == "refresh_token")
        #expect(discovery.lastTrustedIssuer == serverA)
    }

    @Test("Concurrent challenges run one token request")
    func concurrentChallenges() async throws {
        let tokens = RecordingTokenClient()
        tokens.delay = .milliseconds(50)
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens)
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<10 {
                group.addTask { try await challenge(authorizer) }
            }
            for try await handled in group { #expect(handled) }
        }
        #expect(tokens.calls.count == 1)
    }

    @Test("Concurrent proactive refreshes run one refresh")
    func concurrentRefreshes() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer))
        storage.save(aged(try #require(storage.load(for: endpoint)), expiringIn: 40), for: endpoint)
        tokens.delay = .milliseconds(50)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<10 {
                group.addTask { try await authorizer.prepare(for: endpoint, session: .shared) }
            }
            try await group.waitForAll()
        }
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token"])
    }

    @Test("A token issued for less than the window is refreshed halfway, not on every request")
    func shortLivedTokenRefresh() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        tokens.expiresIn = 50
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer))
        for _ in 0..<5 {
            try await authorizer.prepare(for: endpoint, session: .shared)
        }
        #expect(tokens.calls.map(\.grantType) == ["client_credentials"])

        // Sent until 30 s before it expires: renewed when 40 s are left.
        storage.save(aged(try #require(storage.load(for: endpoint)), expiringIn: 39), for: endpoint)
        for _ in 0..<5 {
            try await authorizer.prepare(for: endpoint, session: .shared)
        }
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token"])
        #expect(storage.load(for: endpoint)?.value == "token-2")

        // A token that is never sent is left to the 401 path.
        tokens.expiresIn = 30
        storage.save(aged(try #require(storage.load(for: endpoint)), expiringIn: 39), for: endpoint)
        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(storage.load(for: endpoint)?.value == "token-3")
        for _ in 0..<5 {
            try await authorizer.prepare(for: endpoint, session: .shared)
        }
        #expect(tokens.calls.count == 3)
    }

    @Test("A failed proactive refresh is tried once per token")
    func failedRefreshTriedOnce() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer))
        storage.save(aged(try #require(storage.load(for: endpoint)), expiringIn: 40), for: endpoint)
        tokens.refusedGrants = ["refresh_token"]
        for _ in 0..<5 {
            try await authorizer.prepare(for: endpoint, session: .shared)
        }
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token"])
        #expect(storage.load(for: endpoint)?.value == "token-1")

        // A new token is tried again.
        tokens.refusedGrants = []
        #expect(try await challenge(authorizer, sent: "Bearer token-1"))
        let renewed = try #require(storage.load(for: endpoint))
        storage.save(aged(renewed, expiringIn: 40), for: endpoint)
        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(tokens.calls.last?.grantType == "refresh_token")
        #expect(storage.load(for: endpoint)?.value != renewed.value)
    }

    @Test("A cancelled proactive refresh is tried again by the next request", .timeLimit(.minutes(2)))
    func cancelledRefreshTriedAgain() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer))
        storage.save(aged(try #require(storage.load(for: endpoint)), expiringIn: 40), for: endpoint)

        // The refresh waits until its request is cancelled.
        tokens.delay = .seconds(60)
        let cancelled = Task { try await authorizer.prepare(for: endpoint, session: .shared) }
        let deadline = ContinuousClock.now + .seconds(10)
        while tokens.calls.count < 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        cancelled.cancel()
        _ = await cancelled.result
        #expect(storage.load(for: endpoint)?.value == "token-1")

        tokens.delay = .zero
        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token", "refresh_token"])
        #expect(storage.load(for: endpoint)?.value == "token-3")
    }

    @Test("prepare validates the endpoint and ignores a failed renewal")
    func prepareValidatesAndIgnoresFailedRenewal() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        let validator = MockURLValidator()
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA), tokens: tokens, storage: storage, urlValidator: validator)
        #expect(try await challenge(authorizer))
        storage.save(aged(try #require(storage.load(for: endpoint)), expiringIn: 40), for: endpoint)
        tokens.refusedGrants = ["refresh_token"]
        let checks = validator.validateHTTPSOrLoopbackCallCount

        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(validator.validateHTTPSOrLoopbackCallCount == checks + 1)
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token"])
        #expect(storage.load(for: endpoint)?.value == "token-1")

        // An endpoint the validator refuses fails before any renewal.
        validator.shouldThrow = OAuthAuthorizationError.makeInsecureEndpoint(
            context: "MCP endpoint", url: endpoint.absoluteString)
        await #expect {
            try await authorizer.prepare(for: endpoint, session: .shared)
        } throws: { ($0 as? OAuthAuthorizationError)?.code == .insecureEndpoint }
        #expect(tokens.calls.count == 2)
    }

    // MARK: - Token storage

    /// A valid Bearer token from `server`.
    func storedToken(_ value: String, server: URL?, refreshToken: String? = nil) -> OAuthAccessToken {
        OAuthAccessToken(
            value: value, tokenType: "Bearer", expiresAt: Date().addingTimeInterval(3600), scopes: [],
            authorizationServer: server, refreshToken: refreshToken)
    }

    /// Discovery whose protected resource metadata names `resource`.
    func discovery(listing server: URL, resource: URL?) -> MockDiscoveryClient {
        let discovery = discovery(listing: server)
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: resource?.absoluteString, authorizationServers: [server], scopesSupported: nil)
        return discovery
    }

    @Test("Throwing storage fails the request with its error")
    func throwingStorage() async throws {
        let storage = ControllableTokenStorage()
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens, storage: storage)

        await storage.fail(["load"])
        await #expect(throws: ControllableTokenStorage.Failure(operation: "load")) {
            try await authorizer.authorizationHeaders(for: endpoint, method: "POST")
        }
        await #expect(throws: ControllableTokenStorage.Failure(operation: "load")) {
            try await challenge(authorizer, sent: nil)
        }
        await #expect(throws: ControllableTokenStorage.Failure(operation: "load")) {
            try await authorizer.prepare(for: endpoint, session: .shared)
        }

        // A token the storage can't save fails the challenge. It is not
        // remembered: the next challenge runs the flow again.
        await storage.fail(["save"])
        await #expect(throws: ControllableTokenStorage.Failure(operation: "save")) {
            try await challenge(authorizer, sent: nil)
        }
        #expect(tokens.calls.count == 1)
        await storage.fail([])
        #expect(try await challenge(authorizer, sent: nil))
        #expect(tokens.calls.count == 2)
        #expect(await storage.token(for: endpoint)?.value == "token-2")
    }

    @Test("A token that a proactive renewal can't save is kept, and prepare doesn't fail")
    func failedSaveInPrepareIsIgnored() async throws {
        let storage = ControllableTokenStorage()
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer))
        let stored = aged(try #require(await storage.token(for: endpoint)), expiringIn: 40)
        try await storage.save(stored, for: endpoint)

        await storage.fail(["save"])
        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token"])
        #expect(await storage.token(for: endpoint)?.value == "token-1")
    }

    @Test("A challenge waiting behind one whose save failed fails with the storage error", .timeLimit(.minutes(2)))
    func waiterSharesFailedSave() async throws {
        let storage = ControllableTokenStorage()
        let flow = GatedAuthCodeFlow()
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA), tokens: RecordingTokenClient(), storage: storage,
            grantType: .authorizationCode, authCodeFlow: flow)
        await storage.fail(["save"])
        var entered = flow.entered.makeAsyncIterator()

        let first = Task { try await challenge(authorizer, sent: nil) }
        await entered.next()
        let waiting = Task { try await challenge(authorizer, sent: nil) }
        try await waitUntil { authorizer.gate.waiterCount == 1 }
        flow.release()

        for task in [first, waiting] {
            await #expect(throws: ControllableTokenStorage.Failure(operation: "save")) { _ = try await task.value }
        }
        // The user signed in once.
        #expect(flow.performCount == 1)
    }

    @Test("A token the storage can't clear fails the request")
    func failedClearFailsRequest() async throws {
        let storage = ControllableTokenStorage()
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer))
        await storage.fail(["clear"])

        // A 401 whose refresh is refused clears the token before a new grant.
        tokens.refusedGrants = ["refresh_token"]
        await #expect(throws: ControllableTokenStorage.Failure(operation: "clear")) {
            try await challenge(authorizer, sent: "Bearer token-1")
        }
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token"])

        // A token from another authorization server is cleared before any request carries it.
        try await storage.save(storedToken("foreign", server: serverB), for: endpoint)
        await #expect(throws: ControllableTokenStorage.Failure(operation: "clear")) {
            try await authorizer.authorizationHeaders(for: endpoint, method: "POST")
        }
        #expect(await storage.token(for: endpoint)?.value == "foreign")
    }

    let insufficientScope = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin""#]

    /// Starts `authorizationHeaders` for a stored token of server B, which
    /// `authorizer` (of server A) clears, and holds it in the clear between
    /// its compare and its clear. Then starts a 403 step-up and returns once
    /// its save of `token-2` waits for that clear.
    func startClearRacingSave(_ authorizer: OAuthAuthorizer, storage: ControllableTokenStorage) async throws
        -> (headers: Task<[String: String], any Error>, stepUp: Task<Bool, any Error>)
    {
        try await storage.save(storedToken("foreign", server: serverB), for: endpoint)
        // The first load reads the token to inspect; the second, the compare
        // of the compare-then-clear, is held.
        await storage.holdLoad(2)
        let headers = Task { try await authorizer.authorizationHeaders(for: endpoint, method: "POST") }
        #expect(await eventually { await storage.isHoldingLoad })
        let stepUp = Task { [self] in
            try await challenge(authorizer, sent: "Bearer foreign", status: 403, headers: insufficientScope)
        }
        #expect(await eventually { authorizer.tokens.writes.waiterCount == 1 })
        return (headers, stepUp)
    }

    @Test("A clear racing a save keeps the saved token", .timeLimit(.minutes(2)))
    func clearRacingSave() async throws {
        let storage = ControllableTokenStorage()
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer))
        let race = try await startClearRacingSave(authorizer, storage: storage)

        await storage.releaseLoad()
        #expect(try await race.headers.value.isEmpty)
        #expect(try await race.stepUp.value)
        // The clear removed the token it compared, and the save landed after it.
        #expect(await storage.token(for: endpoint)?.value == "token-2")
        #expect(tokens.calls.count == 2)
    }

    @Test("A save waits for a clear in progress and is not skipped when cancelled", .timeLimit(.minutes(2)))
    func cancelledSaveWaitsForClear() async throws {
        let storage = ControllableTokenStorage()
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer))
        let race = try await startClearRacingSave(authorizer, storage: storage)

        // The token endpoint has issued token-2: cancelling the challenge
        // must not lose it.
        race.stepUp.cancel()
        #expect(authorizer.tokens.writes.waiterCount == 1)
        await storage.releaseLoad()
        #expect(try await race.headers.value.isEmpty)
        _ = await race.stepUp.result
        #expect(await storage.token(for: endpoint)?.value == "token-2")
        #expect(authorizer.tokens.writes.waiterCount == 0)
    }

    @Test("Two authorizers for different servers share one storage")
    func authorizersShareStorage() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let endpointA = URL(string: "https://a.example.com/mcp")!
        let endpointB = URL(string: "https://b.example.com/mcp")!
        let tokensA = RecordingTokenClient(prefix: "a-token")
        let tokensB = RecordingTokenClient(prefix: "b-token")
        let authorizerA = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokensA, storage: storage)
        let authorizerB = makeAuthorizer(discovery: discovery(listing: serverB), tokens: tokensB, storage: storage)

        #expect(try await challenge(authorizerA, endpoint: endpointA))
        #expect(try await challenge(authorizerB, endpoint: endpointB))
        #expect(storage.load(for: endpointA)?.value == "a-token-1")
        #expect(storage.load(for: endpointB)?.value == "b-token-1")
        #expect(
            try await authorizerA.authorizationHeaders(for: endpointA, method: "POST")["Authorization"]
                == "Bearer a-token-1")
        #expect(
            try await authorizerB.authorizationHeaders(for: endpointB, method: "POST")["Authorization"]
                == "Bearer b-token-1")

        // A 401 that A can't answer clears A's token and leaves B's.
        tokensA.refusedGrants = ["refresh_token", "client_credentials"]
        await #expect(throws: OAuthAuthorizationError.self) {
            try await challenge(authorizerA, sent: "Bearer a-token-1", endpoint: endpointA)
        }
        #expect(storage.load(for: endpointA) == nil)
        #expect(storage.load(for: endpointB)?.value == "b-token-1")
        #expect(try await authorizerA.authorizationHeaders(for: endpointA, method: "POST").isEmpty)
        #expect(
            try await authorizerB.authorizationHeaders(for: endpointB, method: "POST")["Authorization"]
                == "Bearer b-token-1")
        #expect(tokensB.calls.count == 1)
    }

    @Test("A token saved under the metadata's resource is found after a relaunch")
    func tokenFoundUnderMetadataResource() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = URL(string: "https://mcp.example.com")!
        let tokens = RecordingTokenClient()
        let first = makeAuthorizer(
            discovery: discovery(listing: serverA, resource: resource), tokens: tokens, storage: storage)
        #expect(try await challenge(first))
        #expect(storage.load(for: resource)?.value == "token-1")
        #expect(storage.load(for: endpoint) == nil)

        // A new launch: the authorizer has not read the metadata yet, so the
        // first request goes out without a token.
        let relaunched = makeAuthorizer(
            discovery: discovery(listing: serverA, resource: resource), tokens: tokens, storage: storage)
        #expect(try await relaunched.authorizationHeaders(for: endpoint, method: "POST").isEmpty)
        // Its 401 reads the metadata, finds the token under the resource it
        // names, and retries with it: no new token request.
        #expect(try await challenge(relaunched, sent: nil))
        #expect(tokens.calls.count == 1)
        #expect(
            try await relaunched.authorizationHeaders(for: endpoint, method: "POST")["Authorization"]
                == "Bearer token-1")
    }

    @Test("A token rejected under the endpoint's key is cleared when the metadata's key holds a usable one")
    func supersededTokenIsCleared() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = URL(string: "https://mcp.example.com")!
        storage.save(storedToken("old", server: serverA, refreshToken: "refresh-old"), for: endpoint)
        storage.save(storedToken("new", server: serverA), for: resource)
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA, resource: resource), tokens: tokens, storage: storage)
        // Before discovery, the key is the endpoint.
        #expect(
            try await authorizer.authorizationHeaders(for: endpoint, method: "POST")["Authorization"] == "Bearer old")

        #expect(try await challenge(authorizer, sent: "Bearer old"))
        #expect(tokens.calls.isEmpty)
        #expect(storage.load(for: endpoint) == nil)
        #expect(storage.load(for: resource)?.value == "new")
        #expect(
            try await authorizer.authorizationHeaders(for: endpoint, method: "POST")["Authorization"] == "Bearer new")
    }

    @Test("Without a token under the metadata's key, the rejected token's refresh token is tried for that key")
    func supersededTokenIsRefreshed() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = URL(string: "https://mcp.example.com")!
        storage.save(storedToken("old", server: serverA, refreshToken: "refresh-old"), for: endpoint)
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA, resource: resource), tokens: tokens, storage: storage)

        #expect(try await challenge(authorizer, sent: "Bearer old"))
        #expect(tokens.calls.map(\.grantType) == ["refresh_token"])
        #expect(tokens.calls.first?.refreshToken == "refresh-old")
        #expect(tokens.calls.first?.resource == resource.absoluteString)
        #expect(storage.load(for: resource)?.value == "token-1")
        #expect(storage.load(for: endpoint) == nil)
    }

    /// An authorizer whose metadata names `https://mcp.example.com`, so the key
    /// changes from the endpoint to it at the first discovery, with `old`
    /// stored under the endpoint.
    func keyChange(
        old: OAuthAccessToken, storage: any OAuthTokenStorage, tokens: RecordingTokenClient,
        discovery: MockDiscoveryClient? = nil, overrides: OAuthConfiguration.EndpointOverrides = .discovered
    ) async throws -> OAuthAuthorizer {
        try await storage.save(old, for: endpoint)
        return makeAuthorizer(
            discovery: discovery ?? self.discovery(listing: serverA, resource: metadataResource), tokens: tokens,
            storage: storage, overrides: overrides)
    }

    let metadataResource = URL(string: "https://mcp.example.com")!

    @Test("The token under the old key is kept when the challenge fails: unavailable server metadata, and recovers on retry")
    func supersededKeptWhenMetadataUnavailable() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let discovery = discovery(listing: serverA, resource: metadataResource)
        discovery.authorizationServerMetadataError = OAuthAuthorizationError.makeMetadataUnavailable(
            url: serverA, reason: "HTTP 503")
        let tokens = RecordingTokenClient()
        let authorizer = try await keyChange(
            old: storedToken("old", server: serverA, refreshToken: "refresh-old"), storage: storage, tokens: tokens,
            discovery: discovery)

        let error = await #expect(throws: OAuthAuthorizationError.self) {
            try await challenge(authorizer, sent: "Bearer old")
        }
        #expect(error?.code == .metadataUnavailable)
        #expect(storage.load(for: endpoint)?.refreshToken == "refresh-old")
        #expect(tokens.calls.isEmpty)

        // Once server metadata is reachable again, the follow-up challenge
        // refreshes the superseded token for the new key and clears the old one.
        discovery.authorizationServerMetadataError = nil
        #expect(try await challenge(authorizer, sent: "Bearer old"))
        #expect(tokens.calls.map(\.grantType) == ["refresh_token"])
        #expect(tokens.calls.first?.refreshToken == "refresh-old")
        #expect(tokens.calls.first?.resource == metadataResource.absoluteString)
        #expect(storage.load(for: metadataResource)?.value == "token-1")
        #expect(storage.load(for: endpoint) == nil)
    }

    @Test("The token under the old key is kept when the challenge fails: a refresh answered with 5xx, and recovers on retry")
    func supersededKeptWhenRefreshFails() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        tokens.refreshStatus = 503
        let authorizer = try await keyChange(
            old: storedToken("old", server: serverA, refreshToken: "refresh-old"), storage: storage, tokens: tokens)

        await #expect(throws: OAuthAuthorizationError.self) { try await challenge(authorizer, sent: "Bearer old") }
        #expect(tokens.calls.map(\.refreshToken) == ["refresh-old"])
        #expect(storage.load(for: endpoint)?.refreshToken == "refresh-old")
        #expect(storage.load(for: metadataResource) == nil)

        // Once the transient 5xx clears, the follow-up challenge still refreshes
        // the superseded token and cleans up the old key.
        tokens.refreshStatus = nil
        #expect(try await challenge(authorizer, sent: "Bearer old"))
        #expect(tokens.calls.map(\.grantType) == ["refresh_token", "refresh_token"])
        #expect(tokens.calls.last?.refreshToken == "refresh-old")
        #expect(tokens.calls.last?.resource == metadataResource.absoluteString)
        #expect(storage.load(for: metadataResource)?.value == "token-2")
        #expect(storage.load(for: endpoint) == nil)
    }

    @Test("The token under the old key is cleared before a new grant")
    func supersededClearedBeforeGrant() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        // No refresh token: nothing to refresh, so the challenge runs a grant.
        let authorizer = try await keyChange(old: storedToken("old", server: serverA), storage: storage, tokens: tokens)

        #expect(try await challenge(authorizer, sent: "Bearer old"))
        #expect(tokens.calls.map(\.grantType) == ["client_credentials"])
        #expect(storage.load(for: endpoint) == nil)
        #expect(storage.load(for: metadataResource)?.value == "token-1")
    }

    @Test("After a failed refresh, the token found under a new key is refreshed too")
    func newKeyTokenRefreshedAfterFailedRefresh() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        let discovery = discovery(listing: serverA)
        let authorizer = makeAuthorizer(discovery: discovery, tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer))  // token-1, under the endpoint

        // The server's metadata now names another resource, under which an
        // expired token with its own refresh token is stored.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: metadataResource.absoluteString, authorizationServers: [serverA], scopesSupported: nil)
        storage.save(
            OAuthAccessToken(
                value: "persisted", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(-60), scopes: [],
                authorizationServer: serverA, refreshToken: "refresh-persisted"),
            for: metadataResource)
        // token-1's refresh is refused; the next one isn't.
        tokens.refusedGrants = ["refresh_token"]
        tokens.beforeAnswer = { [tokens] in
            if tokens.calls.count == 3 { tokens.refusedGrants = [] }
        }

        #expect(try await challenge(authorizer, sent: "Bearer token-1"))
        #expect(tokens.calls.map(\.refreshToken) == [nil, "refresh-1", "refresh-persisted"])
        #expect(tokens.calls.last?.resource == metadataResource.absoluteString)
        #expect(storage.load(for: metadataResource)?.value == "token-3")
        #expect(storage.load(for: endpoint) == nil)
    }

    @Test("A token saved again under the old key meanwhile is not cleared", .timeLimit(.minutes(2)))
    func resavedOldKeyTokenIsKept() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        let (answered, answer) = AsyncStream<Void>.makeStream()
        tokens.beforeAnswer = { for await _ in answered {} }
        let authorizer = try await keyChange(
            old: storedToken("old", server: serverA, refreshToken: "refresh-old"), storage: storage, tokens: tokens)

        // While the old token's refresh is on its way, another writer saves a
        // new token under the old key.
        let challenged = Task { try await challenge(authorizer, sent: "Bearer old") }
        try await waitUntil { tokens.calls.count == 1 }
        storage.save(storedToken("resaved", server: serverA), for: endpoint)
        answer.finish()

        #expect(try await challenged.value)
        #expect(storage.load(for: metadataResource)?.value == "token-1")
        #expect(storage.load(for: endpoint)?.value == "resaved")
    }

    @Test("A storage error clearing the old key's token doesn't fail a request that has a usable token")
    func supersededClearIsBestEffort() async throws {
        let storage = ControllableTokenStorage()
        try await storage.save(storedToken("new", server: serverA), for: metadataResource)
        let tokens = RecordingTokenClient()
        let authorizer = try await keyChange(old: storedToken("old", server: serverA), storage: storage, tokens: tokens)
        await storage.fail(["clear"])

        #expect(try await challenge(authorizer, sent: "Bearer old"))
        #expect(tokens.calls.isEmpty)
        #expect(await storage.token(for: endpoint)?.value == "old")
        #expect(
            try await authorizer.authorizationHeaders(for: endpoint, method: "POST")["Authorization"] == "Bearer new")
    }

    @Test(
        "With a configured authorization server, a token under the metadata's key is used only when that server issued it",
        arguments: ["configured server", "listed server"])
    func tokenUnderMetadataKeyWithConfiguredServer(issuer: String) async throws {
        let storage = InMemoryOAuthTokenStorage()
        // The metadata lists A; the application configures B.
        storage.save(storedToken("stored", server: issuer == "configured server" ? serverB : serverA), for: metadataResource)
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA, resource: metadataResource), tokens: tokens, storage: storage,
            overrides: .init(authorizationServer: serverB))

        #expect(try await challenge(authorizer, sent: nil))
        if issuer == "configured server" {
            #expect(tokens.calls.isEmpty)
            #expect(storage.load(for: metadataResource)?.value == "stored")
        } else {
            #expect(tokens.calls.map(\.grantType) == ["client_credentials"])
            #expect(storage.load(for: metadataResource)?.value == "token-1")
        }
    }

    @Test("A 403 step-up at the first discovery uses the old key's scopes, and clears the old key")
    func stepUpAtKeyChange() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        let narrow = OAuthAccessToken(
            value: "narrow", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(3600), scopes: ["read"],
            authorizationServer: serverA, refreshToken: nil)
        let authorizer = try await keyChange(old: narrow, storage: storage, tokens: tokens)

        #expect(try await challenge(authorizer, sent: "Bearer narrow", status: 403, headers: insufficientScope))
        let scope = try #require(tokens.calls.last?.scope)
        #expect(Set(scope.split(separator: " ").map(String.init)) == ["read", "admin"])
        #expect(tokens.calls.last?.resource == metadataResource.absoluteString)
        #expect(storage.load(for: endpoint) == nil)
        #expect(storage.load(for: metadataResource)?.value == "token-1")
    }

    @Test("A 403 step-up at the first discovery retries with a usable token under the metadata's key")
    func stepUpAtKeyChangeFindsToken() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        storage.save(
            OAuthAccessToken(
                value: "wide", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(3600),
                scopes: ["read", "admin"], authorizationServer: serverA, refreshToken: nil),
            for: metadataResource)
        let authorizer = try await keyChange(old: storedToken("narrow", server: serverA), storage: storage, tokens: tokens)

        #expect(try await challenge(authorizer, sent: "Bearer narrow", status: 403, headers: insufficientScope))
        #expect(tokens.calls.isEmpty)
        #expect(storage.load(for: endpoint) == nil)
    }

    @Test("A 403 step-up at a key change preserves the superseded token when elevation fails, and clears it once elevation succeeds")
    func stepUpAtKeyChangeKeepsSupersededTokenWhenAcquisitionFails() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        tokens.refusedGrants = ["client_credentials"]
        let narrow = OAuthAccessToken(
            value: "narrow", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(3600), scopes: ["read"],
            authorizationServer: serverA, refreshToken: "refresh-narrow")
        let authorizer = try await keyChange(old: narrow, storage: storage, tokens: tokens)

        await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await challenge(authorizer, sent: "Bearer narrow", status: 403, headers: insufficientScope)
        }
        // Step-up failed: the valid narrower token stays in storage.
        #expect(storage.load(for: endpoint)?.value == "narrow")
        #expect(storage.load(for: endpoint)?.refreshToken == "refresh-narrow")

        // When step-up succeeds on retry, it still unions the narrower token's scopes and clears the old key.
        tokens.refusedGrants = []
        #expect(try await challenge(authorizer, sent: "Bearer narrow", status: 403, headers: insufficientScope))
        let scope = try #require(tokens.calls.last?.scope)
        #expect(Set(scope.split(separator: " ").map(String.init)) == ["read", "admin"])
        #expect(storage.load(for: endpoint) == nil)
        #expect(storage.load(for: metadataResource)?.value == "token-2")
    }

    @Test("A 403 retry after a transient key-change failure still rejects an unissued token under the new key")
    func stepUpRetryAfterKeyChangeIgnoresUnissuedToken() async throws {
        let storage = InMemoryOAuthTokenStorage()
        // Pre-existing token under metadataResource has no recorded authorizationServer:
        // it must not be accepted as a usable token on key-change recovery.
        storage.save(
            OAuthAccessToken(
                value: "unissued-wide", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(3600),
                scopes: ["read", "admin"], authorizationServer: nil, refreshToken: nil),
            for: metadataResource)
        let tokens = RecordingTokenClient()
        tokens.refusedGrants = ["client_credentials"]
        let narrow = OAuthAccessToken(
            value: "narrow", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(3600), scopes: ["read"],
            authorizationServer: serverA, refreshToken: nil)
        let authorizer = try await keyChange(old: narrow, storage: storage, tokens: tokens)

        // First 403 discovers metadataResource, records pendingSuperseded, and fails elevation.
        await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await challenge(authorizer, sent: "Bearer narrow", status: 403, headers: insufficientScope)
        }
        #expect(storage.load(for: endpoint)?.value == "narrow")

        // Follow-up 403 sees keyChanged == false but recovers superseded: must still reject unissued-wide
        // and acquire a fresh token with union scopes ["read", "admin"].
        tokens.refusedGrants = []
        #expect(try await challenge(authorizer, sent: "Bearer narrow", status: 403, headers: insufficientScope))
        #expect(tokens.calls.count == 2)
        let scope = try #require(tokens.calls.last?.scope)
        #expect(Set(scope.split(separator: " ").map(String.init)) == ["read", "admin"])
        #expect(storage.load(for: metadataResource)?.value == "token-2")
        #expect(storage.load(for: endpoint) == nil)
    }

    @Test("A storage error reloading the pending superseded old key does not block 401 or 403 recovery")
    func pendingSupersededLoadErrorDoesNotBlockRecovery() async throws {
        // 401 path
        do {
            let storage = ControllableTokenStorage()
            let discovery = discovery(listing: serverA, resource: metadataResource)
            discovery.authorizationServerMetadataError = OAuthAuthorizationError.makeMetadataUnavailable(
                url: serverA, reason: "HTTP 503")
            let tokens = RecordingTokenClient()
            let authorizer = try await keyChange(
                old: storedToken("old", server: serverA, refreshToken: "refresh-old"), storage: storage,
                tokens: tokens, discovery: discovery)
            let error = await #expect(throws: OAuthAuthorizationError.self) {
                _ = try await challenge(authorizer, sent: "Bearer old")
            }
            #expect(error?.code == .metadataUnavailable)

            // Old key storage now fails on load; follow-up 401 must still recover via a fresh grant.
            discovery.authorizationServerMetadataError = nil
            await storage.failLoad(for: [endpoint])
            #expect(try await challenge(authorizer, sent: "Bearer old"))
            #expect(tokens.calls.map(\.grantType) == ["client_credentials"])
            #expect(await storage.token(for: metadataResource)?.value == "token-1")
        }

        // 403 path
        do {
            let storage = ControllableTokenStorage()
            let tokens = RecordingTokenClient()
            tokens.refusedGrants = ["client_credentials"]
            let narrow = OAuthAccessToken(
                value: "narrow", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(3600), scopes: ["read"],
                authorizationServer: serverA, refreshToken: nil)
            let authorizer = try await keyChange(old: narrow, storage: storage, tokens: tokens)
            await #expect(throws: OAuthAuthorizationError.self) {
                _ = try await challenge(authorizer, sent: "Bearer narrow", status: 403, headers: insufficientScope)
            }

            // Old key storage now fails on load; follow-up 403 must still recover via step-up.
            tokens.refusedGrants = []
            await storage.failLoad(for: [endpoint])
            #expect(try await challenge(authorizer, sent: "Bearer narrow", status: 403, headers: insufficientScope))
            #expect(await storage.token(for: metadataResource)?.value == "token-2")
        }
    }

    @Test("A foreign-issuer token is rejected when protectedResourceMetadata is cached while selectedAuthorizationServer is nil")
    func foreignIssuerTokenRejectedBeforeSelectionWhenMetadataCached() async throws {
        let storage = InMemoryOAuthTokenStorage()
        storage.save(storedToken("foreign", server: serverB), for: metadataResource)
        let discovery = discovery(listing: serverA, resource: metadataResource)
        discovery.authorizationServerMetadataError = OAuthAuthorizationError.makeMetadataUnavailable(
            url: serverA, reason: "HTTP 503")
        let tokens = RecordingTokenClient()
        let authorizer = try await keyChange(
            old: storedToken("old", server: serverA, refreshToken: "refresh-old"), storage: storage, tokens: tokens,
            discovery: discovery)

        // First challenge caches protectedResourceMetadata (serverA) while selectedAuthorizationServer stays nil.
        let error = await #expect(throws: OAuthAuthorizationError.self) {
            try await challenge(authorizer, sent: "Bearer old")
        }
        #expect(error?.code == .metadataUnavailable)
        let headers = try await authorizer.authorizationHeaders(for: endpoint, method: "POST")
        #expect(headers.isEmpty)
        #expect(storage.load(for: metadataResource) == nil)
    }

    @Test("A foreign-issuer token is rejected against endpointOverrides.authorizationServer before first discovery")
    func foreignIssuerTokenRejectedByConfiguredServerBeforeDiscovery() async throws {
        let storage = InMemoryOAuthTokenStorage()
        storage.save(storedToken("foreign", server: serverB), for: endpoint)
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA), tokens: tokens, storage: storage,
            overrides: .init(authorizationServer: serverA))

        let headers = try await authorizer.authorizationHeaders(for: endpoint, method: "POST")
        #expect(headers.isEmpty)
        #expect(storage.load(for: endpoint) == nil)
    }

    @Test("Cached Bearer tokens are not reused when resource metadata requires DPoP")
    func bearerTokenNotReusedWhenMetadataRequiresDPoP() async throws {
        // 1. Key change without DPoP configured: must throw dpopRequired instead of reusing Bearer.
        do {
            let storage = InMemoryOAuthTokenStorage()
            storage.save(storedToken("bearer-stored", server: serverA), for: metadataResource)
            let discovery = discovery(listing: serverA, resource: metadataResource)
            discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
                resource: metadataResource.absoluteString, authorizationServers: [serverA], scopesSupported: nil,
                dpopBoundAccessTokensRequired: true)
            let tokens = RecordingTokenClient()
            let authorizer = makeAuthorizer(discovery: discovery, tokens: tokens, storage: storage)

            let error = await #expect(throws: OAuthAuthorizationError.self) {
                _ = try await challenge(authorizer, sent: nil)
            }
            #expect(error?.code == .dpopRequired)
        }

        // 2. Cached metadata requiring DPoP: authorizationHeaders returns [:] without deleting a refreshable Bearer token.
        do {
            let storage = InMemoryOAuthTokenStorage()
            let discovery = discovery(listing: serverA, resource: metadataResource)
            discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
                resource: metadataResource.absoluteString, authorizationServers: [serverA], scopesSupported: nil,
                dpopBoundAccessTokensRequired: true)
            discovery.authorizationServerMetadataError = OAuthAuthorizationError.makeMetadataUnavailable(
                url: serverA, reason: "HTTP 503")
            let tokens = RecordingTokenClient()
            let authorizer = try await keyChange(
                old: storedToken("old", server: serverA, refreshToken: "refresh-old"), storage: storage, tokens: tokens,
                discovery: discovery)
            let error = await #expect(throws: OAuthAuthorizationError.self) {
                _ = try await challenge(authorizer, sent: "Bearer old")
            }
            #expect(error?.code == .metadataUnavailable)

            storage.save(storedToken("bearer-refreshable", server: serverA, refreshToken: "r1"), for: metadataResource)
            let headers = try await authorizer.authorizationHeaders(for: endpoint, method: "POST")
            #expect(headers.isEmpty)
            #expect(storage.load(for: metadataResource)?.refreshToken == "r1")
        }

        // 3. Key change with DPoP configured: skips Bearer token and acquires a DPoP-bound token.
        do {
            let storage = InMemoryOAuthTokenStorage()
            storage.save(storedToken("bearer-stored", server: serverA), for: metadataResource)
            let discovery = discovery(listing: serverA, resource: metadataResource)
            discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
                resource: metadataResource.absoluteString, authorizationServers: [serverA], scopesSupported: nil,
                dpopBoundAccessTokensRequired: true)
            let tokens = RecordingTokenClient()
            tokens.tokenType = "DPoP"
            var config = OAuthConfiguration.clientCredentials(
                authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret"))
            config.dpop = .ephemeral()
            let authorizer = OAuthAuthorizer(
                configuration: config,
                tokenStorage: storage,
                urlValidator: MockURLValidator(),
                discoveryClient: discovery,
                tokenEndpointClient: tokens,
                clientRegistrar: MockClientRegistrar(),
                authCodeFlow: MockAuthCodeFlow())

            #expect(try await challenge(authorizer, sent: nil))
            #expect(tokens.calls.map(\.grantType) == ["client_credentials"])
            #expect(storage.load(for: metadataResource)?.isDPoPBound == true)
        }
    }

    @Test("401 key-change refresh ignores an unusable stored token and refreshes the superseded token")
    func keyChangeRefreshIgnoresUnusableStoredToken() async throws {
        let storage = InMemoryOAuthTokenStorage()
        // Foreign-issuer token under the new key has a refresh token, but is unusable for serverA.
        storage.save(storedToken("foreign", server: serverB, refreshToken: "refresh-foreign"), for: metadataResource)
        let tokens = RecordingTokenClient()
        let authorizer = try await keyChange(
            old: storedToken("old", server: serverA, refreshToken: "refresh-old"), storage: storage, tokens: tokens)

        #expect(try await challenge(authorizer, sent: "Bearer old"))
        #expect(tokens.calls.map(\.grantType) == ["refresh_token"])
        #expect(tokens.calls.map(\.refreshToken) == ["refresh-old"])
        #expect(tokens.calls.first?.resource == metadataResource.absoluteString)
        #expect(storage.load(for: metadataResource)?.value == "token-1")
        #expect(storage.load(for: endpoint) == nil)
    }

    @Test("Unparseable authorization server URLs never match each other")
    func unparseableAuthorizationServerURLsDoNotMatch() async throws {
        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            storedToken("bad", server: URL(string: "ftp://bad-a.example.com")!), for: metadataResource)
        let discovery = discovery(listing: serverA, resource: metadataResource)
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: metadataResource.absoluteString,
            authorizationServers: [URL(string: "ftp://bad-b.example.com")!, URL(string: "https:///empty-host")!, serverA],
            scopesSupported: nil)
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery, tokens: tokens, storage: storage)

        #expect(try await challenge(authorizer, sent: nil))
        // Must not treat nil == nil as a match for the stored token.
        #expect(tokens.calls.map(\.grantType) == ["client_credentials"])
        #expect(storage.load(for: metadataResource)?.value == "token-1")
    }

    @Test("A refresh refused for the old resource is retried once discovery updates the resource key")
    func triedRefreshRetriesWhenResourceChanges() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        let discovery = discovery(listing: serverA)
        let authorizer = makeAuthorizer(discovery: discovery, tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer))  // token-1 under endpoint, caches asMetadata

        // Server now advertises metadataResource; refresh for the old endpoint fails with 400 invalid_target.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: metadataResource.absoluteString, authorizationServers: [serverA], scopesSupported: nil)
        tokens.refusedRefreshResource = endpoint.absoluteString

        #expect(try await challenge(authorizer, sent: "Bearer token-1"))
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token", "refresh_token"])
        #expect(tokens.calls[1].resource == endpoint.absoluteString)
        #expect(tokens.calls[2].resource == metadataResource.absoluteString)
        #expect(tokens.calls[2].refreshToken == "refresh-1")
        #expect(storage.load(for: metadataResource)?.value == "token-3")
        #expect(storage.load(for: endpoint) == nil)
    }

    @Test("prepare recomputes canonicalResource after waiting on the gate across a concurrent key change", .timeLimit(.minutes(1)))
    func prepareRecomputesCanonicalResourceAfterGate() async throws {
        let storage = ControllableTokenStorage()
        let tokens = RecordingTokenClient()
        let discovery = discovery(listing: serverA)
        var config = OAuthConfiguration.clientCredentials(
            authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret"))
        config.proactiveRefreshWindow = .seconds(60)
        let authorizer = OAuthAuthorizer(
            configuration: config,
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: discovery,
            tokenEndpointClient: tokens,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: MockAuthCodeFlow())
        #expect(try await challenge(authorizer))  // caches asMetadata under endpoint
        let expiring = OAuthAccessToken(
            value: "expiring", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(20), scopes: [],
            authorizationServer: serverA, refreshToken: "refresh-expiring")
        try await storage.save(expiring, for: endpoint)

        // Next challenge attempts pre-discovery refresh for `endpoint` (which suspends
        // before metadata changes), then discovers `metadataResource`, saves a fresh token
        // there, and fails clear on `endpoint` so the expiring token remains at the old key.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: metadataResource.absoluteString, authorizationServers: [serverA], scopesSupported: nil)
        tokens.refusedRefreshResource = endpoint.absoluteString
        await storage.fail(["clear"])
        let (entered, enter) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        tokens.beforeAnswer = { [tokens] in
            if tokens.calls.count == 2 {
                enter.yield()
                for await _ in released {}
            }
        }

        let migrating = Task { try await challenge(authorizer, sent: "Bearer expiring") }
        for await _ in entered { break }
        // `migrating` holds the gate and protectedResourceMetadata is still `nil`, so
        // `prepare` computes `endpoint` pre-gate and queues on the gate.
        let preparing = Task { try await authorizer.prepare(for: endpoint, session: .shared) }
        try await waitUntil { authorizer.gate.waiterCount == 1 }
        release.finish()

        #expect(try await migrating.value)
        try await preparing.value
        // Post-gate `prepare` reloads `metadataResource` (fresh token-3), not stale `endpoint`.
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token", "refresh_token"])
        #expect(await storage.token(for: metadataResource)?.value == "token-3")
    }

    @Test("A failed tokens.save does not clear proactivelyRenewedToken and hammer the token endpoint")
    func failedSavePreservesProactiveRenewalGuard() async throws {
        let storage = ControllableTokenStorage()
        let tokens = RecordingTokenClient()
        var config = OAuthConfiguration.clientCredentials(
            authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret"))
        config.proactiveRefreshWindow = .seconds(60)
        let authorizer = OAuthAuthorizer(
            configuration: config,
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: discovery(listing: serverA),
            tokenEndpointClient: tokens,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: MockAuthCodeFlow())
        #expect(try await challenge(authorizer))  // caches asMetadata
        let expiring = OAuthAccessToken(
            value: "expiring", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(20), scopes: [],
            authorizationServer: serverA, refreshToken: "refresh-expiring")
        try await storage.save(expiring, for: endpoint)

        await storage.fail(["save"])
        try await authorizer.prepare(for: endpoint, session: .shared)
        try await authorizer.prepare(for: endpoint, session: .shared)
        // First prepare tried refresh once (save threw and was swallowed); second prepare must not retry.
        #expect(tokens.calls.map(\.grantType) == ["client_credentials", "refresh_token"])
    }

    @Test(
        "A token under the metadata's key is used only when a server the metadata lists issued it",
        arguments: ["another server", "no server"])
    func tokenUnderMetadataKeyFromUnlistedServer(issuer: String) async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = URL(string: "https://mcp.example.com")!
        storage.save(storedToken("stored", server: issuer == "another server" ? serverB : nil), for: resource)
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA, resource: resource), tokens: tokens, storage: storage)

        #expect(try await challenge(authorizer, sent: nil))
        #expect(tokens.calls.map(\.grantType) == ["client_credentials"])
        #expect(storage.load(for: resource)?.value == "token-1")
    }

    @Test("A 403 retry after a loadPendingSuperseded storage error still rejects an unissued token under the new key")
    func stepUpRetryAfterPendingSupersededLoadErrorRejectsUnissuedToken() async throws {
        let storage = ControllableTokenStorage()
        try await storage.save(
            OAuthAccessToken(
                value: "unissued-wide", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(3600),
                scopes: ["read", "admin"], authorizationServer: nil, refreshToken: nil),
            for: metadataResource)
        let tokens = RecordingTokenClient()
        tokens.refusedGrants = ["client_credentials"]
        let narrow = OAuthAccessToken(
            value: "narrow", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(3600), scopes: ["read"],
            authorizationServer: serverA, refreshToken: nil)
        let authorizer = try await keyChange(old: narrow, storage: storage, tokens: tokens)

        // First 403 discovers metadataResource, records pendingKeyChangeResource and pendingSuperseded, then fails.
        await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await challenge(authorizer, sent: "Bearer narrow", status: 403, headers: insufficientScope)
        }
        // authorizationHeaders must not send the unvalidated pre-existing token while migration is unfinished.
        #expect(try await authorizer.authorizationHeaders(for: endpoint, method: "POST").isEmpty)

        // Loading the old key now fails, dropping pendingSuperseded; retry must still reject unissued-wide.
        tokens.refusedGrants = []
        await storage.failLoad(for: [endpoint])
        #expect(try await challenge(authorizer, sent: "Bearer narrow", status: 403, headers: insufficientScope))
        #expect(tokens.calls.count == 2)
        #expect(await storage.token(for: metadataResource)?.value == "token-2")
    }

    @Test("A 403 retry when the old key had no token still rejects an unissued token under the new key")
    func stepUpRetryWithoutOldTokenRejectsUnissuedToken() async throws {
        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "unissued-wide", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(3600),
                scopes: ["read", "admin"], authorizationServer: nil, refreshToken: nil),
            for: metadataResource)
        let tokens = RecordingTokenClient()
        tokens.refusedGrants = ["client_credentials"]
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA, resource: metadataResource), tokens: tokens, storage: storage)

        // First 403 discovers metadataResource with no old token under endpoint and fails elevation.
        await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await challenge(authorizer, sent: nil, status: 403, headers: insufficientScope)
        }
        #expect(try await authorizer.authorizationHeaders(for: endpoint, method: "POST").isEmpty)

        // Follow-up 403 must still reject unissued-wide and acquire a fresh token.
        tokens.refusedGrants = []
        #expect(try await challenge(authorizer, sent: nil, status: 403, headers: insufficientScope))
        #expect(tokens.calls.count == 2)
        #expect(storage.load(for: metadataResource)?.value == "token-2")
    }

    @Test("A 401 retry after metadataUnavailable still rejects an unissued token under the new key")
    func unauthorizedRetryAfterMetadataUnavailableRejectsUnissuedToken() async throws {
        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "unissued-new", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(3600),
                scopes: ["read"], authorizationServer: nil, refreshToken: nil),
            for: metadataResource)
        let discovery = discovery(listing: serverA, resource: metadataResource)
        discovery.authorizationServerMetadataError = OAuthAuthorizationError.makeMetadataUnavailable(
            url: serverA, reason: "HTTP 503")
        let tokens = RecordingTokenClient()
        let authorizer = try await keyChange(
            old: storedToken("old", server: serverA, refreshToken: "refresh-old"), storage: storage, tokens: tokens,
            discovery: discovery)

        // First 401 discovers metadataResource, rejects unissued-new, and fails resolving AS metadata
        // before tokens.clear runs, leaving unissued-new stored under metadataResource.
        let error = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await challenge(authorizer, sent: "Bearer old")
        }
        #expect(error?.code == .metadataUnavailable)
        #expect(storage.load(for: metadataResource)?.value == "unissued-new")
        #expect(try await authorizer.authorizationHeaders(for: endpoint, method: "POST").isEmpty)

        // AS metadata recovers; follow-up 401 must not early-return unissued-new at line 709 and must
        // refresh old (or acquire a fresh token) instead.
        discovery.authorizationServerMetadataError = nil
        #expect(try await challenge(authorizer, sent: "Bearer old"))
        #expect(tokens.calls.map(\.grantType) == ["refresh_token"])
        #expect(storage.load(for: metadataResource)?.value == "token-1")
    }

    @Test("pendingKeyChangeResource is set atomically when protectedResourceMetadata is published")
    func metadataPublishSetsPendingKeyChangeAtomically() async throws {
        final class ObservingScopeSelector: OAuthScopeSelecting, Sendable {
            private let hook = Mutex<(@Sendable () -> Void)?>(nil)
            func setHook(_ hook: @escaping @Sendable () -> Void) { self.hook.withLock { $0 = hook } }
            func selectScopes(challengeScopes: Set<String>?, scopesSupported: [String]?) -> Set<String>? {
                let current = hook.withLock { $0 }
                current?()
                return DefaultOAuthScopeSelector().selectScopes(
                    challengeScopes: challengeScopes, scopesSupported: scopesSupported)
            }
            func parseScopeString(_ scope: String) -> Set<String> {
                DefaultOAuthScopeSelector().parseScopeString(scope)
            }
            func serialize(_ scopes: Set<String>) -> String? {
                DefaultOAuthScopeSelector().serialize(scopes)
            }
        }

        let storage = InMemoryOAuthTokenStorage()
        let unissued = OAuthAccessToken(
            value: "unissued-wide", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(3600),
            scopes: ["read", "admin"], authorizationServer: nil, refreshToken: nil)
        storage.save(unissued, for: metadataResource)

        let selector = ObservingScopeSelector()
        let discovery = discovery(listing: serverA, resource: metadataResource)
        let tokens = RecordingTokenClient()
        let authorizer = OAuthAuthorizer(
            configuration: .clientCredentials(
                authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret")),
            tokenStorage: storage,
            scopeSelector: selector,
            urlValidator: MockURLValidator(),
            discoveryClient: discovery,
            tokenEndpointClient: tokens,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: MockAuthCodeFlow())

        // Inside selectScopes on the 403 path, discoverProtectedResourceMetadata has already
        // published protectedResourceMetadata, while answerChallenge has not reached its
        // post-discovery keyChanged check yet. The unissued token under metadataResource must
        // already be rejected as unvalidated.
        final class Observation: Sendable {
            let rejected = Mutex<Bool?>(nil)
        }
        let observation = Observation()
        selector.setHook {
            let isRejected = authorizer.isUnvalidatedAfterKeyChange(unissued, for: metadataResource)
            observation.rejected.withLock { $0 = isRejected }
        }

        #expect(try await challenge(authorizer, sent: nil, status: 403, headers: insufficientScope))
        #expect(observation.rejected.withLock { $0 } == true)
        #expect(storage.load(for: metadataResource)?.value == "token-1")
    }

    @Test("authorizationHeaders rejects an unissued token loaded before a concurrent key change finishes")
    func authorizationHeadersRejectsUnissuedTokenLoadedAcrossKeyChangeCompletion() async throws {
        let storage = ControllableTokenStorage()
        try await storage.save(
            OAuthAccessToken(
                value: "unissued-wide", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(3600),
                scopes: ["read", "admin"], authorizationServer: nil, refreshToken: nil),
            for: metadataResource)
        let tokens = RecordingTokenClient()
        tokens.refusedGrants = ["client_credentials"]
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA, resource: metadataResource), tokens: tokens, storage: storage)

        // First 403 publishes metadataResource and sets pendingKeyChangeResource, then fails.
        await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await challenge(authorizer, sent: nil, status: 403, headers: insufficientScope)
        }

        // Hold authorizationHeaders right after tokens.load reads the pre-existing unissued token.
        await storage.holdLoad(1)
        let headersTask = Task {
            try await authorizer.authorizationHeaders(for: endpoint, method: "POST")
        }
        try #require(await eventually { await storage.isHoldingLoad })

        // Complete the key change while headersTask is suspended, saving a validated token and
        // clearing pendingKeyChangeResource to nil.
        tokens.refusedGrants = []
        #expect(try await challenge(authorizer, sent: nil, status: 403, headers: insufficientScope))
        #expect(await storage.token(for: metadataResource)?.value == "token-2")

        // Resume headersTask with the stale unissued token it loaded before completion.
        await storage.releaseLoad()
        let headers = try await headersTask.value
        #expect(headers.isEmpty)
    }

    @Test("Foreign-issuer and wrong-DPoP-key superseded tokens are neither refreshed on 401 nor merged on 403")
    func ineligibleSupersededTokensAreNotRefreshedOrMerged() async throws {
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let otherDPoP = OAuthConfiguration.DPoP.ephemeral()

        // 401: foreign-issuer superseded token is not refreshed.
        do {
            let storage = InMemoryOAuthTokenStorage()
            let tokens = RecordingTokenClient()
            let foreign = storedToken("foreign", server: serverB, refreshToken: "refresh-foreign")
            let authorizer = try await keyChange(old: foreign, storage: storage, tokens: tokens)

            #expect(try await challenge(authorizer, sent: "Bearer foreign"))
            #expect(tokens.calls.map(\.grantType) == ["client_credentials"])
            #expect(storage.load(for: metadataResource)?.value == "token-1")
        }

        // 401: wrong-DPoP-key superseded token is not refreshed.
        do {
            let storage = InMemoryOAuthTokenStorage()
            let wrongKeyToken = OAuthAccessToken(
                value: "wrong-key", tokenType: "DPoP", expiresAt: Date().addingTimeInterval(3600), scopes: ["read"],
                authorizationServer: serverA, refreshToken: "refresh-wrong-key",
                keyThumbprint: otherDPoP.keyThumbprint)
            storage.save(wrongKeyToken, for: endpoint)
            let tokens = RecordingTokenClient()
            tokens.tokenType = "DPoP"
            var config = OAuthConfiguration.clientCredentials(
                authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret"))
            config.dpop = dpop
            let authorizer = OAuthAuthorizer(
                configuration: config,
                tokenStorage: storage,
                urlValidator: MockURLValidator(),
                discoveryClient: discovery(listing: serverA, resource: metadataResource),
                tokenEndpointClient: tokens,
                clientRegistrar: MockClientRegistrar(),
                authCodeFlow: MockAuthCodeFlow())

            #expect(try await challenge(authorizer, sent: "DPoP wrong-key"))
            #expect(tokens.calls.map(\.grantType) == ["client_credentials"])
            #expect(storage.load(for: metadataResource)?.value == "token-1")
        }

        // 403: foreign-issuer superseded token scopes are not merged into upgradedScopes.
        do {
            let storage = InMemoryOAuthTokenStorage()
            let tokens = RecordingTokenClient()
            let foreign = OAuthAccessToken(
                value: "foreign", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(3600),
                scopes: ["secret-scope"], authorizationServer: serverB, refreshToken: nil)
            let authorizer = try await keyChange(old: foreign, storage: storage, tokens: tokens)

            #expect(try await challenge(authorizer, sent: "Bearer foreign", status: 403, headers: insufficientScope))
            let scope = try #require(tokens.calls.last?.scope)
            #expect(Set(scope.split(separator: " ").map(String.init)) == ["admin"])
        }

        // 403: wrong-DPoP-key superseded token scopes are not merged into upgradedScopes.
        do {
            let storage = InMemoryOAuthTokenStorage()
            let wrongKeyToken = OAuthAccessToken(
                value: "wrong-key", tokenType: "DPoP", expiresAt: Date().addingTimeInterval(3600),
                scopes: ["secret-scope"], authorizationServer: serverA, refreshToken: nil,
                keyThumbprint: otherDPoP.keyThumbprint)
            storage.save(wrongKeyToken, for: endpoint)
            let tokens = RecordingTokenClient()
            tokens.tokenType = "DPoP"
            var config = OAuthConfiguration.clientCredentials(
                authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret"))
            config.dpop = dpop
            let authorizer = OAuthAuthorizer(
                configuration: config,
                tokenStorage: storage,
                urlValidator: MockURLValidator(),
                discoveryClient: discovery(listing: serverA, resource: metadataResource),
                tokenEndpointClient: tokens,
                clientRegistrar: MockClientRegistrar(),
                authCodeFlow: MockAuthCodeFlow())

            #expect(try await challenge(authorizer, sent: "DPoP wrong-key", status: 403, headers: insufficientScope))
            let scope = try #require(tokens.calls.last?.scope)
            #expect(Set(scope.split(separator: " ").map(String.init)) == ["admin"])
        }
    }

    @Test("DPoP nonce fast path is skipped when the stored token is from another authorization server")
    func dpopNonceFastPathSkipsForeignAuthorizationServerToken() async throws {
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let storage = InMemoryOAuthTokenStorage()
        let foreignDPoP = OAuthAccessToken(
            value: "foreign-dpop", tokenType: "DPoP", expiresAt: Date().addingTimeInterval(3600), scopes: [],
            authorizationServer: serverB, refreshToken: nil, keyThumbprint: dpop.keyThumbprint)
        storage.save(foreignDPoP, for: endpoint)
        let tokens = RecordingTokenClient()
        tokens.tokenType = "DPoP"
        var config = OAuthConfiguration.clientCredentials(
            authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret"))
        config.endpointOverrides = .init(authorizationServer: serverA)
        config.dpop = dpop
        let authorizer = OAuthAuthorizer(
            configuration: config,
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: discovery(listing: serverA),
            tokenEndpointClient: tokens,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: MockAuthCodeFlow())

        let result = try await authorizer.handleChallenge(
            HTTPAuthorizationChallenge(
                statusCode: 401,
                headers: [
                    "WWW-Authenticate": #"DPoP error="use_dpop_nonce""#,
                    "DPoP-Nonce": "fresh-nonce",
                ],
                endpoint: endpoint,
                sentAuthorization: "DPoP foreign-dpop"),
            session: .shared)
        #expect(result == .retry)
        #expect(!result.isDPoPNonceRetry)
        #expect(tokens.calls.map(\.grantType) == ["client_credentials"])
        #expect(storage.load(for: endpoint)?.value == "token-1")
    }

    @Test("Whitespace-padded metadata.resource is trimmed in canonicalResource(for:)")
    func whitespacePaddedMetadataResourceIsTrimmed() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let discovery = discovery(listing: serverA, resource: metadataResource)
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: "  \(metadataResource.absoluteString) \n",
            authorizationServers: [serverA],
            scopesSupported: nil)
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(discovery: discovery, tokens: tokens, storage: storage)

        #expect(try await challenge(authorizer, sent: nil))
        #expect(tokens.calls.first?.resource == metadataResource.absoluteString)
        #expect(storage.load(for: metadataResource)?.value == "token-1")
        #expect(storage.load(for: endpoint) == nil)
    }

    @Test(
        "Tokens are stored under the resource the token request named",
        arguments: ["configured resource", "metadata resource", "endpoint"])
    func tokensStoredUnderRequestedResource(source: String) async throws {
        let resource = URL(string: "https://mcp.example.com")!
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA, resource: source == "metadata resource" ? resource : nil),
            tokens: tokens, storage: storage,
            overrides: source == "configured resource" ? .init(resource: resource) : .discovered)
        #expect(try await challenge(authorizer))

        let expected = source == "endpoint" ? endpoint : resource
        #expect(tokens.calls.last?.resource == expected.absoluteString)
        #expect(storage.load(for: expected)?.value == "token-1")
        #expect(storage.load(for: source == "endpoint" ? resource : endpoint) == nil)
    }

    @Test(
        "Metadata naming the endpoint in another spelling matches it, and the canonical form is sent and stored",
        arguments: [
            "https://mcp.example.com/mcp/", "https://mcp.example.com:443/mcp", "HTTPS://MCP.EXAMPLE.COM/mcp",
            "https://user:secret@mcp.example.com/mcp",
        ])
    func metadataResourceIsCanonicalized(resource: String) async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA, resource: URL(string: resource)!), tokens: tokens,
            storage: storage)
        #expect(try await challenge(authorizer))
        #expect(tokens.calls.map(\.resource) == ["https://mcp.example.com/mcp"])
        #expect(storage.load(for: endpoint)?.value == "token-1")
        #expect(
            try await authorizer.authorizationHeaders(for: endpoint, method: "POST")["Authorization"]
                == "Bearer token-1")
    }

    @Test("An endpoint with a trailing slash and a default port is stored under its canonical form")
    func endpointIsCanonicalized() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        let spelled = URL(string: "https://MCP.example.com:443/mcp/")!
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer, endpoint: spelled))
        #expect(tokens.calls.map(\.resource) == ["https://mcp.example.com/mcp"])
        #expect(storage.load(for: endpoint)?.value == "token-1")
        // Either spelling finds the token.
        for url in [spelled, endpoint] {
            #expect(try await authorizer.authorizationHeaders(for: url, method: "POST")["Authorization"] == "Bearer token-1")
        }
    }

    @Test("Without a named resource, a URL on the endpoint's origin uses the endpoint's token")
    func unnamedResourceCoversEndpointOrigin() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        // The metadata names no resource, as a 2025-03-26 server's fallback.
        let authorizer = makeAuthorizer(discovery: discovery(listing: serverA), tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer))
        #expect(storage.load(for: endpoint)?.value == "token-1")

        // A requestModifier gave the request another path (and a query).
        let moved = URL(string: "https://mcp.example.com/v2/rpc?tenant=a")!
        #expect(try await authorizer.authorizationHeaders(for: moved, method: "POST")["Authorization"] == "Bearer token-1")
        #expect(tokens.calls.count == 1)
        // Another origin is another server.
        await #expect {
            try await authorizer.authorizationHeaders(for: URL(string: "https://other.example.com/mcp")!, method: "POST")
        } throws: { ($0 as? OAuthAuthorizationError)?.code == .protectedResourceMismatch }
    }

    /// Moves the resource of `discovery` to server B, after a challenge has
    /// stored token-1 from server A.
    func moveToServerB(_ discovery: MockDiscoveryClient, tokens: RecordingTokenClient) {
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil, authorizationServers: [serverB], scopesSupported: nil)
        discovery.authorizationServerMetadataResult = asMetadata(serverB)
        // token-1's refresh at A is refused, so the challenge reads the metadata again.
        tokens.refusedGrants = ["refresh_token"]
    }

    let serverC = URL(string: "https://c.example.com")!

    @Test(
        "While a switch of authorization server clears the old token, tokens are still checked against the old server",
        .timeLimit(.minutes(2)))
    func serverSwitchClearsBeforeDroppingSelection() async throws {
        let storage = ControllableTokenStorage()
        let tokens = RecordingTokenClient()
        let discovery = discovery(listing: serverA)
        let authorizer = makeAuthorizer(discovery: discovery, tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer))
        moveToServerB(discovery, tokens: tokens)
        await storage.holdNextClear()

        let switching = Task { try await challenge(authorizer, sent: "Bearer token-1") }
        #expect(await eventually { await storage.isHoldingClear })
        // A token from a third server lands meanwhile. It is not attached: it
        // is from another server than the selected one, so its clear waits
        // behind the held one.
        try await storage.save(storedToken("c-token", server: serverC), for: endpoint)
        let headers = Task { try await authorizer.authorizationHeaders(for: endpoint, method: "POST") }
        #expect(await eventually { authorizer.tokens.writes.waiterCount == 1 })
        await storage.releaseClear()

        #expect(try await headers.value.isEmpty)
        #expect(try await switching.value)
        #expect(await storage.token(for: endpoint)?.authorizationServer == serverB)
    }

    @Test("A switch of authorization server whose clear fails keeps the old server selected")
    func serverSwitchFailedClearKeepsSelection() async throws {
        let storage = ControllableTokenStorage()
        let tokens = RecordingTokenClient()
        let discovery = discovery(listing: serverA)
        let authorizer = makeAuthorizer(discovery: discovery, tokens: tokens, storage: storage)
        #expect(try await challenge(authorizer))
        moveToServerB(discovery, tokens: tokens)

        await storage.fail(["clear"])
        await #expect(throws: ControllableTokenStorage.Failure(operation: "clear")) {
            try await challenge(authorizer, sent: "Bearer token-1")
        }
        await storage.fail([])
        // Tokens are still checked against A: one from another server is cleared, not attached.
        try await storage.save(storedToken("c-token", server: serverC), for: endpoint)
        #expect(try await authorizer.authorizationHeaders(for: endpoint, method: "POST").isEmpty)
        #expect(await storage.token(for: endpoint) == nil)

        // The next challenge for a rejected token reads the metadata again and makes the switch.
        try await storage.save(storedToken("a-token", server: serverA), for: endpoint)
        #expect(try await challenge(authorizer, sent: "Bearer a-token"))
        #expect(await storage.token(for: endpoint)?.authorizationServer == serverB)
    }

    @Test("No token is attached to a URL outside the resource")
    func noTokenOutsideResource() async throws {
        let other = URL(string: "https://other.example.com/mcp")!
        let storage = InMemoryOAuthTokenStorage()
        let authorizer = makeAuthorizer(
            discovery: discovery(listing: serverA, resource: URL(string: "https://mcp.example.com")!),
            tokens: RecordingTokenClient(), storage: storage)
        // Before discovery, another URL is its own resource, without a token.
        #expect(try await authorizer.authorizationHeaders(for: other, method: "POST").isEmpty)

        #expect(try await challenge(authorizer))
        #expect(!(try await authorizer.authorizationHeaders(for: endpoint, method: "POST")).isEmpty)
        await #expect {
            try await authorizer.authorizationHeaders(for: other, method: "POST")
        } throws: { ($0 as? OAuthAuthorizationError)?.code == .protectedResourceMismatch }
    }

    @Test("Step-up attempts for tools/call tool a do not exhaust those for tools/call tool b")
    func stepUpAttemptsScopedPerToolName() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokens = RecordingTokenClient()
        var config = OAuthConfiguration.clientCredentials(
            authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret"))
        config.authorizationLimits = .init(maximumAuthorizationAttempts: 6, maximumScopeUpgradeAttempts: 1)
        let authorizer = OAuthAuthorizer(
            configuration: config,
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: discovery(listing: serverA),
            tokenEndpointClient: tokens,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: MockAuthCodeFlow())

        // Initial 401 obtains token-1.
        #expect(try await challenge(authorizer, sent: nil))
        let toolAKey = OutgoingMessage(
            Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"a"}}"#.utf8)
        ).operationKey
        let toolBKey = OutgoingMessage(
            Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"b"}}"#.utf8)
        ).operationKey
        #expect(toolAKey == "tools/call a")
        #expect(toolBKey == "tools/call b")

        // First 403 for tool `a` steps up (attempt 1 of 1).
        let firstA = try await authorizer.handleChallenge(
            HTTPAuthorizationChallenge(
                statusCode: 403, headers: insufficientScope, endpoint: endpoint,
                operationKey: toolAKey, sentAuthorization: "Bearer token-1"),
            session: .shared)
        #expect(firstA == .retry)

        // Second 403 for tool `a` with the new token exhausts its 1 step-up attempt.
        let secondA = try await authorizer.handleChallenge(
            HTTPAuthorizationChallenge(
                statusCode: 403, headers: insufficientScope, endpoint: endpoint,
                operationKey: toolAKey, sentAuthorization: "Bearer token-2"),
            session: .shared)
        #expect(secondA == .unhandled)

        // Tool `b` has its own step-up budget and is NOT exhausted by tool `a`.
        let firstB = try await authorizer.handleChallenge(
            HTTPAuthorizationChallenge(
                statusCode: 403, headers: insufficientScope, endpoint: endpoint,
                operationKey: toolBKey, sentAuthorization: "Bearer token-2"),
            session: .shared)
        #expect(firstB == .retry)
        #expect(tokens.calls.count == 3)
    }

    @Test(
        "prepare clears pendingSuperseded on external-provider renewal",
        .timeLimit(.minutes(2)))
    func prepareClearsPendingSupersededOnExternalProviderRenewal() async throws {
        actor SwitchingProvider {
            var tokenToReturn: OAuthAccessToken?
            func setToken(_ token: OAuthAccessToken?) { tokenToReturn = token }
        }

        let storage = InMemoryOAuthTokenStorage()
        let oldResource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let newResource = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-old", expiresAt: Date().addingTimeInterval(3600), scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-old", clientID: "my-client"),
            for: oldResource)
        // Expiring soon under `newResource` so `prepare` triggers proactive provider renewal.
        storage.save(
            OAuthAccessToken(
                value: "at-new", expiresAt: Date().addingTimeInterval(10), scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: nil, clientID: "my-client"),
            for: newResource)
        let delegate = OAuthGatedCancellingDelegate()
        let provider = SwitchingProvider()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: newResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read", "files:write"])
        var config = OAuthConfiguration.authorizationCode(
            authentication: .publicClient(clientID: "my-client"),
            redirectURI: OAuthTestFixtures.redirectURI, delegate: delegate)
        config.accessTokenProvider = { _, _ in await provider.tokenToReturn }
        let authorizer = OAuthTestFixtures.authorizer(
            config, discovery: discovery, tokenClient: MockTokenClient(), storage: storage)

        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        var entered = delegate.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write", sentAuthorization: "Bearer at-new", session: .shared)
        }
        _ = try #require(await entered.next())
        await delegate.release()
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }
        #expect(storage.load(for: oldResource)?.value == "at-old")

        await provider.setToken(
            OAuthAccessToken(
                value: "at-external", expiresAt: Date().addingTimeInterval(3600), scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!))
        try await authorizer.prepare(for: OAuthTestFixtures.endpoint, session: .shared)
        #expect(storage.load(for: newResource)?.value == "at-external")
        #expect(storage.load(for: oldResource) == nil)
    }

    @Test(
        "Waiters skip foreign-issuer stored tokens without burning allowsWaiterRefresh",
        .timeLimit(.minutes(2)))
    func waitersSkipForeignIssuerStoredTokensWithoutBurningAllowsWaiterRefresh() async throws {
        // A foreign-issuer refreshable token in shared storage under `resource` must be skipped by
        // Waiter 1 without clearing `allowsWaiterRefresh`, so Waiter 2 can still silently refresh
        // once an authentic token is present (or via `pendingSuperseded`).
        let storage = OAuthSwappingStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let authenticToken = OAuthAccessToken(
            value: "at-good", expiresAt: Date().addingTimeInterval(-60), scopes: ["files:read"],
            authorizationServer: URL(string: "https://auth.example.com")!,
            refreshToken: "rt-good", clientID: "my-client")
        try await storage.save(authenticToken, for: resource)

        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-refreshed", tokenType: "Bearer", expiresIn: 3600,
            scope: "files:read", refreshToken: "rt-2")
        let config = OAuthTestFixtures.authorizationCode(delegate)
        let authorizer = OAuthTestFixtures.authorizer(
            config,
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        var entered = delegate.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write", sentAuthorization: "Bearer at-good", session: .shared)
        }
        _ = try #require(await entered.next())

        // Shared storage temporarily holds a foreign-issuer refreshable token when Waiter 1 loads,
        // then swaps back to `authenticToken` before Waiter 2 loads.
        try await storage.save(
            OAuthAccessToken(
                value: "at-foreign", expiresAt: Date().addingTimeInterval(3600), scopes: ["files:read"],
                authorizationServer: URL(string: "https://foreign.example.com")!,
                refreshToken: "rt-foreign", clientID: "my-client"),
            for: resource)
        await storage.armSwap(afterLoad: 1, resource: resource, replacement: authenticToken)

        let waiter1 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call read1", sentAuthorization: "Bearer at-good", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let waiter2 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call read2", sentAuthorization: "Bearer at-good", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await waiter1.value }
        #expect(try await waiter2.value == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["refresh_token"] } == ["rt-good"])
    }

    @Test(
        "Proactive renewal clears waiter refresh flags so queued waiters do not amplify refreshes",
        .timeLimit(.minutes(2)))
    func proactiveRenewalClearsWaiterRefreshFlags() async throws {
        // Proactive renewal via `prepare` returning a short-TTL (`expiresIn: 10`) token queued
        // between a cancelled `403` leader and a `401` waiter clears `allowsWaiterRefresh`, so the
        // waiter does NOT amplify a second `POST /token` refresh.
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        // 40s remaining: unexpired past 30s skew, but inside 60s `proactiveRefreshWindow`.
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(40), scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-short", tokenType: "Bearer", expiresIn: 10,
            scope: "files:read", refreshToken: "rt-2")
        let config = OAuthTestFixtures.authorizationCode(delegate)
        let authorizer = OAuthTestFixtures.authorizer(
            config,
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        var entered = delegate.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write", sentAuthorization: "Bearer at-1", session: .shared)
        }
        _ = try #require(await entered.next())

        // FIFO: `prepare` runs first (proactively renews to short-TTL `at-short`), then `readWaiter`.
        let prepareTask = Task {
            try await authorizer.prepare(for: OAuthTestFixtures.endpoint, session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let readWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call read", sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }
        try await prepareTask.value
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await readWaiter.value }
        #expect(tokenClient.capturedRequests.count == 1)
    }

    @Test(
        "Preserved resource token tracks sibling confirmedRejectedScopes after superseded refresh failure",
        .timeLimit(.minutes(2)))
    func preservedResourceTokenTracksSiblingRejectionAfterSupersededRefreshFailure() async throws {
        // When `superseded` (`at-old`) fails refresh with 400 while unexpired non-refreshable `at-new`
        // under `newResource` is preserved, a queued sibling carrying `at-new` for `mail:read` still
        // records `confirmedRejectedScopes` so a stale-token sibling carrying `at-old` does not reuse `at-new`.
        actor ModeDelegate: OAuthAuthorizationDelegate {
            struct Cancelled: Error {}
            enum Mode { case cancelImmediately, gateAndCancel }
            var mode: Mode = .cancelImmediately
            let entered: AsyncStream<Void>
            private let enteredContinuation: AsyncStream<Void>.Continuation
            private let releaseStream: AsyncStream<Void>
            private let releaseContinuation: AsyncStream<Void>.Continuation

            init() {
                let (eStream, eCont) = AsyncStream<Void>.makeStream()
                let (rStream, rCont) = AsyncStream<Void>.makeStream()
                self.entered = eStream
                self.enteredContinuation = eCont
                self.releaseStream = rStream
                self.releaseContinuation = rCont
            }

            func setMode(_ newMode: Mode) { mode = newMode }
            func release() {
                releaseContinuation.yield()
                releaseContinuation.finish()
            }
            func finishEntered() { enteredContinuation.finish() }

            func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
                switch mode {
                case .cancelImmediately:
                    throw Cancelled()
                case .gateAndCancel:
                    enteredContinuation.yield()
                    var iterator = releaseStream.makeAsyncIterator()
                    _ = await iterator.next()
                    throw Cancelled()
                }
            }
        }

        let storage = InMemoryOAuthTokenStorage()
        let oldResource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let newResource = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-0", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-0", clientID: "my-client"),
            for: newResource)
        let delegate = ModeDelegate()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-new", tokenType: "Bearer", expiresIn: 3600, scope: "", refreshToken: nil)
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["admin", "mail:read", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: newResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin", "mail:read"])
        let clock = OAuthFakeClock()
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthConfiguration.authorizationCode(
                authentication: .publicClient(clientID: "my-client"),
                redirectURI: OAuthTestFixtures.redirectURI, delegate: delegate),
            discovery: discovery, tokenClient: tokenClient, storage: storage,
            monotonicNow: { clock.now() })

        let admin401 = ["WWW-Authenticate": #"Bearer scope="admin""#]
        let mail401 = ["WWW-Authenticate": #"Bearer scope="mail:read""#]
        // 1. Arm `immediateRetryDeadline` on `at-new` under `newResource`, then re-save `at-new`
        //    with `refreshToken: nil` (RFC 6749 §6 otherwise retains `rt-0`) so Step 3 genuinely
        //    takes `usingSuperseded == true` and runs `rt-old` against the 400 `invalid_grant` path.
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: admin401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call prime", sentAuthorization: "Bearer at-0", session: .shared) == .retry)
        storage.save(
            OAuthAccessToken(
                value: "at-new", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: nil, clientID: "my-client"),
            for: newResource)
        #expect(storage.load(for: newResource)?.refreshToken == nil)
        // 2. Record `["admin"]` confirmed rejected on `at-new` while migrating to `oldResource`.
        storage.save(
            OAuthAccessToken(
                value: "at-old", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-old", clientID: "my-client"),
            for: oldResource)
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: oldResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin", "mail:read"])
        let toOld403 = [
            "WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=old""#,
        ]
        await #expect(throws: ModeDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: toOld403, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call move1", sentAuthorization: "Bearer at-new", session: .shared)
        }

        // 3. Migrate `oldResource -> newResource` on Leader `401 scope="admin"` carrying `at-old`:
        //    `rt-old` genuinely attempts refresh and fails with 400 (`refreshFailed = true`), `at-old`
        //    is cleared, `at-new` is preserved, scopeless waiter proves `allowsWaiterRefresh == false`,
        //    and Waiter 1 (`mail:read`, `at-new`) records `mail:read` so stale Waiter 2 (`at-old`) throws `Cancelled`.
        tokenClient.onRequest = { _, _ in
            throw OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 400, oauthError: "invalid_grant")
        }
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: newResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin", "mail:read"])
        await delegate.setMode(.gateAndCancel)
        var entered = delegate.entered.makeAsyncIterator()
        let backToNew401 = [
            "WWW-Authenticate": #"Bearer scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=new""#,
        ]
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: backToNew401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call admin", sentAuthorization: "Bearer at-old", session: .shared)
        }
        _ = try #require(await entered.next())

        // Populate `rt-late` on `at-new` in shared storage while `leader` is parked in the delegate so
        // `scopelessWaiter` genuinely has an eligible `refreshCandidate` and would send `POST /token`
        // if `allowsWaiterRefresh` were erroneously `true`.
        storage.save(
            OAuthAccessToken(
                value: "at-new", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-late", clientID: "my-client"),
            for: newResource)

        let scopelessWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: ["WWW-Authenticate": "Bearer"], endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call ping", sentAuthorization: "Bearer at-new", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let mailWaiter1 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call mail1", sentAuthorization: "Bearer at-new", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        let mailWaiter2 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call mail2", sentAuthorization: "Bearer at-old", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 3 })
        await delegate.release()

        await #expect(throws: ModeDelegate.Cancelled.self) { _ = try await leader.value }
        await #expect(throws: ModeDelegate.Cancelled.self) { _ = try await scopelessWaiter.value }
        await #expect(throws: ModeDelegate.Cancelled.self) { _ = try await mailWaiter1.value }
        await #expect(throws: ModeDelegate.Cancelled.self) { _ = try await mailWaiter2.value }
        #expect(tokenClient.capturedRequests.map { $0.parameters["refresh_token"] } == ["rt-0", "rt-old"])
        #expect(storage.load(for: oldResource) == nil)
        #expect(storage.load(for: newResource)?.value == "at-new")
    }

    @Test(
        "Multi-hop PRM migrations clear earlier pendingSuperseded tokens",
        .timeLimit(.minutes(2)))
    func multiHopPRMMigrationsClearEarlierPendingSuperseded() async throws {
        // Multi-hop PRM migration `R1 -> R2 -> R3` where `R1` holds `at-1` (`rt-1`), `R1 -> R2` cancels
        // with `storage[R2] == nil`, and `R2 -> R3` succeeds storing non-refreshable `at-3` under `R3`:
        // `storage[R1]` must be cleared so a later `R3` expiry never resurrects `rt-1`.
        let deepEndpoint = URL(string: "https://mcp.example.com/a/b/mcp")!
        let r1 = URL(string: "https://mcp.example.com/a/b/mcp")!
        let r2 = URL(string: "https://mcp.example.com/a/b")!
        let r3 = URL(string: "https://mcp.example.com/a")!
        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(3600), scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: r1)
        let delegate = OAuthToggleDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthConfiguration.authorizationCode(
                authentication: .publicClient(clientID: "my-client"),
                redirectURI: OAuthTestFixtures.redirectURI, delegate: delegate),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        // Hop 1: `R1 -> R2` fails/cancels with `storage[R2] == nil` -> sets `pendingSuperseded = (R1, at-1)`.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r2.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read", "files:write"])
        let write403Hop1 = [
            "WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=1""#,
        ]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: write403Hop1, endpoint: deepEndpoint, operationKey: "tools/call write",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(storage.load(for: r1)?.value == "at-1")

        // Hop 2: `R2 -> R3` succeeds storing non-refreshable `at-3` under `R3`.
        await delegate.setShouldCancel(false)
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r3.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read", "files:write"])
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-3", tokenType: "Bearer", expiresIn: 3600,
            scope: "files:write", refreshToken: nil)
        let write403Hop2 = [
            "WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=2""#,
        ]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 403, headers: write403Hop2, endpoint: deepEndpoint, operationKey: "tools/call write2",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        #expect(storage.load(for: r3)?.value == "at-3")
        #expect(storage.load(for: r1) == nil)
    }

    @Test(
        "Moved resource_metadata URL skips pre-discovery early reuse and preserves pendingSuperseded in leader",
        .timeLimit(.minutes(2)))
    func movedResourceMetadataSkipsPreDiscoveryEarlyReuseInLeader() async throws {
        // Leader `answerChallenge` 401: PRM migrated `R1 -> R2` (`v1`, leaving `pendingSuperseded = (R1, at-1)`
        // and unexpired `at-2` under `R2`); when PRM rolls back to `R1` via a moved `resource_metadata`
        // URL (`v2`), a 401 carrying `at-1` for `admin` must NOT early-reuse `at-2` or wipe `storage[R1]`.
        // Instead it fetches `v2`, discovers `R1`, and silently refreshes `rt-1`.
        let storage = InMemoryOAuthTokenStorage()
        let r1 = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let r2 = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: r1)
        storage.save(
            OAuthAccessToken(
                value: "at-2", expiresAt: Date().addingTimeInterval(3600), scopes: ["admin"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-2", clientID: "my-client"),
            for: r2)
        let delegate = OAuthToggleDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["admin", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r2.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin", "files:write"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthConfiguration.authorizationCode(
                authentication: .publicClient(clientID: "my-client"),
                redirectURI: OAuthTestFixtures.redirectURI, delegate: delegate),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        // Cancelled 403 for `admin files:write` on `at-1` migrates `R1 -> R2` (`v1`), keeping
        // `pendingSuperseded = (R1, at-1)` while `storage[R2]` still holds unexpired `at-2` (`scopes: ["admin"]`).
        let write403V1 = [
            "WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin files:write", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=1""#,
        ]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: write403V1, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write", sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(storage.load(for: r1)?.refreshToken == "rt-1")
        #expect(storage.load(for: r2)?.value == "at-2")

        // PRM rolls back to `R1` via moved `resource_metadata` URL (`v2`). `storage[R2]` STILL holds
        // unexpired `at-2` with `scopes: ["admin"]` (matching `rollback401V2`'s `scope="admin"`!).
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r1.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin", "files:write"])
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-1-refreshed", tokenType: "Bearer", expiresIn: 3600,
            scope: "admin", refreshToken: "rt-1-new")
        let rollback401V2 = [
            "WWW-Authenticate": #"Bearer scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=2""#,
        ]
        // Must NOT early-reuse stale `at-2` (from `R2`) or wipe `storage[R1]`; must fetch `v2`,
        // discover `R1`, and silently refresh `rt-1` (NOT returning early with 0 token calls and deleting `r1`)!
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: rollback401V2, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write", sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["refresh_token"] } == ["rt-1"])
        #expect(storage.load(for: r1)?.value == "at-1-refreshed")
    }

    @Test(
        "Moved resource_metadata URL skips stale reuse and preserves pendingSuperseded in waiters",
        .timeLimit(.minutes(2)))
    func movedResourceMetadataPreservesPendingSupersededInWaiter() async throws {
        // Waiter `handleChallenge`: co-queued waiter carrying a moved `resource_metadata` URL (`v2`)
        // must NOT enter `canReuseStored` against stale `v1` metadata or wipe `pendingSuperseded` (`storage[R1]`).
        let storage = InMemoryOAuthTokenStorage()
        let r1 = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let r2 = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(3600), scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: r1)
        storage.save(
            OAuthAccessToken(
                value: "at-2", expiresAt: Date().addingTimeInterval(3600), scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-2", clientID: "my-client"),
            for: r2)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r2.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read", "files:write"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthConfiguration.authorizationCode(
                authentication: .publicClient(clientID: "my-client"),
                redirectURI: OAuthTestFixtures.redirectURI, delegate: delegate),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        let write403V1 = [
            "WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=1""#,
        ]
        let read401V2 = [
            "WWW-Authenticate": #"Bearer scope="files:read", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=2""#,
        ]
        var entered = delegate.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 403, headers: write403V1, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write", sentAuthorization: "Bearer at-1", session: .shared)
        }
        _ = try #require(await entered.next())

        let movedWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401V2, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call read", sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await movedWaiter.value }
        #expect(storage.load(for: r1)?.refreshToken == "rt-1")
    }

    @Test(
        "Post-discovery 401 reuses Bearer token made usable by an in-place PRM DPoP rollback",
        .timeLimit(.minutes(2)))
    func postDiscovery401ReusesTokenAfterInPlacePRMRollback() async throws {
        // In-place PRM rollback (`movedMetadata == false`, same PRM URL) flips `dpopBoundAccessTokensRequired`
        // from `true` back to `false`: a stale-token `401` must reuse the unexpired non-refreshable Bearer token
        // `at-2` after discovery instead of clearing it and forcing interactive re-auth.
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-2", tokenType: .bearer, expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"], authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: nil, clientID: "my-client"),
            for: resource)
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read", "files:write"],
            dpopBoundAccessTokensRequired: true)
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthConfiguration.authorizationCode(
                authentication: .publicClient(clientID: "my-client"),
                redirectURI: OAuthTestFixtures.redirectURI, delegate: OAuthImmediateCancelDelegate()),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        // Cache PRM with `dpopBoundAccessTokensRequired: true` (no DPoP configured -> throws `.dpopRequired`).
        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        await #expect(throws: OAuthAuthorizationError.dpopRequired) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write", sentAuthorization: "Bearer at-1", session: .shared)
        }

        // PRM rolls back in-place (`dpopBoundAccessTokensRequired: false`, same URL -> `movedMetadata == false`).
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read", "files:write"],
            dpopBoundAccessTokensRequired: false)
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call read", sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.isEmpty)
        #expect(storage.load(for: resource)?.value == "at-2")
    }

    @Test(
        "Post-discovery 401 reloads cleared storage on same-URL server switches",
        .timeLimit(.minutes(2)))
    func postDiscovery401ReloadsClearedStorageOnSameURLServerSwitch() async throws {
        // Same-URL SEP-2352 server switch (`movedMetadata == false`, `AS1 -> AS2`) clears storage before
        // post-discovery refresh: reloading `rejected` ensures an unattributed token cleared during discovery
        // cannot still be refreshed even when `endpointOverrides.tokenEndpoint` is configured.
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let as1 = URL(string: "https://auth.example.com")!
        let as2 = URL(string: "https://auth2.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-0", expiresAt: Date().addingTimeInterval(-60), scopes: ["files:read"],
                authorizationServer: as1, refreshToken: "rt-0", clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-1", tokenType: "Bearer", expiresIn: 3600,
            scope: "files:read", refreshToken: "rt-1")
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"])
        var config = OAuthConfiguration.authorizationCode(
            authentication: .publicClient(clientID: "my-client"),
            redirectURI: OAuthTestFixtures.redirectURI, delegate: delegate)
        config.endpointOverrides.tokenEndpoint = URL(string: "https://override.example.com/token")!
        let authorizer = OAuthTestFixtures.authorizer(
            config, discovery: discovery, tokenClient: tokenClient, storage: storage)

        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        // Prime `selectedAuthorizationServer = as1` and `refreshedTokenValue = "at-1"`.
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call read", sentAuthorization: "Bearer at-0", session: .shared) == .retry)

        // Replace storage with an unattributed token sharing `"at-1"` (`value == refreshedTokenValue`,
        // so pre-discovery skips refresh) and switch PRM in-place to `as2`.
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(3600), scopes: ["files:read"],
                authorizationServer: nil, refreshToken: "rt-stale", clientID: "my-client"),
            for: resource)
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil, authorizationServers: [as2], scopesSupported: ["files:read"])
        discovery.authorizationServerMetadataResult = (
            server: as2,
            metadata: OAuthAuthorizationServerMetadata(
                issuer: as2,
                authorizationEndpoint: URL(string: "https://auth2.example.com/authorize"),
                tokenEndpoint: URL(string: "https://auth2.example.com/token")!,
                registrationEndpoint: nil,
                codeChallengeMethodsSupported: ["S256"],
                tokenEndpointAuthMethodsSupported: nil,
                clientIDMetadataDocumentSupported: nil,
                scopesSupported: ["files:read", "offline_access"])
        )
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-as2", tokenType: "Bearer", expiresIn: 3600,
            scope: "files:read", refreshToken: "rt-as2")
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call read", sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        #expect(
            tokenClient.capturedRequests.map { $0.parameters["grant_type"] }
                == ["refresh_token", "authorization_code"])
    }

    @Test(
        "SEP-2352 server switch on 401 clears unattributed pendingSuperseded tokens instead of refreshing at AS2",
        .timeLimit(.minutes(2)))
    func serverSwitchOn401ClearsPendingSupersededTokens() async throws {
        // 401 path with `endpointOverrides.tokenEndpoint`: an unattributed `pendingSuperseded`
        // token from AS1 must be cleared on an AS1 -> AS2 switch rather than refreshed at AS2.
        let endpointKey = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let r1 = URL(string: "https://mcp.example.com")!
        let as1 = URL(string: "https://auth.example.com")!
        let as2 = URL(string: "https://auth2.example.com")!
        let as2Metadata = OAuthAuthorizationServerMetadata(
            issuer: as2,
            authorizationEndpoint: URL(string: "https://auth2.example.com/authorize"),
            tokenEndpoint: URL(string: "https://auth2.example.com/token")!,
            registrationEndpoint: nil,
            codeChallengeMethodsSupported: ["S256"],
            tokenEndpointAuthMethodsSupported: nil,
            clientIDMetadataDocumentSupported: nil,
            scopesSupported: ["files:read", "files:write", "offline_access"])

        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-legacy", expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"], authorizationServer: nil,
                refreshToken: "rt-as1", clientID: "my-client"),
            for: endpointKey)
        let delegate = OAuthToggleDelegate(shouldCancel: true)
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r1.absoluteString, authorizationServers: [as1],
            scopesSupported: ["files:read", "files:write"])
        var config = OAuthConfiguration.authorizationCode(
            authentication: .publicClient(clientID: "my-client"),
            redirectURI: OAuthTestFixtures.redirectURI, delegate: delegate)
        config.endpointOverrides.tokenEndpoint = URL(string: "https://override.example.com/token")!
        let authorizer = OAuthTestFixtures.authorizer(
            config, discovery: discovery, tokenClient: tokenClient, storage: storage)

        // Challenge 1: PRM1 moves resource `endpointKey -> r1` (`[as1]`), sets `pendingSuperseded`,
        // selects `as1`, skips refresh (`.insufficientScope`), and interactive sign-in cancels.
        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write", sentAuthorization: "Bearer at-legacy", session: .shared)
        }
        #expect(tokenClient.capturedRequests.isEmpty)

        // Challenge 2: PRM2 switches `[as1] -> [as2]` at `r1`. Must clear `pendingSuperseded`
        // (and its old-key storage) and run `authorization_code` at AS2 instead of refreshing `"rt-as1"`.
        await delegate.setShouldCancel(false)
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r1.absoluteString, authorizationServers: [as2],
            scopesSupported: ["files:read", "files:write"])
        discovery.authorizationServerMetadataResult = (server: as2, metadata: as2Metadata)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-as2", tokenType: "Bearer", expiresIn: 3600,
            scope: "files:read", refreshToken: "rt-as2")
        let read401Moved = [
            "WWW-Authenticate":
                #"Bearer resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/v2", scope="files:read""#
        ]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401Moved, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call read", sentAuthorization: "Bearer at-legacy", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["authorization_code"])
        #expect(storage.load(for: endpointKey) == nil)
    }

    @Test(
        "SEP-2352 server switch on 403 clears unattributed pendingSuperseded scopes so they do not leak into AS2",
        .timeLimit(.minutes(2)))
    func serverSwitchOn403ClearsPendingSupersededScopes() async throws {
        // 403 path with default config (no endpointOverrides): an unattributed `pendingSuperseded`
        // token from AS1 must be cleared on an AS1 -> AS2 switch so its old scopes are not unioned into AS2.
        let endpointKey = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let r1 = URL(string: "https://mcp.example.com")!
        let as1 = URL(string: "https://auth.example.com")!
        let as2 = URL(string: "https://auth2.example.com")!
        let as2Metadata = OAuthAuthorizationServerMetadata(
            issuer: as2,
            authorizationEndpoint: URL(string: "https://auth2.example.com/authorize"),
            tokenEndpoint: URL(string: "https://auth2.example.com/token")!,
            registrationEndpoint: nil,
            codeChallengeMethodsSupported: ["S256"],
            tokenEndpointAuthMethodsSupported: nil,
            clientIDMetadataDocumentSupported: nil,
            scopesSupported: ["files:read", "files:write", "offline_access"])

        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-legacy", expiresAt: Date().addingTimeInterval(3600),
                scopes: ["as1:legacy"], authorizationServer: nil,
                refreshToken: nil, clientID: "my-client"),
            for: endpointKey)
        let delegate = OAuthToggleDelegate(shouldCancel: true)
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r1.absoluteString, authorizationServers: [as1],
            scopesSupported: ["files:read", "files:write"])
        let config = OAuthConfiguration.authorizationCode(
            authentication: .publicClient(clientID: "my-client"),
            redirectURI: OAuthTestFixtures.redirectURI, delegate: delegate)
        let authorizer = OAuthTestFixtures.authorizer(
            config, discovery: discovery, tokenClient: tokenClient, storage: storage)

        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write", sentAuthorization: "Bearer at-legacy", session: .shared)
        }

        // Switch PRM to `[as2]` via moved `resource_metadata`: `as1:legacy` must NOT leak into AS2 scopes.
        await delegate.setShouldCancel(false)
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r1.absoluteString, authorizationServers: [as2],
            scopesSupported: ["files:read", "files:write"])
        discovery.authorizationServerMetadataResult = (server: as2, metadata: as2Metadata)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-as2", tokenType: "Bearer", expiresIn: 3600,
            scope: "files:write", refreshToken: nil)
        let write403Moved = [
            "WWW-Authenticate":
                #"Bearer error="insufficient_scope", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/v2", scope="files:write""#
        ]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 403, headers: write403Moved, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write2", sentAuthorization: "Bearer at-legacy", session: .shared) == .retry)
        let capturedScopes = try #require(await delegate.capture.capturedScopes)
        #expect(!capturedScopes.contains("as1:legacy"))
        #expect(capturedScopes.contains("files:write"))
        #expect(storage.load(for: endpointKey) == nil)
    }

    @Test(
        "Same-URL 401 server switch refetches PRM and clears pendingSuperseded when new-key storage is empty",
        .timeLimit(.minutes(2)))
    func sameURLServerSwitchOn401ClearsPendingSuperseded() async throws {
        // Same-URL (`movedMetadata == false`) 401 server switch when the preserved token lives
        // in `pendingSuperseded` (`storage[r1] == nil`): discovery must still refetch PRM (`refresh: true`)
        // so an in-place AS1 -> AS2 switch clears `pendingSuperseded` instead of wedging on AS1.
        let endpointKey = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let r1 = URL(string: "https://mcp.example.com")!
        let as1 = URL(string: "https://auth.example.com")!
        let as2 = URL(string: "https://auth2.example.com")!
        let as2Metadata = OAuthAuthorizationServerMetadata(
            issuer: as2,
            authorizationEndpoint: URL(string: "https://auth2.example.com/authorize"),
            tokenEndpoint: URL(string: "https://auth2.example.com/token")!,
            registrationEndpoint: nil,
            codeChallengeMethodsSupported: ["S256"],
            tokenEndpointAuthMethodsSupported: nil,
            clientIDMetadataDocumentSupported: nil,
            scopesSupported: ["files:read", "files:write", "offline_access"])

        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-legacy", expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"], authorizationServer: nil,
                refreshToken: "rt-as1", clientID: "my-client"),
            for: endpointKey)
        let delegate = OAuthToggleDelegate(shouldCancel: true)
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r1.absoluteString, authorizationServers: [as1],
            scopesSupported: ["files:read", "files:write"])
        var config = OAuthConfiguration.authorizationCode(
            authentication: .publicClient(clientID: "my-client"),
            redirectURI: OAuthTestFixtures.redirectURI, delegate: delegate)
        config.endpointOverrides.tokenEndpoint = URL(string: "https://override.example.com/token")!
        let authorizer = OAuthTestFixtures.authorizer(
            config, discovery: discovery, tokenClient: tokenClient, storage: storage)

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write", sentAuthorization: "Bearer at-legacy", session: .shared)
        }
        #expect(storage.load(for: r1) == nil)

        // In-place PRM switch (`[as1] -> [as2]` at the same PRM URL, no `resource_metadata` header).
        await delegate.setShouldCancel(false)
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r1.absoluteString, authorizationServers: [as2],
            scopesSupported: ["files:read", "files:write"])
        discovery.authorizationServerMetadataResult = (server: as2, metadata: as2Metadata)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-as2", tokenType: "Bearer", expiresIn: 3600,
            scope: "files:read", refreshToken: "rt-as2")
        let read401SameURL = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401SameURL, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call read", sentAuthorization: "Bearer at-legacy", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["authorization_code"])
        #expect(storage.load(for: endpointKey) == nil)
    }
}

/// `token` as if it had been stored earlier: it expires in `seconds`.
private func aged(_ token: OAuthAccessToken, expiringIn seconds: TimeInterval) -> OAuthAccessToken {
    OAuthAccessToken(
        value: token.value, tokenType: token.tokenType, expiresAt: Date().addingTimeInterval(seconds),
        scopes: token.scopes, authorizationServer: token.authorizationServer, refreshToken: token.refreshToken,
        clientID: token.clientID)
}

/// Records which gate bodies ran, in which order, and how many at once.
private actor GateRecorder {
    private(set) var order: [Int] = []
    private(set) var mostActive = 0
    private var active = 0

    func enter(_ index: Int) {
        order.append(index)
        active += 1
        mostActive = max(mostActive, active)
    }

    func leave() { active -= 1 }
}

/// Takes `gate` in a task that holds it until `release` is called.
private func hold(_ gate: AsyncGate) async -> (task: Task<Void, any Error>, release: @Sendable () -> Void) {
    let (entered, enteredSink) = AsyncStream<Void>.makeStream()
    let (released, releaseSink) = AsyncStream<Void>.makeStream()
    let task = Task {
        try await gate.run {
            enteredSink.yield()
            for await _ in released {}
        }
    }
    var iterator = entered.makeAsyncIterator()
    await iterator.next()
    return (task, { releaseSink.finish() })
}

@Suite("AsyncGate")
struct AsyncGateTests {
    @Test("The gate runs bodies one at a time, in arrival order", .timeLimit(.minutes(2)))
    func runsInArrivalOrder() async throws {
        let gate = AsyncGate()
        let recorder = GateRecorder()
        let holder = await hold(gate)
        var waiters: [Task<Void, any Error>] = []
        for index in 1...5 {
            waiters.append(
                Task {
                    try await gate.run {
                        await recorder.enter(index)
                        await Task.yield()
                        await recorder.leave()
                    }
                })
            // Enqueue the next one only after this one waits, so the
            // arrival order is the index order.
            try await waitUntil { gate.waiterCount == index }
        }
        holder.release()
        try await holder.task.value
        for waiter in waiters { try await waiter.value }

        #expect(await recorder.order == [1, 2, 3, 4, 5])
        #expect(await recorder.mostActive == 1)
        #expect(gate.waiterCount == 0)
    }

    @Test("Concurrent bodies never overlap", .timeLimit(.minutes(2)))
    func concurrentBodiesDoNotOverlap() async throws {
        let gate = AsyncGate()
        let recorder = GateRecorder()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<100 {
                group.addTask {
                    try await gate.run(ignoringCancellation: index.isMultiple(of: 2)) {
                        await recorder.enter(index)
                        await Task.yield()
                        await recorder.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(await recorder.order.count == 100)
        #expect(await recorder.mostActive == 1)
        #expect(gate.waiterCount == 0)
    }

    @Test("A cancelled waiter leaves the queue and throws CancellationError", .timeLimit(.minutes(2)))
    func cancelledWaiterThrows() async throws {
        let gate = AsyncGate()
        let recorder = GateRecorder()
        let holder = await hold(gate)
        let waiter = Task { try await gate.run { await recorder.enter(1) } }
        try await waitUntil { gate.waiterCount == 1 }

        waiter.cancel()
        // The cancellation handler runs inside cancel(): the waiter has
        // left the queue while the holder still has the gate.
        #expect(gate.waiterCount == 0)
        await #expect(throws: CancellationError.self) { try await waiter.value }

        holder.release()
        try await holder.task.value
        #expect(await recorder.order.isEmpty)
        let value = try await gate.run { 42 }
        #expect(value == 42)
    }

    @Test("A waiter that ignores cancellation still runs its body", .timeLimit(.minutes(2)))
    func waiterIgnoringCancellationRuns() async throws {
        let gate = AsyncGate()
        let holder = await hold(gate)
        let waiter = Task { try await gate.run(ignoringCancellation: true) { Task.isCancelled } }
        try await waitUntil { gate.waiterCount == 1 }

        waiter.cancel()
        #expect(gate.waiterCount == 1)

        holder.release()
        try await holder.task.value
        // The body ran, and it sees the cancellation.
        let sawCancellation = try await waiter.value
        #expect(sawCancellation)
        #expect(gate.waiterCount == 0)
        let value = try await gate.run { 42 }
        #expect(value == 42)
    }
}
#endif
