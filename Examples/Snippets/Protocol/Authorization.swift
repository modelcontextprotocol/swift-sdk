import Foundation
import MCP

// Snippets for docs/protocol.md, sections "Authorization" and "Security".

/// A machine-to-machine client.
func clientCredentialsTransport(endpoint: URL, secret: String) -> HTTPClientTransport {
    // snippet: auth-client-credentials
    let configuration = OAuthConfiguration.clientCredentials(
        authentication: .clientSecretBasic(clientID: "reporting-service", clientSecret: secret))
    let authorizer = OAuthAuthorizer(configuration: configuration)
    let transport = HTTPClientTransport(endpoint: endpoint, authorizer: authorizer)
    // endsnippet
    return transport
}

// snippet: auth-delegate
/// Opens the authorization URL and returns the redirect URL.
struct BrowserAuthorization: OAuthAuthorizationDelegate {
    let open: @Sendable (URL) async throws -> URL

    func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
        // Listen for a callback at `redirectURI`, open `url`, and return the
        // redirect URL carrying `code`, `state` and (RFC 9207) `iss` unchanged.
        try await open(url)
    }
}
// endsnippet

/// An interactive client that identifies itself with a Client ID Metadata Document.
func authorizationCodeTransport(
    endpoint: URL, open: @escaping @Sendable (URL) async throws -> URL
) -> HTTPClientTransport {
    // snippet: auth-authorization-code
    var configuration = OAuthConfiguration.authorizationCode(
        // Use `.clientIDMetadataDocument(_:)` for a Client ID Metadata Document
        // (falls back to dynamic registration if unsupported),
        // `.publicClient(clientID:)` for a pre-registered public client, or
        // `.dynamicRegistration`.
        authentication: .clientIDMetadataDocument(URL(string: "https://app.example.com/oauth/client.json")!),
        redirectURI: URL(string: "http://127.0.0.1:8765/callback")!,
        delegate: BrowserAuthorization(open: open))
    configuration.clientName = "Example App"
    configuration.applicationType = .native  // nil infers it from the redirect URI
    let transport = HTTPClientTransport(
        endpoint: endpoint, authorizer: OAuthAuthorizer(configuration: configuration))
    // endsnippet
    return transport
}

/// An interactive client with sender-constrained tokens (RFC 9449, SEP-1932).
func dpopConfiguration(open: @escaping @Sendable (URL) async throws -> URL) -> OAuthConfiguration {
    // snippet: auth-dpop
    var configuration = OAuthConfiguration.authorizationCode(
        authentication: .dynamicRegistration,
        redirectURI: URL(string: "http://127.0.0.1:8765/callback")!,
        delegate: BrowserAuthorization(open: open))
    // A new P-256 key. Tokens are bound to it: to keep stored tokens
    // usable after a relaunch, persist the key with them and pass the
    // restored key to `DPoP(privateKey:)`, or use `DPoP(key:)` with a
    // `SecureEnclave.P256.Signing.PrivateKey`.
    configuration.dpop = .ephemeral()
    // endsnippet
    return configuration
}

/// A client in an enterprise that manages access to MCP servers (SEP-990).
func enterpriseConfiguration(signIn: @escaping @Sendable () async throws -> String) -> OAuthConfiguration {
    // snippet: auth-enterprise
    let configuration = OAuthConfiguration.enterpriseManaged(
        // The client's credentials at the MCP authorization server.
        authentication: .clientSecretBasic(clientID: "chat-app", clientSecret: "app-secret"),
        // Pinned: the MCP server cannot send the identity assertion elsewhere.
        authorizationServer: URL(string: "https://auth.example.com")!,
        identityProvider: OAuthConfiguration.EnterpriseIdentityProvider(
            endpoint: .issuer(URL(string: "https://login.example.com")!),
            authentication: .clientSecretPost(clientID: "chat-app-idp", clientSecret: "idp-secret")),
        // The user's ID token, from the app's sign-in at the identity provider.
        idTokenProvider: { _ in try await signIn() })
    // endsnippet
    return configuration
}

/// A workload that authenticates with its platform identity (SEP-1933).
func workloadConfiguration(readToken: @escaping @Sendable () throws -> String) -> OAuthConfiguration {
    // snippet: auth-workload-identity
    var configuration = OAuthConfiguration.jwtBearer(
        assertionProvider: { context, _ in
            // A JWT for `context.audience`, issued by the workload's platform,
            // for example read from a projected service account token file.
            try readToken()
        })
    // Pinned: the workload's JWT goes only to this authorization server.
    configuration.endpointOverrides = OAuthConfiguration.EndpointOverrides(
        authorizationServer: URL(string: "https://auth.example.com")!)
    // endsnippet
    return configuration
}

// snippet: auth-token-storage
/// Illustrates resource-keyed storage in memory. To keep tokens across launches,
/// replace the dictionary with your platform's secure credential store.
actor PersistentTokenStorage: OAuthTokenStorage {
    private var stored: [URL: Data] = [:]

    func save(_ token: OAuthAccessToken, for resource: URL) throws {
        stored[resource] = try JSONEncoder().encode(token)
    }

    func load(for resource: URL) throws -> OAuthAccessToken? {
        try stored[resource].map { try JSONDecoder().decode(OAuthAccessToken.self, from: $0) }
    }

    func clear(for resource: URL) {
        stored[resource] = nil
    }
}
// endsnippet

#if canImport(Security)
/// Builds an authorizer that can find its stored token on the first request.
// snippet: auth-keychain
func keychainAuthorizer(configuration: OAuthConfiguration) -> OAuthAuthorizer {
    var configuration = configuration
    let endpoints = configuration.endpointOverrides
    configuration.endpointOverrides = .init(
        protectedResourceMetadataURL: endpoints.protectedResourceMetadataURL,
        authorizationServer: endpoints.authorizationServer,
        tokenEndpoint: endpoints.tokenEndpoint,
        resource: URL(string: "https://mcp.example.com/mcp")!)
    return OAuthAuthorizer(
        configuration: configuration,
        tokenStorage: KeychainOAuthTokenStorage(service: "com.example.mcp"))
}
// endsnippet
#endif

/// An authorizer that uses the custom storage above.
func authorizerWithStorage(configuration: OAuthConfiguration) -> OAuthAuthorizer {
    // snippet: auth-authorizer-storage
    let authorizer = OAuthAuthorizer(
        configuration: configuration,
        tokenStorage: PersistentTokenStorage())
    // endsnippet
    return authorizer
}

/// Checks a token. A real server verifies a JWT signature or calls introspection.
func verifyToken(_ token: String) -> (subject: String, audience: [String], expiresAt: Date, scopes: Set<String>)? {
    guard token == "valid-token" else { return nil }
    return ("user-1", ["https://mcp.example.com/mcp"], Date().addingTimeInterval(3600), ["tools:read"])
}

/// Asks the authorization server about a token (RFC 7662 introspection). A stub that
/// suspends like the network call it stands for.
func introspectToken(_ token: String) async -> (subject: String, audience: [String], expiresAt: Date, scopes: Set<String>)? {
    await Task.yield()
    return verifyToken(token)
}

/// The validators of a protected stateful transport.
func protectedValidators() -> [any HTTPRequestValidator] {
    // snippet: auth-server-pipeline
    let resource = URL(string: "https://mcp.example.com/mcp")!
    let metadataURL = URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource")!

    let metadata = ProtectedResourceMetadataResponder(
        metadata: OAuthProtectedResourceMetadata(
            resource: resource.absoluteString,
            authorizationServers: ["https://auth.example.com"],
            scopesSupported: ["tools:read", "tools:write"]))

    let bearer = BearerTokenValidator(
        resourceMetadataURL: metadataURL,
        resourceIdentifier: resource,
        tokenVerifier: { token, request, context in
            // The closure may suspend; the transport serves other requests meanwhile.
            guard let claims = await introspectToken(token) else {
                return .invalidToken(errorDescription: "Unknown token")
            }
            guard claims.scopes.contains("tools:read") else {
                return .insufficientScope(requiredScopes: ["tools:read"])
            }
            // The validator rejects expired tokens and tokens for another audience.
            return .valid(BearerTokenInfo(
                audience: claims.audience, scopes: claims.scopes, expiresAt: claims.expiresAt))
        })

    let validators: [any HTTPRequestValidator] = [
        metadata,  // before the bearer check: discovery is unauthenticated
        bearer,
        OriginValidator(allowedHosts: ["mcp.example.com"], allowedOrigins: ["https://app.example.com"]),
        AcceptHeaderValidator(mode: .requiresEventStream),
        ContentTypeValidator(),
        ProtocolVersionValidator(),
        SessionValidator(),
    ]
    // endsnippet
    return validators
}

/// A protected stateful transport.
func protectedTransport() -> StatefulHTTPServerTransport {
    // snippet: auth-server-transport
    let transport = StatefulHTTPServerTransport(validators: protectedValidators())
    // endsnippet
    return transport
}

/// Reads the bearer token in a handler, to act on behalf of the user.
func registerUserAwareTool(on server: Server) async {
    // snippet: security-session-binding
    await server.setHandler(for: CallTool.self) { _, context in
        // The pipeline has already validated the token for this request.
        guard let authorization = context.httpRequest?.value(forHeader: "Authorization"),
            let claims = verifyToken(String(authorization.dropFirst("Bearer ".count)))
        else {
            throw MCPError.invalidRequest("Unauthenticated")
        }
        // Use claims.subject to scope data access. Never forward the token itself.
        return .text("Hello, \(claims.subject)")
    }
    // endsnippet
}

/// A server whose sealed `requestState` survives restarts and multiple instances.
func serverWithSharedRequestStateKey(key: Data) throws -> Server {
    // snippet: security-request-state
    let server = Server(
        name: "example",
        version: "1.0.0",
        requestStateProtection: try RequestStateProtection(
            keys: [key],  // at least 32 random bytes, shared by every instance
            principal: PrincipalResolver { context in  // bind state to the authenticated user
                context.httpRequest?.value(forHeader: "Authorization")
                    .flatMap { verifyToken(String($0.dropFirst("Bearer ".count)))?.subject }
            }))
    // endsnippet
    return server
}

func authorizationLimitedConfiguration() -> OAuthConfiguration {
    // snippet: auth-authorization-limits
    var configuration = OAuthConfiguration.clientCredentials(
        authentication: .publicClient(clientID: "example-client"))
    configuration.authorizationLimits = .init(
        maximumAuthorizationAttempts: 4, maximumScopeUpgradeAttempts: 2)
    // endsnippet
    return configuration
}
