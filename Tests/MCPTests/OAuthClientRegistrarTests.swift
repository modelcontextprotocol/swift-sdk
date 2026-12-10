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

        func makeASMetadata(registrationEndpoint: URL? = nil) -> OAuthAuthorizationServerMetadata {
            OAuthAuthorizationServerMetadata(
                issuer: URL(string: "https://auth.example.com"),
                authorizationEndpoint: URL(string: "https://auth.example.com/authorize"),
                tokenEndpoint: URL(string: "https://auth.example.com/token"),
                registrationEndpoint: registrationEndpoint,
                codeChallengeMethodsSupported: ["S256"],
                tokenEndpointAuthMethodsSupported: nil,
                clientIDMetadataDocumentSupported: nil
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
                #expect(unauth.registered(clientID: "assigned", clientSecret: "sec") == .unauthenticated)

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

        // MARK: - updatedAuthentication helper

        @Test("updatedAuthentication updates client ID and secret for basic auth")
        func testUpdatedAuthenticationBasic() {
            let registration = OAuthClientRegistrationResponse(
                clientID: "new-id", clientSecret: "new-secret",
                tokenEndpointAuthMethod: nil, clientSecretExpiresAt: nil
            )
            let result = OAuthClientRegistrar.updatedAuthentication(
                from: registration,
                current: .clientSecretBasic(clientID: "old-id", clientSecret: "old-secret")
            )
            let expected = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(clientID: "new-id", clientSecret: "new-secret")
            #expect(result == expected)
        }

        @Test("updatedAuthentication falls back to existing secret when not returned")
        func testUpdatedAuthenticationFallsBackToCurrentSecret() {
            let registration = OAuthClientRegistrationResponse(
                clientID: "new-id", clientSecret: nil,
                tokenEndpointAuthMethod: nil, clientSecretExpiresAt: nil
            )
            let result = OAuthClientRegistrar.updatedAuthentication(
                from: registration,
                current: .clientSecretBasic(clientID: "old-id", clientSecret: "kept-secret")
            )
            let expected = OAuthConfiguration.TokenEndpointAuthentication.clientSecretBasic(clientID: "new-id", clientSecret: "kept-secret")
            #expect(result == expected)
        }
    }

#endif
