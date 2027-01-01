#if HTTPClient
@preconcurrency import Foundation
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// SEP-2207: `offline_access` in the authorization code grant and the refreshes of its tokens.
@Suite("OAuthAuthorizer offline_access (SEP-2207)")
struct OAuthOfflineAccessTests {
    let endpoint = OAuthTestFixtures.endpoint
    let challenge = OAuthTestFixtures.challenge
    let redirectURI = OAuthTestFixtures.redirectURI

    static func discovery(scopesSupported: [String]?) -> MockDiscoveryClient {
        OAuthTestFixtures.discovery(scopesSupported: scopesSupported)
    }

    func authorizer(
        _ configuration: OAuthConfiguration,
        discovery: MockDiscoveryClient,
        tokenClient: MockTokenClient,
        storage: any OAuthTokenStorage = InMemoryOAuthTokenStorage(),
        scopeSelector: any OAuthScopeSelecting = DefaultOAuthScopeSelector()
    ) -> OAuthAuthorizer {
        OAuthTestFixtures.authorizer(
            configuration,
            discovery: discovery,
            tokenClient: tokenClient,
            storage: storage,
            scopeSelector: scopeSelector)
    }

    func authorizationCode(
        _ delegate: OAuthAuthorizationURLCapture, requestsOfflineAccess: Bool = true
    ) -> OAuthConfiguration {
        OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: requestsOfflineAccess)
    }

    /// Runs the authorization code grant once and returns the `scope` of the
    /// authorization URL and of the token request.
    func run(
        requestsOfflineAccess: Bool,
        scopesSupported: [String]?,
        prmScopesSupported: [String]? = nil,
        headers: [String: String]? = nil
    ) async throws -> (authorization: Set<String>?, token: Set<String>?) {
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        let discovery = Self.discovery(scopesSupported: scopesSupported)
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: prmScopesSupported)
        let authorizer = authorizer(
            authorizationCode(delegate, requestsOfflineAccess: requestsOfflineAccess),
            discovery: discovery, tokenClient: tokenClient)

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: headers ?? challenge, endpoint: endpoint, operationKey: nil,
                session: .shared))
        _ = try #require(await delegate.capturedURL)
        return (await delegate.capturedScopes, Self.scopes(tokenClient.capturedParameters?["scope"]))
    }

    static func scopes(_ value: String?) -> Set<String>? {
        OAuthTestFixtures.scopes(value)
    }

    // MARK: - Authorization code grant

    @Test("Adds offline_access to the authorization and token requests when enabled and supported")
    func addsWhenEnabledAndSupported() async throws {
        let scope = try await run(requestsOfflineAccess: true, scopesSupported: ["files:read", "offline_access"])
        #expect(scope.authorization == ["files:read", "offline_access"])
        #expect(scope.token == ["files:read", "offline_access"])
    }

    @Test("Leaves scopes unchanged when the option is off (the default)")
    func defaultIsOff() async throws {
        #expect(
            OAuthConfiguration(grantType: .authorizationCode, authentication: .publicClient(clientID: "c"))
                .requestsOfflineAccess == false)
        let scope = try await run(requestsOfflineAccess: false, scopesSupported: ["files:read", "offline_access"])
        #expect(scope.authorization == ["files:read"])
        #expect(scope.token == ["files:read"])
    }

    @Test(
        "Leaves scopes unchanged when the authorization server does not list offline_access",
        arguments: [["files:read"], [], nil] as [[String]?])
    func notAddedWhenUnsupported(scopesSupported: [String]?) async throws {
        let scope = try await run(requestsOfflineAccess: true, scopesSupported: scopesSupported)
        #expect(scope.authorization == ["files:read"])
        #expect(scope.token == ["files:read"])
    }

    @Test("Omits scope entirely when no scope was selected, even when enabled")
    func noScopeStaysOmitted() async throws {
        let scope = try await run(
            requestsOfflineAccess: true, scopesSupported: ["offline_access"],
            headers: [
                "WWW-Authenticate":
                    "Bearer resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\""
            ])
        #expect(scope.authorization == nil)
        #expect(scope.token == nil)
    }

    @Test("Adds offline_access to scopes taken from the protected resource metadata")
    func addsToProtectedResourceMetadataScopes() async throws {
        let scope = try await run(
            requestsOfflineAccess: true, scopesSupported: ["files:read", "offline_access"],
            prmScopesSupported: ["files:read"],
            headers: [
                "WWW-Authenticate":
                    "Bearer resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\""
            ])
        #expect(scope.authorization == ["files:read", "offline_access"])
        #expect(scope.token == ["files:read", "offline_access"])
    }

    @Test("Never sends offline_access on its own for an empty scope challenge")
    func emptyChallengeScopeGetsNoOfflineAccess() async throws {
        let scope = try await run(
            requestsOfflineAccess: true, scopesSupported: ["offline_access"],
            headers: ["WWW-Authenticate": #"Bearer scope="""#])
        #expect(scope.authorization?.contains("offline_access") != true)
        #expect(scope.token?.contains("offline_access") != true)
    }

    @Test("A token granted without a scope in the response stores offline_access with its refresh token")
    func storesOfflineAccessScope() async throws {
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-1", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-1")
        let storage = InMemoryOAuthTokenStorage()
        let authorizer = authorizer(
            authorizationCode(delegate),
            discovery: Self.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil, session: .shared))
        let stored = try #require(
            storage.load(for: try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)))
        #expect(stored.scopes == ["files:read", "offline_access"])
        #expect(stored.refreshToken == "rt-1")
    }

    // MARK: - Refresh

    /// Stores a rejected token with `scopes` and a refresh token, answers a
    /// 401 for `files:read`, and returns the refresh request's `scope` and
    /// the token stored afterwards.
    func refresh(
        requestsOfflineAccess: Bool, storedScopes: Set<String>, responseScope: String? = nil
    ) async throws -> (requested: Set<String>?, stored: OAuthAccessToken?, tokenClient: MockTokenClient) {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "rejected-access-token",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: storedScopes,
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "refreshed-access-token", tokenType: "Bearer", expiresIn: 3600, scope: responseScope,
            refreshToken: nil)
        let authorizer = authorizer(
            authorizationCode(OAuthAuthorizationURLCapture(), requestsOfflineAccess: requestsOfflineAccess),
            discovery: Self.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        return (Self.scopes(tokenClient.capturedParameters?["scope"]), storage.load(for: resource), tokenClient)
    }

    @Test("A refresh after a 401 keeps offline_access in the request and in the stored scopes")
    func refreshKeepsOfflineAccess() async throws {
        let result = try await refresh(requestsOfflineAccess: true, storedScopes: ["files:read", "offline_access"])
        #expect(result.requested == ["files:read", "offline_access"])
        #expect(result.stored?.value == "refreshed-access-token")
        #expect(result.stored?.scopes == ["files:read", "offline_access"])
        // RFC 6749 §6: the old refresh token stays when no new one is issued.
        #expect(result.stored?.refreshToken == "rt-1")
    }

    @Test("A refresh with the option off sends the stored scopes unchanged")
    func refreshWithOptionOff() async throws {
        let result = try await refresh(requestsOfflineAccess: false, storedScopes: ["files:read"])
        #expect(result.requested == ["files:read"])
        #expect(result.stored?.scopes == ["files:read"])
    }

    @Test("A refresh stores the scope the authorization server grants")
    func refreshStoresGrantedScope() async throws {
        let result = try await refresh(
            requestsOfflineAccess: true, storedScopes: ["files:read", "offline_access"], responseScope: "files:read")
        #expect(result.requested == ["files:read", "offline_access"])
        #expect(result.stored?.scopes == ["files:read"])
    }

    @Test("A refresh does not add offline_access when the stored token was never granted it")
    func refreshDoesNotEscalateWithoutOfflineAccess() async throws {
        let result = try await refresh(requestsOfflineAccess: true, storedScopes: ["files:read"])
        #expect(result.requested == ["files:read"])
        #expect(result.stored?.scopes == ["files:read"])
    }

    @Test(
        "Proactive renewal preserves offline_access only when the stored token holds it",
        arguments: [
            (["files:read", "offline_access"], ["files:read", "offline_access"]),
            (["files:read"], ["files:read"]),
        ] as [(Set<String>, Set<String>)]
    )
    func proactiveRenewalRespectsGrantedOfflineAccess(
        storedScopes: Set<String>, expectedRefreshScopes: Set<String>
    ) async throws {
        let tokenClient = MockTokenClient()
        let storage = InMemoryOAuthTokenStorage()
        let authorizer = authorizer(
            authorizationCode(OAuthAuthorizationURLCapture(), requestsOfflineAccess: true),
            discovery: Self.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient, storage: storage)
        // Initial 401 populates cached authorization server metadata.
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil, session: .shared))

        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "due-for-renewal",
                expiresAt: Date().addingTimeInterval(10),
                scopes: storedScopes,
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-proactive",
                clientID: "my-client"),
            for: resource)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "renewed-access-token", tokenType: "Bearer", expiresIn: 3600,
            scope: nil, refreshToken: nil)
        try await authorizer.prepare(for: endpoint, session: .shared)

        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(Self.scopes(tokenClient.capturedParameters?["scope"]) == expectedRefreshScopes)
        #expect(storage.load(for: resource)?.scopes == expectedRefreshScopes)
    }

    @Test(
        "A client credentials refresh ignores requestsOfflineAccess and preserves granted scopes",
        arguments: [
            (["files:read"], true, ["files:read"]),
            (["files:read", "offline_access"], false, ["files:read", "offline_access"]),
            (["files:read", "offline_access"], true, ["files:read", "offline_access"]),
        ] as [(Set<String>, Bool, Set<String>)]
    )
    func clientCredentialsRefreshIgnoresOption(
        storedScopes: Set<String>, requestsOfflineAccess: Bool, expectedRefreshScopes: Set<String>
    ) async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "rejected-cc-token",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: storedScopes,
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-cc",
                clientID: "client"),
            for: resource)
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "refreshed-cc-token", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        var config = OAuthConfiguration.clientCredentials(
            authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret"))
        config.requestsOfflineAccess = requestsOfflineAccess
        let authorizer = authorizer(
            config, discovery: Self.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(Self.scopes(tokenClient.capturedParameters?["scope"]) == expectedRefreshScopes)
    }

    @Test("A refresh after a 401 does not add offline_access when the token was not granted it")
    func refreshDoesNotAddUngrantedOfflineAccess() async throws {
        let result = try await refresh(
            requestsOfflineAccess: true, storedScopes: ["files:read"], responseScope: nil)
        #expect(result.requested == ["files:read"])
        #expect(result.stored?.value == "refreshed-access-token")
        #expect(result.stored?.scopes == ["files:read"])
        #expect(result.stored?.refreshToken == "rt-1")
    }

    @Test("A refresh after a 401 omits wire scope when the stored token has no recorded scopes")
    func refreshWithEmptyStoredScopesOmitsWireScope() async throws {
        let result = try await refresh(
            requestsOfflineAccess: true, storedScopes: [], responseScope: nil)
        #expect(result.requested == nil)
        #expect(result.stored?.value == "refreshed-access-token")
        #expect(result.stored?.scopes == [])
        #expect(result.stored?.refreshToken == "rt-1")
    }

    @Test("A refresh against a strict RFC 6749 §6 server keeps the refresh token and avoids browser sign-in")
    func refreshAgainstStrictServerPreservesRefreshToken() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "rejected-access-token",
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
                Self.scopes(parameters["scope"])?.contains("offline_access") == true
            {
                throw OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 400, oauthError: "invalid_scope")
            }
            return OAuthTokenResponse(
                accessToken: "refreshed-access-token", tokenType: "Bearer", expiresIn: 3600, scope: nil,
                refreshToken: nil)
        }
        let authorizer = authorizer(
            authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: Self.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(await delegate.capturedURLs.isEmpty)
        #expect(tokenClient.capturedRequests.count == 1)
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(Self.scopes(tokenClient.capturedParameters?["scope"]) == ["files:read"])
        let stored = try #require(storage.load(for: resource))
        #expect(stored.value == "refreshed-access-token")
        #expect(stored.scopes == ["files:read"])
        #expect(stored.refreshToken == "rt-1")
    }

    @Test("A cached-metadata 401 refresh after a narrowed grant does not request offline_access again")
    func refreshAfterNarrowedGrantDoesNotReaddOfflineAccess() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-1", tokenType: "Bearer", expiresIn: 3600, scope: "files:read", refreshToken: "rt-1")
        let discovery = Self.discovery(scopesSupported: ["files:read", "offline_access"])
        let authorizer = authorizer(
            authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(await delegate.capturedURLs.count == 1)
        #expect(discovery.fetchProtectedResourceMetadataCallCount == 1)
        #expect(storage.load(for: resource)?.scopes == ["files:read"])

        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(await delegate.capturedURLs.count == 1)
        #expect(discovery.fetchProtectedResourceMetadataCallCount == 1)
        #expect(tokenClient.capturedRequests.count == 2)
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(Self.scopes(tokenClient.capturedParameters?["scope"]) == ["files:read"])
        let stored = try #require(storage.load(for: resource))
        #expect(stored.value == "at-2")
        #expect(stored.scopes == ["files:read"])
        #expect(stored.refreshToken == "rt-1")
    }

    @Test("A proactive refresh via prepare(for:session:) does not add offline_access when the token was not granted it")
    func proactiveRefreshDoesNotAddUngrantedOfflineAccess() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-initial", tokenType: "Bearer", expiresIn: 3600, scope: "files:read", refreshToken: "rt-1")
        let authorizer = authorizer(
            authorizationCode(OAuthAuthorizationURLCapture(), requestsOfflineAccess: true),
            discovery: Self.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil, session: .shared))
        storage.save(
            OAuthAccessToken(
                value: "at-expiring",
                expiresAt: Date().addingTimeInterval(30),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-proactive", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)

        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(tokenClient.capturedRequests.count == 2)
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(Self.scopes(tokenClient.capturedParameters?["scope"]) == ["files:read"])
        let stored = try #require(storage.load(for: resource))
        #expect(stored.value == "at-proactive")
        #expect(stored.scopes == ["files:read"])
        #expect(stored.refreshToken == "rt-1")
    }

    @Test("A proactive refresh via prepare(for:session:) keeps offline_access when the token was granted it")
    func proactiveRefreshKeepsGrantedOfflineAccess() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-initial", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: "rt-1")
        let authorizer = authorizer(
            authorizationCode(OAuthAuthorizationURLCapture(), requestsOfflineAccess: true),
            discovery: Self.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil, session: .shared))
        storage.save(
            OAuthAccessToken(
                value: "at-expiring",
                expiresAt: Date().addingTimeInterval(30),
                scopes: ["files:read", "offline_access"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-proactive", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)

        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(tokenClient.capturedRequests.count == 2)
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(Self.scopes(tokenClient.capturedParameters?["scope"]) == ["files:read", "offline_access"])
        let stored = try #require(storage.load(for: resource))
        #expect(stored.value == "at-proactive")
        #expect(stored.scopes == ["files:read", "offline_access"])
        #expect(stored.refreshToken == "rt-1")
    }

    @Test("A second refresh after a refresh response narrows away offline_access does not request it again")
    func refreshAfterRefreshNarrowedScopeDoesNotReaddOfflineAccess() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-initial",
                expiresAt: Date().addingTimeInterval(-60),
                scopes: ["files:read", "offline_access"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-narrowed", tokenType: "Bearer", expiresIn: 3600, scope: "files:read",
            refreshToken: "rt-2")
        let authorizer = authorizer(
            authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: Self.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(Self.scopes(tokenClient.capturedParameters?["scope"]) == ["files:read", "offline_access"])
        #expect(storage.load(for: resource)?.scopes == ["files:read"])

        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-second", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(await delegate.capturedURLs.isEmpty)
        #expect(tokenClient.capturedRequests.count == 2)
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(Self.scopes(tokenClient.capturedParameters?["scope"]) == ["files:read"])
        let stored = try #require(storage.load(for: resource))
        #expect(stored.value == "at-second")
        #expect(stored.scopes == ["files:read"])
        #expect(stored.refreshToken == "rt-2")
    }

    @Test("A 401 refresh preserves granted offline_access even when AS metadata omits scopes_supported")
    func refreshKeepsGrantedOfflineAccessWhenASMetadataOmitsScopesSupported() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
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
            accessToken: "at-refreshed", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        let authorizer = authorizer(
            authorizationCode(OAuthAuthorizationURLCapture(), requestsOfflineAccess: true),
            discovery: Self.discovery(scopesSupported: nil),
            tokenClient: tokenClient, storage: storage)

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(Self.scopes(tokenClient.capturedParameters?["scope"]) == ["files:read", "offline_access"])
        #expect(storage.load(for: resource)?.scopes == ["files:read", "offline_access"])
    }

    @Test(
        "A 401 naming offline_access still refreshes a token that holds a refresh token without offline_access in stored scopes"
    )
    func refreshSucceedsWhen401ChallengeIncludesOfflineAccessNotInTokenScopes() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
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
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-refreshed", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        let authorizer = authorizer(
            authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: Self.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        let challengeWithOfflineAccess = ["WWW-Authenticate": #"Bearer scope="files:read offline_access""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challengeWithOfflineAccess, endpoint: endpoint, operationKey: nil,
                session: .shared))
        #expect(await delegate.capturedURLs.isEmpty)
        #expect(tokenClient.capturedRequests.count == 1)
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(Self.scopes(tokenClient.capturedParameters?["scope"]) == ["files:read"])
        let stored = try #require(storage.load(for: resource))
        #expect(stored.value == "at-refreshed")
        #expect(stored.scopes == ["files:read"])
        #expect(stored.refreshToken == "rt-1")
    }

    // MARK: - Step-up (403 insufficient_scope)

    @Test("A step-up adds offline_access and does not get an extra attempt for it")
    func stepUpAttemptsIgnoreOfflineAccess() async throws {
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        // The first grant answers without offline_access; the step-up's
        // response names no scope, so the stored token gets the requested ones.
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-1", tokenType: "Bearer", expiresIn: 3600, scope: "files:read", refreshToken: nil)
        var config = authorizationCode(delegate)
        config.authorizationLimits.maximumScopeUpgradeAttempts = 1
        let authorizer = authorizer(
            config, discovery: Self.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient)
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil, session: .shared))

        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        let insufficient = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 403, headers: insufficient, endpoint: endpoint, operationKey: "tools/call:write",
                session: .shared))
        #expect(await delegate.capturedScopes == ["files:read", "files:write", "offline_access"])
        #expect(Self.scopes(tokenClient.capturedParameters?["scope"]) == ["files:read", "files:write", "offline_access"])

        // Same operation, same scopes: the limit of one attempt is used up,
        // although the stored scopes now include offline_access.
        let presented = await delegate.capturedURLs.count
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 403, headers: insufficient, endpoint: endpoint, operationKey: "tools/call:write",
                session: .shared) == false)
        #expect(await delegate.capturedURLs.count == presented)
    }

    // MARK: - Other grants

    @Test("The client credentials grant ignores the option")
    func clientCredentialsIgnoresOption() async throws {
        let tokenClient = MockTokenClient()
        var config = OAuthConfiguration.clientCredentials(
            authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret"))
        config.requestsOfflineAccess = true
        let authorizer = authorizer(
            config, discovery: Self.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenClient: tokenClient)
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(tokenClient.capturedParameters?["grant_type"] == "client_credentials")
        #expect(tokenClient.capturedParameters?["scope"] == "files:read")
    }

    @Test("The jwt-bearer grant ignores the option")
    func jwtBearerIgnoresOption() async throws {
        let tokenClient = MockTokenClient()
        func part(_ object: [String: Any]) -> String {
            (try! JSONSerialization.data(withJSONObject: object)).base64URLEncodedString()
        }
        let assertion = "\(part(["alg": "none"])).\(part(["aud": "https://auth.example.com", "sub": "w"])).sig"
        var config = OAuthConfiguration.jwtBearer(assertionProvider: { _, _ in assertion })
        config.allowsDiscoveredAuthorizationServer = true
        config.requestsOfflineAccess = true
        let authorizer = OAuthAuthorizer(
            configuration: config, tokenStorage: InMemoryOAuthTokenStorage(), urlValidator: MockURLValidator(),
            discoveryClient: Self.discovery(scopesSupported: ["files:read", "offline_access"]),
            tokenEndpointClient: tokenClient, clientRegistrar: MockClientRegistrar(),
            authCodeFlow: MockAuthCodeFlow())
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: challenge, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(tokenClient.capturedParameters?["grant_type"] == "urn:ietf:params:oauth:grant-type:jwt-bearer")
        #expect(tokenClient.capturedParameters?["scope"] == "files:read")
    }

    // MARK: - Metadata and helper

    @Test(
        "Authorization server metadata decodes scopes_supported",
        arguments: [
            (#""scopes_supported":["openid","offline_access"],"#, ["openid", "offline_access"]),
            (#""scopes_supported":[],"#, []),
            ("", nil),
            (#""scopes_supported":null,"#, nil),
        ] as [(String, [String]?)])
    func decodesScopesSupported(field: String, expected: [String]?) throws {
        let json = Data(#"{\#(field)"issuer":"https://auth.example.com"}"#.utf8)
        let metadata = try JSONDecoder().decode(OAuthAuthorizationServerMetadata.self, from: json)
        #expect(metadata.scopesSupported == expected)
        #expect(metadata.issuer == URL(string: "https://auth.example.com"))
    }

    @Test("addingOfflineAccess keeps nil and empty scope sets")
    func helperKeepsNilAndEmpty() {
        var metadata = MockDiscoveryClient().authorizationServerMetadataResult.metadata
        metadata.scopesSupported = ["offline_access"]
        #expect(OAuthAuthorizer.addingOfflineAccess(to: nil, if: true, asMetadata: metadata) == nil)
        #expect(OAuthAuthorizer.addingOfflineAccess(to: [], if: true, asMetadata: metadata) == [])
        #expect(
            OAuthAuthorizer.addingOfflineAccess(to: ["a"], if: true, asMetadata: metadata) == ["a", "offline_access"])
        #expect(OAuthAuthorizer.addingOfflineAccess(to: ["a"], if: false, asMetadata: metadata) == ["a"])
    }
}
#endif
