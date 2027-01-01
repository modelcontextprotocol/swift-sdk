import Crypto
import Foundation
import Logging
import Synchronization
import Testing

@testable import MCP

#if canImport(FoundationModels) && !os(tvOS)
    import FoundationModels
#endif
#if HTTPClient && canImport(FoundationNetworking)
    import FoundationNetworking
#endif
#if canImport(Network)
    import Network
#endif
#if canImport(Security)
    import Security
#endif
#if canImport(System)
    import System
#else
    import SystemPackage
#endif

private struct RecordedLogEntry: Sendable {
    let level: Logger.Level
    let message: String
    let metadata: [String: String]
}

private final class RedactionLogRecorder: LogHandler, Sendable {
    var logLevel: Logger.Level {
        get { storage.withLock { $0.logLevel } }
        set { storage.withLock { $0.logLevel = newValue } }
    }

    var metadata: Logger.Metadata {
        get { storage.withLock { $0.metadata } }
        set { storage.withLock { $0.metadata = newValue } }
    }

    private struct State {
        var logLevel: Logger.Level = .trace
        var metadata: Logger.Metadata = [:]
        var entries: [RecordedLogEntry] = []
    }

    private let storage = Mutex(State())

    init(level: Logger.Level = .trace) {
        storage.withLock { $0.logLevel = level }
    }

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { storage.withLock { $0.metadata[key] } }
        set { storage.withLock { $0.metadata[key] = newValue } }
    }

    func log(
        level: Logger.Level,
        message: Logger.Message,
        metadata: Logger.Metadata?,
        source: String,
        file: String,
        function: String,
        line: UInt
    ) {
        storage.withLock { state in
            var merged = state.metadata
            if let metadata {
                merged.merge(metadata) { _, new in new }
            }
            let flat = merged.mapValues { "\($0)" }
            state.entries.append(
                RecordedLogEntry(level: level, message: "\(message)", metadata: flat)
            )
        }
    }

    var entries: [RecordedLogEntry] {
        storage.withLock { $0.entries }
    }

    func containsSubstring(_ needle: String) -> Bool {
        entries.contains { entry in
            entry.message.contains(needle)
                || entry.metadata.values.contains { $0.contains(needle) }
        }
    }
}

private func allRepresentationChannels<T>(of value: T) -> [String] {
    var dumped = ""
    dump(value, to: &dumped)
    let mirror = Mirror(reflecting: value)
    let mirrored = mirror.children.map { "\($0.label ?? ""): \($0.value)" }.joined(separator: "\n")
    return [
        String(describing: value),
        String(reflecting: value),
        "\(value)",
        dumped,
        mirrored,
    ]
}

private struct SecretPayloadError: Error, Sendable {
    let apiKey: String
}

private struct ThirdPartySecretLocalizedError: LocalizedError, Sendable {
    let secret: String
    var errorDescription: String? { "Third-party failure for https://u:\(secret)@secret.example/path?k=\(secret)" }
    var failureReason: String? { "Reason with \(secret)" }
}

private struct UnicodeMessageError: Error, CustomStringConvertible, Sendable {
    let description: String
}

@Suite("Logging and Redaction Tests", .timeLimit(.minutes(2)))
struct LogRedactionTests {
    // MARK: - Credential & Payload-Bearing Type Redaction (L6)

    @Test("HTTPStatusError redacts header values across all description and reflection channels")
    func httpStatusErrorRedaction() {
        let error = HTTPStatusError(
            statusCode: 401,
            headers: [
                "Set-Cookie": "sid=cookie-secret-val",
                "WWW-Authenticate": #"Bearer realm="realm-secret-val""#,
            ],
            isSessionExpired: false
        )
        for text in allRepresentationChannels(of: error) {
            #expect(!text.contains("cookie-secret-val"), "\(text)")
            #expect(!text.contains("realm-secret-val"), "\(text)")
            #expect(text.contains("401"), "\(text)")
            #expect(text.contains("Set-Cookie"), "\(text)")
            #expect(text.contains("WWW-Authenticate"), "\(text)")
        }
        #expect(error.value(forHeader: "set-cookie") == "sid=cookie-secret-val")
    }

    @Test("OAuthAccessToken redacts token value, refresh token, and authorization server URL secrets")
    func oauthAccessTokenRedaction() {
        let token = OAuthAccessToken(
            value: "access-token-secret-xyz",
            tokenType: .dpop,
            expiresAt: Date(timeIntervalSince1970: 1_800_000_000),
            scopes: ["mcp:read", "mcp:write"],
            authorizationServer: URL(string: "https://user:as-pass-secret@auth.example.com/issuer?k=as-query-secret#as-frag-secret")!,
            refreshToken: "refresh-token-secret-xyz",
            clientID: "https://u:cimd-token-pass@client.example.com/meta.json?k=cimd-token-query#cimd-frag",
            keyThumbprint: "jkt-thumbprint"
        )
        for text in allRepresentationChannels(of: token) {
            #expect(!text.contains("access-token-secret-xyz"), "\(text)")
            #expect(!text.contains("refresh-token-secret-xyz"), "\(text)")
            #expect(!text.contains("as-pass-secret"), "\(text)")
            #expect(!text.contains("as-query-secret"), "\(text)")
            #expect(!text.contains("as-frag-secret"), "\(text)")
            #expect(!text.contains("cimd-token-pass"), "\(text)")
            #expect(!text.contains("cimd-token-query"), "\(text)")
            #expect(!text.contains("cimd-frag"), "\(text)")
            #expect(text.contains("DPoP"), "\(text)")
            #expect(text.contains("https://client.example.com/meta.json"), "\(text)")
            #expect(text.contains("jkt-thumbprint"), "\(text)")
            #expect(text.contains("https://auth.example.com/issuer"), "\(text)")
        }
        #expect(token.value == "access-token-secret-xyz")
        #expect(token.refreshToken == "refresh-token-secret-xyz")

        // Optional nil fields, non-finite dates, and out-of-range finite dates format cleanly without trapping.
        for extremeInterval in [TimeInterval.nan, .infinity, -.infinity, 1e21, 1e300, -1e300, TimeInterval(Int64.max)] {
            let extremeToken = OAuthAccessToken(
                value: "minimal-secret",
                expiresAt: Date(timeIntervalSinceReferenceDate: extremeInterval),
                authorizationServer: nil,
                refreshToken: nil,
                clientID: "plain-client"
            )
            for text in allRepresentationChannels(of: extremeToken) {
                #expect(!text.contains("minimal-secret"), "\(text)")
                #expect(text.contains("plain-client"), "\(text)")
                #expect(!text.contains("expiresAt: ,"), "\(text)")
                #expect(text.contains("\(extremeInterval)"), "\(text)")
            }
            #expect(extremeToken.description.contains("expiresAt: \(extremeInterval),"))
            #expect(extremeToken.description.contains("refreshToken: nil"))
            #expect(extremeToken.description.contains("authorizationServer: nil"))
        }

        // OAuthChallenge redacts raw WWW-Authenticate parameter values and sanitizes parameter names.
        let oauthChallenge = OAuthChallenge(parameters: [
            "resource_metadata": "https://u:rm-pass@auth.example/meta?k=rm-q#rm-frag",
            "error_description": "raw-peer-desc\r\nINJECTED",
            "X-Bad\r\nParam": "raw-param-secret",
        ])
        for text in allRepresentationChannels(of: oauthChallenge) {
            #expect(!text.contains("rm-pass"), "\(text)")
            #expect(!text.contains("rm-q"), "\(text)")
            #expect(!text.contains("rm-frag"), "\(text)")
            #expect(!text.contains("raw-peer-desc"), "\(text)")
            #expect(!text.contains("raw-param-secret"), "\(text)")
            #expect(!text.contains("\r"), "\(text)")
            #expect(text.contains("resource_metadata"), "\(text)")
            #expect(text.contains("error_description"), "\(text)")
            #expect(text.contains("X-Bad??Param"), "\(text)")
        }

        // Peer-controlled scopes, tokenType, and keyThumbprint strip controls and redact URL-shaped scopes.
        let injectedToken = OAuthAccessToken(
            value: "tok-val",
            tokenType: .init(rawValue: "Bearer\r\nFAKE"),
            scopes: ["read\r\n\u{001B}[31m", "https://u:scope-pass@api.example.com/s?k=scope-q"],
            keyThumbprint: "jkt\r\nFAKE"
        )
        for text in allRepresentationChannels(of: injectedToken) {
            #expect(!text.contains("\r"), "\(text)")
            #expect(!text.contains("\u{001B}"), "\(text)")
            #expect(!text.contains("scope-pass"), "\(text)")
            #expect(!text.contains("scope-q"), "\(text)")
            #expect(text.contains("Bearer??FAKE"), "\(text)")
            #expect(text.contains("jkt??FAKE"), "\(text)")
            #expect(text.contains("https://api.example.com/s"), "\(text)")
        }
    }

    #if HTTPClient
    @Test("OAuthConfiguration.TokenEndpointAuthentication redacts client secrets and CIMD URL secrets")
    func tokenEndpointAuthenticationRedaction() {
        let basic = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
            clientID: "basic-client",
            clientSecret: "basic-client-secret-val"
        )
        for text in allRepresentationChannels(of: basic) {
            #expect(!text.contains("basic-client-secret-val"), "\(text)")
            #expect(text.contains("basic-client"), "\(text)")
            #expect(text.contains("client_secret_basic"), "\(text)")
        }

        let post = OAuthConfiguration.TokenEndpointAuthentication.clientSecretPost(
            clientID: "post-client",
            clientSecret: "post-client-secret-val"
        )
        for text in allRepresentationChannels(of: post) {
            #expect(!text.contains("post-client-secret-val"), "\(text)")
            #expect(text.contains("post-client"), "\(text)")
            #expect(text.contains("client_secret_post"), "\(text)")
        }

        let cimdURL = URL(string: "https://u:cimd-pass-secret@client.example.com/meta.json?token=cimd-query-secret#cimd-frag")!
        let cimd = OAuthConfiguration.TokenEndpointAuthentication.clientIDMetadataDocument(cimdURL)
        for text in allRepresentationChannels(of: cimd) {
            #expect(!text.contains("cimd-pass-secret"), "\(text)")
            #expect(!text.contains("cimd-query-secret"), "\(text)")
            #expect(!text.contains("cimd-frag"), "\(text)")
            #expect(text.contains("https://client.example.com/meta.json"), "\(text)")
        }
        #expect(cimd.clientID == cimdURL.absoluteString)

        let jwt = OAuthConfiguration.TokenEndpointAuthentication.privateKeyJWT(
            clientID: "jwt-client",
            key: P256.Signing.PrivateKey()
        )
        for text in allRepresentationChannels(of: jwt) {
            #expect(text.contains("jwt-client"), "\(text)")
            #expect(text.contains("private_key_jwt"), "\(text)")
        }
    }

    @Test("OAuthConfiguration.DPoP redacts its private signing key and exposes only keyThumbprint")
    func dpopConfigurationRedaction() {
        let dpop = OAuthConfiguration.DPoP.ephemeral()
        let thumbprint = dpop.keyThumbprint
        for text in allRepresentationChannels(of: dpop) {
            #expect(text.contains(thumbprint), "\(text)")
            #expect(!text.contains("PrivateKey"), "\(text)")
        }
        #expect(Mirror(reflecting: dpop).children.map(\.label) == ["keyThumbprint"])

        // OAuthConfiguration and EndpointOverrides redact additionalTokenRequestParameters values and URL secrets.
        var oauthConfig = OAuthConfiguration.clientCredentials(
            authentication: .clientSecretPost(clientID: "cfg-client", clientSecret: "cfg-client-secret")
        )
        oauthConfig.authorizationRedirectURI = URL(
            string: "https://u:redir-cfg-pass@app.example.com/cb?k=redir-cfg-q#redir-frag"
        )!
        oauthConfig.endpointOverrides = OAuthConfiguration.EndpointOverrides(
            protectedResourceMetadataURL: URL(string: "https://u:prm-pass@api.example.com/.well-known?k=prm-q")!,
            authorizationServer: URL(string: "https://u:as-cfg-pass@auth.example.com/issuer?k=as-cfg-q")!,
            tokenEndpoint: URL(string: "https://u:tok-cfg-pass@auth.example.com/token?k=tok-cfg-q")!,
            resource: URL(string: "https://u:res-cfg-pass@api.example.com/mcp?k=res-cfg-q")!
        )
        oauthConfig.additionalTokenRequestParameters = [
            "api_key": "extra-param-secret-val",
            "audience": "extra-aud-secret-val",
        ]
        oauthConfig.dpop = dpop
        for text in allRepresentationChannels(of: oauthConfig) + allRepresentationChannels(of: oauthConfig.endpointOverrides) {
            for secret in [
                "cfg-client-secret", "redir-cfg-pass", "redir-cfg-q", "redir-frag",
                "prm-pass", "prm-q", "as-cfg-pass", "as-cfg-q",
                "tok-cfg-pass", "tok-cfg-q", "res-cfg-pass", "res-cfg-q",
                "extra-param-secret-val", "extra-aud-secret-val", "PrivateKey",
            ] {
                #expect(!text.contains(secret), "\(text)")
            }
            #expect(text.contains("https://auth.example.com/token"), "\(text)")
        }
        #expect(oauthConfig.description.contains("api_key"))
        #expect(oauthConfig.description.contains("audience"))
    }

    @Test("OAuthTokenExchange Request and Response redact tokens and resource URL secrets")
    func oauthTokenExchangeRedaction() {
        let request = OAuthTokenExchange.Request(
            subjectToken: "subject-jwt-secret-val",
            subjectTokenType: .idToken,
            requestedTokenType: .idJAG,
            audience: "https://as.example.com",
            resource: URL(string: "https://user:res-pass@mcp.example.com/api?key=res-query-secret#res-frag")!,
            scopes: ["read", "write"]
        )
        for text in allRepresentationChannels(of: request) {
            #expect(!text.contains("subject-jwt-secret-val"), "\(text)")
            #expect(!text.contains("res-pass"), "\(text)")
            #expect(!text.contains("res-query-secret"), "\(text)")
            #expect(!text.contains("res-frag"), "\(text)")
            #expect(text.contains("https://mcp.example.com/api"), "\(text)")
            #expect(text.contains("https://as.example.com"), "\(text)")
        }
        #expect(request.subjectToken == "subject-jwt-secret-val")

        let response = OAuthTokenExchange.Response(
            accessToken: "issued-access-secret-val",
            issuedTokenType: .idJAG,
            tokenType: .bearer,
            expiresIn: .seconds(3600),
            scopes: ["read"],
            refreshToken: "issued-refresh-secret-val"
        )
        for text in allRepresentationChannels(of: response) {
            #expect(!text.contains("issued-access-secret-val"), "\(text)")
            #expect(!text.contains("issued-refresh-secret-val"), "\(text)")
            #expect(text.contains("Bearer"), "\(text)")
        }
        #expect(response.accessToken == "issued-access-secret-val")
        #expect(response.refreshToken == "issued-refresh-secret-val")

        // Audience URL credentials/query/fragment are redacted, and peer Request/Response fields strip control chars and URL-scope secrets.
        let secretAudRequest = OAuthTokenExchange.Request(
            subjectToken: "sub-tok",
            subjectTokenType: .init(rawValue: "https://u:sub-type-pass@types.example/sub?k=sub-type-q"),
            requestedTokenType: .init(rawValue: "urn:req\r\nFAKE"),
            audience: "https://u:aud-pass-secret@as.example.com/issuer?k=aud-query-secret#aud-frag",
            scopes: ["scope\r\nFAKE", "https://u:req-scope-pass@api.example.com/s?k=req-scope-q"]
        )
        for text in allRepresentationChannels(of: secretAudRequest) {
            #expect(!text.contains("aud-pass-secret"), "\(text)")
            #expect(!text.contains("aud-query-secret"), "\(text)")
            #expect(!text.contains("aud-frag"), "\(text)")
            #expect(!text.contains("sub-type-pass"), "\(text)")
            #expect(!text.contains("sub-type-q"), "\(text)")
            #expect(!text.contains("req-scope-pass"), "\(text)")
            #expect(!text.contains("req-scope-q"), "\(text)")
            #expect(!text.contains("\r"), "\(text)")
            #expect(text.contains("https://as.example.com/issuer"), "\(text)")
            #expect(text.contains("https://types.example/sub"), "\(text)")
            #expect(text.contains("https://api.example.com/s"), "\(text)")
            #expect(text.contains("urn:req??FAKE"), "\(text)")
            #expect(text.contains("scope??FAKE"), "\(text)")
        }

        let crlfResponse = OAuthTokenExchange.Response(
            accessToken: "tok",
            issuedTokenType: .init(rawValue: "https://u:iss-type-pass@types.example/iss?k=iss-type-q"),
            tokenType: .init(rawValue: "Bearer\r\nFAKE"),
            scopes: ["read\r\nFAKE", "https://u:resp-scope-pass@api.example.com/r?k=resp-scope-q"]
        )
        for text in allRepresentationChannels(of: crlfResponse) {
            #expect(!text.contains("\r"), "\(text)")
            #expect(!text.contains("iss-type-pass"), "\(text)")
            #expect(!text.contains("iss-type-q"), "\(text)")
            #expect(!text.contains("resp-scope-pass"), "\(text)")
            #expect(!text.contains("resp-scope-q"), "\(text)")
            #expect(text.contains("https://types.example/iss"), "\(text)")
            #expect(text.contains("https://api.example.com/r"), "\(text)")
            #expect(text.contains("Bearer??FAKE"), "\(text)")
            #expect(text.contains("read??FAKE"), "\(text)")
        }

        // EnterpriseIdentityProvider and Endpoint redact endpoint URL secrets and omit allowsLoopbackHTTP.
        let tokenEndpoint = OAuthConfiguration.EnterpriseIdentityProvider.Endpoint.tokenEndpoint(
            URL(string: "https://u:idp-tok-pass@idp.example.com/token?k=idp-tok-q#idp-tok-f")!
        )
        let issuerEndpoint = OAuthConfiguration.EnterpriseIdentityProvider.Endpoint.issuer(
            URL(string: "https://u:idp-iss-pass@idp.example.com/issuer?k=idp-iss-q#idp-iss-f")!
        )
        for ep in [tokenEndpoint, issuerEndpoint] {
            for text in allRepresentationChannels(of: ep) {
                #expect(!text.contains("idp-tok-pass"), "\(text)")
                #expect(!text.contains("idp-tok-q"), "\(text)")
                #expect(!text.contains("idp-tok-f"), "\(text)")
                #expect(!text.contains("idp-iss-pass"), "\(text)")
                #expect(!text.contains("idp-iss-q"), "\(text)")
                #expect(!text.contains("idp-iss-f"), "\(text)")
                #expect(text.contains("https://idp.example.com/"), "\(text)")
            }
        }
        var idp = OAuthConfiguration.EnterpriseIdentityProvider(
            endpoint: tokenEndpoint,
            authentication: .clientSecretPost(clientID: "ent-client", clientSecret: "ent-secret-val")
        )
        idp.allowsLoopbackHTTP = true
        for text in allRepresentationChannels(of: idp) {
            #expect(!text.contains("idp-tok-pass"), "\(text)")
            #expect(!text.contains("idp-tok-q"), "\(text)")
            #expect(!text.contains("ent-secret-val"), "\(text)")
            #expect(!text.contains("allowsLoopbackHTTP"), "\(text)")
            #expect(text.contains("https://idp.example.com/token"), "\(text)")
            #expect(text.contains("ent-client"), "\(text)")
        }
    }
    #endif

    @Test("HTTPRequest and HTTPResponse redact header values, cookies, and raw bodies")
    func httpRequestAndResponseRedaction() {
        let request = HTTPRequest(
            method: "POST",
            headerFields: [
                (name: "Authorization", value: "Bearer req-auth-secret"),
                (name: "Cookie", value: "session=req-cookie-secret"),
                (name: "MCP-Session-Id", value: "req-session-secret"),
            ],
            body: Data("{\"secret\":\"req-body-secret\"}".utf8),
            path: "/mcp?token=req-query-secret#req-frag"
        )
        for text in allRepresentationChannels(of: request) {
            #expect(!text.contains("req-auth-secret"), "\(text)")
            #expect(!text.contains("req-cookie-secret"), "\(text)")
            #expect(!text.contains("req-session-secret"), "\(text)")
            #expect(!text.contains("req-body-secret"), "\(text)")
            #expect(!text.contains("req-query-secret"), "\(text)")
            #expect(!text.contains("req-frag"), "\(text)")
            #expect(text.contains("POST"), "\(text)")
            #expect(text.contains("/mcp"), "\(text)")
            #expect(text.contains("Authorization"), "\(text)")
            #expect(text.contains("Cookie"), "\(text)")
            #expect(text.contains("MCP-Session-Id"), "\(text)")
        }
        #expect(request.value(forHeader: "Authorization") == "Bearer req-auth-secret")
        #expect(request.body == Data("{\"secret\":\"req-body-secret\"}".utf8))

        let response = HTTPResponse.error(
            statusCode: 403,
            .serverError(code: -32000, message: "denied", data: .string("resp-err-data-secret")),
            sessionID: "resp-session-secret",
            headers: [
                "Set-Cookie": "sid=resp-cookie-secret",
                "WWW-Authenticate": #"Bearer error="resp-auth-secret""#,
            ]
        )
        for text in allRepresentationChannels(of: response) {
            #expect(!text.contains("resp-err-data-secret"), "\(text)")
            #expect(!text.contains("resp-session-secret"), "\(text)")
            #expect(!text.contains("resp-cookie-secret"), "\(text)")
            #expect(!text.contains("resp-auth-secret"), "\(text)")
            #expect(text.contains("403"), "\(text)")
            #expect(text.contains("Set-Cookie"), "\(text)")
            #expect(text.contains("WWW-Authenticate"), "\(text)")
        }
        #expect(response.headers["Set-Cookie"] == "sid=resp-cookie-secret")

        // Absolute-form HTTP request target redacts userinfo/query/fragment, and CRLF in method/headers is sanitized.
        let absRequest = HTTPRequest(
            method: "GET\r\nFAKE",
            headers: ["X-Bad\r\nHeader": "hdr-secret"],
            body: nil,
            path: "https://user:abs-pass@mcp.example.com/mcp?api_key=abs-query#abs-frag"
        )
        for text in allRepresentationChannels(of: absRequest) {
            #expect(!text.contains("abs-pass"), "\(text)")
            #expect(!text.contains("abs-query"), "\(text)")
            #expect(!text.contains("abs-frag"), "\(text)")
            #expect(!text.contains("hdr-secret"), "\(text)")
            #expect(!text.contains("\r"), "\(text)")
            #expect(text.contains("https://mcp.example.com/mcp"), "\(text)")
        }

        // Empty and streamed HTTPResponse bodies summarize cleanly without leaking headers.
        let emptyResp = HTTPResponse(statusCode: 204, headers: ["MCP-Session-Id": "empty-sess-secret"], body: .empty)
        #expect(emptyResp.description.contains("body: empty"))
        #expect(!emptyResp.description.contains("empty-sess-secret"))

        let (stream, continuation) = AsyncThrowingStream<Data, any Swift.Error>.makeStream()
        continuation.finish()
        let streamResp = HTTPResponse(statusCode: 200, headers: ["Set-Cookie": "stream-cookie-secret"], body: .stream(stream))
        #expect(streamResp.description.contains("body: stream"))
        #expect(!streamResp.description.contains("stream-cookie-secret"))

        // Non-origin targets redact embedded credentials/payloads; origin-form queries containing URLs keep the path.
        let protoRel = HTTPRequest(method: "GET", headers: [:], path: "//user:proto-rel-secret@host/mcp?token=proto-rel-q")
        for text in allRepresentationChannels(of: protoRel) {
            #expect(!text.contains("proto-rel-secret"), "\(text)")
            #expect(!text.contains("proto-rel-q"), "\(text)")
            #expect(text.contains("<url>"), "\(text)")
        }
        let authorityForm = HTTPRequest(method: "CONNECT", headers: [:], path: "user:auth-form-secret@host:443")
        for text in allRepresentationChannels(of: authorityForm) {
            #expect(!text.contains("auth-form-secret"), "\(text)")
            #expect(text.contains("<url>"), "\(text)")
        }
        let opaqueTarget = HTTPRequest(method: "GET", headers: [:], path: "data:text/plain;base64,U0VDUkVU")
        for text in allRepresentationChannels(of: opaqueTarget) {
            #expect(!text.contains("U0VDUkVU"), "\(text)")
            #expect(text.contains("<url>"), "\(text)")
        }
        let urlInQuery = HTTPRequest(method: "GET", headers: [:], path: "/callback?redirect_uri=https://app.example/cb")
        #expect(urlInQuery.description.contains("path: /callback,"))
        #expect(!urlInQuery.description.contains("app.example"))
        let asteriskForm = HTTPRequest(method: "OPTIONS", headers: [:], path: "*")
        #expect(asteriskForm.description.contains("path: *,"))

        // Combining marks after ?, #, or // cannot bypass path stripping or protocol-relative redaction.
        let combiningQuery = HTTPRequest(method: "GET", headers: [:], path: "/callback?\u{0301}code=comb-q-secret")
        for text in allRepresentationChannels(of: combiningQuery) {
            #expect(!text.contains("comb-q-secret"), "\(text)")
            #expect(text.contains("/callback"), "\(text)")
        }
        let combiningProtoRel = HTTPRequest(method: "GET", headers: [:], path: "//\u{0301}user:comb-p-secret@host/mcp")
        for text in allRepresentationChannels(of: combiningProtoRel) {
            #expect(!text.contains("comb-p-secret"), "\(text)")
            #expect(text.contains("<url>"), "\(text)")
        }
        for trickyPath in [
            "/\\user:bs-secret@host/mcp",
            "/\t/user:tab-secret@host/mcp",
            "/\u{0301}/user:mark-secret@host/mcp",
            "/\u{200B}/user:zwsp-secret@host/mcp",
            "/\u{FEFF}/user:bom-secret@host/mcp",
            "/\u{0085}/user:c1-secret@host/mcp",
            "/\u{00A0}/user:nbsp-secret@host/mcp",
        ] {
            let req = HTTPRequest(method: "GET", headers: [:], path: trickyPath)
            for text in allRepresentationChannels(of: req) {
                #expect(!text.contains("secret"), "\(text)")
                #expect(text.contains("<url>"), "\(text)")
            }
        }
        let nonASCIIOrigin = HTTPRequest(method: "GET", headers: [:], path: "/é/item?token=origin-q")
        #expect(nonASCIIOrigin.description.contains("path: /?/item,"))
        #expect(!nonASCIIOrigin.description.contains("origin-q"))

        // HTTPAuthorizationChallenge sanitizes control characters in operationKey and header names.
        let challenge = HTTPAuthorizationChallenge(
            statusCode: 401,
            headers: ["X-Bad\r\nHeader": "chal-secret"],
            endpoint: URL(string: "https://u:chal-pass@mcp.example.com/mcp?k=chal-q")!,
            operationKey: "tools/call\r\nforged",
            sentAuthorization: "Bearer chal-bearer-secret"
        )
        for text in allRepresentationChannels(of: challenge) {
            #expect(!text.contains("chal-secret"), "\(text)")
            #expect(!text.contains("chal-pass"), "\(text)")
            #expect(!text.contains("chal-q"), "\(text)")
            #expect(!text.contains("chal-bearer-secret"), "\(text)")
            #expect(!text.contains("\r"), "\(text)")
            #expect(text.contains("tools/call??forged"), "\(text)")
            #expect(text.contains("X-Bad??Header"), "\(text)")
        }

        // HTTPValidationContext masks sessionID and sanitizes method and supportedProtocolVersions.
        let valCtx = HTTPValidationContext(
            method: "POST\r\nFAKE",
            sessionID: "live-session-secret-xyz",
            isInitializeRequest: false,
            supportedProtocolVersions: ["2025-11-25", "2026-07-28\r\nFAKE"]
        )
        for text in allRepresentationChannels(of: valCtx) {
            #expect(!text.contains("live-session-secret-xyz"), "\(text)")
            #expect(!text.contains("\r"), "\(text)")
            #expect(text.contains("<redacted>"), "\(text)")
            #expect(text.contains("POST??FAKE"), "\(text)")
            #expect(text.contains("2026-07-28??FAKE"), "\(text)")
        }
        let nilSessionCtx = HTTPValidationContext(method: "GET", sessionID: nil)
        #expect(nilSessionCtx.description.contains("sessionID: nil"))
    }

    @Test("ResultDecodingError omits rawResult across all description and reflection channels")
    func resultDecodingErrorRedaction() {
        let err = ResultDecodingError(
            expectedTypeName: "CallTool.Result",
            rawResult: .object(["secret": .string("decoded-payload-secret-val")]),
            underlyingError: SecretPayloadError(apiKey: "underlying-secret-key")
        )
        for text in allRepresentationChannels(of: err) {
            #expect(!text.contains("decoded-payload-secret-val"), "\(text)")
            #expect(!text.contains("underlying-secret-key"), "\(text)")
            #expect(text.contains("CallTool.Result"), "\(text)")
        }
        #expect(err.rawResult.objectValue?["secret"] == .string("decoded-payload-secret-val"))

        // Genuine NSError with secret userInfo must not dump UserInfo via CustomStringConvertible.
        let nsErr = NSError(
            domain: "com.example.test",
            code: 42,
            userInfo: ["Authorization": "Bearer nserror-userinfo-secret"]
        )
        let nsDecoding = ResultDecodingError(
            expectedTypeName: "ReadResource.Result",
            rawResult: .string("raw-res-secret"),
            underlyingError: nsErr
        )
        for text in allRepresentationChannels(of: nsDecoding) + [LogRedaction.error(nsDecoding)] {
            #expect(!text.contains("nserror-userinfo-secret"), "\(text)")
            #expect(!text.contains("raw-res-secret"), "\(text)")
            #expect(text.contains("com.example.test"), "\(text)")
            #expect(text.contains("42"), "\(text)")
        }

        #if HTTPClient || !canImport(FoundationNetworking)
            // URLError conforms to CustomStringConvertible; the allowlist guard must route it through LogRedaction.error.
            let decURL = URL(string: "https://u:rdec-pass@api.example.com/mcp?k=rdec-q#rdec-frag")!
            let urlUnderlying = URLError(
                .timedOut,
                userInfo: [
                    NSURLErrorFailingURLErrorKey: decURL,
                    NSURLErrorFailingURLStringErrorKey: decURL.absoluteString,
                ]
            )
            let urlDecoding = ResultDecodingError(
                expectedTypeName: "CallTool.Result",
                rawResult: .string("url-raw-secret"),
                underlyingError: urlUnderlying
            )
            for text in allRepresentationChannels(of: urlDecoding) + [urlDecoding.localizedDescription] {
                #expect(!text.contains("rdec-pass"), "\(text)")
                #expect(!text.contains("rdec-q"), "\(text)")
                #expect(!text.contains("rdec-frag"), "\(text)")
                #expect(!text.contains("url-raw-secret"), "\(text)")
                #expect(text.contains("https://api.example.com/mcp"), "\(text)")
                #expect(text.contains("\(URLError.timedOut.rawValue)"), "\(text)")
            }
        #endif

        // LogRedaction.error(ResultDecodingError) must not emit raw DecodingError.Context.debugDescription.
        let rawDecoding = ResultDecodingError(
            expectedTypeName: "CallTool.Result",
            rawResult: .string("raw-peer-secret"),
            underlyingError: DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "Invalid value raw-debug-desc-secret")
            )
        )
        let loggedDecoding = LogRedaction.error(rawDecoding)
        #expect(!loggedDecoding.contains("raw-peer-secret"))
        #expect(!loggedDecoding.contains("raw-debug-desc-secret"))
        #expect(loggedDecoding.contains("DecodingError.dataCorrupted"))

        // DecodingError codingPath and debugDescription sanitize CRLF/ANSI control characters.
        struct DynamicKey: CodingKey {
            let stringValue: String
            let intValue: Int? = nil
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }
        let injectedDecoding = ResultDecodingError(
            expectedTypeName: "CallTool.Result",
            rawResult: .null,
            underlyingError: DecodingError.dataCorrupted(
                .init(
                    codingPath: [DynamicKey(stringValue: "bad\r\nkey")],
                    debugDescription: "bad\r\n\u{001B}[31mvalue"
                )
            )
        )
        for text in [injectedDecoding.description, injectedDecoding.localizedDescription, injectedDecoding.debugDescription] {
            #expect(!text.contains("\r"), "\(text)")
            #expect(!text.contains("\n"), "\(text)")
            #expect(!text.contains("\u{001B}"), "\(text)")
            #expect(text.contains("bad??key"), "\(text)")
        }

        // Nested ResultDecodingError delegates to LogRedaction.error and omits inner rawResult and debugDescription.
        let nestedDecoding = ResultDecodingError(
            expectedTypeName: "Outer.Result",
            rawResult: .string("outer-raw-secret"),
            underlyingError: rawDecoding
        )
        for text in allRepresentationChannels(of: nestedDecoding) + [nestedDecoding.localizedDescription] {
            #expect(!text.contains("outer-raw-secret"), "\(text)")
            #expect(!text.contains("raw-peer-secret"), "\(text)")
            #expect(!text.contains("raw-debug-desc-secret"), "\(text)")
        }

        // User-facing CustomStringConvertible preserves printable non-ASCII Unicode while stripping controls/bidi.
        let unicodeErr = ResultDecodingError(
            expectedTypeName: "R",
            rawResult: .null,
            underlyingError: UnicodeMessageError(description: "L’opération a échoué\r\n\u{202E}日本語")
        )
        #expect(unicodeErr.description.contains("L’opération a échoué"))
        #expect(unicodeErr.description.contains("日本語"))
        #expect(!unicodeErr.description.contains("\r"))
        #expect(!unicodeErr.description.contains("\u{202E}"))
    }

    // MARK: - Error Type Redaction (L3, L4)

    @Test("MCPError redacts URLError userInfo, serverError data, and elicitation URL queries")
    func mcpErrorRedaction() throws {
        #if HTTPClient || !canImport(FoundationNetworking)
            let failingURL = URL(string: "https://user:url-pass-secret@example.com/mcp?api_key=url-query-secret#url-frag")!
            let urlError = URLError(
                .cannotConnectToHost,
                userInfo: [
                    NSURLErrorFailingURLErrorKey: failingURL,
                    NSURLErrorFailingURLStringErrorKey: failingURL.absoluteString,
                    NSLocalizedDescriptionKey: "Failed to connect to https://user:loc-pass-secret@example.com/mcp?k=loc-query",
                ]
            )
            let wrappedURL = MCPError.transportError(urlError)
            for text in allRepresentationChannels(of: wrappedURL)
                + [wrappedURL.localizedDescription, wrappedURL.failureReason ?? ""]
            {
                #expect(!text.contains("url-pass-secret"), "\(text)")
                #expect(!text.contains("url-query-secret"), "\(text)")
                #expect(!text.contains("url-frag"), "\(text)")
                #expect(!text.contains("loc-pass-secret"), "\(text)")
                #expect(!text.contains("loc-query"), "\(text)")
                #expect(text.contains("https://example.com/mcp"), "\(text)")
            }
            // Wire data and encoded JSON-RPC message omit the failing URLError host/path.
            let wireData = "\(wrappedURL.data ?? .null)"
            let wireJSON = String(decoding: try JSONEncoder().encode(wrappedURL), as: UTF8.self)
            for wire in [wireData, wireJSON] {
                #expect(!wire.contains("example.com"), "\(wire)")
                #expect(!wire.contains("url-pass-secret"), "\(wire)")
                #expect(wire.contains("URLError(code: \(URLError.cannotConnectToHost.rawValue))"), "\(wire)")
            }
        #endif

        // Non-URLError transport errors and nested MCPError.transportError also redact cleanly.
        let wrappedSecret = MCPError.transportError(SecretPayloadError(apiKey: "transport-secret-key"))
        for text in allRepresentationChannels(of: wrappedSecret) + [wrappedSecret.localizedDescription] {
            #expect(!text.contains("transport-secret-key"), "\(text)")
            #expect(text.contains("SecretPayloadError"), "\(text)")
        }

        #if HTTPClient || !canImport(FoundationNetworking)
            let nestedURL = MCPError.transportError(wrappedURL)
            for text in allRepresentationChannels(of: nestedURL)
                + [nestedURL.localizedDescription, nestedURL.failureReason ?? ""]
            {
                #expect(!text.contains("url-pass-secret"), "\(text)")
                #expect(!text.contains("url-query-secret"), "\(text)")
                #expect(!text.contains("loc-pass-secret"), "\(text)")
            }
            let nestedWireData = "\(nestedURL.data ?? .null)"
            let nestedWireJSON = String(decoding: try JSONEncoder().encode(nestedURL), as: UTF8.self)
            for wire in [nestedWireData, nestedWireJSON] {
                #expect(!wire.contains("example.com"), "\(wire)")
                #expect(wire.contains("URLError(code: \(URLError.cannotConnectToHost.rawValue))"), "\(wire)")
            }
        #endif

        let serverErr = MCPError.serverError(
            code: -32050,
            message: "custom failure",
            data: .object(["token": .string("server-data-secret-val")])
        )
        for text in allRepresentationChannels(of: serverErr) {
            #expect(!text.contains("server-data-secret-val"), "\(text)")
            #expect(text.contains("custom failure"), "\(text)")
        }

        let elicitationErr = MCPError.urlElicitationRequired(
            message: "Sign in",
            elicitations: [
                URLElicitationInfo(
                    elicitationID: "elicit-1",
                    url: "https://u:elicit-pass@auth.example.com/login?code=elicit-query-secret#elicit-frag",
                    message: "Complete auth"
                )
            ]
        )
        for text in allRepresentationChannels(of: elicitationErr) {
            #expect(!text.contains("elicit-pass"), "\(text)")
            #expect(!text.contains("elicit-query-secret"), "\(text)")
            #expect(!text.contains("elicit-frag"), "\(text)")
        }
        // Interactive UIs still receive the full URL in recoverySuggestion.
        #expect(elicitationErr.recoverySuggestion?.contains("code=elicit-query-secret") == true)

        // Third-party LocalizedError descriptions and failureReasons are never echoed verbatim.
        let thirdParty = MCPError.transportError(ThirdPartySecretLocalizedError(secret: "third-party-loc-secret"))
        for text in allRepresentationChannels(of: thirdParty)
            + [thirdParty.localizedDescription, thirdParty.failureReason ?? "", "\(thirdParty.data ?? .null)"]
        {
            #expect(!text.contains("third-party-loc-secret"), "\(text)")
            #expect(text.contains("ThirdPartySecretLocalizedError"), "\(text)")
        }

        // MCPError.resourceNotFound redacts URL credentials/queries/fragments across ALL channels while preserving wire encoding.
        let resNotFound = MCPError.resourceNotFound(
            uri: "https://user:res-pass-secret@api.example.com/item?token=res-query-secret#res-frag"
        )
        let resMirror = Mirror(reflecting: resNotFound)
        for text in allRepresentationChannels(of: resNotFound)
            + [resNotFound.localizedDescription, LogRedaction.error(resNotFound)]
        {
            #expect(!text.contains("res-pass-secret"), "\(text)")
            #expect(!text.contains("res-query-secret"), "\(text)")
            #expect(!text.contains("res-frag"), "\(text)")
            #expect(text.contains("https://api.example.com/item"), "\(text)")
        }
        // Wire data and Codable round-trip preserve the raw URI for JSON-RPC compatibility.
        #expect(
            resNotFound.data?.objectValue?["uri"]
                == .string("https://user:res-pass-secret@api.example.com/item?token=res-query-secret#res-frag")
        )
        let encodedRes = try JSONEncoder().encode(resNotFound)
        let encodedResJSON = try #require(try JSONSerialization.jsonObject(with: encodedRes) as? [String: Any])
        #expect((encodedResJSON["data"] as? [String: Any])?["uri"] as? String == "https://user:res-pass-secret@api.example.com/item?token=res-query-secret#res-frag")
        let decodedRes = try JSONDecoder().decode(MCPError.self, from: encodedRes)
        #expect(decodedRes == resNotFound)

        // Custom resourceNotFound message preserves printable non-ASCII Unicode while stripping controls/bidi, including when wrapped in transportError.
        let unicodeResNotFound = MCPError.resourceNotFound(
            uri: "https://u:res-wrap-pass@api.example.com/item?k=res-wrap-q",
            message: "L’objet introuvable\r\n\u{202E}"
        )
        #expect(unicodeResNotFound.localizedDescription.contains("L’objet introuvable"))
        #expect(!unicodeResNotFound.localizedDescription.contains("\r"))
        #expect(!unicodeResNotFound.localizedDescription.contains("\u{202E}"))
        let wrappedResNotFound = MCPError.transportError(resNotFound)
        for text in allRepresentationChannels(of: wrappedResNotFound)
            + [wrappedResNotFound.localizedDescription, wrappedResNotFound.failureReason ?? "", "\(wrappedResNotFound.data ?? .null)"]
        {
            #expect(!text.contains("res-pass-secret"), "\(text)")
            #expect(!text.contains("res-query-secret"), "\(text)")
        }
        let wrappedUnicodeRes = MCPError.transportError(unicodeResNotFound)
        #expect(wrappedUnicodeRes.localizedDescription.contains("L’objet introuvable"))

        // Custom resourceNotFound message embedding `uri` redacts it across all channels while keeping Codable round-trip and unrelated prose intact.
        let embeddedURI = "https://user:embed-pass@api.example.com/item?token=embed-q#embed-frag"
        let embeddedResNotFound = MCPError.resourceNotFound(
            uri: embeddedURI,
            message: "Not found: \(embeddedURI)"
        )
        for text in allRepresentationChannels(of: embeddedResNotFound)
            + [embeddedResNotFound.localizedDescription, LogRedaction.error(embeddedResNotFound)]
        {
            #expect(!text.contains("embed-pass"), "\(text)")
            #expect(!text.contains("embed-q"), "\(text)")
            #expect(!text.contains("embed-frag"), "\(text)")
            #expect(text.contains("https://api.example.com/item"), "\(text)")
        }
        let encodedEmbedded = try JSONEncoder().encode(embeddedResNotFound)
        let decodedEmbedded = try JSONDecoder().decode(MCPError.self, from: encodedEmbedded)
        #expect(decodedEmbedded == embeddedResNotFound)

        for prose in [
            "Item #42 not found",
            "Not found: did you check permissions?",
            "Did you mean read/write?",
            "Use HTTP/2?",
            "Contact admin@example.com: denied",
            "Did you contact admin@example.com?",
            "file: missing (see C# #99)",
            "See https://[2001:db8::1]",
            "See [https://[2001:db8::1]].",
        ] {
            let err = MCPError.resourceNotFound(uri: "https://api.example.com/clean", message: prose)
            #expect(err.errorDescription == prose)
            #expect(err.description == "[\(err.code)] \(prose)")
            #expect(err.debugDescription.contains(prose))
            #expect(LogRedaction.error(err).contains(prose))
        }

        // Long run of closing brackets in a peer resourceNotFound message formats in linear time and truncates cleanly.
        let longClosers = "x" + String(repeating: "]", count: 100_000)
        let longCloserErr = MCPError.resourceNotFound(uri: "https://u:p@api.example.com/res?k=1", message: longClosers)
        let longCloserDesc = try #require(longCloserErr.errorDescription)
        #expect(longCloserDesc.hasPrefix("x]]]"))
        #expect(longCloserDesc.hasSuffix("..."))
        #expect(longCloserDesc.unicodeScalars.count == 259)
        #expect(longCloserErr.debugDescription.hasSuffix("..."))
        var dumpedClosers = ""
        dump(longCloserErr, to: &dumpedClosers)
        #expect(dumpedClosers.contains("x]]]"))

        // MCPError.customMirror sanitizes CRLF/ANSI across serverError, urlElicitationRequired, and default arms.
        let injectedServerErr = MCPError.serverError(code: -32050, message: "boom\r\n\u{001B}[31m", data: nil)
        let injectedElicitErr = MCPError.urlElicitationRequired(
            message: "sign in\r\nFAKE",
            elicitations: [.init(elicitationID: "id\r\nFAKE", url: "https://auth.example.com/login", message: "m")]
        )
        for err in [injectedServerErr, injectedElicitErr, MCPError.invalidParams("bad\r\nFAKE")] {
            var dumped = ""
            dump(err, to: &dumped)
            #expect(!dumped.contains("\r"), "\(dumped)")
            #expect(!dumped.contains("\u{001B}"), "\(dumped)")
        }

        #if canImport(Security)
            let storageErr = KeychainOAuthTokenStorage.StorageError(status: errSecParam)
            let wrappedStorage = MCPError.transportError(storageErr)
            #expect(wrappedStorage.localizedDescription.contains(storageErr.description))
            #expect(LogRedaction.error(storageErr) == LogRedaction.peerText(storageErr.description, limit: 512))
        #endif

        // Multi-field customMirror summaries use .struct displayStyle.
        #expect(Mirror(reflecting: serverErr).displayStyle == .struct)
        #if HTTPClient || !canImport(FoundationNetworking)
            #expect(Mirror(reflecting: wrappedURL).displayStyle == .struct)
        #endif
        #expect(Mirror(reflecting: elicitationErr).displayStyle == .struct)
        #expect(resMirror.displayStyle == .struct)
    }

    @Test("LogRedaction.error redacts URLError, DecodingError debugDescription, and arbitrary error fields")
    func logRedactionErrorHelper() {
        #if HTTPClient || !canImport(FoundationNetworking)
            let urlError = URLError(
                .timedOut,
                userInfo: [
                    NSURLErrorFailingURLStringErrorKey: "https://user:pass-secret@api.example.com/v1?key=query-secret#frag-secret"
                ]
            )
            let formattedURL = LogRedaction.error(urlError)
            #expect(!formattedURL.contains("pass-secret"))
            #expect(!formattedURL.contains("query-secret"))
            #expect(!formattedURL.contains("frag-secret"))
            #expect(formattedURL.contains("https://api.example.com/v1"))
        #endif

        let secretErr = SecretPayloadError(apiKey: "arbitrary-secret-payload")
        let formattedSecret = LogRedaction.error(secretErr)
        #expect(!formattedSecret.contains("arbitrary-secret-payload"))
        #expect(formattedSecret == "SecretPayloadError")

        let decodingErr = DecodingError.dataCorrupted(
            DecodingError.Context(
                codingPath: [],
                debugDescription: "Raw JSON contained decoding-secret-value"
            )
        )
        let formattedDecoding = LogRedaction.error(decodingErr)
        #expect(!formattedDecoding.contains("decoding-secret-value"))
        #expect(formattedDecoding.contains("DecodingError.dataCorrupted"))

        let encodingErr = EncodingError.invalidValue(
            "secret-enc-val",
            .init(codingPath: [], debugDescription: "secret-enc-desc")
        )
        let formattedEncoding = LogRedaction.error(encodingErr)
        #expect(!formattedEncoding.contains("secret-enc-val"))
        #expect(!formattedEncoding.contains("secret-enc-desc"))
        #expect(formattedEncoding == "EncodingError.invalidValue")

        #if HTTPClient || !canImport(FoundationNetworking)
            // Arbitrary URLError NSLocalizedDescriptionKey is not echoed, while SDK OAuthRedirectGuard messages are kept.
            let arbitraryLocURL = URLError(
                .cannotConnectToHost,
                userInfo: [NSLocalizedDescriptionKey: "Proxy error https://u:proxy-secret@proxy.local/?k=1"]
            )
            let formattedProxy = LogRedaction.error(arbitraryLocURL)
            #expect(!formattedProxy.contains("proxy-secret"))
            #expect(formattedProxy == "URLError(code: \(URLError.cannotConnectToHost.rawValue))")
        #endif

        #if HTTPClient
            let oauthTimeout = OAuthFetchLimits.timedOutError(after: .seconds(5))
            #expect(LogRedaction.error(oauthTimeout).contains("timed out"))
        #endif

        // Genuine NSError logs domain and code without userInfo, and Cocoa/POSIX domains map consistently.
        let nsError = NSError(domain: "com.example.net", code: 503, userInfo: ["token": "ns-secret"])
        let formattedNS = LogRedaction.error(nsError)
        #expect(formattedNS == "NSError(domain: com.example.net, code: 503)")
        #expect(!formattedNS.contains("ns-secret"))

        let nsCocoaError = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileNoSuchFile.rawValue, userInfo: ["token": "nscocoa-secret"])
        #expect(LogRedaction.error(nsCocoaError) == "CocoaError(\(CocoaError.fileNoSuchFile.rawValue))")

        let nsPosixError = NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXErrorCode.ECONNRESET.rawValue), userInfo: ["token": "nsposix-secret"])
        #expect(LogRedaction.error(nsPosixError) == "POSIXError(\(POSIXErrorCode.ECONNRESET.rawValue))")

        // POSIXError and CocoaError preserve numeric error codes without leaking userInfo.
        let posixErr = POSIXError(.ECONNRESET, userInfo: ["token": "posix-secret"])
        let formattedPOSIX = LogRedaction.error(posixErr)
        #expect(formattedPOSIX == "POSIXError(\(POSIXErrorCode.ECONNRESET.rawValue))")
        #expect(!formattedPOSIX.contains("posix-secret"))

        let cocoaErr = CocoaError(.fileNoSuchFile, userInfo: ["token": "cocoa-secret"])
        let formattedCocoa = LogRedaction.error(cocoaErr)
        #expect(formattedCocoa == "CocoaError(\(CocoaError.fileNoSuchFile.rawValue))")
        #expect(!formattedCocoa.contains("cocoa-secret"))

        // Unknown third-party LocalizedError falls back to its type name without echoing errorDescription.
        let thirdPartyErr = ThirdPartySecretLocalizedError(secret: "loc-helper-secret")
        let formattedThirdParty = LogRedaction.error(thirdPartyErr)
        #expect(formattedThirdParty == "ThirdPartySecretLocalizedError")
        #expect(!formattedThirdParty.contains("loc-helper-secret"))

        // Errno, RequestTimeoutError, and NWError arms of LogRedaction.error.
        let formattedErrno = LogRedaction.error(Errno.connectionReset)
        #expect(formattedErrno == "Errno(\(Errno.connectionReset.rawValue))")

        let timeoutErr = RequestTimeoutError(
            method: "tools/call\r\nFAKE",
            requestID: .string("req\r\nFAKE"),
            timeout: .seconds(5)
        )
        let formattedTimeout = LogRedaction.error(timeoutErr)
        #expect(formattedTimeout.contains("tools/call??FAKE"))
        #expect(formattedTimeout.contains("req??FAKE"))
        #expect(!formattedTimeout.contains("\r"))
        #expect(!formattedTimeout.contains("\n"))

        #if canImport(Network)
            let nwErr = NWError.posix(.ECONNRESET)
            let formattedNW = LogRedaction.error(nwErr)
            #expect(formattedNW.contains("\(POSIXErrorCode.ECONNRESET.rawValue)"))
        #endif

        #if canImport(FoundationModels) && !os(tvOS)
            if #available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *) {
                let schemaErr = GenerationSchema.JSONSchemaError(
                    pointer: "/properties/filter/allOf",
                    reason: .unsupportedKeyword,
                    message: "allOf with more than one schema is not supported\r\nFAKE"
                )
                let formattedSchema = LogRedaction.error(schemaErr)
                #expect(formattedSchema.contains("JSONSchemaError(unsupportedKeyword)"))
                #expect(formattedSchema.contains("/properties/filter/allOf"))
                #expect(formattedSchema.contains("allOf with more than one schema"))
                #expect(!formattedSchema.contains("\r"))
            }
        #endif

        // urlString, url, and OAuthURLPolicy.redacted handle empty, idempotent <url>, opaque, empty-host, and unparseable URLs safely.
        #expect(LogRedaction.urlString("") == "")
        #expect(LogRedaction.urlString("<url>") == "<url>")
        #expect(LogRedaction.urlString("user:secret@example.com/path?token=1") == "<url>")
        #expect(LogRedaction.urlString("data:text/plain;base64,U0VDUkVU") == "<url>")
        #expect(LogRedaction.urlString("not a url with secret=123") == "<url>")
        #expect(LogRedaction.urlString("file:///Users/alice/.ssh/id_rsa") == "<url>")
        #expect(LogRedaction.urlString("file://localhost/Users/alice/.ssh/id_rsa") == "<url>")
        #expect(LogRedaction.urlString("FILE://localhost/Users/alice/.ssh/id_rsa") == "<url>")
        #expect(LogRedaction.urlString("https:///secret/path?token=1") == "<url>")
        #expect(LogRedaction.urlString("https://user:pass@") == "<url>")
        for opaqueOrHostless in [
            "data:text/plain;base64,U0VDUkVU",
            "mailto:secret@example.com",
            "file:///Users/alice/.ssh/id_rsa",
            "file://localhost/Users/alice/.ssh/id_rsa",
            "https:///secret/path?token=1",
        ] {
            let url = URL(string: opaqueOrHostless)!
            #expect(LogRedaction.url(url) == "<url>", "LogRedaction.url(\(opaqueOrHostless))")
            #expect(OAuthURLPolicy.redacted(url) == "<url>", "OAuthURLPolicy.redacted(\(opaqueOrHostless))")
        }

        // urlIfPresent and clientID sanitize non-URLs and redact protocol-relative/opaque/userinfo/file URLs (including email usernames, leading whitespace, and combining marks), while keeping URNs and plain emails.
        #expect(LogRedaction.urlIfPresent("plain\r\nFAKE") == "plain??FAKE")
        for redactedInput in [
            "//u:pass@host/cb?code=secret",
            " //sk_live_secret@host/mcp",
            "\u{007F}//sk_live_secret@host/mcp",
            "\\\\user@host/mcp",
            "/\\user@host/mcp",
            "\\/sk_live_secret@evil.example",
            "/\t/token@evil.example",
            "data:text/plain;base64,U0VDUkVU",
            " data:text/plain;base64,U0VDUkVU",
            "\u{FEFF}data:text/plain;base64,U0VDUkVU",
            "da\tta:text/plain;base64,U0VDUkVU",
            "data:\u{0301}text/plain;base64,U0VDUkVU",
            "file:/Users/alice/.ssh/id_rsa",
            "fi\tle:/Users/alice/.ssh/id_rsa",
            "javascript:alert(1)",
            "blob:https://example.com/secret-id",
            "user:pass@host/path",
            "sk_live_secret@host/mcp",
            "sk_live_secret@api.example.com/users/@me",
            "sk_live_secret@proxy.example.com:8443",
            "sk_live_secret@[2001:db8::1]",
            "user%3Apass@host/mcp",
            "alice@corp.example:s3cr3t@api.example.com/mcp",
            "user:pass@\u{0301}host/path",
            "host/path?\u{0301}token=secret",
        ] {
            #expect(LogRedaction.urlIfPresent(redactedInput) == "<url>", "urlIfPresent(\(redactedInput))")
            #expect(LogRedaction.clientID(redactedInput) == "<url>", "clientID(\(redactedInput))")
        }
        #expect(LogRedaction.urlIfPresent("https://\u{0301}u:pass@host") == "https://host")
        #expect(LogRedaction.clientID("https://\u{0301}u:pass@host") == "https://host")
        #expect(LogRedaction.urlIfPresent("urn:ietf:params:oauth:token-type:access_token") == "urn:ietf:params:oauth:token-type:access_token")
        #expect(LogRedaction.urlIfPresent("alice@example.com") == "alice@example.com")
        #expect(LogRedaction.urlIfPresent("@scope/pkg") == "@scope/pkg")
        #expect(LogRedaction.urlIfPresent("org/repo@v1.2.3") == "org/repo@v1.2.3")

        // sortedHeaderNames sanitizes header keys and breaks case-only ties deterministically.
        #expect(
            LogRedaction.sortedHeaderNames(of: ["x-foo": "2", "X-Foo": "1", "X-Bad\r\nHdr": "3"])
                == ["X-Bad??Hdr", "X-Foo", "x-foo"]
        )

        // displayText and peerText boundary, truncation, fast-path, and C1/bidi edge cases.
        #expect(
            LogRedaction.displayText(
                "L’erreur\r\n\u{001B}\u{007F}\u{0080}\u{009F}\u{00A0}\u{061C}\u{200E}\u{200F}\u{2028}\u{2029}\u{202E}\u{2066}\u{2069}日本語"
            ) == "L’erreur??????\u{00A0}????????日本語"
        )
        #expect(LogRedaction.displayText("", limit: 0) == "")
        #expect(LogRedaction.displayText("x", limit: 0) == "...")
        #expect(LogRedaction.displayText("x", limit: -1) == "...")
        #expect(LogRedaction.displayText("abcd", limit: 4) == "abcd")
        #expect(LogRedaction.displayText("abcde", limit: 4) == "abcd...")
        // Multi-byte UTF-8 where utf8.count > limit but unicodeScalars.count == limit must not add "...".
        #expect(LogRedaction.displayText("éééé", limit: 4) == "éééé")
        #expect(LogRedaction.displayText("ééééé", limit: 4) == "éééé...")
        #expect(MCPRequestHeaders.sanitized("", limit: 0) == "")
        #expect(MCPRequestHeaders.sanitized("x", limit: 0) == "...")
        #expect(MCPRequestHeaders.sanitized("abcd", limit: 4) == "abcd")
        #expect(MCPRequestHeaders.sanitized("éééé", limit: 4) == "????")
        #expect(MCPRequestHeaders.sanitized("\u{001F} ~\u{007F}", limit: 4) == "? ~?")

        // peerText truncates long inputs cleanly without scanning past limit.
        let longText = String(repeating: "a", count: 200)
        #expect(LogRedaction.peerText(longText, limit: 16) == String(repeating: "a", count: 16) + "...")
    }

    @Test("OAuthAuthorizationError omits CSRF state tokens and redacts URLs across all channels")
    func oauthAuthorizationErrorRedaction() {
        #if HTTPClient
            // extractCode must not store CSRF state tokens on state mismatch.
            let flow = AuthorizationCodeFlow()
            let redirectURI = URL(string: "https://app.example.com/callback")!
            let callback = URL(string: "https://app.example.com/callback?code=c1&state=actual-csrf-secret")!
            do {
                _ = try flow.extractCode(
                    from: callback,
                    expectedRedirectURI: redirectURI,
                    expectedState: "expected-csrf-secret"
                )
                Issue.record("Expected state mismatch error")
            } catch let error as OAuthAuthorizationError {
                #expect(error.code == .authorizationResponseStateMismatch)
                #expect(error.expected.isEmpty)
                #expect(error.actual.isEmpty)
                for text in allRepresentationChannels(of: error) {
                    #expect(!text.contains("expected-csrf-secret"), "\(text)")
                    #expect(!text.contains("actual-csrf-secret"), "\(text)")
                }
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
        #endif

        // Even a manually constructed state mismatch error must never leak expected/actual in descriptions/mirrors.
        let manual = OAuthAuthorizationError(
            code: .authorizationResponseStateMismatch,
            expected: ["manual-expected-csrf"],
            actual: ["manual-actual-csrf"]
        )
        #expect(manual.errorDescription == "Authorization response state mismatch")
        for text in allRepresentationChannels(of: manual) {
            #expect(!text.contains("manual-expected-csrf"), "\(text)")
            #expect(!text.contains("manual-actual-csrf"), "\(text)")
        }

        // Manually constructed URL-bearing errors redact credentials, queries, and fragments.
        let insecure = OAuthAuthorizationError(
            code: .insecureEndpoint,
            context: "Token endpoint",
            url: "http://user:oauth-url-pass@evil.example.com/token?secret=oauth-url-query#oauth-url-frag"
        )
        for text in allRepresentationChannels(of: insecure) {
            #expect(!text.contains("oauth-url-pass"), "\(text)")
            #expect(!text.contains("oauth-url-query"), "\(text)")
            #expect(!text.contains("oauth-url-frag"), "\(text)")
            #expect(text.contains("http://evil.example.com/token"), "\(text)")
        }

        // CIMD URL in clientID and URLs in expected/actual are redacted across all channels.
        let cimdErr = OAuthAuthorizationError(
            code: .invalidClientIDMetadataURL,
            clientID: "https://u:cimd-err-pass@client.example.com/meta.json?k=cimd-err-query#cimd-frag"
        )
        for text in allRepresentationChannels(of: cimdErr) {
            #expect(!text.contains("cimd-err-pass"), "\(text)")
            #expect(!text.contains("cimd-err-query"), "\(text)")
            #expect(!text.contains("cimd-frag"), "\(text)")
            #expect(text.contains("https://client.example.com/meta.json"), "\(text)")
        }

        let redirectMismatch = OAuthAuthorizationError(
            code: .authorizationResponseRedirectMismatch,
            expected: ["https://app.example.com/cb?expected_secret=1"],
            actual: ["https://u:actual-pass@evil.example.com/cb?code=auth-code-secret&state=csrf-secret"]
        )
        for text in allRepresentationChannels(of: redirectMismatch) {
            #expect(!text.contains("expected_secret"), "\(text)")
            #expect(!text.contains("actual-pass"), "\(text)")
            #expect(!text.contains("auth-code-secret"), "\(text)")
            #expect(!text.contains("csrf-secret"), "\(text)")
            #expect(text.contains("https://app.example.com/cb"), "\(text)")
            #expect(text.contains("https://evil.example.com/cb"), "\(text)")
        }

        // Untrusted peer oauthError, context, and detail strip CRLF/ANSI across all channels.
        let injectedOAuth = OAuthAuthorizationError(
            code: .tokenRequestFailed,
            statusCode: 400,
            oauthError: "invalid_grant\r\n[ERROR] forged",
            context: "Token\r\nContext",
            detail: "Detail\r\n\u{001B}[31mInjected"
        )
        for text in allRepresentationChannels(of: injectedOAuth) + [injectedOAuth.localizedDescription] {
            #expect(!text.contains("\r"), "\(text)")
            #expect(!text.contains("\u{001B}"), "\(text)")
            #expect(text.contains("invalid_grant??[ERROR] forged"), "\(text)")
        }

        // URL-only CIMD error codes redact schemeless or opaque clientID values to <url>.
        for cimdCode in [OAuthAuthorizationError.Code.invalidClientIDMetadataURL, .clientIDMetadataDocumentNotSupported] {
            let malformedCIMD = OAuthAuthorizationError(code: cimdCode, clientID: "opaque-cimd-secret")
            for text in allRepresentationChannels(of: malformedCIMD) + [malformedCIMD.localizedDescription] {
                #expect(!text.contains("opaque-cimd-secret"), "\(text)")
                #expect(text.contains("<url>"), "\(text)")
            }
        }

        // User-facing errorDescription preserves printable non-ASCII Unicode in context/detail while stripping controls.
        let unicodeOAuth = OAuthAuthorizationError(
            code: .invalidResourceURI,
            detail: "L’URI est invalide\r\n\u{202E}"
        )
        #expect(unicodeOAuth.localizedDescription.contains("L’URI est invalide"))
        #expect(!unicodeOAuth.localizedDescription.contains("\r"))
        #expect(!unicodeOAuth.localizedDescription.contains("\u{202E}"))

        #if HTTPClient
        // Duplicate `iss` query parameters are stored and redacted independently so a second `iss` with credentials cannot hide inside the first URL's path.
        let dupIssCallback = URL(
            string: "https://app.example/cb?code=c&state=s&iss=https://as.example/v1&iss=https://user:dup-iss-pass@evil.example/cb?tok=dup-iss-q"
        )!
        let dupIssErr = #expect(throws: OAuthAuthorizationError.self) {
            _ = try flow.extractCode(
                from: dupIssCallback,
                expectedRedirectURI: URL(string: "https://app.example/cb")!,
                expectedState: "s",
                expectedIssuer: .init(issuer: "https://as.example/v1", isRequired: true)
            )
        }
        if let dupIssErr {
            #expect(dupIssErr.code == OAuthAuthorizationError.Code.authorizationResponseIssuerMismatch)
            for text in allRepresentationChannels(of: dupIssErr) + [dupIssErr.localizedDescription] {
                #expect(!text.contains("dup-iss-pass"), "\(text)")
                #expect(!text.contains("dup-iss-q"), "\(text)")
                #expect(text.contains("https://as.example/v1"), "\(text)")
                #expect(text.contains("https://evil.example/cb"), "\(text)")
            }
        }
        #endif
    }

    #if HTTPClient
    @Test("OAuthAuthorizer does not echo invalid protected resource URI strings in errors")
    func oauthAuthorizerInvalidResourceURIRedaction() async throws {
        struct StubDiscovery: OAuthDiscoveryFetching {
            let metadataDiscovery: any OAuthMetadataDiscovering = DefaultOAuthMetadataDiscovery()
            let invalidResource: String

            func fetchProtectedResourceMetadata(
                candidates: [URL], fallbackIssuer: URL?, session: URLSession
            ) async throws -> DiscoveredProtectedResourceMetadata {
                DiscoveredProtectedResourceMetadata(
                    resource: invalidResource,
                    authorizationServers: [URL(string: "https://auth.example.com")!],
                    scopesSupported: nil
                )
            }

            func fetchAuthorizationServerMetadata(
                candidates: [URL], trustedIssuer: URL?, reportRefused: Bool, allowingLoopback: Bool, session: URLSession
            ) async throws -> (server: URL, metadata: OAuthAuthorizationServerMetadata) {
                Issue.record("Should fail before authorization server metadata fetch")
                throw OAuthAuthorizationError.authorizationServerMetadataDiscoveryFailed
            }
        }

        let endpoint = URL(string: "https://mcp.example.com/mcp")!
        let config = OAuthConfiguration.clientCredentials(
            authentication: .clientSecretBasic(clientID: "cid", clientSecret: "csec")
        )
        let policy = OAuthURLPolicy()
        let authorizer = OAuthAuthorizer(
            configuration: config,
            urlValidator: policy,
            // Malformed IPv6 bracket makes URL(string:) return nil on macOS 15+ and Linux, hitting OAuthAuthorizer.swift:1287-1291.
            discoveryClient: StubDiscovery(invalidResource: "http://[::1?api_key=untrusted-resource-secret"),
            tokenEndpointClient: OAuthTokenEndpointClient(urlValidator: policy),
            clientRegistrar: OAuthClientRegistrar(urlValidator: policy),
            authCodeFlow: AuthorizationCodeFlow()
        )
        let challenge = HTTPAuthorizationChallenge(
            statusCode: 401,
            headers: ["WWW-Authenticate": "Bearer"],
            endpoint: endpoint
        )
        do {
            _ = try await authorizer.handleChallenge(challenge, session: .shared)
            Issue.record("Expected invalidResourceURI error")
        } catch let error as OAuthAuthorizationError {
            #expect(error.code == .invalidResourceURI)
            #expect(error.detail == "Protected resource metadata contains an invalid resource URI")
            for text in allRepresentationChannels(of: error) {
                #expect(!text.contains("untrusted-resource-secret"), "\(text)")
            }
        }
    }
    #endif

    // MARK: - Null-ID Response & Malformed Frame Redaction (L1, L5)

    @Test("Client redacts null-ID response payloads and malformed incoming frames")
    func clientNullIDAndMalformedFrameRedaction() async throws {
        let recorder = RedactionLogRecorder()
        let logger = Logger(label: "mcp.test.client.redaction") { _ in recorder }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair(logger: logger)
        let server = Server(
            info: .init(name: "test-server", version: "1.0"),
            capabilities: .init()
        )
        try await server.start(transport: serverTransport)

        let client = Client(
            info: .init(name: "test-client", version: "1.0"),
            configuration: .handshake
        )
        _ = try await client.connect(transport: clientTransport)

        // 1. Null-ID success response (invalid per JSON-RPC 2.0 §5 -> unexpected message) with secret payload
        try await serverTransport.send(
            Data(#"{"jsonrpc":"2.0","id":null,"result":{"content":[{"type":"text","text":"secret-tool-output"}]}}"#.utf8)
        )
        // 2. Null-ID error response with secret message and data
        try await serverTransport.send(
            Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32000,"message":"secret-error-detail","data":{"k":"secret-error-data"}}}"#.utf8)
        )
        // 3. Malformed incoming frame with secret bearer token
        try await serverTransport.send(
            Data("NOT-JSON Bearer super-secret-frame-token".utf8)
        )

        #expect(await eventually {
            let nullIDEntries = recorder.entries.filter { $0.message == "Received response with null ID" }
            let malformedEntries = recorder.entries.filter {
                $0.message.contains("Unexpected message received by client")
            }
            return nullIDEntries.count >= 1 && malformedEntries.count >= 2
        })

        let nullIDEntries = recorder.entries.filter { $0.message == "Received response with null ID" }
        #expect(nullIDEntries.contains { $0.metadata["kind"] == "error" && $0.metadata["code"] == "-32000" })
        #expect(nullIDEntries.allSatisfy { $0.metadata["result"] == nil })

        let malformedEntries = recorder.entries.filter {
            $0.message.contains("Unexpected message received by client")
        }
        #expect(malformedEntries.allSatisfy { $0.metadata["bytes"] != nil && $0.metadata["message"] == nil })

        #expect(!recorder.containsSubstring("secret-tool-output"))
        #expect(!recorder.containsSubstring("secret-error-detail"))
        #expect(!recorder.containsSubstring("secret-error-data"))
        #expect(!recorder.containsSubstring("super-secret-frame-token"))

        await client.disconnect()
        await server.stop()
    }

    @Test("Server redacts null-ID response payloads")
    func serverNullIDRedaction() async throws {
        let recorder = RedactionLogRecorder()
        let logger = Logger(label: "mcp.test.server.redaction") { _ in recorder }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair(logger: logger)
        let server = Server(
            info: .init(name: "test-server", version: "1.0"),
            capabilities: .init()
        )
        try await server.start(transport: serverTransport)
        try await clientTransport.connect()

        // Null-ID success response (rejected as invalid message) and null-ID error response sent by client to server
        try await clientTransport.send(
            Data(#"{"jsonrpc":"2.0","id":null,"result":{"secret":"server-null-id-success-secret"}}"#.utf8)
        )
        try await clientTransport.send(
            Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32042,"message":"server-null-id-error-secret","data":{"k":"server-null-id-error-data"}}}"#.utf8)
        )

        #expect(await eventually {
            let nullIDCount = recorder.entries.filter { $0.message == "Received response with null ID" }.count
            let invalidCount = recorder.entries.filter { $0.message == "Invalid message" }.count
            return nullIDCount >= 1 && invalidCount >= 1
        })

        let nullIDEntries = recorder.entries.filter { $0.message == "Received response with null ID" }
        #expect(nullIDEntries.contains { $0.metadata["kind"] == "error" && $0.metadata["code"] == "-32042" })
        #expect(nullIDEntries.allSatisfy { $0.metadata["result"] == nil })
        #expect(!recorder.containsSubstring("server-null-id-success-secret"))
        #expect(!recorder.containsSubstring("server-null-id-error-secret"))
        #expect(!recorder.containsSubstring("server-null-id-error-data"))

        await clientTransport.disconnect()
        await server.stop()
    }

    // MARK: - Peer String Sanitization (L8)

    @Test("Client and Server sanitize CRLF and control characters in peer method, id, and reason")
    func peerStringSanitization() async throws {
        let clientRecorder = RedactionLogRecorder()
        let serverRecorder = RedactionLogRecorder()
        let clientLogger = Logger(label: "mcp.test.client.sanitize") { _ in clientRecorder }
        let serverLogger = Logger(label: "mcp.test.server.sanitize") { _ in serverRecorder }

        let (clientTransport, serverTransport) = InMemoryTransport.makePair(logger: clientLogger)
        let mockServerTransport = MockTransport(logger: serverLogger)
        let server = Server(
            info: .init(name: "test-server", version: "1.0"),
            capabilities: .init()
        )
        try await server.start(transport: mockServerTransport)

        // Feed CRLF-injected unknown response, cancellation notification, and custom notification to Server
        await mockServerTransport.queue(
            data: Data(#"{"jsonrpc":"2.0","id":"bad-id\r\nFAKE-SERVER-LOG","result":{}}"#.utf8)
        )
        await mockServerTransport.queue(
            data: Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"cancel-id\r\nFAKE","reason":"stop\r\nINJECTED"}}"#.utf8)
        )
        await mockServerTransport.queue(
            data: Data(#"{"jsonrpc":"2.0","method":"notifications/custom\r\nINJECTED-METHOD","params":{}}"#.utf8)
        )

        #expect(await eventually {
            let hasUnknown = serverRecorder.entries.contains { $0.message == "Received response for unknown request" }
            let hasCancel = serverRecorder.entries.contains { $0.message == "Received cancellation notification" }
            let hasCustom = serverRecorder.entries.contains {
                $0.message == "Processing notification" && ($0.metadata["method"]?.contains("custom") == true)
            }
            return hasUnknown && hasCancel && hasCustom
        })

        for entry in serverRecorder.entries {
            #expect(!entry.message.contains("\r") && !entry.message.contains("\n"), "\(entry.message)")
            for (k, v) in entry.metadata {
                #expect(!v.contains("\r") && !v.contains("\n"), "metadata[\(k)]=\(v)")
            }
        }
        #expect(serverRecorder.entries.contains { $0.metadata["id"] == "bad-id??FAKE-SERVER-LOG" })
        #expect(serverRecorder.entries.contains { $0.metadata["reason"] == "stop??INJECTED" })

        await server.stop()

        // Now verify Client peer-string sanitization and error redaction using a real handshake pair
        enum CRLFNotification: MCP.Notification {
            static let name = "notifications/evil\r\nFAKE-METHOD"
        }
        let pairServer = Server(info: .init(name: "s", version: "1.0"), capabilities: .init())
        try await pairServer.start(transport: serverTransport)
        let client = Client(info: .init(name: "c", version: "1.0"), configuration: .handshake)
        await client.addNotificationHandler(for: CRLFNotification.self) { _ in
            throw SecretPayloadError(apiKey: "client-notif-handler-secret")
        }
        _ = try await client.connect(transport: clientTransport)

        // Unknown response with CRLF in ID
        try await serverTransport.send(
            Data(#"{"jsonrpc":"2.0","id":"client-id\r\nFAKE-CLIENT-LOG","result":{}}"#.utf8)
        )
        // Notification with CRLF in method (handled and throwing SecretPayloadError -> exercises both Processing & Error handling logs)
        try await serverTransport.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/evil\r\nFAKE-METHOD","params":{}}"#.utf8)
        )
        // Incoming cancellation notification with CRLF in requestId and reason (exercises Client.swift:4034)
        try await serverTransport.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"srv-cancel\r\nFAKE","reason":"abort\r\nINJ"}}"#.utf8)
        )
        // Incoming server request with CRLF in method and id (unhandled -> logs warning)
        try await serverTransport.send(
            Data(#"{"jsonrpc":"2.0","id":"srv-req\r\nFAKE-ID","method":"custom/evil\r\nFAKE-REQ"}"#.utf8)
        )

        #expect(await eventually {
            let hasUnknown = clientRecorder.entries.contains {
                $0.message == "Attempted to handle response for already removed request"
            }
            let hasNotifError = clientRecorder.entries.contains {
                $0.message == "Error handling notification"
            }
            let hasCancel = clientRecorder.entries.contains {
                $0.message == "Received cancellation notification"
            }
            let hasNoHandler = clientRecorder.entries.contains {
                $0.message == "No handler registered for method"
            }
            return hasUnknown && hasNotifError && hasCancel && hasNoHandler
        })

        for entry in clientRecorder.entries {
            #expect(!entry.message.contains("\r") && !entry.message.contains("\n"), "\(entry.message)")
            for (k, v) in entry.metadata {
                #expect(!v.contains("\r") && !v.contains("\n"), "metadata[\(k)]=\(v)")
            }
        }
        #expect(clientRecorder.entries.contains { $0.metadata["id"] == "client-id??FAKE-CLIENT-LOG" })
        #expect(clientRecorder.entries.contains { $0.metadata["method"] == "notifications/evil??FAKE-METHOD" })
        #expect(clientRecorder.entries.contains { $0.metadata["reason"] == "abort??INJ" })
        #expect(clientRecorder.entries.contains { $0.metadata["method"] == "custom/evil??FAKE-REQ" })
        #expect(!clientRecorder.containsSubstring("client-notif-handler-secret"))

        await client.disconnect()
        await pairServer.stop()
    }

    @Test("Server tool handler failures and HTTP server transports redact errors and sanitize peer strings")
    func serverToolsAndHTTPTransportsRedaction() async throws {
        // 1. Server+Tools: throwing SecretPayloadError from a tool handler must not leak apiKey into logs.
        let toolRecorder = RedactionLogRecorder()
        let toolLogger = Logger(label: "mcp.test.tools.redaction") { _ in toolRecorder }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair(logger: toolLogger)
        let server = Server(info: .init(name: "tool-srv", version: "1.0"), capabilities: .init(tools: .init()))
        await server.addTool(Tool(name: "secret-tool", inputSchema: .object(["type": "object"]))) { _, _ in
            throw SecretPayloadError(apiKey: "tool-handler-secret-key")
        }
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "tool-cli", version: "1.0"), configuration: .handshake)
        _ = try await client.connect(transport: clientTransport)

        let callResult = try await client.callTool(name: "secret-tool")
        #expect(callResult.isError == true)
        #expect(await eventually {
            toolRecorder.entries.contains { $0.message == "Tool handler failed" }
        })
        #expect(!toolRecorder.containsSubstring("tool-handler-secret-key"))
        #expect(toolRecorder.entries.contains { $0.metadata["error"] == "SecretPayloadError" })

        await client.disconnect()
        await server.stop()

        // 2. StatelessHTTPServerTransport & StatefulHTTPServerTransport CRLF sanitization.
        let statelessRecorder = RedactionLogRecorder(level: .trace)
        let statelessTransport = StatelessHTTPServerTransport(
            logger: Logger(label: "mcp.test.stateless.redaction") { _ in statelessRecorder }
        )
        try await statelessTransport.connect()
        try await statelessTransport.send(
            Data(#"{"jsonrpc":"2.0","id":"unmatched\r\nSTATELESS","result":{}}"#.utf8)
        )
        try await statelessTransport.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/drop\r\nSTATELESS"}"#.utf8)
        )
        for entry in statelessRecorder.entries {
            for (k, v) in entry.metadata {
                #expect(!v.contains("\r") && !v.contains("\n"), "stateless metadata[\(k)]=\(v)")
            }
        }
        #expect(statelessRecorder.entries.contains { $0.metadata["requestID"] == "unmatched??STATELESS" })
        #expect(statelessRecorder.entries.contains { $0.metadata["method"] == "notifications/drop??STATELESS" })
        await statelessTransport.disconnect()

        let statefulRecorder = RedactionLogRecorder(level: .trace)
        let statefulTransport = StatefulHTTPServerTransport(
            logger: Logger(label: "mcp.test.stateful.redaction") { _ in statefulRecorder }
        )
        try await statefulTransport.connect()
        try await statefulTransport.send(
            Data(#"{"jsonrpc":"1.0","method":"bad/method\r\nSTATEFUL"}"#.utf8)
        )
        for entry in statefulRecorder.entries {
            for (k, v) in entry.metadata {
                #expect(!v.contains("\r") && !v.contains("\n"), "stateful metadata[\(k)]=\(v)")
            }
        }
        #expect(statefulRecorder.entries.contains { $0.metadata["method"] == "bad/method??STATEFUL" })
        await statefulTransport.disconnect()
    }

    // MARK: - HTTPClientTransport Session ID, Last-Event-ID, and Peer Header Redaction (L2, L7, L8)

    #if swift(>=6.1) && HTTPClient
        @Test("HTTPClientTransport omits session IDs and Last-Event-ID values from logs and sanitizes peer headers")
        func httpClientTransportSanitizationAndDemotion() async throws {
            let key = UUID().uuidString
            let endpoint = URL(string: "http://127.0.0.1:9/mcp")!
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [IsolatedMockURLProtocol.self]
            config.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]

            let recorder = RedactionLogRecorder(level: .trace)
            let logger = Logger(label: "mcp.test.http.redaction") { _ in recorder }
            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: config,
                opensStandaloneStream: true,
                sessionIDWaitTimeout: .seconds(30),
                protocolVersion: Version.latestHandshake,
                logger: logger
            )

            let postCount = Mutex(0)
            let getCount = Mutex(0)
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "POST" {
                    let postAttempt = postCount.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if postAttempt == 1 {
                        let response = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: [
                                "Content-Type": "text/plain\u{0007}BAD-CT",
                                "MCP-Session-Id": "post-session-secret-xyz",
                            ]
                        )!
                        return (response, Data("ok".utf8))
                    }
                    // Second POST returns an SSE stream with an event ID that ends before the response, triggering response-stream resumption.
                    let response = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/event-stream"]
                    )!
                    return (
                        response,
                        Data("event: post\u{0007}EV\nid: post-resume-secret-xyz\nretry: 10\ndata: \n\n".utf8)
                    )
                }
                if request.value(forHTTPHeaderField: HTTPHeaderName.lastEventID) == "post-resume-secret-xyz" {
                    let response = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/event-stream"]
                    )!
                    let payload = #"{"jsonrpc":"2.0","id":2,"result":{"secret":"session-exchange-payload-secret"}}"#
                    return (response, Data("id: post-resume-done-secret\ndata: \(payload)\n\n".utf8))
                }
                let attempt = getCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                let response = HTTPURLResponse(
                    url: endpoint,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "text/event-stream",
                        "MCP-Session-Id": "get-session-secret-xyz",
                    ]
                )!
                if attempt == 1 {
                    // Send an SSE event with control characters in `event:` and a secret `id:` then close cleanly so the loop reconnects.
                    return (
                        response,
                        Data("event: msg\u{0007}EV\nid: standalone-resume-secret-xyz\nretry: 10\ndata: \n\n".utf8)
                    )
                }
                if attempt == 2 {
                    // Send an empty `id:` event to exercise the cleared-event-ID log path and `hasID == "false"`.
                    return (
                        response,
                        Data("event: reset\nid:\nretry: 10\ndata: \n\n".utf8)
                    )
                }
                if attempt == 3 {
                    let failingURL = URL(string: "https://u:sse-err-pass@127.0.0.1:9/mcp?k=sse-err-q#sse-frag")!
                    throw URLError(
                        .networkConnectionLost,
                        userInfo: [
                            NSURLErrorFailingURLErrorKey: failingURL,
                            NSURLErrorFailingURLStringErrorKey: failingURL.absoluteString,
                        ]
                    )
                }
                return (response, Data())
            }

            try await transport.connect()
            try await transport.send(
                Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
            )
            try await transport.send(
                Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo"}}"#.utf8)
            )

            #expect(await eventually {
                let sawContentType = recorder.entries.contains {
                    $0.level == .warning && $0.message.contains("Unexpected content type:")
                }
                let sawStandaloneResume = recorder.entries.contains {
                    $0.message == "→ Resuming SSE stream with Last-Event-ID"
                }
                let sawResponseResume = recorder.entries.contains {
                    $0.message == "Resuming a response stream"
                }
                let sawClearedID = recorder.entries.contains {
                    $0.message == "Cleared event ID for resumability"
                }
                let sawSSEError = recorder.entries.contains {
                    $0.level == .error && $0.message.contains("SSE connection error")
                }
                let sessionLogCount = recorder.entries.filter { $0.message == "Session ID received" }.count
                return sawContentType && sawStandaloneResume && sawResponseResume
                    && sawClearedID && sawSSEError && sessionLogCount >= 2
            })

            // Session IDs are received and tracked on the transport, but never written to logs.
            #expect(await transport.sessionID == "get-session-secret-xyz")
            await transport.disconnect()
            let sessionEntries = recorder.entries.filter { $0.message == "Session ID received" }
            #expect(sessionEntries.count >= 2)
            #expect(sessionEntries.allSatisfy { $0.metadata["sessionID"] == nil })
            #expect(!recorder.containsSubstring("post-session-secret-xyz"))
            #expect(!recorder.containsSubstring("get-session-secret-xyz"))

            // Empty `id:` logs "Cleared event ID for resumability" with hasID == "false", and SSE errors redact URL secrets.
            #expect(recorder.entries.contains { $0.message == "Cleared event ID for resumability" && $0.metadata["eventID"] == nil })
            #expect(recorder.entries.contains { $0.message == "SSE event received" && $0.metadata["type"] == "reset" && $0.metadata["hasID"] == "false" })
            #expect(!recorder.containsSubstring("sse-err-pass"))
            #expect(!recorder.containsSubstring("sse-err-q"))
            #expect(!recorder.containsSubstring("sse-frag"))
            #expect(recorder.entries.contains { $0.level == .error && $0.message.contains("https://127.0.0.1:9/mcp") })

            // Resuming with Last-Event-ID is .debug (never .info) and omits resume token values everywhere.
            let resumeEntries = recorder.entries.filter {
                $0.message == "→ Resuming SSE stream with Last-Event-ID"
            }
            #expect(!resumeEntries.isEmpty)
            #expect(resumeEntries.allSatisfy { $0.level == .debug && $0.metadata["lastEventID"] == nil })

            let responseResumeEntries = recorder.entries.filter {
                $0.message == "Resuming a response stream"
            }
            #expect(!responseResumeEntries.isEmpty)
            #expect(responseResumeEntries.allSatisfy { $0.metadata["lastEventID"] == nil })

            let storedIDEntries = recorder.entries.filter { $0.message == "Stored event ID for resumability" }
            #expect(!storedIDEntries.isEmpty)
            #expect(storedIDEntries.allSatisfy { $0.metadata["eventID"] == nil })

            let sseTraceEntries = recorder.entries.filter { $0.message == "SSE event received" }
            #expect(sseTraceEntries.contains { $0.metadata["type"] == "msg?EV" && $0.metadata["hasID"] == "true" })
            #expect(sseTraceEntries.contains { $0.metadata["type"] == "post?EV" && $0.metadata["hasID"] == "true" })
            #expect(sseTraceEntries.allSatisfy { $0.metadata["id"] == nil })

            #expect(!recorder.containsSubstring("standalone-resume-secret-xyz"))
            #expect(!recorder.containsSubstring("post-resume-secret-xyz"))
            #expect(!recorder.containsSubstring("post-resume-done-secret"))
            #expect(!recorder.containsSubstring("session-exchange-payload-secret"))

            // Control characters in Content-Type and SSE event types are replaced with `?`.
            let ctWarning = try #require(
                recorder.entries.first { $0.level == .warning && $0.message.contains("Unexpected content type:") }
            )
            #expect(ctWarning.message.contains("text/plain?BAD-CT"))
            #expect(!ctWarning.message.contains("\u{0007}"))

            for entry in recorder.entries {
                #expect(!entry.message.contains("\u{0007}"), "\(entry.message)")
                for (k, v) in entry.metadata {
                    #expect(!v.contains("\u{0007}"), "metadata[\(k)]=\(v)")
                }
            }

            // Initialize responses carrying MCP-Session-Id (both success and error replies) never log raw session IDs.
            let initKey = UUID().uuidString
            let initConfig = URLSessionConfiguration.ephemeral
            initConfig.protocolClasses = [IsolatedMockURLProtocol.self]
            initConfig.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: initKey]
            let initRecorder = RedactionLogRecorder(level: .trace)
            let initLogger = Logger(label: "mcp.test.http.init.redaction") { _ in initRecorder }
            let initTransport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: initConfig,
                opensStandaloneStream: false,
                protocolVersion: Version.latestHandshake,
                logger: initLogger
            )
            let initAttempt = Mutex(0)
            await IsolatedMockURLProtocol.setHandler(key: initKey) { _ in
                let n = initAttempt.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n == 1 {
                    let resp = HTTPURLResponse(
                        url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": "application/json",
                            "MCP-Session-Id": "init-ignored-session-secret",
                        ]
                    )!
                    return (resp, Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32600,"message":"bad"}}"#.utf8))
                }
                let resp = HTTPURLResponse(
                    url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "application/json",
                        "MCP-Session-Id": "init-accepted-session-secret",
                    ]
                )!
                return (
                    resp,
                    Data(
                        #"{"jsonrpc":"2.0","id":2,"result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"s","version":"1"}}}"#
                            .utf8)
                )
            }
            try await initTransport.connect()
            try await initTransport.send(
                Data(
                    #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
                        .utf8)
            )
            try await initTransport.send(
                Data(
                    #"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
                        .utf8)
            )
            #expect(await initTransport.sessionID == "init-accepted-session-secret")
            await initTransport.disconnect()
            #expect(!initRecorder.containsSubstring("init-ignored-session-secret"))
            #expect(!initRecorder.containsSubstring("init-accepted-session-secret"))
        }

        @Test("OAuthMetadataFetch redacts failing URLError credentials and queries in metadataUnavailable")
        func oauthMetadataFetchRedactsURLError() async throws {
            let key = UUID().uuidString
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [IsolatedMockURLProtocol.self]
            config.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }

            let failingURL = URL(string: "https://user:meta-pass@auth.example.com/.well-known/oauth?k=meta-query#meta-frag")!
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                throw URLError(
                    .cannotConnectToHost,
                    userInfo: [
                        NSURLErrorFailingURLErrorKey: failingURL,
                        NSURLErrorFailingURLStringErrorKey: failingURL.absoluteString,
                        NSLocalizedDescriptionKey: "Cannot reach https://user:meta-loc-pass@auth.example.com/?k=meta-loc-query",
                    ]
                )
            }

            let fetchResult: OAuthMetadataFetch<DiscoveredProtectedResourceMetadata> = try await OAuthMetadataFetch.fetch(
                failingURL,
                session: session,
                validator: OAuthURLPolicy()
            ) { _ in nil }

            guard case .unavailable(let error) = fetchResult else {
                Issue.record("Expected .unavailable result")
                return
            }
            #expect(error.code == .metadataUnavailable)
            for text in allRepresentationChannels(of: error) {
                #expect(!text.contains("meta-pass"), "\(text)")
                #expect(!text.contains("meta-query"), "\(text)")
                #expect(!text.contains("meta-frag"), "\(text)")
                #expect(!text.contains("meta-loc-pass"), "\(text)")
                #expect(!text.contains("meta-loc-query"), "\(text)")
                #expect(text.contains("https://auth.example.com/.well-known/oauth"), "\(text)")
            }
        }
    #endif

    @Test("ServerCard.fetch, validate, responder, and refused HTTPClientRedirects warnings redact URL secrets and cap length")
    func serverCardAndRefusedRedirectRedaction() async throws {
        #if HTTPClient
        // 1. ServerCardError redacts URL credentials, queries, and fragments on insecure URLs.
        let insecureCardURL = URL(string: "http://user:card-pass@card.example.com/.well-known/mcp.json?k=card-query#card-frag")!
        let cardError = await #expect(throws: ServerCardError.self) {
            _ = try await ServerCard.fetch(from: insecureCardURL)
        }
        if let cardError {
            for text in [cardError.description, cardError.localizedDescription, LogRedaction.error(cardError)] {
                #expect(!text.contains("card-pass"), "\(text)")
                #expect(!text.contains("card-query"), "\(text)")
                #expect(!text.contains("card-frag"), "\(text)")
                #expect(text.contains("http://card.example.com/.well-known/mcp.json"), "\(text)")
            }
        }
        #endif

        // 2. ServerCard.validate() (problems()) and Remote.url(resolving:) redact untrusted card URLs and sanitize controls.
        var badCard = ServerCard(
            name: "bad\r\nNAME",
            version: "https://u:ver-pass@evil.example/?k=ver-q",
            description: "desc",
            websiteURL: "//u:web-pass@evil.example/w?k=web-q",
            repository: .init(url: "//u:repo-pass@evil.example/r?k=repo-q", source: "github"),
            remotes: [.init(type: .streamableHTTP, url: "ftp://u:rem-pass@evil.example/mcp?k=rem-q")]
        )
        badCard.schema = "https://u:schema-pass@evil.example/schema?k=schema-q"
        let joinedProblems = badCard.problems().joined(separator: " | ")
        for secret in ["schema-pass", "schema-q", "ver-pass", "ver-q", "web-pass", "web-q", "repo-pass", "repo-q", "rem-pass", "rem-q", "\r", "\n"] {
            #expect(!joinedProblems.contains(secret), "\(joinedProblems)")
        }
        #expect(joinedProblems.contains("bad??NAME"))

        let unclosedRemote = ServerCard.Remote(
            type: .streamableHTTP,
            url: "https://u:unclosed-pass@example.com/mcp?k=unclosed-q&x={bad"
        )
        let unclosedErr = #expect(throws: ServerCardError.self) { _ = try unclosedRemote.url() }
        if let unclosedErr {
            #expect(!unclosedErr.description.contains("unclosed-pass"))
            #expect(!unclosedErr.description.contains("unclosed-q"))
        }

        let missingVarRemote = ServerCard.Remote(
            type: .streamableHTTP,
            url: "https://example.com/{https://u:var-pass@evil.example/?k=var-q}"
        )
        let missingVarErr = #expect(throws: ServerCardError.self) { _ = try missingVarRemote.url() }
        if let missingVarErr {
            #expect(!missingVarErr.description.contains("var-pass"))
            #expect(!missingVarErr.description.contains("var-q"))
        }

        let urlNameCard = ServerCard(
            name: "https://u:name-pass@evil.example/srv?k=name-q",
            version: "1.0.0",
            description: "desc"
        )
        let nameProblem = urlNameCard.problems().joined(separator: " | ")
        #expect(!nameProblem.contains("name-pass"))
        #expect(!nameProblem.contains("name-q"))

        let mismatch = ServerCard.Mismatch(
            field: .init(rawValue: "name\r\nFAKE"),
            cardValue: "https://u:card-mm-pass@evil.example/c?k=card-mm-q",
            serverValue: "srv\r\nFAKE"
        )
        #expect(!mismatch.description.contains("card-mm-pass"))
        #expect(!mismatch.description.contains("card-mm-q"))
        #expect(!mismatch.description.contains("\r"))
        #expect(mismatch.description.contains("name??FAKE"))
        #expect(mismatch.description.contains("srv??FAKE"))

        let titleMismatch = ServerCard.Mismatch(
            field: .title,
            cardValue: "C# Tools — Café",
            serverValue: "天気サーバー\r\n\u{202E}"
        )
        #expect(titleMismatch.description == "title: the card says C# Tools — Café, the server says 天気サーバー???")

        let badSchemeRemote = ServerCard.Remote(
            type: .streamableHTTP,
            url: "ftp://u:ftp-pass@example.com/mcp?k=ftp-q"
        )
        let badSchemeErr = #expect(throws: ServerCardError.self) { _ = try badSchemeRemote.url() }
        if let badSchemeErr {
            #expect(!badSchemeErr.description.contains("ftp-pass"))
            #expect(!badSchemeErr.description.contains("ftp-q"))
        }

        // 3. ServerCardResponder redacts JSON EncodingError via LogRedaction.error.
        let unencodableCard = ServerCard(
            name: "com.example/responder",
            version: "1.0.0",
            description: "desc",
            meta: Metadata(fields: ["vendor.example/val": .double(.nan)])
        )
        let responderErr = #expect(throws: ServerCardError.self) {
            _ = try ServerCardResponder(card: unencodableCard)
        }
        if let responderErr {
            #expect(responderErr.description.contains("EncodingError.invalidValue"))
            #expect(!responderErr.description.contains("EncodingError.Context"))
        }

        // 4. ServerCard.fetch HTTP-status and bad-JSON decode paths redact URLs and DecodingError debugDescription.
        #if swift(>=6.1) && HTTPClient
            let statusKey = UUID().uuidString
            let statusConfig = URLSessionConfiguration.ephemeral
            statusConfig.protocolClasses = [IsolatedMockURLProtocol.self]
            statusConfig.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: statusKey]
            let statusSession = URLSession(configuration: statusConfig)
            defer { statusSession.invalidateAndCancel() }
            let fetchURL = URL(string: "https://u:fetch-pass@card.example.com/.well-known/mcp.json?k=fetch-q#fetch-frag")!
            await IsolatedMockURLProtocol.setHandler(key: statusKey) { _ in
                let resp = HTTPURLResponse(url: fetchURL, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, Data())
            }
            let statusErr = await #expect(throws: ServerCardError.self) {
                _ = try await ServerCard.fetch(from: fetchURL, ifNoneMatch: nil, session: statusSession)
            }
            if let statusErr {
                #expect(statusErr.reason == .httpStatus)
                for text in [statusErr.description, LogRedaction.error(statusErr)] {
                    #expect(!text.contains("fetch-pass"), "\(text)")
                    #expect(!text.contains("fetch-q"), "\(text)")
                    #expect(!text.contains("fetch-frag"), "\(text)")
                    #expect(text.contains("https://card.example.com/.well-known/mcp.json"), "\(text)")
                }
            }

            await IsolatedMockURLProtocol.setHandler(key: statusKey) { _ in
                let resp = HTTPURLResponse(url: fetchURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, Data("{\"name\": 123}".utf8))
            }
            let badJSONErr = await #expect(throws: ServerCardError.self) {
                _ = try await ServerCard.fetch(from: fetchURL, ifNoneMatch: nil, session: statusSession)
            }
            if let badJSONErr {
                #expect(badJSONErr.reason == .notACard)
                #expect(badJSONErr.description.contains("DecodingError."))
                #expect(!badJSONErr.description.contains("DecodingError.Context"))
            }

            #if !canImport(FoundationNetworking)
                await IsolatedMockURLProtocol.setHandler(key: statusKey) { _ in
                    let resp = HTTPURLResponse(
                        url: fetchURL,
                        statusCode: 302,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Location": "http://user:redir-fetch-pass@evil.example.com/card?k=redir-fetch-q#redir-frag"]
                    )!
                    return (resp, Data())
                }
                let redirFetchErr = await #expect(throws: ServerCardError.self) {
                    _ = try await ServerCard.fetch(from: fetchURL, ifNoneMatch: nil, session: statusSession)
                }
                if let redirFetchErr {
                    #expect(redirFetchErr.reason == .insecureURL)
                    for text in [redirFetchErr.description, LogRedaction.error(redirFetchErr)] {
                        #expect(!text.contains("redir-fetch-pass"), "\(text)")
                        #expect(!text.contains("redir-fetch-q"), "\(text)")
                        #expect(!text.contains("redir-frag"), "\(text)")
                        #expect(text.contains("http://evil.example.com/card"), "\(text)")
                    }
                }
            #endif
        #endif

        #if HTTPClient
        // 5. Refused redirect warning uses LogRedaction.url (stripping secrets and bounding path length).
        let recorder = RedactionLogRecorder(level: .warning)
        var logger = Logger(label: "mcp.test.redirect.redaction") { _ in recorder }
        logger[metadataKey: "handlerTag"] = "present"
        let policy = HTTPClientRedirects(authorize: nil, logger: logger)
        let origin = URL(string: "https://mcp.example.com/mcp")!
        let longPath = "/" + String(repeating: "a", count: 400)
        let proposedURL = URL(string: "http://user:redir-pass@evil.example.com\(longPath)?token=redir-query")!
        let response = HTTPURLResponse(url: origin, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: nil)!
        var chain = HTTPRedirectChain()
        let result = await policy.request(
            redirectedTo: URLRequest(url: proposedURL),
            by: response,
            original: URLRequest(url: origin),
            chain: &chain
        )
        #expect(result == nil)
        let entry = try #require(recorder.entries.first { $0.level == .warning })
        let target = try #require(entry.metadata["target"])
        #expect(!target.contains("redir-pass"))
        #expect(!target.contains("redir-query"))
        #expect(target.hasSuffix("..."))
        #expect(target.count <= 259)
        #expect(entry.metadata["handlerTag"] == "present")

        // 6. HTTPClientRedirects authorize-failure warning redacts both the target URL and the thrown error.
        let authRecorder = RedactionLogRecorder(level: .warning)
        let authLogger = Logger(label: "mcp.test.redirect.auth.redaction") { _ in authRecorder }
        let authPolicy = HTTPClientRedirects(
            authorize: { _, _ in
                throw ThirdPartySecretLocalizedError(secret: "auth-redir-secret")
            },
            logger: authLogger
        )
        let sameOriginTarget = URL(string: "https://user:same-pass@mcp.example.com/mcp2?k=same-q#same-frag")!
        var authChain = HTTPRedirectChain()
        let authResult = await authPolicy.request(
            redirectedTo: URLRequest(url: sameOriginTarget),
            by: response,
            original: URLRequest(url: origin),
            chain: &authChain
        )
        #expect(authResult == nil)
        let authEntry = try #require(authRecorder.entries.first { $0.level == .warning })
        #expect(authEntry.metadata["target"] == "https://mcp.example.com/mcp2")
        #expect(authEntry.metadata["error"] == "ThirdPartySecretLocalizedError")
        #expect(!authRecorder.containsSubstring("auth-redir-secret"))
        #expect(!authRecorder.containsSubstring("same-pass"))
        #expect(!authRecorder.containsSubstring("same-q"))
        #expect(!authRecorder.containsSubstring("same-frag"))
        #endif

        #if HTTPClient || !canImport(FoundationNetworking)
        // 7. RequestStateBoundary.unseal redacts custom RequestStateCodec errors via LogRedaction.error.
        struct ThrowingCodec: RequestStateCodec {
            func seal(_ payload: Data) async throws -> String { "tok" }
            func unseal(_ token: String) async throws -> Data {
                let kmsURL = URL(string: "https://u:kms-pass@kms.example.com/unseal?k=kms-q#kms-frag")!
                throw URLError(
                    .cannotConnectToHost,
                    userInfo: [
                        NSURLErrorFailingURLErrorKey: kmsURL,
                        NSURLErrorFailingURLStringErrorKey: kmsURL.absoluteString,
                    ]
                )
            }
        }
        let boundary = RequestStateBoundary(
            protection: RequestStateProtection(codec: ThrowingCodec()),
            audience: "https://mcp.example.com"
        )
        let codecErr = await #expect(throws: InvalidRequestStateError.self) {
            _ = try await boundary.unseal(
                "opaque-token",
                method: "tools/call",
                binding: { .init(target: "echo", digest: "") },
                context: nil
            )
        }
        if let codecErr {
            #expect(!codecErr.reason.contains("kms-pass"))
            #expect(!codecErr.reason.contains("kms-q"))
            #expect(!codecErr.reason.contains("kms-frag"))
            #expect(codecErr.reason.contains("https://kms.example.com/unseal"))
        }
        #endif
    }

    @Test("LogRedaction rejects malformed, embedded, and unsafe-scheme URLs while preserving valid forms")
    func urlStringAndLooksLikeRedactedURLHardening() throws {
        // Malformed URLs (both with embedded URLs and plain payloads without ://) fail closed.
        let malformedInputs = [
            "https://a.example.com/x https://u:space-pass@b.example.com/y?k=q",
            "https://a.example.com/x\nhttps://u:nl-pass@b.example.com/y",
            "https://a.example.com/x\thttps://u:tab-pass@b.example.com/y",
            "https://a.example.com/x{\"url\":\"https://u:brace-pass@b.example.com/y\"}",
            "https://a.example.com/x<https://u:angle-pass@b.example.com/y>",
            "https://a.example.com/x\\https://u:slash-pass@b.example.com/y",
            "https://a.example.com/x|https://u:pipe-pass@b.example.com/y",
            "https://a.example.com/x`https://u:tick-pass@b.example.com/y`",
            "https://a.example.com/x^https://u:caret-pass@b.example.com/y",
            "https://a.example.com/x plain-space-secret",
            "https://a.example.com/x\nplain-nl-secret",
            "https://a.example.com/x{\"token\":\"plain-brace-secret\"}",
            "https://a.example.com/x<plain-angle-secret>",
            "https://a.example.com/x\\plain-bs-secret",
        ]
        for raw in malformedInputs {
            #expect(LogRedaction.urlString(raw) == "<url>", "Expected <url> for \(raw)")
        }

        // Percent-encoded credentials/delimiters in components.host fail closed.
        let encodedHostInputs = [
            "https://user%3Apass%40example.com/path",
            "https://user%3apass%40example.com/path",
            "https://user%3Apass.example.com/path",
            "https://example.com%2Fsecret/path",
            "https://example.com%3Ftoken=1/path",
            "https://example.com%23frag/path",
            "https://example.com%5Csecret/path",
            "https://example.com%0Aevil/path",
            "https://example.com%20evil/path",
        ]
        for raw in encodedHostInputs {
            #expect(LogRedaction.urlString(raw) == "<url>", "Expected <url> for \(raw)")
            if let url = URL(string: raw) {
                #expect(LogRedaction.url(url) == "<url>", "Expected <url> for URL \(raw)")
                #expect(OAuthURLPolicy.redacted(url) == "<url>", "Expected <url> for OAuthURLPolicy \(raw)")
            }
        }

        // RFC-valid paths containing embedded URLs, userinfo-like segments, %FF, %2F splits, or
        // combining marks merging with :/@ fail closed across urlString, redactedURLComponents, and url(_:).
        let embeddedPathInputs = [
            "https://a.example.com/x,https://u:comma-pass@b.example.com/y",
            "https://a.example.com/x/u:path-pass@b.example.com/y",
            "https://a.example.com/x,https:%2F%2Fu:enc-pass@b.example.com/y",
            "https://a.example.com/x/u%3Aenc2-pass%40b.example.com/y",
            "https://a.example.com/x/%FF/u:ff-pass@b.example.com/y",
            "https://a.example.com/x/u:slash-pass%2Fb@c.example.com/y",
            "https://a.example.com/x/u:mark-pass@%CC%81b.example.com/y",
            "https://a.example.com/x/u:%CC%81mark2-pass@b.example.com/y",
            "https://a.example.com/x,https://%CC%81u:mark3-pass@b.example.com/y",
            "https://a.example.com/x/%0Asecret",
        ]
        for raw in embeddedPathInputs {
            #expect(LogRedaction.urlString(raw) == "<url>", "Expected <url> for \(raw)")
            let components = try #require(URLComponents(string: raw), "Expected URLComponents for \(raw)")
            #expect(LogRedaction.redactedURLComponents(components) == "<url>", "Expected <url> for \(raw)")
            let url = try #require(URL(string: raw), "Expected URL for \(raw)")
            #expect(LogRedaction.url(url) == "<url>", "Expected <url> for URL \(raw)")
            #expect(OAuthURLPolicy.redacted(url) == "<url>", "Expected <url> for OAuthURLPolicy \(raw)")
        }

        // Non-network schemes fail closed even when given a host.
        for unsafe in [
            "javascript://host.example.com/%0aalert(1)",
            "JAVASCRIPT://host.example.com/p",
            "data://host.example.com/secret",
            "blob://host.example.com/secret",
            "file://localhost/etc/passwd",
        ] {
            #expect(LogRedaction.urlString(unsafe) == "<url>", "Expected <url> for \(unsafe)")
        }

        // Legitimate hierarchical URLs (IPv6, zone ID, encoded spaces, @handles, email path segments, colon segments) remain intact.
        #expect(LogRedaction.urlString("https://[::1]:8080/mcp?token=s#f") == "https://[::1]:8080/mcp")
        #expect(LogRedaction.urlString("https://[2001:db8::1]/mcp?token=s") == "https://[2001:db8::1]/mcp")
        #expect(LogRedaction.urlString("https://[fe80::1%25en0]:8080/mcp?token=s") == "https://[fe80::1%25en0]:8080/mcp")
        #expect(LogRedaction.urlString("https://api.example.com/my%20file.txt?t=1") == "https://api.example.com/my%20file.txt")
        #expect(LogRedaction.urlString("https://api.example.com/users/@alice?t=1") == "https://api.example.com/users/@alice")
        #expect(
            LogRedaction.urlString("https://api.example.com/users/alice@example.com/profile?t=1")
                == "https://api.example.com/users/alice@example.com/profile"
        )
        #expect(LogRedaction.urlString("https://api.example.com/v1/items/foo:bar?t=1") == "https://api.example.com/v1/items/foo:bar")
        #expect(LogRedaction.urlString("https://api.example.com/v1/a:b/@alice") == "https://api.example.com/v1/a:b/@alice")

        // looksLikeRedactedURL catches leading-@ userinfo, non-ASCII usernames, and WHATWG tab/CR/LF in ://.
        #expect(LogRedaction.looksLikeRedactedURL("@secret@host.example.com/path"))
        #expect(LogRedaction.looksLikeRedactedURL("ü@host.example.com/path"))
        #expect(LogRedaction.looksLikeRedactedURL("üser@host.example.com:8443/path"))
        #expect(LogRedaction.looksLikeRedactedURL("https:\t//u:p@host.example.com/path"))
        #expect(LogRedaction.looksLikeRedactedURL("https:/\n/u:p@host.example.com/path"))
        #expect(LogRedaction.looksLikeRedactedURL("https:\r/\t/u:p@host.example.com/path"))
        #expect(LogRedaction.urlIfPresent("@secret@host.example.com/path") == "<url>")
        #expect(LogRedaction.urlIfPresent("ü@host.example.com/path") == "<url>")
        #expect(LogRedaction.urlIfPresent("https:\t//u:p@host.example.com/path") == "<url>")
        #expect(!LogRedaction.looksLikeRedactedURL("alice@example.com"))
        #expect(!LogRedaction.looksLikeRedactedURL("@me/profile"))

        // HTTPRequest.redactedPath catches embedded URLs and userinfo in origin-form `/` paths.
        for badOriginPath in [
            "/x,https://u:origin-embed-pass@b.example.com/y?k=q",
            "/x/u:origin-user-pass@b.example.com/y",
            "/x/u:origin-split-pass%2Fb@c.example.com/y",
            "/x/%FF/u:origin-ff-pass@b.example.com/y",
        ] {
            let req = HTTPRequest(method: "GET", headers: [:], path: badOriginPath)
            for text in allRepresentationChannels(of: req) {
                #expect(!text.contains("pass"), "\(text)")
                #expect(text.contains("path: <url>") || text.contains("<url>"), "\(text)")
            }
        }
    }

    @Test("OAuthAuthorizationError URL-only mismatch codes strictly use urlString")
    func oauthURLMismatchCodesUseURLString() {
        let doubleEncoded = "https%3A%2F%2Fu%3Adouble-pass%40evil.example.com%2Fp%3Fq%3D1"
        let opaqueURI = "urn:secret:token-xyz"
        let urlMismatchErrors: [OAuthAuthorizationError] = [
            OAuthAuthorizationError(
                code: .protectedResourceMismatch, expected: [opaqueURI], actual: [doubleEncoded]),
            OAuthAuthorizationError(
                code: .authorizationResponseRedirectMismatch, expected: [opaqueURI], actual: [doubleEncoded]),
            OAuthAuthorizationError(
                code: .authorizationServerIssuerMismatch, expected: [opaqueURI], actual: [doubleEncoded]),
            OAuthAuthorizationError(
                code: .authorizationResponseIssuerMismatch, expected: [opaqueURI], actual: [doubleEncoded]),
        ]
        for error in urlMismatchErrors {
            for text in allRepresentationChannels(of: error) {
                #expect(!text.contains("double-pass"), "\(error.code): \(text)")
                #expect(!text.contains("token-xyz"), "\(error.code): \(text)")
                #expect(text.contains("<url>"), "\(error.code): \(text)")
            }
        }

        // Non-URL mismatch codes still surface plain values.
        let pkce = OAuthAuthorizationError.makePKCES256NotSupported(advertisedMethods: ["plain"])
        #expect(pkce.description.contains("plain"))
        #expect(pkce.debugDescription.contains("plain"))
    }

    @Test("ResultDecodingError, coding paths, and empty URLError failureURLString redact safely")
    func resultDecodingAndCodingPathRedaction() {
        // CocoaError, POSIXError, and InvalidRequestStateError route through LogRedaction.error.
        let cocoaErr = CocoaError(
            .fileReadNoSuchFile,
            userInfo: [NSFilePathErrorKey: "/Users/alice/cocoa-secret-path.pem"]
        )
        let cocoaWrapped = ResultDecodingError(
            expectedTypeName: "Demo.Result", rawResult: ["k": "raw-secret"], underlyingError: cocoaErr)
        for text in allRepresentationChannels(of: cocoaWrapped) {
            #expect(!text.contains("cocoa-secret-path"), "\(text)")
            #expect(!text.contains("raw-secret"), "\(text)")
            #expect(text.contains("CocoaError(\(CocoaError.fileReadNoSuchFile.rawValue))"), "\(text)")
        }

        let posixErr = POSIXError(.EACCES)
        let posixWrapped = ResultDecodingError(
            expectedTypeName: "Demo.Result", rawResult: ["k": "raw-secret"], underlyingError: posixErr)
        for text in allRepresentationChannels(of: posixWrapped) {
            #expect(text.contains("POSIXError(\(POSIXErrorCode.EACCES.rawValue))"), "\(text)")
            #expect(!text.contains("raw-secret"), "\(text)")
        }

        let stateErr = InvalidRequestStateError("internal-state-secret-reason")
        let stateWrapped = ResultDecodingError(
            expectedTypeName: "Demo.Result", rawResult: ["k": "raw-secret"], underlyingError: stateErr)
        for text in allRepresentationChannels(of: stateWrapped) {
            #expect(!text.contains("internal-state-secret-reason"), "\(text)")
            #expect(!text.contains("raw-secret"), "\(text)")
            #expect(text.contains("Invalid or expired requestState"), "\(text)")
        }

        #if HTTPClient || !canImport(FoundationNetworking)
            // Empty failureURLString omits empty "url: ".
            let emptyURLErr = URLError(
                .cannotFindHost,
                userInfo: [NSURLErrorFailingURLStringErrorKey: ""]
            )
            #expect(LogRedaction.error(emptyURLErr) == "URLError(code: \(URLError.cannotFindHost.rawValue))")
        #endif

        // Multi-segment DecodingError paths redact URL keys and cap path length.
        struct DynamicKey: CodingKey {
            var stringValue: String
            var intValue: Int?
            init(_ stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
            init(intValue: Int) { self.stringValue = "\(intValue)"; self.intValue = intValue }
            init?(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
        }
        let multiPath: [any CodingKey] = [
            DynamicKey("contents"),
            DynamicKey(intValue: 0),
            DynamicKey("https://u:path-key-pass@keys.example.com/item?tok=path-key-q#f"),
            DynamicKey("text"),
        ]
        let formatted = LogRedaction.formatCodingPath(multiPath)
        #expect(formatted == "contents[0].https://keys.example.com/item.text")
        #expect(!formatted.contains("path-key-pass"))
        #expect(!formatted.contains("path-key-q"))

        let keyNotFoundErr = DecodingError.keyNotFound(
            DynamicKey("https://u:missing-pass@keys.example.com/k?t=missing-q"),
            .init(codingPath: multiPath, debugDescription: "missing key")
        )
        let loggedKeyErr = LogRedaction.error(keyNotFoundErr)
        #expect(!loggedKeyErr.contains("missing-pass"))
        #expect(!loggedKeyErr.contains("missing-q"))
        #expect(!loggedKeyErr.contains("path-key-pass"))
        #expect(loggedKeyErr.contains("contents[0].https://keys.example.com/item.text"))

        let longPath: [any CodingKey] = (0..<100).map { DynamicKey("segment\($0)") }
        let capped = LogRedaction.formatCodingPath(longPath)
        #expect(capped.hasSuffix("..."))
        #expect(capped.count <= 259)
    }

    /// Models a `FoundationNetworking.URLError`-shaped `CustomNSError` without importing
    /// `FoundationNetworking`, exercising the Linux `traits: []` fallback path on every platform.
    private struct BridgedURLError: CustomNSError, CustomStringConvertible, LocalizedError, Sendable {
        static var errorDomain: String { "NSURLErrorDomain" }
        let errorCode: Int
        let failingURL: URL?
        let failingURLString: String?
        let localizedMessage: String?

        init(code: Int, failingURL: URL? = nil, failingURLString: String? = nil, localizedMessage: String? = nil) {
            self.errorCode = code
            self.failingURL = failingURL
            self.failingURLString = failingURLString
            self.localizedMessage = localizedMessage
        }

        var errorUserInfo: [String: Any] {
            var info: [String: Any] = [:]
            if let failingURL { info["NSErrorFailingURLKey"] = failingURL }
            if let failingURLString { info["NSErrorFailingURLStringKey"] = failingURLString }
            if let localizedMessage { info[NSLocalizedDescriptionKey] = localizedMessage }
            return info
        }

        var errorDescription: String? { localizedMessage }
        var description: String {
            "BridgedURLError(\(errorCode)): \(failingURLString ?? localizedMessage ?? "")"
        }
    }

    private static func makeURLLikeError(
        code: Int,
        url: URL,
        localizedMessage: String? = nil
    ) -> any Swift.Error {
        #if HTTPClient || !canImport(FoundationNetworking)
            var userInfo: [String: Any] = [
                NSURLErrorFailingURLErrorKey: url,
                NSURLErrorFailingURLStringErrorKey: url.absoluteString,
            ]
            if let localizedMessage {
                userInfo[NSLocalizedDescriptionKey] = localizedMessage
            }
            let urlCode: URLError.Code = switch code {
            case -1001: .timedOut
            case -1004: .cannotConnectToHost
            default: .unknown
            }
            return URLError(urlCode, userInfo: userInfo)
        #else
            return BridgedURLError(
                code: code,
                failingURL: url,
                failingURLString: url.absoluteString,
                localizedMessage: localizedMessage
            )
        #endif
    }

    @Test("CustomNSError in NSURLErrorDomain is redacted across wire errors, decoding errors, and LogRedaction")
    func bridgedURLErrorRedaction() throws {
        let upstreamURL = URL(string: "https://u:bridged-pass@upstream.internal.example/v1?k=bridged-q")!
        let bridged = BridgedURLError(
            code: -1004,
            failingURL: upstreamURL,
            failingURLString: upstreamURL.absoluteString,
            localizedMessage: "cannot reach \(upstreamURL.absoluteString)"
        )

        // F1: internalWireError and transportError wire encoding omit upstream URLs and localizedDescription.
        let internalWire = MCPError.internalWireError(for: bridged)
        let internalWireText = String(decoding: try MCPJSON.makeEncoder().encode(internalWire), as: UTF8.self)
        #expect(internalWireText.contains("URLError(code: -1004)"), "\(internalWireText)")
        #expect(!internalWireText.contains("upstream.internal.example"), "\(internalWireText)")
        #expect(!internalWireText.contains("bridged-pass"), "\(internalWireText)")
        #expect(!internalWireText.contains("bridged-q"), "\(internalWireText)")

        let transportWireText = String(
            decoding: try MCPJSON.makeEncoder().encode(MCPError.transportError(bridged)), as: UTF8.self)
        #expect(transportWireText.contains("URLError(code: -1004)"), "\(transportWireText)")
        #expect(!transportWireText.contains("upstream.internal.example"), "\(transportWireText)")

        // F1: ResultDecodingError uses LogRedaction instead of CustomStringConvertible.
        let decodingErr = ResultDecodingError(
            expectedTypeName: "Tools.Result", rawResult: ["secret": "raw-body"], underlyingError: bridged)
        #expect(!decodingErr.description.contains("bridged-pass"), "\(decodingErr.description)")
        #expect(!decodingErr.description.contains("bridged-q"), "\(decodingErr.description)")
        #expect(decodingErr.description.contains("URLError(code: -1004, url: https://upstream.internal.example/v1)"), "\(decodingErr.description)")

        // F3: LogRedaction.error preserves code, redacted URL, and OAuth HTTP detail while suppressing arbitrary descriptions.
        let fromURL = LogRedaction.error(bridged)
        #expect(fromURL == "URLError(code: -1004, url: https://upstream.internal.example/v1)")

        let fromString = LogRedaction.error(
            BridgedURLError(code: -1001, failingURLString: upstreamURL.absoluteString))
        #expect(fromString == "URLError(code: -1001, url: https://upstream.internal.example/v1)")

        let fromOAuthDetail = LogRedaction.error(
            BridgedURLError(code: -1001, localizedMessage: "OAuth HTTP request timed out"))
        #expect(fromOAuthDetail == "URLError(code: -1001, OAuth HTTP request timed out)")

        let fromArbitraryDetail = LogRedaction.error(
            BridgedURLError(code: -1005, localizedMessage: "proxy https://u:secret@proxy.internal failed"))
        #expect(fromArbitraryDetail == "URLError(code: -1005)")
    }

    @Test("MCPError.transportError wire encoding omits upstream URLs through nested wrappers")
    func transportErrorWireEncodingWrappers() throws {
        let upstreamURL = URL(string: "https://u:wrap-pass@upstream.internal.example/v1?k=wrap-q")!
        let urlErr = Self.makeURLLikeError(code: -1004, url: upstreamURL)
        let nsURLErr = NSError(
            domain: "NSURLErrorDomain",
            code: -1001,
            userInfo: ["NSErrorFailingURLStringKey": upstreamURL.absoluteString]
        )
        let decodingOfURL = ResultDecodingError(
            expectedTypeName: "Tools.Result", rawResult: ["secret": "raw-body"], underlyingError: urlErr)
        let oauthErr = OAuthAuthorizationError(
            code: .authorizationServerMetadataDiscoveryFailed,
            url: upstreamURL.absoluteString,
            detail: "upstream failed"
        )
        let cardErr = ServerCardError(.insecureURL, "Rejected http://upstream.internal.example/card")
        let statusErr = HTTPStatusError(
            statusCode: 502,
            headers: ["Authorization": "Bearer hdr-secret-val", "X-Request-Id": "req-1"]
        )

        var cases: [(MCPError, String)] = [
            (.transportError(nsURLErr), "URLError(code: -1001)"),
            (.transportError(decodingOfURL), "ResultDecodingError(Tools.Result): URLError(code: -1004)"),
            (.transportError(oauthErr), "OAuthAuthorizationError(code: authorizationServerMetadataDiscoveryFailed)"),
            (.transportError(cardErr), "ServerCardError(insecureURL)"),
            (.transportError(statusErr), "Server error: 502"),
        ]
        #if HTTPClient || !canImport(FoundationNetworking)
            let nativeURLErr = URLError(
                .cannotConnectToHost,
                userInfo: [
                    NSURLErrorFailingURLErrorKey: upstreamURL,
                    NSURLErrorFailingURLStringErrorKey: upstreamURL.absoluteString,
                ]
            )
            cases.append((.transportError(nativeURLErr), "URLError(code: \(URLError.cannotConnectToHost.rawValue))"))
        #endif
        for (mcpError, expectedSnippet) in cases {
            let wireData = try MCPJSON.makeEncoder().encode(mcpError)
            let wireText = String(decoding: wireData, as: UTF8.self)
            #expect(wireText.contains(expectedSnippet), "\(wireText)")
            #expect(!wireText.contains("upstream.internal.example"), "\(wireText)")
            #expect(!wireText.contains("wrap-pass"), "\(wireText)")
            #expect(!wireText.contains("wrap-q"), "\(wireText)")
            #expect(!wireText.contains("raw-body"), "\(wireText)")
            #expect(!wireText.contains("hdr-secret-val"), "\(wireText)")
        }
    }

    @Test("Server catches and redacts RequestStateBoundary.seal codec failures")
    func serverRedactsRequestStateSealFailure() async throws {
        struct SealFailingCodec: RequestStateCodec {
            func seal(_ plaintext: Data) async throws -> String {
                let kmsURL = URL(string: "https://u:seal-kms-pass@kms.internal.example/seal?k=seal-kms-q")!
                throw LogRedactionTests.makeURLLikeError(
                    code: -1004,
                    url: kmsURL,
                    localizedMessage: "cannot reach \(kmsURL.absoluteString)"
                )
            }
            func unseal(_ token: String) async throws -> Data { Data() }
        }

        let recorder = RedactionLogRecorder(level: .error)
        let logger = Logger(label: "test.seal.redaction") { _ in recorder }
        let server = Server(
            info: .init(name: "s", version: "1"),
            capabilities: .init(tools: .init()),
            requestStateProtection: RequestStateProtection(codec: SealFailingCodec())
        )
        await server.setHandler(for: CallTool.self) { _, _ in
            .inputRequired(
                .requests(["confirm": .elicitation(message: "proceed?")], requestState: "pending-state"))
        }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair(logger: logger)
        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }

        let client = Client(
            info: .init(name: "c", version: "1"),
            capabilities: .init(elicitation: .init(form: .init()))
        )
        try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }

        let err = await #expect(throws: MCPError.self) {
            _ = try await client.callTool(name: "ask")
        }
        if let err {
            let errText = "\(err)"
            #expect(errText.contains("Could not seal requestState"), "\(errText)")
            #expect(!errText.contains("kms.internal.example"), "\(errText)")
            #expect(!errText.contains("seal-kms-pass"), "\(errText)")
            #expect(!errText.contains("seal-kms-q"), "\(errText)")
        }
        #expect(!recorder.containsSubstring("seal-kms-pass"))
        #expect(!recorder.containsSubstring("seal-kms-q"))
        #expect(recorder.containsSubstring("https://kms.internal.example/seal"))
    }

    #if HTTPClient
    @Test("OAuthConfiguration and privateKeyJWT mirrors redact signing keys and secrets")
    func oauthConfigurationAndPrivateKeyJWTMirrors() {
        let key = P256.Signing.PrivateKey()
        let auth = OAuthConfiguration.TokenEndpointAuthentication.privateKeyJWT(
            clientID: "https://u:jwt-cid-pass@client.example.com/meta.json?k=jwt-cid-q",
            key: key
        )
        var config = OAuthConfiguration.clientCredentials(authentication: auth)
        config.endpointOverrides = .init(
            authorizationServer: URL(string: "https://u:as-pass@auth.example.com/as?k=as-q")!
        )
        for text in allRepresentationChannels(of: auth) + allRepresentationChannels(of: config) {
            #expect(!text.contains("jwt-cid-pass"), "\(text)")
            #expect(!text.contains("jwt-cid-q"), "\(text)")
            #expect(!text.contains("as-pass"), "\(text)")
            #expect(!text.contains("as-q"), "\(text)")
            #expect(text.contains("private_key_jwt"), "\(text)")
            #expect(text.contains("https://client.example.com/meta.json"), "\(text)")
        }
    }
    #endif

    @Test("MCPError.resourceNotFound bounds replacement work and redacts boundary-straddling URIs")
    func resourceNotFoundBoundedLiteralRedaction() {
        // Large "?" message with uri == "?" must terminate quickly and truncate cleanly at 256 scalars + "...".
        let hugeQ = String(repeating: "?", count: 100_000)
        let qError = MCPError.resourceNotFound(uri: "?", message: hugeQ)
        let qDesc = qError.errorDescription ?? ""
        #expect(qDesc.hasPrefix("<url><url>"))
        #expect(qDesc.hasSuffix("..."))
        #expect(qDesc.unicodeScalars.count == 259)
        #expect(!qDesc.contains("?"))

        // A secret URI straddling the 256-scalar truncation boundary is still redacted before truncation.
        let secretURI = "https://u:boundary-pass@secret.example.com/item?k=boundary-q"
        let prefix = String(repeating: "a", count: 250)
        let straddling = MCPError.resourceNotFound(uri: secretURI, message: prefix + secretURI + " tail")
        for text in allRepresentationChannels(of: straddling) {
            #expect(!text.contains("boundary-pass"), "\(text)")
            #expect(!text.contains("boundary-q"), "\(text)")
        }
        let sDesc = straddling.errorDescription ?? ""
        #expect(sDesc.hasPrefix(prefix + "https:"))
        #expect(sDesc.hasSuffix("..."))
        #expect(sDesc.unicodeScalars.count == 259)
    }

    @Test("Server bounded admission catch blocks and unseal rejection redact peer strings and errors")
    func serverAdmissionAndUnsealRedaction() async throws {
        actor FailingSendTransport: Transport {
            nonisolated let logger: Logger
            private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
            private let stream: AsyncThrowingStream<Data, Swift.Error>
            let sendError: any Swift.Error

            init(logger: Logger, sendError: any Swift.Error) {
                self.logger = logger
                self.sendError = sendError
                let (s, c) = AsyncThrowingStream.makeStream(of: Data.self)
                self.stream = s
                self.continuation = c
            }

            func connect() async throws {}
            func disconnect() async { continuation.finish() }
            func send(_ data: Data, options: TransportSendOptions) async throws { throw sendError }
            func receive() async -> AsyncThrowingStream<Data, Swift.Error> { stream }
            func enqueue(_ data: Data) { continuation.yield(data) }
        }

        let kmsURL = URL(string: "https://u:admit-pass@internal.example.com/send?k=admit-q")!
        let sendURLErr = Self.makeURLLikeError(
            code: -1004,
            url: kmsURL,
            localizedMessage: "failed to send to \(kmsURL.absoluteString)"
        )
        let recorder = RedactionLogRecorder(level: .warning)
        let logger = Logger(label: "test.admission.redaction") { _ in recorder }
        let transport = FailingSendTransport(logger: logger, sendError: sendURLErr)

        let server = Server(
            info: .init(name: "s", version: "1"),
            capabilities: .init(tools: .init()),
            configuration: .init(maximumConcurrentRequests: 2, maximumQueuedRequests: 4)
        )
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        // 1. Single admitted request whose response send fails hits executeAdmissionWork (3164).
        let singleReq = Data(
            #"{"jsonrpc":"2.0","id":"req\r\nforged","method":"tools/list\r\nforged","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#
                .utf8
        )
        await transport.enqueue(singleReq)

        // 2. Admitted batch whose delivery send fails hits deliverAdmissionBatch (3199).
        let batchReq = Data(
            #"[{"jsonrpc":"2.0","id":"b1","method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}]"#
                .utf8
        )
        await transport.enqueue(batchReq)

        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            let hasSingle = recorder.entries.contains { $0.message == "Error processing admitted request" }
            let hasBatch = recorder.entries.contains { $0.message == "Error delivering admitted batch" }
            if hasSingle && hasBatch { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let singleEntry = try #require(recorder.entries.first { $0.message == "Error processing admitted request" })
        #expect(singleEntry.metadata["requestId"] == "req??forged")
        #expect(singleEntry.metadata["method"] == "tools/list??forged")
        #expect(singleEntry.metadata["error"]?.contains("https://internal.example.com/send") == true)

        let batchEntry = try #require(recorder.entries.first { $0.message == "Error delivering admitted batch" })
        #expect(batchEntry.metadata["error"]?.contains("https://internal.example.com/send") == true)

        #expect(!recorder.containsSubstring("admit-pass"))
        #expect(!recorder.containsSubstring("admit-q"))
        #expect(!recorder.containsSubstring("\r\nforged"))

        // 3. Server requestState unseal failure redacts codec URLError secrets in warning logs and client error.
        struct UnsealFailingCodec: RequestStateCodec {
            func seal(_ plaintext: Data) async throws -> String { "tok" }
            func unseal(_ token: String) async throws -> Data {
                let u = URL(string: "https://u:unseal-kms-pass@kms.internal.example/unseal?k=unseal-kms-q")!
                throw LogRedactionTests.makeURLLikeError(code: -1004, url: u)
            }
        }
        let unsealRecorder = RedactionLogRecorder(level: .warning)
        let unsealLogger = Logger(label: "test.unseal.redaction") { _ in unsealRecorder }
        let unsealServer = Server(
            info: .init(name: "s", version: "1"),
            capabilities: .init(tools: .init()),
            requestStateProtection: RequestStateProtection(codec: UnsealFailingCodec())
        )
        await unsealServer.setHandler(for: CallTool.self) { _, _ in .init(content: [.text("ok")]) }
        let (cTransport, sTransport) = InMemoryTransport.makePair(logger: unsealLogger)
        try await unsealServer.start(transport: sTransport)
        defer { Task { await unsealServer.stop() } }

        let client = Client(info: .init(name: "c", version: "1"))
        try await client.connect(transport: cTransport)
        defer { Task { await client.disconnect() } }

        // Drive a stateless tools/call carrying a forged requestState directly over cTransport.
        let unsealReq = CallTool.request(
            .init(name: "ask", requestState: "forged-token-secret")
        )
        let unsealErr = await #expect(throws: MCPError.self) {
            _ = try await client.send(unsealReq).value
        }
        if let unsealErr {
            let text = "\(unsealErr)"
            #expect(!text.contains("unseal-kms-pass"), "\(text)")
            #expect(!text.contains("unseal-kms-q"), "\(text)")
            #expect(!text.contains("kms.internal.example"), "\(text)")
        }
        let warnEntry = try #require(unsealRecorder.entries.first { $0.message == "requestState rejected" })
        #expect(warnEntry.metadata["reason"]?.contains("https://kms.internal.example/unseal") == true)
        #expect(!unsealRecorder.containsSubstring("unseal-kms-pass"))
        #expect(!unsealRecorder.containsSubstring("unseal-kms-q"))
        #expect(!unsealRecorder.containsSubstring("forged-token-secret"))
    }
}
