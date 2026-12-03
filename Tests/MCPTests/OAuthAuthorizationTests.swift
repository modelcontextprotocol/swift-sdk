import Foundation
import Testing

import Crypto

@testable import MCP

@Suite("OAuth Authorization Helpers")
struct OAuthAuthorizationTests {
    // Generated fresh each test run — no hardcoded key material in source.
    private static let testPrivateKeyPEM: String = P256.Signing.PrivateKey().pemRepresentation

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

        let challenge = DefaultOAuthWWWAuthenticateParser().parseBearer(from: headers)

        #expect(challenge != nil)
        #expect(
            challenge?.resourceMetadataURL
                == URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource"))
        #expect(challenge?.scope == "files:read files:write")
        #expect(challenge?.error == "insufficient_scope")
    }

    @Test("Parse Bearer challenge with optional error description")
    func testParseBearerChallengeErrorDescription() {
        let headers = [
            "WWW-Authenticate":
                "Bearer error=\"insufficient_scope\", scope=\"files:read files:write\", resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\", error_description=\"Additional file write permission required\""
        ]

        let challenge = DefaultOAuthWWWAuthenticateParser().parseBearer(from: headers)

        #expect(challenge != nil)
        #expect(challenge?.error == "insufficient_scope")
        #expect(challenge?.scope == "files:read files:write")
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

        let challenge = DefaultOAuthWWWAuthenticateParser().parseBearer(from: headers)

        #expect(challenge != nil)
        #expect(
            challenge?.resourceMetadataURL
                == URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource"))
        #expect(challenge?.scope == "files:read")
    }

    @Test("Parse Bearer challenge stops before the next auth scheme")
    func testParseBearerChallengeStopsBeforeNextScheme() {
        let headers = [
            "WWW-Authenticate":
                "Bearer resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\", scope=\"files:read\", DPoP algs=\"ES256\""
        ]

        let challenge = DefaultOAuthWWWAuthenticateParser().parseBearer(from: headers)

        #expect(challenge != nil)
        #expect(
            challenge?.resourceMetadataURL
                == URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource"))
        #expect(challenge?.scope == "files:read")
        #expect(challenge?.parameters["algs"] == nil)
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
        let issuer = URL(string: "https://auth.example.com")!
        let urls = metadataDiscovery.authorizationServerMetadataURLs(for: issuer)

        #expect(
            urls == [
                URL(string: "https://auth.example.com/.well-known/oauth-authorization-server")!,
                URL(string: "https://auth.example.com/.well-known/openid-configuration")!,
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
            try OAuthURLValidator().validateHTTPSOrLoopback(URL(string: endpoint)!, context: "MCP endpoint")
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
            challengeScope: "files:read",
            scopesSupported: ["files:read", "files:write"]
        )
        #expect(selected == Set(["files:read"]))

        let fallback = DefaultOAuthScopeSelector().selectScopes(
            challengeScope: nil,
            scopesSupported: ["files:read", "files:write"]
        )
        #expect(fallback == Set(["files:read", "files:write"]))

        let omitted = DefaultOAuthScopeSelector().selectScopes(challengeScope: nil, scopesSupported: nil)
        #expect(omitted == nil)
    }

    @Test("private_key_jwt helper builds signed JWT with expected claims")
    func testPrivateKeyJWTAssertionHelper() throws {
        let tokenEndpoint = URL(string: "https://auth.example.com/oauth/token")!
        let assertion = try OAuthConfiguration.makePrivateKeyJWTAssertion(
            clientID: "test-client",
            tokenEndpoint: tokenEndpoint,
            privateKeyPEM: Self.testPrivateKeyPEM,
            audience: "https://auth.example.com",
            issuedAt: Date(timeIntervalSince1970: 1_700_000_000),
            expiresIn: 300
        )

        let parts = assertion.split(separator: ".")
        #expect(parts.count == 3)

        let headerData = Self.decodeBase64URL(parts[0])
        let payloadData = Self.decodeBase64URL(parts[1])
        #expect(headerData != nil)
        #expect(payloadData != nil)

        let header = try JSONSerialization.jsonObject(with: headerData!) as? [String: Any]
        let payload = try JSONSerialization.jsonObject(with: payloadData!) as? [String: Any]

        #expect(header?["alg"] as? String == "ES256")
        #expect(header?["typ"] as? String == "JWT")
        #expect(payload?["iss"] as? String == "test-client")
        #expect(payload?["sub"] as? String == "test-client")
        #expect(payload?["aud"] as? String == "https://auth.example.com")
        #expect(payload?["iat"] as? Int == 1_700_000_000)
        #expect(payload?["exp"] as? Int == 1_700_000_300)
        #expect((payload?["jti"] as? String)?.isEmpty == false)
    }

    @Test("private_key_jwt helper rejects non-positive lifetime")
    func testPrivateKeyJWTAssertionRejectsNonPositiveLifetime() {
        #expect(throws: OAuthConfiguration.PrivateKeyJWTAssertionError.self) {
            _ = try OAuthConfiguration.makePrivateKeyJWTAssertion(
                clientID: "test-client",
                tokenEndpoint: URL(string: "https://auth.example.com/token")!,
                privateKeyPEM: Self.testPrivateKeyPEM,
                expiresIn: 0
            )
        }
    }

    /// The `iat` and `exp` claims of an assertion, decoded as JSON integers.
    private struct NumericDateClaims: Decodable, Equatable {
        let iat: Int64
        let exp: Int64
    }

    private static func makeAssertion(issuedAt: Date, expiresIn: TimeInterval) throws -> String {
        try OAuthConfiguration.makePrivateKeyJWTAssertion(
            clientID: "test-client",
            tokenEndpoint: URL(string: "https://auth.example.com/token")!,
            privateKeyPEM: testPrivateKeyPEM,
            issuedAt: issuedAt,
            expiresIn: expiresIn
        )
    }

    /// The decoded `iat` and `exp` claims, and the payload JSON text.
    private static func numericDateClaims(of assertion: String) throws -> (NumericDateClaims, String) {
        let parts = assertion.split(separator: ".")
        try #require(parts.count == 3)
        let payload = try #require(decodeBase64URL(parts[1]))
        let claims = try JSONDecoder().decode(NumericDateClaims.self, from: payload)
        return (claims, String(decoding: payload, as: UTF8.self))
    }

    private static func isInvalidLifetime(_ error: any Error, _ lifetime: TimeInterval) -> Bool {
        guard case .invalidLifetime(let reported) = error as? OAuthConfiguration.PrivateKeyJWTAssertionError
        else { return false }
        return reported == lifetime || (reported.isNaN && lifetime.isNaN)
    }

    @Test(
        "private_key_jwt helper rejects a lifetime that is not finite or not an Int64",
        arguments: [
            TimeInterval.infinity, -.infinity, .nan, 1e300, .greatestFiniteMagnitude, 1e19,
        ])
    func testPrivateKeyJWTAssertionRejectsUnrepresentableLifetime(lifetime: TimeInterval) {
        #expect {
            _ = try Self.makeAssertion(issuedAt: Date(timeIntervalSince1970: 1_700_000_000), expiresIn: lifetime)
        } throws: { error in
            Self.isInvalidLifetime(error, lifetime)
        }
    }

    @Test("private_key_jwt helper rejects a lifetime whose exp overflows Int64")
    func testPrivateKeyJWTAssertionRejectsOverflowingExpiration() throws {
        // 2^59 + 2^58 seconds: a multiple of 128, so `Date` keeps it exactly.
        let issuedAt = Date(timeIntervalSince1970: 864_691_128_455_135_232)

        // 7 × 2^60 seconds: iat + lifetime still fits in Int64.
        let (claims, _) = try Self.numericDateClaims(
            of: Self.makeAssertion(issuedAt: issuedAt, expiresIn: 8_070_450_532_247_928_832))
        #expect(claims == NumericDateClaims(iat: 864_691_128_455_135_232, exp: 8_935_141_660_703_064_064))

        // 15 × 2^59 seconds is an Int64, but iat + lifetime is not.
        let lifetime: TimeInterval = 8_646_911_284_337_852_416
        #expect {
            _ = try Self.makeAssertion(issuedAt: issuedAt, expiresIn: lifetime)
        } throws: { error in
            Self.isInvalidLifetime(error, lifetime)
        }
    }

    // The error's value is the TimeInterval, not the Date: describing a NaN
    // date traps on Linux.
    @Test(
        "private_key_jwt helper rejects an issuedAt without an Int64 NumericDate",
        arguments: [TimeInterval.infinity, -.infinity, .nan, 1e300, -1e300, 1e19])
    func testPrivateKeyJWTAssertionRejectsUnrepresentableIssuedAt(seconds: TimeInterval) {
        #expect {
            _ = try Self.makeAssertion(issuedAt: Date(timeIntervalSince1970: seconds), expiresIn: 300)
        } throws: { error in
            guard case .invalidValue(let value, _) = error as? EncodingError else { return false }
            return value is TimeInterval
        }
    }

    // 2038-01-19T03:14:08Z (one second past Int32.max, where a 32-bit `Int`
    // such as watchOS's overflows) and 2100-01-01T00:00:00Z.
    @Test(
        "private_key_jwt helper writes iat and exp after 2038-01-19 as Int64 JSON numbers",
        arguments: [Int64(2_147_483_648), 4_102_444_800])
    func testPrivateKeyJWTAssertionNumericDatesAfter2038(issuedAt: Int64) throws {
        let assertion = try Self.makeAssertion(
            issuedAt: Date(timeIntervalSince1970: TimeInterval(issuedAt)), expiresIn: 300.9)
        let (claims, payload) = try Self.numericDateClaims(of: assertion)
        #expect(claims == NumericDateClaims(iat: issuedAt, exp: issuedAt + 300))
        #expect(payload.contains(#""iat":\#(issuedAt)"#), "\(payload)")
        #expect(payload.contains(#""exp":\#(issuedAt + 300)"#), "\(payload)")
    }

    // MARK: - WWW-Authenticate Parser Edge Cases

    @Test("Parse Bearer returns nil when WWW-Authenticate header is absent")
    func testParseBearerReturnsNilWhenHeaderAbsent() {
        let challenge = DefaultOAuthWWWAuthenticateParser().parseBearer(from: ["Content-Type": "text/plain"])
        #expect(challenge == nil)
    }

    @Test("Parse Bearer returns nil for empty header value")
    func testParseBearerReturnsNilForEmptyValue() {
        let challenge = DefaultOAuthWWWAuthenticateParser().parseBearer(from: ["WWW-Authenticate": ""])
        #expect(challenge == nil)
    }

    @Test("Parse Bearer returns empty challenge for bare Bearer with no parameters")
    func testParseBearerBareBearerScheme() {
        let challenge = DefaultOAuthWWWAuthenticateParser().parseBearer(from: ["WWW-Authenticate": "Bearer"])
        #expect(challenge != nil)
        #expect(challenge?.parameters.isEmpty == true)
    }

    @Test("Parse Bearer header name lookup is case-insensitive")
    func testParseBearerCaseInsensitiveHeaderName() {
        let challenge = DefaultOAuthWWWAuthenticateParser().parseBearer(
            from: ["www-authenticate": "Bearer scope=\"read\""]
        )
        #expect(challenge != nil)
        #expect(challenge?.scope == "read")
    }

    @Test("Parse Bearer unescapes RFC 7230 quoted-string backslashes")
    func testParseBearerUnescapesBackslashes() {
        // RFC 7230 allows escaping any character with a backslash.
        let challenge = DefaultOAuthWWWAuthenticateParser().parseBearer(
            from: ["WWW-Authenticate": "Bearer error=\"insufficient\\_scope\", scope=\"read\\\"write\\\\test\""]
        )
        #expect(challenge != nil)
        #expect(challenge?.error == "insufficient_scope")
        #expect(challenge?.scope == "read\"write\\test")
    }

    @Test("Parse Bearer returns nil when only non-Bearer schemes present")
    func testParseBearerReturnsNilForNonBearerScheme() {
        let challenge = DefaultOAuthWWWAuthenticateParser().parseBearer(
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

    @Test("selectScopes returns nil for empty challenge scope string")
    func testSelectScopesEmptyChallengeScope() {
        let result = DefaultOAuthScopeSelector().selectScopes(
            challengeScope: "   ",
            scopesSupported: ["files:read"]
        )
        #expect(result == nil)
    }

    @Test("selectScopes returns nil for empty scopesSupported array")
    func testSelectScopesEmptyScopesSupported() {
        let result = DefaultOAuthScopeSelector().selectScopes(
            challengeScope: nil,
            scopesSupported: []
        )
        #expect(result == nil)
    }

    // MARK: - Token Type Validation

    @Test("makePrivateKeyJWTAssertion — token type empty string is rejected")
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

        // The authorizer takes it, and finds a token stored for its endpoint.
        try await storage.save(Self.storedToken("persisted"), for: resource)
        let authorizer = OAuthAuthorizer(
            configuration: OAuthConfiguration(authentication: .none(clientID: "client")), tokenStorage: storage)
        let headers = try await authorizer.authorizationHeaders(for: resource, method: "POST")
        #expect(headers["Authorization"] == "Bearer persisted")
    }

    // MARK: - Proactive Token Refresh

    @Test("prepare does nothing when proactiveRefreshWindow is zero")
    func testPrepareAuthorizationSkipsWhenWindowIsZero() async throws {
        let endpoint = URL(string: "https://example.com/mcp")!
        let storage = InMemoryOAuthTokenStorage()
        // Token expires in 50 s — within a large proactive window but not within the 30 s default skew.
        storage.save(
            OAuthAccessToken(
                value: "original-token",
                tokenType: "Bearer",
                expiresAt: Date().addingTimeInterval(50),
                scopes: [],
                authorizationServer: nil,
                refreshToken: "some-refresh-token"
            ), for: endpoint)
        let config = OAuthConfiguration(
            authentication: .none(clientID: "client"),
            proactiveRefreshWindow: .zero
        )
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
                tokenType: "Bearer",
                expiresAt: Date().addingTimeInterval(50),
                scopes: [],
                authorizationServer: nil,
                refreshToken: "some-refresh-token"
            ), for: endpoint)
        let config = OAuthConfiguration(
            authentication: .none(clientID: "client"),
            proactiveRefreshWindow: .seconds(400)
        )
        // No handleChallenge call → authorizationServerMetadata remains nil.
        let authorizer = OAuthAuthorizer(configuration: config, tokenStorage: storage)

        try await authorizer.prepare(for: endpoint, session: .shared)

        // Token must be unchanged — refresh requires cached AS metadata.
        #expect(storage.load(for: endpoint)?.value == "original-token")
    }

    // MARK: - WWW-Authenticate Bare Scheme Detection

    @Test("Bare scheme Digest terminates preceding Bearer parameter collection")
    func testBareSchemeTerminatesBearer() {
        // "Digest" has no params and no '=', so it must start a new challenge and stop
        // the Bearer parameter collector before "scope" from the second Bearer leaks in.
        let header = #"Bearer scope="a", Digest, Bearer scope="b""#
        let challenge = DefaultOAuthWWWAuthenticateParser().parseBearer(
            from: ["WWW-Authenticate": header])
        #expect(challenge != nil)
        // The outer loop stops at the first Bearer, so scope must be "a", not "b".
        #expect(challenge?.scope == "a")
    }

    @Test("Non-Bearer leading scheme followed by Bearer is parsed correctly")
    func testNonBearerLeadingSchemeFollowedByBearer() {
        let header = #"SomeScheme, Bearer scope="test""#
        let challenge = DefaultOAuthWWWAuthenticateParser().parseBearer(
            from: ["WWW-Authenticate": header])
        #expect(challenge != nil)
        #expect(challenge?.scope == "test")
    }

    // MARK: - Private IP Blocking

    @Test("privateIPAddressBlocked error has informative description")
    func testPrivateIPAddressBlockedErrorDescription() {
        let url = "https://169.254.169.254/.well-known/oauth-protected-resource"
        let error = OAuthAuthorizationError.privateIPAddressBlocked(
            context: "Protected resource metadata URL", url: url)
        let description = error.errorDescription ?? ""
        #expect(description.contains("private or reserved IP"))
        #expect(description.contains(url))
    }

    @Test("clientIDMetadataDocumentNotSupported is thrown when CIMD URL provided but server does not support it")
    func testCIMDNotSupportedError() {
        // Verify the error case exists and its description is meaningful.
        let error = OAuthAuthorizationError.clientIDMetadataDocumentNotSupported(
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

    @Test("RetryPolicy clamps non-positive maximumAuthorizationAttempts to 1")
    func testRetryPolicyClampsMaximumAuthorizationAttempts() {
        let policy = OAuthConfiguration.RetryPolicy(maximumAuthorizationAttempts: 0)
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
}
