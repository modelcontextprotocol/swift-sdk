#if HTTPClient
@preconcurrency import Foundation
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@Suite("OAuthAuthorizer concurrent waiter coalescing")
struct OAuthWaiterCoalescingTests {
    private let endpoint = OAuthTestFixtures.endpoint
    private let challenge = OAuthTestFixtures.challenge
    private let redirectURI = OAuthTestFixtures.redirectURI

    @Test(
        "Concurrent 401 waiters share cancellation instead of re-prompting when a narrower token is preserved",
        .timeLimit(.minutes(2)))
    func concurrent401WaiterSharesCancellationWhenNarrowerTokenPreserved() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-read",
                expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        let widerChallenge = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        var entered = delegate.entered.makeAsyncIterator()

        let first = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: widerChallenge, endpoint: endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-read", session: .shared)
        }
        _ = try #require(await entered.next())
        // Waiter carried an older token (`at-older != at-read`), while `at-read` is unexpired and preserved.
        let waiting = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: widerChallenge, endpoint: endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-older", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await first.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await waiting.value }
        #expect(await delegate.callCount == 1)
        let preserved = try #require(storage.load(for: resource))
        #expect(preserved.value == "at-read")
        #expect(preserved.refreshToken == "rt-1")
    }

    @Test(
        "Concurrent 401 waiters reuse a freshly refreshed empty-scoped token instead of re-authorizing",
        .timeLimit(.minutes(2)))
    func concurrent401WaiterReusesFreshlyRefreshedEmptyScopedToken() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-1",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = OAuthGatedTokenClient(
            mode: .gatedSucceed(
                OAuthTokenResponse(
                    accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)))
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        var entered = tokenClient.entered.makeAsyncIterator()
        let first = Task {
            defer { Task { await tokenClient.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        _ = try #require(await entered.next())
        let waiting = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await tokenClient.release()

        #expect(try await first.value == .retry)
        #expect(try await waiting.value == .retry)
        #expect(await tokenClient.grants == ["refresh_token"])
        #expect(await delegate.capturedURLs.isEmpty)
    }

    @Test(
        "Concurrent 403 insufficient_scope waiters share 401 cancellation when a narrower token is preserved",
        .timeLimit(.minutes(2)))
    func concurrent403WaiterShares401CancellationWhenNarrowerTokenPreserved() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-read",
                expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        let wider401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        let stepUp403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        var entered = delegate.entered.makeAsyncIterator()

        let first = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: wider401, endpoint: endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-read", session: .shared)
        }
        _ = try #require(await entered.next())
        let waiting403 = Task {
            try await authorizer.handleChallenge(
                statusCode: 403, headers: stepUp403, endpoint: endpoint, operationKey: "tools/call:write",
                sentAuthorization: "Bearer at-older", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await first.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await waiting403.value }
        #expect(await delegate.callCount == 1)
        let preserved = try #require(storage.load(for: resource))
        #expect(preserved.value == "at-read")
        #expect(preserved.refreshToken == "rt-1")
    }

    @Test(
        "A cancelled cumulative-scope 401 for an empty-scoped token does not fail a narrower read waiter",
        .timeLimit(.minutes(2)))
    func cumulative401EmptyGrantFailureDoesNotBlockNarrowerReadWaiter() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-1",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let clock = OAuthFakeClock()
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage,
            monotonicNow: { clock.now() })

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        // First `/write` 401 refreshes expired `at-1 -> at-2` (empty-scoped).
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)

        // `/write` retries `at-2`, gets 401 again, confirms `at-2` lacks `files:read files:write`, and prompts.
        var entered = delegate.entered.makeAsyncIterator()
        let writeRetry = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-2", session: .shared)
        }
        _ = try #require(await entered.next())
        // Concurrent `/read` waiter carrying expired `at-1` only needs `files:read`.
        let readWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await writeRetry.value }
        // `/read` must retry with valid `at-2` rather than failing with `/write`'s cancellation.
        #expect(try await readWaiter.value == .retry)
        #expect(await delegate.callCount == 1)
    }

    @Test(
        "A concurrent 403 cancellation does not fail a 401 waiter whose refreshed empty-scoped token was never rejected",
        .timeLimit(.minutes(2)))
    func concurrent403FailureDoesNotPoisonWaiterForUnrejectedEmptyGrantRefresh() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-1",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let clock = OAuthFakeClock()
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage,
            monotonicNow: { clock.now() })

        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        // Request 1 (`/read`) refreshes expired `at-1 -> at-2` (`at-2` has not yet been sent or rejected).
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)

        // Request 2 (`/write` 403) enters the gate and prompts; concurrent Request 3 (`/read` 401) waits behind it.
        var entered = delegate.entered.makeAsyncIterator()
        let writeStepUp = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        _ = try #require(await entered.next())
        let readWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await writeStepUp.value }
        // Request 3 must retry with fresh `at-2` instead of inheriting Request 2's 403 cancellation.
        #expect(try await readWaiter.value == .retry)
        #expect(await delegate.callCount == 1)
    }

    @Test(
        "A narrower concurrent 401 waiter silently refreshes a preserved refresh token after a wider 401 cancels",
        .timeLimit(.minutes(2)))
    func narrowerConcurrent401WaiterSilentlyRefreshesPreservedTokenAfterWiderCancel() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-read-expired",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-read-fresh", tokenType: "Bearer", expiresIn: 3600, scope: "files:read",
            refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        var entered = delegate.entered.makeAsyncIterator()

        let widerTask = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: nil, session: .shared)
        }
        _ = try #require(await entered.next())

        let narrowerWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: nil, session: .shared)
        }
        // Enqueue `narrowerWaiter` strictly ahead of `widerWaiter` in FIFO gate order so we
        // verify the narrower silent refresh does not erase `lastChallengeError` for `widerWaiter`.
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let widerWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: nil, session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await widerTask.value }
        #expect(try await narrowerWaiter.value == .retry)
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await widerWaiter.value }
        #expect(await delegate.callCount == 1)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["refresh_token"])
        #expect(storage.load(for: resource)?.value == "at-read-fresh")
    }

    @Test(
        "A narrower waiter whose silent refresh fails with 400 invalid_grant inherits cancellation instead of re-prompting",
        .timeLimit(.minutes(2)))
    func narrowerWaiter400RefreshFailureInheritsCancellationWithoutReprompting() async throws {
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let write401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]

        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-read-expired",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-revoked",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        tokenClient.onRequest = { _, _ in
            throw OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 400, oauthError: "invalid_grant")
        }
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        var entered = delegate.entered.makeAsyncIterator()
        let widerTask = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: nil, session: .shared)
        }
        _ = try #require(await entered.next())
        let narrowerWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: nil, session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await widerTask.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await narrowerWaiter.value }
        #expect(await delegate.callCount == 1)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["refresh_token"])
    }

    @Test(
        "A narrower reuse waiter queued ahead of a wider waiter preserves cancellation",
        .timeLimit(.minutes(2)))
    func narrowerReuseWaiterAheadOfWiderWaiterPreservesCancellation() async throws {
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let write401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]

        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-read",
                expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        var entered = delegate.entered.makeAsyncIterator()
        let widerTask = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-read", session: .shared)
        }
        _ = try #require(await entered.next())
        let reuseWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: "Bearer at-older", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let widerWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-older", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await widerTask.value }
        #expect(try await reuseWaiter.value == .retry)
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await widerWaiter.value }
        #expect(await delegate.callCount == 1)
    }

    @Test(
        "A cancelled 403 step-up lets a concurrent 401 waiter silently refresh an expired token",
        .timeLimit(.minutes(2)))
    func cancelled403StepUpAllowsConcurrent401WaiterSilentRefresh() async throws {
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]

        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-read-expired",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-read-fresh", tokenType: "Bearer", expiresIn: 3600, scope: "files:read",
            refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        var entered = delegate.entered.makeAsyncIterator()
        let stepUp = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-read-expired", session: .shared)
        }
        _ = try #require(await entered.next())
        let readWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: "Bearer at-read-expired", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await stepUp.value }
        #expect(try await readWaiter.value == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["refresh_token"])
        #expect(storage.load(for: resource)?.value == "at-read-fresh")
    }

    @Test(
        "A transient 503 refresh failure is shared directly with concurrent 401 waiters without retrying",
        .timeLimit(.minutes(2)))
    func transient503RefreshFailureIsSharedDirectlyWithConcurrent401Waiter() async throws {
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]

        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-read-expired",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = OAuthGatedTokenClient(
            mode: .gatedFail(
                OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 503, oauthError: "unavailable")))
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        var entered = tokenClient.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await tokenClient.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: nil, session: .shared)
        }
        _ = try #require(await entered.next())
        let waiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: nil, session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await tokenClient.release()

        await #expect(throws: OAuthAuthorizationError.self) { _ = try await leader.value }
        await #expect(throws: OAuthAuthorizationError.self) { _ = try await waiter.value }
        #expect(await tokenClient.callCount == 1)
        #expect(storage.load(for: resource)?.refreshToken == "rt-1")
    }

    @Test(
        "Plain 403 Forbidden waiters return unhandled and 403 insufficient_scope waiters normalize scopes and ignore offline_access",
        .timeLimit(.minutes(2)))
    func waiting403ForbiddenReturnsUnhandledAnd403ScopesNormalize() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-read",
                expiresAt: Date().addingTimeInterval(3600),
                scopes: ["  files:read  "],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read", "offline_access"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: discovery,
            tokenClient: tokenClient,
            storage: storage)

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        let plain403: [String: String] = [:]
        // 403 insufficient_scope omitting `scope` falls back to PRM `["files:read", "offline_access"]`.
        let read403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope""#]
        var entered = delegate.entered.makeAsyncIterator()

        let writeTask = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-read", session: .shared)
        }
        _ = try #require(await entered.next())
        let plain403Waiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 403, headers: plain403, endpoint: endpoint, operationKey: "tools/call forbidden",
                sentAuthorization: "Bearer at-read", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let normalized403Waiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 403, headers: read403, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: "Bearer at-older", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await writeTask.value }
        #expect(try await plain403Waiter.value == .unhandled)
        #expect(try await normalized403Waiter.value == .retry)
        #expect(await delegate.callCount == 1)
    }

    @Test(
        "Multiple narrower 401 waiters coalesce on a 400 invalid_grant silent refresh without hammering the token endpoint",
        .timeLimit(.minutes(2)))
    func multipleNarrowerWaitersCoalesceOn400InvalidGrantSilentRefresh() async throws {
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let write401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]

        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-read-expired",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-revoked",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        tokenClient.onRequest = { _, _ in
            throw OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 400, oauthError: "invalid_grant")
        }
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        var entered = delegate.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: nil, session: .shared)
        }
        _ = try #require(await entered.next())
        let waiter1 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: nil, session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let waiter2 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: nil, session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await waiter1.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await waiter2.value }
        #expect(tokenClient.requestCallCount == 1)
        #expect(await delegate.callCount == 1)
    }

    @Test(
        "Multiple narrower 401 waiters coalesce on a 503 silent refresh without hammering the token endpoint",
        .timeLimit(.minutes(2)))
    func multipleNarrowerWaitersCoalesceOn503SilentRefresh() async throws {
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let write401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]

        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-read-expired",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        tokenClient.onRequest = { _, _ in
            throw OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 503, oauthError: "unavailable")
        }
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        var entered = delegate.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: nil, session: .shared)
        }
        _ = try #require(await entered.next())
        let waiter1 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: nil, session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let waiter2 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: nil, session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }
        await #expect(throws: OAuthAuthorizationError.self) { _ = try await waiter1.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await waiter2.value }
        #expect(tokenClient.requestCallCount == 1)
        #expect(await delegate.callCount == 1)
    }

    @Test(
        "A waiter rejecting an empty-scoped token still records confirmedRejectedScopes even after an earlier waiter clears allowsWaiterRefresh",
        .timeLimit(.minutes(2)))
    func waiterRecordsConfirmedRejectedScopesEvenAfterEarlierWaiterClearsAllowsWaiterRefresh() async throws {
        let clock = OAuthFakeClock()
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-1",
                expiresAt: Date().addingTimeInterval(3600),
                scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:write", "mail:read", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage,
            monotonicNow: { clock.now() })

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        let scopeless401 = ["WWW-Authenticate": "Bearer"]
        let mail401 = ["WWW-Authenticate": #"Bearer scope="mail:read""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)

        // Make subsequent silent refresh return 400 `invalid_grant` so Waiter 0 clears `allowsWaiterRefresh`.
        tokenClient.onRequest = { _, _ in
            throw OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 400, oauthError: "invalid_grant")
        }
        var entered = delegate.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-2", session: .shared)
        }
        _ = try #require(await entered.next())

        // FIFO: Waiter 0 (scopeless, fails refresh -> clears `allowsWaiterRefresh`),
        // Waiter 1 (`mail:read` with `at-2` -> must still record `mail:read`),
        // Waiter 2 (`mail:read` with stale `at-1` -> must see `mail:read` confirmed rejected and throw `Cancelled`).
        let waiter0 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: scopeless401, endpoint: endpoint, operationKey: "tools/call ping",
                sentAuthorization: "Bearer at-2", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let waiter1 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-2", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        let waiter2 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 3 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await waiter0.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await waiter1.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await waiter2.value }
        #expect(await delegate.callCount == 1)
    }

    @Test(
        "A transient 503 refresh leader failure does not poison confirmedRejectedScopes for a co-queued 401 waiter",
        .timeLimit(.minutes(2)))
    func transient503LeaderDoesNotPoisonConfirmedRejectedScopesForWaiter() async throws {
        let clock = OAuthFakeClock()
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-0", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-0", clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = OAuthGatedTokenClient(
            mode: .succeed(
                OAuthTokenResponse(
                    accessToken: "at-1", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-1")))
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage,
            monotonicNow: { clock.now() },
            emptyGrantRetryWindow: .seconds(30))

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        let scopeless401 = ["WWW-Authenticate": "Bearer"]
        // Refresh `at-0 -> at-1` on explicit-scope 401 so `refreshedEmptyGrant` is inside `immediateRetryDeadline`.
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-0", session: .shared) == .retry)

        // Now a scopeless 401 leader tries to refresh `at-1` and fails with transient 503 (`scopeUpgradeOnly == false`),
        // while a `files:read` waiter carrying `at-1` queues behind it.
        await tokenClient.setMode(
            .gatedFail(OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 503, oauthError: "unavailable")))
        var entered = tokenClient.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await tokenClient.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: scopeless401, endpoint: endpoint, operationKey: "tools/call ping",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        _ = try #require(await entered.next())
        let readWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await tokenClient.release()

        await #expect(throws: OAuthAuthorizationError.self) { _ = try await leader.value }
        await #expect(throws: OAuthAuthorizationError.self) { _ = try await readWaiter.value }

        // Once the AS recovers and the immediate retry window elapses, `files:read` must NOT have been
        // permanently poisoned into `confirmedRejectedScopes`: refreshing `at-1` for `files:read` must succeed silently.
        clock.advance(by: .seconds(31))
        await tokenClient.setMode(
            .succeed(
                OAuthTokenResponse(
                    accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-2")))
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        #expect(await delegate.capturedURLs.isEmpty)
        #expect(storage.load(for: resource)?.value == "at-2")
    }

    @Test(
        "A wave-1 caller arriving during a narrower waiter's 400 invalid_grant silent refresh coalesces without repeating refresh or re-prompting",
        .timeLimit(.minutes(2)))
    func wave1CallerCoalescesDuringWaiter400InvalidGrantSilentRefresh() async throws {
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let write401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]

        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-read-expired", expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-revoked", clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = OAuthGatedTokenClient(
            mode: .gatedFail(
                OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 400, oauthError: "invalid_grant")))
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        var delegateEntered = delegate.entered.makeAsyncIterator()
        var refreshEntered = tokenClient.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: nil, session: .shared)
        }
        _ = try #require(await delegateEntered.next())
        let waiter1 = Task {
            defer { Task { await tokenClient.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: nil, session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await delegate.release()
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }

        // Wait until Waiter 1 is actively awaiting `POST /token` inside `gate.run`, THEN spawn Caller 2.
        _ = try #require(await refreshEntered.next())
        let wave1Caller = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: nil, session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await tokenClient.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await waiter1.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await wave1Caller.value }
        #expect(await tokenClient.callCount == 1)
        #expect(await delegate.callCount == 1)
    }

    @Test(
        "A wave-1 caller arriving during a narrower waiter's 503 silent refresh coalesces without repeating refresh or re-prompting",
        .timeLimit(.minutes(2)))
    func wave1CallerCoalescesDuringWaiter503SilentRefresh() async throws {
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let write401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]

        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-read-expired", expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = OAuthGatedTokenClient(
            mode: .gatedFail(
                OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 503, oauthError: "unavailable")))
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        var delegateEntered = delegate.entered.makeAsyncIterator()
        var refreshEntered = tokenClient.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: nil, session: .shared)
        }
        _ = try #require(await delegateEntered.next())
        let waiter1 = Task {
            defer { Task { await tokenClient.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: nil, session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await delegate.release()
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }

        _ = try #require(await refreshEntered.next())
        let wave1Caller = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: nil, session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await tokenClient.release()

        await #expect(throws: OAuthAuthorizationError.self) { _ = try await waiter1.value }
        await #expect(throws: OAuthAuthorizationError.self) { _ = try await wave1Caller.value }
        #expect(await tokenClient.callCount == 1)
        #expect(await delegate.callCount == 1)
    }

    @Test(
        "A waiter 503 refresh failure does not poison confirmedRejectedScopes for sibling or wave-1 401 callers",
        .timeLimit(.minutes(2)))
    func waiter503RefreshFailureDoesNotPoisonConfirmedRejectedScopes() async throws {
        let clock = OAuthFakeClock()
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-0", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-0", clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = OAuthGatedTokenClient(
            mode: .succeed(
                OAuthTokenResponse(
                    accessToken: "at-1", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-1")))
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage,
            monotonicNow: { clock.now() },
            emptyGrantRetryWindow: .seconds(30))

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        let scopeless401 = ["WWW-Authenticate": "Bearer"]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-0", session: .shared) == .retry)

        await tokenClient.setMode(
            .gatedFail(OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 503, oauthError: "unavailable")))
        var delegateEntered = delegate.entered.makeAsyncIterator()
        var refreshEntered = tokenClient.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        _ = try #require(await delegateEntered.next())

        // Wave-0 Waiter 1 (scopeless) throws 503; Wave-0 Waiter 2 (`files:read`) and Wave-1 Caller (`files:read`)
        // must NOT poison `files:read` into `confirmedRejectedScopes`.
        let scopelessWaiter = Task {
            defer { Task { await tokenClient.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: scopeless401, endpoint: endpoint, operationKey: "tools/call ping",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let readWave0Waiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await delegate.release()
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }

        _ = try #require(await refreshEntered.next())
        let readWave1Caller = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await tokenClient.release()

        await #expect(throws: OAuthAuthorizationError.self) { _ = try await scopelessWaiter.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await readWave0Waiter.value }
        await #expect(throws: OAuthAuthorizationError.self) { _ = try await readWave1Caller.value }

        // After the AS recovers and the 30s window elapses, `files:read` must still refresh silently.
        clock.advance(by: .seconds(31))
        await tokenClient.setMode(
            .succeed(
                OAuthTokenResponse(
                    accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-2")))
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        #expect(await delegate.callCount == 1)
        #expect(storage.load(for: resource)?.value == "at-2")
    }

    @Test(
        "A coalesced 403 insufficient_scope waiter records confirmedRejectedScopes for sibling 401 waiters",
        .timeLimit(.minutes(2)))
    func coalesced403WaiterRecordsConfirmedRejectedScopesForSibling401Waiters() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-empty",
                expiresAt: Date().addingTimeInterval(3600),
                scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:write", "mail:read", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        let mail403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="mail:read""#]
        let mail401 = ["WWW-Authenticate": #"Bearer scope="mail:read""#]
        var entered = delegate.entered.makeAsyncIterator()

        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-empty", session: .shared)
        }
        _ = try #require(await entered.next())

        // Waiter 1 (403 `mail:read`) records `mail:read` on `at-empty`; Waiter 2 (stale 401 `mail:read`)
        // and Waiter 3 (same-token 401 `mail:read`) must both throw `Cancelled` without retrying or refreshing.
        let mail403Waiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 403, headers: mail403, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-empty", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let staleMail401Waiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-older", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        let sameTokenMail401Waiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-empty", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 3 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await mail403Waiter.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await staleMail401Waiter.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) {
            _ = try await sameTokenMail401Waiter.value
        }
        #expect(tokenClient.capturedRequests.isEmpty)
        #expect(await delegate.callCount == 1)
    }

    @Test(
        "A waiter silent refresh returning a short-TTL or same-value token does not amplify refreshes across sibling waiters",
        .timeLimit(.minutes(2)))
    func waiterSilentRefreshDoesNotAmplifyOnShortTTLOrSameValueToken() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-read-expired",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        // Short TTL (20s <= 30s default skew) makes `canReuseStored` false on subsequent waiters.
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-short", tokenType: "Bearer", expiresIn: 20, scope: "files:read", refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        var entered = delegate.entered.makeAsyncIterator()

        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: nil, session: .shared)
        }
        _ = try #require(await entered.next())
        let waiter1 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: nil, session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let waiter2 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read_file",
                sentAuthorization: nil, session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }
        #expect(try await waiter1.value == .retry)
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await waiter2.value }
        #expect(tokenClient.requestCallCount == 1)
    }

    @Test(
        "An idempotent same-value waiter silent refresh does not let a second pre-refresh waiter poison confirmedRejectedScopes",
        .timeLimit(.minutes(2)))
    func sameValueWaiterRefreshClearsScopeUpgradeOnly() async throws {
        let clock = OAuthFakeClock()
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(-60), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        // Idempotent AS returns the exact same access_token value `"at-1"` with a fresh TTL.
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-1", tokenType: "Bearer", expiresIn: 3600, scope: "", refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(
                scopesSupported: ["files:read", "mail:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage,
            monotonicNow: { clock.now() })

        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        let mail401 = ["WWW-Authenticate": #"Bearer scope="mail:read""#]

        var delegateEntered = delegate.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: endpoint, operationKey: "tools/call write",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        _ = try #require(await delegateEntered.next())

        let readWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })

        let mailWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })

        await delegate.release()
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }
        #expect(try await readWaiter.value == .retry)
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await mailWaiter.value }
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["refresh_token"])

        // After the 30s immediate retry window elapses, `mail:read` must NOT be poisoned in
        // `confirmedRejectedScopes`, so a follow-up 401 silently refreshes `rt-2`.
        clock.advance(by: .seconds(31))
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-3", tokenType: "Bearer", expiresIn: 3600, scope: "", refreshToken: "rt-3")
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        #expect(
            tokenClient.capturedRequests.map { $0.parameters["grant_type"] }
                == ["refresh_token", "refresh_token"])
        #expect(await delegate.callCount == 1)
    }

    @Test(
        "A coalesced 403 insufficient_scope waiter during a PRM key change records confirmedRejectedScopes on pendingSuperseded for sibling 401 waiters",
        .timeLimit(.minutes(2)))
    func coalesced403WaiterRecordsConfirmedRejectedScopesOnPendingSuperseded() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let oldResource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let newResource = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-empty", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: oldResource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:write", "mail:read", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: newResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:write", "mail:read"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: discovery,
            tokenClient: tokenClient,
            storage: storage)

        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        let mail403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="mail:read""#]
        let mail401 = ["WWW-Authenticate": #"Bearer scope="mail:read""#]

        var delegateEntered = delegate.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: endpoint, operationKey: "tools/call write",
                sentAuthorization: "Bearer at-empty", session: .shared)
        }
        _ = try #require(await delegateEntered.next())

        let mail403Waiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 403, headers: mail403, endpoint: endpoint, operationKey: "tools/call mail403",
                sentAuthorization: "Bearer at-empty", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })

        let mail401Waiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: endpoint, operationKey: "tools/call mail401",
                sentAuthorization: "Bearer at-empty", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })

        await delegate.release()
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await mail403Waiter.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await mail401Waiter.value }
        #expect(tokenClient.capturedRequests.isEmpty)
        #expect(storage.load(for: oldResource)?.refreshToken == "rt-1")
    }

    @Test(
        "A wave-1 caller arriving during a short-TTL waiter silent refresh coalesces without amplifying refresh",
        .timeLimit(.minutes(2)))
    func wave1CallerCoalescesDuringShortTTLWaiterSilentRefreshWithoutAmplification() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(-60), scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = OAuthGatedTokenClient(
            mode: .gatedSucceed(
                OAuthTokenResponse(
                    accessToken: "at-short", tokenType: "Bearer", expiresIn: 10,
                    scope: "files:read", refreshToken: "rt-2")))
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        var delegateEntered = delegate.entered.makeAsyncIterator()
        var refreshEntered = tokenClient.entered.makeAsyncIterator()

        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        _ = try #require(await delegateEntered.next())

        let wave0Waiter = Task {
            defer { Task { await tokenClient.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read0",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await delegate.release()
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }

        _ = try #require(await refreshEntered.next())
        let wave1Caller = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read1",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await tokenClient.release()

        #expect(try await wave0Waiter.value == .retry)
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await wave1Caller.value }
        #expect(await tokenClient.grantTypes == ["refresh_token"])
        #expect(await delegate.callCount == 1)
    }

    @Test(
        "A wave-1 caller arriving during an idempotent same-value empty-scoped waiter refresh coalesces without poisoning confirmedRejectedScopes",
        .timeLimit(.minutes(2)))
    func wave1CallerCoalescesDuringSameValueEmptyScopedWaiterRefreshWithoutScopePoisoning() async throws {
        let clock = OAuthFakeClock()
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(-60), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = OAuthGatedTokenClient(
            mode: .gatedSucceed(
                OAuthTokenResponse(
                    accessToken: "at-1", tokenType: "Bearer", expiresIn: 3600,
                    scope: "", refreshToken: "rt-2")))
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(
                scopesSupported: ["files:read", "mail:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage,
            monotonicNow: { clock.now() },
            emptyGrantRetryWindow: .seconds(30))

        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        let mail401 = ["WWW-Authenticate": #"Bearer scope="mail:read""#]
        var delegateEntered = delegate.entered.makeAsyncIterator()
        var refreshEntered = tokenClient.entered.makeAsyncIterator()

        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: endpoint, operationKey: "tools/call write",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        _ = try #require(await delegateEntered.next())

        let wave0Waiter = Task {
            defer { Task { await tokenClient.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await delegate.release()
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }

        _ = try #require(await refreshEntered.next())
        let wave1MailCaller = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await tokenClient.release()

        #expect(try await wave0Waiter.value == .retry)
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await wave1MailCaller.value }
        #expect(await delegate.callCount == 1)

        // Past the 30s retry window, `mail:read` must NOT be poisoned and refreshes silently.
        clock.advance(by: .seconds(31))
        await tokenClient.setMode(
            .succeed(
                OAuthTokenResponse(
                    accessToken: "at-3", tokenType: "Bearer", expiresIn: 3600,
                    scope: "", refreshToken: "rt-3")))
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        #expect(await tokenClient.grantTypes == ["refresh_token", "refresh_token"])
        #expect(await delegate.callCount == 1)
    }

    @Test(
        "Covered wave-1 callers reuse an unexpired replacement token from a waiter refresh while wider wave-1 callers coalesce",
        .timeLimit(.minutes(2)))
    func wave1CallersReuseCoveredReplacementAndCoalesceWiderScopeDuringWaiterRefresh() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(-60), scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = OAuthGatedTokenClient(
            mode: .gatedSucceed(
                OAuthTokenResponse(
                    accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600,
                    scope: "files:read", refreshToken: "rt-2")))
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        var delegateEntered = delegate.entered.makeAsyncIterator()
        var refreshEntered = tokenClient.entered.makeAsyncIterator()

        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        _ = try #require(await delegateEntered.next())

        let wave0Waiter = Task {
            defer { Task { await tokenClient.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read0",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await delegate.release()
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }

        _ = try #require(await refreshEntered.next())
        let wave1ReadCaller = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read1",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let wave1WriteCaller = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write1",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await tokenClient.release()

        #expect(try await wave0Waiter.value == .retry)
        #expect(try await wave1ReadCaller.value == .retry)
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await wave1WriteCaller.value }
        #expect(await tokenClient.grantTypes == ["refresh_token"])
        #expect(await delegate.callCount == 1)
    }

    @Test(
        "A wave-1 caller arriving during a waiter's 400 invalid_grant silent refresh coalesces and preserves empty-grant rejection tracking for stale-token siblings",
        .timeLimit(.minutes(2)))
    func waiter400FailedRefreshCoalescesWave1AndPreservesEmptyGrantTracking() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-0", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-0", clientID: "my-client"),
            for: resource)
        let clock = OAuthFakeClock()
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = OAuthGatedTokenClient(
            mode: .succeed(
                OAuthTokenResponse(
                    accessToken: "at-1", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-1")))
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage,
            monotonicNow: { clock.now() })

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        let scopeless401 = ["WWW-Authenticate": "Bearer"]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write",
                sentAuthorization: "Bearer at-0", session: .shared) == .retry)

        await tokenClient.setMode(
            .gatedFail(OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 400, oauthError: "invalid_grant")))
        var delegateEntered = delegate.entered.makeAsyncIterator()
        var refreshEntered = tokenClient.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        _ = try #require(await delegateEntered.next())

        let scopelessWaiter = Task {
            defer { Task { await tokenClient.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: scopeless401, endpoint: endpoint, operationKey: "tools/call ping",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let readWave0Waiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read0",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await delegate.release()
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }

        _ = try #require(await refreshEntered.next())
        // Wave-1 stale-token caller carrying `at-0` for `files:read` must coalesce and see
        // `files:read` confirmed rejected on unchanged `at-1`, instead of reusing `at-1` or re-prompting.
        let readWave1StaleCaller = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read1",
                sentAuthorization: "Bearer at-0", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await tokenClient.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await scopelessWaiter.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await readWave0Waiter.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await readWave1StaleCaller.value }
        #expect(await tokenClient.callCount == 2)
        #expect(await delegate.callCount == 1)
    }

    @Test(
        "An unexpired empty-scoped token whose leader refresh is ineligible still tracks sibling rejections without allowing waiter refresh",
        .timeLimit(.minutes(2)))
    func ineligibleLeaderRefreshStillTracksSiblingEmptyGrantRejections() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-0", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-0", clientID: "dyn-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-1", tokenType: "Bearer", expiresIn: 3600, scope: "", refreshToken: "rt-1")
        let registrar = MockClientRegistrar()
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "dyn-client",
                clientSecret: nil,
                tokenEndpointAuthMethod: "none",
                clientSecretExpiresAt: nil),
            updatedAuthentication: .publicClient(clientID: "dyn-client")
        )
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:write", "mail:read", "offline_access"])
        var config = OAuthConfiguration.authorizationCode(
            authentication: .dynamicRegistration,
            redirectURI: redirectURI, delegate: delegate)
        config.requestsOfflineAccess = true
        let clock = OAuthFakeClock()
        let authorizer = OAuthAuthorizer(
            configuration: config, tokenStorage: storage, urlValidator: OAuthURLPolicy(),
            discoveryClient: discovery, tokenEndpointClient: tokenClient,
            clientRegistrar: registrar, authCodeFlow: AuthorizationCodeFlow(),
            monotonicNow: { clock.now() })

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        let mail401 = ["WWW-Authenticate": #"Bearer scope="mail:read""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write",
                sentAuthorization: "Bearer at-0", session: .shared) == .retry)
        // Simulate a relaunched DCR token without `clientID`, so `resolveRefreshAuthentication`
        // returns `.ineligible` while `at-1` is unexpired inside its `immediateRetryDeadline`.
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: nil),
            for: resource)

        var entered = delegate.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        _ = try #require(await entered.next())

        // FIFO: Scopeless waiter (proves `allowsWaiterRefresh == false` even though leader registered `dyn-client`),
        // Waiter 1 (`mail:read`, `at-1`) must record `mail:read` without refreshing, and
        // Waiter 2 (`mail:read`, stale `at-0`) must see `mail:read` confirmed rejected and throw `Cancelled`.
        let scopeless401 = ["WWW-Authenticate": "Bearer"]
        let scopelessWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: scopeless401, endpoint: endpoint, operationKey: "tools/call ping",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let mailWaiter1 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: endpoint, operationKey: "tools/call mail1",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        let mailWaiter2 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: endpoint, operationKey: "tools/call mail2",
                sentAuthorization: "Bearer at-0", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 3 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await scopelessWaiter.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await mailWaiter1.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await mailWaiter2.value }
        #expect(tokenClient.capturedRequests.count == 1)
        #expect(storage.load(for: resource)?.value == "at-1")
    }

    @Test(
        "A coalesced 401 waiter skips an unattributed stored token that is locally refresh-ineligible without burning allowsWaiterRefresh",
        .timeLimit(.minutes(2)))
    func coalescedWaiterSkipsRefreshIneligibleUnattributedStoredToken() async throws {
        let storage = OAuthSwappingStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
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
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient,
            storage: storage)

        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        var entered = delegate.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: endpoint, operationKey: "tools/call write",
                sentAuthorization: "Bearer at-good", session: .shared)
        }
        _ = try #require(await entered.next())

        // Shared storage holds an unattributed (`authorizationServer: nil`) expired refreshable token
        // when Waiter 1 loads (passes `isEligibleSuperseded`, but `resolveRefreshAuthentication` returns nil),
        // then swaps back to `authenticToken` before Waiter 2 loads.
        try await storage.save(
            OAuthAccessToken(
                value: "at-unattributed", expiresAt: Date().addingTimeInterval(-60), scopes: ["files:read"],
                authorizationServer: nil, refreshToken: "rt-unattributed", clientID: "my-client"),
            for: resource)
        await storage.armSwap(afterLoad: 1, resource: resource, replacement: authenticToken)

        let waiter1 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read1",
                sentAuthorization: "Bearer at-good", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let waiter2 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: endpoint, operationKey: "tools/call read2",
                sentAuthorization: "Bearer at-good", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await waiter1.value }
        #expect(try await waiter2.value == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["refresh_token"] } == ["rt-good"])
    }
}
#endif
