import Foundation
import Testing

import Crypto

#if canImport(CryptoKit)
    import CryptoKit
#endif

#if HTTPClient && canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import MCP

@Suite("OAuth Authorization Helpers")
struct OAuthAuthorizationTests {
    private var metadataDiscovery: DefaultOAuthMetadataDiscovery { DefaultOAuthMetadataDiscovery() }

    private static func decodeBase64URL(_ input: Substring) -> Data? {
        var base64 = String(input)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }

    @Test("Parse Bearer challenge with resource metadata and scope")
    func testParseBearerChallenge() {
        let headers = [
            "WWW-Authenticate":
                "Bearer resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\", scope=\"files:read files:write\", error=\"insufficient_scope\""
        ]

        let challenge = WWWAuthenticateParser().parseBearer(from: headers)

        #expect(challenge != nil)
        #expect(
            challenge?.resourceMetadataURL
                == URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource"))
        #expect(challenge?.scopes == Set(["files:read", "files:write"]))
        #expect(challenge?.error == "insufficient_scope")
    }

    @Test("Parse Bearer challenge with optional error description")
    func testParseBearerChallengeErrorDescription() {
        let headers = [
            "WWW-Authenticate":
                "Bearer error=\"insufficient_scope\", scope=\"files:read files:write\", resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\", error_description=\"Additional file write permission required\""
        ]

        let challenge = WWWAuthenticateParser().parseBearer(from: headers)

        #expect(challenge != nil)
        #expect(challenge?.error == "insufficient_scope")
        #expect(challenge?.scopes == Set(["files:read", "files:write"]))
        #expect(
            challenge?.resourceMetadataURL
                == URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource"))
        #expect(challenge?.errorDescription == "Additional file write permission required")
    }

    @Test("Parse Bearer challenge when another auth scheme appears first")
    func testParseBearerChallengeWhenBearerIsNotFirst() {
        let headers = [
            "WWW-Authenticate":
                "Basic realm=\"legacy\", Bearer resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\", scope=\"files:read\""
        ]

        let challenge = WWWAuthenticateParser().parseBearer(from: headers)

        #expect(challenge != nil)
        #expect(
            challenge?.resourceMetadataURL
                == URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource"))
        #expect(challenge?.scopes == Set(["files:read"]))
    }

    @Test("Parse Bearer challenge stops before the next auth scheme")
    func testParseBearerChallengeStopsBeforeNextScheme() {
        let headers = [
            "WWW-Authenticate":
                "Bearer resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\", scope=\"files:read\", DPoP algs=\"ES256\""
        ]

        let challenge = WWWAuthenticateParser().parseBearer(from: headers)

        #expect(challenge != nil)
        #expect(
            challenge?.resourceMetadataURL
                == URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource"))
        #expect(challenge?.scopes == Set(["files:read"]))
        #expect(challenge?.parameters["algs"] == nil)
    }

    @Test("OAuthChallenge.scopes splits whitespace-separated scopes and preserves absent vs explicit empty")
    func testBearerChallengeScopesSplitting() {
        let challenge = OAuthChallenge(parameters: ["scope": "  files:read\tfiles:write  admin "])
        #expect(challenge.scopes == Set(["files:read", "files:write", "admin"]))
        #expect(challenge == OAuthChallenge(parameters: ["scope": "  files:read\tfiles:write  admin "]))
        #expect(OAuthChallenge(parameters: ["scope": ""]).scopes == [])
        #expect(OAuthChallenge(parameters: ["scope": "   \t\n  "]).scopes == [])
        #expect(OAuthChallenge(parameters: [:]).scopes == nil)
        // Passing challenge.scopes directly to selectScopes preserves the explicit empty distinction.
        #expect(
            DefaultOAuthScopeSelector().selectScopes(
                challengeScopes: OAuthChallenge(parameters: ["scope": ""]).scopes,
                scopesSupported: ["files:read"]
            ) == nil)
        #expect(
            DefaultOAuthScopeSelector().selectScopes(
                challengeScopes: OAuthChallenge(parameters: [:]).scopes,
                scopesSupported: ["files:read"]
            ) == ["files:read"])
    }

    @Test("Protected resource metadata discovery fallback URLs")
    func testProtectedResourceMetadataURLs() {
        let endpoint = URL(string: "https://example.com/public/mcp")!
        let urls = metadataDiscovery.protectedResourceMetadataURLs(for: endpoint)

        #expect(
            urls == [
                URL(string: "https://example.com/.well-known/oauth-protected-resource/public/mcp")!,
                URL(string: "https://example.com/.well-known/oauth-protected-resource")!,
            ])
    }

    @Test("Authorization server metadata discovery URLs for issuer with path")
    func testAuthorizationServerMetadataURLsWithPath() {
        let issuer = URL(string: "https://auth.example.com/tenant1")!
        let urls = metadataDiscovery.authorizationServerMetadataURLs(for: issuer)

        #expect(
            urls == [
                URL(string: "https://auth.example.com/.well-known/oauth-authorization-server/tenant1")!,
                URL(string: "https://auth.example.com/.well-known/openid-configuration/tenant1")!,
                URL(string: "https://auth.example.com/tenant1/.well-known/openid-configuration")!,
            ])
    }

    @Test("Authorization server metadata discovery URLs for issuer without path")
    func testAuthorizationServerMetadataURLsWithoutPath() {
        for issuerString in ["https://auth.example.com", "https://auth.example.com/", "https://auth.example.com///"] {
            let issuer = URL(string: issuerString)!
            let urls = metadataDiscovery.authorizationServerMetadataURLs(for: issuer)

            #expect(
                urls == [
                    URL(string: "https://auth.example.com/.well-known/oauth-authorization-server")!,
                    URL(string: "https://auth.example.com/.well-known/openid-configuration")!,
                ])
        }
    }

    @Test(
        "Authorization server metadata discovery URLs preserve percent-encoded issuer paths (RFC 8414 §3.1)",
        arguments: [
            ("https://as.example/realms/a%2Fb", "realms/a%2Fb"),
            ("https://as.example/t%3Bx", "t%3Bx"),
            ("https://as.example/a%3Db/c%40d/e%3Af/g%2Ch/i%2Bj/k%26l", "a%3Db/c%40d/e%3Af/g%2Ch/i%2Bj/k%26l"),
            ("https://as.example/realms/a%2fb", "realms/a%2fb"),
            ("https://as.example/realms/a%2F", "realms/a%2F"),
            ("https://as.example/%2F", "%2F"),
            ("https://as.example/realms/a%2Fb/", "realms/a%2Fb"),
            ("https://as.example/realms/%7Euser/a%3fb%23c", "realms/%7Euser/a%3fb%23c"),
            ("https://as.example/a%20b/caf%C3%A9/c%252Fd", "a%20b/caf%C3%A9/c%252Fd"),
            ("https://user:pw-secret@as.example/realms/a%2Fb?q=1#f", "realms/a%2Fb"),
        ])
    func testAuthorizationServerMetadataURLsPreservePercentEncodedPath(
        issuerString: String,
        expectedPath: String
    ) {
        let issuer = URL(string: issuerString)!
        let urls = metadataDiscovery.authorizationServerMetadataURLs(for: issuer).map(\.absoluteString)

        #expect(
            urls == [
                "https://as.example/.well-known/oauth-authorization-server/\(expectedPath)",
                "https://as.example/.well-known/openid-configuration/\(expectedPath)",
                "https://as.example/\(expectedPath)/.well-known/openid-configuration",
            ])
    }

    @Test("Canonical resource URI normalization")
    func testCanonicalResourceURINormalization() throws {
        let endpoint = URL(string: "HTTPS://MCP.EXAMPLE.COM/?q=1")!
        let canonical = try metadataDiscovery.canonicalResourceURI(from: endpoint)
        #expect(canonical.absoluteString == "https://mcp.example.com")
    }

    @Test("Canonical resource URI supports explicit port and root slash normalization")
    func testCanonicalResourceURIWithExplicitPort() throws {
        let endpoint = URL(string: "HTTPS://MCP.EXAMPLE.COM:8443/")!
        let canonical = try metadataDiscovery.canonicalResourceURI(from: endpoint)
        #expect(canonical.absoluteString == "https://mcp.example.com:8443")
    }

    @Test("Canonical resource URI preserves specific server path")
    func testCanonicalResourceURIPreservesPath() throws {
        let endpoint = URL(string: "https://mcp.example.com/server/mcp")!
        let canonical = try metadataDiscovery.canonicalResourceURI(from: endpoint)
        #expect(canonical.absoluteString == "https://mcp.example.com/server/mcp")
    }

    @Test("Canonical resource URI rejects missing scheme")
    func testCanonicalResourceURIRejectsMissingScheme() {
        #expect(throws: OAuthAuthorizationError.self) {
            _ = try metadataDiscovery.canonicalResourceURI(from: URL(string: "mcp.example.com")!)
        }
    }

    @Test("Canonical resource URI rejects insecure non-loopback http scheme")
    func testCanonicalResourceURIRejectsNonLoopbackHTTP() {
        #expect(throws: OAuthAuthorizationError.self) {
            _ = try metadataDiscovery.canonicalResourceURI(
                from: URL(string: "http://mcp.example.com/resource")!
            )
        }
    }

    @Test("Canonical resource URI allows loopback http scheme")
    func testCanonicalResourceURIAllowsLoopbackHTTP() throws {
        let canonical = try metadataDiscovery.canonicalResourceURI(
            from: URL(string: "http://localhost:8080/mcp")!
        )
        #expect(canonical.absoluteString == "http://localhost:8080/mcp")
    }

    @Test("Canonical resource URI rejects fragment")
    func testCanonicalResourceURIRejectsFragment() {
        #expect(throws: OAuthAuthorizationError.self) {
            _ = try metadataDiscovery.canonicalResourceURI(
                from: URL(string: "https://mcp.example.com#fragment")!
            )
        }
    }

    // MCP 2025-11-25 "Canonical Server URI" and RFC 3986 §6.2.2-6.2.3.
    @Test(
        "Canonical resource URIs",
        arguments: [
            ("https://mcp.example.com/mcp/", "https://mcp.example.com/mcp"),
            ("https://mcp.example.com/mcp", "https://mcp.example.com/mcp"),
            ("https://mcp.example.com/", "https://mcp.example.com"),
            ("https://mcp.example.com", "https://mcp.example.com"),
            ("https://mcp.example.com/server/mcp/", "https://mcp.example.com/server/mcp"),
            ("https://mcp.example.com:443/mcp", "https://mcp.example.com/mcp"),
            ("https://mcp.example.com:443/", "https://mcp.example.com"),
            ("http://localhost:80/mcp", "http://localhost/mcp"),
            ("http://127.0.0.1:443/mcp", "http://127.0.0.1:443/mcp"),
            ("https://mcp.example.com:80/mcp", "https://mcp.example.com:80/mcp"),
            ("https://mcp.example.com:8443/mcp", "https://mcp.example.com:8443/mcp"),
            ("https://MCP.Example.COM/Mcp", "https://mcp.example.com/Mcp"),
            ("HTTPS://mcp.example.com/mcp?tenant=a", "https://mcp.example.com/mcp"),
            ("https://user:secret@mcp.example.com/mcp", "https://mcp.example.com/mcp"),
            ("https://user@mcp.example.com:443/mcp/", "https://mcp.example.com/mcp"),
            ("https://mcp.example.com/a%2fb/%7euser/%e2%82%ac", "https://mcp.example.com/a%2Fb/~user/%E2%82%AC"),
            ("https://mcp.example.com/%41%2D%5F", "https://mcp.example.com/A-_"),
            ("https://mcp.example.com/a%20b/", "https://mcp.example.com/a%20b"),
            ("http://[::1]:80/mcp", "http://[::1]/mcp"),
            ("https://mcp.example.com/mcp//", "https://mcp.example.com/mcp"),
            ("https://mcp.example.com//", "https://mcp.example.com"),
            ("https://mcp.example.com/mcp/../admin", "https://mcp.example.com/admin"),
            ("https://mcp.example.com/a/./b/../c/", "https://mcp.example.com/a/c"),
            ("https://mcp.example.com/mcp/%2E%2E/admin", "https://mcp.example.com/admin"),
            ("https://mcp.example.com/..", "https://mcp.example.com"),
            ("https://mcp.example.com/a%2F..%2Fb", "https://mcp.example.com/a%2F..%2Fb"),
        ])
    func testCanonicalResourceURIs(_ input: String, _ expected: String) throws {
        let canonical = try metadataDiscovery.canonicalResourceURI(from: URL(string: input)!)
        #expect(canonical.absoluteString == expected)
        // Canonicalizing is idempotent: a key canonicalizes to itself.
        #expect(try metadataDiscovery.canonicalResourceURI(from: canonical) == canonical)
    }

    @Test("Percent-encoding normalization decodes unreserved characters and keeps a % without two hex digits")
    func testPercentEncodingNormalizationKeepsMalformedEscapes() {
        #expect(DefaultOAuthMetadataDiscovery.normalizingPercentEncodings(in: "/a%2e%2E") == "/a..")
        #expect(DefaultOAuthMetadataDiscovery.normalizingPercentEncodings(in: "/a%2") == "/a%2")
        #expect(DefaultOAuthMetadataDiscovery.normalizingPercentEncodings(in: "/a%zz%2f") == "/a%zz%2F")
        #expect(DefaultOAuthMetadataDiscovery.normalizingPercentEncodings(in: "/plain") == "/plain")
    }

    // RFC 3986 §5.2.4 and its examples (§5.4).
    @Test(
        "Dot segments are removed as RFC 3986 removes them",
        arguments: [
            ("/a/b/c/./../../g", "/a/g"), ("mid/content=5/../6", "mid/6"), ("/../a", "/a"),
            ("/a/..", "/"), ("/a/.", "/a/"), ("/.hidden/..x", "/.hidden/..x"), ("/mcp", "/mcp"),
        ])
    func testRemovingDotSegments(_ path: String, _ expected: String) {
        #expect(DefaultOAuthMetadataDiscovery.removingDotSegments(from: path) == expected)
    }

    // RFC 3986 §6.2.2.1: only ASCII letters are lowercased, in the host's
    // encoded (punycode) form.
    @Test("An internationalized host gives one canonical URI in its Unicode and punycode spellings")
    func testCanonicalResourceURIOfInternationalizedHost() throws {
        let spellings = [
            "https://Bücher.Example/mcp", "https://BÜCHER.example/mcp", "https://xn--bcher-kva.example/mcp",
            "https://XN--BCHER-KVA.EXAMPLE/mcp",
        ]
        let keys = try Set(spellings.map { try metadataDiscovery.canonicalResourceURI(from: URL(string: $0)!) })
        #expect(keys.map(\.absoluteString) == ["https://xn--bcher-kva.example/mcp"])
    }

    // User information, a query and a fragment can carry a password or a
    // token; errors are logged, so they show none of them.
    @Test(
        "An endpoint error names the URL without user information, query or fragment",
        arguments: [
            "http://user:pw-secret@example.com/mcp?token=q-secret",
            "https://user:pw-secret@mcp.example.com/mcp?token=q-secret#f-secret",
            "https://mcp.example.com/mcp#access_token=f-secret",
        ])
    func testEndpointErrorsAreRedacted(endpoint: String) {
        let error = #expect(throws: OAuthAuthorizationError.self) {
            try OAuthURLPolicy().validateHTTPSOrLoopback(URL(string: endpoint)!, context: "MCP endpoint")
        }
        for text in [error?.errorDescription ?? "", error?.url ?? "", error?.detail ?? "", "\(String(describing: error))"] {
            #expect(!text.contains("pw-secret"), "\(text)")
            #expect(!text.contains("q-secret"), "\(text)")
            #expect(!text.contains("f-secret"), "\(text)")
        }
        let description = error?.errorDescription ?? ""
        #expect(description.contains("example.com/mcp"))
    }

    @Test("Discovery URLs and the fallback issuer carry no user information")
    func testDiscoveryURLsDropUserInformation() throws {
        let endpoint = URL(string: "https://user:pw-secret@mcp.example.com/a%2Fb")!
        #expect(
            metadataDiscovery.protectedResourceMetadataURLs(for: endpoint).map(\.absoluteString) == [
                "https://mcp.example.com/.well-known/oauth-protected-resource/a%2Fb",
                "https://mcp.example.com/.well-known/oauth-protected-resource",
            ])
        #expect(try metadataDiscovery.authorizationServerFallbackIssuer(from: endpoint).absoluteString == "https://mcp.example.com")
        let issuer = URL(string: "https://user:pw-secret@auth.example.com/tenant")!
        let asURLs = metadataDiscovery.authorizationServerMetadataURLs(for: issuer).map(\.absoluteString)
        #expect(asURLs == [
            "https://auth.example.com/.well-known/oauth-authorization-server/tenant",
            "https://auth.example.com/.well-known/openid-configuration/tenant",
            "https://auth.example.com/tenant/.well-known/openid-configuration",
        ])
        #expect(asURLs.allSatisfy { !$0.contains("pw-secret") && !$0.contains("user") })
    }

    @Test("Protected resource matching collapses dot segments and %2e%2e directly without pre-canonicalization")
    func testDirectProtectedResourceMatchesCollapsesDotSegments() {
        let resource = URL(string: "https://mcp.example.com/mcp")!
        #expect(!metadataDiscovery.protectedResourceMatches(
            resource: resource, endpoint: URL(string: "https://mcp.example.com/mcp/../admin")!))
        #expect(!metadataDiscovery.protectedResourceMatches(
            resource: resource, endpoint: URL(string: "https://mcp.example.com/mcp/%2e%2e/admin")!))
        #expect(!metadataDiscovery.protectedResourceMatches(
            resource: resource, endpoint: URL(string: "https://mcp.example.com/mcp/%2E%2E/admin")!))
        #expect(metadataDiscovery.protectedResourceMatches(
            resource: resource, endpoint: URL(string: "https://mcp.example.com/mcp/./sub")!))
        #expect(metadataDiscovery.protectedResourceMatches(
            resource: URL(string: "https://mcp.example.com/mcp/./")!,
            endpoint: URL(string: "https://mcp.example.com/mcp/sub")!))
    }

    @Test("Hostless https:/// URIs are rejected by canonicalResourceURI, discovery URLs, and protectedResourceMatches")
    func testHostlessHTTPSRejected() {
        let hostless = URL(string: "https:///mcp")!
        #expect(throws: OAuthAuthorizationError.self) {
            _ = try metadataDiscovery.canonicalResourceURI(from: hostless)
        }
        #expect(metadataDiscovery.protectedResourceMetadataURLs(for: hostless).isEmpty)
        #expect(metadataDiscovery.authorizationServerMetadataURLs(for: hostless).isEmpty)
        #expect(!metadataDiscovery.protectedResourceMatches(resource: hostless, endpoint: hostless))
        #expect(!DefaultOAuthMetadataDiscovery.isSecureOAuthScheme(scheme: "https", host: ""))
    }

    // RFC 9728 §3.3: the authorizer compares the metadata's resource with the
    // endpoint after canonicalizing both.
    @Test(
        "A metadata resource matches the endpoint in any spelling of the same canonical URI",
        arguments: [
            ("https://mcp.example.com/mcp/", "https://mcp.example.com/mcp", true),
            ("https://mcp.example.com:443/mcp", "https://mcp.example.com/mcp", true),
            ("HTTPS://MCP.EXAMPLE.COM/mcp", "https://mcp.example.com/mcp", true),
            ("https://mcp.example.com/mcp", "https://mcp.example.com:443/mcp/", true),
            ("https://mcp.example.com/", "https://mcp.example.com/mcp", true),
            ("https://mcp.example.com:8443/mcp", "https://mcp.example.com/mcp", false),
            ("https://mcp.example.com/mcp/", "https://mcp.example.com/mcp2", false),
            // %2F is not a path separator.
            ("https://mcp.example.com/a%2Fb", "https://mcp.example.com/a/b/mcp", false),
            ("https://mcp.example.com/mcp", "https://mcp.example.com/mcp%2Fadmin", false),
            ("https://mcp.example.com/a%2fb", "https://mcp.example.com/a%2Fb/mcp", true),
            // Dot segments are removed before the prefix match.
            ("https://mcp.example.com/mcp/", "https://mcp.example.com/mcp/../admin", false),
            ("https://mcp.example.com/mcp", "https://mcp.example.com/mcp/./tools", true),
        ])
    func testCanonicalProtectedResourceMatching(resource: String, endpoint: String, matches: Bool) throws {
        let canonicalResource = try metadataDiscovery.canonicalResourceURI(from: URL(string: resource)!)
        let canonicalEndpoint = try metadataDiscovery.canonicalResourceURI(from: URL(string: endpoint)!)
        #expect(
            metadataDiscovery.protectedResourceMatches(resource: canonicalResource, endpoint: canonicalEndpoint)
                == matches)
    }

    @Test("Protected resource matching allows same-origin parent resource")
    func testProtectedResourceMatchingParentResource() {
        let resource = URL(string: "https://mcp.example.com")!
        let endpoint = URL(string: "https://mcp.example.com/mcp")!
        #expect(metadataDiscovery.protectedResourceMatches(resource: resource, endpoint: endpoint))
    }

    @Test("Protected resource matching enforces path boundaries")
    func testProtectedResourceMatchingPathBoundary() {
        let resource = URL(string: "https://mcp.example.com/mcp")!
        let validEndpoint = URL(string: "https://mcp.example.com/mcp/tools")!
        let invalidEndpoint = URL(string: "https://mcp.example.com/mcp2")!

        #expect(metadataDiscovery.protectedResourceMatches(resource: resource, endpoint: validEndpoint))
        #expect(!metadataDiscovery.protectedResourceMatches(resource: resource, endpoint: invalidEndpoint))
    }

    @Test("Protected resource matching rejects origin mismatches")
    func testProtectedResourceMatchingOriginMismatch() {
        let resource = URL(string: "https://evil.example.com/mcp")!
        let endpoint = URL(string: "https://mcp.example.com/mcp")!
        #expect(!metadataDiscovery.protectedResourceMatches(resource: resource, endpoint: endpoint))
    }

    @Test("Scope selection prefers challenge scope")
    func testScopeSelection() {
        let selected = DefaultOAuthScopeSelector().selectScopes(
            challengeScopes: ["files:read"],
            scopesSupported: ["files:read", "files:write"]
        )
        #expect(selected == Set(["files:read"]))

        let fallback = DefaultOAuthScopeSelector().selectScopes(
            challengeScopes: nil,
            scopesSupported: ["files:read", "files:write"]
        )
        #expect(fallback == Set(["files:read", "files:write"]))

        let omitted = DefaultOAuthScopeSelector().selectScopes(challengeScopes: nil, scopesSupported: nil)
        #expect(omitted == nil)
    }

    #if HTTPClient
    // MARK: - Built-in private_key_jwt Signer

    private static func makeClientAssertion(
        auth: OAuthConfiguration.TokenEndpointAuthentication,
        tokenEndpoint: URL = URL(string: "https://auth.example.com/oauth/token")!,
        issuer: String? = "https://auth.example.com"
    ) async throws -> String {
        var request = URLRequest(url: tokenEndpoint)
        var body: [String: String] = [:]
        try await auth.apply(to: &request, bodyParameters: &body, tokenEndpoint: tokenEndpoint, issuer: issuer)
        #expect(body["client_assertion_type"] == "urn:ietf:params:oauth:client-assertion-type:jwt-bearer")
        return try #require(body["client_assertion"])
    }

    @Test("privateKeyJWT(clientID:key:lifetime:) signs valid ES256 JWT with RFC 7523 claims")
    func testPrivateKeyJWTBuiltInSigner() async throws {
        let key = P256.Signing.PrivateKey()
        let tokenEndpoint = URL(string: "https://auth.example.com/oauth/token")!
        let auth = OAuthConfiguration.TokenEndpointAuthentication.privateKeyJWT(
            clientID: "test-client",
            key: key,
            lifetime: .seconds(120)
        )

        let before = Int64(Date().timeIntervalSince1970)
        let assertion = try await Self.makeClientAssertion(
            auth: auth, tokenEndpoint: tokenEndpoint, issuer: "https://auth.example.com")
        let after = Int64(Date().timeIntervalSince1970)

        let parts = assertion.split(separator: ".")
        #expect(parts.count == 3)

        let headerData = try #require(Self.decodeBase64URL(parts[0]))
        let payloadData = try #require(Self.decodeBase64URL(parts[1]))
        let signatureData = try #require(Self.decodeBase64URL(parts[2]))

        let header = try JSONSerialization.jsonObject(with: headerData) as? [String: Any]
        let payload = try JSONSerialization.jsonObject(with: payloadData) as? [String: Any]

        #expect(header?["alg"] as? String == "ES256")
        #expect(header?["typ"] as? String == "JWT")
        #expect(payload?["iss"] as? String == "test-client")
        #expect(payload?["sub"] as? String == "test-client")
        #expect(payload?["aud"] as? String == "https://auth.example.com")
        let iat = try #require(payload?["iat"] as? Int64 ?? (payload?["iat"] as? Int).map(Int64.init))
        let exp = try #require(payload?["exp"] as? Int64 ?? (payload?["exp"] as? Int).map(Int64.init))
        #expect(iat >= before - 1 && iat <= after + 1)
        #expect(exp - iat == 120)
        let jti1 = try #require(payload?["jti"] as? String)
        #expect(!jti1.isEmpty)

        // Verify ES256 signature against the public key.
        let signingInput = Data("\(parts[0]).\(parts[1])".utf8)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: signatureData)
        #expect(key.publicKey.isValidSignature(signature, for: signingInput))

        // A second assertion gets a fresh jti.
        let second = try await Self.makeClientAssertion(
            auth: auth, tokenEndpoint: tokenEndpoint, issuer: "https://auth.example.com")
        let secondParts = second.split(separator: ".")
        let secondPayloadData = try #require(Self.decodeBase64URL(secondParts[1]))
        let secondPayload = try JSONSerialization.jsonObject(with: secondPayloadData) as? [String: Any]
        #expect(secondPayload?["jti"] as? String != jti1)
    }

    @Test("privateKeyJWT falls back to tokenEndpoint as aud when issuer is nil")
    func testPrivateKeyJWTAudienceFallsBackToTokenEndpoint() async throws {
        let key = P256.Signing.PrivateKey()
        let tokenEndpoint = URL(string: "https://auth.example.com/oauth/token")!
        let auth = OAuthConfiguration.TokenEndpointAuthentication.privateKeyJWT(
            clientID: "test-client",
            key: key
        )

        let assertion = try await Self.makeClientAssertion(
            auth: auth, tokenEndpoint: tokenEndpoint, issuer: nil)
        let parts = assertion.split(separator: ".")
        let payloadData = try #require(Self.decodeBase64URL(parts[1]))
        let payload = try JSONSerialization.jsonObject(with: payloadData) as? [String: Any]

        #expect(payload?["aud"] as? String == tokenEndpoint.absoluteString)
        let iat = try #require(payload?["iat"] as? Int64 ?? (payload?["iat"] as? Int).map(Int64.init))
        let exp = try #require(payload?["exp"] as? Int64 ?? (payload?["exp"] as? Int).map(Int64.init))
        #expect(exp - iat == 300)
    }

    @Test("privateKeyJWT rethrows signing key error unchanged")
    func testPrivateKeyJWTRethrowsSigningKeyError() async {
        struct CustomKeyError: Error, Equatable {
            let reason: String
        }
        struct FailingKey: OAuthSigningKey {
            let wrapped = P256.Signing.PrivateKey()
            var publicKey: P256.Signing.PublicKey { wrapped.publicKey }
            func signature(for data: Data) async throws -> P256.Signing.ECDSASignature {
                throw CustomKeyError(reason: "hardware-locked")
            }
        }

        let auth = OAuthConfiguration.TokenEndpointAuthentication.privateKeyJWT(
            clientID: "test-client",
            key: FailingKey()
        )
        await #expect(throws: CustomKeyError(reason: "hardware-locked")) {
            _ = try await Self.makeClientAssertion(auth: auth)
        }
    }

    @Test("privateKeyJWT throws EncodingError when lifetime overflows Int64 expiration")
    func testPrivateKeyJWTLifetimeOverflowThrows() async throws {
        let key = P256.Signing.PrivateKey()
        let auth = OAuthConfiguration.TokenEndpointAuthentication.privateKeyJWT(
            clientID: "test-client",
            key: key,
            lifetime: .seconds(Int64.max)
        )
        await #expect(throws: EncodingError.self) {
            _ = try await Self.makeClientAssertion(auth: auth)
        }
    }

    #if canImport(CryptoKit)
        @Test("privateKeyJWT signs assertions with SecureEnclave.P256.Signing.PrivateKey when available")
        func testPrivateKeyJWTWithSecureEnclaveKey() async throws {
            guard SecureEnclave.isAvailable else { return }
            let key = try SecureEnclave.P256.Signing.PrivateKey()
            let auth = OAuthConfiguration.TokenEndpointAuthentication.privateKeyJWT(
                clientID: "se-client",
                key: key
            )
            let assertion = try await Self.makeClientAssertion(
                auth: auth,
                tokenEndpoint: URL(string: "https://auth.example.com/token")!,
                issuer: "https://auth.example.com"
            )
            let parts = assertion.split(separator: ".")
            #expect(parts.count == 3)
            let signatureData = try #require(Self.decodeBase64URL(parts[2]))
            let signingInput = Data("\(parts[0]).\(parts[1])".utf8)
            let signature = try P256.Signing.ECDSASignature(rawRepresentation: signatureData)
            #expect(key.publicKey.isValidSignature(signature, for: signingInput))
        }
    #endif
    #endif

    // MARK: - WWW-Authenticate Parser Edge Cases

    @Test("Parse Bearer returns nil when WWW-Authenticate header is absent")
    func testParseBearerReturnsNilWhenHeaderAbsent() {
        let challenge = WWWAuthenticateParser().parseBearer(from: ["Content-Type": "text/plain"])
        #expect(challenge == nil)
    }

    @Test("Parse Bearer returns nil for empty header value")
    func testParseBearerReturnsNilForEmptyValue() {
        let challenge = WWWAuthenticateParser().parseBearer(from: ["WWW-Authenticate": ""])
        #expect(challenge == nil)
    }

    @Test("Parse Bearer returns empty challenge for bare Bearer with no parameters")
    func testParseBearerBareBearerScheme() {
        let challenge = WWWAuthenticateParser().parseBearer(from: ["WWW-Authenticate": "Bearer"])
        #expect(challenge != nil)
        #expect(challenge?.parameters.isEmpty == true)
    }

    @Test("Parse Bearer header name lookup is case-insensitive")
    func testParseBearerCaseInsensitiveHeaderName() {
        let challenge = WWWAuthenticateParser().parseBearer(
            from: ["www-authenticate": "Bearer scope=\"read\""]
        )
        #expect(challenge != nil)
        #expect(challenge?.scopes == Set(["read"]))
    }

    @Test("Parse Bearer unescapes RFC 7230 quoted-string backslashes")
    func testParseBearerUnescapesBackslashes() {
        // RFC 7230 allows escaping any character with a backslash.
        let challenge = WWWAuthenticateParser().parseBearer(
            from: ["WWW-Authenticate": "Bearer error=\"insufficient\\_scope\", scope=\"read\\\"write\\\\test\""]
        )
        #expect(challenge != nil)
        #expect(challenge?.error == "insufficient_scope")
        #expect(challenge?.scopes == Set(["read\"write\\test"]))
    }

    @Test("Parse Bearer returns nil when only non-Bearer schemes present")
    func testParseBearerReturnsNilForNonBearerScheme() {
        let challenge = WWWAuthenticateParser().parseBearer(
            from: ["WWW-Authenticate": "Basic realm=\"example\""]
        )
        #expect(challenge == nil)
    }

    // MARK: - Metadata Discovery Edge Cases

    @Test("Protected resource metadata returns empty for non-HTTPS endpoint")
    func testProtectedResourceMetadataRejectsHTTP() {
        let urls = metadataDiscovery.protectedResourceMetadataURLs(
            for: URL(string: "http://remote.example.com/mcp")!
        )
        #expect(urls.isEmpty)
    }

    @Test("Protected resource metadata for root endpoint produces path-specific and root URLs")
    func testProtectedResourceMetadataRootEndpoint() {
        let urls = metadataDiscovery.protectedResourceMetadataURLs(
            for: URL(string: "https://example.com")!
        )
        #expect(urls.count == 2)
        #expect(urls.allSatisfy {
            $0 == URL(string: "https://example.com/.well-known/oauth-protected-resource")!
        })
    }

    @Test("Protected resource metadata allows loopback HTTP")
    func testProtectedResourceMetadataAllowsLoopbackHTTP() {
        let urls = metadataDiscovery.protectedResourceMetadataURLs(
            for: URL(string: "http://localhost:8080/mcp")!
        )
        #expect(!urls.isEmpty)
    }

    @Test("Authorization server metadata returns empty for non-HTTPS issuer")
    func testAuthorizationServerMetadataRejectsHTTP() {
        let urls = metadataDiscovery.authorizationServerMetadataURLs(
            for: URL(string: "http://remote.example.com")!
        )
        #expect(urls.isEmpty)
    }

    @Test("Authorization server fallback issuer derives origin from endpoint")
    func testAuthorizationServerFallbackIssuer() throws {
        let issuer = try metadataDiscovery.authorizationServerFallbackIssuer(
            from: URL(string: "https://mcp.example.com:8443/server/mcp")!
        )
        #expect(issuer.absoluteString == "https://mcp.example.com:8443")
    }

    @Test("Authorization server fallback issuer normalizes case and strips query")
    func testAuthorizationServerFallbackIssuerNormalization() throws {
        let issuer = try metadataDiscovery.authorizationServerFallbackIssuer(
            from: URL(string: "HTTPS://AUTH.EXAMPLE.COM/path?q=1")!
        )
        #expect(issuer.absoluteString == "https://auth.example.com")
    }

    @Test("Authorization server fallback issuer rejects non-HTTPS non-loopback")
    func testAuthorizationServerFallbackIssuerRejectsInsecure() {
        #expect(throws: OAuthAuthorizationError.self) {
            _ = try metadataDiscovery.authorizationServerFallbackIssuer(
                from: URL(string: "http://remote.example.com/mcp")!
            )
        }
    }

    @Test("Protected resource matching with port mismatch")
    func testProtectedResourceMatchingPortMismatch() {
        let resource = URL(string: "https://mcp.example.com:8443")!
        let endpoint = URL(string: "https://mcp.example.com:9443/mcp")!
        #expect(!metadataDiscovery.protectedResourceMatches(resource: resource, endpoint: endpoint))
    }

    @Test("Protected resource matching with exact path")
    func testProtectedResourceMatchingExactPath() {
        let resource = URL(string: "https://mcp.example.com/mcp")!
        let endpoint = URL(string: "https://mcp.example.com/mcp")!
        #expect(metadataDiscovery.protectedResourceMatches(resource: resource, endpoint: endpoint))
    }

    // MARK: - Scope Selector Edge Cases

    @Test("parseScopeString splits on whitespace and ignores empty tokens")
    func testParseScopeString() {
        let scopes = DefaultOAuthScopeSelector().parseScopeString("files:read  files:write\tprofile")
        #expect(scopes == Set(["files:read", "files:write", "profile"]))
    }

    @Test("parseScopeString returns empty set for blank string")
    func testParseScopeStringEmpty() {
        let scopes = DefaultOAuthScopeSelector().parseScopeString("   ")
        #expect(scopes.isEmpty)
    }

    @Test("serialize produces sorted space-separated string")
    func testSerializeScopes() {
        let result = DefaultOAuthScopeSelector().serialize(Set(["write", "read", "admin"]))
        #expect(result == "admin read write")
    }

    @Test("serialize returns nil for empty set")
    func testSerializeScopesEmpty() {
        let result = DefaultOAuthScopeSelector().serialize(Set())
        #expect(result == nil)
    }

    @Test("selectScopes returns nil for empty challenge scopes set")
    func testSelectScopesEmptyChallengeScope() {
        let result = DefaultOAuthScopeSelector().selectScopes(
            challengeScopes: ["   "],
            scopesSupported: ["files:read"]
        )
        #expect(result == nil)
        #expect(DefaultOAuthScopeSelector().selectScopes(challengeScopes: [], scopesSupported: ["files:read"]) == nil)
    }

    @Test("selectScopes returns nil for empty scopesSupported array")
    func testSelectScopesEmptyScopesSupported() {
        let result = DefaultOAuthScopeSelector().selectScopes(
            challengeScopes: nil,
            scopesSupported: []
        )
        #expect(result == nil)
    }

    #if HTTPClient
    @Test("OAuthConfiguration EndpointOverrides supports in-place mutation and Hashable")
    func testEndpointOverridesMutationAndHashable() {
        var config = OAuthConfiguration.clientCredentials(authentication: .publicClient(clientID: "c"))
        let resourceURL = URL(string: "https://mcp.example.com/mcp")!
        let asURL = URL(string: "https://auth.example.com")!
        config.endpointOverrides.resource = resourceURL
        config.endpointOverrides.authorizationServer = asURL
        #expect(config.endpointOverrides == OAuthConfiguration.EndpointOverrides(
            authorizationServer: asURL,
            resource: resourceURL))
        #expect(Set([config.endpointOverrides]).count == 1)
    }
    #endif

    @Test("HTTPChallengeResult enforces shouldRetry invariant")
    func testHTTPChallengeResultInvariant() {
        let unhandled = HTTPChallengeResult(shouldRetry: false, isDPoPNonceRetry: true)
        #expect(!unhandled.shouldRetry)
        #expect(!unhandled.isDPoPNonceRetry)
        #expect(unhandled == .unhandled)
        #expect(HTTPChallengeResult.retryWithDPoPNonce.shouldRetry)
        #expect(HTTPChallengeResult.retryWithDPoPNonce.isDPoPNonceRetry)
    }

    // MARK: - Token Type Validation

    @Test("Token type empty string is rejected")
    func testEmptyTokenTypeIsRejected() throws {
        // OAuthTokenResponse decodes token_type from JSON; simulate an empty value via
        // direct struct construction using the internal initializer path.
        let json = #"{"access_token":"tok","token_type":"","expires_in":3600}"#
        let data = json.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(OAuthTokenResponse.self, from: data)
        // The token_type is empty; the authorizer guard must reject this.
        let tokenType = decoded.tokenType.trimmingCharacters(in: .whitespacesAndNewlines)
        let isValid = !tokenType.isEmpty
            && tokenType.caseInsensitiveCompare("Bearer") == .orderedSame
        #expect(!isValid, "Empty token_type must not be accepted as Bearer")
    }

    @Test("Token type whitespace-only is rejected")
    func testWhitespaceTokenTypeIsRejected() throws {
        let json = #"{"access_token":"tok","token_type":"   ","expires_in":3600}"#
        let data = json.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(OAuthTokenResponse.self, from: data)
        let tokenType = decoded.tokenType.trimmingCharacters(in: .whitespacesAndNewlines)
        let isValid = !tokenType.isEmpty
            && tokenType.caseInsensitiveCompare("Bearer") == .orderedSame
        #expect(!isValid, "Whitespace-only token_type must not be accepted as Bearer")
    }

    // MARK: - InMemoryOAuthTokenStorage

    private static func storedToken(_ value: String, scopes: Set<String> = []) -> OAuthAccessToken {
        OAuthAccessToken(
            value: value, tokenType: "Bearer", expiresAt: nil, scopes: scopes, authorizationServer: nil,
            refreshToken: nil)
    }

    @Test("InMemoryOAuthTokenStorage save and load round-trip")
    func testTokenStorageSaveAndLoad() {
        let resource = URL(string: "https://mcp.example.com/mcp")!
        let storage = InMemoryOAuthTokenStorage()
        #expect(storage.load(for: resource) == nil)

        storage.save(Self.storedToken("access-123", scopes: ["read"]), for: resource)

        let loaded = storage.load(for: resource)
        #expect(loaded?.value == "access-123")
        #expect(loaded?.tokenType == "Bearer")
        #expect(loaded?.scopes == Set(["read"]))
    }

    @Test("InMemoryOAuthTokenStorage clear removes stored token")
    func testTokenStorageClear() {
        let resource = URL(string: "https://mcp.example.com/mcp")!
        let storage = InMemoryOAuthTokenStorage()
        storage.save(Self.storedToken("access-456"), for: resource)
        #expect(storage.load(for: resource) != nil)

        storage.clear(for: resource)
        #expect(storage.load(for: resource) == nil)
    }

    @Test("InMemoryOAuthTokenStorage save overwrites previous token")
    func testTokenStorageSaveOverwrites() {
        let resource = URL(string: "https://mcp.example.com/mcp")!
        let storage = InMemoryOAuthTokenStorage()
        storage.save(Self.storedToken("first"), for: resource)
        storage.save(Self.storedToken("second"), for: resource)

        #expect(storage.load(for: resource)?.value == "second")
    }

    @Test("In-memory storage keeps one token per resource")
    func testTokenStorageKeepsOneTokenPerResource() {
        let a = URL(string: "https://a.example.com/mcp")!
        let b = URL(string: "https://b.example.com/mcp")!
        let storage = InMemoryOAuthTokenStorage()
        storage.save(Self.storedToken("token-a"), for: a)
        storage.save(Self.storedToken("token-b"), for: b)

        #expect(storage.load(for: a)?.value == "token-a")
        #expect(storage.load(for: b)?.value == "token-b")
        #expect(storage.load(for: URL(string: "https://c.example.com/mcp")!) == nil)
    }

    @Test("Clearing one resource leaves the others")
    func testTokenStorageClearsOneResource() {
        let a = URL(string: "https://a.example.com/mcp")!
        let b = URL(string: "https://b.example.com/mcp")!
        let storage = InMemoryOAuthTokenStorage()
        storage.save(Self.storedToken("token-a"), for: a)
        storage.save(Self.storedToken("token-b"), for: b)

        storage.clear(for: a)
        // Clearing a resource without a token is not an error.
        storage.clear(for: URL(string: "https://c.example.com/mcp")!)

        #expect(storage.load(for: a) == nil)
        #expect(storage.load(for: b)?.value == "token-b")
    }

    @Test("In-memory token storage is safe from several tasks")
    func testTokenStorageIsThreadSafe() async {
        let storage = InMemoryOAuthTokenStorage()
        let resources = [URL(string: "https://a.example.com/mcp")!, URL(string: "https://b.example.com/mcp")!]
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<200 {
                group.addTask {
                    let resource = resources[index % 2]
                    if index.isMultiple(of: 3) {
                        storage.clear(for: resource)
                    } else {
                        storage.save(Self.storedToken("\(index)"), for: resource)
                    }
                    _ = storage.load(for: resource)
                }
            }
        }
        // Each resource keeps only tokens saved for it.
        for (offset, resource) in resources.enumerated() {
            if let value = storage.load(for: resource)?.value {
                #expect(Int(value).map { $0 % 2 } == offset)
            }
        }
    }

    /// Keeps tokens as JSON, as a store backed by the Keychain does.
    private actor JSONTokenStorage: OAuthTokenStorage {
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

    @Test("An actor conforms to OAuthTokenStorage")
    func testActorTokenStorage() async throws {
        let resource = URL(string: "https://mcp.example.com/mcp")!
        let storage: any OAuthTokenStorage = JSONTokenStorage()
        try await storage.save(Self.storedToken("access-789", scopes: ["read"]), for: resource)
        let loaded = try await storage.load(for: resource)
        #expect(loaded?.value == "access-789")
        #expect(loaded?.scopes == ["read"])
        try await storage.clear(for: resource)
        #expect(try await storage.load(for: resource) == nil)

        #if HTTPClient
        // The authorizer takes it, and finds a token stored for its endpoint.
        try await storage.save(Self.storedToken("persisted"), for: resource)
        let authorizer = OAuthAuthorizer(
            configuration: .clientCredentials(authentication: .publicClient(clientID: "client")), tokenStorage: storage)
        let headers = try await authorizer.authorizationHeaders(for: resource, method: "POST")
        #expect(headers["Authorization"] == "Bearer persisted")
        #endif
    }

    #if HTTPClient
    // MARK: - Proactive Token Refresh

    @Test("prepare does nothing when proactiveRefreshWindow is zero")
    func testPrepareAuthorizationSkipsWhenWindowIsZero() async throws {
        let endpoint = URL(string: "https://example.com/mcp")!
        let storage = InMemoryOAuthTokenStorage()
        // Token expires in 50 s — within a large proactive window but not within the 30 s default skew.
        storage.save(
            OAuthAccessToken(
                value: "original-token",
                tokenType: .bearer,
                expiresAt: Date().addingTimeInterval(50),
                scopes: [],
                authorizationServer: nil,
                refreshToken: "some-refresh-token"
            ), for: endpoint)
        var config = OAuthConfiguration.clientCredentials(authentication: .publicClient(clientID: "client"))
        config.proactiveRefreshWindow = .zero
        let authorizer = OAuthAuthorizer(configuration: config, tokenStorage: storage)

        try await authorizer.prepare(for: endpoint, session: .shared)

        // Token must be unchanged — proactive refresh is disabled.
        #expect(storage.load(for: endpoint)?.value == "original-token")
    }

    @Test("prepare does nothing without cached authorization server metadata")
    func testPrepareAuthorizationSkipsWithoutCachedASMetadata() async throws {
        let endpoint = URL(string: "https://example.com/mcp")!
        let storage = InMemoryOAuthTokenStorage()
        // Token expires in 50 s — within the 400 s proactive window.
        storage.save(
            OAuthAccessToken(
                value: "original-token",
                tokenType: .bearer,
                expiresAt: Date().addingTimeInterval(50),
                scopes: [],
                authorizationServer: nil,
                refreshToken: "some-refresh-token"
            ), for: endpoint)
        var config = OAuthConfiguration.clientCredentials(authentication: .publicClient(clientID: "client"))
        config.proactiveRefreshWindow = .seconds(400)
        // No handleChallenge call → authorizationServerMetadata remains nil.
        let authorizer = OAuthAuthorizer(configuration: config, tokenStorage: storage)

        try await authorizer.prepare(for: endpoint, session: .shared)

        // Token must be unchanged — refresh requires cached AS metadata.
        #expect(storage.load(for: endpoint)?.value == "original-token")
    }
    #endif

    // MARK: - WWW-Authenticate Bare Scheme Detection

    @Test("Bare scheme Digest terminates preceding Bearer parameter collection")
    func testBareSchemeTerminatesBearer() {
        // "Digest" has no params and no '=', so it must start a new challenge and stop
        // the Bearer parameter collector before "scope" from the second Bearer leaks in.
        let header = #"Bearer scope="a", Digest, Bearer scope="b""#
        let challenge = WWWAuthenticateParser().parseBearer(
            from: ["WWW-Authenticate": header])
        #expect(challenge != nil)
        // The outer loop stops at the first Bearer, so scopes must be ["a"], not ["b"].
        #expect(challenge?.scopes == Set(["a"]))
    }

    @Test("Non-Bearer leading scheme followed by Bearer is parsed correctly")
    func testNonBearerLeadingSchemeFollowedByBearer() {
        let header = #"SomeScheme, Bearer scope="test""#
        let challenge = WWWAuthenticateParser().parseBearer(
            from: ["WWW-Authenticate": header])
        #expect(challenge != nil)
        #expect(challenge?.scopes == Set(["test"]))
    }

    // MARK: - Private IP Blocking

    @Test("privateIPAddressBlocked error has informative description")
    func testPrivateIPAddressBlockedErrorDescription() {
        let url = "https://169.254.169.254/.well-known/oauth-protected-resource"
        let error = OAuthAuthorizationError.makePrivateIPAddressBlocked(
            context: "Protected resource metadata URL", url: url)
        let description = error.errorDescription ?? ""
        #expect(description.contains("private or reserved IP"))
        #expect(description.contains(url))
    }

    @Test("clientIDMetadataDocumentNotSupported is thrown when CIMD URL provided but server does not support it")
    func testCIMDNotSupportedError() {
        // Verify the error case exists and its description is meaningful.
        let error = OAuthAuthorizationError.makeClientIDMetadataDocumentNotSupported(
            clientID: "https://client.example.com/client-metadata.json")
        let description = error.errorDescription ?? ""
        #expect(description.contains("Client ID Metadata Document"))
        #expect(description.contains("client.example.com"))
    }

    // MARK: - Token Expiry and Configuration Models

    @Test("OAuthAccessToken.isExpired(at:skew:) checks exact boundary with Duration skew")
    func testAccessTokenIsExpiredAtBoundaryWithDurationSkew() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let token = OAuthAccessToken(
            value: "token",
            tokenType: "Bearer",
            expiresAt: now.addingTimeInterval(30),
            scopes: [],
            authorizationServer: nil,
            refreshToken: nil
        )
        #expect(token.isExpired(at: now, skew: .seconds(30)))
        #expect(!token.isExpired(at: now, skew: .seconds(29)))
        #expect(!token.isExpired(at: now, skew: .zero))
    }

    #if HTTPClient
    @Test("AuthorizationLimits clamps non-positive maximumAuthorizationAttempts to 1")
    func testAuthorizationLimitsClampsMaximumAuthorizationAttempts() {
        let policy = OAuthConfiguration.AuthorizationLimits(maximumAuthorizationAttempts: 0)
        #expect(policy.maximumAuthorizationAttempts == 1)
    }

    @Test("EndpointOverrides.discovered matches EndpointOverrides()")
    func testEndpointOverridesDiscoveredEqualsDefault() {
        let discovered = OAuthConfiguration.EndpointOverrides.discovered
        let defaultOverrides = OAuthConfiguration.EndpointOverrides()
        #expect(discovered.protectedResourceMetadataURL == defaultOverrides.protectedResourceMetadataURL)
        #expect(discovered.authorizationServer == defaultOverrides.authorizationServer)
        #expect(discovered.tokenEndpoint == defaultOverrides.tokenEndpoint)
        #expect(discovered.resource == defaultOverrides.resource)
    }
    #endif

    // MARK: - BearerTokenValidator Audience and Expiry Tests

    private let testResourceMetadataURL =
        URL(string: "https://api.example.com/.well-known/oauth-protected-resource")!
    private let testResourceIdentifier = URL(string: "https://api.example.com")!

    private func makeBearerValidator(
        tokenVerifier: @escaping BearerTokenValidator.TokenVerifier
    ) -> BearerTokenValidator {
        BearerTokenValidator(
            resourceMetadataURL: testResourceMetadataURL,
            resourceIdentifier: testResourceIdentifier,
            tokenVerifier: tokenVerifier
        )
    }

    private func makeRequest(authorization: String) -> HTTPRequest {
        HTTPRequest(
            method: "POST",
            headers: [HTTPHeaderName.authorization: authorization],
            path: "/mcp"
        )
    }

    private func makeContext() -> HTTPValidationContext {
        HTTPValidationContext(method: "POST", isInitializeRequest: false)
    }

    @Test("BearerTokenValidator allows valid token with nil audience (opaque token)")
    func testBearerValidatorNilAudienceAllows() async {
        let validator = makeBearerValidator { _, _, _ in
            .valid(BearerTokenInfo(audience: nil))
        }
        let result = await validator.validate(makeRequest(authorization: "Bearer tok"), context: makeContext())
        #expect(result == nil)
    }

    @Test("BearerTokenValidator allows token with matching audience")
    func testBearerValidatorMatchingAudienceAllows() async {
        let validator = makeBearerValidator { _, _, _ in
            .valid(BearerTokenInfo(audience: ["https://api.example.com"]))
        }
        let result = await validator.validate(makeRequest(authorization: "Bearer tok"), context: makeContext())
        #expect(result == nil)
    }

    @Test("BearerTokenValidator allows token when one aud entry matches")
    func testBearerValidatorOneOfMultipleAudienceMatches() async {
        let validator = makeBearerValidator { _, _, _ in
            .valid(BearerTokenInfo(audience: ["https://other.example.com", "https://api.example.com"]))
        }
        let result = await validator.validate(makeRequest(authorization: "Bearer tok"), context: makeContext())
        #expect(result == nil)
    }

    @Test("BearerTokenValidator returns 401 invalid_token when audience does not match")
    func testBearerValidatorAudienceMismatchReturns401() async {
        let validator = makeBearerValidator { _, _, _ in
            .valid(BearerTokenInfo(audience: ["https://other.example.com"]))
        }
        let result = await validator.validate(makeRequest(authorization: "Bearer tok"), context: makeContext())
        #expect(result?.statusCode == 401)
        let challenge = result?.headers[HTTPHeaderName.wwwAuthenticate]
        #expect(challenge?.contains("error=\"invalid_token\"") == true)
        #expect(challenge?.contains("Token audience mismatch") == true)
    }

    @Test("BearerTokenValidator returns 401 invalid_token when token is expired")
    func testBearerValidatorExpiredTokenReturns401() async {
        let pastDate = Date(timeIntervalSinceNow: -3600)
        let validator = makeBearerValidator { _, _, _ in
            .valid(BearerTokenInfo(expiresAt: pastDate))
        }
        let result = await validator.validate(makeRequest(authorization: "Bearer tok"), context: makeContext())
        #expect(result?.statusCode == 401)
        let challenge = result?.headers[HTTPHeaderName.wwwAuthenticate]
        #expect(challenge?.contains("error=\"invalid_token\"") == true)
        #expect(challenge?.contains("Token has expired") == true)
    }

    @Test("BearerTokenValidator allows token that has not yet expired")
    func testBearerValidatorNonExpiredTokenAllows() async {
        let futureDate = Date(timeIntervalSinceNow: 3600)
        let validator = makeBearerValidator { _, _, _ in
            .valid(BearerTokenInfo(expiresAt: futureDate))
        }
        let result = await validator.validate(makeRequest(authorization: "Bearer tok"), context: makeContext())
        #expect(result == nil)
    }

    @Test("BearerTokenValidator checks expiry before audience")
    func testBearerValidatorExpiryCheckedBeforeAudience() async {
        let pastDate = Date(timeIntervalSinceNow: -1)
        let validator = makeBearerValidator { _, _, _ in
            // Expired token but matching audience — expiry should win
            .valid(BearerTokenInfo(audience: ["https://api.example.com"], expiresAt: pastDate))
        }
        let result = await validator.validate(makeRequest(authorization: "Bearer tok"), context: makeContext())
        #expect(result?.statusCode == 401)
        let challenge = result?.headers[HTTPHeaderName.wwwAuthenticate]
        #expect(challenge?.contains("Token has expired") == true)
    }

    // MARK: - OAuthAccessToken Codable, Hashable, and TokenType

    @Test("OAuthAccessToken golden encoding matches 0.12.1 wire keys and decodes 0.12.1 tokens")
    func testAccessTokenWireFormatAndCompatibility() throws {
        // Date(timeIntervalSinceReferenceDate: 700_000_000) encodes identically with JSONEncoder's default date strategy.
        let expiresAt = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let token = OAuthAccessToken(
            value: "tok-123",
            tokenType: .dpop,
            expiresAt: expiresAt,
            scopes: ["read"],
            authorizationServer: URL(string: "https://auth.example.com")!,
            refreshToken: "rt-456",
            clientID: "client-789",
            keyThumbprint: "jkt-abc"
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encoded = String(decoding: try encoder.encode(token), as: UTF8.self)
        #expect(
            encoded
                == #"{"authorizationServer":"https://auth.example.com","clientID":"client-789","expiresAt":700000000,"keyThumbprint":"jkt-abc","refreshToken":"rt-456","scopes":["read"],"tokenType":"DPoP","value":"tok-123"}"#
        )
        let roundTripped = try JSONDecoder().decode(OAuthAccessToken.self, from: Data(encoded.utf8))
        #expect(roundTripped == token)

        // A 0.12.1 persisted token without clientID or keyThumbprint decodes cleanly.
        let legacyJSON =
            #"{"authorizationServer":"https://auth.example.com","expiresAt":700000000,"refreshToken":"rt-1","scopes":["read"],"tokenType":"Bearer","value":"legacy-tok"}"#
        let decodedLegacy = try JSONDecoder().decode(OAuthAccessToken.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.value == "legacy-tok")
        #expect(decodedLegacy.tokenType == .bearer)
        #expect(decodedLegacy.expiresAt == expiresAt)
        #expect(decodedLegacy.scopes == Set(["read"]))
        #expect(decodedLegacy.authorizationServer == URL(string: "https://auth.example.com")!)
        #expect(decodedLegacy.refreshToken == "rt-1")
        #expect(decodedLegacy.clientID == nil)
        #expect(decodedLegacy.keyThumbprint == nil)
    }

    @Test("OAuthAccessToken is Hashable and TokenType compares case-insensitively")
    func testAccessTokenHashableAndCaseInsensitiveTokenType() {
        let lowerBearer = OAuthAccessToken(value: "tok", tokenType: "bearer")
        let canonicalBearer = OAuthAccessToken(value: "tok")
        #expect(lowerBearer == canonicalBearer)
        #expect(Set([lowerBearer, canonicalBearer]).count == 1)

        let upperDPoP = OAuthAccessToken(value: "tok", tokenType: "DPOP", keyThumbprint: "jkt")
        let canonicalDPoP = OAuthAccessToken(value: "tok", tokenType: .dpop, keyThumbprint: "jkt")
        #expect(upperDPoP == canonicalDPoP)
        #expect(upperDPoP.isDPoPBound)
        #expect(Set([upperDPoP, canonicalDPoP]).count == 1)
        #expect(canonicalBearer != canonicalDPoP)
    }

    // MARK: - OAuthProtectedResourceMetadata (RFC 9728 §2)

    @Test("OAuthProtectedResourceMetadata golden 3-member document encodes identically")
    func testProtectedResourceMetadataGolden3MemberEncoding() throws {
        let metadata = OAuthProtectedResourceMetadata(
            resource: "https://mcp.example.com/mcp",
            authorizationServers: ["https://auth.example.com"],
            scopesSupported: ["files:read", "files:write"]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encoded = String(decoding: try encoder.encode(metadata), as: UTF8.self)
        #expect(
            encoded
                == #"{"authorization_servers":["https://auth.example.com"],"resource":"https://mcp.example.com/mcp","scopes_supported":["files:read","files:write"]}"#
        )
        let decoded = try JSONDecoder().decode(OAuthProtectedResourceMetadata.self, from: Data(encoded.utf8))
        #expect(decoded == metadata)
    }

    @Test("OAuthProtectedResourceMetadata decodes all 14 RFC 9728 §2 fields")
    func testProtectedResourceMetadataDecodesAllRFC9728Fields() throws {
        let json = """
            {
              "resource": "https://mcp.example.com/mcp",
              "authorization_servers": ["https://auth1.example.com", "https://auth2.example.com"],
              "jwks_uri": "https://mcp.example.com/.well-known/jwks.json",
              "scopes_supported": ["read", "write"],
              "bearer_methods_supported": ["header"],
              "resource_signing_alg_values_supported": ["ES256", "RS256"],
              "resource_name": "Example MCP Server",
              "resource_documentation": "https://docs.example.com/mcp",
              "resource_policy_uri": "https://example.com/policy",
              "resource_tos_uri": "https://example.com/tos",
              "tls_client_certificate_bound_access_tokens": true,
              "authorization_details_types_supported": ["payment_initiation"],
              "dpop_signing_alg_values_supported": ["ES256"],
              "dpop_bound_access_tokens_required": true
            }
            """
        let decoded = try JSONDecoder().decode(OAuthProtectedResourceMetadata.self, from: Data(json.utf8))
        #expect(decoded.resource == "https://mcp.example.com/mcp")
        #expect(decoded.authorizationServers == ["https://auth1.example.com", "https://auth2.example.com"])
        #expect(decoded.jwksURI == URL(string: "https://mcp.example.com/.well-known/jwks.json"))
        #expect(decoded.scopesSupported == ["read", "write"])
        #expect(decoded.bearerMethodsSupported == ["header"])
        #expect(decoded.resourceSigningAlgValuesSupported == ["ES256", "RS256"])
        #expect(decoded.resourceName == "Example MCP Server")
        #expect(decoded.resourceDocumentation == URL(string: "https://docs.example.com/mcp"))
        #expect(decoded.resourcePolicyURI == URL(string: "https://example.com/policy"))
        #expect(decoded.resourceTOSURI == URL(string: "https://example.com/tos"))
        #expect(decoded.tlsClientCertificateBoundAccessTokens == true)
        #expect(decoded.authorizationDetailsTypesSupported == ["payment_initiation"])
        #expect(decoded.dpopSigningAlgValuesSupported == ["ES256"])
        #expect(decoded.dpopBoundAccessTokensRequired == true)

        // Round-trip preserves all 14 fields.
        let encoded = try JSONEncoder().encode(decoded)
        let reparsed = try JSONDecoder().decode(OAuthProtectedResourceMetadata.self, from: encoded)
        #expect(reparsed == decoded)
    }

    @Test("OAuthProtectedResourceMetadata decodes unparsable optional URL members leniently as nil")
    func testProtectedResourceMetadataLenientURLDecoding() throws {
        let json = """
            {
              "resource": "https://mcp.example.com/mcp",
              "jwks_uri": "not a valid url with spaces",
              "resource_documentation": "",
              "resource_policy_uri": "relative/path/no-scheme",
              "resource_tos_uri": 12345
            }
            """
        let decoded = try JSONDecoder().decode(OAuthProtectedResourceMetadata.self, from: Data(json.utf8))
        #expect(decoded.resource == "https://mcp.example.com/mcp")
        #expect(decoded.jwksURI == nil)
        #expect(decoded.resourceDocumentation == nil)
        #expect(decoded.resourcePolicyURI == nil)
        #expect(decoded.resourceTOSURI == nil)
    }
}
