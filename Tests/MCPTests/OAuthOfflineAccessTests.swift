@preconcurrency import Foundation
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// SEP-2207: `offline_access` in the authorization code grant.
@Suite("OAuthAuthorizer offline_access (SEP-2207)")
struct OAuthOfflineAccessTests {
    let endpoint = URL(string: "https://mcp.example.com/mcp")!
    let challenge = ["WWW-Authenticate": #"Bearer scope="files:read""#]

    /// Records the authorization URL and returns a code for the same `state`.
    actor CapturingDelegate: OAuthAuthorizationDelegate {
        var capturedURL: URL?
        func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
            capturedURL = url
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let state = components?.queryItems?.first(where: { $0.name == "state" })?.value ?? ""
            return try #require(URL(string: "\(redirectURI.absoluteString)?code=the-code&state=\(state)"))
        }
    }

    static func metadata(scopesSupported: [String]?) -> OAuthAuthorizationServerMetadata {
        var metadata = OAuthAuthorizationServerMetadata(
            issuer: URL(string: "https://auth.example.com"),
            authorizationEndpoint: URL(string: "https://auth.example.com/authorize"),
            tokenEndpoint: URL(string: "https://auth.example.com/token"),
            registrationEndpoint: nil,
            codeChallengeMethodsSupported: ["S256"],
            tokenEndpointAuthMethodsSupported: nil,
            clientIDMetadataDocumentSupported: nil)
        metadata.scopesSupported = scopesSupported
        return metadata
    }

    /// Runs the authorization code grant once and returns the `scope` of the
    /// authorization URL and of the token request.
    func run(
        requestsOfflineAccess: Bool,
        scopesSupported: [String]?,
        headers: [String: String]? = nil
    ) async throws -> (authorization: String?, token: String?) {
        let delegate = CapturingDelegate()
        let tokenClient = MockTokenClient()
        let discovery = MockDiscoveryClient()
        discovery.authorizationServerMetadataResult.metadata = Self.metadata(scopesSupported: scopesSupported)
        var config = OAuthConfiguration.authorizationCode(
            authentication: .publicClient(clientID: "my-client"),
            redirectURI: try #require(URL(string: "https://app.example.com/callback")),
            delegate: delegate)
        config.requestsOfflineAccess = requestsOfflineAccess
        let authorizer = OAuthAuthorizer(
            configuration: config,
            urlValidator: OAuthURLPolicy(),
            discoveryClient: discovery,
            tokenEndpointClient: tokenClient,
            clientRegistrar: MockClientRegistrar(),
            authCodeFlow: AuthorizationCodeFlow())

        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: headers ?? challenge, endpoint: endpoint, operationKey: nil,
                session: .shared))
        let url = try #require(await delegate.capturedURL)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return (items.first(where: { $0.name == "scope" })?.value, tokenClient.capturedParameters?["scope"])
    }

    static func scopes(_ value: String?) -> Set<String>? {
        value.map { Set($0.split(separator: " ").map(String.init)) }
    }

    @Test("Adds offline_access to the authorization and token requests when enabled and supported")
    func addsWhenEnabledAndSupported() async throws {
        let scope = try await run(requestsOfflineAccess: true, scopesSupported: ["files:read", "offline_access"])
        #expect(Self.scopes(scope.authorization) == ["files:read", "offline_access"])
        #expect(Self.scopes(scope.token) == ["files:read", "offline_access"])
    }

    @Test("Leaves scopes unchanged when the option is off (the default)")
    func defaultIsOff() async throws {
        #expect(OAuthConfiguration(grantType: .authorizationCode, authentication: .publicClient(clientID: "c"))
            .requestsOfflineAccess == false)
        let scope = try await run(requestsOfflineAccess: false, scopesSupported: ["files:read", "offline_access"])
        #expect(Self.scopes(scope.authorization) == ["files:read"])
        #expect(Self.scopes(scope.token) == ["files:read"])
    }

    @Test("Leaves scopes unchanged when the authorization server does not list offline_access")
    func notAddedWhenUnsupported() async throws {
        let listed = try await run(requestsOfflineAccess: true, scopesSupported: ["files:read"])
        #expect(Self.scopes(listed.authorization) == ["files:read"])
        let absent = try await run(requestsOfflineAccess: true, scopesSupported: nil)
        #expect(Self.scopes(absent.authorization) == ["files:read"])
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

    @Test("Authorization server metadata decodes scopes_supported")
    func decodesScopesSupported() throws {
        let json = Data(
            #"{"issuer":"https://auth.example.com","scopes_supported":["openid","offline_access"]}"#.utf8)
        let metadata = try JSONDecoder().decode(OAuthAuthorizationServerMetadata.self, from: json)
        #expect(metadata.scopesSupported == ["openid", "offline_access"])
    }

    @Test("addingOfflineAccess keeps nil and empty scope sets")
    func helperKeepsNilAndEmpty() {
        let metadata = Self.metadata(scopesSupported: ["offline_access"])
        #expect(OAuthAuthorizer.addingOfflineAccess(to: nil, if: true, asMetadata: metadata) == nil)
        #expect(OAuthAuthorizer.addingOfflineAccess(to: [], if: true, asMetadata: metadata) == [])
        #expect(
            OAuthAuthorizer.addingOfflineAccess(to: ["a"], if: true, asMetadata: metadata) == ["a", "offline_access"])
        #expect(OAuthAuthorizer.addingOfflineAccess(to: ["a"], if: false, asMetadata: metadata) == ["a"])
    }
}
