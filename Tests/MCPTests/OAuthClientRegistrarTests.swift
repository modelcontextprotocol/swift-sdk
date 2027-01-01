#if HTTPClient
@preconcurrency import Foundation
import Crypto
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

#if swift(>=6.1)

    @Suite("OAuthClientRegistrar", .serialized)
    struct OAuthClientRegistrarTests {

        let registrar = OAuthClientRegistrar(urlValidator: OAuthURLPolicy())
        let registrationEndpoint = URL(string: "https://auth.example.com/register")!

        func makeASMetadata(
            registrationEndpoint: URL? = nil,
            tokenEndpointAuthMethodsSupported: [String]? = nil,
            clientIDMetadataDocumentSupported: Bool? = nil
        ) -> OAuthAuthorizationServerMetadata {
            OAuthAuthorizationServerMetadata(
                issuer: URL(string: "https://auth.example.com"),
                authorizationEndpoint: URL(string: "https://auth.example.com/authorize"),
                tokenEndpoint: URL(string: "https://auth.example.com/token"),
                registrationEndpoint: registrationEndpoint,
                codeChallengeMethodsSupported: ["S256"],
                tokenEndpointAuthMethodsSupported: tokenEndpointAuthMethodsSupported,
                clientIDMetadataDocumentSupported: clientIDMetadataDocumentSupported
            )
        }

        func makeConfig(
            authentication: OAuthConfiguration.TokenEndpointAuthentication = .dynamicRegistration
        ) -> OAuthConfiguration {
            .clientCredentials(authentication: authentication)
        }

        func successRegistrationBody(clientID: String = "registered-client") throws -> Data {
            let dict: [String: Any] = ["client_id": clientID]
            return try JSONSerialization.data(withJSONObject: dict)
        }

        // MARK: - Skip Conditions

        @Test("Returns nil when authentication uses pre-configured client credentials")
        func testRegisterReturnsNilForNonNoneAuth() async throws {
            let config = makeConfig(
                authentication: .clientSecretBasic(clientID: "id", clientSecret: "secret"))
            let (session, _) = makeIsolatedSession()
            let result = try await registrar.register(
                configuration: config,
                asMetadata: makeASMetadata(),
                allowingLoopback: false,
                session: session
            )
            #expect(result == nil)
        }

        @Test("Returns nil when no registration endpoint and no CIMD")
        func testRegisterReturnsNilWithoutRegistrationEndpoint() async throws {
            let config = makeConfig(authentication: .publicClient(clientID: "plain-client-id"))
            let (session, _) = makeIsolatedSession()
            let result = try await registrar.register(
                configuration: config,
                asMetadata: makeASMetadata(registrationEndpoint: nil),
                allowingLoopback: false,
                session: session
            )
            #expect(result == nil)
        }

        // Without this, the authorization request carried `client_id=` and
        // the server answered invalid_client.
        @Test(
            "Throws registrationInformationRequired without a client ID or a registration endpoint",
            arguments: [OAuthConfiguration.GrantType.authorizationCode, .clientCredentials])
        func testRegisterThrowsWithoutClientIDOrEndpoint(grantType: OAuthConfiguration.GrantType) async throws {
            let config = OAuthConfiguration(grantType: grantType, authentication: .dynamicRegistration)
            let (session, _) = makeIsolatedSession()
            await #expect(throws: OAuthAuthorizationError.registrationInformationRequired) {
                try await registrar.register(
                    configuration: config,
                    asMetadata: makeASMetadata(registrationEndpoint: nil),
                    allowingLoopback: false,
                    session: session
                )
            }
        }

        @Test("A pre-registered plain client ID is not registered again")
        func testRegisterSkipsPreRegisteredClientID() async throws {
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                Issue.record("the registration endpoint must not be called")
                let response = HTTPURLResponse(
                    url: self.registrationEndpoint, statusCode: 201,
                    httpVersion: nil, headerFields: nil)!
                return (response, try self.successRegistrationBody())
            }
            let result = try await registrar.register(
                configuration: makeConfig(authentication: .publicClient(clientID: "plain-client-id")),
                asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                allowingLoopback: false,
                session: session
            )
            #expect(result == nil)
        }

        // MARK: - CIMD

        @Test("Skips registration for clientIDMetadataDocument when server supports CIMD")
        func testRegisterSkipsWhenServerSupportsCIMD() async throws {
            let cimdURL = URL(string: "https://client.example.com/metadata.json")!
            let config = makeConfig(authentication: .clientIDMetadataDocument(cimdURL))
            let asMetadata = OAuthAuthorizationServerMetadata(
                issuer: URL(string: "https://auth.example.com"),
                authorizationEndpoint: URL(string: "https://auth.example.com/authorize"),
                tokenEndpoint: URL(string: "https://auth.example.com/token"),
                registrationEndpoint: registrationEndpoint,
                codeChallengeMethodsSupported: ["S256"],
                tokenEndpointAuthMethodsSupported: nil,
                clientIDMetadataDocumentSupported: true
            )
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                Issue.record("the registration endpoint must not be called when CIMD is supported")
                let response = HTTPURLResponse(
                    url: self.registrationEndpoint, statusCode: 201,
                    httpVersion: nil, headerFields: nil)!
                return (response, try self.successRegistrationBody())
            }

            let result = try await registrar.register(
                configuration: config,
                asMetadata: asMetadata,
                allowingLoopback: false,
                session: session
            )
            #expect(result == nil)
        }

        @Test("Throws invalidClientIDMetadataURL when CIMD URL is not HTTPS with a path")
        func testRegisterThrowsInvalidCIMDURL() async throws {
            let invalidURL = URL(string: "http://client.example.com/metadata.json")!
            let config = makeConfig(authentication: .clientIDMetadataDocument(invalidURL))
            let (session, _) = makeIsolatedSession()

            // Must reject invalid CIMD URLs whether or not the server advertises CIMD support.
            for supportsCIMD in [true, false] {
                let asMetadata = OAuthAuthorizationServerMetadata(
                    issuer: URL(string: "https://auth.example.com"),
                    authorizationEndpoint: nil, tokenEndpoint: nil,
                    registrationEndpoint: nil, codeChallengeMethodsSupported: nil,
                    tokenEndpointAuthMethodsSupported: nil, clientIDMetadataDocumentSupported: supportsCIMD
                )
                let error = await #expect(throws: OAuthAuthorizationError.self) {
                    try await registrar.register(
                        configuration: config,
                        asMetadata: asMetadata,
                        allowingLoopback: false,
                        session: session
                    )
                }
                #expect(error == .makeInvalidClientIDMetadataURL(invalidURL.absoluteString))
            }
        }

        @Test("Pre-registered publicClient skips registration even when clientID has a URL or URN scheme")
        func testRegisterSkipsPublicClientWithURLShapedID() async throws {
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                Issue.record("the registration endpoint must not be called for a pre-registered publicClient")
                let response = HTTPURLResponse(
                    url: self.registrationEndpoint, statusCode: 201,
                    httpVersion: nil, headerFields: nil)!
                return (response, try self.successRegistrationBody())
            }
            for clientID in ["urn:example:client:123", "http://legacy-client.example.com"] {
                let asMetadata = OAuthAuthorizationServerMetadata(
                    issuer: URL(string: "https://auth.example.com"),
                    authorizationEndpoint: nil, tokenEndpoint: nil,
                    registrationEndpoint: registrationEndpoint, codeChallengeMethodsSupported: nil,
                    tokenEndpointAuthMethodsSupported: nil, clientIDMetadataDocumentSupported: true
                )
                let result = try await registrar.register(
                    configuration: makeConfig(authentication: .publicClient(clientID: clientID)),
                    asMetadata: asMetadata,
                    allowingLoopback: false,
                    session: session
                )
                #expect(result == nil)
            }
        }

        @Test("Throws when clientID is HTTPS URL with path but server does not support CIMD")
        func testRegisterThrowsCIMDNotSupported() async throws {
            let config = makeConfig(
                authentication: .clientIDMetadataDocument(URL(string: "https://client.example.com/metadata.json")!))
            let asMetadata = OAuthAuthorizationServerMetadata(
                issuer: nil, authorizationEndpoint: nil, tokenEndpoint: nil,
                registrationEndpoint: nil, codeChallengeMethodsSupported: nil,
                tokenEndpointAuthMethodsSupported: nil, clientIDMetadataDocumentSupported: false
            )
            let (session, _) = makeIsolatedSession()

            await #expect(throws: OAuthAuthorizationError.self) {
                try await registrar.register(
                    configuration: config,
                    asMetadata: asMetadata,
                    allowingLoopback: false,
                    session: session
                )
            }
        }

        // MARK: - Successful Registration

        @Test("Returns registration response and updated authentication on success")
        func testRegisterSucceeds() async throws {
            let body = try successRegistrationBody(clientID: "registered-client")
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                let response = HTTPURLResponse(
                    url: self.registrationEndpoint, statusCode: 201,
                    httpVersion: nil, headerFields: nil)!
                return (response, body)
            }

            let config = makeConfig(authentication: .dynamicRegistration)
            let result = try await registrar.register(
                configuration: config,
                asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                allowingLoopback: false,
                session: session
            )

            let resultValue = try #require(result)
            let expected = OAuthConfiguration.TokenEndpointAuthentication.publicClient(clientID: "registered-client")
            #expect(resultValue.updatedAuthentication == expected)
        }

        @Test("A 4xx registration response throws registrationRequestFailed with its OAuth error")
        func testRegisterThrowsOn4xx() async throws {
            let errorBody = try JSONSerialization.data(
                withJSONObject: ["error": "invalid_client_metadata"])
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                let response = HTTPURLResponse(
                    url: self.registrationEndpoint, statusCode: 400,
                    httpVersion: nil, headerFields: nil)!
                return (response, errorBody)
            }

            let config = makeConfig(authentication: .dynamicRegistration)
            let error = await #expect(throws: OAuthAuthorizationError.self) {
                try await registrar.register(
                    configuration: config,
                    asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                    allowingLoopback: false,
                    session: session
                )
            }
            #expect(error == .makeRegistrationRequestFailed(statusCode: 400, oauthError: "invalid_client_metadata"))
        }

        @Test("A 5xx registration response throws registrationRequestFailed with its status")
        func testRegisterThrowsOn5xx() async throws {
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                let response = HTTPURLResponse(
                    url: self.registrationEndpoint, statusCode: 503,
                    httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }

            let config = makeConfig(authentication: .dynamicRegistration)
            let error = await #expect(throws: OAuthAuthorizationError.self) {
                try await registrar.register(
                    configuration: config,
                    asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                    allowingLoopback: false,
                    session: session
                )
            }
            #expect(error == .makeRegistrationRequestFailed(statusCode: 503, oauthError: nil))
        }

        @Test("An unreadable registration response throws registrationResponseInvalid")
        func testRegisterThrowsOnUnreadableResponse() async throws {
            // No client_id: not a client information response (RFC 7591 §3.2.1).
            let body = try JSONSerialization.data(withJSONObject: ["client_secret": "registration-secret"])
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                let response = HTTPURLResponse(
                    url: self.registrationEndpoint, statusCode: 201,
                    httpVersion: nil, headerFields: nil)!
                return (response, body)
            }

            let error = await #expect(throws: OAuthAuthorizationError.self) {
                try await registrar.register(
                    configuration: makeConfig(authentication: .dynamicRegistration),
                    asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                    allowingLoopback: false,
                    session: session
                )
            }
            #expect(error == .registrationResponseInvalid)
            #expect(error?.localizedDescription.contains("registration-secret") == false)
        }

        @Test("A registration response that is not HTTP throws registrationRequestFailed without a status")
        func testRegisterThrowsOnNonHTTPResponse() async throws {
            let error = await #expect(throws: OAuthAuthorizationError.self) {
                try await registrar.register(
                    configuration: makeConfig(authentication: .dynamicRegistration),
                    asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                    allowingLoopback: false,
                    session: NonHTTPResponseURLProtocol.makeSession()
                )
            }
            #expect(error == .makeRegistrationRequestFailed(statusCode: nil, oauthError: nil))
        }

        // MARK: - Loopback registration endpoints

        @Test("A loopback registration endpoint is refused before a request unless loopback is allowed")
        func testRegisterRefusesLoopbackEndpoint() async throws {
            let loopbackEndpoint = URL(string: "https://127.0.0.1:9443/register")!
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                Issue.record("no request may be sent to a refused registration endpoint: \(request.url!)")
                let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
                return (response, try self.successRegistrationBody())
            }

            let error = await #expect(throws: OAuthAuthorizationError.self) {
                try await registrar.register(
                    configuration: makeConfig(authentication: .dynamicRegistration),
                    asMetadata: makeASMetadata(registrationEndpoint: loopbackEndpoint),
                    allowingLoopback: false,
                    session: session
                )
            }
            #expect(
                error
                    == .makePrivateIPAddressBlocked(
                        context: "Client registration endpoint", url: loopbackEndpoint.absoluteString))
        }

        @Test("A loopback registration endpoint is used when loopback is allowed")
        func testRegisterAllowsLoopbackEndpoint() async throws {
            let loopbackEndpoint = URL(string: "https://localhost:9443/register")!
            let body = try successRegistrationBody(clientID: "local-client")
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
                return (response, body)
            }

            let result = try await registrar.register(
                configuration: makeConfig(authentication: .dynamicRegistration),
                asMetadata: makeASMetadata(registrationEndpoint: loopbackEndpoint),
                allowingLoopback: true,
                session: session
            )

            #expect(try #require(result).updatedAuthentication == .publicClient(clientID: "local-client"))
        }

        // MARK: - TokenEndpointAuthentication apply

        @Test("Each TokenEndpointAuthentication factory produces the expected token request parameters and headers")
        func testTokenEndpointAuthenticationApply() async throws {
            let tokenEndpoint = URL(string: "https://auth.example.com/token")!
            let issuer = "https://auth.example.com"

            // clientSecretBasic
            do {
                var request = URLRequest(url: tokenEndpoint)
                var body: [String: String] = [:]
                try await OAuthConfiguration.TokenEndpointAuthentication
                    .clientSecretBasic(clientID: "id", clientSecret: "secret")
                    .apply(to: &request, bodyParameters: &body, tokenEndpoint: tokenEndpoint, issuer: issuer)
                #expect(body.isEmpty)
                let expectedBasic = Data("id:secret".utf8).base64EncodedString()
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic \(expectedBasic)")
            }

            // clientSecretPost
            do {
                var request = URLRequest(url: tokenEndpoint)
                var body: [String: String] = [:]
                try await OAuthConfiguration.TokenEndpointAuthentication
                    .clientSecretPost(clientID: "id", clientSecret: "secret")
                    .apply(to: &request, bodyParameters: &body, tokenEndpoint: tokenEndpoint, issuer: issuer)
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                #expect(body == ["client_id": "id", "client_secret": "secret"])
            }

            // publicClient
            do {
                var request = URLRequest(url: tokenEndpoint)
                var body: [String: String] = [:]
                try await OAuthConfiguration.TokenEndpointAuthentication
                    .publicClient(clientID: "pub-client")
                    .apply(to: &request, bodyParameters: &body, tokenEndpoint: tokenEndpoint, issuer: issuer)
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                #expect(body == ["client_id": "pub-client"])
            }

            // dynamicRegistration (before registration completes: omits client_id)
            do {
                var request = URLRequest(url: tokenEndpoint)
                var body: [String: String] = [:]
                try await OAuthConfiguration.TokenEndpointAuthentication
                    .dynamicRegistration
                    .apply(to: &request, bodyParameters: &body, tokenEndpoint: tokenEndpoint, issuer: issuer)
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                #expect(body.isEmpty)
            }

            // unauthenticated (sends no credentials, never registers, and ignores registered(...))
            do {
                var request = URLRequest(url: tokenEndpoint)
                var body: [String: String] = [:]
                let unauth = OAuthConfiguration.TokenEndpointAuthentication.unauthenticated
                try await unauth
                    .apply(to: &request, bodyParameters: &body, tokenEndpoint: tokenEndpoint, issuer: issuer)
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                #expect(body.isEmpty)
                #expect(try unauth.registered(clientID: "assigned", clientSecret: "sec") == .unauthenticated)

                let registrar = OAuthClientRegistrar(urlValidator: OAuthURLPolicy())
                let metadata = OAuthAuthorizationServerMetadata(
                    issuer: URL(string: "https://auth.example.com"),
                    authorizationEndpoint: URL(string: "https://auth.example.com/authorize"),
                    tokenEndpoint: tokenEndpoint,
                    registrationEndpoint: URL(string: "https://auth.example.com/register"),
                    codeChallengeMethodsSupported: ["S256"],
                    tokenEndpointAuthMethodsSupported: nil,
                    clientIDMetadataDocumentSupported: nil)
                let (session, _) = makeIsolatedSession()
                let regResult = try await registrar.register(
                    configuration: .clientCredentials(authentication: .unauthenticated),
                    asMetadata: metadata,
                    allowingLoopback: false,
                    session: session)
                #expect(regResult == nil)
            }

            // clientIDMetadataDocument
            do {
                let cimdURL = URL(string: "https://client.example.com/metadata.json")!
                var request = URLRequest(url: tokenEndpoint)
                var body: [String: String] = [:]
                try await OAuthConfiguration.TokenEndpointAuthentication
                    .clientIDMetadataDocument(cimdURL)
                    .apply(to: &request, bodyParameters: &body, tokenEndpoint: tokenEndpoint, issuer: issuer)
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                #expect(body == ["client_id": cimdURL.absoluteString])
            }

            // privateKeyJWT(clientID:assertionProvider:)
            do {
                var request = URLRequest(url: tokenEndpoint)
                var body: [String: String] = [:]
                actor ContextCapture {
                    var value: OAuthConfiguration.ClientAssertionContext?
                    func set(_ v: OAuthConfiguration.ClientAssertionContext) { value = v }
                }
                let capture = ContextCapture()
                try await OAuthConfiguration.TokenEndpointAuthentication
                    .privateKeyJWT(clientID: "jwt-client") { context in
                        await capture.set(context)
                        return "custom-assertion"
                    }
                    .apply(to: &request, bodyParameters: &body, tokenEndpoint: tokenEndpoint, issuer: issuer)
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                #expect(
                    body == [
                        "client_id": "jwt-client",
                        "client_assertion_type": "urn:ietf:params:oauth:client-assertion-type:jwt-bearer",
                        "client_assertion": "custom-assertion",
                    ])
                let context = try #require(await capture.value)
                #expect(context.clientID == "jwt-client")
                #expect(context.tokenEndpoint == tokenEndpoint)
                #expect(context.issuer == issuer)
            }

            // privateKeyJWT(clientID:key:lifetime:)
            do {
                var request = URLRequest(url: tokenEndpoint)
                var body: [String: String] = [:]
                let key = P256.Signing.PrivateKey()
                try await OAuthConfiguration.TokenEndpointAuthentication
                    .privateKeyJWT(clientID: "key-client", key: key)
                    .apply(to: &request, bodyParameters: &body, tokenEndpoint: tokenEndpoint, issuer: issuer)
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                #expect(body["client_id"] == "key-client")
                #expect(
                    body["client_assertion_type"]
                        == "urn:ietf:params:oauth:client-assertion-type:jwt-bearer")
                let assertion = try #require(body["client_assertion"])
                #expect(assertion.split(separator: ".").count == 3)
            }
        }

        // MARK: - Request-side token_endpoint_auth_method negotiation (RFC 7591 §2)

        @Test(
            "Negotiates token_endpoint_auth_method from server metadata and grant type",
            arguments: [
                // authorization_code prefers public ("none"), then basic, then post
                (OAuthConfiguration.GrantType.authorizationCode, nil as [String]?, "none" as String?),
                (.authorizationCode, ["none"], "none"),
                (.authorizationCode, ["client_secret_basic", "none"], "none"),
                (.authorizationCode, ["none", "client_secret_basic", "client_secret_post"], "none"),
                (.authorizationCode, ["client_secret_basic"], "client_secret_basic"),
                (.authorizationCode, ["client_secret_post"], "client_secret_post"),
                (.authorizationCode, ["client_secret_basic", "client_secret_post"], "client_secret_basic"),
                (.authorizationCode, ["client_secret_post", "client_secret_basic"], "client_secret_basic"),
                (.authorizationCode, [], nil),
                // client_credentials requires confidential auth (RFC 6749 §4.4.2): basic, then post, never "none"
                (.clientCredentials, nil, "client_secret_basic"),
                (.clientCredentials, ["none", "client_secret_basic", "client_secret_post"], "client_secret_basic"),
                (.clientCredentials, ["none", "client_secret_post"], "client_secret_post"),
                (.clientCredentials, ["client_secret_basic"], "client_secret_basic"),
                (.clientCredentials, ["client_secret_post"], "client_secret_post"),
                (.clientCredentials, ["client_secret_post", "client_secret_basic"], "client_secret_basic"),
                (.clientCredentials, [], nil),
            ]
        )
        func testRegisterNegotiatesTokenEndpointAuthMethod(
            grantType: OAuthConfiguration.GrantType,
            supportedMethods: [String]?,
            expectedSentMethod: String?
        ) async throws {
            actor BodyCapture {
                var body: Data?
                func set(_ data: Data) { body = data }
            }
            let capture = BodyCapture()
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let data = readRequestBody(request) ?? Data()
                await capture.set(data)
                let response = HTTPURLResponse(
                    url: self.registrationEndpoint, statusCode: 201,
                    httpVersion: nil, headerFields: nil)!
                let responseDict: [String: Any] =
                    if let expectedSentMethod,
                        expectedSentMethod == "client_secret_basic" || expectedSentMethod == "client_secret_post"
                    {
                        [
                            "client_id": "registered-client",
                            "client_secret": "issued-secret",
                            "token_endpoint_auth_method": expectedSentMethod,
                        ]
                    } else {
                        [
                            "client_id": "registered-client",
                            "token_endpoint_auth_method": "none",
                        ]
                    }
                return (response, try JSONSerialization.data(withJSONObject: responseDict))
            }

            let config = OAuthConfiguration(
                grantType: grantType,
                authentication: .dynamicRegistration,
                authorizationRedirectURI: grantType == .authorizationCode
                    ? URL(string: "http://127.0.0.1:3000/callback") : nil
            )
            let result = try await registrar.register(
                configuration: config,
                asMetadata: makeASMetadata(
                    registrationEndpoint: registrationEndpoint,
                    tokenEndpointAuthMethodsSupported: supportedMethods
                ),
                allowingLoopback: false,
                session: session
            )

            #expect(result != nil)
            let bodyData = try #require(await capture.body)
            let payload = try #require(
                try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
            if let expectedSentMethod {
                #expect(payload["token_endpoint_auth_method"] as? String == expectedSentMethod)
            } else {
                #expect(payload["token_endpoint_auth_method"] == nil)
            }
        }

        @Test("Omitted response token_endpoint_auth_method adopts negotiated client_secret_post")
        func testRegisterOmittedResponseMethodAdoptsRequestedClientSecretPost() async throws {
            let responses: [[String: Any]] = [
                ["client_id": "post-id", "client_secret": "post-secret"],
                [
                    "client_id": "post-id",
                    "client_secret": "post-secret",
                    "token_endpoint_auth_method": "  \n ",
                ],
            ]

            for responseDict in responses {
                let body = try JSONSerialization.data(withJSONObject: responseDict)
                let (session, key) = makeIsolatedSession()
                await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                    let response = HTTPURLResponse(
                        url: self.registrationEndpoint, statusCode: 201,
                        httpVersion: nil, headerFields: nil)!
                    return (response, body)
                }

                let result = try await registrar.register(
                    configuration: makeConfig(authentication: .dynamicRegistration),
                    asMetadata: makeASMetadata(
                        registrationEndpoint: registrationEndpoint,
                        tokenEndpointAuthMethodsSupported: ["client_secret_post"]
                    ),
                    allowingLoopback: false,
                    session: session
                )
                #expect(
                    try #require(result).updatedAuthentication
                        == .clientSecretPost(clientID: "post-id", clientSecret: "post-secret"))
            }
        }

        @Test("CIMD fallback and empty publicClient negotiate token_endpoint_auth_method")
        func testCIMDFallbackAndEmptyPublicClientNegotiateAuthMethod() async throws {
            let cimdURL = URL(string: "https://client.example.com/metadata.json")!
            let configs: [OAuthConfiguration.TokenEndpointAuthentication] = [
                .clientIDMetadataDocument(cimdURL),
                .publicClient(clientID: ""),
            ]

            for auth in configs {
                actor MethodCapture {
                    var method: String?
                    func set(_ value: String?) { method = value }
                }
                let capture = MethodCapture()
                let (session, key) = makeIsolatedSession()
                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    let data = readRequestBody(request) ?? Data()
                    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                    await capture.set(json?["token_endpoint_auth_method"] as? String)
                    let body = try JSONSerialization.data(withJSONObject: [
                        "client_id": "dcr-id",
                        "client_secret": "dcr-secret",
                        "token_endpoint_auth_method": "client_secret_post",
                    ])
                    let response = HTTPURLResponse(
                        url: self.registrationEndpoint, statusCode: 201,
                        httpVersion: nil, headerFields: nil)!
                    return (response, body)
                }

                let result = try await registrar.register(
                    configuration: makeConfig(authentication: auth),
                    asMetadata: makeASMetadata(
                        registrationEndpoint: registrationEndpoint,
                        tokenEndpointAuthMethodsSupported: ["client_secret_post"],
                        clientIDMetadataDocumentSupported: false
                    ),
                    allowingLoopback: false,
                    session: session
                )

                #expect(await capture.method == "client_secret_post")
                #expect(
                    try #require(result).updatedAuthentication
                        == .clientSecretPost(clientID: "dcr-id", clientSecret: "dcr-secret"))
            }
        }

        // MARK: - Response-side auth method & secret handling (RFC 7591 §2, §3.2.1)

        @Test("Adopts client_secret_basic, client_secret_post, none, and omitted method from registration response")
        func testRegisterResponseAuthMethods() async throws {
            let cases:
                [(
                    response: [String: Any],
                    expected: OAuthConfiguration.TokenEndpointAuthentication
                )] = [
                    (
                        [
                            "client_id": "basic-id",
                            "client_secret": "basic-secret",
                            "token_endpoint_auth_method": "client_secret_basic",
                        ],
                        .clientSecretBasic(clientID: "basic-id", clientSecret: "basic-secret")
                    ),
                    (
                        [
                            "client_id": "post-id",
                            "client_secret": "post-secret",
                            "token_endpoint_auth_method": "client_secret_post",
                        ],
                        .clientSecretPost(clientID: "post-id", clientSecret: "post-secret")
                    ),
                    (
                        [
                            "client_id": "pub-id",
                            "token_endpoint_auth_method": "none",
                        ],
                        .publicClient(clientID: "pub-id")
                    ),
                    (
                        [
                            "client_id": "pub-with-secret-id",
                            "client_secret": "ignored-secret",
                            "token_endpoint_auth_method": "none",
                        ],
                        .publicClient(clientID: "pub-with-secret-id")
                    ),
                    (
                        // RFC 7591 §2: omitted token_endpoint_auth_method defaults to client_secret_basic
                        // when a non-empty client_secret is returned.
                        [
                            "client_id": "default-basic-id",
                            "client_secret": "default-secret",
                        ],
                        .clientSecretBasic(clientID: "default-basic-id", clientSecret: "default-secret")
                    ),
                    (
                        // Whitespace-only token_endpoint_auth_method is treated as omitted.
                        [
                            "client_id": "ws-basic-id",
                            "client_secret": "ws-secret",
                            "token_endpoint_auth_method": "  \n ",
                        ],
                        .clientSecretBasic(clientID: "ws-basic-id", clientSecret: "ws-secret")
                    ),
                    (
                        // Omitted method with no secret -> public client.
                        [
                            "client_id": "default-pub-id",
                        ],
                        .publicClient(clientID: "default-pub-id")
                    ),
                    (
                        // Omitted method with empty secret -> public client.
                        [
                            "client_id": "empty-secret-pub-id",
                            "client_secret": "",
                            "token_endpoint_auth_method": " ",
                        ],
                        .publicClient(clientID: "empty-secret-pub-id")
                    ),
                ]

            for testCase in cases {
                let body = try JSONSerialization.data(withJSONObject: testCase.response)
                let (session, key) = makeIsolatedSession()
                await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                    let response = HTTPURLResponse(
                        url: self.registrationEndpoint, statusCode: 201,
                        httpVersion: nil, headerFields: nil)!
                    return (response, body)
                }

                let result = try await registrar.register(
                    configuration: makeConfig(authentication: .dynamicRegistration),
                    asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                    allowingLoopback: false,
                    session: session
                )
                #expect(try #require(result).updatedAuthentication == testCase.expected)
            }
        }

        @Test("Rejects invalid registration responses with registrationResponseInvalid")
        func testRegisterRejectsInvalidResponses() async throws {
            let invalidResponses: [(body: [String: Any], expectedDetailFragment: String)] = [
                // Empty client_id
                (["client_id": "", "token_endpoint_auth_method": "none"], "client_id"),
                // client_secret_basic without secret or with empty secret
                (["client_id": "id", "token_endpoint_auth_method": "client_secret_basic"], "client_secret_basic"),
                (
                    ["client_id": "id", "client_secret": "", "token_endpoint_auth_method": "client_secret_basic"],
                    "client_secret_basic"
                ),
                // client_secret_post without secret or with empty secret
                (["client_id": "id", "token_endpoint_auth_method": "client_secret_post"], "client_secret_post"),
                (
                    ["client_id": "id", "client_secret": "", "token_endpoint_auth_method": "client_secret_post"],
                    "client_secret_post"
                ),
                // Unsupported methods
                (
                    [
                        "client_id": "id",
                        "client_secret": "top-secret-value",
                        "token_endpoint_auth_method": "private_key_jwt",
                    ],
                    "private_key_jwt"
                ),
                (
                    [
                        "client_id": "id",
                        "client_secret": "top-secret-value",
                        "token_endpoint_auth_method": "client_secret_jwt",
                    ],
                    "client_secret_jwt"
                ),
                (
                    [
                        "client_id": "id",
                        "client_secret": "top-secret-value",
                        "token_endpoint_auth_method": "tls_client_auth",
                    ],
                    "tls_client_auth"
                ),
            ]

            for testCase in invalidResponses {
                let body = try JSONSerialization.data(withJSONObject: testCase.body)
                let (session, key) = makeIsolatedSession()
                await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                    let response = HTTPURLResponse(
                        url: self.registrationEndpoint, statusCode: 201,
                        httpVersion: nil, headerFields: nil)!
                    return (response, body)
                }

                let error = await #expect(throws: OAuthAuthorizationError.self) {
                    try await registrar.register(
                        configuration: makeConfig(authentication: .dynamicRegistration),
                        asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                        allowingLoopback: false,
                        session: session
                    )
                }
                #expect(error?.code == .registrationResponseInvalid)
                #expect(error?.detail?.contains(testCase.expectedDetailFragment) == true)
                #expect(error?.errorDescription?.contains(testCase.expectedDetailFragment) == true)
                #expect(error?.localizedDescription.contains("top-secret-value") == false)
            }
        }

        @Test(
            "Fails early with registrationInformationRequired when server advertises only unsupported auth methods",
            arguments: [
                (OAuthConfiguration.GrantType.authorizationCode, ["private_key_jwt"]),
                (.authorizationCode, ["tls_client_auth"]),
                (.clientCredentials, ["none"]),
                (.clientCredentials, ["private_key_jwt"]),
            ]
        )
        func testRegisterFailsEarlyWhenOnlyUnsupportedMethodsAdvertised(
            grantType: OAuthConfiguration.GrantType,
            supportedMethods: [String]
        ) async throws {
            actor Counter {
                var count = 0
                func increment() { count += 1 }
            }
            let counter = Counter()
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                await counter.increment()
                let response = HTTPURLResponse(
                    url: self.registrationEndpoint, statusCode: 201,
                    httpVersion: nil, headerFields: nil)!
                return (response, Data(#"{"client_id":"should-not-post"}"#.utf8))
            }

            let config = OAuthConfiguration(
                grantType: grantType,
                authentication: .dynamicRegistration,
                authorizationRedirectURI: grantType == .authorizationCode
                    ? URL(string: "http://127.0.0.1:3000/callback") : nil
            )
            let error = await #expect(throws: OAuthAuthorizationError.self) {
                try await registrar.register(
                    configuration: config,
                    asMetadata: makeASMetadata(
                        registrationEndpoint: registrationEndpoint,
                        tokenEndpointAuthMethodsSupported: supportedMethods
                    ),
                    allowingLoopback: false,
                    session: session
                )
            }
            let thrown = try #require(error)
            #expect(OAuthAuthorizationError.registrationInformationRequired ~= thrown)
            #expect(thrown.code == .registrationInformationRequired)
            #expect(thrown.detail?.contains(grantType.rawValue) == true)
            for method in supportedMethods {
                #expect(thrown.detail?.contains(method) == true)
                #expect(thrown.errorDescription?.contains(method) == true)
            }
            #expect(await counter.count == 0)
        }

        @Test("Early registrationInformationRequired detail bounds and sanitizes advertised methods")
        func testEarlyRegistrationInformationRequiredBoundsAndSanitizesAdvertisedMethods() async throws {
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                Issue.record("Should fail before sending any HTTP request")
                return (HTTPURLResponse(url: self.registrationEndpoint, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }

            let noisyMethod = "bad\r\n\t\u{202E}" + String(repeating: "m", count: 100)
            let manyMethods = [noisyMethod] + (2...10).map { "custom_method_\($0)" }
            let error = await #expect(throws: OAuthAuthorizationError.self) {
                try await registrar.register(
                    configuration: makeConfig(authentication: .dynamicRegistration),
                    asMetadata: makeASMetadata(
                        registrationEndpoint: registrationEndpoint,
                        tokenEndpointAuthMethodsSupported: manyMethods
                    ),
                    allowingLoopback: false,
                    session: session
                )
            }
            let detail = try #require(error?.detail)
            #expect(error?.code == .registrationInformationRequired)
            #expect(detail.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) })
            #expect(!detail.contains("\r"))
            #expect(!detail.contains("\n"))
            #expect(!detail.contains("\u{202E}"))
            let expectedFirstEntry = "bad????" + String(repeating: "m", count: 57) + "..."
            #expect(detail.contains("[\(expectedFirstEntry), "))
            #expect(detail.contains("custom_method_8"))
            #expect(!detail.contains("custom_method_9"))
            #expect(detail.hasSuffix(", ...]"))
        }

        @Test("registerOutcome distinguishes post-creation rejections from empty client_id and decode failures")
        func testRegisterOutcomeDistinguishesRejectedClientFromRetriableFailures() async throws {
            let (session, key) = makeIsolatedSession()

            // Non-empty client_id + unsupported method -> .rejectedClient
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                let response = HTTPURLResponse(
                    url: self.registrationEndpoint, statusCode: 201,
                    httpVersion: nil, headerFields: nil)!
                let body = Data(
                    #"{"client_id":"orphaned-id","token_endpoint_auth_method":"tls_client_auth"}"#.utf8)
                return (response, body)
            }
            let rejected = try await registrar.registerOutcome(
                configuration: makeConfig(authentication: .dynamicRegistration),
                asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                allowingLoopback: false,
                session: session
            )
            guard case .rejectedClient(let rejectedError) = rejected else {
                Issue.record("Expected .rejectedClient, got \(rejected)")
                return
            }
            #expect(rejectedError.code == .registrationResponseInvalid)
            #expect(rejectedError.detail?.contains("tls_client_auth") == true)

            // Non-empty client_id + missing client_secret for secret-based method -> .rejectedClient
            for method in ["client_secret_basic", "client_secret_post"] {
                await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                    let response = HTTPURLResponse(
                        url: self.registrationEndpoint, statusCode: 201,
                        httpVersion: nil, headerFields: nil)!
                    let body = Data(
                        #"{"client_id":"orphaned-\#(method)","token_endpoint_auth_method":"\#(method)"}"#.utf8)
                    return (response, body)
                }
                let missingSecret = try await registrar.registerOutcome(
                    configuration: makeConfig(authentication: .dynamicRegistration),
                    asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                    allowingLoopback: false,
                    session: session
                )
                guard case .rejectedClient(let missingSecretError) = missingSecret else {
                    Issue.record("Expected .rejectedClient for \(method) without secret, got \(missingSecret)")
                    return
                }
                #expect(missingSecretError.code == .registrationResponseInvalid)
                #expect(missingSecretError.detail?.contains(method) == true)
            }

            // Empty client_id -> throws (not .rejectedClient)
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                let response = HTTPURLResponse(
                    url: self.registrationEndpoint, statusCode: 201,
                    httpVersion: nil, headerFields: nil)!
                return (response, Data(#"{"client_id":"","token_endpoint_auth_method":"none"}"#.utf8))
            }
            let emptyIDError = await #expect(throws: OAuthAuthorizationError.self) {
                try await registrar.registerOutcome(
                    configuration: makeConfig(authentication: .dynamicRegistration),
                    asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                    allowingLoopback: false,
                    session: session
                )
            }
            #expect(emptyIDError?.code == .registrationResponseInvalid)
            #expect(emptyIDError?.detail == "empty client_id")

            // Missing client_id (decode failure) -> throws (not .rejectedClient)
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                let response = HTTPURLResponse(
                    url: self.registrationEndpoint, statusCode: 201,
                    httpVersion: nil, headerFields: nil)!
                return (response, Data(#"{"token_endpoint_auth_method":"none"}"#.utf8))
            }
            let missingIDError = await #expect(throws: OAuthAuthorizationError.self) {
                try await registrar.registerOutcome(
                    configuration: makeConfig(authentication: .dynamicRegistration),
                    asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                    allowingLoopback: false,
                    session: session
                )
            }
            #expect(missingIDError == .registrationResponseInvalid)
        }

        @Test("Unsupported peer token_endpoint_auth_method in error detail is bounded and sanitized")
        func testUnsupportedPeerAuthMethodDetailIsBoundedAndSanitized() async throws {
            let noisyMethod = "bad\r\nmethod\u{0000}\t\u{202E}é" + String(repeating: "x", count: 200)
            let body = try JSONSerialization.data(withJSONObject: [
                "client_id": "id",
                "token_endpoint_auth_method": noisyMethod,
            ])
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                let response = HTTPURLResponse(
                    url: self.registrationEndpoint, statusCode: 201,
                    httpVersion: nil, headerFields: nil)!
                return (response, body)
            }

            let error = await #expect(throws: OAuthAuthorizationError.self) {
                try await registrar.register(
                    configuration: makeConfig(authentication: .dynamicRegistration),
                    asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                    allowingLoopback: false,
                    session: session
                )
            }
            let detail = try #require(error?.detail)
            #expect(!detail.contains("\r"))
            #expect(!detail.contains("\n"))
            #expect(!detail.contains("\0"))
            #expect(!detail.contains("\t"))
            #expect(!detail.contains("\u{202E}"))
            #expect(!detail.contains("é"))
            #expect(detail.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) })
            #expect(detail.contains("..."))
            #expect(detail.count < 120)
        }

        // MARK: - updatedAuthentication helper

        @Test("updatedAuthentication updates client ID and secret for basic auth")
        func testUpdatedAuthenticationBasic() throws {
            let registration = OAuthClientRegistrationResponse(
                clientID: "new-id", clientSecret: "new-secret",
                tokenEndpointAuthMethod: nil, clientSecretExpiresAt: nil
            )
            let result = try OAuthClientRegistrar.updatedAuthentication(
                from: registration,
                current: .clientSecretBasic(clientID: "old-id", clientSecret: "old-secret")
            )
            let expected = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(
                clientID: "new-id", clientSecret: "new-secret")
            #expect(result == expected)
        }

        @Test("updatedAuthentication falls back to existing secret when omitted or empty")
        func testUpdatedAuthenticationFallsBackToCurrentSecret() throws {
            for secret in [nil, ""] as [String?] {
                let registration = OAuthClientRegistrationResponse(
                    clientID: "new-id", clientSecret: secret,
                    tokenEndpointAuthMethod: nil, clientSecretExpiresAt: nil
                )
                let basic = try OAuthClientRegistrar.updatedAuthentication(
                    from: registration,
                    current: .clientSecretBasic(clientID: "old-id", clientSecret: "kept-secret")
                )
                #expect(basic == .clientSecretBasic(clientID: "new-id", clientSecret: "kept-secret"))

                let post = try OAuthClientRegistrar.updatedAuthentication(
                    from: registration,
                    current: .clientSecretPost(clientID: "old-id", clientSecret: "kept-secret")
                )
                #expect(post == .clientSecretPost(clientID: "new-id", clientSecret: "kept-secret"))
            }
        }
    }

    extension OAuthClientRegistrar {
        fileprivate func register(
            configuration: OAuthConfiguration,
            asMetadata: OAuthAuthorizationServerMetadata,
            allowingLoopback: Bool,
            session: URLSession
        ) async throws -> (
            response: OAuthClientRegistrationResponse,
            updatedAuthentication: OAuthConfiguration.TokenEndpointAuthentication
        )? {
            switch try await registerOutcome(
            configuration: configuration,
            asMetadata: asMetadata,
            allowingLoopback: allowingLoopback,
            session: session
        ) {
            case .notNeeded:
                return nil
            case .registered(let response, let updatedAuthentication):
                return (response: response, updatedAuthentication: updatedAuthentication)
            case .rejectedClient(let error):
                throw error
            }
        }
    }

#endif
#endif
