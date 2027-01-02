#if HTTPClient
@preconcurrency import Foundation
import Crypto
import Synchronization
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// DPoP (RFC 9449, SEP-1932): proofs, token requests, the authorizer and the
// transport.

private let endpoint = URL(string: "https://mcp.example.com/mcp")!
private let tokenEndpoint = URL(string: "https://auth.example.com/token")!
private let headers401 = [
    "WWW-Authenticate":
        "DPoP resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\""
]

private actor Recorder<Value: Sendable> {
    private(set) var values: [Value] = []
    func append(_ value: Value) { values.append(value) }
}

/// A decoded compact JWS.
private struct DecodedProof {
    let header: [String: Any]
    let claims: [String: Any]
    let signingInput: String
    let signature: Data

    struct Malformed: Error {}

    init(_ compact: String) throws {
        let parts = compact.split(separator: ".").map(String.init)
        guard parts.count == 3,
            let headerData = Self.decode(parts[0]), let claimsData = Self.decode(parts[1]),
            let header = try JSONSerialization.jsonObject(with: headerData) as? [String: Any],
            let claims = try JSONSerialization.jsonObject(with: claimsData) as? [String: Any],
            let signature = Self.decode(parts[2])
        else { throw Malformed() }
        self.header = header
        self.claims = claims
        self.signingInput = "\(parts[0]).\(parts[1])"
        self.signature = signature
    }

    var jwk: [String: String] { header["jwk"] as? [String: String] ?? [:] }

    /// Verifies the signature with the key in the `jwk` header.
    func verifies() throws -> Bool {
        guard let x = Self.decode(jwk["x"] ?? ""), let y = Self.decode(jwk["y"] ?? "") else {
            throw Malformed()
        }
        let key = try P256.Signing.PublicKey(rawRepresentation: x + y)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: signature)
        return key.isValidSignature(signature, for: Data(signingInput.utf8))
    }

    static func decode(_ base64URL: String) -> Data? {
        var base64 = base64URL.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }
}

private func accessTokenHash(_ token: String) -> String {
    Data(SHA256.hash(data: Data(token.utf8))).base64URLEncodedString()
}

private func dpopAuthorizer(
    dpop: OAuthConfiguration.DPoP? = .ephemeral(),
    tokenStorage: any OAuthTokenStorage = InMemoryOAuthTokenStorage(),
    discovery: MockDiscoveryClient = MockDiscoveryClient(),
    tokenClient: any OAuthTokenRequesting = MockTokenClient()
) -> OAuthAuthorizer {
    var config = OAuthConfiguration.clientCredentials(authentication: .publicClient(clientID: "client"))
    config.dpop = dpop
    return OAuthAuthorizer(
        configuration: config,
        tokenStorage: tokenStorage, urlValidator: MockURLValidator(), discoveryClient: discovery,
        tokenEndpointClient: tokenClient, clientRegistrar: MockClientRegistrar(),
        authCodeFlow: MockAuthCodeFlow())
}

/// Runs `body` and returns the `OAuthAuthorizationError` it throws.
private func authorizationError(_ body: () async throws -> Void) async -> OAuthAuthorizationError? {
    do {
        try await body()
    } catch let error as OAuthAuthorizationError {
        return error
    } catch {
        Issue.record("Unexpected error: \(error)")
        return nil
    }
    Issue.record("No error thrown")
    return nil
}

private func dpopTokenClient(_ token: String = "dpop-token") -> MockTokenClient {
    let client = MockTokenClient()
    client.tokenResponse = OAuthTokenResponse(
        accessToken: token, tokenType: "DPoP", expiresIn: 3600, scope: nil, refreshToken: nil)
    return client
}

@Suite("DPoP proofs")
struct DPoPProofTests {
    let signer = DPoPProofSigner(configuration: .ephemeral())

    @Test("A proof is an ES256 dpop+jwt signed by the key in its jwk header")
    func structure() async throws {
        let proof = try await DecodedProof(
            signer.proof(
                method: "post", url: URL(string: "HTTPS://MCP.example.com/mcp?tenant=a#frag")!,
                accessToken: "token-1", server: .resourceServer))
        #expect(proof.header["typ"] as? String == "dpop+jwt")
        #expect(proof.header["alg"] as? String == "ES256")
        #expect(proof.jwk["kty"] == "EC")
        #expect(proof.jwk["crv"] == "P-256")
        #expect(proof.jwk["d"] == nil)
        #expect(try proof.verifies())

        #expect(proof.claims["htm"] as? String == "POST")
        #expect(proof.claims["htu"] as? String == "https://mcp.example.com/mcp")
        #expect(proof.claims["ath"] as? String == accessTokenHash("token-1"))
        #expect(proof.claims["nonce"] == nil)
        let issuedAt = try #require(proof.claims["iat"] as? Int)
        #expect(abs(Double(issuedAt) - Date().timeIntervalSince1970) < 5)
        #expect((proof.claims["jti"] as? String)?.isEmpty == false)
    }

    @Test("Every proof has a new jti; a token request proof has no ath")
    func freshProofs() async throws {
        let first = try await DecodedProof(
            signer.proof(method: "POST", url: tokenEndpoint, accessToken: nil, server: .authorizationServer))
        let second = try await DecodedProof(
            signer.proof(method: "POST", url: tokenEndpoint, accessToken: nil, server: .authorizationServer))
        #expect(first.claims["jti"] as? String != second.claims["jti"] as? String)
        #expect(first.claims["ath"] == nil)
    }

    @Test("Nonces apply per origin and per server kind")
    func nonces() async throws {
        signer.recordNonce(
            from: ["dpop-nonce": "n-rs"], for: URL(string: "https://mcp.example.com/other")!,
            server: .resourceServer)
        func nonce(_ url: URL, _ server: DPoPProofSigner.ServerKind) async throws -> String? {
            try await DecodedProof(signer.proof(method: "GET", url: url, accessToken: nil, server: server))
                .claims["nonce"] as? String
        }
        #expect(try await nonce(endpoint, .resourceServer) == "n-rs")
        #expect(try await nonce(URL(string: "https://MCP.EXAMPLE.COM:443/v2")!, .resourceServer) == "n-rs")
        #expect(try await nonce(endpoint, .authorizationServer) == nil)
        #expect(try await nonce(URL(string: "https://mcp.example.com:8443/mcp")!, .resourceServer) == nil)

        // Recording under an explicit default port matches the implicit-port origin and vice versa.
        signer.recordNonce(
            from: ["DPoP-Nonce": "n-port443"], for: URL(string: "https://redirect.example.com:443/v2")!,
            server: .resourceServer)
        #expect(try await nonce(URL(string: "https://redirect.example.com/mcp")!, .resourceServer) == "n-port443")
        signer.recordNonce(
            from: ["DPoP-Nonce": "n-port80"], for: URL(string: "http://127.0.0.1:80/v2")!,
            server: .resourceServer)
        #expect(try await nonce(URL(string: "http://127.0.0.1/mcp")!, .resourceServer) == "n-port80")
    }

    @Test("Nonces can be recorded and read from several tasks at once")
    func concurrentNonces() async throws {
        let signer = self.signer
        @Sendable func server(_ number: Int) -> URL { URL(string: "https://server-\(number).example.com/mcp")! }
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<200 {
                group.addTask {
                    signer.setNonce("n-\(index)", for: server(index % 4), server: .resourceServer)
                    _ = signer.nonce(for: server((index + 1) % 4), server: .resourceServer)
                }
            }
        }
        // Each origin keeps one of the nonces recorded for it.
        for number in 0..<4 {
            let nonce = try #require(signer.nonce(for: server(number), server: .resourceServer))
            let index = try #require(Int(nonce.dropFirst("n-".count)))
            #expect(index % 4 == number)
        }
    }

    @Test("htu drops user information")
    func targetDropsUserInfo() async throws {
        let proof = try await DecodedProof(
            signer.proof(
                method: "POST", url: URL(string: "https://user:secret@mcp.example.com/mcp?a=1")!,
                accessToken: nil, server: .resourceServer))
        #expect(proof.claims["htu"] as? String == "https://mcp.example.com/mcp")
    }

    // 2100-01-01T00:00:00Z: past 2038-01-19, where a 32-bit `Int` such as
    // watchOS's overflows.
    @Test("A proof made after 2038-01-19 carries its iat as an Int64 JSON number")
    func issuedAtAfter2038() async throws {
        let compact = try await signer.proof(
            method: "POST", url: endpoint, accessToken: nil, server: .resourceServer,
            now: Date(timeIntervalSince1970: 4_102_444_800))
        let parts = compact.split(separator: ".").map(String.init)
        try #require(parts.count == 3)
        let claims = try #require(DecodedProof.decode(parts[1]))
        struct IssuedAt: Decodable { let iat: Int64 }
        #expect(try JSONDecoder().decode(IssuedAt.self, from: claims).iat == 4_102_444_800)
        #expect(String(decoding: claims, as: UTF8.self).contains(#""iat":4102444800"#))
    }

    // The error's value is the TimeInterval, not the Date: describing a NaN
    // date traps on Linux.
    @Test("A clock without an Int64 NumericDate fails the proof", arguments: [TimeInterval.infinity, .nan, 1e19])
    func clockWithoutNumericDate(seconds: TimeInterval) async {
        await #expect {
            _ = try await signer.proof(
                method: "POST", url: endpoint, accessToken: nil, server: .resourceServer,
                now: Date(timeIntervalSince1970: seconds))
        } throws: { error in
            guard case .invalidValue(let value, _) = error as? EncodingError else { return false }
            return value is TimeInterval
        }
    }

    /// Signs with a key it holds, as a hardware-backed key would: it
    /// suspends before it signs, and throws `failure` when set.
    struct ExternalKey: OAuthSigningKey {
        struct KeyUnavailable: Error {}

        let wrapped = P256.Signing.PrivateKey()
        let signatures = Counter()
        var fails = false
        var publicKey: P256.Signing.PublicKey { wrapped.publicKey }
        func signature(for data: Data) async throws -> P256.Signing.ECDSASignature {
            await Task.yield()
            if fails { throw KeyUnavailable() }
            signatures.increment()
            return try wrapped.signature(for: data)
        }
    }

    final class Counter: Sendable {
        private let count = Mutex(0)
        var value: Int { count.withLock { $0 } }
        func increment() { count.withLock { $0 += 1 } }
    }

    @Test("A key that signs asynchronously signs proofs and names the thumbprint")
    func externalKey() async throws {
        let key = ExternalKey()
        let configuration = OAuthConfiguration.DPoP(key: key)
        let signer = DPoPProofSigner(configuration: configuration)
        let proof = try await DecodedProof(
            signer.proof(method: "POST", url: endpoint, accessToken: nil, server: .resourceServer))
        #expect(try proof.verifies())
        #expect(key.signatures.value == 1)
        #expect(proof.jwk == DPoPProofSigner.jwk(of: key.wrapped.publicKey))
        #expect(configuration.keyThumbprint == DPoPProofSigner.thumbprint(of: key.wrapped.publicKey))
        #expect(signer.thumbprint == configuration.keyThumbprint)
    }

    @Test("A signing error fails the request")
    func signingErrorFailsRequest() async throws {
        let dpop = OAuthConfiguration.DPoP(key: ExternalKey(fails: true))
        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "bound", tokenType: "DPoP", expiresAt: nil, scopes: [], authorizationServer: nil,
                refreshToken: nil, keyThumbprint: dpop.keyThumbprint), for: endpoint)
        let authorizer = dpopAuthorizer(dpop: dpop, tokenStorage: storage)
        await #expect(throws: ExternalKey.KeyUnavailable.self) {
            try await authorizer.authorizationHeaders(for: endpoint, method: "POST")
        }

        // Through the transport: the request fails with the key's error and
        // is not sent.
        let key = UUID().uuidString
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IsolatedMockURLProtocol.self]
        configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
        let sent = Recorder<URLRequest>()
        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            await sent.append(request)
            return (HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!, Data())
        }
        let transport = HTTPClientTransport(
            endpoint: endpoint, configuration: configuration, opensStandaloneStream: false, authorizer: authorizer)
        try await transport.connect()
        await #expect {
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        } throws: { error in
            guard case .transportError(let underlying) = error as? MCPError else { return false }
            return underlying is ExternalKey.KeyUnavailable
        }
        #expect(await sent.values.isEmpty)
        await transport.disconnect()
    }

    @Test("HTTPChallengeResult static members")
    func challengeResultStaticMembers() {
        #expect(HTTPChallengeResult.retry == HTTPChallengeResult(shouldRetry: true, isDPoPNonceRetry: false))
        #expect(
            HTTPChallengeResult.retryWithDPoPNonce == HTTPChallengeResult(shouldRetry: true, isDPoPNonceRetry: true))
        #expect(HTTPChallengeResult.unhandled == HTTPChallengeResult(shouldRetry: false, isDPoPNonceRetry: false))
        #expect(HTTPChallengeResult(shouldRetry: false, isDPoPNonceRetry: true) == .unhandled)
    }

    @Test("A challenge's description and mirror name no header value and no sent token")
    func challengeDescriptionIsRedacted() {
        let challenge = HTTPAuthorizationChallenge(
            statusCode: 401,
            headers: ["WWW-Authenticate": #"Bearer error="invalid_token""#, "DPoP-Nonce": "nonce-value"],
            endpoint: URL(string: "https://user:password@mcp.example.com/mcp?key=query-secret#frag-secret")!,
            operationKey: "tools/call", sentAuthorization: "Bearer secret")
        // dump(_:) and debuggers read the mirror, not the description.
        var dumped = ""
        dump(challenge, to: &dumped)
        let mirror = Mirror(reflecting: challenge)
        #expect(mirror.children.map(\.label) == ["statusCode", "endpoint", "operationKey", "headers"])
        let mirrored = mirror.children.map { "\($0.label ?? ""): \($0.value)" }.joined(separator: "\n")
        for text in [String(describing: challenge), String(reflecting: challenge), "\(challenge)", dumped, mirrored] {
            #expect(!text.contains("secret"), "\(text)")
            #expect(!text.contains("invalid_token"), "\(text)")
            #expect(!text.contains("nonce-value"), "\(text)")
            #expect(!text.contains("password"), "\(text)")
            #expect(text.contains("WWW-Authenticate"), "\(text)")
            #expect(text.contains("DPoP-Nonce"), "\(text)")
            #expect(text.contains("401"), "\(text)")
            #expect(text.contains("tools/call"), "\(text)")
        }
        // The values stay readable from the properties.
        #expect(challenge.value(forHeader: "www-authenticate") == #"Bearer error="invalid_token""#)
        #expect(challenge.sentAuthorization == "Bearer secret")
    }

    @Test("The thumbprint is the RFC 7638 hash of the canonical JWK")
    func thumbprint() throws {
        let configuration = OAuthConfiguration.DPoP.ephemeral()
        let jwk = DPoPProofSigner.jwk(of: configuration.key.publicKey)
        let canonical = #"{"crv":"P-256","kty":"EC","x":"\#(jwk["x"]!)","y":"\#(jwk["y"]!)"}"#
        let expected = Data(SHA256.hash(data: Data(canonical.utf8))).base64URLEncodedString()
        #expect(configuration.keyThumbprint == expected)
        #expect(DPoPProofSigner(configuration: configuration).thumbprint == expected)
        #expect(expected.count == 43)
    }

    @Test("The DPoP challenge parses alongside Bearer")
    func challenge() {
        let parser = WWWAuthenticateParser()
        let headers = [
            "www-authenticate":
                #"Bearer realm="mcp", DPoP error="use_dpop_nonce", error_description="Resource server requires nonce in DPoP proof""#
        ]
        let dpop = parser.parseChallenge(scheme: "dpop", from: headers)
        #expect(dpop?.error == "use_dpop_nonce")
        #expect(dpop?.errorDescription == "Resource server requires nonce in DPoP proof")
        #expect(parser.parseBearer(from: headers)?.parameters == ["realm": "mcp"])
        #expect(parser.parseChallenge(scheme: "Basic", from: headers) == nil)
    }

    @Test("DPoP.ephemeral() generates distinct key thumbprints on successive calls")
    func ephemeralGeneratesDistinctKeys() {
        let first = OAuthConfiguration.DPoP.ephemeral()
        let second = OAuthConfiguration.DPoP.ephemeral()
        #expect(first.keyThumbprint != second.keyThumbprint)
    }
}

@Suite("HTTPAuthorizationChallenge")
struct HTTPAuthorizationChallengeTests {
    private let endpoint = URL(string: "https://mcp.example.com/mcp")!

    @Test("Parses Bearer-only WWW-Authenticate challenge")
    func bearerOnly() {
        let challenge = HTTPAuthorizationChallenge(
            statusCode: 401,
            headers: [
                "WWW-Authenticate":
                    #"Bearer resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource", scope="files:read files:write", error="insufficient_scope", error_description="Need write scope""#
            ],
            endpoint: endpoint
        )
        #expect(challenge.bearerChallenge?.resourceMetadataURL
            == URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource"))
        #expect(challenge.bearerChallenge?.scopes == ["files:read", "files:write"])
        #expect(challenge.bearerChallenge?.error == "insufficient_scope")
        #expect(challenge.bearerChallenge?.errorDescription == "Need write scope")
        #expect(challenge.dpopChallenge == nil)
    }

    @Test("Parses DPoP-only WWW-Authenticate challenge")
    func dpopOnly() {
        let challenge = HTTPAuthorizationChallenge(
            statusCode: 401,
            headers: [
                "WWW-Authenticate":
                    #"DPoP algs="ES256", error="use_dpop_nonce", error_description="Nonce required""#
            ],
            endpoint: endpoint
        )
        #expect(challenge.bearerChallenge == nil)
        #expect(challenge.dpopChallenge?.parameters["algs"] == "ES256")
        #expect(challenge.dpopChallenge?.error == "use_dpop_nonce")
        #expect(challenge.dpopChallenge?.errorDescription == "Nonce required")
    }

    @Test("Parses both Bearer and DPoP in one header")
    func bearerAndDPoPInOneHeader() {
        let challenge = HTTPAuthorizationChallenge(
            statusCode: 401,
            headers: ["WWW-Authenticate": #"Bearer realm="a", DPoP algs="ES256""#],
            endpoint: endpoint
        )
        #expect(challenge.bearerChallenge?.parameters == ["realm": "a"])
        #expect(challenge.dpopChallenge?.parameters == ["algs": "ES256"])
    }

    @Test("Parses Bearer and DPoP joined by comma as HTTPURLResponse joins two header fields")
    func bearerAndDPoPJoinedByComma() {
        let challenge = HTTPAuthorizationChallenge(
            statusCode: 401,
            headers: [
                "WWW-Authenticate":
                    #"Bearer realm="mcp", error="invalid_token", DPoP error="use_dpop_nonce", algs="ES256""#
            ],
            endpoint: endpoint
        )
        #expect(challenge.bearerChallenge?.parameters == ["realm": "mcp", "error": "invalid_token"])
        #expect(challenge.dpopChallenge?.parameters == ["error": "use_dpop_nonce", "algs": "ES256"])
    }

    @Test("Matches WWW-Authenticate header name case-insensitively")
    func caseInsensitiveHeaderName() {
        let challenge = HTTPAuthorizationChallenge(
            statusCode: 401,
            headers: ["www-authenticate": #"Bearer REALM="mcp", DPoP ERROR="use_dpop_nonce""#],
            endpoint: endpoint
        )
        #expect(challenge.bearerChallenge?.parameters == ["realm": "mcp"])
        #expect(challenge.dpopChallenge?.error == "use_dpop_nonce")
    }

    @Test("Unescapes quoted-string values with backslash escapes")
    func quotedValuesWithEscapes() {
        let challenge = HTTPAuthorizationChallenge(
            statusCode: 401,
            headers: [
                "WWW-Authenticate":
                    #"Bearer error="invalid_token", error_description="quoted \"value\" with \\ slash""#
            ],
            endpoint: endpoint
        )
        #expect(challenge.bearerChallenge?.error == "invalid_token")
        #expect(challenge.bearerChallenge?.errorDescription == #"quoted "value" with \ slash"#)
    }

    @Test("Returns nil when WWW-Authenticate header is absent")
    func missingHeader() {
        let challenge = HTTPAuthorizationChallenge(
            statusCode: 401,
            headers: ["Content-Type": "application/json"],
            endpoint: endpoint
        )
        #expect(challenge.bearerChallenge == nil)
        #expect(challenge.dpopChallenge == nil)
    }

    @Test("Returns nil when WWW-Authenticate contains only another scheme")
    func anotherSchemeOnly() {
        let challenge = HTTPAuthorizationChallenge(
            statusCode: 401,
            headers: ["WWW-Authenticate": #"Basic realm="mcp""#],
            endpoint: endpoint
        )
        #expect(challenge.bearerChallenge == nil)
        #expect(challenge.dpopChallenge == nil)
    }

    @Test("Description and mirror redact header values even when parsed challenges are present")
    func descriptionStillRedactsHeaderValues() {
        let challenge = HTTPAuthorizationChallenge(
            statusCode: 401,
            headers: [
                "WWW-Authenticate":
                    #"Bearer error="invalid_token", error_description="peer-secret-text", DPoP error="use_dpop_nonce""#
            ],
            endpoint: endpoint
        )
        #expect(challenge.bearerChallenge?.errorDescription == "peer-secret-text")
        #expect(challenge.dpopChallenge?.error == "use_dpop_nonce")

        var dumped = ""
        dump(challenge, to: &dumped)
        for text in [String(describing: challenge), String(reflecting: challenge), dumped] {
            #expect(!text.contains("peer-secret-text"), "\(text)")
            #expect(!text.contains("invalid_token"), "\(text)")
            #expect(!text.contains("use_dpop_nonce"), "\(text)")
            #expect(text.contains("WWW-Authenticate"), "\(text)")
        }
    }
}

/// Reads a vendor `vendor_nonce` error as `use_dpop_nonce`, and `use_dpop_nonce`
/// as `invalid_token`.
private struct VendorNonceParser: WWWAuthenticateParsing {
    func parseBearer(from headers: [String: String]) -> OAuthChallenge? {
        WWWAuthenticateParser().parseBearer(from: headers)
    }

    func parseChallenge(scheme: String, from headers: [String: String]) -> OAuthChallenge? {
        guard let challenge = WWWAuthenticateParser().parseChallenge(scheme: scheme, from: headers)
        else { return nil }
        var parameters = challenge.parameters
        switch challenge.error {
        case "vendor_nonce": parameters["error"] = OAuthErrorCode.useDPoPNonce
        case OAuthErrorCode.useDPoPNonce: parameters["error"] = "invalid_token"
        default: break
        }
        return OAuthChallenge(parameters: parameters)
    }
}

private func vendorNonceAuthorizer(
    maximumAuthorizationAttempts: Int = 3, tokenClient: MockTokenClient
) -> OAuthAuthorizer {
    var config = OAuthConfiguration.clientCredentials(authentication: .publicClient(clientID: "client"))
    config.authorizationLimits = .init(maximumAuthorizationAttempts: maximumAuthorizationAttempts)
    config.dpop = .ephemeral()
    return OAuthAuthorizer(
        configuration: config,
        challengeParser: VendorNonceParser(), urlValidator: MockURLValidator(),
        discoveryClient: MockDiscoveryClient(), tokenEndpointClient: tokenClient,
        clientRegistrar: MockClientRegistrar(), authCodeFlow: MockAuthCodeFlow())
}

@Suite("DPoP authorizer")
struct DPoPAuthorizerTests {
    @Test("A DPoP token is presented with the DPoP scheme and a proof for the request")
    func presentsBoundToken() async throws {
        let tokenClient = dpopTokenClient()
        let authorizer = dpopAuthorizer(tokenClient: tokenClient)
        #expect(try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, session: .shared))
        #expect(tokenClient.capturedDPoP != nil)

        let headers = try await authorizer.authorizationHeaders(for: endpoint, method: "GET")
        #expect(headers[HTTPHeaderName.authorization] == "DPoP dpop-token")
        let proof = try DecodedProof(try #require(headers[HTTPHeaderName.dpop]))
        #expect(proof.claims["htm"] as? String == "GET")
        #expect(proof.claims["htu"] as? String == endpoint.absoluteString)
        #expect(proof.claims["ath"] as? String == accessTokenHash("dpop-token"))
    }

    @Test("The stored token records the key thumbprint")
    func storesThumbprint() async throws {
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let storage = InMemoryOAuthTokenStorage()
        let authorizer = dpopAuthorizer(dpop: dpop, tokenStorage: storage, tokenClient: dpopTokenClient())
        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, session: .shared)
        let token = try #require(storage.load(for: endpoint))
        #expect(token.isDPoPBound)
        #expect(token.keyThumbprint == dpop.keyThumbprint)
    }

    @Test("A Bearer answer is a downgrade: Bearer scheme, no proof")
    func bearerDowngrade() async throws {
        let authorizer = dpopAuthorizer(tokenClient: MockTokenClient())
        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, session: .shared)
        let headers = try await authorizer.authorizationHeaders(for: endpoint, method: "POST")
        #expect(headers == [HTTPHeaderName.authorization: "Bearer mock-access-token"])
    }

    @Test("A Bearer answer for a resource that requires DPoP fails with dpopRequired")
    func bearerForDPoPResource() async {
        let discovery = MockDiscoveryClient()
        discovery.protectedResourceMetadataResult.dpopBoundAccessTokensRequired = true
        let storage = InMemoryOAuthTokenStorage()
        let tokenClient = MockTokenClient()
        let authorizer = dpopAuthorizer(tokenStorage: storage, discovery: discovery, tokenClient: tokenClient)
        let error = await authorizationError {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, session: .shared)
        }
        #expect(error?.code == .dpopRequired)
        #expect(tokenClient.requestCallCount == 1)
        #expect(storage.load(for: endpoint) == nil)
    }

    @Test("A refresh that returns Bearer for a DPoP-required resource falls back to a full grant")
    func refreshBearerForDPoPResourceFallsBackToFullGrant() async throws {
        final class RefreshThenGrantClient: OAuthTokenRequesting, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var grants: [String] = []
            var grantTokenType = "DPoP"

            func request(
                parameters: inout [String: String], endpoint: URL, issuer: String?,
                authentication: OAuthConfiguration.TokenEndpointAuthentication, dpop: DPoPProofSigner?,
                session: URLSession
            ) async throws -> OAuthTokenResponse {
                let grant = parameters["grant_type"] ?? ""
                lock.withLock { grants.append(grant) }
                let type = grant == "refresh_token" ? "Bearer" : grantTokenType
                return OAuthTokenResponse(
                    accessToken: "token-\(grant)", tokenType: type, expiresIn: 3600, scope: nil, refreshToken: nil)
            }
        }

        let discovery = MockDiscoveryClient()
        discovery.protectedResourceMetadataResult.dpopBoundAccessTokensRequired = true
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let storage = InMemoryOAuthTokenStorage()
        storage.save(
            OAuthAccessToken(
                value: "stale", tokenType: "DPoP", expiresAt: nil, scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!, refreshToken: "rt-1",
                keyThumbprint: dpop.keyThumbprint), for: endpoint)
        let tokenClient = RefreshThenGrantClient()
        let authorizer = dpopAuthorizer(dpop: dpop, tokenStorage: storage, discovery: discovery, tokenClient: tokenClient)

        let retried = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, session: .shared)
        #expect(retried)
        #expect(tokenClient.grants == ["refresh_token", "client_credentials"])
        #expect(storage.load(for: endpoint)?.value == "token-client_credentials")
        #expect(storage.load(for: endpoint)?.isDPoPBound == true)

        // When the full grant also returns Bearer, the stale refresh token is still cleared.
        storage.save(
            OAuthAccessToken(
                value: "stale-2", tokenType: "DPoP", expiresAt: nil, scopes: [],
                authorizationServer: URL(string: "https://auth.example.com")!, refreshToken: "rt-2",
                keyThumbprint: dpop.keyThumbprint), for: endpoint)
        tokenClient.grantTokenType = "Bearer"
        let error = await authorizationError {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, session: .shared)
        }
        #expect(error?.errorDescription == OAuthAuthorizationError.dpopRequired.errorDescription)
        #expect(storage.load(for: endpoint) == nil)
    }

    @Test("A stored token bound to another key is discarded")
    func otherKey() async throws {
        let storage = InMemoryOAuthTokenStorage()
        storage.save(OAuthAccessToken(
            value: "old", tokenType: "DPoP", expiresAt: nil, scopes: [], authorizationServer: nil,
            refreshToken: nil, keyThumbprint: "another-key"), for: endpoint)
        let authorizer = dpopAuthorizer(tokenStorage: storage)
        #expect(try await authorizer.authorizationHeaders(for: endpoint, method: "POST").isEmpty)
        #expect(storage.load(for: endpoint) == nil)
    }

    /// Returns `first` from the first `load(for:)` and `later` afterwards, as a
    /// storage that a challenge saves `later` into meanwhile.
    private final class ReplacedTokenStorage: OAuthTokenStorage {
        private struct State {
            var loads = 0
            var cleared = 0
            var token: OAuthAccessToken?
        }
        private let state: Mutex<State>
        private let first: OAuthAccessToken
        var clears: Int { state.withLock { $0.cleared } }

        init(first: OAuthAccessToken, later: OAuthAccessToken) {
            self.first = first
            state = Mutex(State(token: later))
        }

        func save(_ token: OAuthAccessToken, for resource: URL) { state.withLock { $0.token = token } }
        func load(for resource: URL) -> OAuthAccessToken? {
            state.withLock { state in
                state.loads += 1
                return state.loads == 1 ? first : state.token
            }
        }
        func clear(for resource: URL) {
            state.withLock { state in
                state.cleared += 1
                state.token = nil
            }
        }
    }

    @Test("A token saved after the inspected one was loaded is not discarded")
    func otherKeyReplacedMeanwhile() async throws {
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let storage = ReplacedTokenStorage(
            first: OAuthAccessToken(
                value: "old", tokenType: "DPoP", expiresAt: nil, scopes: [], authorizationServer: nil,
                refreshToken: nil, keyThumbprint: "another-key"),
            later: OAuthAccessToken(
                value: "new", tokenType: "DPoP", expiresAt: nil, scopes: [], authorizationServer: nil,
                refreshToken: nil, keyThumbprint: dpop.keyThumbprint))
        let authorizer = dpopAuthorizer(dpop: dpop, tokenStorage: storage)
        #expect(try await authorizer.authorizationHeaders(for: endpoint, method: "POST").isEmpty)
        #expect(storage.clears == 0)
        #expect(storage.load(for: endpoint)?.value == "new")
        #expect(
            try await authorizer.authorizationHeaders(for: endpoint, method: "POST")[HTTPHeaderName.authorization]
                == "DPoP new")
    }

    @Test("Without DPoP configured, a DPoP-bound stored token is discarded")
    func boundTokenWithoutDPoP() async throws {
        let storage = InMemoryOAuthTokenStorage()
        storage.save(OAuthAccessToken(
            value: "old", tokenType: "DPoP", expiresAt: nil, scopes: [], authorizationServer: nil,
            refreshToken: nil, keyThumbprint: "k"), for: endpoint)
        let authorizer = dpopAuthorizer(dpop: nil, tokenStorage: storage)
        #expect(try await authorizer.authorizationHeaders(for: endpoint, method: "POST").isEmpty)
    }

    @Test("An expired token bound to another key is discarded")
    func expiredTokenOfOtherKey() async throws {
        let storage = InMemoryOAuthTokenStorage()
        storage.save(OAuthAccessToken(
            value: "old", tokenType: "DPoP", expiresAt: Date().addingTimeInterval(-60), scopes: [],
            authorizationServer: nil, refreshToken: "rt-other-key", keyThumbprint: "another-key"), for: endpoint)
        let authorizer = dpopAuthorizer(tokenStorage: storage)
        #expect(try await authorizer.authorizationHeaders(for: endpoint, method: "POST").isEmpty)
        #expect(storage.load(for: endpoint) == nil)
    }

    @Test("The refresh token of a token bound to another key is not used (RFC 9449 section 5)")
    func refreshTokenOfOtherKey() async throws {
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let storage = InMemoryOAuthTokenStorage()
        storage.save(OAuthAccessToken(
            value: "old", tokenType: "DPoP", expiresAt: Date().addingTimeInterval(-60), scopes: [],
            authorizationServer: URL(string: "https://auth.example.com")!, refreshToken: "rt-other-key",
            keyThumbprint: "another-key"), for: endpoint)
        let tokenClient = dpopTokenClient()
        let authorizer = dpopAuthorizer(dpop: dpop, tokenStorage: storage, tokenClient: tokenClient)
        #expect(try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, session: .shared))
        #expect(tokenClient.requestCallCount == 1)
        #expect(tokenClient.capturedParameters?[OAuthParameterName.grantType] == OAuthGrantTypeValue.clientCredentials)
        #expect(tokenClient.capturedParameters?[OAuthParameterName.refreshToken] == nil)
        let token = try #require(storage.load(for: endpoint))
        #expect(token.value == "dpop-token")
        #expect(token.keyThumbprint == dpop.keyThumbprint)
    }

    @Test("A DPoP-bound token is refreshed with a proof of its key and stays bound to it")
    func refreshBoundToken() async throws {
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let storage = InMemoryOAuthTokenStorage()
        storage.save(OAuthAccessToken(
            value: "old", tokenType: "DPoP", expiresAt: Date().addingTimeInterval(-60), scopes: [],
            authorizationServer: URL(string: "https://auth.example.com")!, refreshToken: "rt-1",
            keyThumbprint: dpop.keyThumbprint), for: endpoint)
        let tokenClient = dpopTokenClient("refreshed")
        let authorizer = dpopAuthorizer(dpop: dpop, tokenStorage: storage, tokenClient: tokenClient)
        let result = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, operationKey: nil,
            sentAuthorization: "DPoP old", session: .shared)
        #expect(result == .retry)
        #expect(tokenClient.requestCallCount == 1)
        #expect(tokenClient.capturedParameters?[OAuthParameterName.grantType] == OAuthGrantTypeValue.refreshToken)
        #expect(tokenClient.capturedParameters?[OAuthParameterName.refreshToken] == "rt-1")
        #expect(tokenClient.capturedDPoP?.thumbprint == dpop.keyThumbprint)

        let token = try #require(storage.load(for: endpoint))
        #expect(token.value == "refreshed")
        #expect(token.isDPoPBound)
        #expect(token.keyThumbprint == dpop.keyThumbprint)
        #expect(token.refreshToken == "rt-1")
        let headers = try await authorizer.authorizationHeaders(for: endpoint, method: "POST")
        #expect(headers[HTTPHeaderName.authorization] == "DPoP refreshed")
        let proof = try DecodedProof(try #require(headers[HTTPHeaderName.dpop]))
        #expect(proof.claims["ath"] as? String == accessTokenHash("refreshed"))
    }

    @Test("use_dpop_nonce for a token bound to another key is not a nonce retry")
    func resourceNonceForOtherKey() async throws {
        let storage = InMemoryOAuthTokenStorage()
        storage.save(OAuthAccessToken(
            value: "old", tokenType: "DPoP", expiresAt: nil, scopes: [], authorizationServer: nil,
            refreshToken: nil, keyThumbprint: "another-key"), for: endpoint)
        let tokenClient = dpopTokenClient()
        let authorizer = dpopAuthorizer(tokenStorage: storage, tokenClient: tokenClient)
        let result = try await authorizer.handleChallenge(
            statusCode: 401,
            headers: ["WWW-Authenticate": #"DPoP error="use_dpop_nonce""#, "DPoP-Nonce": "rs-nonce-1"],
            endpoint: endpoint, operationKey: nil, sentAuthorization: "DPoP old", session: .shared)
        #expect(result == .retry)
        #expect(tokenClient.requestCallCount == 1)
        #expect(storage.load(for: endpoint)?.value == "dpop-token")
    }

    @Test("Of a Bearer and a DPoP challenge, the one for the scheme the request used is answered")
    func dualSchemeStepUp() async throws {
        // RFC 9449 §7.2: the error is in the challenge of the scheme used.
        func stepUp(sent scheme: String, tokenType: OAuthAccessToken.TokenType, challenge: String) async throws -> Set<String>? {
            let dpop = OAuthConfiguration.DPoP.ephemeral()
            let storage = InMemoryOAuthTokenStorage()
            storage.save(OAuthAccessToken(
                value: "old", tokenType: tokenType, expiresAt: nil, scopes: ["read"],
                authorizationServer: nil, refreshToken: nil,
                keyThumbprint: tokenType == .dpop ? dpop.keyThumbprint : nil), for: endpoint)
            let tokenClient = dpopTokenClient()
            let authorizer = dpopAuthorizer(dpop: dpop, tokenStorage: storage, tokenClient: tokenClient)
            let result = try await authorizer.handleChallenge(
                statusCode: 403, headers: ["WWW-Authenticate": challenge], endpoint: endpoint,
                operationKey: nil, sentAuthorization: "\(scheme) old", session: .shared)
            guard result.shouldRetry else { return nil }
            return tokenClient.capturedParameters?[OAuthParameterName.scope].map {
                Set($0.split(separator: " ").map(String.init))
            }
        }

        #expect(
            try await stepUp(
                sent: "DPoP", tokenType: "DPoP",
                challenge: #"Bearer realm="mcp", DPoP error="insufficient_scope", scope="read write""#)
                == ["read", "write"])
        // A Bearer token (a downgrade) gets its error in the Bearer challenge.
        #expect(
            try await stepUp(
                sent: "Bearer", tokenType: "Bearer",
                challenge: #"Bearer error="insufficient_scope", scope="read write", DPoP algs="ES256""#)
                == ["read", "write"])
    }

    @Test("The resource_metadata of the other challenge is used when the answered one has none")
    func dualSchemeResourceMetadata() async throws {
        func candidate(_ challenge: String) async throws -> URL? {
            let discovery = MockDiscoveryClient()
            let authorizer = dpopAuthorizer(discovery: discovery, tokenClient: dpopTokenClient())
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: ["WWW-Authenticate": challenge], endpoint: endpoint,
                operationKey: nil, sentAuthorization: "DPoP old", session: .shared)
            return discovery.lastProtectedResourceMetadataCandidates.first
        }

        #expect(
            try await candidate(
                #"Bearer resource_metadata="https://mcp.example.com/bearer", DPoP error="invalid_token", resource_metadata="https://mcp.example.com/dpop""#)
                == URL(string: "https://mcp.example.com/dpop"))
        #expect(
            try await candidate(#"Bearer resource_metadata="https://mcp.example.com/bearer", DPoP error="invalid_token""#)
                == URL(string: "https://mcp.example.com/bearer"))
    }

    @Test("use_dpop_nonce from the resource keeps the token and retries with the nonce")
    func resourceNonce() async throws {
        let tokenClient = dpopTokenClient()
        let authorizer = dpopAuthorizer(tokenClient: tokenClient)
        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, session: .shared)
        #expect(tokenClient.requestCallCount == 1)

        let challenge = [
            "WWW-Authenticate": #"DPoP error="use_dpop_nonce", error_description="nonce required""#,
            "DPoP-Nonce": "rs-nonce-1",
        ]
        #expect(try await authorizer.handleChallenge(
            statusCode: 401, headers: challenge, endpoint: endpoint, session: .shared))
        #expect(tokenClient.requestCallCount == 1)

        let headers = try await authorizer.authorizationHeaders(for: endpoint, method: "POST")
        #expect(headers[HTTPHeaderName.authorization] == "DPoP dpop-token")
        let proof = try DecodedProof(try #require(headers[HTTPHeaderName.dpop]))
        #expect(proof.claims["nonce"] as? String == "rs-nonce-1")
    }

    @Test("A nonce in any response is kept for the origin the request was sent to")
    func responseNonce() async throws {
        let authorizer = dpopAuthorizer(tokenClient: dpopTokenClient())
        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, session: .shared)
        let other = URL(string: "https://edge.example.com/mcp")!
        await authorizer.didReceiveResponse(headers: ["dpop-nonce": "edge-nonce"], for: other)

        func nonce(_ url: URL) async throws -> String? {
            let headers = try await authorizer.authorizationHeaders(for: url, method: "POST")
            return try DecodedProof(try #require(headers[HTTPHeaderName.dpop])).claims["nonce"] as? String
        }
        // The other origin's nonce is not used for the endpoint's origin.
        #expect(try await nonce(endpoint) == nil)
        await authorizer.didReceiveResponse(
            headers: ["dpop-nonce": "mcp-nonce"], for: URL(string: "https://mcp.example.com/other")!)
        #expect(try await nonce(endpoint) == "mcp-nonce")
        // The token belongs to the endpoint's resource: no token, and no
        // proof, for a request to another origin, which the metadata (naming
        // no resource) leaves to the endpoint's server alone.
        await #expect {
            try await authorizer.authorizationHeaders(for: other, method: "POST")
        } throws: { ($0 as? OAuthAuthorizationError)?.code == .protectedResourceMismatch }
    }

    @Test("token_type is trimmed once: a padded DPoP answer is stored as DPoP-bound")
    func paddedTokenType() async throws {
        let decoded = try JSONDecoder().decode(
            OAuthTokenResponse.self,
            from: Data(#"{"access_token":"t","token_type":" DPoP\n"}"#.utf8))
        #expect(decoded.tokenType == "DPoP")

        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = decoded
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let storage = InMemoryOAuthTokenStorage()
        let authorizer = dpopAuthorizer(dpop: dpop, tokenStorage: storage, tokenClient: tokenClient)
        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, session: .shared)
        let token = try #require(storage.load(for: endpoint))
        #expect(token.isDPoPBound)
        #expect(token.keyThumbprint == dpop.keyThumbprint)
    }

    @Test("use_dpop_nonce without a token acquires one")
    func resourceNonceWithoutToken() async throws {
        let tokenClient = dpopTokenClient()
        let authorizer = dpopAuthorizer(tokenClient: tokenClient)
        let challenge = [
            "WWW-Authenticate": #"DPoP error="use_dpop_nonce""#, "DPoP-Nonce": "rs-nonce-1",
        ]
        #expect(try await authorizer.handleChallenge(
            statusCode: 401, headers: challenge, endpoint: endpoint, session: .shared))
        #expect(tokenClient.requestCallCount == 1)
        let proof = try DecodedProof(
            try #require(try await authorizer.authorizationHeaders(for: endpoint, method: "POST")[HTTPHeaderName.dpop]))
        #expect(proof.claims["nonce"] as? String == "rs-nonce-1")
    }

    @Test("Whether a challenge is a nonce retry is read with the authorizer's challenge parser")
    func nonceRetryUsesChallengeParser() async throws {
        let tokenClient = dpopTokenClient()
        let authorizer = vendorNonceAuthorizer(tokenClient: tokenClient)
        _ = try await authorizer.handleChallenge(
            statusCode: 401, headers: headers401, endpoint: endpoint, session: .shared)
        #expect(tokenClient.requestCallCount == 1)

        func challenge(_ error: String) async throws -> HTTPChallengeResult {
            try await authorizer.handleChallenge(
                statusCode: 401,
                headers: ["WWW-Authenticate": "DPoP error=\"\(error)\"", "DPoP-Nonce": "rs-nonce-1"],
                endpoint: endpoint, operationKey: nil, sentAuthorization: "DPoP dpop-token", session: .shared)
        }
        #expect(try await challenge("vendor_nonce") == .retryWithDPoPNonce)
        #expect(tokenClient.requestCallCount == 1)
        // The parser reads it as invalid_token: the token is replaced.
        #expect(try await challenge("use_dpop_nonce") == .retry)
        #expect(tokenClient.requestCallCount == 2)
    }

    @Test("use_dpop_nonce without a token is not a nonce retry")
    func resourceNonceWithoutTokenIsNotNonceRetry() async throws {
        let tokenClient = dpopTokenClient()
        let authorizer = dpopAuthorizer(tokenClient: tokenClient)
        let result = try await authorizer.handleChallenge(
            statusCode: 401,
            headers: ["WWW-Authenticate": #"DPoP error="use_dpop_nonce""#, "DPoP-Nonce": "rs-nonce-1"],
            endpoint: endpoint, operationKey: nil, sentAuthorization: nil, session: .shared)
        #expect(result == .retry)
        #expect(tokenClient.requestCallCount == 1)
    }

    @Test("A resource that requires DPoP fails without it")
    func resourceRequiresDPoP() async {
        let discovery = MockDiscoveryClient()
        discovery.protectedResourceMetadataResult.dpopBoundAccessTokensRequired = true
        let tokenClient = MockTokenClient()
        let authorizer = dpopAuthorizer(dpop: nil, discovery: discovery, tokenClient: tokenClient)
        let error = await authorizationError {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, session: .shared)
        }
        guard case .dpopRequired = error else {
            Issue.record("Expected dpopRequired, got \(String(describing: error))")
            return
        }
        #expect(tokenClient.requestCallCount == 0)
    }

    @Test("An authorization server without ES256 proofs fails")
    func algorithmUnsupported() async {
        let discovery = MockDiscoveryClient()
        discovery.authorizationServerMetadataResult.metadata.dpopSigningAlgValuesSupported = ["RS256"]
        let authorizer = dpopAuthorizer(discovery: discovery)
        let error = await authorizationError {
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, session: .shared)
        }
        #expect(error == .makeDPoPAlgorithmUnsupported(supported: ["RS256"]))
    }

    @Test(
        "Concurrent DPoP 401 waiters share cancellation when a narrower token is preserved",
        .timeLimit(.minutes(2)))
    func concurrentDPoP401WaiterSharesCancellationWhenNarrowerTokenPreserved() async throws {
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-read",
                tokenType: .dpop,
                expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client",
                keyThumbprint: dpop.keyThumbprint),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        var config = OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true)
        config.dpop = dpop
        let authorizer = OAuthTestFixtures.authorizer(
            config,
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        // Dual-scheme header (RFC 9449 §7.2): Bearer omits scope while DPoP carries the wider scope.
        let dualSchemeChallenge = [
            "WWW-Authenticate":
                #"Bearer error="invalid_token", DPoP error="invalid_token", scope="files:read files:write""#
        ]
        var entered = delegate.entered.makeAsyncIterator()

        let first = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: dualSchemeChallenge, endpoint: OAuthTestFixtures.endpoint,
                operationKey: nil, sentAuthorization: "DPoP at-read", session: .shared)
        }
        _ = try #require(await entered.next())
        let waiting = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: dualSchemeChallenge, endpoint: OAuthTestFixtures.endpoint,
                operationKey: nil, sentAuthorization: "DPoP at-older", session: .shared)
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
        "A DPoP-required resource failure is shared with narrower 401 waiters without burning the refresh token",
        .timeLimit(.minutes(2)))
    func dpopRequiredFailureIsSharedWithoutBurningRefreshToken() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-bearer",
                expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let mockDiscovery = OAuthTestFixtures.discovery(
            scopesSupported: ["files:read", "files:write", "offline_access"])
        mockDiscovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil,
            authorizationServers: mockDiscovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read", "files:write"],
            dpopBoundAccessTokensRequired: true)
        let gatedDiscovery = OAuthGatedDiscoveryClient(mockDiscovery, gateASMetadataOnce: true)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: gatedDiscovery, tokenClient: tokenClient, storage: storage)

        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        var entered = gatedDiscovery.entered.makeAsyncIterator()

        // Leader (`403 insufficient_scope`) keeps `at-bearer + rt-1` in storage and fails with `dpopRequired`
        // (`scopeUpgradeOnly == true`); the narrower 401 waiter must not spend `rt-1` on a doomed refresh.
        let leader = Task {
            defer { Task { await gatedDiscovery.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write_file", sentAuthorization: "Bearer at-bearer", session: .shared)
        }
        _ = try #require(await entered.next())
        let narrowerWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call read_file", sentAuthorization: "Bearer at-bearer", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await gatedDiscovery.release()

        await #expect(throws: OAuthAuthorizationError.dpopRequired) { _ = try await leader.value }
        await #expect(throws: OAuthAuthorizationError.dpopRequired) { _ = try await narrowerWaiter.value }
        #expect(tokenClient.capturedRequests.isEmpty)
        #expect(storage.load(for: resource)?.refreshToken == "rt-1")
    }

    @Test(
        "A concurrent DPoP use_dpop_nonce waiter still returns retryWithDPoPNonce after an unrelated scope-upgrade cancellation",
        .timeLimit(.minutes(2)))
    func concurrentDPoPNonceWaiterRetriesAfterUnrelatedCancellation() async throws {
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-read",
                tokenType: .dpop,
                expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client",
                keyThumbprint: dpop.keyThumbprint),
            for: resource)
        let delegate = OAuthGatedCancellingDelegate()
        let tokenClient = MockTokenClient()
        var config = OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true)
        config.dpop = dpop
        let authorizer = OAuthTestFixtures.authorizer(
            config,
            discovery: OAuthTestFixtures.discovery(scopesSupported: ["files:read", "files:write", "offline_access"]),
            tokenClient: tokenClient, storage: storage)

        let write401 = ["WWW-Authenticate": #"DPoP scope="files:read files:write""#]
        let nonce401 = [
            "WWW-Authenticate": #"DPoP error="use_dpop_nonce""#,
            "DPoP-Nonce": "fresh-rs-nonce",
        ]
        var entered = delegate.entered.makeAsyncIterator()

        let writeTask = Task {
            defer { Task { await delegate.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write_file", sentAuthorization: "DPoP at-read", session: .shared)
        }
        _ = try #require(await entered.next())

        let nonceWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: nonce401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call read_file", sentAuthorization: "DPoP at-read", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        let writeWaiter = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: write401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write_file", sentAuthorization: "DPoP at-read", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 2 })
        await delegate.release()

        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await writeTask.value }
        #expect(try await nonceWaiter.value == .retryWithDPoPNonce)
        // A second wider waiter queued behind the nonce retry still shares the cancellation without re-prompting.
        await #expect(throws: OAuthGatedCancellingDelegate.Cancelled.self) { _ = try await writeWaiter.value }
        #expect(await delegate.callCount == 1)
    }

    @Test("Pre-discovery DPoP ineligibility from stale cached PRM does not block silent refresh after PRM rollback")
    func preDiscoveryIneligibilityDoesNotLatchTriedRefreshAfterPRMRollback() async throws {
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-bearer",
                expiresAt: Date().addingTimeInterval(3600),
                scopes: ["files:read"],
                authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-1",
                clientID: "my-client"),
            for: resource)
        let discovery = OAuthTestFixtures.discovery(
            scopesSupported: ["files:read", "files:write", "offline_access"])
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read", "files:write"],
            dpopBoundAccessTokensRequired: true)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: discovery, tokenClient: tokenClient, storage: storage)

        // Seed cached PRM (`dpopBoundAccessTokensRequired == true`) and AS metadata via a failing 403.
        let write403 = ["WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write""#]
        await #expect(throws: OAuthAuthorizationError.dpopRequired) {
            _ = try await authorizer.handleChallenge(
                statusCode: 403, headers: write403, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write_file", sentAuthorization: "Bearer at-bearer", session: .shared)
        }
        #expect(storage.load(for: resource)?.refreshToken == "rt-1")

        // Server rolls back `dpop_bound_access_tokens_required` to `false`.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read", "files:write"],
            dpopBoundAccessTokensRequired: false)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-refreshed", tokenType: "Bearer", expiresIn: 3600, scope: "files:read",
            refreshToken: "rt-2")

        // Next 401 sees stale cached PRM pre-discovery (`.ineligible`), fetches updated PRM,
        // and must silently refresh `rt-1` instead of latching `triedRefresh` and re-authorizing.
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: OAuthTestFixtures.challenge, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call read_file", sentAuthorization: "Bearer at-bearer", session: .shared) == .retry)
        #expect(await delegate.capturedURLs.isEmpty)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["refresh_token"])
        #expect(storage.load(for: resource)?.value == "at-refreshed")
    }

    @Test(
        "An empty-scoped Bearer token within its immediate retry window silently upgrades when PRM flips DPoP on",
        .timeLimit(.minutes(2)))
    func dpopFlipWithinImmediateRetryWindowUpgradesBearerWithoutScopePoisoning() async throws {
        let clock = OAuthFakeClock()
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-0", tokenType: .bearer, expiresAt: Date().addingTimeInterval(-60),
                scopes: [], authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-0", clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-bearer", tokenType: "Bearer", expiresIn: 3600, scope: "", refreshToken: "rt-1")
        let discovery = OAuthTestFixtures.discovery(scopesSupported: ["files:read", "offline_access"])
        discovery.authorizationServerMetadataResult.metadata.dpopSigningAlgValuesSupported = ["ES256"]
        var config = OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true)
        config.dpop = dpop
        let authorizer = OAuthTestFixtures.authorizer(
            config, discovery: discovery, tokenClient: tokenClient, storage: storage,
            monotonicNow: { clock.now() })

        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call", sentAuthorization: "Bearer at-0", session: .shared) == .retry)
        #expect(tokenClient.capturedRequests.map { $0.parameters["grant_type"] } == ["refresh_token"])

        // PRM now requires DPoP; the server rejects `at-bearer` inside the 30s retry window.
        discovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil,
            authorizationServers: discovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read"],
            dpopBoundAccessTokensRequired: true)
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-dpop", tokenType: "DPoP", expiresIn: 3600, scope: "", refreshToken: "rt-2")
        let read401DPoP = [
            "WWW-Authenticate": #"DPoP scope="files:read", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=2""#,
        ]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401DPoP, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call", sentAuthorization: "Bearer at-bearer", session: .shared) == .retry)
        #expect(
            tokenClient.capturedRequests.map { $0.parameters["grant_type"] }
                == ["refresh_token", "refresh_token"])
        #expect(storage.load(for: resource)?.tokenType == .dpop)
        #expect(storage.load(for: resource)?.value == "at-dpop")
    }

    @Test(
        "A DPoP flip within the immediate retry window throws dpopRequired without poisoning confirmedRejectedScopes",
        .timeLimit(.minutes(2)))
    func dpopFlipWithinImmediateRetryWindowThrowsDPoPRequiredWithoutPoisoning() async throws {
        let clock = OAuthFakeClock()
        let storage = InMemoryOAuthTokenStorage()
        let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: OAuthTestFixtures.endpoint)
        storage.save(
            OAuthAccessToken(
                value: "at-0", tokenType: .bearer, expiresAt: Date().addingTimeInterval(-60),
                scopes: [], authorizationServer: URL(string: "https://auth.example.com")!,
                refreshToken: "rt-0", clientID: "my-client"),
            for: resource)
        let delegate = OAuthAuthorizationURLCapture()
        let tokenClient = MockTokenClient()
        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-bearer", tokenType: "Bearer", expiresIn: 3600, scope: "", refreshToken: "rt-1")
        let mockDiscovery = OAuthTestFixtures.discovery(
            scopesSupported: ["files:read", "files:write", "offline_access"])
        let gatedDiscovery = OAuthGatedDiscoveryClient(mockDiscovery)
        let authorizer = OAuthTestFixtures.authorizer(
            OAuthTestFixtures.authorizationCode(delegate, requestsOfflineAccess: true),
            discovery: gatedDiscovery, tokenClient: tokenClient, storage: storage,
            monotonicNow: { clock.now() }, emptyGrantRetryWindow: .seconds(30))

        // Arm `refreshedEmptyGrant.immediateRetryDeadline` for `at-bearer`.
        let read401 = ["WWW-Authenticate": #"Bearer scope="files:read""#]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call", sentAuthorization: "Bearer at-0", session: .shared) == .retry)

        // Flip PRM to `dpopBoundAccessTokensRequired = true` and gate the leader's 403 PRM fetch.
        mockDiscovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil,
            authorizationServers: mockDiscovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read", "files:write"],
            dpopBoundAccessTokensRequired: true)
        await gatedDiscovery.armPRMGate()

        var prmEntered = gatedDiscovery.entered.makeAsyncIterator()
        let write403DPoP = [
            "WWW-Authenticate": #"Bearer error="insufficient_scope", scope="files:write", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=2""#,
        ]
        let leaderTask = Task {
            defer { Task { await gatedDiscovery.finishEntered() } }
            return try await authorizer.handleChallenge(
                statusCode: 403, headers: write403DPoP, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call write", sentAuthorization: "Bearer at-bearer", session: .shared)
        }
        _ = try #require(await prmEntered.next())

        let waiterTask = Task {
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call read", sentAuthorization: "Bearer at-bearer", session: .shared)
        }
        #expect(await eventually { authorizer.gate.waiterCount == 1 })
        await gatedDiscovery.release()

        await #expect(throws: OAuthAuthorizationError.dpopRequired) { _ = try await leaderTask.value }
        await #expect(throws: OAuthAuthorizationError.dpopRequired) { _ = try await waiterTask.value }

        // Roll back DPoP requirement and let the 30s immediate retry window elapse.
        mockDiscovery.protectedResourceMetadataResult = DiscoveredProtectedResourceMetadata(
            resource: nil,
            authorizationServers: mockDiscovery.protectedResourceMetadataResult.authorizationServers,
            scopesSupported: ["files:read", "files:write"],
            dpopBoundAccessTokensRequired: false)
        clock.advance(by: .seconds(31))

        tokenClient.tokenResponse = OAuthTokenResponse(
            accessToken: "at-2", tokenType: "Bearer", expiresIn: 3600, scope: "", refreshToken: "rt-2")
        let read401Rollback = [
            "WWW-Authenticate": #"Bearer scope="files:read", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource?v=3""#,
        ]
        #expect(
            try await authorizer.handleChallenge(
                statusCode: 401, headers: read401Rollback, endpoint: OAuthTestFixtures.endpoint,
                operationKey: "tools/call read", sentAuthorization: "Bearer at-bearer", session: .shared) == .retry)
        #expect(
            tokenClient.capturedRequests.map { $0.parameters["grant_type"] }
                == ["refresh_token", "refresh_token"])
    }
}

#if swift(>=6.1)

    private func json(_ url: URL, _ status: Int, _ object: [String: Any], headers: [String: String] = [:])
        throws -> (HTTPURLResponse, Data)
    {
        var fields = headers
        fields["Content-Type"] = "application/json"
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!
        return (response, try JSONSerialization.data(withJSONObject: object))
    }

    @Suite("DPoP token requests", .serialized)
    struct DPoPTokenRequestTests {
        let client = OAuthTokenEndpointClient(urlValidator: OAuthURLPolicy())
        let signer = DPoPProofSigner(configuration: .ephemeral())

        @Test("The token request carries a proof for POST to the token endpoint")
        func proof() async throws {
            let (session, key) = makeIsolatedSession()
            let requests = Recorder<URLRequest>()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                return try json(request.url!, 200, ["access_token": "t", "token_type": "DPoP"])
            }
            var parameters = ["grant_type": "client_credentials"]
            let response = try await client.request(
                parameters: &parameters, endpoint: tokenEndpoint, authentication: .publicClient(clientID: "c"),
                dpop: signer, session: session)
            #expect(response.tokenType == "DPoP")

            let sent = try #require(await requests.values.first)
            let proof = try DecodedProof(try #require(sent.value(forHTTPHeaderField: "DPoP")))
            #expect(proof.claims["htm"] as? String == "POST")
            #expect(proof.claims["htu"] as? String == tokenEndpoint.absoluteString)
            #expect(proof.claims["ath"] == nil)
            #expect(try proof.verifies())
        }

        @Test("use_dpop_nonce is retried once with the server's nonce")
        func nonceRetry() async throws {
            let (session, key) = makeIsolatedSession()
            let requests = Recorder<URLRequest>()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                if await requests.values.count == 1 {
                    return try json(
                        request.url!, 400, ["error": "use_dpop_nonce"], headers: ["DPoP-Nonce": "as-nonce"])
                }
                return try json(request.url!, 200, ["access_token": "t", "token_type": "DPoP"])
            }
            var parameters = ["grant_type": "client_credentials"]
            _ = try await client.request(
                parameters: &parameters, endpoint: tokenEndpoint, authentication: .publicClient(clientID: "c"),
                dpop: signer, session: session)

            let sent = await requests.values
            #expect(sent.count == 2)
            let retry = try DecodedProof(try #require(sent[1].value(forHTTPHeaderField: "DPoP")))
            #expect(retry.claims["nonce"] as? String == "as-nonce")
        }

        @Test("A second use_dpop_nonce fails the request")
        func singleRetry() async throws {
            let (session, key) = makeIsolatedSession()
            let requests = Recorder<URLRequest>()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                return try json(
                    request.url!, 400, ["error": "use_dpop_nonce"],
                    headers: ["DPoP-Nonce": "n-\(await requests.values.count)"])
            }
            var parameters = ["grant_type": "client_credentials"]
            let error = await authorizationError {
                _ = try await client.request(
                    parameters: &parameters, endpoint: tokenEndpoint, authentication: .publicClient(clientID: "c"),
                    dpop: signer, session: session)
            }
            #expect(error == .makeTokenRequestFailed(statusCode: 400, oauthError: "use_dpop_nonce"))
            #expect(await requests.values.count == 2)
        }

        @Test("A DPoP token answering a request without a proof is invalid")
        func unexpectedDPoP() async throws {
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                try json(request.url!, 200, ["access_token": "t", "token_type": "DPoP"])
            }
            var parameters = ["grant_type": "client_credentials"]
            let error = await authorizationError {
                _ = try await client.request(
                    parameters: &parameters, endpoint: tokenEndpoint, authentication: .publicClient(clientID: "c"),
                    session: session)
            }
            guard case .tokenResponseInvalid = error else {
                Issue.record("Expected tokenResponseInvalid, got \(String(describing: error))")
                return
            }
        }
    }

    /// Returns fixed headers and records the requests they were made for.
    private final class RecordingAuthorizer: HTTPClientAuthorizer, Sendable {
        private let recorded = Mutex<[(url: URL, method: String)]>([])
        var requests: [(url: URL, method: String)] { recorded.withLock { $0 } }
        let maximumAuthorizationAttempts = 1
        func prepare(for endpoint: URL, session: URLSession) async throws {}
        func authorizationHeaders(for url: URL, method: String) throws -> [String: String] {
            recorded.withLock { $0.append((url, method)) }
            return ["Authorization": "DPoP t", "DPoP": "proof-for-\(method)"]
        }
        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
            -> HTTPChallengeResult
        { .unhandled }
    }

    /// Accepts every challenge, as an authorizer that has a token and a nonce
    /// does. A `401` `use_dpop_nonce` with a `DPoP-Nonce` header is a nonce
    /// retry (RFC 9449 §9).
    private final class NonceAuthorizer: HTTPClientAuthorizer, Sendable {
        private struct State {
            var challenges = 0
            var responses: [URL] = []
        }
        let maximumAuthorizationAttempts: Int
        private let state = Mutex(State())
        var challenges: Int { state.withLock { $0.challenges } }
        var responses: [URL] { state.withLock { $0.responses } }

        init(maximumAuthorizationAttempts: Int = 5) {
            self.maximumAuthorizationAttempts = maximumAuthorizationAttempts
        }

        func prepare(for endpoint: URL, session: URLSession) async throws {}
        func authorizationHeaders(for url: URL, method: String) throws -> [String: String] {
            ["Authorization": "DPoP t", "DPoP": "proof"]
        }
        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
            -> HTTPChallengeResult
        {
            state.withLock { $0.challenges += 1 }
            let error = challenge.dpopChallenge?.error
            let hasNonce = !(challenge.value(forHeader: "DPoP-Nonce") ?? "").isEmpty
            return challenge.statusCode == 401 && error == "use_dpop_nonce" && hasNonce
                ? .retryWithDPoPNonce : .retry
        }
        func didReceiveResponse(headers: [String: String], for url: URL) async {
            state.withLock { $0.responses.append(url) }
        }
    }

    /// Retries every challenge, and reports each retry as a DPoP nonce retry
    /// or not, whatever the challenge says.
    private final class ClassifyingAuthorizer: HTTPClientAuthorizer, Sendable {
        let maximumAuthorizationAttempts = 1
        let nonceRetry: Bool

        init(nonceRetry: Bool) {
            self.nonceRetry = nonceRetry
        }

        func prepare(for endpoint: URL, session: URLSession) async throws {}
        func authorizationHeaders(for url: URL, method: String) throws -> [String: String] {
            ["Authorization": "DPoP t", "DPoP": "proof"]
        }
        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
            -> HTTPChallengeResult
        {
            HTTPChallengeResult(shouldRetry: true, isDPoPNonceRetry: nonceRetry)
        }
    }

    private func mockSession(
        _ respond: @escaping @Sendable (URLRequest, Int) async -> HTTPURLResponse
    ) async -> (URLSessionConfiguration, Recorder<URLRequest>) {
        let key = UUID().uuidString
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IsolatedMockURLProtocol.self]
        configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
        let sent = Recorder<URLRequest>()
        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            await sent.append(request)
            return (await respond(request, await sent.values.count), Data())
        }
        return (configuration, sent)
    }

    @Suite("DPoP transport", .serialized)
    struct DPoPTransportTests {
        @Test("A resource server's use_dpop_nonce is retried once per request")
        func resourceNonceRetriedOnce() async throws {
            let key = UUID().uuidString
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [IsolatedMockURLProtocol.self]
            configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            let sent = Recorder<URLRequest>()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await sent.append(request)
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 401, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "WWW-Authenticate": #"DPoP error="use_dpop_nonce""#,
                        "DPoP-Nonce": "rs-\(await sent.values.count)",
                    ])!
                return (response, Data())
            }
            let authorizer = NonceAuthorizer()
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false,
                authorizer: authorizer)
            try await transport.connect()
            await #expect(throws: (any Error).self) {
                try await transport.send(
                    Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8))
            }
            #expect(await sent.values.count == 2)
            // The authorizer retries the second nonce challenge too, but it
            // fails the request.
            #expect(authorizer.challenges == 2)
            #expect(authorizer.responses.count == 2)
            await transport.disconnect()
        }

        @Test("use_dpop_nonce without a DPoP-Nonce header uses up an authorization attempt")
        func nonceChallengeWithoutNonce() async throws {
            let (configuration, sent) = await mockSession { request, _ in
                HTTPURLResponse(
                    url: request.url!, statusCode: 401, httpVersion: "HTTP/1.1",
                    headerFields: ["WWW-Authenticate": #"DPoP error="use_dpop_nonce""#])!
            }
            let authorizer = NonceAuthorizer(maximumAuthorizationAttempts: 1)
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false,
                authorizer: authorizer)
            try await transport.connect()
            await #expect(throws: (any Error).self) {
                try await transport.send(
                    Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8))
            }
            #expect(await sent.values.count == 1)
            #expect(authorizer.challenges == 1)
            await transport.disconnect()
        }

        @Test("A retry the authorizer reports as a nonce retry does not use up an authorization attempt")
        func authorizerReportsNonceRetry() async throws {
            let (configuration, sent) = await mockSession { request, count in
                HTTPURLResponse(
                    url: request.url!, statusCode: count == 1 ? 401 : 202, httpVersion: "HTTP/1.1",
                    headerFields: count == 1 ? ["WWW-Authenticate": #"Bearer error="invalid_token""#] : [:])!
            }
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false,
                authorizer: ClassifyingAuthorizer(nonceRetry: true))
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            #expect(await sent.values.count == 2)
            await transport.disconnect()
        }

        @Test("A use_dpop_nonce the authorizer does not report as a nonce retry uses up an attempt")
        func authorizerReportsOrdinaryRetry() async throws {
            let (configuration, sent) = await mockSession { request, count in
                HTTPURLResponse(
                    url: request.url!, statusCode: count == 1 ? 401 : 202, httpVersion: "HTTP/1.1",
                    headerFields: count == 1
                        ? ["WWW-Authenticate": #"DPoP error="use_dpop_nonce""#, "DPoP-Nonce": "n"] : [:])!
            }
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false,
                authorizer: ClassifyingAuthorizer(nonceRetry: false))
            try await transport.connect()
            await #expect(throws: (any Error).self) {
                try await transport.send(
                    Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8))
            }
            #expect(await sent.values.count == 1)
            await transport.disconnect()
        }

        @Test("OAuthAuthorizer's challenge parser decides which challenge is a nonce retry")
        func oauthAuthorizerParserDecidesNonceRetry() async throws {
            let (configuration, sent) = await mockSession { request, count in
                HTTPURLResponse(
                    url: request.url!, statusCode: count == 1 ? 401 : 202, httpVersion: "HTTP/1.1",
                    headerFields: count == 1
                        ? ["WWW-Authenticate": #"DPoP error="vendor_nonce""#, "DPoP-Nonce": "vendor-n"] : [:])!
            }
            let tokenClient = dpopTokenClient()
            let authorizer = vendorNonceAuthorizer(maximumAuthorizationAttempts: 1, tokenClient: tokenClient)
            _ = try await authorizer.handleChallenge(
                statusCode: 401, headers: headers401, endpoint: endpoint, session: .shared)
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false,
                authorizer: authorizer)
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            let requests = await sent.values
            #expect(requests.count == 2)
            let proof = try DecodedProof(
                try #require(requests.last?.value(forHTTPHeaderField: HTTPHeaderName.dpop)))
            #expect(proof.claims["nonce"] as? String == "vendor-n")
            #expect(tokenClient.requestCallCount == 1)
            await transport.disconnect()
        }

        @Test("A nonce retry does not use up an authorization attempt")
        func nonceRetryIsFree() async throws {
            let (configuration, sent) = await mockSession { request, count in
                let headers: [String: String] =
                    switch count {
                    case 1: ["WWW-Authenticate": #"DPoP error="use_dpop_nonce""#, "DPoP-Nonce": "n"]
                    case 2: ["WWW-Authenticate": #"DPoP error="invalid_token""#]
                    default: [:]
                    }
                return HTTPURLResponse(
                    url: request.url!, statusCode: count <= 2 ? 401 : 202, httpVersion: "HTTP/1.1",
                    headerFields: headers)!
            }
            let authorizer = NonceAuthorizer(maximumAuthorizationAttempts: 2)
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false,
                authorizer: authorizer)
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            #expect(await sent.values.count == 3)
            #expect(authorizer.challenges == 2)
            await transport.disconnect()
        }

        @Test("A GET stream's nonce retry does not use up an authorization attempt")
        func getStreamNonceRetryIsFree() async throws {
            let notification = #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#
            let key = UUID().uuidString
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [IsolatedMockURLProtocol.self]
            configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            let gets = Recorder<URLRequest>()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await gets.append(request)
                if await gets.values.count == 1 {
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 401, httpVersion: "HTTP/1.1",
                        headerFields: ["WWW-Authenticate": #"DPoP error="use_dpop_nonce""#, "DPoP-Nonce": "n"])!
                    return (response, Data())
                }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/event-stream"])!
                return (response, Data("data: \(notification)\n\n".utf8))
            }
            let authorizer = NonceAuthorizer(maximumAuthorizationAttempts: 1)
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: true,
                sessionIDWaitTimeout: .milliseconds(10),
                protocolVersion: Version.latestHandshake, authorizer: authorizer)
            try await transport.connect()
            // Without the retry the stream would open only on the next
            // reconnection, after the default 3 s retry interval.
            let first = await outcome(within: .seconds(2)) {
                for try await data in await transport.receive() { return String(decoding: data, as: UTF8.self) }
                return ""
            }
            guard case .returned(let message) = first else {
                Issue.record("The GET stream did not open: \(first)")
                await transport.disconnect()
                return
            }
            #expect(message == notification)
            #expect(authorizer.challenges == 1)
            #expect(await gets.values.prefix(2).allSatisfy { $0.httpMethod == "GET" })
            await transport.disconnect()
        }

        @Test("A GET stream's retry the authorizer reports as a nonce retry does not use up an attempt")
        func getStreamAuthorizerReportsNonceRetry() async throws {
            let (configuration, gets) = await mockSession { request, count in
                count == 1
                    ? HTTPURLResponse(
                        url: request.url!, statusCode: 401, httpVersion: "HTTP/1.1",
                        headerFields: ["WWW-Authenticate": #"Bearer error="invalid_token""#])!
                    : HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/event-stream"])!
            }
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: true,
                sessionIDWaitTimeout: .milliseconds(10),
                protocolVersion: Version.latestHandshake, authorizer: ClassifyingAuthorizer(nonceRetry: true))
            try await transport.connect()
            // Without the retry the stream would open only on the next
            // reconnection, after the default 3 s retry interval.
            let deadline = ContinuousClock.now + .seconds(2)
            while await gets.values.count < 2, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await gets.values.count >= 2)
            #expect(await gets.values.prefix(2).allSatisfy { $0.httpMethod == "GET" })
            await transport.disconnect()
        }

        @Test("Authorization headers are set after requestModifier, for the final URL and method")
        func afterRequestModifier() async throws {
            let key = UUID().uuidString
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [IsolatedMockURLProtocol.self]
            configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            let sent = Recorder<URLRequest>()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await sent.append(request)
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!
                return (response, Data())
            }
            let authorizer = RecordingAuthorizer()
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false,
                authorizer: authorizer,
                requestModifier: { request in
                    request.url = URL(string: "https://mcp.example.com/mcp?tenant=a")!
                    request.setValue("Bearer from-modifier", forHTTPHeaderField: "Authorization")
                })
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            await transport.disconnect()

            #expect(authorizer.requests.first?.url.absoluteString == "https://mcp.example.com/mcp?tenant=a")
            #expect(authorizer.requests.first?.method == "POST")
            let request = try #require(await sent.values.first)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "DPoP t")
            #expect(request.value(forHTTPHeaderField: "DPoP") == "proof-for-POST")
        }
    }

#endif
#endif
