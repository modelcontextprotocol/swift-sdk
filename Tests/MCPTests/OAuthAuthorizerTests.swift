#if HTTPClient
@preconcurrency import Foundation
import Crypto
import Synchronization
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// MARK: - Mock Implementations

/// Counts the validator calls of concurrent challenges; `shouldThrow` fails each check.
final class MockURLValidator: OAuthURLValidating, Sendable {
    private struct Counts {
        var https = 0
        var authorizationServer = 0
        var redirectURI = 0
        var error: (any Error)?
    }
    private let counts = Mutex(Counts())

    var validateHTTPSOrLoopbackCallCount: Int { counts.withLock { $0.https } }
    var validateAuthorizationServerCallCount: Int { counts.withLock { $0.authorizationServer } }
    var validateRedirectURICallCount: Int { counts.withLock { $0.redirectURI } }
    var shouldThrow: (any Error)? {
        get { counts.withLock { $0.error } }
        set { counts.withLock { $0.error = newValue } }
    }

    func validateHTTPSOrLoopback(_ url: URL, context: String) throws {
        let error = counts.withLock { counts in
            counts.https += 1
            return counts.error
        }
        if let error { throw error }
    }

    func validateAuthorizationServer(_ url: URL, context: String) throws {
        let error = counts.withLock { counts in
            counts.authorizationServer += 1
            return counts.error
        }
        if let error { throw error }
    }

    func validateRedirectURI(_ url: URL) throws {
        let error = counts.withLock { counts in
            counts.redirectURI += 1
            return counts.error
        }
        if let error { throw error }
    }

    func isPrivateIPHost(_ host: String) -> Bool { false }
}

final class MockDiscoveryClient: OAuthDiscoveryFetching, @unchecked Sendable {
    var fetchProtectedResourceMetadataCallCount = 0
    var fetchAuthorizationServerMetadataCallCount = 0
    let metadataDiscovery: any OAuthMetadataDiscovering = DefaultOAuthMetadataDiscovery()

    var protectedResourceMetadataResult: DiscoveredProtectedResourceMetadata
    var authorizationServerMetadataResult: (server: URL, metadata: OAuthAuthorizationServerMetadata)

    init(
        authorizationServer: URL = URL(string: "https://auth.example.com")!,
        tokenEndpoint: URL = URL(string: "https://auth.example.com/token")!
    ) {
        self.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil,
            authorizationServers: [authorizationServer],
            scopesSupported: nil
        )
        self.authorizationServerMetadataResult = (
            server: authorizationServer,
            metadata: OAuthAuthorizationServerMetadata(
                issuer: authorizationServer,
                authorizationEndpoint: URL(string: "https://auth.example.com/authorize"),
                tokenEndpoint: tokenEndpoint,
                registrationEndpoint: nil,
                codeChallengeMethodsSupported: ["S256"],
                tokenEndpointAuthMethodsSupported: nil,
                clientIDMetadataDocumentSupported: nil
            )
        )
    }

    /// The `reportRefused` of the last authorization server metadata fetch.
    var lastReportRefused: Bool?
    /// While set, every candidate is refused with it before a request, as
    /// ``OAuthDiscoveryClient`` does: it is thrown with `reportRefused`, and
    /// `authorizationServerMetadataDiscoveryFailed` without.
    var candidateRefusal: Error?

    /// Thrown by the next protected resource metadata fetch, then cleared.
    var protectedResourceMetadataError: Error?
    /// The `trustedIssuer` of the last authorization server metadata fetch.
    var lastTrustedIssuer: URL?
    /// Thrown by authorization server metadata fetches while set.
    var authorizationServerMetadataError: Error?
    /// The `candidates` of the last protected resource metadata fetch.
    var lastProtectedResourceMetadataCandidates: [URL] = []
    /// The `allowingLoopback` of the last authorization server metadata fetch.
    var lastAllowingLoopback: Bool?

    func fetchProtectedResourceMetadata(candidates: [URL], fallbackIssuer: URL?, session: URLSession) async throws -> DiscoveredProtectedResourceMetadata {
        fetchProtectedResourceMetadataCallCount += 1
        lastProtectedResourceMetadataCandidates = candidates
        if let error = protectedResourceMetadataError {
            protectedResourceMetadataError = nil
            throw error
        }
        return protectedResourceMetadataResult
    }

    func fetchAuthorizationServerMetadata(
        candidates: [URL], trustedIssuer: URL?, reportRefused: Bool, allowingLoopback: Bool, session: URLSession
    ) async throws -> (server: URL, metadata: OAuthAuthorizationServerMetadata) {
        fetchAuthorizationServerMetadataCallCount += 1
        lastTrustedIssuer = trustedIssuer
        lastReportRefused = reportRefused
        lastAllowingLoopback = allowingLoopback
        if let error = authorizationServerMetadataError { throw error }
        if let refusal = candidateRefusal {
            throw reportRefused ? refusal : OAuthAuthorizationError.authorizationServerMetadataDiscoveryFailed
        }
        return authorizationServerMetadataResult
    }
}

final class MockTokenClient: OAuthTokenRequesting, @unchecked Sendable {
    var requestCallCount = 0
    var capturedParameters: [String: String]?
    var capturedEndpoint: URL?
    var capturedIssuer: String?
    var capturedAuthentication: OAuthConfiguration.TokenEndpointAuthentication?
    var capturedDPoP: DPoPProofSigner?
    var capturedRequests:
        [(endpoint: URL, parameters: [String: String], authentication: OAuthConfiguration.TokenEndpointAuthentication)] =
            []
    var tokenResponse = OAuthTokenResponse(
        accessToken: "mock-access-token",
        tokenType: "Bearer",
        expiresIn: 3600,
        scope: nil,
        refreshToken: nil
    )
    var onRequest: (([String: String], OAuthConfiguration.TokenEndpointAuthentication) throws -> OAuthTokenResponse?)?

    func request(
        parameters: inout [String: String],
        endpoint: URL,
        issuer: String?,
        authentication: OAuthConfiguration.TokenEndpointAuthentication,
        dpop: DPoPProofSigner?,
        session: URLSession
    ) async throws -> OAuthTokenResponse {
        requestCallCount += 1
        capturedDPoP = dpop
        capturedParameters = parameters
        capturedEndpoint = endpoint
        capturedIssuer = issuer
        capturedAuthentication = authentication
        capturedRequests.append((endpoint: endpoint, parameters: parameters, authentication: authentication))
        if let onRequest, let override = try onRequest(parameters, authentication) {
            return override
        }
        return tokenResponse
    }
}

final class MockClientRegistrar: OAuthClientRegistering, @unchecked Sendable {
    var registerCallCount = 0
    /// The authentication each registration started from.
    var registeredFrom: [OAuthConfiguration.TokenEndpointAuthentication] = []
    /// The `allowingLoopback` of the last registration.
    var lastAllowingLoopback: Bool?
    var registrationError: (any Error)?
    var registrationOutcome: OAuthClientRegistrationOutcome?
    var registrationResult: (
        response: OAuthClientRegistrationResponse,
        updatedAuthentication: OAuthConfiguration.TokenEndpointAuthentication
    )?

    func registerOutcome(
        configuration: OAuthConfiguration,
        asMetadata: OAuthAuthorizationServerMetadata,
        allowingLoopback: Bool,
        session: URLSession
    ) async throws -> OAuthClientRegistrationOutcome {
        registerCallCount += 1
        registeredFrom.append(configuration.authentication)
        lastAllowingLoopback = allowingLoopback
        if let registrationError {
            throw registrationError
        }
        if let registrationOutcome {
            return registrationOutcome
        }
        if let registrationResult {
            return .registered(
                response: registrationResult.response,
                updatedAuthentication: registrationResult.updatedAuthentication
            )
        }
        return .notNeeded
    }
}

final class MockAuthCodeFlow: OAuthAuthorizationCodeFlowing, @unchecked Sendable {
    var buildURLCallCount = 0
    var performCallCount = 0
    var authorizationCode = "mock-auth-code"
    var lastIssuer: AuthorizationCodeFlow.ExpectedIssuer?

    func buildURL(
        authorizationEndpoint: URL,
        resource: URL,
        redirectURI: URL,
        clientID: String,
        codeChallenge: String,
        scopes: Set<String>?,
        state: String,
        scopeSerializer: any OAuthScopeSelecting
    ) throws -> URL {
        buildURLCallCount += 1
        return URL(string: "https://auth.example.com/authorize?code=stub")!
    }

    func perform(
        authorizationURL: URL,
        redirectURI: URL,
        state: String,
        issuer: AuthorizationCodeFlow.ExpectedIssuer?,
        delegate: (any OAuthAuthorizationDelegate)?,
        session: URLSession
    ) async throws -> String {
        performCallCount += 1
        lastIssuer = issuer
        return authorizationCode
    }
}

// MARK: - OAuthAuthorizer Invocation Tests

@Suite("OAuthAuthorizer dependency invocations")
struct OAuthAuthorizerTests {

    let endpoint = URL(string: "https://mcp.example.com/mcp")!
    let headers401 = [
        "WWW-Authenticate":
            "Bearer resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\""
    ]

    func makeAuthorizer(
        grantType: OAuthConfiguration.GrantType = .clientCredentials,
        urlValidator: MockURLValidator = MockURLValidator(),
        discoveryClient: MockDiscoveryClient = MockDiscoveryClient(),
        tokenClient: MockTokenClient = MockTokenClient(),
        registrar: MockClientRegistrar = MockClientRegistrar(),
        authCodeFlow: MockAuthCodeFlow = MockAuthCodeFlow()
    ) -> OAuthAuthorizer {
        let config = OAuthConfiguration(
            grantType: grantType,
            authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret")
        )
        return OAuthAuthorizer(
            configuration: config,
            urlValidator: urlValidator,
            discoveryClient: discoveryClient,
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: authCodeFlow
        )
    }

    // MARK: - Component protocols

    @Test("The OAuth component protocols are Sendable")
    func componentProtocolsAreSendable() async {
        // Compiles only while both protocols refine Sendable: the child
        // tasks capture the existentials, as concurrent challenges do.
        let selector: any OAuthScopeSelecting = DefaultOAuthScopeSelector()
        let parser: any WWWAuthenticateParsing = WWWAuthenticateParser()
        let results = await withTaskGroup(of: String?.self) { group in
            group.addTask { selector.serialize(["write", "read"]) }
            group.addTask {
                parser.parseBearer(from: ["WWW-Authenticate": #"Bearer scope="read write""#])?
                    .scopes.flatMap(selector.serialize)
            }
            return await group.reduce(into: [String?]()) { $0.append($1) }
        }
        #expect(results == ["read write", "read write"])
    }

    @Test("Public OAuthAuthorizer convenience initializer supports default arguments without ambiguity")
    func publicConvenienceInitializers() {
        let config = OAuthConfiguration.clientCredentials(
            authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret")
        )
        let defaultAuthorizer = OAuthAuthorizer(configuration: config)
        let storageAuthorizer = OAuthAuthorizer(
            configuration: config,
            tokenStorage: InMemoryOAuthTokenStorage()
        )
        let customAuthorizer = OAuthAuthorizer(
            configuration: config,
            scopeSelector: DefaultOAuthScopeSelector(),
            metadataDiscovery: DefaultOAuthMetadataDiscovery()
        )
        #expect(defaultAuthorizer.maximumAuthorizationAttempts == config.authorizationLimits.maximumAuthorizationAttempts)
        #expect(storageAuthorizer.maximumAuthorizationAttempts == config.authorizationLimits.maximumAuthorizationAttempts)
        #expect(customAuthorizer.maximumAuthorizationAttempts == config.authorizationLimits.maximumAuthorizationAttempts)
    }

    // MARK: - prepare(for:session:)

    @Test("prepare checks the endpoint with urlValidator")
    func testPrepareCallsURLValidator() async throws {
        let validator = MockURLValidator()
        let authorizer = makeAuthorizer(urlValidator: validator)

        try await authorizer.prepare(for: endpoint, session: .shared)

        #expect(validator.validateHTTPSOrLoopbackCallCount == 1)
    }

    @Test("prepare propagates a validation error")
    func testPreparePropagatesValidationError() async {
        let validator = MockURLValidator()
        validator.shouldThrow = OAuthAuthorizationError.makeInsecureEndpoint(
            context: "test", url: "http://example.com")
        let authorizer = makeAuthorizer(urlValidator: validator)

        await #expect(throws: OAuthAuthorizationError.self) {
            try await authorizer.prepare(for: endpoint, session: .shared)
        }
    }

    // MARK: - handleChallenge (401 — client_credentials)

    @Test("handleChallenge 401 calls discovery and token clients")
    func testHandleChallenge401CallsDiscoveryAndTokenClient() async throws {
        let discovery = MockDiscoveryClient()
        let tokenClient = MockTokenClient()

        let authorizer = makeAuthorizer(
            discoveryClient: discovery,
            tokenClient: tokenClient
        )

        let handled = try await authorizer.handleChallenge(
            statusCode: 401,
            headers: headers401,
            endpoint: endpoint,
            operationKey: nil,
            session: .shared
        )

        #expect(handled == true)
        #expect(discovery.fetchProtectedResourceMetadataCallCount >= 1)
        #expect(discovery.fetchAuthorizationServerMetadataCallCount >= 1)
        #expect(tokenClient.requestCallCount == 1)
    }

    @Test("handleChallenge 401 uses client_credentials grant type parameter")
    func testHandleChallenge401ClientCredentialsGrantType() async throws {
        let tokenClient = MockTokenClient()
        let authorizer = makeAuthorizer(tokenClient: tokenClient)

        _ = try await authorizer.handleChallenge(
            statusCode: 401,
            headers: headers401,
            endpoint: endpoint,
            operationKey: nil,
            session: .shared
        )

        #expect(tokenClient.capturedParameters?["grant_type"] == "client_credentials")
    }

    @Test("handleChallenge 401 attaches resource parameter")
    func testHandleChallenge401AttachesResourceParameter() async throws {
        let tokenClient = MockTokenClient()
        let authorizer = makeAuthorizer(tokenClient: tokenClient)

        _ = try await authorizer.handleChallenge(
            statusCode: 401,
            headers: headers401,
            endpoint: endpoint,
            operationKey: nil,
            session: .shared
        )

        #expect(tokenClient.capturedParameters?["resource"] != nil)
    }

    // MARK: - handleChallenge (authorization_code)

    @Test("handleChallenge 401 calls authCodeFlow for authorization_code grant")
    func testHandleChallenge401AuthorizationCodeCallsFlow() async throws {
        let authCodeFlow = MockAuthCodeFlow()
        let tokenClient = MockTokenClient()

        let config = OAuthConfiguration(
            grantType: .authorizationCode,
            authentication: .publicClient(clientID: "my-client"),
            authorizationRedirectURI: URL(string: "https://app.example.com/callback")!
        )
        let authorizer = OAuthAuthorizer(
            configuration: config,
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(),
            tokenEndpointClient: tokenClient,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: authCodeFlow
        )

        _ = try await authorizer.handleChallenge(
            statusCode: 401,
            headers: headers401,
            endpoint: endpoint,
            operationKey: nil,
            session: .shared
        )

        #expect(authCodeFlow.buildURLCallCount == 1)
        #expect(authCodeFlow.performCallCount == 1)
        #expect(tokenClient.capturedParameters?["grant_type"] == "authorization_code")
        #expect(tokenClient.capturedParameters?["code"] == "mock-auth-code")
    }

    @Test("The authorization_code grant without an authorization_endpoint throws authorizationEndpointMissing")
    func testHandleChallenge401AuthorizationCodeWithoutAuthorizationEndpoint() async throws {
        let discovery = MockDiscoveryClient()
        let server = discovery.authorizationServerMetadataResult.server
        discovery.authorizationServerMetadataResult.metadata = OAuthAuthorizationServerMetadata(
            issuer: server,
            authorizationEndpoint: nil,
            tokenEndpoint: URL(string: "https://auth.example.com/token"),
            registrationEndpoint: nil,
            codeChallengeMethodsSupported: ["S256"],
            tokenEndpointAuthMethodsSupported: nil,
            clientIDMetadataDocumentSupported: nil
        )
        let authCodeFlow = MockAuthCodeFlow()
        let tokenClient = MockTokenClient()
        let authorizer = OAuthAuthorizer(
            configuration: OAuthConfiguration(
                grantType: .authorizationCode,
                authentication: .publicClient(clientID: "my-client"),
                authorizationRedirectURI: URL(string: "https://app.example.com/callback")!
            ),
            urlValidator: MockURLValidator(),
            discoveryClient: discovery,
            tokenEndpointClient: tokenClient,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: authCodeFlow
        )

        let error = await #expect(throws: OAuthAuthorizationError.self) {
            try await authorizer.handleChallenge(
                statusCode: 401,
                headers: headers401,
                endpoint: endpoint,
                operationKey: nil,
                session: .shared
            )
        }

        #expect(error == .authorizationEndpointMissing)
        #expect(authCodeFlow.buildURLCallCount == 0)
        #expect(tokenClient.requestCallCount == 0)
    }

    // MARK: - handleChallenge (403)

    @Test("handleChallenge 403 returns false for non-insufficient_scope error")
    func testHandleChallenge403NonInsufficientScope() async throws {
        let authorizer = makeAuthorizer()

        let handled = try await authorizer.handleChallenge(
            statusCode: 403,
            headers: ["WWW-Authenticate": "Bearer error=\"access_denied\""],
            endpoint: endpoint,
            operationKey: nil,
            session: .shared
        )

        #expect(handled == false)
    }

    @Test("handleChallenge 403 insufficient_scope acquires token with upgraded scopes")
    func testHandleChallenge403InsufficientScope() async throws {
        let tokenClient = MockTokenClient()
        let discovery = MockDiscoveryClient()

        let authorizer = makeAuthorizer(
            discoveryClient: discovery,
            tokenClient: tokenClient
        )

        let handled = try await authorizer.handleChallenge(
            statusCode: 403,
            headers: [
                "WWW-Authenticate":
                    "Bearer error=\"insufficient_scope\", scope=\"admin\""
            ],
            endpoint: endpoint,
            operationKey: nil,
            session: .shared
        )

        #expect(handled == true)
        #expect(tokenClient.requestCallCount == 1)
    }

    // MARK: - Client registration

    @Test("handleChallenge calls client registrar when authentication is .publicClient")
    func testHandleChallengeCallsRegistrar() async throws {
        let registrar = MockClientRegistrar()
        let config = OAuthConfiguration.clientCredentials(
            authentication: .publicClient(clientID: "plain-client"))
        let authorizer = OAuthAuthorizer(
            configuration: config,
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(),
            tokenEndpointClient: MockTokenClient(),
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        _ = try await authorizer.handleChallenge(
            statusCode: 401,
            headers: headers401,
            endpoint: endpoint,
            operationKey: nil,
            session: .shared
        )

        #expect(registrar.registerCallCount == 1)
    }

    @Test("handleChallenge skips client registrar when credentials are already configured")
    func testHandleChallengeSkipsRegistrarWithCredentials() async throws {
        let registrar = MockClientRegistrar()
        let authorizer = makeAuthorizer(registrar: registrar)

        _ = try await authorizer.handleChallenge(
            statusCode: 401,
            headers: headers401,
            endpoint: endpoint,
            operationKey: nil,
            session: .shared
        )

        #expect(registrar.registerCallCount == 0)
    }

    @Test("handleChallenge persists the DCR-assigned clientID on the saved token")
    func testHandleChallengePersistsDCRClientIDOnToken() async throws {
        let assignedClientID = "dcr-assigned-client-id"
        let tokenStorage = InMemoryOAuthTokenStorage()
        let registrar = MockClientRegistrar()
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: assignedClientID,
                clientSecret: nil,
                tokenEndpointAuthMethod: nil,
                clientSecretExpiresAt: nil
            ),
            updatedAuthentication: .publicClient(clientID: assignedClientID)
        )

        let config = OAuthConfiguration.clientCredentials(
            authentication: .dynamicRegistration
        )
        let authorizer = OAuthAuthorizer(
            configuration: config,
            tokenStorage: tokenStorage,
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(),
            tokenEndpointClient: MockTokenClient(),
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        let handled = try await authorizer.handleChallenge(
            statusCode: 401,
            headers: headers401,
            endpoint: endpoint,
            operationKey: nil,
            session: .shared
        )

        #expect(handled == true)
        #expect(registrar.registerCallCount == 1)
        #expect(tokenStorage.load(for: endpoint)?.clientID == assignedClientID)
    }

    @Test("Expired DCR secret from CIMD fallback resets to configured CIMD authentication")
    func testExpiredDCRSecretResetsToConfiguredAuthentication() async throws {
        let cimdURL = URL(string: "https://client.example.com/metadata.json")!
        let configuredAuth = OAuthConfiguration.TokenEndpointAuthentication.clientIDMetadataDocument(cimdURL)
        let registrar = MockClientRegistrar()
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "dcr-v1",
                clientSecret: "secret-v1",
                tokenEndpointAuthMethod: "client_secret_basic",
                clientSecretExpiresAt: 1
            ),
            updatedAuthentication: .clientSecretBasic(clientID: "dcr-v1", clientSecret: "secret-v1")
        )
        let authorizer = OAuthAuthorizer(
            configuration: .clientCredentials(authentication: configuredAuth),
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(),
            tokenEndpointClient: MockTokenClient(),
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        // Second registration returns non-expiring credentials; verify it starts from configuredAuth.
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "dcr-v2",
                clientSecret: "secret-v2",
                tokenEndpointAuthMethod: "client_secret_post",
                clientSecretExpiresAt: 0
            ),
            updatedAuthentication: .clientSecretPost(clientID: "dcr-v2", clientSecret: "secret-v2")
        )
        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        // Third challenge must not re-register because the second registration has no expiry.
        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)

        #expect(registrar.registerCallCount == 2)
        #expect(registrar.registeredFrom == [configuredAuth, configuredAuth])
    }

    @Test("Switching authorization servers resets DCR credentials and never sends Server A secret to Server B during refresh")
    func testServerSwitchResetsDCRAndBlocksCrossServerRefresh() async throws {
        let serverA = URL(string: "https://auth-a.example.com")!
        let serverATokenEndpoint = URL(string: "https://auth-a.example.com/token")!
        let serverB = URL(string: "https://auth-b.example.com")!
        let serverBTokenEndpoint = URL(string: "https://auth-b.example.com/token")!
        let resourceB = URL(string: "https://mcp.example.com")!

        let storage = InMemoryOAuthTokenStorage()
        // Pre-populate storage under Server B's resource key with an expired refreshable token
        // issued by Server B so the 401 server-switch path attempts refreshAccessToken before
        // maybeRegisterClient runs.
        try await storage.save(
            OAuthAccessToken(
                value: "expired-b-token",
                expiresAt: Date.distantPast,
                authorizationServer: serverB,
                refreshToken: "rt-server-b"
            ),
            for: resourceB
        )

        let discovery = MockDiscoveryClient(
            authorizationServer: serverA,
            tokenEndpoint: serverATokenEndpoint
        )
        let tokenClient = MockTokenClient()
        let registrar = MockClientRegistrar()
        let serverAAuth = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
            clientID: "as-a-client", clientSecret: "as-a-secret")
        let serverBAuth = OAuthConfiguration.TokenEndpointAuthentication.clientSecretPost(
            clientID: "as-b-client", clientSecret: "as-b-secret")

        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "as-a-client",
                clientSecret: "as-a-secret",
                tokenEndpointAuthMethod: "client_secret_basic",
                clientSecretExpiresAt: 0
            ),
            updatedAuthentication: serverAAuth
        )
        let authorizer = OAuthAuthorizer(
            configuration: .clientCredentials(authentication: .dynamicRegistration),
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: discovery,
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        // First 401: register and obtain a token from Server A.
        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(tokenClient.capturedRequests.count == 1)
        #expect(tokenClient.capturedRequests[0].endpoint == serverATokenEndpoint)
        #expect(tokenClient.capturedRequests[0].authentication == serverAAuth)

        // Resource migrates to Server B and names `resourceB` as its canonical resource.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: resourceB.absoluteString,
            authorizationServers: [serverB],
            scopesSupported: nil
        )
        discovery.authorizationServerMetadataResult = (
            server: serverB,
            metadata: OAuthAuthorizationServerMetadata(
                issuer: serverB,
                authorizationEndpoint: URL(string: "https://auth-b.example.com/authorize"),
                tokenEndpoint: serverBTokenEndpoint,
                registrationEndpoint: URL(string: "https://auth-b.example.com/register"),
                codeChallengeMethodsSupported: ["S256"],
                tokenEndpointAuthMethodsSupported: ["client_secret_post"],
                clientIDMetadataDocumentSupported: nil
            )
        )
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "as-b-client",
                clientSecret: "as-b-secret",
                tokenEndpointAuthMethod: "client_secret_post",
                clientSecretExpiresAt: 0
            ),
            updatedAuthentication: serverBAuth
        )

        // Second 401: must NOT send Server A's secret (or unregistered auth) to Server B's token
        // endpoint for refresh_token; must re-register at Server B from .dynamicRegistration.
        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)

        let serverBRequests = tokenClient.capturedRequests.filter { $0.endpoint == serverBTokenEndpoint }
        #expect(serverBRequests.count == 1)
        #expect(serverBRequests[0].parameters["grant_type"] == "client_credentials")
        #expect(serverBRequests[0].authentication == serverBAuth)
        #expect(tokenClient.capturedRequests.allSatisfy { $0.parameters["grant_type"] != "refresh_token" })
        #expect(registrar.registerCallCount == 2)
        #expect(registrar.registeredFrom == [.dynamicRegistration, .dynamicRegistration])
    }

    @Test("prepare(for:session:) skips refreshAccessToken when dynamically registered secret has expired")
    func testPrepareSkipsRefreshWhenDCRSecretExpired() async throws {
        let authServer = URL(string: "https://auth.example.com")!
        let storage = InMemoryOAuthTokenStorage()
        let tokenClient = MockTokenClient()
        let registrar = MockClientRegistrar()
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "dcr-expiring",
                clientSecret: "secret-expiring",
                tokenEndpointAuthMethod: "client_secret_basic",
                clientSecretExpiresAt: 1
            ),
            updatedAuthentication: .clientSecretBasic(
                clientID: "dcr-expiring", clientSecret: "secret-expiring")
        )
        var config = OAuthConfiguration.clientCredentials(authentication: .dynamicRegistration)
        config.proactiveRefreshWindow = .seconds(60)
        let authorizer = OAuthAuthorizer(
            configuration: config,
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(authorizationServer: authServer),
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        // Acquire initial token (populates AS metadata and expired clientSecretExpiresAt).
        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(tokenClient.requestCallCount == 1)

        // Store a refreshable token expiring inside the 60s proactive refresh window.
        try await storage.save(
            OAuthAccessToken(
                value: "due-for-renewal",
                expiresAt: Date().addingTimeInterval(45),
                authorizationServer: authServer,
                refreshToken: "rt-expiring"
            ),
            for: endpoint
        )

        // Proactive renewal must not call the token endpoint with the expired DCR secret.
        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(tokenClient.requestCallCount == 1)
    }

    @Test("Failed post-expiry re-registration preserves expired-secret refresh guard and recovers on retry")
    func testFailedPostExpiryReRegistrationPreservesGuardAndRecovers() async throws {
        let authServer = URL(string: "https://auth.example.com")!
        let storage = InMemoryOAuthTokenStorage()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "token-v1",
            tokenType: "Bearer",
            expiresIn: 3600,
            scope: "files:read",
            refreshToken: "rt-v1"
        )
        let registrar = MockClientRegistrar()
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "dcr-v1",
                clientSecret: "secret-v1",
                tokenEndpointAuthMethod: "client_secret_basic",
                clientSecretExpiresAt: 1
            ),
            updatedAuthentication: .clientSecretBasic(clientID: "dcr-v1", clientSecret: "secret-v1")
        )
        var config = OAuthConfiguration.clientCredentials(authentication: .dynamicRegistration)
        config.proactiveRefreshWindow = .seconds(60)
        let authorizer = OAuthAuthorizer(
            configuration: config,
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(authorizationServer: authServer),
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        // Initial 401 acquires a refreshable token with an already-expired DCR secret.
        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(tokenClient.requestCallCount == 1)
        #expect(registrar.registerCallCount == 1)

        // 403 step-up triggers post-expiry re-registration, which fails transiently (leaving
        // the existing refreshable token in storage).
        registrar.registrationError = OAuthAuthorizationError.makeRegistrationRequestFailed(
            statusCode: 503, oauthError: nil)
        let error = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403,
                headers: ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#],
                endpoint: endpoint,
                operationKey: "tools/call",
                session: .shared
            )
        }
        #expect(error?.code == .registrationRequestFailed)
        #expect(registrar.registerCallCount == 2)
        #expect(tokenClient.requestCallCount == 1)

        // Make the stored token due for proactive renewal: prepare must STILL refuse to refresh
        // because the expired-secret guard was preserved when re-registration failed.
        try await storage.save(
            OAuthAccessToken(
                value: "due-after-failed-reg",
                expiresAt: Date().addingTimeInterval(45),
                authorizationServer: authServer,
                refreshToken: "rt-v1"
            ),
            for: endpoint
        )
        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(tokenClient.requestCallCount == 1)

        // Next 401 challenge recovers once registration succeeds, without attempting a refresh.
        registrar.registrationError = nil
        let recoveredAuth = OAuthConfiguration.TokenEndpointAuthentication.clientSecretPost(
            clientID: "dcr-v2", clientSecret: "secret-v2")
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "dcr-v2",
                clientSecret: "secret-v2",
                tokenEndpointAuthMethod: "client_secret_post",
                clientSecretExpiresAt: 0
            ),
            updatedAuthentication: recoveredAuth
        )
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "token-v2",
            tokenType: "Bearer",
            expiresIn: 3600,
            scope: nil,
            refreshToken: nil
        )
        let handled = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(handled == true)
        #expect(registrar.registerCallCount == 3)
        #expect(
            registrar.registeredFrom == [
                .dynamicRegistration, .dynamicRegistration, .dynamicRegistration,
            ])
        #expect(tokenClient.requestCallCount == 2)
        #expect(tokenClient.capturedRequests.allSatisfy { $0.parameters["grant_type"] != "refresh_token" })
        #expect(tokenClient.capturedAuthentication == recoveredAuth)
    }

    @Test("Post-expiry register returning nil commits configuredAuthentication and clears expiry state")
    func testPostExpiryNilRegistrationCommitsConfiguredAuthentication() async throws {
        let authServer = URL(string: "https://auth.example.com")!
        let cimdURL = URL(string: "https://client.example.com/metadata.json")!
        let configuredAuth = OAuthConfiguration.TokenEndpointAuthentication.clientIDMetadataDocument(cimdURL)
        let storage = InMemoryOAuthTokenStorage()
        let tokenClient = MockTokenClient()
        let registrar = MockClientRegistrar()

        // First registration falls back to DCR with an expiring secret.
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "dcr-v1",
                clientSecret: "secret-v1",
                tokenEndpointAuthMethod: "client_secret_basic",
                clientSecretExpiresAt: 1
            ),
            updatedAuthentication: .clientSecretBasic(clientID: "dcr-v1", clientSecret: "secret-v1")
        )
        let discovery = MockDiscoveryClient(authorizationServer: authServer)
        discovery.authorizationServerMetadataResult = (
            server: authServer,
            metadata: OAuthAuthorizationServerMetadata(
                issuer: authServer,
                authorizationEndpoint: URL(string: "https://auth.example.com/authorize"),
                tokenEndpoint: URL(string: "https://auth.example.com/token"),
                registrationEndpoint: URL(string: "https://auth.example.com/register"),
                codeChallengeMethodsSupported: ["S256"],
                tokenEndpointAuthMethodsSupported: nil,
                clientIDMetadataDocumentSupported: true
            )
        )
        let authorizer = OAuthAuthorizer(
            configuration: .clientCredentials(authentication: configuredAuth),
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: discovery,
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(tokenClient.capturedAuthentication == .clientSecretBasic(clientID: "dcr-v1", clientSecret: "secret-v1"))

        // Server now supports CIMD, so post-expiry register(...) returns nil.
        registrar.registrationResult = nil
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "cimd-token-1",
            tokenType: "Bearer",
            expiresIn: 3600,
            scope: nil,
            refreshToken: "rt-cimd"
        )
        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(registrar.registerCallCount == 2)
        #expect(registrar.registeredFrom == [configuredAuth, configuredAuth])
        #expect(tokenClient.capturedAuthentication == configuredAuth)

        // Third 401: expiry state was cleared when nil committed configuredAuth, so refresh now runs
        // using configuredAuth without triggering another registration attempt.
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "cimd-token-2",
            tokenType: "Bearer",
            expiresIn: 3600,
            scope: nil,
            refreshToken: "rt-cimd-2"
        )
        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(registrar.registerCallCount == 2)
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(tokenClient.capturedAuthentication == configuredAuth)
    }

    @Test("Relaunched dynamicRegistration authorizer refreshes with stored clientID and preserves it")
    func testRelaunchRefreshUsesStoredClientIDForDynamicRegistration() async throws {
        struct StubDelegate: OAuthAuthorizationDelegate {
            func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL { redirectURI }
        }
        let authServer = URL(string: "https://auth.example.com")!
        let storage = InMemoryOAuthTokenStorage()
        let canonical = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "expired-access-token",
                expiresAt: Date().addingTimeInterval(-60),
                authorizationServer: authServer,
                refreshToken: "rt-relaunch",
                clientID: "dyn-public-client"
            ),
            for: canonical
        )

        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "refreshed-access-token",
            tokenType: "Bearer",
            expiresIn: 3600,
            scope: nil,
            refreshToken: nil
        )
        let registrar = MockClientRegistrar()
        let authFlow = MockAuthCodeFlow()

        // Fresh authorizer simulating a relaunch where DCR state is no longer in memory.
        let authorizer = OAuthAuthorizer(
            configuration: .authorizationCode(
                authentication: .dynamicRegistration,
                redirectURI: URL(string: "http://127.0.0.1:8080/callback")!,
                delegate: StubDelegate()
            ),
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(authorizationServer: authServer),
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: authFlow
        )

        let handled = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)

        #expect(handled == true)
        #expect(registrar.registerCallCount == 0)
        #expect(authFlow.performCallCount == 0)
        #expect(tokenClient.requestCallCount == 1)
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(tokenClient.capturedParameters?["refresh_token"] == "rt-relaunch")
        #expect(tokenClient.capturedAuthentication == .publicClient(clientID: "dyn-public-client"))

        // Refreshed token must preserve clientID so subsequent launches can still refresh.
        let updated = storage.load(for: canonical)
        #expect(updated?.value == "refreshed-access-token")
        #expect(updated?.refreshToken == "rt-relaunch")
        #expect(updated?.clientID == "dyn-public-client")
    }

    @Test("Relaunched dynamicRegistration authorizer skips refresh without clientID and falls back on 401")
    func testRelaunchRefreshSkipsWithoutClientIDAndFallsBackWhenConfidentialServerRejects() async throws {
        struct StubDelegate: OAuthAuthorizationDelegate {
            func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL { redirectURI }
        }
        let authServer = URL(string: "https://auth.example.com")!
        let canonical = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)

        // Case 1: Stored token has no clientID -> skip refresh and run DCR + full grant.
        do {
            let storage = InMemoryOAuthTokenStorage()
            storage.save(
                OAuthAccessToken(
                    value: "expired-no-client-id",
                    expiresAt: Date().addingTimeInterval(-60),
                    authorizationServer: authServer,
                    refreshToken: "rt-no-client-id",
                    clientID: nil
                ),
                for: canonical
            )
            let tokenClient = MockTokenClient()
            let registrar = MockClientRegistrar()
            registrar.registrationResult = (
                response: OAuthClientRegistrationResponse(
                    clientID: "fresh-dyn-id",
                    clientSecret: nil,
                    tokenEndpointAuthMethod: "none",
                    clientSecretExpiresAt: nil
                ),
                updatedAuthentication: .publicClient(clientID: "fresh-dyn-id")
            )
            let authorizer = OAuthAuthorizer(
                configuration: .authorizationCode(
                    authentication: .dynamicRegistration,
                    redirectURI: URL(string: "http://127.0.0.1:8080/callback")!,
                    delegate: StubDelegate()
                ),
                tokenStorage: storage,
                urlValidator: MockURLValidator(),
                discoveryClient: MockDiscoveryClient(authorizationServer: authServer),
                tokenEndpointClient: tokenClient,
                clientRegistrar: registrar,
                authCodeFlow: MockAuthCodeFlow()
            )

            let handled = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            #expect(handled == true)
            #expect(registrar.registerCallCount == 1)
            #expect(tokenClient.capturedRequests.allSatisfy { $0.parameters["grant_type"] != "refresh_token" })
        }

        // Case 2: Confidential DCR token after relaunch (secret not persisted) -> server rejects
        // public refresh with 401 -> falls back cleanly to DCR + full grant.
        do {
            let storage = InMemoryOAuthTokenStorage()
            storage.save(
                OAuthAccessToken(
                    value: "expired-confidential",
                    expiresAt: Date().addingTimeInterval(-60),
                    authorizationServer: authServer,
                    refreshToken: "rt-confidential",
                    clientID: "old-conf-client"
                ),
                for: canonical
            )
            let tokenClient = MockTokenClient()
            tokenClient.onRequest = { params, _ in
                if params["grant_type"] == "refresh_token" {
                    throw OAuthAuthorizationError.makeTokenRequestFailed(
                        statusCode: 401, oauthError: "invalid_client")
                }
                return nil
            }
            let registrar = MockClientRegistrar()
            let newAuth = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
                clientID: "new-conf-client", clientSecret: "new-conf-secret")
            registrar.registrationResult = (
                response: OAuthClientRegistrationResponse(
                    clientID: "new-conf-client",
                    clientSecret: "new-conf-secret",
                    tokenEndpointAuthMethod: "client_secret_basic",
                    clientSecretExpiresAt: 0
                ),
                updatedAuthentication: newAuth
            )
            let authorizer = OAuthAuthorizer(
                configuration: .authorizationCode(
                    authentication: .dynamicRegistration,
                    redirectURI: URL(string: "http://127.0.0.1:8080/callback")!,
                    delegate: StubDelegate()
                ),
                tokenStorage: storage,
                urlValidator: MockURLValidator(),
                discoveryClient: MockDiscoveryClient(authorizationServer: authServer),
                tokenEndpointClient: tokenClient,
                clientRegistrar: registrar,
                authCodeFlow: MockAuthCodeFlow()
            )

            let handled = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            #expect(handled == true)
            #expect(registrar.registerCallCount == 1)
            #expect(tokenClient.capturedRequests.count == 2)
            #expect(tokenClient.capturedRequests[0].parameters["grant_type"] == "refresh_token")
            #expect(tokenClient.capturedRequests[0].authentication == .publicClient(clientID: "old-conf-client"))
            #expect(tokenClient.capturedRequests[1].parameters["grant_type"] == "authorization_code")
            #expect(tokenClient.capturedRequests[1].authentication == newAuth)
        }
    }

    @Test("Rejected registration response is cached per issuer and cleared on server switch")
    func testRejectedRegistrationResponseCachedPerIssuerAndClearedOnSwitch() async throws {
        let authServerA = URL(string: "https://auth-a.example.com")!
        let authServerB = URL(string: "https://auth-b.example.com")!
        let discovery = MockDiscoveryClient(
            authorizationServer: authServerA,
            tokenEndpoint: URL(string: "https://auth-a.example.com/token")!
        )
        let tokenClient = MockTokenClient()
        let registrar = MockClientRegistrar()
        registrar.registrationOutcome = .rejectedClient(
            OAuthAuthorizationError.makeRegistrationResponseInvalid(
                "unsupported token_endpoint_auth_method 'tls_client_auth'"))

        let authorizer = OAuthAuthorizer(
            configuration: .clientCredentials(authentication: .dynamicRegistration),
            tokenStorage: InMemoryOAuthTokenStorage(),
            urlValidator: MockURLValidator(),
            discoveryClient: discovery,
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        // First 401 against Server A calls /register and fails with registrationResponseInvalid.
        let firstError = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        }
        #expect(firstError?.code == .registrationResponseInvalid)
        #expect(firstError?.detail?.contains("tls_client_auth") == true)
        #expect(registrar.registerCallCount == 1)

        // Second 401 against the same Server A rethrows the cached rejection without re-posting /register.
        let secondError = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        }
        #expect(secondError?.code == .registrationResponseInvalid)
        #expect(secondError?.detail?.contains("tls_client_auth") == true)
        #expect(registrar.registerCallCount == 1)

        // Switching to Server B clears the cached rejection and allows registration to succeed.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil,
            authorizationServers: [authServerB],
            scopesSupported: nil
        )
        discovery.authorizationServerMetadataResult = (
            server: authServerB,
            metadata: OAuthAuthorizationServerMetadata(
                issuer: authServerB,
                authorizationEndpoint: URL(string: "https://auth-b.example.com/authorize"),
                tokenEndpoint: URL(string: "https://auth-b.example.com/token"),
                registrationEndpoint: URL(string: "https://auth-b.example.com/register"),
                codeChallengeMethodsSupported: ["S256"],
                tokenEndpointAuthMethodsSupported: ["client_secret_basic"],
                clientIDMetadataDocumentSupported: nil
            )
        )
        registrar.registrationOutcome = nil
        let authB = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
            clientID: "client-b", clientSecret: "secret-b")
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "client-b",
                clientSecret: "secret-b",
                tokenEndpointAuthMethod: "client_secret_basic",
                clientSecretExpiresAt: 0
            ),
            updatedAuthentication: authB
        )
        // Switching to Server B clears the cached rejection via PRM refresh even when token storage is empty.
        let handled = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(handled == true)
        #expect(registrar.registerCallCount == 2)
        #expect(tokenClient.capturedAuthentication == authB)
    }

    @Test("Non-JSON 2xx registration decode failure (detail == nil) is retried on next challenge")
    func testNonJSONRegistrationDecodeFailureIsRetried() async throws {
        let authServer = URL(string: "https://auth.example.com")!
        let tokenClient = MockTokenClient()
        let registrar = MockClientRegistrar()
        registrar.registrationError = OAuthAuthorizationError.registrationResponseInvalid

        let authorizer = OAuthAuthorizer(
            configuration: .clientCredentials(authentication: .dynamicRegistration),
            tokenStorage: InMemoryOAuthTokenStorage(),
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(authorizationServer: authServer),
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        let firstError = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        }
        #expect(firstError == .registrationResponseInvalid)
        #expect(registrar.registerCallCount == 1)

        // Next 401 retries /register and recovers once the server returns a valid response.
        registrar.registrationError = nil
        let recoveredAuth = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
            clientID: "recovered-client", clientSecret: "recovered-secret")
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "recovered-client",
                clientSecret: "recovered-secret",
                tokenEndpointAuthMethod: "client_secret_basic",
                clientSecretExpiresAt: 0
            ),
            updatedAuthentication: recoveredAuth
        )

        let handled = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(handled == true)
        #expect(registrar.registerCallCount == 2)
        #expect(tokenClient.capturedAuthentication == recoveredAuth)
    }

    @Test("Relaunched CIMD authorizer after DCR fallback refreshes with stored clientID and preserves it")
    func testRelaunchRefreshUsesStoredClientIDForCIMDFallback() async throws {
        struct StubDelegate: OAuthAuthorizationDelegate {
            func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL { redirectURI }
        }
        let authServer = URL(string: "https://auth.example.com")!
        let cimdURL = URL(string: "https://client.example.com/metadata.json")!
        let storage = InMemoryOAuthTokenStorage()
        let canonical = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        storage.save(
            OAuthAccessToken(
                value: "expired-dcr-fallback-token",
                expiresAt: Date().addingTimeInterval(-60),
                authorizationServer: authServer,
                refreshToken: "rt-cimd-fallback",
                clientID: "dyn-fallback-id"
            ),
            for: canonical
        )

        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "refreshed-dcr-fallback-token",
            tokenType: "Bearer",
            expiresIn: 3600,
            scope: nil,
            refreshToken: nil
        )
        let registrar = MockClientRegistrar()
        let authFlow = MockAuthCodeFlow()

        // Discovery metadata does not advertise client_id_metadata_document_supported: true.
        let authorizer = OAuthAuthorizer(
            configuration: .authorizationCode(
                authentication: .clientIDMetadataDocument(cimdURL),
                redirectURI: URL(string: "http://127.0.0.1:8080/callback")!,
                delegate: StubDelegate()
            ),
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(authorizationServer: authServer),
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: authFlow
        )

        let handled = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)

        #expect(handled == true)
        #expect(registrar.registerCallCount == 0)
        #expect(authFlow.performCallCount == 0)
        #expect(tokenClient.requestCallCount == 1)
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(tokenClient.capturedAuthentication == .publicClient(clientID: "dyn-fallback-id"))

        // Refreshed token must keep the DCR clientID rather than overwriting it with the CIMD URL.
        let updated = storage.load(for: canonical)
        #expect(updated?.value == "refreshed-dcr-fallback-token")
        #expect(updated?.clientID == "dyn-fallback-id")
    }

    @Test("Rejected registration cooldown expires, refreshes AS metadata, and retries registration")
    func testRejectedRegistrationCooldownRefreshesASMetadataAndRecovers() async throws {
        let clock = TestClock()
        let authServer = URL(string: "https://auth.example.com")!
        let discovery = MockDiscoveryClient(authorizationServer: authServer)
        let tokenClient = MockTokenClient()
        let registrar = MockClientRegistrar()
        registrar.registrationOutcome = .rejectedClient(
            OAuthAuthorizationError.makeRegistrationResponseInvalid(
                "unsupported token_endpoint_auth_method 'tls_client_auth'"))

        let authorizer = OAuthAuthorizer(
            configuration: .clientCredentials(authentication: .dynamicRegistration),
            tokenStorage: InMemoryOAuthTokenStorage(),
            urlValidator: MockURLValidator(),
            discoveryClient: discovery,
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow(),
            monotonicNow: { clock.now },
            rejectedRegistrationCooldown: .seconds(60)
        )

        // First 401 records the rejection for 60s.
        _ = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        }
        #expect(registrar.registerCallCount == 1)
        #expect(discovery.fetchAuthorizationServerMetadataCallCount == 1)

        // Within cooldown (30s): rethrows cached error without re-fetching AS metadata or calling /register.
        clock.advance(by: .seconds(30))
        _ = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        }
        #expect(registrar.registerCallCount == 1)
        #expect(discovery.fetchAuthorizationServerMetadataCallCount == 1)

        // After cooldown elapses (61s total): clears AS metadata, re-fetches AS metadata, and retries /register.
        clock.advance(by: .seconds(31))
        registrar.registrationOutcome = nil
        let recoveredAuth = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
            clientID: "recovered-id", clientSecret: "recovered-secret")
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "recovered-id",
                clientSecret: "recovered-secret",
                tokenEndpointAuthMethod: "client_secret_basic",
                clientSecretExpiresAt: 0
            ),
            updatedAuthentication: recoveredAuth
        )

        let handled = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(handled == true)
        #expect(discovery.fetchAuthorizationServerMetadataCallCount == 2)
        #expect(registrar.registerCallCount == 2)
        #expect(tokenClient.capturedAuthentication == recoveredAuth)
    }

    @Test("Cooldown expiry is evaluated only in resolveAuthorizationServerMetadata and keeps AS metadata intact after recovery")
    func testCooldownBoundaryEvaluatedOnlyInResolveAuthorizationServerMetadata() async throws {
        final class ScriptedClock: Sendable {
            private let state: Mutex<(current: ContinuousClock.Instant, queued: [ContinuousClock.Instant])>
            init(_ initial: ContinuousClock.Instant) {
                self.state = Mutex((initial, []))
            }
            func now() -> ContinuousClock.Instant {
                state.withLock { state in
                    if !state.queued.isEmpty {
                        return state.queued.removeFirst()
                    }
                    return state.current
                }
            }
            func queue(_ instants: [ContinuousClock.Instant], then fallback: ContinuousClock.Instant) {
                state.withLock { state in
                    state.queued = instants
                    state.current = fallback
                }
            }
        }

        let t0 = ContinuousClock.now
        let clock = ScriptedClock(t0)
        let authServer = URL(string: "https://auth.example.com")!
        let canonical = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let storage = InMemoryOAuthTokenStorage()
        let discovery = MockDiscoveryClient(authorizationServer: authServer)
        let tokenClient = MockTokenClient()
        let registrar = MockClientRegistrar()
        registrar.registrationOutcome = .rejectedClient(
            OAuthAuthorizationError.makeRegistrationResponseInvalid(
                "unsupported token_endpoint_auth_method 'tls_client_auth'"))

        let authorizer = OAuthAuthorizer(
            configuration: .clientCredentials(authentication: .dynamicRegistration),
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: discovery,
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow(),
            monotonicNow: { clock.now() },
            rejectedRegistrationCooldown: .seconds(60)
        )

        // First 401 caches rejection until t0 + 60s.
        _ = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        }
        #expect(discovery.fetchAuthorizationServerMetadataCallCount == 1)
        #expect(registrar.registerCallCount == 1)

        // Second 401: return t0 + 59s for makeAccessTokenProviderContext and acquireToken's
        // resolveAuthorizationServerMetadata, then t0 + 61s on any extra read. Because only
        // resolveAuthorizationServerMetadata reads monotonicNow() and maybeRegisterClient never
        // re-checks the clock, the second 401 stays rejected rather than crossing into t0 + 61s
        // inside maybeRegisterClient with stale AS metadata.
        clock.queue(
            [t0.advanced(by: .seconds(59)), t0.advanced(by: .seconds(59))],
            then: t0.advanced(by: .seconds(61))
        )
        registrar.registrationOutcome = nil
        let recoveredAuth = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
            clientID: "boundary-id", clientSecret: "boundary-secret")
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "boundary-id",
                clientSecret: "boundary-secret",
                tokenEndpointAuthMethod: "client_secret_basic",
                clientSecretExpiresAt: 0
            ),
            updatedAuthentication: recoveredAuth
        )
        _ = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        }
        #expect(discovery.fetchAuthorizationServerMetadataCallCount == 1)
        #expect(registrar.registerCallCount == 1)

        // Third 401 starts at t0 + 61s: refreshes AS metadata, retries /register, and succeeds.
        let handled = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(handled == true)
        #expect(discovery.fetchAuthorizationServerMetadataCallCount == 2)
        #expect(registrar.registerCallCount == 2)

        // AS metadata must remain cached so proactive renewal in prepare(for:session:) works.
        storage.save(
            OAuthAccessToken(
                value: "due-for-renewal",
                expiresAt: Date().addingTimeInterval(10),
                authorizationServer: authServer,
                refreshToken: "rt-boundary",
                clientID: "boundary-id"
            ),
            for: canonical
        )
        let tokenRequestsBeforePrepare = tokenClient.requestCallCount
        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(tokenClient.requestCallCount == tokenRequestsBeforePrepare + 1)
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
    }

    @Test("Pinned endpointOverrides.authorizationServer does not refetch PRM on every 401 while registration is rejected")
    func testPinnedAuthorizationServerDoesNotRefetchPRMWhileRegistrationRejected() async throws {
        let authServer = URL(string: "https://auth.example.com")!
        let discovery = MockDiscoveryClient(authorizationServer: authServer)
        let registrar = MockClientRegistrar()
        registrar.registrationOutcome = .rejectedClient(
            OAuthAuthorizationError.makeRegistrationResponseInvalid(
                "unsupported token_endpoint_auth_method 'tls_client_auth'"))

        var config = OAuthConfiguration.clientCredentials(authentication: .dynamicRegistration)
        config.endpointOverrides.authorizationServer = authServer

        let authorizer = OAuthAuthorizer(
            configuration: config,
            tokenStorage: InMemoryOAuthTokenStorage(),
            urlValidator: MockURLValidator(),
            discoveryClient: discovery,
            tokenEndpointClient: MockTokenClient(),
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        _ = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        }
        #expect(discovery.fetchProtectedResourceMetadataCallCount == 1)

        // Second 401 while rejected must not refetch PRM when authorizationServer override pins the AS.
        _ = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        }
        #expect(discovery.fetchProtectedResourceMetadataCallCount == 1)
        #expect(registrar.registerCallCount == 1)
    }

    @Test("Thrown registrationResponseInvalid with detail (such as empty client_id) is not cached")
    func testThrownRegistrationResponseInvalidWithDetailIsNotCached() async throws {
        let authServer = URL(string: "https://auth.example.com")!
        let tokenClient = MockTokenClient()
        let registrar = MockClientRegistrar()
        registrar.registrationError = OAuthAuthorizationError.makeRegistrationResponseInvalid("empty client_id")

        let authorizer = OAuthAuthorizer(
            configuration: .clientCredentials(authentication: .dynamicRegistration),
            tokenStorage: InMemoryOAuthTokenStorage(),
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(authorizationServer: authServer),
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        let firstError = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        }
        #expect(firstError?.code == .registrationResponseInvalid)
        #expect(firstError?.detail == "empty client_id")
        #expect(registrar.registerCallCount == 1)

        // Next 401 retries /register because no client was created.
        registrar.registrationError = nil
        let recoveredAuth = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
            clientID: "retry-id", clientSecret: "retry-secret")
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "retry-id",
                clientSecret: "retry-secret",
                tokenEndpointAuthMethod: "client_secret_basic",
                clientSecretExpiresAt: 0
            ),
            updatedAuthentication: recoveredAuth
        )
        let handled = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(handled == true)
        #expect(registrar.registerCallCount == 2)
        #expect(tokenClient.capturedAuthentication == recoveredAuth)
    }

    @Test("Public client ignores client_secret_expires_at and keeps refreshing without re-registering")
    func testPublicClientIgnoresClientSecretExpiresAt() async throws {
        struct StubDelegate: OAuthAuthorizationDelegate {
            func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL { redirectURI }
        }
        let authServer = URL(string: "https://auth.example.com")!
        let storage = InMemoryOAuthTokenStorage()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "initial-public-token",
            tokenType: "Bearer",
            expiresIn: 60,
            scope: nil,
            refreshToken: "rt-public"
        )
        let registrar = MockClientRegistrar()
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "pub-client",
                clientSecret: "ignored-secret",
                tokenEndpointAuthMethod: "none",
                clientSecretExpiresAt: 1  // Past timestamp, must be ignored for .publicClient
            ),
            updatedAuthentication: .publicClient(clientID: "pub-client")
        )

        let authorizer = OAuthAuthorizer(
            configuration: .authorizationCode(
                authentication: .dynamicRegistration,
                redirectURI: URL(string: "http://127.0.0.1:8080/callback")!,
                delegate: StubDelegate()
            ),
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(authorizationServer: authServer),
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(registrar.registerCallCount == 1)

        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "refreshed-public-token",
            tokenType: "Bearer",
            expiresIn: 3600,
            scope: nil,
            refreshToken: "rt-public-2"
        )
        let handled = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(handled == true)
        #expect(registrar.registerCallCount == 1)
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(tokenClient.capturedAuthentication == .publicClient(clientID: "pub-client"))
    }

    @Test("client_secret_expires_at handles future, > Int32.max, and negative timestamps")
    func testClientSecretExpiresAtFutureLargeAndNegativeTimestamps() async throws {
        let authServer = URL(string: "https://auth.example.com")!
        let futureTimestamp = Int64(Date().timeIntervalSince1970) + 3600
        let year2100Timestamp: Int64 = 4_102_444_800  // > Int32.max (2_147_483_647)

        // Future and > Int32.max timestamps allow refresh without re-registration.
        for expiresAt in [futureTimestamp, year2100Timestamp] {
            let storage = InMemoryOAuthTokenStorage()
            let tokenClient = MockTokenClient()
            tokenClient.tokenResponse = OAuthTokenResponse(
                accessToken: "token-1", tokenType: "Bearer", expiresIn: 60, scope: nil, refreshToken: "rt-1")
            let registrar = MockClientRegistrar()
            let auth = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
                clientID: "cid-\(expiresAt)", clientSecret: "sec-\(expiresAt)")
            registrar.registrationResult = (
                response: OAuthClientRegistrationResponse(
                    clientID: "cid-\(expiresAt)",
                    clientSecret: "sec-\(expiresAt)",
                    tokenEndpointAuthMethod: "client_secret_basic",
                    clientSecretExpiresAt: expiresAt
                ),
                updatedAuthentication: auth
            )
            let authorizer = OAuthAuthorizer(
                configuration: .clientCredentials(authentication: .dynamicRegistration),
                tokenStorage: storage,
                urlValidator: MockURLValidator(),
                discoveryClient: MockDiscoveryClient(authorizationServer: authServer),
                tokenEndpointClient: tokenClient,
                clientRegistrar: registrar,
                authCodeFlow: MockAuthCodeFlow()
            )
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            #expect(registrar.registerCallCount == 1)

            tokenClient.tokenResponse = OAuthTokenResponse(
                accessToken: "refreshed-\(expiresAt)", tokenType: "Bearer", expiresIn: 3600, scope: nil,
                refreshToken: "rt-2")
            let handled = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            #expect(handled == true)
            #expect(registrar.registerCallCount == 1)
            #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        }

        // Negative timestamp fails closed: blocks refresh and forces re-registration.
        do {
            let storage = InMemoryOAuthTokenStorage()
            let tokenClient = MockTokenClient()
            tokenClient.tokenResponse = OAuthTokenResponse(
                accessToken: "token-neg", tokenType: "Bearer", expiresIn: 60, scope: nil, refreshToken: "rt-neg")
            let registrar = MockClientRegistrar()
            registrar.registrationResult = (
                response: OAuthClientRegistrationResponse(
                    clientID: "cid-neg",
                    clientSecret: "sec-neg",
                    tokenEndpointAuthMethod: "client_secret_basic",
                    clientSecretExpiresAt: -1
                ),
                updatedAuthentication: .clientSecretBasic(clientID: "cid-neg", clientSecret: "sec-neg")
            )
            let authorizer = OAuthAuthorizer(
                configuration: .clientCredentials(authentication: .dynamicRegistration),
                tokenStorage: storage,
                urlValidator: MockURLValidator(),
                discoveryClient: MockDiscoveryClient(authorizationServer: authServer),
                tokenEndpointClient: tokenClient,
                clientRegistrar: registrar,
                authCodeFlow: MockAuthCodeFlow()
            )
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            #expect(registrar.registerCallCount == 1)

            let freshAuth = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
                clientID: "cid-fresh", clientSecret: "sec-fresh")
            registrar.registrationResult = (
                response: OAuthClientRegistrationResponse(
                    clientID: "cid-fresh",
                    clientSecret: "sec-fresh",
                    tokenEndpointAuthMethod: "client_secret_basic",
                    clientSecretExpiresAt: 0
                ),
                updatedAuthentication: freshAuth
            )
            let handled = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            #expect(handled == true)
            #expect(registrar.registerCallCount == 2)
            #expect(tokenClient.capturedRequests.allSatisfy { $0.parameters["grant_type"] != "refresh_token" })
            #expect(tokenClient.capturedAuthentication == freshAuth)
        }
    }

    @Test("Post-expiry registration cancellation keeps expired-secret refresh guard intact")
    func testPostExpiryRegistrationCancellationPreservesRefreshGuard() async throws {
        let authServer = URL(string: "https://auth.example.com")!
        let storage = InMemoryOAuthTokenStorage()
        let canonical = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "token-1", tokenType: "Bearer", expiresIn: 60, scope: nil, refreshToken: "rt-1")
        let registrar = MockClientRegistrar()
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "expiring-id",
                clientSecret: "expiring-secret",
                tokenEndpointAuthMethod: "client_secret_basic",
                clientSecretExpiresAt: 1  // Already expired
            ),
            updatedAuthentication: .clientSecretBasic(clientID: "expiring-id", clientSecret: "expiring-secret")
        )
        let authorizer = OAuthAuthorizer(
            configuration: .clientCredentials(authentication: .dynamicRegistration),
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(authorizationServer: authServer),
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(registrar.registerCallCount == 1)

        // Next 401 attempts post-expiry re-registration which is cancelled.
        registrar.registrationError = CancellationError()
        await #expect(throws: CancellationError.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        }
        #expect(registrar.registerCallCount == 2)

        // Re-seed an expiring token with a refresh token; prepare(for:session:) must still refuse
        // to refresh with the expired secret.
        storage.save(
            OAuthAccessToken(
                value: "expiring-token",
                expiresAt: Date().addingTimeInterval(10),
                authorizationServer: authServer,
                refreshToken: "rt-1",
                clientID: "expiring-id"
            ),
            for: canonical
        )
        let requestsBeforePrepare = tokenClient.requestCallCount
        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(tokenClient.requestCallCount == requestsBeforePrepare)
    }

    @Test("Relaunched dynamicRegistration skips public refresh when AS metadata excludes none")
    func testRelaunchRefreshSkipsPublicRefreshWhenServerExcludesNone() async throws {
        struct StubDelegate: OAuthAuthorizationDelegate {
            func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL { redirectURI }
        }
        let authServer = URL(string: "https://auth.example.com")!
        let canonical = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "expired-conf-token",
                expiresAt: Date().addingTimeInterval(-60),
                authorizationServer: authServer,
                refreshToken: "rt-conf",
                clientID: "old-conf-id"
            ),
            for: canonical
        )
        let discovery = MockDiscoveryClient(authorizationServer: authServer)
        discovery.authorizationServerMetadataResult = (
            server: authServer,
            metadata: OAuthAuthorizationServerMetadata(
                issuer: authServer,
                authorizationEndpoint: URL(string: "https://auth.example.com/authorize"),
                tokenEndpoint: URL(string: "https://auth.example.com/token"),
                registrationEndpoint: URL(string: "https://auth.example.com/register"),
                codeChallengeMethodsSupported: ["S256"],
                tokenEndpointAuthMethodsSupported: ["client_secret_basic"],
                clientIDMetadataDocumentSupported: nil
            )
        )
        let tokenClient = MockTokenClient()
        let registrar = MockClientRegistrar()
        let freshAuth = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
            clientID: "fresh-conf-id", clientSecret: "fresh-conf-secret")
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "fresh-conf-id",
                clientSecret: "fresh-conf-secret",
                tokenEndpointAuthMethod: "client_secret_basic",
                clientSecretExpiresAt: 0
            ),
            updatedAuthentication: freshAuth
        )

        let authorizer = OAuthAuthorizer(
            configuration: .authorizationCode(
                authentication: .dynamicRegistration,
                redirectURI: URL(string: "http://127.0.0.1:8080/callback")!,
                delegate: StubDelegate()
            ),
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: discovery,
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        let handled = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(handled == true)
        #expect(registrar.registerCallCount == 1)
        // Must skip refresh_token completely instead of making a doomed public refresh attempt.
        #expect(tokenClient.capturedRequests.count == 1)
        #expect(tokenClient.capturedRequests[0].parameters["grant_type"] == "authorization_code")
        #expect(tokenClient.capturedRequests[0].authentication == freshAuth)
    }

    @Test("Relaunched dynamicRegistration refreshes token with nil authorizationServer when endpointOverrides is set")
    func testRelaunchRefreshAllowsNilAuthorizationServerWithEndpointOverrides() async throws {
        struct StubDelegate: OAuthAuthorizationDelegate {
            func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL { redirectURI }
        }
        let authServer = URL(string: "https://auth.example.com")!
        let tokenEndpoint = URL(string: "https://auth.example.com/custom-token")!
        let canonical = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)

        let overrideCases: [OAuthConfiguration.EndpointOverrides] = [
            .init(authorizationServer: authServer),
            .init(tokenEndpoint: tokenEndpoint),
        ]

        for overrides in overrideCases {
            let storage = InMemoryOAuthTokenStorage()
            storage.save(
                OAuthAccessToken(
                    value: "expired-override-token",
                    expiresAt: Date().addingTimeInterval(-60),
                    authorizationServer: nil,
                    refreshToken: "rt-override",
                    clientID: "dyn-override-id"
                ),
                for: canonical
            )
            let tokenClient = MockTokenClient()
            tokenClient.tokenResponse = OAuthTokenResponse(
                accessToken: "refreshed-override-token",
                tokenType: "Bearer",
                expiresIn: 3600,
                scope: nil,
                refreshToken: nil
            )
            let registrar = MockClientRegistrar()

            var config = OAuthConfiguration.authorizationCode(
                authentication: .dynamicRegistration,
                redirectURI: URL(string: "http://127.0.0.1:8080/callback")!,
                delegate: StubDelegate()
            )
            config.endpointOverrides = overrides

            let authorizer = OAuthAuthorizer(
                configuration: config,
                tokenStorage: storage,
                urlValidator: MockURLValidator(),
                discoveryClient: MockDiscoveryClient(authorizationServer: authServer),
                tokenEndpointClient: tokenClient,
                clientRegistrar: registrar,
                authCodeFlow: MockAuthCodeFlow()
            )

            let handled = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            #expect(handled == true)
            #expect(registrar.registerCallCount == 0)
            #expect(tokenClient.requestCallCount == 1)
            #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
            #expect(tokenClient.capturedAuthentication == .publicClient(clientID: "dyn-override-id"))
            if overrides.tokenEndpoint != nil {
                #expect(tokenClient.capturedEndpoint == tokenEndpoint)
            }
        }
    }

    @Test(
        "Relaunched dynamicRegistration refreshes as public client when supported methods is empty or includes none",
        arguments: [[], ["none", "client_secret_basic"]]
    )
    func testRelaunchRefreshAllowsPublicRefreshForEmptyAndNoneSupportedMethods(
        supportedMethods: [String]
    ) async throws {
        struct StubDelegate: OAuthAuthorizationDelegate {
            func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL { redirectURI }
        }
        let authServer = URL(string: "https://auth.example.com")!
        let canonical = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)
        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "expired-pub-token",
                expiresAt: Date().addingTimeInterval(-60),
                authorizationServer: authServer,
                refreshToken: "rt-pub",
                clientID: "stored-pub-id"
            ),
            for: canonical
        )
        let discovery = MockDiscoveryClient(authorizationServer: authServer)
        discovery.authorizationServerMetadataResult = (
            server: authServer,
            metadata: OAuthAuthorizationServerMetadata(
                issuer: authServer,
                authorizationEndpoint: URL(string: "https://auth.example.com/authorize"),
                tokenEndpoint: URL(string: "https://auth.example.com/token"),
                registrationEndpoint: URL(string: "https://auth.example.com/register"),
                codeChallengeMethodsSupported: ["S256"],
                tokenEndpointAuthMethodsSupported: supportedMethods,
                clientIDMetadataDocumentSupported: nil
            )
        )
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "refreshed-pub-token", tokenType: "Bearer", expiresIn: 3600, scope: nil, refreshToken: nil)
        let registrar = MockClientRegistrar()

        let authorizer = OAuthAuthorizer(
            configuration: .authorizationCode(
                authentication: .dynamicRegistration,
                redirectURI: URL(string: "http://127.0.0.1:8080/callback")!,
                delegate: StubDelegate()
            ),
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: discovery,
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        let handled = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        #expect(handled == true)
        #expect(registrar.registerCallCount == 0)
        #expect(tokenClient.requestCallCount == 1)
        #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
        #expect(tokenClient.capturedAuthentication == .publicClient(clientID: "stored-pub-id"))
    }

    @Test("Metadata-driven registration refusals clear AS metadata and refresh unpinned PRM on retry")
    func testMetadataDrivenRegistrationRefusalClearsASMetadataAndRecovers() async throws {
        let authServerA = URL(string: "https://auth-a.example.com")!
        let authServerB = URL(string: "https://auth-b.example.com")!

        // Case 1: registrationInformationRequired clears AS metadata so an AS metadata update recovers.
        do {
            let discovery = MockDiscoveryClient(authorizationServer: authServerA)
            let tokenClient = MockTokenClient()
            let registrar = MockClientRegistrar()
            registrar.registrationError = OAuthAuthorizationError.registrationInformationRequired

            let authorizer = OAuthAuthorizer(
                configuration: .clientCredentials(authentication: .dynamicRegistration),
                tokenStorage: InMemoryOAuthTokenStorage(),
                urlValidator: MockURLValidator(),
                discoveryClient: discovery,
                tokenEndpointClient: tokenClient,
                clientRegistrar: registrar,
                authCodeFlow: MockAuthCodeFlow()
            )

            await #expect(throws: OAuthAuthorizationError.registrationInformationRequired) {
                _ = try await authorizer.handleChallenge(
                    statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            }
            #expect(discovery.fetchProtectedResourceMetadataCallCount == 1)
            #expect(discovery.fetchAuthorizationServerMetadataCallCount == 1)

            // Server A updates its metadata; next 401 refreshes PRM and refetches AS metadata.
            registrar.registrationError = nil
            let authA = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
                clientID: "id-a", clientSecret: "secret-a")
            registrar.registrationResult = (
                response: OAuthClientRegistrationResponse(
                    clientID: "id-a", clientSecret: "secret-a",
                    tokenEndpointAuthMethod: "client_secret_basic", clientSecretExpiresAt: 0),
                updatedAuthentication: authA
            )
            let handled = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            #expect(handled == true)
            #expect(discovery.fetchProtectedResourceMetadataCallCount == 2)
            #expect(discovery.fetchAuthorizationServerMetadataCallCount == 2)
            #expect(tokenClient.capturedAuthentication == authA)
        }

        // Case 2: clientIDMetadataDocumentNotSupported clears AS metadata so a PRM server switch recovers.
        do {
            struct StubDelegate: OAuthAuthorizationDelegate {
                func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL { redirectURI }
            }
            let cimdURL = URL(string: "https://client.example.com/metadata.json")!
            let discovery = MockDiscoveryClient(authorizationServer: authServerA)
            let tokenClient = MockTokenClient()
            let registrar = MockClientRegistrar()
            registrar.registrationError = OAuthAuthorizationError.makeClientIDMetadataDocumentNotSupported(
                clientID: cimdURL.absoluteString)

            let authorizer = OAuthAuthorizer(
                configuration: .authorizationCode(
                    authentication: .clientIDMetadataDocument(cimdURL),
                    redirectURI: URL(string: "http://127.0.0.1:8080/callback")!,
                    delegate: StubDelegate()
                ),
                tokenStorage: InMemoryOAuthTokenStorage(),
                urlValidator: MockURLValidator(),
                discoveryClient: discovery,
                tokenEndpointClient: tokenClient,
                clientRegistrar: registrar,
                authCodeFlow: MockAuthCodeFlow()
            )

            let cimdError = await #expect(throws: OAuthAuthorizationError.self) {
                _ = try await authorizer.handleChallenge(
                    statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            }
            #expect(cimdError?.code == .clientIDMetadataDocumentNotSupported)
            #expect(discovery.fetchProtectedResourceMetadataCallCount == 1)
            #expect(discovery.fetchAuthorizationServerMetadataCallCount == 1)

            // PRM switches to Server B which supports CIMD.
            discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
                resource: nil, authorizationServers: [authServerB], scopesSupported: nil)
            discovery.authorizationServerMetadataResult = (
                server: authServerB,
                metadata: OAuthAuthorizationServerMetadata(
                    issuer: authServerB,
                    authorizationEndpoint: URL(string: "https://auth-b.example.com/authorize"),
                    tokenEndpoint: URL(string: "https://auth-b.example.com/token"),
                    registrationEndpoint: nil,
                    codeChallengeMethodsSupported: ["S256"],
                    tokenEndpointAuthMethodsSupported: ["none"],
                    clientIDMetadataDocumentSupported: true
                )
            )
            registrar.registrationError = nil
            registrar.registrationResult = nil
            let handled = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            #expect(handled == true)
            #expect(discovery.fetchProtectedResourceMetadataCallCount == 2)
            #expect(discovery.fetchAuthorizationServerMetadataCallCount == 2)
            #expect(tokenClient.capturedEndpoint == URL(string: "https://auth-b.example.com/token"))
        }

        // Case 3: Failed post-cooldown AS metadata refetch still refreshes unpinned PRM on next 401.
        do {
            let clock = TestClock()
            let discovery = MockDiscoveryClient(authorizationServer: authServerA)
            let tokenClient = MockTokenClient()
            let registrar = MockClientRegistrar()
            registrar.registrationOutcome = .rejectedClient(
                OAuthAuthorizationError.makeRegistrationResponseInvalid(
                    "unsupported token_endpoint_auth_method 'tls_client_auth'"))

            let authorizer = OAuthAuthorizer(
                configuration: .clientCredentials(authentication: .dynamicRegistration),
                tokenStorage: InMemoryOAuthTokenStorage(),
                urlValidator: MockURLValidator(),
                discoveryClient: discovery,
                tokenEndpointClient: tokenClient,
                clientRegistrar: registrar,
                authCodeFlow: MockAuthCodeFlow(),
                monotonicNow: { clock.now },
                rejectedRegistrationCooldown: .seconds(60)
            )

            _ = await #expect(throws: OAuthAuthorizationError.self) {
                _ = try await authorizer.handleChallenge(
                    statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            }

            // Cooldown elapses, AS metadata refetch fails transiently (leaving rejectedRegistration
            // and authorizationServerMetadata both nil).
            clock.advance(by: .seconds(61))
            discovery.authorizationServerMetadataError = OAuthAuthorizationError.makeMetadataUnavailable(
                url: authServerA, reason: "HTTP 503")
            let unavailableError = await #expect(throws: OAuthAuthorizationError.self) {
                _ = try await authorizer.handleChallenge(
                    statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            }
            #expect(unavailableError?.code == .metadataUnavailable)

            // Next 401 refreshes PRM, sees switch to Server B, and recovers.
            discovery.authorizationServerMetadataError = nil
            discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
                resource: nil, authorizationServers: [authServerB], scopesSupported: nil)
            discovery.authorizationServerMetadataResult = (
                server: authServerB,
                metadata: OAuthAuthorizationServerMetadata(
                    issuer: authServerB,
                    authorizationEndpoint: URL(string: "https://auth-b.example.com/authorize"),
                    tokenEndpoint: URL(string: "https://auth-b.example.com/token"),
                    registrationEndpoint: URL(string: "https://auth-b.example.com/register"),
                    codeChallengeMethodsSupported: ["S256"],
                    tokenEndpointAuthMethodsSupported: ["client_secret_basic"],
                    clientIDMetadataDocumentSupported: nil
                )
            )
            registrar.registrationOutcome = nil
            let authB = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
                clientID: "id-b", clientSecret: "secret-b")
            registrar.registrationResult = (
                response: OAuthClientRegistrationResponse(
                    clientID: "id-b", clientSecret: "secret-b",
                    tokenEndpointAuthMethod: "client_secret_basic", clientSecretExpiresAt: 0),
                updatedAuthentication: authB
            )
            let handled = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            #expect(handled == true)
            #expect(discovery.fetchProtectedResourceMetadataCallCount == 3)
            #expect(tokenClient.capturedAuthentication == authB)
        }

        // Case 4: registration_endpoint URL-validation refusals clear AS metadata so both AS
        // metadata updates and unpinned PRM server switches can recover.
        let urlRefusals: [OAuthAuthorizationError] = [
            .makePrivateIPAddressBlocked(context: "Client registration endpoint", url: "https://10.0.0.1/register"),
            .makeInsecureAuthorizationServerEndpoint(
                context: "Client registration endpoint", url: "http://auth-a.example.com/register"),
            .makeInvalidResourceURI("Invalid Client registration endpoint: https://auth-a.example.com/register"),
        ]
        for refusal in urlRefusals {
            let discovery = MockDiscoveryClient(authorizationServer: authServerA)
            let tokenClient = MockTokenClient()
            let registrar = MockClientRegistrar()
            registrar.registrationError = refusal

            let authorizer = OAuthAuthorizer(
                configuration: .clientCredentials(authentication: .dynamicRegistration),
                tokenStorage: InMemoryOAuthTokenStorage(),
                urlValidator: MockURLValidator(),
                discoveryClient: discovery,
                tokenEndpointClient: tokenClient,
                clientRegistrar: registrar,
                authCodeFlow: MockAuthCodeFlow()
            )

            let thrown = await #expect(throws: OAuthAuthorizationError.self) {
                _ = try await authorizer.handleChallenge(
                    statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            }
            #expect(thrown?.code == refusal.code)
            #expect(discovery.fetchProtectedResourceMetadataCallCount == 1)
            #expect(discovery.fetchAuthorizationServerMetadataCallCount == 1)

            // Next 401 refreshes unpinned PRM and refetches AS metadata, recovering cleanly.
            registrar.registrationError = nil
            let recoveredAuth = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
                clientID: "id-recovered", clientSecret: "secret-recovered")
            registrar.registrationResult = (
                response: OAuthClientRegistrationResponse(
                    clientID: "id-recovered", clientSecret: "secret-recovered",
                    tokenEndpointAuthMethod: "client_secret_basic", clientSecretExpiresAt: 0),
                updatedAuthentication: recoveredAuth
            )
            let handled = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            #expect(handled == true)
            #expect(discovery.fetchProtectedResourceMetadataCallCount == 2)
            #expect(discovery.fetchAuthorizationServerMetadataCallCount == 2)
            #expect(tokenClient.capturedAuthentication == recoveredAuth)
        }
    }

    @Test("403 insufficient_scope refreshes unpinned PRM after rejectedClient and recovers on server switch")
    func testInsufficientScopeStepUpRefreshesPRMAndRecoversFromServerSwitch() async throws {
        let authServerA = URL(string: "https://auth-a.example.com")!
        let authServerB = URL(string: "https://auth-b.example.com")!
        let discovery = MockDiscoveryClient(authorizationServer: authServerA)
        let tokenClient = MockTokenClient()
        let registrar = MockClientRegistrar()
        registrar.registrationOutcome = .rejectedClient(
            OAuthAuthorizationError.makeRegistrationResponseInvalid(
                "unsupported token_endpoint_auth_method 'tls_client_auth'"))

        let authorizer = OAuthAuthorizer(
            configuration: .clientCredentials(authentication: .dynamicRegistration),
            tokenStorage: InMemoryOAuthTokenStorage(),
            urlValidator: MockURLValidator(),
            discoveryClient: discovery,
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow()
        )

        // Initial 401 caches .rejectedClient for Server A.
        _ = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        }

        // PRM switches to Server B; a 403 insufficient_scope refreshes PRM and recovers.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil, authorizationServers: [authServerB], scopesSupported: nil)
        discovery.authorizationServerMetadataResult = (
            server: authServerB,
            metadata: OAuthAuthorizationServerMetadata(
                issuer: authServerB,
                authorizationEndpoint: URL(string: "https://auth-b.example.com/authorize"),
                tokenEndpoint: URL(string: "https://auth-b.example.com/token"),
                registrationEndpoint: URL(string: "https://auth-b.example.com/register"),
                codeChallengeMethodsSupported: ["S256"],
                tokenEndpointAuthMethodsSupported: ["client_secret_basic"],
                clientIDMetadataDocumentSupported: nil
            )
        )
        registrar.registrationOutcome = nil
        let authB = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
            clientID: "stepup-b", clientSecret: "secret-b")
        registrar.registrationResult = (
            response: OAuthClientRegistrationResponse(
                clientID: "stepup-b", clientSecret: "secret-b",
                tokenEndpointAuthMethod: "client_secret_basic", clientSecretExpiresAt: 0),
            updatedAuthentication: authB
        )
        let handled = try await authorizer.handleChallenge(
            statusCode: 403,
            headers: ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="admin""#],
            endpoint: endpoint,
            operationKey: "op",
            session: .shared
        )
        #expect(handled == true)
        #expect(discovery.fetchProtectedResourceMetadataCallCount == 2)
        #expect(tokenClient.capturedAuthentication == authB)
    }

    @Test("Relaunch refresh handles empty publicClient and nil-clientID CIMD fallback")
    func testRelaunchRefreshWithEmptyPublicClientAndNilClientIDCIMDFallback() async throws {
        struct StubDelegate: OAuthAuthorizationDelegate {
            func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL { redirectURI }
        }
        let authServer = URL(string: "https://auth.example.com")!
        let canonical = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: endpoint)

        // Case 1: .publicClient(clientID: "") refreshes with stored clientID and preserves it.
        do {
            let storage = InMemoryOAuthTokenStorage()
            storage.save(
                OAuthAccessToken(
                    value: "expired-empty-pub",
                    expiresAt: Date().addingTimeInterval(-60),
                    authorizationServer: authServer,
                    refreshToken: "rt-empty-pub",
                    clientID: "stored-pub-id"
                ),
                for: canonical
            )
            let tokenClient = MockTokenClient()
            tokenClient.tokenResponse = OAuthTokenResponse(
                accessToken: "refreshed-empty-pub", tokenType: "Bearer", expiresIn: 3600, scope: nil,
                refreshToken: nil)
            let registrar = MockClientRegistrar()
            let authorizer = OAuthAuthorizer(
                configuration: .authorizationCode(
                    authentication: .publicClient(clientID: ""),
                    redirectURI: URL(string: "http://127.0.0.1:8080/callback")!,
                    delegate: StubDelegate()
                ),
                tokenStorage: storage,
                urlValidator: MockURLValidator(),
                discoveryClient: MockDiscoveryClient(authorizationServer: authServer),
                tokenEndpointClient: tokenClient,
                clientRegistrar: registrar,
                authCodeFlow: MockAuthCodeFlow()
            )

            let handled = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            #expect(handled == true)
            #expect(registrar.registerCallCount == 0)
            #expect(tokenClient.capturedParameters?["grant_type"] == "refresh_token")
            #expect(tokenClient.capturedAuthentication == .publicClient(clientID: "stored-pub-id"))
            #expect(storage.load(for: canonical)?.clientID == "stored-pub-id")
        }

        // Case 2: CIMD fallback with nil clientID skips refresh and runs DCR + full grant.
        do {
            let cimdURL = URL(string: "https://client.example.com/metadata.json")!
            let storage = InMemoryOAuthTokenStorage()
            storage.save(
                OAuthAccessToken(
                    value: "expired-cimd-no-id",
                    expiresAt: Date().addingTimeInterval(-60),
                    authorizationServer: authServer,
                    refreshToken: "rt-cimd-no-id",
                    clientID: nil
                ),
                for: canonical
            )
            let tokenClient = MockTokenClient()
            let registrar = MockClientRegistrar()
            registrar.registrationResult = (
                response: OAuthClientRegistrationResponse(
                    clientID: "cimd-fallback-fresh",
                    clientSecret: nil,
                    tokenEndpointAuthMethod: "none",
                    clientSecretExpiresAt: nil
                ),
                updatedAuthentication: .publicClient(clientID: "cimd-fallback-fresh")
            )
            let authorizer = OAuthAuthorizer(
                configuration: .authorizationCode(
                    authentication: .clientIDMetadataDocument(cimdURL),
                    redirectURI: URL(string: "http://127.0.0.1:8080/callback")!,
                    delegate: StubDelegate()
                ),
                tokenStorage: storage,
                urlValidator: MockURLValidator(),
                discoveryClient: MockDiscoveryClient(authorizationServer: authServer),
                tokenEndpointClient: tokenClient,
                clientRegistrar: registrar,
                authCodeFlow: MockAuthCodeFlow()
            )

            let handled = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
            #expect(handled == true)
            #expect(registrar.registerCallCount == 1)
            #expect(tokenClient.capturedRequests.allSatisfy { $0.parameters["grant_type"] != "refresh_token" })
        }
    }

    // MARK: - Refused authorization servers

    @Test("A 2025-03-26 server whose origin is refused falls back to its default endpoints")
    func testRefusedFallbackOriginUsesDefaultEndpoints() async throws {
        let origin = URL(string: "https://mcp.example.com")!
        let discovery = MockDiscoveryClient()
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil, authorizationServers: [origin], scopesSupported: nil, isFallback: true)
        discovery.candidateRefusal = OAuthAuthorizationError.makePrivateIPAddressBlocked(
            context: "Authorization server issuer", url: origin.absoluteString)
        let tokenClient = MockTokenClient()
        let authorizer = makeAuthorizer(discoveryClient: discovery, tokenClient: tokenClient)

        let handled = try await authorizer.handleChallenge(
            statusCode: 401, headers: ["WWW-Authenticate": "Bearer"], endpoint: endpoint, operationKey: nil,
            session: .shared)

        #expect(handled)
        #expect(discovery.lastReportRefused == false)
        #expect(tokenClient.capturedEndpoint == origin.appendingPathComponent("token"))
    }

    @Test("A 2025-03-26 fallback origin does not fall back to default endpoints on metadataUnavailable")
    func testFallbackOriginRethrowsMetadataUnavailable() async {
        let origin = URL(string: "https://mcp.example.com")!
        let discovery = MockDiscoveryClient()
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil, authorizationServers: [origin], scopesSupported: nil, isFallback: true)
        discovery.authorizationServerMetadataError = OAuthAuthorizationError.makeMetadataUnavailable(
            url: origin, reason: "HTTP 503")
        let tokenClient = MockTokenClient()
        let authorizer = makeAuthorizer(discoveryClient: discovery, tokenClient: tokenClient)

        let error = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: ["WWW-Authenticate": "Bearer"], endpoint: endpoint, operationKey: nil,
                session: .shared)
        }
        #expect(error?.code == .metadataUnavailable)
        #expect(tokenClient.requestCallCount == 0)
    }

    @Test("Explicit empty challenge scope omits scope instead of falling back to scopes_supported")
    func testExplicitEmptyChallengeScopeDoesNotFallbackToScopesSupported() async throws {
        let discovery = MockDiscoveryClient()
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: endpoint.absoluteString,
            authorizationServers: [URL(string: "https://auth.example.com")!],
            scopesSupported: ["files:read", "files:write"])
        let tokenClient = MockTokenClient()
        let authorizer = makeAuthorizer(discoveryClient: discovery, tokenClient: tokenClient)

        let handled = try await authorizer.handleChallenge(
            statusCode: 401,
            headers: ["WWW-Authenticate": #"Bearer scope="""#],
            endpoint: endpoint,
            operationKey: nil,
            session: .shared)
        #expect(handled)
        #expect(tokenClient.capturedParameters?["scope"] == nil)
    }

    @Test("AccessTokenProviderContext.challengedScopes honors custom parseScopeString and explicit empty scope")
    func testAccessTokenProviderContextChallengedScopesConsistency() async throws {
        struct CommaScopeSelector: OAuthScopeSelecting {
            func parseScopeString(_ scope: String) -> Set<String> {
                Set(scope.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
            }
            func selectScopes(challengeScopes: Set<String>?, scopesSupported: [String]?) -> Set<String>? {
                if let challengeScopes { return challengeScopes.isEmpty ? nil : challengeScopes }
                return scopesSupported.map(Set.init)
            }
            func serialize(_ scopes: Set<String>) -> String? {
                scopes.isEmpty ? nil : scopes.sorted().joined(separator: " ")
            }
        }
        actor ContextRecorder {
            var contexts: [OAuthConfiguration.AccessTokenProviderContext] = []
            func append(_ context: OAuthConfiguration.AccessTokenProviderContext) { contexts.append(context) }
        }

        let recorder = ContextRecorder()
        let discovery = MockDiscoveryClient()
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: endpoint.absoluteString,
            authorizationServers: [URL(string: "https://auth.example.com")!],
            scopesSupported: ["fallback"])
        var config = OAuthConfiguration.clientCredentials(
            authentication: .clientSecretBasic(clientID: "c", clientSecret: "s"))
        config.accessTokenProvider = { context, _ in
            await recorder.append(context)
            return OAuthAccessToken(value: "ext-token", tokenType: .bearer)
        }
        let authorizer = OAuthAuthorizer(
            configuration: config,
            scopeSelector: CommaScopeSelector(),
            urlValidator: MockURLValidator(),
            discoveryClient: discovery,
            tokenEndpointClient: MockTokenClient(),
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: MockAuthCodeFlow())

        // Custom parseScopeString parses comma-separated scopes consistently for challengedScopes & requestedScopes.
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401,
                headers: ["WWW-Authenticate": #"Bearer scope="alpha,beta""#],
                endpoint: endpoint,
                operationKey: nil,
                session: .shared))
        let first = try #require(await recorder.contexts.last)
        #expect(first.challengedScopes == ["alpha", "beta"])
        #expect(first.requestedScopes == ["alpha", "beta"])

        // Explicit empty scope="" surfaces [] in challengedScopes and omits requestedScopes without fallback.
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401,
                headers: ["WWW-Authenticate": #"Bearer scope="""#],
                endpoint: endpoint,
                operationKey: nil,
                session: .shared))
        let second = try #require(await recorder.contexts.last)
        #expect(second.challengedScopes == [])
        #expect(second.requestedScopes == nil)
    }

    @Test("TokenEndpointAuthentication.unauthenticated skips DCR on non-jwtBearer grants and refuses empty clientID in auth code flow")
    func testUnauthenticatedAuthenticationInvariants() async throws {
        let registrar = MockClientRegistrar()
        let tokenClient = MockTokenClient()
        let ccAuthorizer = OAuthAuthorizer(
            configuration: .clientCredentials(authentication: .unauthenticated),
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(),
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow())
        #expect(
            try await ccAuthorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(registrar.registerCallCount == 0)
        #expect(tokenClient.requestCallCount == 1)
        #expect(tokenClient.capturedAuthentication == .unauthenticated)

        struct StubDelegate: OAuthAuthorizationDelegate {
            func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL { redirectURI }
        }
        let codeAuthorizer = OAuthAuthorizer(
            configuration: .authorizationCode(
                authentication: .unauthenticated,
                redirectURI: URL(string: "http://127.0.0.1:8080/callback")!,
                delegate: StubDelegate()),
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(),
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: MockAuthCodeFlow())
        let error = await #expect(throws: OAuthAuthorizationError.self) {
            _ = try await codeAuthorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        }
        #expect(error?.code == .registrationInformationRequired)
        #expect(registrar.registerCallCount == 0)
    }

    @Test("Refused authorization servers named by the resource fail with the refusal")
    func testRefusedListedServerFails() async throws {
        let refusal = OAuthAuthorizationError.makePrivateIPAddressBlocked(
            context: "Authorization server issuer", url: "https://10.0.0.1")
        let discovery = MockDiscoveryClient()
        discovery.candidateRefusal = refusal
        let tokenClient = MockTokenClient()
        let authorizer = makeAuthorizer(discoveryClient: discovery, tokenClient: tokenClient)

        await #expect {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        } throws: { error in
            (error as? OAuthAuthorizationError)?.errorDescription == refusal.errorDescription
        }
        #expect(discovery.lastReportRefused == true)
        #expect(tokenClient.requestCallCount == 0)
    }

    // MARK: - Private addresses

    /// An authorizer with the SDK's URL validator.
    func makeValidatingAuthorizer(
        grantType: OAuthConfiguration.GrantType = .clientCredentials,
        authentication: OAuthConfiguration.TokenEndpointAuthentication = .clientSecretBasic(
            clientID: "client", clientSecret: "secret"),
        endpointOverrides: OAuthConfiguration.EndpointOverrides = .discovered,
        discoveryClient: MockDiscoveryClient,
        tokenClient: MockTokenClient = MockTokenClient(),
        registrar: MockClientRegistrar = MockClientRegistrar(),
        authCodeFlow: MockAuthCodeFlow = MockAuthCodeFlow()
    ) -> OAuthAuthorizer {
        OAuthAuthorizer(
            configuration: OAuthConfiguration(
                grantType: grantType,
                authentication: authentication,
                endpointOverrides: endpointOverrides,
                authorizationRedirectURI: URL(string: "https://app.example.com/callback")!
            ),
            urlValidator: OAuthURLPolicy(),
            discoveryClient: discoveryClient,
            tokenEndpointClient: tokenClient,
            clientRegistrar: registrar,
            authCodeFlow: authCodeFlow
        )
    }

    func isPrivateIPBlocked(_ error: any Error, _ context: String, _ url: String) -> Bool {
        (error as? OAuthAuthorizationError)?.errorDescription
            == OAuthAuthorizationError.makePrivateIPAddressBlocked(context: context, url: url).errorDescription
    }

    @Test("A challenge's resource_metadata URL on a private address is refused before discovery")
    func testPrivateResourceMetadataURLIsRefused() async throws {
        let discovery = MockDiscoveryClient()
        let authorizer = makeValidatingAuthorizer(discoveryClient: discovery)
        let metadataURL = "https://10.0.0.1/.well-known/oauth-protected-resource"

        await #expect {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: ["WWW-Authenticate": "Bearer resource_metadata=\"\(metadataURL)\""],
                endpoint: endpoint, operationKey: nil, session: .shared)
        } throws: { isPrivateIPBlocked($0, "Protected resource metadata URL", metadataURL) }
        #expect(discovery.fetchProtectedResourceMetadataCallCount == 0)
    }

    @Test("A token endpoint on a private address is refused before the token request")
    func testPrivateTokenEndpointIsRefused() async throws {
        let tokenEndpoint = "https://[fd00::1]/token"
        let discovery = MockDiscoveryClient(tokenEndpoint: URL(string: tokenEndpoint)!)
        let tokenClient = MockTokenClient()
        let authorizer = makeValidatingAuthorizer(discoveryClient: discovery, tokenClient: tokenClient)

        await #expect {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        } throws: { isPrivateIPBlocked($0, "Token endpoint", tokenEndpoint) }
        #expect(tokenClient.requestCallCount == 0)
    }

    @Test("An authorization endpoint on a private address is refused before the user is sent there")
    func testPrivateAuthorizationEndpointIsRefused() async throws {
        let authorizationEndpoint = "https://192.168.1.10/authorize"
        let discovery = MockDiscoveryClient()
        let server = discovery.authorizationServerMetadataResult
        discovery.authorizationServerMetadataResult = (
            server: server.server,
            metadata: OAuthAuthorizationServerMetadata(
                issuer: server.server,
                authorizationEndpoint: URL(string: authorizationEndpoint)!,
                tokenEndpoint: server.metadata.tokenEndpoint,
                registrationEndpoint: nil,
                codeChallengeMethodsSupported: ["S256"],
                tokenEndpointAuthMethodsSupported: nil,
                clientIDMetadataDocumentSupported: nil
            )
        )
        let authCodeFlow = MockAuthCodeFlow()
        let authorizer = makeValidatingAuthorizer(
            grantType: .authorizationCode, discoveryClient: discovery, authCodeFlow: authCodeFlow)

        await #expect {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        } throws: { isPrivateIPBlocked($0, "Authorization endpoint", authorizationEndpoint) }
        #expect(authCodeFlow.buildURLCallCount == 0)
        #expect(authCodeFlow.performCallCount == 0)
    }

    // MARK: - Loopback hosts

    /// URLs on this machine, written in the ways a server can name them.
    static let loopbackURLs = [
        "http://127.0.0.1:8080/x", "https://127.0.0.2/x", "https://localhost/x", "https://localhost./x",
        "https://app.localhost/x", "https://[::1]/x", "https://[::ffff:127.0.0.1]/x",
    ]

    @Test(
        "A loopback resource_metadata URL from an endpoint that is not on loopback is refused before discovery",
        arguments: loopbackURLs)
    func testLoopbackResourceMetadataURLIsRefused(metadataURL: String) async throws {
        let discovery = MockDiscoveryClient()
        let authorizer = makeValidatingAuthorizer(discoveryClient: discovery)

        await #expect {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: ["WWW-Authenticate": "Bearer resource_metadata=\"\(metadataURL)\""],
                endpoint: endpoint, operationKey: nil, session: .shared)
        } throws: { isPrivateIPBlocked($0, "Protected resource metadata URL", metadataURL) }
        #expect(discovery.fetchProtectedResourceMetadataCallCount == 0)
    }

    @Test("A loopback resource_metadata URL is fetched when the endpoint is on loopback too")
    func testLoopbackResourceMetadataURLFromLoopbackEndpoint() async throws {
        let discovery = MockDiscoveryClient()
        let tokenClient = MockTokenClient()
        let authorizer = makeValidatingAuthorizer(discoveryClient: discovery, tokenClient: tokenClient)
        let localEndpoint = URL(string: "http://localhost:8080/mcp")!
        let metadataURL = URL(string: "http://localhost:8080/.well-known/oauth-protected-resource/mcp")!

        let handled = try await authorizer.handleChallenge(
            statusCode: 401,
            headers: ["WWW-Authenticate": "Bearer resource_metadata=\"\(metadataURL.absoluteString)\""],
            endpoint: localEndpoint, operationKey: nil, session: .shared)

        #expect(handled)
        #expect(discovery.lastProtectedResourceMetadataCandidates.first == metadataURL)
        #expect(tokenClient.requestCallCount == 1)
    }

    @Test(
        "Authorization servers the resource names may be on loopback only when the endpoint is",
        arguments: zip(["https://mcp.example.com/mcp", "http://127.0.0.1:8080/mcp"], [false, true]))
    func testListedAuthorizationServersFollowTheEndpoint(endpoint: String, allowsLoopback: Bool) async throws {
        let discovery = MockDiscoveryClient()
        let authorizer = makeValidatingAuthorizer(discoveryClient: discovery)

        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: ["WWW-Authenticate": "Bearer"], endpoint: URL(string: endpoint)!,
            operationKey: nil, session: .shared)

        #expect(discovery.lastAllowingLoopback == allowsLoopback)
    }

    @Test("A configured authorization server on loopback is used with its loopback token endpoint")
    func testConfiguredLoopbackAuthorizationServer() async throws {
        let server = URL(string: "https://localhost:8443")!
        let tokenEndpoint = URL(string: "https://localhost:8443/token")!
        let discovery = MockDiscoveryClient(authorizationServer: server, tokenEndpoint: tokenEndpoint)
        let tokenClient = MockTokenClient()
        let authorizer = makeValidatingAuthorizer(
            endpointOverrides: .init(authorizationServer: server), discoveryClient: discovery,
            tokenClient: tokenClient)

        let handled = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)

        #expect(handled)
        #expect(discovery.lastAllowingLoopback == true)
        #expect(tokenClient.capturedEndpoint == tokenEndpoint)
    }

    @Test("A loopback token endpoint of an authorization server that is not on loopback is refused")
    func testLoopbackTokenEndpointIsRefused() async throws {
        let tokenEndpoint = "https://127.0.0.1:9443/token"
        let discovery = MockDiscoveryClient(tokenEndpoint: URL(string: tokenEndpoint)!)
        let tokenClient = MockTokenClient()
        let authorizer = makeValidatingAuthorizer(discoveryClient: discovery, tokenClient: tokenClient)

        await #expect {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        } throws: { isPrivateIPBlocked($0, "Token endpoint", tokenEndpoint) }
        #expect(tokenClient.requestCallCount == 0)
    }

    @Test("A loopback authorization endpoint of an authorization server that is not on loopback is refused")
    func testLoopbackAuthorizationEndpointIsRefused() async throws {
        let authorizationEndpoint = "https://localhost/authorize"
        let discovery = MockDiscoveryClient()
        let server = discovery.authorizationServerMetadataResult
        discovery.authorizationServerMetadataResult = (
            server: server.server,
            metadata: OAuthAuthorizationServerMetadata(
                issuer: server.server,
                authorizationEndpoint: URL(string: authorizationEndpoint)!,
                tokenEndpoint: server.metadata.tokenEndpoint,
                registrationEndpoint: nil,
                codeChallengeMethodsSupported: ["S256"],
                tokenEndpointAuthMethodsSupported: nil,
                clientIDMetadataDocumentSupported: nil
            )
        )
        let authCodeFlow = MockAuthCodeFlow()
        let authorizer = makeValidatingAuthorizer(
            grantType: .authorizationCode, discoveryClient: discovery, authCodeFlow: authCodeFlow)

        await #expect {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        } throws: { isPrivateIPBlocked($0, "Authorization endpoint", authorizationEndpoint) }
        #expect(authCodeFlow.buildURLCallCount == 0)
        #expect(authCodeFlow.performCallCount == 0)
    }

    @Test(
        "The registration endpoint may be on loopback only when the authorization server is",
        arguments: zip(["https://auth.example.com", "https://localhost:8443"], [false, true]))
    func testRegistrationFollowsTheAuthorizationServer(server: String, allowsLoopback: Bool) async throws {
        let serverURL = URL(string: server)!
        let registrar = MockClientRegistrar()
        let authorizer = makeValidatingAuthorizer(
            authentication: .publicClient(clientID: "plain-client"),
            endpointOverrides: .init(authorizationServer: serverURL),
            discoveryClient: MockDiscoveryClient(
                authorizationServer: serverURL, tokenEndpoint: serverURL.appendingPathComponent("token")),
            registrar: registrar)

        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)

        #expect(registrar.registerCallCount == 1)
        #expect(registrar.lastAllowingLoopback == allowsLoopback)
    }

    // MARK: - AccessTokenProvider

    @Test("AccessTokenProvider token with expiresAt is proactively refreshed through the provider in prepare")
    func testAccessTokenProviderProactiveRefresh() async throws {
        actor ProviderState {
            var contexts: [OAuthConfiguration.AccessTokenProviderContext] = []
            func next(_ context: OAuthConfiguration.AccessTokenProviderContext) -> OAuthAccessToken {
                contexts.append(context)
                if contexts.count == 1 {
                    // Within the 60 s default proactive refresh window, outside 30 s expiry skew.
                    return OAuthAccessToken(
                        value: "ext-token-1",
                        expiresAt: Date().addingTimeInterval(45),
                        scopes: ["read"]
                    )
                }
                return OAuthAccessToken(
                    value: "ext-token-2",
                    expiresAt: Date().addingTimeInterval(3600),
                    scopes: ["read"]
                )
            }
        }
        let providerState = ProviderState()
        let storage = InMemoryOAuthTokenStorage()
        let tokenClient = MockTokenClient()
        var config = OAuthConfiguration.clientCredentials(authentication: .publicClient(clientID: "client"))
        config.accessTokenProvider = { context, _ in
            await providerState.next(context)
        }
        let authorizer = OAuthAuthorizer(
            configuration: config,
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(),
            tokenEndpointClient: tokenClient,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: MockAuthCodeFlow()
        )

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(storage.load(for: endpoint)?.value == "ext-token-1")
        #expect(tokenClient.requestCallCount == 0)

        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(storage.load(for: endpoint)?.value == "ext-token-2")
        #expect(tokenClient.requestCallCount == 0)
        let contexts = await providerState.contexts
        #expect(contexts.count == 2)
        #expect(contexts[0].statusCode == 401)
        #expect(contexts[1].statusCode == 0)
        #expect(contexts[1].requestedScopes == Set(["read"]))
    }

    @Test("AccessTokenProvider returning nil falls through to normal grant acquisition")
    func testAccessTokenProviderNilFallsThrough() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokenClient = MockTokenClient()
        var config = OAuthConfiguration.clientCredentials(
            authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret"))
        config.accessTokenProvider = { _, _ in nil }
        let authorizer = OAuthAuthorizer(
            configuration: config,
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(),
            tokenEndpointClient: tokenClient,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: MockAuthCodeFlow()
        )

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(tokenClient.requestCallCount == 1)
        #expect(storage.load(for: endpoint)?.value == "mock-access-token")
    }

    @Test("AccessTokenProvider throwing during prepare does not fall through to OAuth grant")
    func testAccessTokenProviderThrowingInPrepareDoesNotFallThrough() async throws {
        struct ProviderFailure: Error {}
        actor ProviderCalls {
            var count = 0
            func next() throws -> OAuthAccessToken? {
                count += 1
                if count == 1 {
                    // Within the 60 s default proactive refresh window, outside 30 s expiry skew.
                    return OAuthAccessToken(
                        value: "ext-token-1",
                        expiresAt: Date().addingTimeInterval(45),
                        scopes: ["read"]
                    )
                }
                throw ProviderFailure()
            }
        }
        let calls = ProviderCalls()
        let storage = InMemoryOAuthTokenStorage()
        let tokenClient = MockTokenClient()
        var config = OAuthConfiguration.clientCredentials(
            authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret"))
        config.accessTokenProvider = { _, _ in
            try await calls.next()
        }
        let authorizer = OAuthAuthorizer(
            configuration: config,
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(),
            tokenEndpointClient: tokenClient,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: MockAuthCodeFlow()
        )

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(storage.load(for: endpoint)?.value == "ext-token-1")
        #expect(tokenClient.requestCallCount == 0)

        // Proactive renewal sees provider failure; it must NOT fall through to client_credentials.
        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(await calls.count == 2)
        #expect(tokenClient.requestCallCount == 0)
        #expect(storage.load(for: endpoint)?.value == "ext-token-1")
    }

    @Test("Large expires_in (Int.max) does not trap during proactive renewal in prepare")
    func testLargeExpiresInDoesNotTrapInPrepare() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "huge-lifetime-token",
            tokenType: "Bearer",
            expiresIn: Int.max,
            scope: nil,
            refreshToken: "refresh-token"
        )
        let config = OAuthConfiguration.clientCredentials(
            authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret"))
        let authorizer = OAuthAuthorizer(
            configuration: config,
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(),
            tokenEndpointClient: tokenClient,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: MockAuthCodeFlow()
        )

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(storage.load(for: endpoint)?.value == "huge-lifetime-token")

        // Previously trapped in Duration.seconds(Double(Int.max)) due to 2^63 rounding.
        try await authorizer.prepare(for: endpoint, session: .shared)
        #expect(tokenClient.requestCallCount == 1)
        #expect(storage.load(for: endpoint)?.value == "huge-lifetime-token")
    }

    @Test("AccessTokenProvider token is always presented as Bearer even when DPoP is configured")
    func testAccessTokenProviderAlwaysPresentedAsBearer() async throws {
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let storage = InMemoryOAuthTokenStorage()
        var config = OAuthConfiguration.clientCredentials(authentication: .publicClient(clientID: "client"))
        config.dpop = dpop
        config.accessTokenProvider = { _, _ in
            // Even if the caller passes .dpop / keyThumbprint, the authorizer stores and presents it as Bearer.
            OAuthAccessToken(
                value: "external-token",
                tokenType: .dpop,
                expiresAt: Date().addingTimeInterval(3600),
                keyThumbprint: dpop.keyThumbprint
            )
        }
        let authorizer = OAuthAuthorizer(
            configuration: config,
            tokenStorage: storage,
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(),
            tokenEndpointClient: MockTokenClient(),
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: MockAuthCodeFlow()
        )

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared))
        let stored = try #require(storage.load(for: endpoint))
        #expect(stored.tokenType == .bearer)
        #expect(stored.keyThumbprint == nil)
        let headers = try await authorizer.authorizationHeaders(for: endpoint, method: "POST")
        #expect(headers == [HTTPHeaderName.authorization: "Bearer external-token"])
    }

    @Test("OAuthConfiguration.authorizationCode invokes delegate with authorization URL and redirectURI")
    func testAuthorizationCodeFactoryInvokesDelegateWithRedirectURI() async throws {
        actor DelegateCapture: OAuthAuthorizationDelegate {
            var capturedRedirectURI: URL?
            func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
                capturedRedirectURI = redirectURI
                let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let state = components?.queryItems?.first(where: { $0.name == "state" })?.value ?? ""
                return URL(string: "\(redirectURI.absoluteString)?code=factory-code&state=\(state)")!
            }
        }
        let redirectURI = URL(string: "https://app.example.com/callback")!
        let delegate = DelegateCapture()
        let tokenClient = MockTokenClient()
        let config = OAuthConfiguration.authorizationCode(
            authentication: .publicClient(clientID: "my-client"),
            redirectURI: redirectURI,
            delegate: delegate
        )
        let authorizer = OAuthAuthorizer(
            configuration: config,
            urlValidator: MockURLValidator(),
            discoveryClient: MockDiscoveryClient(),
            tokenEndpointClient: tokenClient,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: AuthorizationCodeFlow()
        )

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared))
        #expect(await delegate.capturedRedirectURI == redirectURI)
        #expect(tokenClient.capturedParameters?["code"] == "factory-code")
        #expect(tokenClient.capturedIssuer == "https://auth.example.com")
    }

    @Test("Authorization code flow preserves authorization_endpoint query parameters end-to-end")
    func testAuthorizationCodeFlowPreservesEndpointQueryParametersEndToEnd() async throws {
        actor DelegateCapture: OAuthAuthorizationDelegate {
            var capturedURL: URL?
            func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
                capturedURL = url
                let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let state = components?.queryItems?.first(where: { $0.name == "state" })?.value ?? ""
                return try #require(URL(string: "\(redirectURI.absoluteString)?code=b2c-code&state=\(state)"))
            }
        }
        let redirectURI = try #require(URL(string: "https://app.example.com/callback"))
        let delegate = DelegateCapture()
        let tokenClient = MockTokenClient()
        let discovery = MockDiscoveryClient()
        discovery.authorizationServerMetadataResult.metadata = OAuthAuthorizationServerMetadata(
            issuer: URL(string: "https://auth.example.com"),
            authorizationEndpoint: URL(
                string:
                    "https://auth.example.com/oauth2/v2.0/authorize?p=B2C_1_signin&State=stale&request_uri=urn:evil"
            ),
            tokenEndpoint: URL(string: "https://auth.example.com/token"),
            registrationEndpoint: nil,
            codeChallengeMethodsSupported: ["S256"],
            tokenEndpointAuthMethodsSupported: nil,
            clientIDMetadataDocumentSupported: nil
        )
        let config = OAuthConfiguration.authorizationCode(
            authentication: .publicClient(clientID: "my-client"),
            redirectURI: redirectURI,
            delegate: delegate
        )
        let authorizer = OAuthAuthorizer(
            configuration: config,
            urlValidator: OAuthURLPolicy(),
            discoveryClient: discovery,
            tokenEndpointClient: tokenClient,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: AuthorizationCodeFlow()
        )

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared))
        let presentedURL = try #require(await delegate.capturedURL)
        let components = try #require(URLComponents(url: presentedURL, resolvingAgainstBaseURL: false))
        let items = try #require(components.queryItems)
        #expect(items.first == URLQueryItem(name: "p", value: "B2C_1_signin"))
        #expect(items.filter { $0.name.lowercased() == "state" }.count == 1)
        #expect(!items.contains(where: { $0.name.lowercased() == "request_uri" }))
        #expect(tokenClient.capturedParameters?["code"] == "b2c-code")
    }

    @Test("Authorization code flow propagates RFC 6749 section 4.1.2.1 error redirect end-to-end")
    func testAuthorizationCodeFlowPropagatesErrorRedirectEndToEnd() async throws {
        actor ErrorRedirectDelegate: OAuthAuthorizationDelegate {
            let querySuffix: String
            init(querySuffix: String) { self.querySuffix = querySuffix }
            func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
                let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let state = components?.queryItems?.first(where: { $0.name == "state" })?.value ?? ""
                return try #require(
                    URL(string: "\(redirectURI.absoluteString)?\(querySuffix)&state=\(state)"))
            }
        }

        let redirectURI = try #require(URL(string: "https://app.example.com/callback"))
        let tokenClient = MockTokenClient()
        let discovery = MockDiscoveryClient()
        discovery.authorizationServerMetadataResult.metadata.authorizationResponseIssParameterSupported = true

        let authorizer = OAuthAuthorizer(
            configuration: .authorizationCode(
                authentication: .publicClient(clientID: "my-client"),
                redirectURI: redirectURI,
                delegate: ErrorRedirectDelegate(
                    querySuffix:
                        "error=access_denied&error_description=User+denied+consent&iss=https%3A%2F%2Fauth.example.com"
                )
            ),
            urlValidator: OAuthURLPolicy(),
            discoveryClient: discovery,
            tokenEndpointClient: tokenClient,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: AuthorizationCodeFlow()
        )

        let error = await #expect(throws: OAuthAuthorizationError.self) {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        }
        #expect(error?.code == .authorizationRequestFailed)
        #expect(error?.statusCode == nil)
        #expect(error?.oauthError == "access_denied")
        #expect(error?.detail == "User denied consent")
        #expect(tokenClient.capturedParameters == nil)

        // Mismatched iss on an error redirect is still rejected before surfacing oauthError.
        let badIssuerAuthorizer = OAuthAuthorizer(
            configuration: .authorizationCode(
                authentication: .publicClient(clientID: "my-client"),
                redirectURI: redirectURI,
                delegate: ErrorRedirectDelegate(
                    querySuffix:
                        "error=access_denied&iss=https%3A%2F%2Fevil.example.com"
                )
            ),
            urlValidator: OAuthURLPolicy(),
            discoveryClient: discovery,
            tokenEndpointClient: tokenClient,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: AuthorizationCodeFlow()
        )
        let issuerError = await #expect(throws: OAuthAuthorizationError.self) {
            try await badIssuerAuthorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil, session: .shared)
        }
        #expect(issuerError?.code == .authorizationResponseIssuerMismatch)
        #expect(issuerError?.oauthError == nil)
        #expect(tokenClient.capturedParameters == nil)
    }
}

#if swift(>=6.1)
    // The `resource` parameter as a token request carries it, through the
    // SDK's own discovery and token endpoint clients (RFC 8707 §2).
    @Suite("OAuthAuthorizer resource parameter on the wire")
    struct OAuthResourceParameterWireTests {
        /// The bodies of the token requests, in order.
        actor TokenRequestBodies {
            private(set) var all: [String] = []
            func append(_ body: String) { all.append(body) }
        }

        /// The body of `request`, which a URLProtocol may see as a stream.
        static func body(of request: URLRequest) -> String {
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count > 0 else { break }
                    body.append(buffer, count: count)
                }
            }
            return String(decoding: body, as: UTF8.self)
        }

        /// Answers a 401 for `endpoint` with an authorizer that uses the SDK's
        /// own discovery and token endpoint clients, against metadata naming
        /// `metadataResource`; returns the form parameters of the one token
        /// request, as sent.
        static func tokenRequestParameters(
            endpoint: URL, metadataResource: String?, storage: InMemoryOAuthTokenStorage,
            metadataDiscovery: any OAuthMetadataDiscovering = DefaultOAuthMetadataDiscovery()
        ) async throws -> [String] {
            let (session, key) = makeIsolatedSession()
            let bodies = TokenRequestBodies()
            let resourceMember = metadataResource.map { #""resource":"\#($0)","# } ?? ""
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let url = try #require(request.url)
                func reply(_ json: String) -> (HTTPURLResponse, Data) {
                    (
                        HTTPURLResponse(
                            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"])!, Data(json.utf8)
                    )
                }
                switch (url.host, url.path) {
                case ("mcp.example.com", let path) where path.hasPrefix("/.well-known/oauth-protected-resource"):
                    return reply(#"{\#(resourceMember)"authorization_servers":["https://auth.example.com"]}"#)
                case ("auth.example.com", "/.well-known/oauth-authorization-server"):
                    return reply(
                        #"{"issuer":"https://auth.example.com","token_endpoint":"https://auth.example.com/token","code_challenge_methods_supported":["S256"]}"#
                    )
                case ("auth.example.com", "/token"):
                    await bodies.append(Self.body(of: request))
                    return reply(#"{"access_token":"wire-token","token_type":"Bearer","expires_in":3600}"#)
                default:
                    return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!, Data())
                }
            }
            let authorizer = OAuthAuthorizer(
                configuration: .clientCredentials(
                    authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret")),
                tokenStorage: storage, metadataDiscovery: metadataDiscovery)

            let result = try await authorizer.handleChallenge(
                HTTPAuthorizationChallenge(statusCode: 401, headers: ["WWW-Authenticate": "Bearer"], endpoint: endpoint),
                session: session)
            #expect(result == .retry)
            let sent = await bodies.all
            #expect(sent.count == 1)
            return try #require(sent.first).split(separator: "&").map(String.init)
        }

        @Test(
            "A token request names the canonical resource, whatever the metadata's spelling",
            arguments: ["https://mcp.example.com/mcp", "https://MCP.example.com:443/mcp/", nil])
        func tokenRequestResource(metadataResource: String?) async throws {
            let storage = InMemoryOAuthTokenStorage()
            let endpoint = URL(string: "https://mcp.example.com/mcp")!
            let parameters = try await Self.tokenRequestParameters(
                endpoint: endpoint, metadataResource: metadataResource, storage: storage)
            // The form body, as sent: the `resource` is percent-encoded with
            // nothing after it.
            #expect(parameters.contains("resource=https%3A%2F%2Fmcp.example.com%2Fmcp"), "\(parameters)")
            #expect(storage.load(for: endpoint)?.value == "wire-token")
        }

        /// Keeps the trailing slash of a resource whose slash is significant,
        /// on top of the default.
        struct TrailingSlashDiscovery: OAuthMetadataDiscovering {
            let base = DefaultOAuthMetadataDiscovery()

            func protectedResourceMetadataURLs(for endpoint: URL) -> [URL] {
                base.protectedResourceMetadataURLs(for: endpoint)
            }
            func authorizationServerMetadataURLs(for issuer: URL) -> [URL] {
                base.authorizationServerMetadataURLs(for: issuer)
            }
            func canonicalResourceURI(from endpoint: URL) throws -> URL {
                let canonical = try base.canonicalResourceURI(from: endpoint)
                guard endpoint.path.count > 1, endpoint.absoluteString.hasSuffix("/") else { return canonical }
                return URL(string: canonical.absoluteString + "/")!
            }
            func authorizationServerFallbackIssuer(from endpoint: URL) throws -> URL {
                try base.authorizationServerFallbackIssuer(from: endpoint)
            }
            func protectedResourceMatches(resource: URL, endpoint: URL) -> Bool {
                base.protectedResourceMatches(resource: resource, endpoint: endpoint)
            }
        }

        // The documented opt-out for a server whose trailing slash is
        // significant: a wrapping OAuthMetadataDiscovering.
        @Test("A metadata discovery that wraps the default can keep a significant trailing slash")
        func trailingSlashOptOut() async throws {
            let storage = InMemoryOAuthTokenStorage()
            let endpoint = URL(string: "https://mcp.example.com/mcp/")!
            let parameters = try await Self.tokenRequestParameters(
                endpoint: endpoint, metadataResource: "https://mcp.example.com/mcp/", storage: storage,
                metadataDiscovery: TrailingSlashDiscovery())
            #expect(parameters.contains("resource=https%3A%2F%2Fmcp.example.com%2Fmcp%2F"), "\(parameters)")
            #expect(storage.load(for: endpoint)?.value == "wire-token")
            #expect(storage.load(for: URL(string: "https://mcp.example.com/mcp")!) == nil)
        }

        @Test("privateKeyJWT(clientID:key:) sends discovered issuer as aud on the wire")
        func privateKeyJWTUsesDiscoveredIssuerAsAud() async throws {
            let (session, key) = makeIsolatedSession()
            let bodies = TokenRequestBodies()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let url = try #require(request.url)
                func reply(_ json: String) -> (HTTPURLResponse, Data) {
                    (
                        HTTPURLResponse(
                            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"])!, Data(json.utf8)
                    )
                }
                switch (url.host, url.path) {
                case ("mcp.example.com", let path) where path.hasPrefix("/.well-known/oauth-protected-resource"):
                    return reply(#"{"resource":"https://mcp.example.com/mcp","authorization_servers":["https://auth.example.com"]}"#)
                case ("auth.example.com", "/.well-known/oauth-authorization-server"):
                    return reply(
                        #"{"issuer":"https://auth.example.com","token_endpoint":"https://auth.example.com/oauth/token","code_challenge_methods_supported":["S256"]}"#
                    )
                case ("auth.example.com", "/oauth/token"):
                    await bodies.append(Self.body(of: request))
                    return reply(#"{"access_token":"jwt-auth-token","token_type":"Bearer","expires_in":3600}"#)
                default:
                    return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!, Data())
                }
            }
            let signingKey = P256.Signing.PrivateKey()
            let authorizer = OAuthAuthorizer(
                configuration: .clientCredentials(
                    authentication: .privateKeyJWT(clientID: "my-jwt-client", key: signingKey)))
            let endpoint = URL(string: "https://mcp.example.com/mcp")!
            let result = try await authorizer.handleChallenge(
                HTTPAuthorizationChallenge(statusCode: 401, headers: ["WWW-Authenticate": "Bearer"], endpoint: endpoint),
                session: session)
            #expect(result == .retry)

            let bodyStr = try #require(await bodies.all.first)
            let params = Dictionary(
                uniqueKeysWithValues: bodyStr.split(separator: "&").map { pair -> (String, String) in
                    let kv = pair.split(separator: "=", maxSplits: 1)
                    let k = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                    let v = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
                    return (k, v)
                })
            #expect(params["client_id"] == "my-jwt-client")
            #expect(params["client_assertion_type"] == "urn:ietf:params:oauth:client-assertion-type:jwt-bearer")
            let assertion = try #require(params["client_assertion"])
            let parts = assertion.split(separator: ".")
            #expect(parts.count == 3)
            var base64Payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            base64Payload += String(repeating: "=", count: (4 - base64Payload.count % 4) % 4)
            let payloadData = try #require(Data(base64Encoded: base64Payload))
            let payload = try #require(try JSONSerialization.jsonObject(with: payloadData) as? [String: Any])
            #expect(payload["iss"] as? String == "my-jwt-client")
            #expect(payload["sub"] as? String == "my-jwt-client")
            #expect(payload["aud"] as? String == "https://auth.example.com")
        }

        @Test("Real OAuthClientRegistrar over HTTP caches rejectedClient with cooldown and retries empty client_id")
        func realRegistrarRejectedClientCooldownAndEmptyClientIDOverHTTP() async throws {
            final class WireState: Sendable {
                struct Counters {
                    var asMetadataCalls = 0
                    var registerCalls = 0
                    var registerResponse = #"{"client_id":"orphaned-1","token_endpoint_auth_method":"tls_client_auth"}"#
                }
                let state = Mutex(Counters())
            }

            let endpoint = URL(string: "https://mcp.example.com/mcp")!

            // Case 1: 201 with non-empty client_id + unsupported auth method is cached until cooldown elapses.
            do {
                let wire = WireState()
                let clock = TestClock()
                let (session, key) = makeIsolatedSession()
                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    let url = try #require(request.url)
                    func reply(_ json: String, status: Int = 200) -> (HTTPURLResponse, Data) {
                        (
                            HTTPURLResponse(
                                url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                headerFields: ["Content-Type": "application/json"])!, Data(json.utf8)
                        )
                    }
                    switch (url.host, url.path) {
                    case ("mcp.example.com", let path) where path.hasPrefix("/.well-known/oauth-protected-resource"):
                        return reply(
                            #"{"resource":"https://mcp.example.com/mcp","authorization_servers":["https://auth.example.com"]}"#
                        )
                    case ("auth.example.com", "/.well-known/oauth-authorization-server"):
                        wire.state.withLock { $0.asMetadataCalls += 1 }
                        return reply(
                            #"{"issuer":"https://auth.example.com","token_endpoint":"https://auth.example.com/token","registration_endpoint":"https://auth.example.com/register","token_endpoint_auth_methods_supported":["client_secret_basic"]}"#
                        )
                    case ("auth.example.com", "/register"):
                        let body = wire.state.withLock { s -> String in
                            s.registerCalls += 1
                            return s.registerResponse
                        }
                        return reply(body, status: 201)
                    case ("auth.example.com", "/token"):
                        return reply(#"{"access_token":"recovered-wire-token","token_type":"Bearer","expires_in":3600}"#)
                    default:
                        return (
                            HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!,
                            Data()
                        )
                    }
                }

                let urlValidator = OAuthURLPolicy()
                let authorizer = OAuthAuthorizer(
                    configuration: .clientCredentials(authentication: .dynamicRegistration),
                    tokenStorage: InMemoryOAuthTokenStorage(),
                    urlValidator: urlValidator,
                    discoveryClient: OAuthDiscoveryClient(
                        metadataDiscovery: DefaultOAuthMetadataDiscovery(), urlValidator: urlValidator),
                    tokenEndpointClient: OAuthTokenEndpointClient(urlValidator: urlValidator),
                    clientRegistrar: OAuthClientRegistrar(urlValidator: urlValidator),
                    authCodeFlow: AuthorizationCodeFlow(),
                    monotonicNow: { clock.now },
                    rejectedRegistrationCooldown: .seconds(60)
                )

                // First 401 POSTs /register and gets .rejectedClient.
                let firstError = await #expect(throws: OAuthAuthorizationError.self) {
                    _ = try await authorizer.handleChallenge(
                        HTTPAuthorizationChallenge(
                            statusCode: 401, headers: ["WWW-Authenticate": "Bearer"], endpoint: endpoint),
                        session: session)
                }
                #expect(firstError?.code == .registrationResponseInvalid)
                #expect(wire.state.withLock { $0.registerCalls } == 1)

                // Second 401 within cooldown skips /register.
                clock.advance(by: .seconds(30))
                let secondError = await #expect(throws: OAuthAuthorizationError.self) {
                    _ = try await authorizer.handleChallenge(
                        HTTPAuthorizationChallenge(
                            statusCode: 401, headers: ["WWW-Authenticate": "Bearer"], endpoint: endpoint),
                        session: session)
                }
                #expect(secondError?.code == .registrationResponseInvalid)
                #expect(wire.state.withLock { $0.registerCalls } == 1)
                #expect(wire.state.withLock { $0.asMetadataCalls } == 1)

                // After cooldown, AS metadata is refetched and /register retries and recovers.
                clock.advance(by: .seconds(31))
                wire.state.withLock {
                    $0.registerResponse =
                        #"{"client_id":"ok-id","client_secret":"ok-secret","token_endpoint_auth_method":"client_secret_basic","client_secret_expires_at":0}"#
                }
                let result = try await authorizer.handleChallenge(
                    HTTPAuthorizationChallenge(
                        statusCode: 401, headers: ["WWW-Authenticate": "Bearer"], endpoint: endpoint),
                    session: session)
                #expect(result == .retry)
                #expect(wire.state.withLock { $0.asMetadataCalls } == 2)
                #expect(wire.state.withLock { $0.registerCalls } == 2)
            }

            // Case 2: 201 with empty client_id is NOT cached and retries immediately on next 401.
            do {
                let wire = WireState()
                wire.state.withLock { $0.registerResponse = #"{"client_id":"","token_endpoint_auth_method":"none"}"# }
                let (session, key) = makeIsolatedSession()
                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    let url = try #require(request.url)
                    func reply(_ json: String, status: Int = 200) -> (HTTPURLResponse, Data) {
                        (
                            HTTPURLResponse(
                                url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                headerFields: ["Content-Type": "application/json"])!, Data(json.utf8)
                        )
                    }
                    switch (url.host, url.path) {
                    case ("mcp.example.com", let path) where path.hasPrefix("/.well-known/oauth-protected-resource"):
                        return reply(
                            #"{"resource":"https://mcp.example.com/mcp","authorization_servers":["https://auth.example.com"]}"#
                        )
                    case ("auth.example.com", "/.well-known/oauth-authorization-server"):
                        return reply(
                            #"{"issuer":"https://auth.example.com","token_endpoint":"https://auth.example.com/token","registration_endpoint":"https://auth.example.com/register","token_endpoint_auth_methods_supported":["client_secret_basic"]}"#
                        )
                    case ("auth.example.com", "/register"):
                        let body = wire.state.withLock { s -> String in
                            s.registerCalls += 1
                            return s.registerResponse
                        }
                        return reply(body, status: 201)
                    case ("auth.example.com", "/token"):
                        return reply(#"{"access_token":"retry-empty-id-token","token_type":"Bearer","expires_in":3600}"#)
                    default:
                        return (
                            HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!,
                            Data()
                        )
                    }
                }

                let authorizer = OAuthAuthorizer(
                    configuration: .clientCredentials(authentication: .dynamicRegistration))
                let firstError = await #expect(throws: OAuthAuthorizationError.self) {
                    _ = try await authorizer.handleChallenge(
                        HTTPAuthorizationChallenge(
                            statusCode: 401, headers: ["WWW-Authenticate": "Bearer"], endpoint: endpoint),
                        session: session)
                }
                #expect(firstError?.code == .registrationResponseInvalid)
                #expect(firstError?.detail == "empty client_id")
                #expect(wire.state.withLock { $0.registerCalls } == 1)

                wire.state.withLock {
                    $0.registerResponse =
                        #"{"client_id":"ok-id","client_secret":"ok-secret","token_endpoint_auth_method":"client_secret_basic","client_secret_expires_at":0}"#
                }
                let result = try await authorizer.handleChallenge(
                    HTTPAuthorizationChallenge(
                        statusCode: 401, headers: ["WWW-Authenticate": "Bearer"], endpoint: endpoint),
                    session: session)
                #expect(result == .retry)
                #expect(wire.state.withLock { $0.registerCalls } == 2)
            }
        }
    }
#endif
#endif
