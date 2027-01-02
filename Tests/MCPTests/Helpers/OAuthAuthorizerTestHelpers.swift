#if HTTPClient
@preconcurrency import Foundation
import Synchronization
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Deterministic monotonic clock for `OAuthAuthorizer` retry-window and cooldown tests.
final class OAuthFakeClock: Sendable {
    private let current: Mutex<ContinuousClock.Instant>

    init(_ start: ContinuousClock.Instant = .now) {
        self.current = Mutex(start)
    }

    func now() -> ContinuousClock.Instant {
        current.withLock { $0 }
    }

    func advance(by duration: Duration) {
        current.withLock { $0 = $0.advanced(by: duration) }
    }
}

/// Records each authorization URL and answers with a code for the URL's own `state`.
actor OAuthAuthorizationURLCapture: OAuthAuthorizationDelegate {
    private(set) var capturedURLs: [URL] = []

    /// The last authorization URL presented.
    var capturedURL: URL? { capturedURLs.last }

    /// The `scope` of the last authorization URL, split into its values.
    var capturedScopes: Set<String>? {
        capturedURL.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
            .queryItems?.first(where: { $0.name == "scope" })?.value
            .map { Set($0.split(separator: " ").map(String.init)) }
    }

    func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
        capturedURLs.append(url)
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let state = components?.queryItems?.first(where: { $0.name == "state" })?.value ?? ""
        return try #require(URL(string: "\(redirectURI.absoluteString)?code=the-code&state=\(state)"))
    }
}

/// Reusable, cancellation-aware gate supporting multiple concurrent waiters and re-arming.
private actor OAuthTestLatch {
    private var isReleased = false
    private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]

    func wait() async throws {
        try Task.checkCancellation()
        if isReleased { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if isReleased {
                    continuation.resume()
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func release() {
        isReleased = true
        let pending = waiters.values
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    func reset() {
        isReleased = false
    }

    private func cancelWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }
}

/// Suspends on `presentAuthorizationURL` until `release()` is called, then throws `Cancelled`.
actor OAuthGatedCancellingDelegate: OAuthAuthorizationDelegate {
    struct Cancelled: Error {}
    private(set) var callCount = 0
    let entered: AsyncStream<Void>
    private let enteredContinuation: AsyncStream<Void>.Continuation
    private let latch = OAuthTestLatch()

    init() {
        let (eStream, eCont) = AsyncStream<Void>.makeStream()
        self.entered = eStream
        self.enteredContinuation = eCont
    }

    func release() async {
        await latch.release()
    }

    func finishEntered() {
        enteredContinuation.finish()
    }

    func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
        callCount += 1
        enteredContinuation.yield()
        try await latch.wait()
        throw Cancelled()
    }
}

/// Authorization delegate that throws `Cancelled` while `shouldCancel` is true, and otherwise
/// forwards to `capture` (recording every presented URL and scope set).
actor OAuthToggleDelegate: OAuthAuthorizationDelegate {
    struct Cancelled: Error {}
    private var shouldCancel: Bool
    private(set) var callCount = 0
    let capture: OAuthAuthorizationURLCapture

    init(shouldCancel: Bool = true, capture: OAuthAuthorizationURLCapture = OAuthAuthorizationURLCapture()) {
        self.shouldCancel = shouldCancel
        self.capture = capture
    }

    func setShouldCancel(_ value: Bool) {
        shouldCancel = value
    }

    func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
        callCount += 1
        if shouldCancel {
            throw Cancelled()
        }
        return try await capture.presentAuthorizationURL(url, redirectURI: redirectURI)
    }
}

/// Authorization delegate that immediately throws `Cancelled` on any interactive sign-in attempt.
struct OAuthImmediateCancelDelegate: OAuthAuthorizationDelegate {
    struct Cancelled: Error {}

    func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
        throw Cancelled()
    }
}

/// Token storage that swaps a replacement token into storage right after the Nth `load(for:)` call.
actor OAuthSwappingStorage: OAuthTokenStorage {
    private var tokens: [URL: OAuthAccessToken] = [:]
    private var swapOnLoadCount: Int?
    private var loadCount = 0
    private var replacement: (URL, OAuthAccessToken)?

    func save(_ token: OAuthAccessToken, for resource: URL) async throws {
        tokens[resource] = token
    }

    func clear(for resource: URL) async throws {
        tokens.removeValue(forKey: resource)
    }

    func armSwap(afterLoad number: Int, resource: URL, replacement token: OAuthAccessToken) {
        loadCount = 0
        swapOnLoadCount = number
        replacement = (resource, token)
    }

    func load(for resource: URL) async throws -> OAuthAccessToken? {
        let value = tokens[resource]
        loadCount += 1
        if swapOnLoadCount == loadCount, let (targetResource, replacementToken) = replacement {
            swapOnLoadCount = nil
            tokens[targetResource] = replacementToken
        }
        return value
    }
}

/// Parameterized token endpoint client supporting immediate or gated responses and errors.
actor OAuthGatedTokenClient: OAuthTokenRequesting {
    enum Mode: Sendable {
        case succeed(OAuthTokenResponse)
        case fail(OAuthAuthorizationError)
        case gatedSucceed(OAuthTokenResponse)
        case gatedFail(OAuthAuthorizationError)
    }

    private var mode: Mode
    private(set) var callCount = 0
    private(set) var grantTypes: [String?] = []
    let entered: AsyncStream<Void>
    private let enteredContinuation: AsyncStream<Void>.Continuation
    private let latch = OAuthTestLatch()

    var grants: [String] {
        grantTypes.map { $0 ?? "" }
    }

    init(mode: Mode) {
        self.mode = mode
        let (eStream, eCont) = AsyncStream<Void>.makeStream()
        self.entered = eStream
        self.enteredContinuation = eCont
    }

    func setMode(_ newMode: Mode) async {
        mode = newMode
        switch newMode {
        case .gatedSucceed, .gatedFail:
            await latch.reset()
        case .succeed, .fail:
            break
        }
    }

    func release() async {
        await latch.release()
    }

    func finishEntered() {
        enteredContinuation.finish()
    }

    func request(
        parameters: inout [String: String],
        endpoint: URL,
        issuer: String?,
        authentication: OAuthConfiguration.TokenEndpointAuthentication,
        dpop: DPoPProofSigner?,
        session: URLSession
    ) async throws -> OAuthTokenResponse {
        callCount += 1
        grantTypes.append(parameters["grant_type"])
        switch mode {
        case .succeed(let response):
            return response
        case .fail(let error):
            throw error
        case .gatedSucceed(let response):
            enteredContinuation.yield()
            try await latch.wait()
            return response
        case .gatedFail(let error):
            enteredContinuation.yield()
            try await latch.wait()
            throw error
        }
    }
}

/// Discovery client wrapper that can suspend either Protected Resource Metadata or
/// Authorization Server Metadata fetches until released by the test.
actor OAuthGatedDiscoveryClient: OAuthDiscoveryFetching {
    nonisolated var metadataDiscovery: any OAuthMetadataDiscovering { inner.metadataDiscovery }
    private let inner: MockDiscoveryClient
    private var shouldGatePRM = false
    private var shouldGateASOnce: Bool
    let entered: AsyncStream<Void>
    private let enteredContinuation: AsyncStream<Void>.Continuation
    private let latch = OAuthTestLatch()

    init(_ inner: MockDiscoveryClient, gateASMetadataOnce: Bool = false) {
        self.inner = inner
        self.shouldGateASOnce = gateASMetadataOnce
        let (eStream, eCont) = AsyncStream<Void>.makeStream()
        self.entered = eStream
        self.enteredContinuation = eCont
    }

    func armPRMGate() async {
        shouldGatePRM = true
        await latch.reset()
    }

    func release() async {
        shouldGatePRM = false
        await latch.release()
    }

    func finishEntered() {
        enteredContinuation.finish()
    }

    func fetchProtectedResourceMetadata(
        candidates: [URL], fallbackIssuer: URL?, session: URLSession
    ) async throws -> DiscoveredProtectedResourceMetadata {
        if shouldGatePRM {
            shouldGatePRM = false
            enteredContinuation.yield()
            try await latch.wait()
        }
        return try await inner.fetchProtectedResourceMetadata(
            candidates: candidates, fallbackIssuer: fallbackIssuer, session: session)
    }

    func fetchAuthorizationServerMetadata(
        candidates: [URL], trustedIssuer: URL?, reportRefused: Bool,
        allowingLoopback: Bool, session: URLSession
    ) async throws -> (server: URL, metadata: OAuthAuthorizationServerMetadata) {
        if shouldGateASOnce {
            shouldGateASOnce = false
            enteredContinuation.yield()
            try await latch.wait()
        }
        return try await inner.fetchAuthorizationServerMetadata(
            candidates: candidates, trustedIssuer: trustedIssuer, reportRefused: reportRefused,
            allowingLoopback: allowingLoopback, session: session)
    }
}

/// Shared fixtures for unit tests exercising `OAuthAuthorizer` with in-memory doubles.
enum OAuthTestFixtures {
    static let endpoint = URL(string: "https://mcp.example.com/mcp")!
    static let challenge = ["WWW-Authenticate": #"Bearer scope="files:read""#]
    static let redirectURI = URL(string: "https://app.example.com/callback")!

    /// A discovery client whose authorization server metadata lists `scopesSupported`.
    static func discovery(scopesSupported: [String]?) -> MockDiscoveryClient {
        let discovery = MockDiscoveryClient()
        discovery.authorizationServerMetadataResult.metadata.scopesSupported = scopesSupported
        return discovery
    }

    static func authorizationCode(
        _ delegate: any OAuthAuthorizationDelegate,
        requestsOfflineAccess: Bool = true
    ) -> OAuthConfiguration {
        var config = OAuthConfiguration.authorizationCode(
            authentication: .publicClient(clientID: "my-client"),
            redirectURI: redirectURI,
            delegate: delegate)
        config.requestsOfflineAccess = requestsOfflineAccess
        return config
    }

    static func authorizer(
        _ configuration: OAuthConfiguration,
        discovery: any OAuthDiscoveryFetching,
        tokenClient: any OAuthTokenRequesting,
        storage: any OAuthTokenStorage = InMemoryOAuthTokenStorage(),
        scopeSelector: any OAuthScopeSelecting = DefaultOAuthScopeSelector(),
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        emptyGrantRetryWindow: Duration = .seconds(30)
    ) -> OAuthAuthorizer {
        OAuthAuthorizer(
            configuration: configuration,
            tokenStorage: storage,
            scopeSelector: scopeSelector,
            urlValidator: OAuthURLPolicy(),
            discoveryClient: discovery,
            tokenEndpointClient: tokenClient,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: AuthorizationCodeFlow(),
            monotonicNow: monotonicNow,
            emptyGrantRetryWindow: emptyGrantRetryWindow)
    }

    /// Splits a space-separated `scope` parameter into its values, or `nil` when absent.
    static func scopes(_ value: String?) -> Set<String>? {
        value.map { Set($0.split(separator: " ").map(String.init)) }
    }
}
#endif
