#if HTTPClient
@preconcurrency import Foundation
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@Suite("OAuthAuthorizer empty-grant rejection tracking")
struct OAuthEmptyGrantTrackingTests {
    private let endpoint = OAuthTestFixtures.endpoint
    private let challenge = OAuthTestFixtures.challenge

    @Test("A repeated explicit-scope 401 against a freshly refreshed empty-scoped token falls through to re-authorization")
    func emptyScopedTokenReachesReauthAfterRepeatedExplicitScope401() async throws {
        let clock = OAuthFakeClock()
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
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage,
            monotonicNow: { clock.now() })

        let writeChallenge = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        // Attempt 1 refreshes omitting wire `scope` (RFC 6749 §6).
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: writeChallenge, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(tokenClient.capturedRequests.count == 1)
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(tokenClient.capturedParameters?["scope"] == nil)
        #expect(await delegate.capturedURLs.isEmpty)

        // Attempt 2: the freshly refreshed empty-scoped token is still rejected with `scope="files:write"`,
        // so it must skip refresh and fall through to authorization_code instead of looping on refresh.
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-3", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-2")
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: writeChallenge, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(tokenClient.capturedRequests.count == 2)
        #expect(tokenClient.capturedParameters?["grant_type"] == "authorization_code")
        #expect(OAuthTestFixtures.scopes(tokenClient.capturedParameters?["scope"]) == ["files:write", "offline_access"])
        #expect(await delegate.capturedURLs.count == 1)
        let stored = try #require(storage.load(for: resource))
        #expect(stored.value == "at-3")
        #expect(stored.scopes == ["files:write", "offline_access"])
        #expect(stored.refreshToken == "rt-2")
    }

    @Test("An empty-scoped token refreshed inside expiry skew or proactively refreshes again instead of forcing re-auth")
    func emptyScopedTokenWithinExpirySkewOrProactiveStillRefreshes() async throws {
        // Case A: token refreshed with expiresIn inside the 30s expiry skew, so authorizationHeaders omits it.
        let storageA = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storageA.save(
            OAuthAccessToken(
                value: "at-1",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegateA = OAuthAuthorizationURLCapture()
        let tokenClientA = MockTokenClient()
        tokenClientA.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 15, scope: nil, refreshToken: "rt-2")
        let clockA = OAuthFakeClock()
        let authorizerA = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegateA, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClientA, storage: storageA,
            monotonicNow: { clockA.now() })

        #expect(
            try await authorizerA.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        tokenClientA.tokenResponse = OAuthTokenResponse(
            accessToken: "at-3", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        // `at-2` is within the 30s skew so `authorizationHeaders` withheld it (`sentAuthorization: nil`).
        #expect(
            try await authorizerA.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil,
                sentAuthorization: nil, session: .shared) == .retry)
        #expect(await delegateA.capturedURLs.isEmpty)
        #expect(tokenClientA.capturedRequests.map { $0.parameters["grant_type"] } == ["refresh_token", "refresh_token"])
        #expect(storageA.load(for: resource)?.value == "at-3")

        // Case B: proactive `prepare` refreshes empty-scoped token; later explicit-scope 401 still refreshes once.
        let storageB = InMemoryOAuthTokenStorage()
        let delegateB = OAuthAuthorizationURLCapture()
        let tokenClientB = MockTokenClient()
        tokenClientB.tokenResponse = OAuthTokenResponse(
            accessToken: "at-init", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-1")
        let authorizerB = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegateB, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClientB, storage: storageB)
        #expect(
            try await authorizerB.handleChallenge(
                statusCode: 401, headers: ["WWW-Authenticate": "Bearer"], endpoint: endpoint, operationKey: nil,
                session: .shared))
        storageB.save(
            OAuthAccessToken(
                value: "at-expiring",
                expiresAt: Date().addingTimeInterval(30),
                scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        tokenClientB.tokenResponse = OAuthTokenResponse(
            accessToken: "at-proactive", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        try await authorizerB.prepare(for: endpoint, session: .shared)
        #expect(storageB.load(for: resource)?.value == "at-proactive")

        tokenClientB.tokenResponse = OAuthTokenResponse(
            accessToken: "at-recovered", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        #expect(
            try await authorizerB.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-proactive", session: .shared) == .retry)
        #expect(await delegateB.capturedURLs.count == 1)
        #expect(tokenClientB.capturedParameters?["grant_type"] == "refresh_token")
        #expect(storageB.load(for: resource)?.value == "at-recovered")
    }

    @Test("An empty-scoped token without expires_in refreshes again after the immediate retry window elapses")
    func emptyScopedTokenWithoutExpiresInRefreshesAgainAfterRetryWindowElapses() async throws {
        let clock = OAuthFakeClock()
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-1",
                expiresAt: nil,
                scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: nil, scope: nil, refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient, storage: storage,
            monotonicNow: { clock.now() },
            emptyGrantRetryWindow: .seconds(30))

        // First 401 refreshes `at-1 -> at-2` with no `expires_in` and empty scopes.
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)

        // Advance past the immediate retry window (e.g. token worked and later expired server-side).
        clock.advance(by: .seconds(31))

        // Later explicit-scope 401 on `at-2` must refresh silently rather than forcing interactive re-auth.
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-3", tokenType: "Bearer", expiresIn: nil, scope: nil, refreshToken: nil)
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-2", session: .shared) == .retry)
        #expect(await delegate.capturedURLs.isEmpty)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["refresh_token", "refresh_token"])
        let stored = try #require(storage.load(for: resource))
        #expect(stored.value == "at-3")
        #expect(stored.refreshToken == "rt-2")
    }

    @Test(
        "Unchallenged responses inside the immediate retry window do not disarm the empty-grant loop-breaker, and confirmed rejections persist for supersets",
        .timeLimit(.minutes(2)))
    func confirmedRejectedEmptyGrantPersistsPastWindowAndBlocksSupersetWaiters() async throws {
        let clock = OAuthFakeClock()
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: nil, scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage,
            monotonicNow: { clock.now() },
            emptyGrantRetryWindow: .seconds(30))

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        let readWrite401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]

        // Refresh `at-1 -> at-2` on explicit-scope 401.
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint,
                operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        // Sending `at-2` and observing an unrelated unchallenged response inside the retry window must not disarm it.
        _ = try await authorizer.authorizationHeaders(for: endpoint, method: "POST")
        await authorizer.didReceiveResponse(headers: [:], for: endpoint)

        // Immediate retry of `at-2` confirms `files:write` rejected; a concurrent strict-superset waiter
        // requiring `files:read files:write` must share cancellation without re-prompting.
        var entered = delegate.entered.makeAsyncIterator()
        let retry = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint,
                operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-2", session: .shared)
        }
        _ = try #require(await entered.next())
        let supersetWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: readWrite401, endpoint: endpoint,
                operationKey: "tools/call write_all",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await retry.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await supersetWaiter.value }
        #expect(await delegate.callCount == 1)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["refresh_token"])

        // Even after the immediate retry window elapses, confirmed rejection of `files:write` still blocks
        // refreshing `at-2` for `files:read files:write` while `at-2` remains unexpired.
        clock.advance(by: .seconds(60))
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: readWrite401, endpoint: endpoint,
                operationKey: "tools/call write_all",
                sentAuthorization: "Bearer at-2", session: .shared)
        }
        #expect(await delegate.callCount == 2)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["refresh_token"])
    }

    @Test("A refresh whose response clears previously non-empty scopes breaks an explicit-scope 401 loop on retry")
    func refreshClearingPreviouslyNonEmptyScopesBreaksExplicit401Loop() async throws {
        let clock = OAuthFakeClock()
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-1",
                expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        // AS narrows/clears all scopes on refresh with an explicit empty `scope: ""`.
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: "", refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient, storage: storage,
            monotonicNow: { clock.now() })

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        #expect(storage.load(for: resource)?.scopes == [])

        // Retry with `at-2` gets 401 again: must fall straight through to `authorization_code` without refreshing again.
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-3", tokenType: "Bearer", expiresIn: 3600, scope: "files:read", refreshToken: "rt-3")
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-2", session: .shared) == .retry)
        #expect(await delegate.capturedURLs.count == 1)
        #expect(
            tokenClient.capturedRequests.map { $0.parameters["grant_type"] }
                == ["refresh_token", "authorization_code"])
        #expect(storage.load(for: resource)?.value == "at-3")
    }

    @Test("A freshly refreshed empty-scoped token rejected for disjoint scopes breaks the loop without ping-pong refreshing")
    func freshlyRefreshedEmptyGrantBreaksLoopOnDisjointScopes() async throws {
        let clock = OAuthFakeClock()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["calendar:read", "mail:read", "offline_access"]),
            tokenClient: tokenClient, storage: storage,
            monotonicNow: { clock.now() })

        // Task A refreshes for `calendar:read`, Task B retries `at-2` and gets `mail:read`.
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401,
                headers: ["WWW-Authenticate": #"Bearer scope="calendar:read""#],
                endpoint: endpoint, operationKey: "tools/call calendar",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)

        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-3", tokenType: "Bearer", expiresIn: 3600, scope: "mail:read", refreshToken: "rt-3")
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401,
                headers: ["WWW-Authenticate": #"Bearer scope="mail:read""#],
                endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-2", session: .shared) == .retry)
        #expect(await delegate.capturedURLs.count == 1)
        #expect(
            tokenClient.capturedRequests.map { $0.parameters["grant_type"] }
                == ["refresh_token", "authorization_code"])
    }

    @Test("A freshly refreshed empty-scoped token rejected for narrowed scopes breaks the loop without ping-pong refreshing")
    func freshlyRefreshedEmptyGrantBreaksLoopOnNarrowedScopes() async throws {
        let clock = OAuthFakeClock()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage,
            monotonicNow: { clock.now() })

        // Server narrows retry 401 from cumulative `files:read files:write` to `files:write`.
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401,
                headers: ["WWW-Authenticate": #"Bearer scope="files:read files:write""#],
                endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)

        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-3", tokenType: "Bearer", expiresIn: 3600, scope: "files:write", refreshToken: "rt-3")
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401,
                headers: ["WWW-Authenticate": #"Bearer scope="files:write""#],
                endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-2", session: .shared) == .retry)
        #expect(await delegate.capturedURLs.count == 1)
        #expect(
            tokenClient.capturedRequests.map { $0.parameters["grant_type"] }
                == ["refresh_token", "authorization_code"])
    }

    @Test(
        "A silent refresh of an empty-scoped grant inherits confirmedRejectedScopes so wider waiters still share cancellation",
        .timeLimit(.minutes(2)))
    func silentRefreshInheritsConfirmedRejectedScopesForEmptyGrant() async throws {
        let clock = OAuthFakeClock()
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-0",
                expiresAt: Date().addingTimeInterval(3600),
                scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-0",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-1", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-1")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage,
            monotonicNow: { clock.now() })

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        let scopeless401 = ["WWW-Authenticate": "Bearer"]
        // First 401 refreshes `at-0 -> at-1` (empty-scoped, inside immediate retry window).
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-0", session: .shared) == .retry)

        // Leader confirms `at-1` rejected for `files:write` and suspends on user sign-in.
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-2")
        var entered = delegate.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        _ = try #require(await entered.next())

        // Waiter 1 (scopeless 401) queues strictly ahead of Waiter 2 (`files:write`).
        let scopelessWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: scopeless401, endpoint: endpoint, operationKey: "tools/call ping",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let widerWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }
        #expect(try await scopelessWaiter.value == .retry)
        // `at-2` inherited `confirmedRejectedScopes = [["files:write"]]`, so `widerWaiter` must throw
        // `Cancelled` instead of returning `.retry` and triggering a second prompt.
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await widerWaiter.value }
        #expect(await delegate.callCount == 1)
        #expect(storage.load(for: resource)?.value == "at-2")
    }

    @Test(
        "A waiter rejecting an empty-scoped refreshed token records confirmedRejectedScopes for sibling waiters",
        .timeLimit(.minutes(2)))
    func waiterEmptyGrantRejectionRecordsConfirmedRejectedScopesForSiblingWaiter() async throws {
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
            tokenClient: tokenClient, storage: storage,
            monotonicNow: { clock.now() })

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        let mail401 = ["WWW-Authenticate": #"Bearer scope="mail:read""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)

        var entered = delegate.entered.makeAsyncIterator()
        let leader = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-2", session: .shared)
        }
        _ = try #require(await entered.next())

        // Waiter 1 carried `at-2` and was rejected for `mail:read`; Waiter 2 carried stale `at-1` for `mail:read`.
        let mailWaiterWithAt2 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-2", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let mailWaiterWithAt1 = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await mailWaiterWithAt2.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await mailWaiterWithAt1.value }
        #expect(await delegate.callCount == 1)
    }

    @Test("Confirmed rejected scopes on an empty-scoped grant still skip refresh after token expiry")
    func confirmedRejectedScopesSkipRefreshEvenAfterTokenExpires() async throws {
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
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage,
            monotonicNow: { clock.now() })

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)

        // Confirm `files:write` rejected on `at-2`, then cancel re-authorization.
        await delegate.release()
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-2", session: .shared)
        }
        #expect(tokenClient.requestCallCount == 1)

        // Now `at-2` enters expiry skew / expires: a subsequent `files:write` 401 must still skip
        // a doomed refresh of the same grant and go straight to re-authorization.
        storage.save(
            OAuthAccessToken(
                value: "at-2",
                expiresAt: Date().addingTimeInterval(-10),
                scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-2",
                clientID: "my-client"),
            for: resource)
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-2", session: .shared)
        }
        #expect(tokenClient.requestCallCount == 1)
        #expect(await delegate.callCount == 2)
    }

    @Test("A short-TTL empty-scoped token rejected inside the 30-second client skew window still breaks the immediate retry loop")
    func shortTTLEmptyGrantInsideClientSkewStillBreaksImmediateRetryLoop() async throws {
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
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        // Issued with 20s remaining (inside 30s client skew, but not yet expired on the server: `isExpired(skew: .zero) == false`).
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 20, scope: nil, refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage,
            monotonicNow: { clock.now() })

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)

        // Immediate retry where `at-2` was actually sent (`sentAuthorization == "Bearer at-2"`) must break
        // the loop and fall through to `authorization_code` instead of looping on `refresh_token`.
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-3", tokenType: "Bearer", expiresIn: 3600, scope: "files:write", refreshToken: "rt-3")
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-2", session: .shared) == .retry)
        #expect(await delegate.capturedURLs.count == 1)
        #expect(
            tokenClient.capturedRequests.map { $0.parameters["grant_type"] }
                == ["refresh_token", "authorization_code"])
    }

    @Test("Confirmed rejected scopes on an empty-scoped grant evict oldest entries past the 64-set cap")
    func confirmedRejectedScopesEvictOldestPastCap() async throws {
        let clock = OAuthFakeClock()
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: nil, scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        await delegate.release()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: nil, scope: nil, refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["s0", "offline_access"]),
            tokenClient: tokenClient, storage: storage,
            monotonicNow: { clock.now() },
            emptyGrantRetryWindow: .seconds(30))

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: ["WWW-Authenticate": #"Bearer scope="s0""#],
                endpoint: endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)

        // Confirm 65 distinct incomparable scopes (`s0`...`s64`) inside the immediate retry window.
        for i in 0...64 {
            await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) {
                _ = try await authorizer.handleChallenge(
                    statusCode: 401, headers: ["WWW-Authenticate": #"Bearer scope="s\#(i)""#],
                    endpoint: endpoint, operationKey: nil,
                    sentAuthorization: "Bearer at-2", session: .shared)
            }
        }
        #expect(tokenClient.requestCallCount == 1)

        // Advance past the immediate retry window: newest (`s64`) is still confirmed rejected,
        // while the oldest (`s0`) was evicted by FIFO cap and allows silent refresh.
        clock.advance(by: .seconds(31))
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: ["WWW-Authenticate": #"Bearer scope="s64""#],
                endpoint: endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-2", session: .shared)
        }
        #expect(tokenClient.requestCallCount == 1)

        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-3", tokenType: "Bearer", expiresIn: nil, scope: nil, refreshToken: "rt-3")
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: ["WWW-Authenticate": #"Bearer scope="s0""#],
                endpoint: endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-2", session: .shared) == .retry)
        #expect(tokenClient.requestCallCount == 2)
        #expect(storage.load(for: resource)?.value == "at-3")
    }

    @Test(
        "An explicit 403 insufficient_scope on an empty-scoped token records confirmedRejectedScopes for concurrent 401 waiters",
        .timeLimit(.minutes(2)))
    func explicit403OnEmptyScopedTokenRecordsConfirmedRejectedScopesFor401Waiters() async throws {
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
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        var entered = delegate.entered.makeAsyncIterator()

        let leader403 = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-empty", session: .shared)
        }
        _ = try #require(await entered.next())

        // Both a stale-token 401 waiter (`at-older`) and a same-token 401 waiter (`at-empty`) for `files:write`
        // must inherit `Cancelled` without retrying `at-empty` or burning `rt-1`.
        let stale401Waiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-older", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let sameToken401Waiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-empty", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await leader403.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await stale401Waiter.value }
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await sameToken401Waiter.value }
        #expect(tokenClient.capturedRequests.isEmpty)
        #expect(await delegate.callCount == 1)
    }

    @Test("A 403 insufficient_scope records confirmedRejectedScopes even when maximumScopeUpgradeAttempts is exhausted")
    func explicit403RecordsConfirmedRejectedScopesWhenScopeUpgradeBudgetExhausted() async throws {
        // Budget exhausted (`maximumScopeUpgradeAttempts == 1`): second 403 on newly acquired empty-scoped
        // `at-2` returns `.unhandled`, yet still records `files:write` so a later 401 does not burn `rt-2`.
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: "", refreshToken: "rt-2")
        var config = OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true)
        config.authorizationLimits.maximumScopeUpgradeAttempts = 1
        let authorizer = OAuthTestFixtures.authorizer(
            config,
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        // Attempt budget exhausted: returns `.unhandled`, yet records `files:write` rejected on `at-2`.
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-2", session: .shared) == .unhandled)

        // Subsequent 401 for `files:write` must skip refresh on `rt-2` and go straight to `authorization_code`.
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-3", tokenType: "Bearer", expiresIn: 3600, scope: "files:write", refreshToken: "rt-3")
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-2", session: .shared) == .retry)
        #expect(
            tokenClient.capturedRequests.map { $0.parameters["grant_type"] }
                == ["authorization_code", "authorization_code"])
    }

    @Test("A 403 insufficient_scope records confirmedRejectedScopes on a Bearer empty-scoped token even when PRM flips DPoP requirement on")
    func explicit403RecordsConfirmedRejectedScopesWhenPRMFlipsDPoPOn() async throws {
        // Client with DPoP holding a Bearer empty-scoped token whose `files:write` is confirmed rejected
        // by a cancelled 403 still skips refresh when PRM flips `dpopBoundAccessTokensRequired = true`.
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-bearer", tokenType: .bearer, expiresAt: Date().addingTimeInterval(3600),
                scopes: [], authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: resource)
        let delegate = OAuthToggleDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:write"],
            dpopBoundAccessTokensRequired: true)
        var config = OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true)
        config.dpop = dpop
        let authorizer = OAuthTestFixtures.authorizer(
            config, discovery: discovery, tokenClient: tokenClient, storage: storage)

        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        let write401 = ["WWW-Authenticate": #"Bearer scope="files:write""#]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-bearer", session: .shared)
        }

        await delegate.setShouldCancel(false)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-dpop", tokenType: "DPoP", expiresIn: 3600, scope: "files:write", refreshToken: "rt-2")
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: endpoint, operationKey: "tools/call write_file",
                sentAuthorization: "Bearer at-bearer", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["authorization_code"])
    }

    @Test("A stale 403 insufficient_scope for a superseded token does not clobber confirmedRejectedScopes on a refreshable stored token under the new resource")
    func staleSuperseded403DoesNotClobberStoredConfirmedRejectedScopes() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let oldResource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let newResource = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-old", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-old", clientID: "my-client"),
            for: oldResource)
        storage.save(
            OAuthAccessToken(
                value: "at-new", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-new", clientID: "my-client"),
            for: newResource)
        let delegate = OAuthToggleDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["admin", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: newResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin", "files:write"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: false),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        let admin403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin""#]
        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        let admin401 = ["WWW-Authenticate": #"Bearer scope="admin""#]

        // 1. Discover `newResource` (setting `pendingSuperseded = (oldResource, at-old)`) and record
        //    `["admin"]` confirmed rejected on `(at-new, newResource)`.
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: admin403, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-new", session: .shared)
        }

        // 2. Late in-flight 403 carrying `at-old` must not overwrite `at-new`'s `confirmedRejectedScopes`.
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: endpoint, operationKey: "tools/call write",
                sentAuthorization: "Bearer at-old", session: .shared)
        }

        // 3. Subsequent 401 for `admin` on `at-new` must skip refresh on `rt-new` and run `authorization_code`.
        await delegate.setShouldCancel(false)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-admin", tokenType: "Bearer", expiresIn: 3600, scope: "admin", refreshToken: "rt-admin")
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: admin401, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-new", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["authorization_code"])
    }

    @Test(
        "A 403 on a refreshable superseded token does not clobber confirmedRejectedScopes on a non-refreshable stored token",
        .timeLimit(.minutes(2)))
    func superseded403DoesNotClobberNonRefreshableStoredConfirmedRejectedScopes() async throws {
        // Non-refreshable `stored` (`at-new`) + refreshable `superseded` (`at-old`): a 403 on
        // `superseded` must NOT clobber `stored`'s `confirmedRejectedScopes`, so a stale-token
        // 401 for `admin` carrying `at-old` neither reuses `at-new` nor clears `at-new`.
        let storage = InMemoryOAuthTokenStorage()
        let oldResource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let newResource = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-old", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-old", clientID: "my-client"),
            for: oldResource)
        storage.save(
            OAuthAccessToken(
                value: "at-new", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: nil, clientID: "my-client"),
            for: newResource)
        let delegate = OAuthToggleDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["admin", "mail:read", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: newResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin", "mail:read"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: false),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        let admin403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin""#]
        let mail403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="mail:read""#]
        let admin401 = ["WWW-Authenticate": #"Bearer scope="admin""#]

        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: admin403, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-new", session: .shared)
        }
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: mail403, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-old", session: .shared)
        }

        // Stale-token 401 for `admin` carrying `at-old` must NOT early-reuse `at-new` (and even
        // when `rt-old` fails refresh with 400, unexpired `at-new` is preserved for other scopes).
        tokenClient.onRequest = { _, _ in
            throw OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 400, oauthError: "invalid_grant")
        }
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: admin401, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-old", session: .shared)
        }
        #expect(storage.load(for: newResource)?.value == "at-new")
    }

    @Test(
        "A 403 on a non-refreshable stored token does not clobber confirmedRejectedScopes on a refreshable superseded token",
        .timeLimit(.minutes(2)))
    func nonRefreshableStored403DoesNotClobberSupersededConfirmedRejectedScopes() async throws {
        // Reverse direction: a 403 on `stored` (`at-new`) must NOT clobber `superseded`'s
        // `confirmedRejectedScopes`, so a subsequent 401 for `mail:read` does not burn `rt-old`.
        let storage = InMemoryOAuthTokenStorage()
        let oldResource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let newResource = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-old", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-old", clientID: "my-client"),
            for: oldResource)
        storage.save(
            OAuthAccessToken(
                value: "at-new", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: nil, clientID: "my-client"),
            for: newResource)
        let delegate = OAuthToggleDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["admin", "mail:read", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: newResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin", "mail:read"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: false),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        let admin403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin""#]
        let mail403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="mail:read""#]
        let mail401 = ["WWW-Authenticate": #"Bearer scope="mail:read""#]

        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: mail403, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-old", session: .shared)
        }
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: admin403, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-new", session: .shared)
        }

        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-new", session: .shared)
        }
        #expect(tokenClient.capturedRequests.isEmpty)
        #expect(storage.load(for: oldResource)?.refreshToken == "rt-old")
    }

    @Test(
        "A 403 on a same-value token present under both old and new PRM resource keys records confirmedRejectedScopes under both",
        .timeLimit(.minutes(2)))
    func sameValueTokenAcrossPRMResourceKeysRecordsConfirmedRejectedScopesUnderBoth() async throws {
        // Same opaque token value (`at-shared`) under both `oldResource` (`rt-old`) and `newResource`
        // (`refreshToken: nil`): a single 403 records under both keys so a subsequent 401 skips refresh.
        let storage = InMemoryOAuthTokenStorage()
        let oldResource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let newResource = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-shared", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-old", clientID: "my-client"),
            for: oldResource)
        storage.save(
            OAuthAccessToken(
                value: "at-shared", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: nil, clientID: "my-client"),
            for: newResource)
        let delegate = OAuthToggleDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["mail:read", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: newResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["mail:read"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: false),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        let mail403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="mail:read""#]
        let mail401 = ["WWW-Authenticate": #"Bearer scope="mail:read""#]

        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: mail403, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-shared", session: .shared)
        }

        await delegate.setShouldCancel(false)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-upgraded", tokenType: "Bearer", expiresIn: 3600,
            scope: "mail:read", refreshToken: "rt-upgraded")
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-shared", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["authorization_code"])
    }

    @Test(
        "A 403 on a refreshable superseded token records confirmedRejectedScopes for a later PRM rollback",
        .timeLimit(.minutes(2)))
    func refreshableSuperseded403RecordsConfirmedRejectedScopesForPRMRollback() async throws {
        // Both `oldResource` and `newResource` hold refreshable empty-scoped tokens: a 403 on
        // `oldResource`'s superseded token records under `oldResource` so a later PRM rollback
        // to `oldResource` skips refresh instead of burning `rt-old`.
        let storage = InMemoryOAuthTokenStorage()
        let oldResource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let newResource = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-old", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-old", clientID: "my-client"),
            for: oldResource)
        storage.save(
            OAuthAccessToken(
                value: "at-new", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-new", clientID: "my-client"),
            for: newResource)
        let delegate = OAuthToggleDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["mail:read", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: newResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["mail:read"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: false),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        let mail403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="mail:read""#]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: mail403, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-old", session: .shared)
        }

        // PRM rolls back to `oldResource` (and `newResource`'s token has expired or been cleared).
        storage.clear(for: newResource)
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: oldResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["mail:read"])
        await delegate.setShouldCancel(false)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-upgraded", tokenType: "Bearer", expiresIn: 3600,
            scope: "mail:read", refreshToken: "rt-upgraded")
        let mail401Rollback = [
            "WWW-Authenticate": #"Bearer scope="mail:read", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=2""#,
        ]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: mail401Rollback, endpoint: endpoint, operationKey: "tools/call mail",
                sentAuthorization: "Bearer at-old", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["authorization_code"])
    }

    @Test(
        "Per-resource empty-grant eviction protects pendingSuperseded and active keys while evicting oldest unprotected key",
        .timeLimit(.minutes(2)))
    func perResourceEmptyGrantEvictionProtectsPendingSupersededAndActiveKeys() async throws {
        // Repeated PRM ancestor migrations that genuinely fill `maxTrackedResources` (4) with
        // `pendingSuperseded` (`keys[1]`) at index 0 must skip index 0 and evict index 1 (`keys[2]`),
        // preserving both `keys[1]` (`pendingSuperseded`) and `keys[5]` (active resource).
        let deepEndpoint = URL(string: "https://mcp.example.com/a/b/c/d/mcp")!
        let keys = [
            URL(string: "https://mcp.example.com/a/b/c/d/mcp")!,
            URL(string: "https://mcp.example.com/a/b/c/d")!,
            URL(string: "https://mcp.example.com/a/b/c")!,
            URL(string: "https://mcp.example.com/a/b")!,
            URL(string: "https://mcp.example.com/a")!,
            URL(string: "https://mcp.example.com")!,
        ]
        let storage = InMemoryOAuthTokenStorage()
        for (index, key) in keys.enumerated() where index >= 1 {
            storage.save(
                OAuthAccessToken(
                    value: "at-\(index)", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                    authorizationServer: URL(string: "https://auth.example.com")!,
                    refreshToken: "rt-\(index)", clientID: "my-client"),
                for: key)
        }
        let delegate = OAuthToggleDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["admin", "mail:read", "offline_access"])
        var config = OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: false)
        config.authorizationLimits.maximumScopeUpgradeAttempts = 10
        let authorizer = OAuthTestFixtures.authorizer(
            config,
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        // Populate 4 distinct keys `[keys[1], keys[2], keys[3], keys[4]]` while keeping `at-1` in
        // `storage[keys[1]]` and clearing `keys[2]` / `keys[3]` before advancing so multi-hop adoption
        // pins `pendingSuperseded = (keys[1], at-1)` at INDEX 0 when `keys[5]` is inserted.
        for index in 1...4 {
            if index > 2 {
                storage.clear(for: keys[index - 1])
            }
            discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
                resource: keys[index].absoluteString,
                authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
                scopesSupported: ["admin", "mail:read"])
            let admin403 = [
                "WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=\#(index)""#,
            ]
            await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
                _ = try await authorizer.handleChallenge(
                    statusCode: 403, headers: admin403, endpoint: deepEndpoint, operationKey: "tools/call admin",
                    sentAuthorization: "Bearer at-\(index)", session: .shared)
            }
        }
        // Clear `keys[4]` before migrating to `keys[5]` so `pendingSuperseded` stays `(keys[1], at-1)`
        // at index 0; inserting `keys[5]` at `count == 4` MUST skip protected index 0 (`keys[1]`) and
        // evict unprotected index 1 (`keys[2]`).
        storage.clear(for: keys[4])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: keys[5].absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin", "mail:read"])
        let admin403Key5 = [
            "WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=5""#,
        ]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: admin403Key5, endpoint: deepEndpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-5", session: .shared)
        }

        // Verify protected index-0 `keys[1]` (`pendingSuperseded`) survived eviction: rolling PRM
        // back to `keys[1]` (with `keys[5]` cleared) skips refresh on `rt-1` instead of burning it!
        storage.clear(for: keys[5])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: keys[1].absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin", "mail:read"])
        let admin401Key1 = [
            "WWW-Authenticate": #"Bearer scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=6""#,
        ]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: admin401Key1, endpoint: deepEndpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        #expect(tokenClient.capturedRequests.isEmpty)

        // And unprotected index-1 `keys[2]` WAS evicted: restoring `at-2` and rolling back to `keys[2]`
        // runs a silent refresh on `rt-2`.
        storage.save(
            OAuthAccessToken(
                value: "at-2", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-2", clientID: "my-client"),
            for: keys[2])
        storage.clear(for: keys[1])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: keys[2].absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin", "mail:read"])
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2-refreshed", tokenType: "Bearer", expiresIn: 3600,
            scope: "admin", refreshToken: "rt-2-new")
        let admin401Key2 = [
            "WWW-Authenticate": #"Bearer scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=7""#,
        ]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: admin401Key2, endpoint: deepEndpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-2", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["refresh_token"])
        #expect(tokenClient.capturedRequests.map { $0.parameters["refresh_token"] } == ["rt-2"])
    }

    @Test(
        "Multi-hop PRM migration overwriting pendingSuperseded preserves earlier resource confirmedRejectedScopes across rollback",
        .timeLimit(.minutes(2)))
    func multiHopPRMMigrationPreservesEarlierResourceConfirmedRejectedScopesAcrossRollback() async throws {
        // Multi-hop PRM migration with rollback `R1 -> R2 -> R3 -> R1` where `R2` holds an eligible
        // token: overwriting `pendingSuperseded` with `R2` must NOT delete `R1`'s live `confirmedRejectedScopes`.
        let deepEndpoint = URL(string: "https://mcp.example.com/a/b/mcp")!
        let r1 = URL(string: "https://mcp.example.com/a/b/mcp")!
        let r2 = URL(string: "https://mcp.example.com/a/b")!
        let r3 = URL(string: "https://mcp.example.com/a")!
        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: r1)
        storage.save(
            OAuthAccessToken(
                value: "at-2", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-2", clientID: "my-client"),
            for: r2)
        let delegate = OAuthToggleDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["admin", "offline_access"])
        var config = OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: false)
        config.authorizationLimits.maximumScopeUpgradeAttempts = 10
        let authorizer = OAuthTestFixtures.authorizer(
            config, discovery: discovery, tokenClient: tokenClient, storage: storage)

        // Hop 1 (`R1 -> R2`): records `["admin"]` under `R1` and sets `pendingSuperseded = (R1, at-1)`.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r2.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin"])
        let hop1 = [
            "WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=1""#,
        ]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: hop1, endpoint: deepEndpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-1", session: .shared)
        }

        // Hop 2 (`R2 -> R3`): overwrites `pendingSuperseded` with `(R2, at-2)` while `R1` stays in storage.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r3.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin"])
        let hop2 = [
            "WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=2""#,
        ]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: hop2, endpoint: deepEndpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-2", session: .shared)
        }

        // Rollback `R3 -> R1`: `R1`'s `["admin"]` confirmed rejection must still be intact and skip `rt-1`.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r1.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin"])
        await delegate.setShouldCancel(false)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-upgraded", tokenType: "Bearer", expiresIn: 3600,
            scope: "admin", refreshToken: "rt-upgraded")
        let rollback401 = [
            "WWW-Authenticate": #"Bearer scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=3""#,
        ]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: rollback401, endpoint: deepEndpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["authorization_code"])
    }

    @Test(
        "A stale foreign-token authorizationHeaders clear does not delete a same-value replacement token's confirmedRejectedScopes",
        .timeLimit(.minutes(2)))
    func staleForeignTokenAuthorizationHeadersClearDoesNotDropReplacementConfirmedRejectedScopes() async throws {
        actor SecondLoadGatedStorage: OAuthTokenStorage {
            private var tokens: [URL: OAuthAccessToken] = [:]
            private var loadCount = 0
            private var gateOnLoadNumber: Int?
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

            func armGate(onLoad number: Int) {
                loadCount = 0
                gateOnLoadNumber = number
            }
            func release() {
                gateOnLoadNumber = nil
                releaseContinuation.yield()
                releaseContinuation.finish()
            }
            func finishEntered() { enteredContinuation.finish() }

            func load(for resource: URL) async throws -> OAuthAccessToken? {
                loadCount += 1
                if gateOnLoadNumber == loadCount {
                    gateOnLoadNumber = nil
                    enteredContinuation.yield()
                    var iterator = releaseStream.makeAsyncIterator()
                    _ = await iterator.next()
                }
                return tokens[resource]
            }

            func save(_ token: OAuthAccessToken, for resource: URL) async throws {
                tokens[resource] = token
            }

            func clear(for resource: URL) async throws {
                tokens.removeValue(forKey: resource)
            }
        }

        let gatedStorage = SecondLoadGatedStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let delegate = OAuthToggleDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["admin", "offline_access"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: false),
            discovery: discovery, tokenClient: tokenClient, storage: gatedStorage)

        let admin403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin""#]
        let admin401 = ["WWW-Authenticate": #"Bearer scope="admin""#]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: admin403, endpoint: endpoint, operationKey: "tools/call prime",
                sentAuthorization: nil, session: .shared)
        }

        try await gatedStorage.save(
            OAuthAccessToken(
                value: "at-same", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://foreign.example.com")!,
                refreshToken: "rt-foreign", clientID: "my-client"),
            for: resource)
        // Load #1 is `authorizationHeaders`'s initial load; Load #2 is inside `tokens.clear`.
        await gatedStorage.armGate(onLoad: 2)
        var clearEntered = gatedStorage.entered.makeAsyncIterator()
        let headersTask = Task {
            defer { Task { await gatedStorage.finishEntered() } }
            return try await authorizer.authorizationHeaders(for: endpoint, method: "POST")
        }
        _ = try #require(await clearEntered.next())

        // While `authorizationHeaders` is parked inside `tokens.clear` before re-reading storage,
        // replace storage with an authentic same-value token and record `["admin"]` via 403.
        try await gatedStorage.save(
            OAuthAccessToken(
                value: "at-same", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-good", clientID: "my-client"),
            for: resource)
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: admin403, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-same", session: .shared)
        }

        // Let `authorizationHeaders` finish: `tokens.clear`'s predicate sees authentic `at-same`
        // (`cleared == false`), so it MUST NOT wipe `refreshedEmptyGrants[resource]`.
        await gatedStorage.release()
        #expect(try await headersTask.value.isEmpty)

        await delegate.setShouldCancel(false)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-upgraded", tokenType: "Bearer", expiresIn: 3600,
            scope: "admin", refreshToken: "rt-upgraded")
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: admin401, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-same", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["authorization_code"])
    }

    @Test(
        "Empty-grant rejection tracking requires matching issuer before reusing a same-value token",
        .timeLimit(.minutes(2)))
    func emptyGrantTrackingRequiresMatchingIssuer() async throws {
        // Issuer mismatch in `RefreshedEmptyGrant.matches(_:)` without prior AS selection:
        // `authorizationServerMetadataError = .metadataUnavailable` keeps `selectedAuthorizationServer == nil`
        // so `as2`'s entry stays unpruned; a stale-token `401` checks `lacksRequiredScopes` before
        // `resolveAuthorizationServerMetadata` runs and reuses same-value `as1` token with 0 token calls.
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let as1 = URL(string: "https://auth.example.com")!
        let as2 = URL(string: "https://auth2.example.com")!
        let admin403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin""#]
        let admin401 = ["WWW-Authenticate": #"Bearer scope="admin""#]

        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-same", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: as2, refreshToken: "rt-as2", clientID: "my-client"),
            for: resource)
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["admin", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil, authorizationServers: [as1, as2], scopesSupported: ["admin"])
        discovery.authorizationServerMetadataError = OAuthAuthorizationError.metadataUnavailable
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(OAuthImmediateCancelDelegate(), requestsOfflineAccess: false),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: admin403, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-same", session: .shared)
        }

        // Replace with same opaque value `"at-same"` issued by `as1`; stale-token `401` runs
        // `lacksRequiredScopes` BEFORE `resolveAuthorizationServerMetadata` so `matches(_:)` alone
        // distinguishes `as1` from unpruned `as2` and reuses `at-same` immediately.
        discovery.authorizationServerMetadataError = nil
        storage.save(
            OAuthAccessToken(
                value: "at-same", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: as1, refreshToken: "rt-as1", clientID: "my-client"),
            for: resource)
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: admin401, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-older", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.isEmpty)
    }

    @Test(
        "First authorization server selection prunes empty-grant rejection entries for other issuers",
        .timeLimit(.minutes(2)))
    func firstASSelectionPrunesOtherIssuersEmptyGrantEntries() async throws {
        // First AS selection (`nil -> as1`) in `resolveAuthorizationServerMetadata` prunes `as2`
        // entries from `refreshedEmptyGrants`, proven through `maxTrackedResources == 4` LRU capacity:
        // populate 1 `as1` entry at index 0 (`keys[1]`) + 3 `as2` entries (`keys[2]..keys[4]`) while
        // `selectedAuthorizationServer == nil`, then trigger `nil -> as1` selection and insert a 5th
        // `as1` entry (`keys[5]`). With pruning intact, `keys[1]` survives and skips refresh on rollback;
        // without pruning, inserting `keys[5]` evicts index-0 `keys[1]`.
        let as1 = URL(string: "https://auth.example.com")!
        let as2 = URL(string: "https://auth2.example.com")!
        let deepEndpoint = URL(string: "https://mcp.example.com/a/b/c/d/mcp")!
        let keys = [
            URL(string: "https://mcp.example.com/a/b/c/d/mcp")!,
            URL(string: "https://mcp.example.com/a/b/c/d")!,
            URL(string: "https://mcp.example.com/a/b/c")!,
            URL(string: "https://mcp.example.com/a/b")!,
            URL(string: "https://mcp.example.com/a")!,
            URL(string: "https://mcp.example.com")!,
        ]
        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: as1, refreshToken: "rt-1", clientID: "my-client"),
            for: keys[1])
        for index in 2...4 {
            storage.save(
                OAuthAccessToken(
                    value: "at-\(index)", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                    authorizationServer: as2, refreshToken: "rt-\(index)", clientID: "my-client"),
                for: keys[index])
        }
        storage.save(
            OAuthAccessToken(
                value: "at-5", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: as1, refreshToken: "rt-5", clientID: "my-client"),
            for: keys[5])
        let delegate = OAuthToggleDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["admin", "offline_access"])
        discovery.authorizationServerMetadataError = OAuthAuthorizationError.metadataUnavailable
        var config = OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: false)
        config.authorizationLimits.maximumScopeUpgradeAttempts = 10
        let authorizer = OAuthTestFixtures.authorizer(
            config, discovery: discovery, tokenClient: tokenClient, storage: storage)

        // Populate `[keys[1] (as1), keys[2] (as2), keys[3] (as2)]` (3 entries) with
        // `selectedAuthorizationServer == nil`, clearing each previous key before advancing so
        // `keys[1]` is NOT protected by `pendingSuperseded`.
        for index in 1...3 {
            if index > 1 {
                storage.clear(for: keys[index - 1])
            }
            discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
                resource: keys[index].absoluteString, authorizationServers: [as1, as2], scopesSupported: ["admin"])
            let h = [
                "WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=\#(index)""#,
            ]
            await #expect(throws: OAuthAuthorizationError.self) {
                _ = try await authorizer.handleChallenge(
                    statusCode: 403, headers: h, endpoint: deepEndpoint, operationKey: "tools/call admin",
                    sentAuthorization: "Bearer at-\(index)", session: .shared)
            }
        }
        // Trigger first AS selection (`nil -> as1`) with `sentAuthorization: nil` (no insert yet):
        // this prunes `keys[2]` and `keys[3]` (`as2`), leaving only `[keys[1] (as1)]` (`count == 1`).
        storage.clear(for: keys[3])
        discovery.authorizationServerMetadataError = nil
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: keys[4].absoluteString, authorizationServers: [as1, as2], scopesSupported: ["admin"])
        let hSelect = [
            "WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=4""#,
        ]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: hSelect, endpoint: deepEndpoint, operationKey: "tools/call admin",
                sentAuthorization: nil, session: .shared)
        }

        // Now insert 3 distinct `as1` entries (`keys[4]`, `keys[5]`, `keys[0]`): with the 2 `as2` entries
        // pruned, total count is `1 + 3 == 4 <= maxTrackedResources` so index-0 `keys[1]` survives;
        // without pruning, `3 + 3 == 6` overflows `4` and evicts index-0 `keys[1]`.
        for (step, keyIndex) in [4, 5, 0].enumerated() {
            storage.save(
                OAuthAccessToken(
                    value: "at-as1-\(keyIndex)", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                    authorizationServer: as1, refreshToken: "rt-as1-\(keyIndex)", clientID: "my-client"),
                for: keys[keyIndex])
            if step > 0 {
                let prevIndex = [4, 5, 0][step - 1]
                storage.clear(for: keys[prevIndex])
            }
            discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
                resource: keys[keyIndex].absoluteString, authorizationServers: [as1, as2],
                scopesSupported: ["admin"])
            let h = [
                "WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=\#(5 + step)""#,
            ]
            await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
                _ = try await authorizer.handleChallenge(
                    statusCode: 403, headers: h, endpoint: deepEndpoint, operationKey: "tools/call admin",
                    sentAuthorization: "Bearer at-as1-\(keyIndex)", session: .shared)
            }
        }

        // Roll back to `keys[1]` (`at-1` + `rt-1`): must STILL have `["admin"]` confirmed rejected.
        storage.clear(for: keys[0])
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: as1, refreshToken: "rt-1", clientID: "my-client"),
            for: keys[1])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: keys[1].absoluteString, authorizationServers: [as1, as2], scopesSupported: ["admin"])
        await delegate.setShouldCancel(false)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-1-upgraded", tokenType: "Bearer", expiresIn: 3600,
            scope: "admin", refreshToken: "rt-1-upgraded")
        let rollback401 = [
            "WWW-Authenticate": #"Bearer scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=9""#,
        ]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: rollback401, endpoint: deepEndpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["authorization_code"])
    }

    @Test(
        "Empty-grant rejection tracking requires matching DPoP binding for same-value tokens",
        .timeLimit(.minutes(2)))
    func emptyGrantTrackingRequiresMatchingDPoPBinding() async throws {
        // DPoP binding (`isDPoPBound` and `keyThumbprint`) in `RefreshedEmptyGrant.matches(_:)`:
        // a 403 recorded on a Bearer empty-scoped token `"at-same"` must NOT match a same-value
        // DPoP-bound token under the same issuer.
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let as1 = URL(string: "https://auth.example.com")!
        let admin403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin""#]

        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let dpopSigner = DPoPProofSigner(configuration: dpop)
        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "at-same", tokenType: .bearer, expiresAt: Date().addingTimeInterval(3600),
                scopes: [], authorizationServer: as1, refreshToken: "rt-bearer", clientID: "my-client"),
            for: resource)
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["admin", "offline_access"])
        discovery.authorizationServerMetadataResult.metadata.dpopSigningAlgValuesSupported = ["ES256"]
        var config = OAuthTestFixtures.authorizationCode(OAuthImmediateCancelDelegate(), requestsOfflineAccess: false)
        config.dpop = dpop
        let authorizer = OAuthTestFixtures.authorizer(
            config, discovery: discovery, tokenClient: tokenClient, storage: storage)

        await #expect(throws: OAuthImmediateCancelDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: admin403, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-same", session: .shared)
        }

        // Replace with same opaque value `"at-same"` bound to the active DPoP key.
        storage.save(
            OAuthAccessToken(
                value: "at-same", tokenType: .dpop, expiresAt: Date().addingTimeInterval(3600),
                scopes: [], authorizationServer: as1, refreshToken: "rt-dpop", clientID: "my-client",
                keyThumbprint: dpopSigner.thumbprint),
            for: resource)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-dpop-refreshed", tokenType: "DPoP", expiresIn: 3600,
            scope: "", refreshToken: "rt-dpop-new")
        let dpop401 = ["WWW-Authenticate": #"DPoP scope="admin""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: dpop401, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "DPoP at-same", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["refresh_token"])
        #expect(tokenClient.capturedRequests.map { $0.parameters["refresh_token"] } == ["rt-dpop"])
    }

    @Test(
        "A 403 insufficient_scope on a non-refreshable superseded empty-scoped token preserves confirmedRejectedScopes across PRM rollback",
        .timeLimit(.minutes(2)))
    func nonRefreshableSuperseded403PreservesConfirmedRejectedScopesAcrossPRMRollback() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let oldResource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let newResource = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-old", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: nil, clientID: "my-client"),
            for: oldResource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["admin", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: newResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: false),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        let admin403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin""#]
        var entered = delegate.entered.makeAsyncIterator()
        let first = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 403, headers: admin403, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-old", session: .shared)
        }
        _ = try #require(await entered.next())
        await delegate.release()
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await first.value }

        // Roll PRM back to `oldResource`.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: oldResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin"])
        let admin401Rollback = [
            "WWW-Authenticate": #"Bearer scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=2""#,
        ]
        // Stale-token 401 carrying `"Bearer at-older"` must NOT early-reuse confirmed-rejected `at-old`,
        // AND unexpired `at-old` must be preserved in storage for other scopes when re-auth cancels.
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: admin401Rollback, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-older", session: .shared)
        }
        #expect(storage.load(for: oldResource)?.value == "at-old")
    }

    @Test(
        "Transient storage load error in loadPendingSuperseded retains empty-grant confirmedRejectedScopes",
        .timeLimit(.minutes(2)))
    func transientStorageLoadErrorRetainsEmptyGrantConfirmedRejectedScopes() async throws {
        // Transient storage load error in `loadPendingSuperseded` must NOT wipe `R1`'s live `confirmedRejectedScopes`.
        actor FaultyStorage: OAuthTokenStorage {
            struct TransientError: Error {}
            private var tokens: [URL: OAuthAccessToken] = [:]
            private var failLoadOnceFor: URL?

            func failNextLoad(for resource: URL) { failLoadOnceFor = resource }
            func load(for resource: URL) async throws -> OAuthAccessToken? {
                if failLoadOnceFor == resource {
                    failLoadOnceFor = nil
                    throw TransientError()
                }
                return tokens[resource]
            }
            func save(_ token: OAuthAccessToken, for resource: URL) async throws {
                tokens[resource] = token
            }
            func clear(for resource: URL) async throws {
                tokens.removeValue(forKey: resource)
            }
        }

        let storage = FaultyStorage()
        let r1 = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let r2 = URL(string: "https://mcp.example.com")!
        try await storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(3600), scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: r1)
        let delegate = OAuthToggleDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["admin", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r2.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin", "files:write"])
        var config = OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: false)
        config.authorizationLimits.maximumScopeUpgradeAttempts = 5
        let authorizer = OAuthTestFixtures.authorizer(
            config, discovery: discovery, tokenClient: tokenClient, storage: storage)

        let admin403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin""#]
        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: admin403, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-1", session: .shared)
        }
        // Trigger transient load error on `r1` inside `loadPendingSuperseded`: must NOT wipe `r1`'s entry!
        await storage.failNextLoad(for: r1)
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: endpoint, operationKey: "tools/call write",
                sentAuthorization: "Bearer at-other", session: .shared)
        }
        // Roll PRM back to `r1`: `["admin"]` must still be recorded and skip refreshing `rt-1`.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r1.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin", "files:write"])
        await delegate.setShouldCancel(false)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-upgraded", tokenType: "Bearer", expiresIn: 3600,
            scope: "admin", refreshToken: "rt-upgraded")
        let rollback401 = [
            "WWW-Authenticate": #"Bearer scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=2""#,
        ]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: rollback401, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["authorization_code"])
    }

    @Test(
        "Stale Bearer 403 does not poison confirmedRejectedScopes on a same-value DPoP token",
        .timeLimit(.minutes(2)))
    func staleBearer403DoesNotPoisonSameValueDPoPToken() async throws {
        // Stale in-flight `403` carrying `"Bearer at-same"` (`sentDPoP == false`) must NOT poison
        // a same-value DPoP-bound token stored under `resource`.
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let dpopSigner = DPoPProofSigner(configuration: dpop)
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-same", tokenType: .dpop, expiresAt: Date().addingTimeInterval(3600),
                scopes: [], authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-dpop", clientID: "my-client",
                keyThumbprint: dpopSigner.thumbprint),
            for: resource)
        let delegate = OAuthToggleDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["admin", "offline_access"])
        discovery.authorizationServerMetadataResult.metadata.dpopSigningAlgValuesSupported = ["ES256"]
        var config = OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: false)
        config.dpop = dpop
        let authorizer = OAuthTestFixtures.authorizer(
            config, discovery: discovery, tokenClient: tokenClient, storage: storage)

        let staleBearer403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin""#]
        // Stale Bearer 403 carrying `"Bearer at-same"` reaches `answerChallenge` 403 recording
        // (since `scopes` is empty so `lacks403Scopes` is true) and must not record onto DPoP `at-same`.
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: staleBearer403, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-same", session: .shared)
        }

        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-dpop-2", tokenType: "DPoP", expiresIn: 3600,
            scope: "", refreshToken: "rt-dpop-2")
        let dpop401 = ["WWW-Authenticate": #"DPoP scope="admin""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: dpop401, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "DPoP at-same", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["refresh_token"])
        #expect(tokenClient.capturedRequests.map { $0.parameters["refresh_token"] } == ["rt-dpop"])
    }

    @Test(
        "Key-change Bearer 403 still records confirmedRejectedScopes when PRM flips DPoP requirement on",
        .timeLimit(.minutes(2)))
    func keyChangeBearer403RecordsConfirmedRejectedScopesWhenPRMFlipsDPoPOn() async throws {
        // Key-change Bearer `403` when PRM flips `dpopBoundAccessTokensRequired = true` still records
        // `confirmedRejectedScopes` on the authentic Bearer token under `R2`.
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let storage = InMemoryOAuthTokenStorage()
        let r1 = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let r2 = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-1", tokenType: .bearer, expiresAt: Date().addingTimeInterval(3600),
                scopes: [], authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: r1)
        storage.save(
            OAuthAccessToken(
                value: "at-2", tokenType: .bearer, expiresAt: Date().addingTimeInterval(3600),
                scopes: [], authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-2", clientID: "my-client"),
            for: r2)
        let delegate = OAuthToggleDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["admin", "offline_access"])
        discovery.authorizationServerMetadataResult.metadata.dpopSigningAlgValuesSupported = ["ES256"]
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r2.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin"],
            dpopBoundAccessTokensRequired: true)
        var config = OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: false)
        config.dpop = dpop
        let authorizer = OAuthTestFixtures.authorizer(
            config, discovery: discovery, tokenClient: tokenClient, storage: storage)

        let admin403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin""#]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: admin403, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-2", session: .shared)
        }

        // Roll back `dpopBoundAccessTokensRequired = false`: `at-2` under `r2` must still have `["admin"]`
        // confirmed rejected and skip refreshing `rt-2`.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: r2.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["admin"],
            dpopBoundAccessTokensRequired: false)
        await delegate.setShouldCancel(false)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-upgraded", tokenType: "Bearer", expiresIn: 3600,
            scope: "admin", refreshToken: "rt-upgraded")
        let admin401Rollback = [
            "WWW-Authenticate": #"Bearer scope="admin", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=2""#,
        ]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: admin401Rollback, endpoint: endpoint, operationKey: "tools/call admin",
                sentAuthorization: "Bearer at-2", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["authorization_code"])
    }
}
#endif
