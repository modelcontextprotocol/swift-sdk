#if HTTPClient
@preconcurrency import Foundation
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@Suite("OAuthAuthorizer refresh scopes (RFC 6749 §6)")
struct OAuthRefreshScopeTests {
    @Test("A refresh whose scope selector omits wire scope preserves stored offline_access for later refreshes")
    func refreshWithEmptySelectedScopePreservesPreviousScopes() async throws {
        struct OmitWireScopeSelector: OAuthScopeSelecting {
            let omitWireScope: Bool
            func selectScopes(challengeScopes: Set<String>?, scopesSupported: [String]?) -> Set<String>? {
                DefaultOAuthScopeSelector().selectScopes(
                    challengeScopes: challengeScopes, scopesSupported: scopesSupported)
            }
            func parseScopeString(_ scope: String) -> Set<String> {
                DefaultOAuthScopeSelector().parseScopeString(scope)
            }
            func serialize(_ scopes: Set<String>) -> String? {
                omitWireScope ? nil : DefaultOAuthScopeSelector().serialize(scopes)
            }
        }

        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-initial",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read", "offline_access"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-refreshed-1", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(OAuthAuthorizationURLCapture(), requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient, storage: storage, scopeSelector: OmitWireScopeSelector(omitWireScope: true))

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: ["WWW-Authenticate": "Bearer"], endpoint: OAuthTestFixtures.endpoint,
                operationKey: nil, session: .shared))
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(tokenClient.capturedParameters?["scope"] == nil)
        #expect(storage.load(for: resource)?.scopes == ["files:read", "offline_access"])
    }

    @Test(
        "A 401 without scope does not widen a refresh with ungranted protected resource scopes",
        arguments: [true, false])
    func refreshDoesNotWidenWithPRMScopesWhenChallengeOmitsScope(requestsOfflineAccess: Bool) async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-narrowed",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.onRequest = { parameters, _ in
            if parameters["grant_type"] == "refresh_token",
                let sent = OAuthTestFixtures.scopes(parameters["scope"]),
                !sent.isSubset(of: ["files:read"])
            {
                throw OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 400, oauthError: "invalid_scope")
            }
            return OAuthTokenResponse(
                accessToken: "at-refreshed", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        }
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read", "files:write", "offline_access"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: requestsOfflineAccess),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        let challengeWithoutScope = [
            "WWW-Authenticate":
                #"Bearer resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource""#
        ]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challengeWithoutScope, endpoint: OAuthTestFixtures.endpoint,
                operationKey: nil, session: .shared))
        #expect(await delegate.capturedURLs.isEmpty)
        #expect(tokenClient.capturedRequests.count == 1)
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(OAuthTestFixtures.scopes(tokenClient.capturedParameters?["scope"]) == ["files:read"])
        let stored = try #require(storage.load(for: resource))
        #expect(stored.value == "at-refreshed")
        #expect(stored.scopes == ["files:read"])
        #expect(stored.refreshToken == "rt-1")
    }

    @Test("A 401 naming scopes outside the stored grant skips refresh instead of violating RFC 6749 §6")
    func refreshSkipsTokenEndpointWhenChallengeRequiresUngrantedScope() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-read-only",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-read-write", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        let widerChallenge = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: widerChallenge, endpoint: OAuthTestFixtures.endpoint, operationKey: nil,
                session: .shared))
        #expect(tokenClient.capturedRequests.allSatisfy { $0.parameters["grant_type"] != "refresh_token" })
        #expect(tokenClient.capturedRequests.count == 1)
        #expect(tokenClient.capturedParameters?["grant_type"] == "authorization_code")
        #expect(
            OAuthTestFixtures.scopes(tokenClient.capturedParameters?["scope"])
                == ["files:read", "files:write", "offline_access"])
        #expect(await delegate.capturedURLs.count == 1)
        let stored = try #require(storage.load(for: resource))
        #expect(stored.value == "at-read-write")
        #expect(stored.scopes == ["files:read", "files:write", "offline_access"])
        #expect(stored.refreshToken == "rt-2")
    }

    @Test("A 401 refresh with narrower challenge scopes preserves previously stepped-up scopes")
    func refreshPreservesSteppedUpScopesOnNarrower401Challenge() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-read", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-1")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: OAuthTestFixtures.challenge, endpoint: OAuthTestFixtures.endpoint,
                operationKey: nil, session: .shared))
        #expect(storage.load(for: resource)?.scopes == ["files:read", "offline_access"])

        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-stepped-up", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-2")
        let insufficient = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 403, headers: insufficient, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call:write", session: .shared))
        #expect(storage.load(for: resource)?.scopes == ["files:read", "files:write", "offline_access"])

        // A later 401 from a read endpoint naming only `files:read` must keep `files:write` and `offline_access`.
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-refreshed", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: OAuthTestFixtures.challenge, endpoint: OAuthTestFixtures.endpoint,
                operationKey: nil, session: .shared))
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(
            OAuthTestFixtures.scopes(tokenClient.capturedParameters?["scope"])
                == ["files:read", "files:write", "offline_access"])
        let stored = try #require(storage.load(for: resource))
        #expect(stored.value == "at-refreshed")
        #expect(stored.scopes == ["files:read", "files:write", "offline_access"])
        #expect(stored.refreshToken == "rt-2")
    }

    @Test("A 401 skipped for ungranted scopes keeps the stored token and refresh token if re-authorization fails")
    func refreshSkippedForUngranted401ScopePreservesTokensWhenReauthFails() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-read-only",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let tokenClient = MockTokenClient()
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(OAuthImmediateCancelDelegate(), requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        let widerChallenge = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        await #expect(throws: OAuthImmediateCancelDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: widerChallenge, endpoint: OAuthTestFixtures.endpoint, operationKey: nil,
                session: .shared)
        }
        #expect(tokenClient.capturedRequests.isEmpty)
        let stored = try #require(storage.load(for: resource))
        #expect(stored.value == "at-read-only")
        #expect(stored.scopes == ["files:read"])
        #expect(stored.refreshToken == "rt-1")
    }

    @Test("A 401 refresh honors custom OAuthScopeSelecting filtering and normalization on challenge scopes")
    func refreshHonorsCustomScopeSelectorFilteringOn401Challenge() async throws {
        struct AllowlistNormalizingSelector: OAuthScopeSelecting {
            let allowed: Set<String>
            func selectScopes(challengeScopes: Set<String>?, scopesSupported: [String]?) -> Set<String>? {
                let source = challengeScopes ?? Set(scopesSupported ?? [])
                let filtered = Set(source.map { $0.lowercased() }).intersection(allowed)
                return filtered.isEmpty ? nil : filtered
            }
            func parseScopeString(_ scope: String) -> Set<String> {
                DefaultOAuthScopeSelector().parseScopeString(scope)
            }
            func serialize(_ scopes: Set<String>) -> String? {
                DefaultOAuthScopeSelector().serialize(scopes)
            }
        }

        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-initial",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-refreshed", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient, storage: storage,
            scopeSelector: AllowlistNormalizingSelector(allowed: ["files:read"]))

        let filteredChallenge = ["WWW-Authenticate": #"Bearer scope="FILES:READ admin:all""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: filteredChallenge, endpoint: OAuthTestFixtures.endpoint, operationKey: nil,
                session: .shared))
        #expect(await delegate.capturedURLs.isEmpty)
        #expect(tokenClient.capturedRequests.count == 1)
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(OAuthTestFixtures.scopes(tokenClient.capturedParameters?["scope"]) == ["files:read"])
        #expect(storage.load(for: resource)?.refreshToken == "rt-1")
    }

    @Test("A refresh normalizes untrimmed stored scopes and omits wire scope for whitespace-only entries")
    func refreshNormalizesUntrimmedAndWhitespaceOnlyStoredScopes() async throws {
        // Untrimmed stored scopes still match the 401 challenge and serialize cleanly.
        let storageA = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storageA.save(
            OAuthAccessToken(
                value: "at-untrimmed",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["  files:read  "],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegateA = OAuthAuthorizationURLCapture()
        let tokenClientA = MockTokenClient()
        tokenClientA.tokenResponse = OAuthTokenResponse(
            accessToken: "at-normalized", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        let authorizerA = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegateA, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClientA, storage: storageA)

        #expect(
            try await authorizerA.handleChallenge(
                statusCode: 401, headers: OAuthTestFixtures.challenge, endpoint: OAuthTestFixtures.endpoint,
                operationKey: nil, session: .shared))
        #expect(await delegateA.capturedURLs.isEmpty)
        #expect(tokenClientA.capturedParameters?["grant_type"] == "refresh_token")
        #expect(tokenClientA.capturedParameters?["scope"] == "files:read")
        #expect(storageA.load(for: resource)?.scopes == ["files:read"])

        // Whitespace-only stored scopes omit wire `scope` and clean up stored scopes.
        let storageB = InMemoryOAuthTokenStorage()
        storageB.save(
            OAuthAccessToken(
                value: "at-whitespace",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["   "],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-2",
                clientID: "my-client"),
            for: resource)
        let delegateB = OAuthAuthorizationURLCapture()
        let tokenClientB = MockTokenClient()
        tokenClientB.tokenResponse = OAuthTokenResponse(
            accessToken: "at-clean", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        let authorizerB = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegateB, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClientB, storage: storageB)

        #expect(
            try await authorizerB.handleChallenge(
                statusCode: 401, headers: ["WWW-Authenticate": "Bearer"], endpoint: OAuthTestFixtures.endpoint,
                operationKey: nil, session: .shared))
        #expect(await delegateB.capturedURLs.isEmpty)
        #expect(tokenClientB.capturedParameters?["grant_type"] == "refresh_token")
        #expect(tokenClientB.capturedParameters?["scope"] == nil)
        #expect(storageB.load(for: resource)?.scopes == [])
    }

    @Test("A cached-metadata 401 skipped for ungranted scopes keeps the stored token if re-authorization fails")
    func cachedMetadata401InsufficientScopePreservesTokenWhenReauthFails() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let delegate = OAuthToggleDelegate(shouldCancel: false)
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-read", tokenType: "Bearer", expiresIn: 3600, scope: "files:read", refreshToken: "rt-1")
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        // Seed cached AS metadata and replace storage with an expired refreshable `at-read` so
        // preservation depends on post-discovery `.insufficientScope` rather than unexpired-token fallback.
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: OAuthTestFixtures.challenge, endpoint: OAuthTestFixtures.endpoint,
                operationKey: nil, session: .shared))
        #expect(discovery.fetchAuthorizationServerMetadataCallCount == 1)
        storage.save(
            OAuthAccessToken(
                value: "at-read",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)

        // Cached-metadata 401 requiring `files:write`: pre-discovery `.insufficientScope` must not latch
        // `triedRefresh`, so post-discovery also sees `.insufficientScope` and preserves `at-read` on failure.
        await delegate.setShouldCancel(true)
        let widerChallenge = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: widerChallenge, endpoint: OAuthTestFixtures.endpoint, operationKey: nil,
                session: .shared)
        }
        #expect(tokenClient.capturedRequests.allSatisfy { $0.parameters["grant_type"] != "refresh_token" })
        let stored = try #require(storage.load(for: resource))
        #expect(stored.value == "at-read")
        #expect(stored.scopes == ["files:read"])
        #expect(stored.refreshToken == "rt-1")
    }

    @Test("A key-change 401 with insufficientScope clears superseded credentials when resource has its own usable token")
    func keyChangeInsufficientScopeClearsSupersededWhenResourceHasUsableToken() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let oldKey = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let metadataResource = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-old",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-old",
                clientID: "my-client"),
            for: oldKey)
        storage.save(
            OAuthAccessToken(
                value: "at-new",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-new",
                clientID: "my-client"),
            for: metadataResource)

        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: metadataResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: nil)
        let tokenClient = MockTokenClient()
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(OAuthImmediateCancelDelegate(), requestsOfflineAccess: true),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        let widerChallenge = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        await #expect(throws: OAuthImmediateCancelDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: widerChallenge, endpoint: OAuthTestFixtures.endpoint, operationKey: nil,
                session: .shared)
        }
        #expect(tokenClient.capturedRequests.isEmpty)
        #expect(storage.load(for: oldKey) == nil)
        let preserved = try #require(storage.load(for: metadataResource))
        #expect(preserved.value == "at-new")
        #expect(preserved.refreshToken == "rt-new")
    }

    @Test("A key-change 401 using superseded token for insufficientScope preserves it on failure and clears it on success")
    func keyChangeUsingSupersededInsufficientScopePreservesOnFailureAndClearsOnSuccess() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let oldKey = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let metadataResource = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-old",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-old",
                clientID: "my-client"),
            for: oldKey)
        storage.save(
            OAuthAccessToken(
                value: "at-foreign",
                expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read", "files:write"],
                authorizationServer: URL(string: "https://other.example.com")!,
                refreshToken: "rt-foreign",
                clientID: "my-client"),
            for: metadataResource)

        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: metadataResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: nil)
        let delegate = OAuthToggleDelegate(shouldCancel: true)
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-upgraded", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-upgraded")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        let widerChallenge = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        // First attempt fails: unusable foreign token under new key is cleared, superseded token is preserved.
        await #expect(throws: OAuthToggleDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: widerChallenge, endpoint: OAuthTestFixtures.endpoint, operationKey: nil,
                session: .shared)
        }
        #expect(storage.load(for: metadataResource) == nil)
        let preserved = try #require(storage.load(for: oldKey))
        #expect(preserved.value == "at-old")
        #expect(preserved.refreshToken == "rt-old")

        // Second attempt succeeds: upgraded token stored under new key and superseded token is cleared.
        await delegate.setShouldCancel(false)
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: widerChallenge, endpoint: OAuthTestFixtures.endpoint, operationKey: nil,
                session: .shared))
        #expect(storage.load(for: oldKey) == nil)
        let upgraded = try #require(storage.load(for: metadataResource))
        #expect(upgraded.value == "at-upgraded")
        #expect(upgraded.scopes == ["files:read", "files:write", "offline_access"])
        #expect(upgraded.refreshToken == "rt-upgraded")
    }

    @Test("An empty-scoped refresh migrates silently when PRM changes the canonical resource URI")
    func emptyScopedRefreshMigratesSilentlyWhenPRMChangesResource() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let oldResource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let newResource = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-1",
                expiresAt: Date().addingTimeInterval(3600),
                scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: oldResource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-2")
        let clock = OAuthFakeClock()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: discovery, tokenClient: tokenClient, storage: storage,
            monotonicNow: { clock.now() })

        // First 401 refreshes `at-1 -> at-2` under `oldResource`.
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: OAuthTestFixtures.challenge, endpoint: OAuthTestFixtures.endpoint,
                operationKey: nil, sentAuthorization: "Bearer at-1", session: .shared) == .retry)

        // Protected Resource Metadata now migrates the resource to parent URI `newResource`.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: newResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read"])
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-3", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-3")

        // Server rejects `at-2` (wrong audience): must refresh silently for `newResource`, not re-authorize.
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: OAuthTestFixtures.challenge, endpoint: OAuthTestFixtures.endpoint,
                operationKey: nil, sentAuthorization: "Bearer at-2", session: .shared) == .retry)
        #expect(await delegate.capturedURLs.isEmpty)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["refresh_token", "refresh_token"])
        #expect(tokenClient.capturedRequests.last?.parameters["resource"] == newResource.absoluteString)
        #expect(storage.load(for: oldResource) == nil)
        #expect(storage.load(for: newResource)?.value == "at-3")
    }

    @Test(
        "A key-change insufficientScope preserves a valid unexpired token without refresh_token under the new resource",
        .timeLimit(.minutes(2)))
    func keyChangeInsufficientScopePreservesUsableStoredTokenWithoutRefreshToken() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let oldResource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let newResource = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-old",
                expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-old",
                clientID: "my-client"),
            for: oldResource)
        storage.save(
            OAuthAccessToken(
                value: "at-new-read",
                expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: nil,
                clientID: "my-client"),
            for: newResource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: newResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read", "files:write"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        let write401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        var entered = delegate.entered.makeAsyncIterator()

        let writeTask = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write_file", sentAuthorization: "Bearer at-old", session: .shared)
        }
        _ = try #require(await entered.next())
        let readWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call read_file", sentAuthorization: "Bearer at-old", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await writeTask.value }
        #expect(try await readWaiter.value == .retry)
        // `at-new-read` was preserved across `writeTask`'s cancellation and reused by `readWaiter`,
        // which validates `newResource` and cleans up the superseded `oldResource` key.
        #expect(storage.load(for: newResource)?.value == "at-new-read")
        #expect(storage.load(for: oldResource) == nil)
        #expect(tokenClient.capturedRequests.isEmpty)
    }

    @Test("A sequential stale-token 401 skips early reuse when the stored token lacks required scopes on the same key")
    func staleToken401SkipsEarlyReuseWhenStoredTokenLacksRequiredScopesOnSameKey() async throws {
        let write401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-read", expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-write", tokenType: "Bearer", expiresIn: 3600,
            scope: "files:read files:write", refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: OAuthTestFixtures.endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-older", session: .shared) == .retry)
        #expect(await delegate.capturedURLs.count == 1)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["authorization_code"])
        #expect(storage.load(for: resource)?.value == "at-write")
    }

    @Test("A sequential stale-token 401 skips early reuse when the stored token lacks required scopes after a PRM key change")
    func staleToken401SkipsEarlyReuseWhenStoredTokenLacksRequiredScopesAfterPRMKeyChange() async throws {
        let write401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        let storage = InMemoryOAuthTokenStorage()
        let newResource = URL(string: "https://mcp.example.com")!
        storage.save(
            OAuthAccessToken(
                value: "at-new-read", expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: nil, clientID: "my-client"),
            for: newResource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-new-write", tokenType: "Bearer", expiresIn: 3600,
            scope: "files:read files:write", refreshToken: "rt-2")
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: newResource.absoluteString,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read", "files:write"])
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: OAuthTestFixtures.endpoint, operationKey: nil,
                sentAuthorization: "Bearer at-older", session: .shared) == .retry)
        #expect(await delegate.capturedURLs.count == 1)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["authorization_code"])
        #expect(storage.load(for: newResource)?.value == "at-new-write")
    }

    @Test("A refresh whose custom serializer omits wire scope cleans mixed untrimmed and whitespace stored scopes")
    func refreshOmittingWireScopeCleansMixedUntrimmedStoredScopes() async throws {
        struct NilSerializerSelector: OAuthScopeSelecting {
            func selectScopes(challengeScopes: Set<String>?, scopesSupported: [String]?) -> Set<String>? {
                DefaultOAuthScopeSelector().selectScopes(
                    challengeScopes: challengeScopes, scopesSupported: scopesSupported)
            }
            func parseScopeString(_ scope: String) -> Set<String> {
                DefaultOAuthScopeSelector().parseScopeString(scope)
            }
            func serialize(_ scopes: Set<String>) -> String? { nil }
        }

        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-1", expiresAt: Date().addingTimeInterval(3600),
                scopes: ["  files:read  ", "   "],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1", clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-2")
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient, storage: storage,
            scopeSelector: NilSerializerSelector())

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: OAuthTestFixtures.challenge, endpoint: OAuthTestFixtures.endpoint,
                operationKey: nil, sentAuthorization: "Bearer at-1", session: .shared) == .retry)
        #expect(tokenClient.capturedParameters?["scope"] == nil)
        #expect(storage.load(for: resource)?.scopes == ["files:read"])
    }

    @Test("An unexpired narrower access token without a refresh token is preserved if a wider 401 re-auth is cancelled")
    func unexpiredNarrowerTokenWithoutRefreshTokenIsPreservedOnWider401Cancel() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-read-only",
                expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: nil,
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: false),
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write"]),
            tokenClient: tokenClient, storage: storage)

        await delegate.release()
        let write401 = ["WWW-Authenticate": #"Bearer scope="files:read files:write""#]
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write_file", sentAuthorization: "Bearer at-read-only", session: .shared)
        }
        #expect(storage.load(for: resource)?.value == "at-read-only")
        let headers = try await authorizer.authorizationHeaders(for: OAuthTestFixtures.endpoint, method: "POST")
        #expect(headers["Authorization"] == "Bearer at-read-only")
    }

    @Test("A refresh omitting wire scope strips additionalTokenRequestParameters scope while keeping other custom parameters")
    func refreshStripsAdditionalTokenRequestScopeWhenOmittingWireScope() async throws {
        struct FixedSerializerSelector: OAuthScopeSelecting {
            let serializedValue: String?
            func selectScopes(challengeScopes: Set<String>?, scopesSupported: [String]?) -> Set<String>? {
                DefaultOAuthScopeSelector().selectScopes(
                    challengeScopes: challengeScopes, scopesSupported: scopesSupported)
            }
            func parseScopeString(_ scope: String) -> Set<String> {
                DefaultOAuthScopeSelector().parseScopeString(scope)
            }
            func serialize(_ scopes: Set<String>) -> String? { serializedValue }
        }

        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        let scopeless401 = ["WWW-Authenticate": "Bearer"]

        // (1) Empty stored scopes.
        do {
            let storage = InMemoryOAuthTokenStorage()
            storage.save(
                OAuthAccessToken(
                    value: "at-empty",
                    expiresAt: Date().addingTimeInterval(-60),
                    scopes: [],
                    authorizationServer: URL(string: "https://auth.example.com")!,
                    refreshToken: "rt-1",
                    clientID: "my-client"),
                for: resource)
            let delegate = OAuthAuthorizationURLCapture()
            let tokenClient = MockTokenClient()
            tokenClient.tokenResponse = OAuthTokenResponse(
                accessToken: "at-refreshed-empty", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
            var config = OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true)
            config.additionalTokenRequestParameters = ["scope": "admin:all", "audience": "mcp"]
            let authorizer = OAuthTestFixtures.authorizer(
                config,
                discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"]),
                tokenClient: tokenClient, storage: storage)

            #expect(
                try await authorizer.handleChallenge(
                    statusCode: 401, headers: scopeless401, endpoint: OAuthTestFixtures.endpoint, operationKey: nil,
                    session: .shared))
            #expect(await delegate.capturedURLs.isEmpty)
            #expect(tokenClient.capturedRequests.count == 1)
            #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
            #expect(tokenClient.capturedParameters?["scope"] == nil)
            #expect(tokenClient.capturedParameters?["audience"] == "mcp")
            let stored = try #require(storage.load(for: resource))
            #expect(stored.value == "at-refreshed-empty")
            #expect(stored.scopes == [])
            #expect(stored.refreshToken == "rt-1")
        }

        // (2) Whitespace-only stored scopes.
        do {
            let storage = InMemoryOAuthTokenStorage()
            storage.save(
                OAuthAccessToken(
                    value: "at-whitespace",
                    expiresAt: Date().addingTimeInterval(-60),
                    scopes: ["   ", "\t"],
                    authorizationServer: URL(string: "https://auth.example.com")!,
                    refreshToken: "rt-2",
                    clientID: "my-client"),
                for: resource)
            let delegate = OAuthAuthorizationURLCapture()
            let tokenClient = MockTokenClient()
            tokenClient.tokenResponse = OAuthTokenResponse(
                accessToken: "at-refreshed-whitespace", tokenType: "Bearer", expiresIn: 3600, scope: nil,
                refreshToken: nil)
            var config = OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true)
            config.additionalTokenRequestParameters = ["scope": "admin:all", "audience": "mcp"]
            let authorizer = OAuthTestFixtures.authorizer(
                config,
                discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"]),
                tokenClient: tokenClient, storage: storage)

            #expect(
                try await authorizer.handleChallenge(
                    statusCode: 401, headers: scopeless401, endpoint: OAuthTestFixtures.endpoint, operationKey: nil,
                    session: .shared))
            #expect(await delegate.capturedURLs.isEmpty)
            #expect(tokenClient.capturedRequests.count == 1)
            #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
            #expect(tokenClient.capturedParameters?["scope"] == nil)
            #expect(tokenClient.capturedParameters?["audience"] == "mcp")
            let stored = try #require(storage.load(for: resource))
            #expect(stored.value == "at-refreshed-whitespace")
            #expect(stored.scopes == [])
            #expect(stored.refreshToken == "rt-2")
        }

        // (3) Non-empty stored scopes when custom serializer returns nil or whitespace.
        for serializedValue in [nil, "   "] as [String?] {
            let storage = InMemoryOAuthTokenStorage()
            storage.save(
                OAuthAccessToken(
                    value: "at-non-empty",
                    expiresAt: Date().addingTimeInterval(-60),
                    scopes: ["files:read"],
                    authorizationServer: URL(string: "https://auth.example.com")!,
                    refreshToken: "rt-3",
                    clientID: "my-client"),
                for: resource)
            let delegate = OAuthAuthorizationURLCapture()
            let tokenClient = MockTokenClient()
            tokenClient.tokenResponse = OAuthTokenResponse(
                accessToken: "at-refreshed-custom", tokenType: "Bearer", expiresIn: 3600, scope: nil,
                refreshToken: nil)
            var config = OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true)
            config.additionalTokenRequestParameters = ["scope": "admin:all", "audience": "mcp"]
            let authorizer = OAuthTestFixtures.authorizer(
                config,
                discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"]),
                tokenClient: tokenClient, storage: storage,
                scopeSelector: FixedSerializerSelector(serializedValue: serializedValue))

            #expect(
                try await authorizer.handleChallenge(
                    statusCode: 401, headers: OAuthTestFixtures.challenge, endpoint: OAuthTestFixtures.endpoint,
                    operationKey: nil, session: .shared))
            #expect(await delegate.capturedURLs.isEmpty)
            #expect(tokenClient.capturedRequests.count == 1)
            #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
            #expect(tokenClient.capturedParameters?["scope"] == nil)
            #expect(tokenClient.capturedParameters?["audience"] == "mcp")
            let stored = try #require(storage.load(for: resource))
            #expect(stored.value == "at-refreshed-custom")
            #expect(stored.scopes == ["files:read"])
            #expect(stored.refreshToken == "rt-3")
        }
    }

    @Test("A 403 insufficient_scope normalizes stored scopes for upgraded scopes, attemptKey, and empty-scope omission")
    func stepUp403NormalizesStoredScopesForUpgradedScopesAndAttemptKey() async throws {
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)

        // (1) Untrimmed, multi-token, and whitespace-only stored scopes normalize on wire and attemptKey.
        do {
            let storage = InMemoryOAuthTokenStorage()
            storage.save(
                OAuthAccessToken(
                    value: "at-dirty",
                    expiresAt: Date().addingTimeInterval(3600),
                    scopes: ["  files:read  offline_access  ", "   ", "  files:read  ", " offline_access "],
                    authorizationServer: URL(string: "https://auth.example.com")!,
                    refreshToken: "rt-1",
                    clientID: "my-client"),
                for: resource)
            let delegate = OAuthAuthorizationURLCapture()
            let tokenClient = MockTokenClient()
            tokenClient.tokenResponse = OAuthTokenResponse(
                accessToken: "at-stepped-up", tokenType: "Bearer", expiresIn: 3600,
                scope: "files:read files:write", refreshToken: "rt-2")
            var config = OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true)
            config.authorizationLimits.maximumScopeUpgradeAttempts = 1
            let authorizer = OAuthTestFixtures.authorizer(
                config,
                discovery: OAuthTestFixtures.discovery(
                    scopesSupported: ["files:read", "files:write", "offline_access"]),
                tokenClient: tokenClient, storage: storage)

            let insufficient = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
            #expect(
                try await authorizer.handleChallenge(
                    statusCode: 403, headers: insufficient, endpoint: OAuthTestFixtures.endpoint,
                    operationKey: "tools/call:write", session: .shared))
            let authURL = try #require(await delegate.capturedURL)
            let authScopeParam = URLComponents(url: authURL, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "scope" })?.value
            #expect(authScopeParam == "files:read files:write offline_access")
            #expect(tokenClient.capturedParameters?["grant_type"] == "authorization_code")
            #expect(tokenClient.capturedParameters?["scope"] == "files:read files:write offline_access")
            #expect(storage.load(for: resource)?.scopes == ["files:read", "files:write"])

            // Second 403 for the same operation + "files:write" shares the normalized attemptKey
            // (excluding offline_access) and stops without re-prompting.
            #expect(
                try await authorizer.handleChallenge(
                    statusCode: 403, headers: insufficient, endpoint: OAuthTestFixtures.endpoint,
                    operationKey: "tools/call:write", session: .shared) == false)
            #expect(await delegate.capturedURLs.count == 1)
            #expect(tokenClient.capturedRequests.count == 1)
        }

        // (2) Whitespace-only stored scopes with empty scope="" and PRM scopes_supported: nil omit wire scope
        // and do not add standalone offline_access.
        do {
            let storage = InMemoryOAuthTokenStorage()
            storage.save(
                OAuthAccessToken(
                    value: "at-whitespace",
                    expiresAt: Date().addingTimeInterval(3600),
                    scopes: ["   "],
                    authorizationServer: URL(string: "https://auth.example.com")!,
                    refreshToken: "rt-1",
                    clientID: "my-client"),
                for: resource)
            let delegate = OAuthAuthorizationURLCapture()
            let tokenClient = MockTokenClient()
            tokenClient.tokenResponse = OAuthTokenResponse(
                accessToken: "at-stepped-empty", tokenType: "Bearer", expiresIn: 3600, scope: nil,
                refreshToken: "rt-2")
            let discovery = OAuthTestFixtures.discovery(scopesSupported: ["offline_access"])
            discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
                resource: nil,
                authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
                scopesSupported: nil)
            let authorizer = OAuthTestFixtures.authorizer(
                OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
                discovery: discovery, tokenClient: tokenClient, storage: storage)

            let emptyScope403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="""#]
            #expect(
                try await authorizer.handleChallenge(
                    statusCode: 403, headers: emptyScope403, endpoint: OAuthTestFixtures.endpoint,
                    operationKey: "tools/call:empty", session: .shared))
            let authURL = try #require(await delegate.capturedURL)
            let authScopeItem = URLComponents(url: authURL, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "scope" })
            #expect(authScopeItem == nil)
            #expect(tokenClient.capturedParameters?["grant_type"] == "authorization_code")
            #expect(tokenClient.capturedParameters?["scope"] == nil)
            #expect(storage.load(for: resource)?.scopes == [])
        }
    }
}
#endif
