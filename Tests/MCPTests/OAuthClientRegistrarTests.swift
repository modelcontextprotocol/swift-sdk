@preconcurrency import Foundation
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

#if swift(>=6.1)

    @Suite("OAuthClientRegistrar", .serialized)
    struct OAuthClientRegistrarTests {

        let registrar = OAuthClientRegistrar(urlValidator: OAuthURLValidator())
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
            authentication: OAuthConfiguration.TokenEndpointAuthentication = .none(clientID: "")
        ) -> OAuthConfiguration {
            OAuthConfiguration(authentication: authentication)
        }

        func successRegistrationBody(clientID: String = "registered-client") throws -> Data {
            let dict: [String: Any] = ["client_id": clientID]
            return try JSONSerialization.data(withJSONObject: dict)
        }

        // MARK: - Skip Conditions

        @Test("Returns nil when authentication is not .none")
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
            let config = makeConfig(authentication: .none(clientID: "plain-client-id"))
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
            let config = OAuthConfiguration(grantType: grantType, authentication: .none(clientID: ""))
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
                configuration: makeConfig(authentication: .none(clientID: "plain-client-id")),
                asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                allowingLoopback: false,
                session: session
            )
            #expect(result == nil)
        }

        // MARK: - CIMD Errors

        @Test("Throws when clientID is HTTPS URL with path but server does not support CIMD")
        func testRegisterThrowsCIMDNotSupported() async throws {
            let config = makeConfig(
                authentication: .none(clientID: "https://client.example.com/metadata.json"))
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

            let config = makeConfig(authentication: .none(clientID: ""))
            let result = try await registrar.register(
                configuration: config,
                asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                allowingLoopback: false,
                session: session
            )

            let resultValue = try #require(result)
            let expected = OAuthConfiguration.TokenEndpointAuthentication.none(clientID: "registered-client")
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

            let config = makeConfig(authentication: .none(clientID: ""))
            let error = await #expect(throws: OAuthAuthorizationError.self) {
                try await registrar.register(
                    configuration: config,
                    asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                    allowingLoopback: false,
                    session: session
                )
            }
            #expect(error == .registrationRequestFailed(statusCode: 400, oauthError: "invalid_client_metadata"))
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

            let config = makeConfig(authentication: .none(clientID: ""))
            let error = await #expect(throws: OAuthAuthorizationError.self) {
                try await registrar.register(
                    configuration: config,
                    asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                    allowingLoopback: false,
                    session: session
                )
            }
            #expect(error == .registrationRequestFailed(statusCode: 503, oauthError: nil))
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
                    configuration: makeConfig(authentication: .none(clientID: "")),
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
                    configuration: makeConfig(authentication: .none(clientID: "")),
                    asMetadata: makeASMetadata(registrationEndpoint: registrationEndpoint),
                    allowingLoopback: false,
                    session: NonHTTPResponseURLProtocol.makeSession()
                )
            }
            #expect(error == .registrationRequestFailed(statusCode: nil, oauthError: nil))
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
                    configuration: makeConfig(authentication: .none(clientID: "")),
                    asMetadata: makeASMetadata(registrationEndpoint: loopbackEndpoint),
                    allowingLoopback: false,
                    session: session
                )
            }
            #expect(
                error
                    == .privateIPAddressBlocked(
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
                configuration: makeConfig(authentication: .none(clientID: "")),
                asMetadata: makeASMetadata(registrationEndpoint: loopbackEndpoint),
                allowingLoopback: true,
                session: session
            )

            #expect(try #require(result).updatedAuthentication == .none(clientID: "local-client"))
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
