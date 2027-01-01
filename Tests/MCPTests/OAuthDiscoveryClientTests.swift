#if HTTPClient
@preconcurrency import Foundation
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

#if swift(>=6.1)

    @Suite("OAuthDiscoveryClient", .serialized)
    struct OAuthDiscoveryClientTests {

        let urlValidator = OAuthURLPolicy(allowLoopbackHTTPForAuthorizationServer: true)
        let metadataDiscovery = DefaultOAuthMetadataDiscovery()

        func makeClient() -> OAuthDiscoveryClient {
            OAuthDiscoveryClient(metadataDiscovery: metadataDiscovery, urlValidator: urlValidator)
        }

        func makeProtectedResourceBody(authorizationServers: [String]) throws -> Data {
            let dict: [String: Any] = ["authorization_servers": authorizationServers]
            return try JSONSerialization.data(withJSONObject: dict)
        }

        func makeASMetadataBody(issuer: String) throws -> Data {
            let dict: [String: Any] = [
                "issuer": issuer,
                "token_endpoint": "https://auth.example.com/token",
                "code_challenge_methods_supported": ["S256"],
            ]
            return try JSONSerialization.data(withJSONObject: dict)
        }

        // MARK: - fetchProtectedResourceMetadata

        @Test("Returns metadata from first successful candidate")
        func testFetchProtectedResourceMetadataSuccess() async throws {
            let body = try makeProtectedResourceBody(
                authorizationServers: ["https://auth.example.com"])
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                let response = HTTPURLResponse(
                    url: URL(string: "https://example.com/.well-known/oauth-protected-resource")!,
                    statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, body)
            }

            let metadata = try await makeClient().fetchProtectedResourceMetadata(
                candidates: [URL(string: "https://example.com/.well-known/oauth-protected-resource")!],
                fallbackIssuer: nil,
                session: session
            )
            let expected = DiscoveredProtectedResourceMetadata(
                resource: nil,
                authorizationServers: [URL(string: "https://auth.example.com")!],
                scopesSupported: nil)
            #expect(metadata == expected)
        }

        @Test("Skips candidates that return non-2xx status")
        func testFetchProtectedResourceMetadataSkipsNon2xx() async throws {
            let body = try makeProtectedResourceBody(
                authorizationServers: ["https://auth.example.com"])
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let statusCode = request.url?.lastPathComponent == "mcp" ? 404 : 200
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: statusCode,
                    httpVersion: nil, headerFields: nil)!
                return (response, statusCode == 200 ? body : Data())
            }

            let metadata = try await makeClient().fetchProtectedResourceMetadata(
                candidates: [
                    URL(string: "https://example.com/.well-known/oauth-protected-resource/mcp")!,
                    URL(string: "https://example.com/.well-known/oauth-protected-resource")!,
                ],
                fallbackIssuer: nil,
                session: session
            )
            let expected = DiscoveredProtectedResourceMetadata(
                resource: nil,
                authorizationServers: [URL(string: "https://auth.example.com")!],
                scopesSupported: nil)
            #expect(metadata == expected)
        }

        @Test("Skips candidates with empty authorizationServers array")
        func testFetchProtectedResourceMetadataSkipsEmptyAuthServers() async throws {
            let emptyBody = try makeProtectedResourceBody(authorizationServers: [])
            let validBody = try makeProtectedResourceBody(
                authorizationServers: ["https://auth.example.com"])
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let body = request.url?.lastPathComponent == "mcp" ? emptyBody : validBody
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, body)
            }

            let metadata = try await makeClient().fetchProtectedResourceMetadata(
                candidates: [
                    URL(string: "https://example.com/.well-known/oauth-protected-resource/mcp")!,
                    URL(string: "https://example.com/.well-known/oauth-protected-resource")!,
                ],
                fallbackIssuer: nil,
                session: session
            )
            let expected = DiscoveredProtectedResourceMetadata(
                resource: nil,
                authorizationServers: [URL(string: "https://auth.example.com")!],
                scopesSupported: nil)
            #expect(metadata == expected)
        }

        @Test("Throws protectedResourceMetadataDiscoveryFailed when all candidates fail and no fallback issuer")
        func testFetchProtectedResourceMetadataThrowsWhenAllFail() async throws {
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }

            await #expect(throws: OAuthAuthorizationError.self) {
                try await makeClient().fetchProtectedResourceMetadata(
                    candidates: [
                        URL(string: "https://example.com/.well-known/oauth-protected-resource")!
                    ],
                    fallbackIssuer: nil,
                    session: session
                )
            }
        }

        @Test("Returns synthetic metadata with fallback issuer when all candidates fail")
        func testFetchProtectedResourceMetadataUsesFallbackIssuer() async throws {
            let fallback = URL(string: "https://example.com")!
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }

            let metadata = try await makeClient().fetchProtectedResourceMetadata(
                candidates: [URL(string: "https://example.com/.well-known/oauth-protected-resource")!],
                fallbackIssuer: fallback,
                session: session
            )
            let expected = DiscoveredProtectedResourceMetadata(
                resource: nil,
                authorizationServers: [fallback],
                scopesSupported: nil,
                isFallback: true)
            #expect(metadata == expected)
        }

        // MARK: - fetchAuthorizationServerMetadata

        @Test("Returns server and metadata when issuer matches")
        func testFetchAuthorizationServerMetadataSuccess() async throws {
            let issuer = "https://auth.example.com"
            let body = try makeASMetadataBody(issuer: issuer)
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                let response = HTTPURLResponse(
                    url: URL(string: "\(issuer)/.well-known/oauth-authorization-server")!,
                    statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, body)
            }

            let (server, metadata) = try await makeClient().fetchAuthorizationServerMetadata(
                candidates: [URL(string: issuer)!],
                session: session
            )
            let expectedServer = URL(string: issuer)!
            let expectedMetadata = OAuthAuthorizationServerMetadata(
                issuer: URL(string: issuer),
                authorizationEndpoint: nil,
                tokenEndpoint: URL(string: "https://auth.example.com/token"),
                registrationEndpoint: nil,
                codeChallengeMethodsSupported: ["S256"],
                tokenEndpointAuthMethodsSupported: nil,
                clientIDMetadataDocumentSupported: nil)
            #expect(server == expectedServer)
            #expect(metadata == expectedMetadata)
        }

        @Test("Fetches metadata for an issuer with percent-encoded reserved path characters (RFC 8414 §3.1)")
        func testFetchAuthorizationServerMetadataPreservesPercentEncodedIssuerPath() async throws {
            let issuerString = "https://auth.example.com/realms/a%2Fb/t%3Bx"
            let issuer = URL(string: issuerString)!
            let expectedCandidates = [
                "https://auth.example.com/.well-known/oauth-authorization-server/realms/a%2Fb/t%3Bx",
                "https://auth.example.com/.well-known/openid-configuration/realms/a%2Fb/t%3Bx",
                "https://auth.example.com/realms/a%2Fb/t%3Bx/.well-known/openid-configuration",
            ]
            let body = try makeASMetadataBody(issuer: issuerString)
            let requested = RequestedURLs()
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let url = request.url!
                await requested.append(url)
                if url.absoluteString == expectedCandidates[2] {
                    return (
                        HTTPURLResponse(
                            url: url, statusCode: 200, httpVersion: nil,
                            headerFields: ["Content-Type": "application/json"])!,
                        body
                    )
                }
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }

            let (server, metadata) = try await makeClient().fetchAuthorizationServerMetadata(
                candidates: [issuer],
                session: session
            )
            #expect(server == issuer)
            #expect(metadata.issuer == issuer)
            #expect(await requested.urls.map(\.absoluteString) == expectedCandidates)
        }

        @Test("Rejects metadata whose issuer differs from the candidate URL (RFC 8414 §3.3)")
        func testFetchAuthorizationServerMetadataRejectsOtherIssuer() async throws {
            let body = try makeASMetadataBody(issuer: "https://other.example.com")
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                let response = HTTPURLResponse(
                    url: URL(string: "https://auth.example.com")!,
                    statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, body)
            }

            do {
                _ = try await makeClient().fetchAuthorizationServerMetadata(
                    candidates: [URL(string: "https://auth.example.com")!],
                    session: session
                )
                Issue.record("Expected an issuer mismatch")
            } catch let error as OAuthAuthorizationError {
                #expect(
                    error
                        == .makeAuthorizationServerIssuerMismatch(
                            expected: "https://auth.example.com", actual: "https://other.example.com"))
            }
        }

        @Test("A root issuer matches with and without its trailing slash, nothing else is normalized")
        func testIssuerComparison() {
            #expect(OAuthIssuer.matches("https://as.example", "https://as.example/"))
            #expect(OAuthIssuer.matches("https://as.example:8443/", "https://as.example:8443"))
            #expect(!OAuthIssuer.matches("https://as.example/tenant", "https://as.example/tenant/"))
            #expect(!OAuthIssuer.matches("https://AS.example", "https://as.example"))
            #expect(!OAuthIssuer.matches("https://as.example:443", "https://as.example"))
        }

        @Test("Skips private IP candidates without making HTTP calls")
        func testFetchAuthorizationServerMetadataSkipsPrivateIP() async throws {
            let (session, _) = makeIsolatedSession()
            await #expect {
                try await makeClient().fetchAuthorizationServerMetadata(
                    candidates: [URL(string: "https://10.0.0.1")!],
                    session: session
                )
            } throws: { error in
                (error as? OAuthAuthorizationError)?.code == .privateIPAddressBlocked
            }
        }

        // Discovery used to fail with "Failed to discover authorization server
        // metadata", which hides that the URL was refused.
        @Test("An insecure issuer is reported as insecure, not as missing metadata")
        func testFetchAuthorizationServerMetadataReportsInsecureIssuer() async throws {
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                Issue.record("no request may be sent to a refused issuer: \(request.url!)")
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            await #expect {
                try await makeClient().fetchAuthorizationServerMetadata(
                    candidates: [URL(string: "http://localhost.:8091")!],
                    session: session
                )
            } throws: { error in
                let error = error as? OAuthAuthorizationError
                return error?.code == .insecureAuthorizationServerEndpoint && error?.url == "http://localhost.:8091"
            }
        }

        @Test("A refused candidate next to one without metadata still reports missing metadata")
        func testFetchAuthorizationServerMetadataRefusedAndAbsent() async throws {
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            await #expect {
                try await makeClient().fetchAuthorizationServerMetadata(
                    candidates: [URL(string: "https://10.0.0.1")!, URL(string: "https://auth.example.com")!],
                    session: session
                )
            } throws: { error in
                (error as? OAuthAuthorizationError)?.code == .authorizationServerMetadataDiscoveryFailed
            }
        }

        @Test("Two refused candidates report the first refusal")
        func testFetchAuthorizationServerMetadataTwoRefusedCandidates() async throws {
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                Issue.record("no request may be sent to a refused issuer: \(request.url!)")
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            let insecure = URL(string: "http://localhost.:8091")!
            let privateIP = URL(string: "https://10.0.0.1")!
            await #expect {
                try await makeClient().fetchAuthorizationServerMetadata(
                    candidates: [insecure, privateIP], session: session)
            } throws: { error in
                (error as? OAuthAuthorizationError)?.errorDescription
                    == OAuthAuthorizationError.makeInsecureAuthorizationServerEndpoint(
                        context: "Authorization server issuer", url: insecure.absoluteString
                    ).errorDescription
            }
            await #expect {
                try await makeClient().fetchAuthorizationServerMetadata(
                    candidates: [privateIP, insecure], session: session)
            } throws: { error in
                (error as? OAuthAuthorizationError)?.errorDescription
                    == OAuthAuthorizationError.makePrivateIPAddressBlocked(
                        context: "Authorization server issuer", url: privateIP.absoluteString
                    ).errorDescription
            }
        }

        @Test("A 2025-03-26 loopback HTTP server without metadata still uses a configured tokenEndpoint")
        func testFallbackOriginRefusedStillUsesTokenEndpointOverride() async throws {
            let (session, key) = makeIsolatedSession()
            let tokenEndpoint = URL(string: "https://auth.example.com/token")!
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.url == tokenEndpoint {
                    let body = try JSONSerialization.data(
                        withJSONObject: ["access_token": "override-token", "token_type": "Bearer"])
                    return (
                        HTTPURLResponse(
                            url: tokenEndpoint, statusCode: 200, httpVersion: nil,
                            headerFields: ["Content-Type": "application/json"])!,
                        body
                    )
                }
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            let storage = InMemoryOAuthTokenStorage()
            var config = OAuthConfiguration.clientCredentials(
                authentication: .clientSecretPost(clientID: "c", clientSecret: "s")
            )
            config.endpointOverrides = .init(tokenEndpoint: tokenEndpoint)
            let authorizer = OAuthAuthorizer(
                configuration: config,
                tokenStorage: storage
            )
            let mcpEndpoint = URL(string: "http://127.0.0.1:8080/mcp")!
            let retried = try await authorizer.handleChallenge(
                statusCode: 401, headers: ["WWW-Authenticate": "Bearer"], endpoint: mcpEndpoint, session: session)
            #expect(retried)
            #expect(storage.load(for: mcpEndpoint)?.value == "override-token")
        }

        @Test("A loopback candidate is refused without a request unless loopback is allowed")
        func testFetchAuthorizationServerMetadataRefusesLoopback() async throws {
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                Issue.record("no request may be sent to a refused issuer: \(request.url!)")
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            let loopback = URL(string: "https://localhost:9443")!
            await #expect {
                try await makeClient().fetchAuthorizationServerMetadata(
                    candidates: [loopback], trustedIssuer: nil, reportRefused: true, allowingLoopback: false,
                    session: session)
            } throws: { error in
                (error as? OAuthAuthorizationError)?.errorDescription
                    == OAuthAuthorizationError.makePrivateIPAddressBlocked(
                        context: "Authorization server issuer", url: loopback.absoluteString
                    ).errorDescription
            }
        }

        @Test("A loopback candidate is fetched when loopback is allowed")
        func testFetchAuthorizationServerMetadataAllowsLoopback() async throws {
            let loopback = URL(string: "https://localhost:9443")!
            let body = try makeASMetadataBody(issuer: loopback.absoluteString)
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            let (server, _) = try await makeClient().fetchAuthorizationServerMetadata(
                candidates: [loopback], trustedIssuer: nil, reportRefused: true, allowingLoopback: true,
                session: session)
            #expect(server == loopback)
        }

        @Test("A resource that is not on loopback cannot send discovery or token requests to loopback hosts")
        func testRemoteResourceCannotReachLoopbackHosts() async throws {
            let resourceMetadataURL = URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource/mcp")!
            let asMetadataURL = URL(string: "https://auth.example.com/.well-known/oauth-authorization-server")!
            let requested = RequestedURLs()
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let url = request.url!
                await requested.append(url)
                let body: [String: Any]
                switch url {
                case resourceMetadataURL:
                    body = [
                        "resource": "https://mcp.example.com/mcp",
                        "authorization_servers": ["https://127.0.0.1:9443", "https://auth.example.com"],
                    ]
                case asMetadataURL:
                    body = ["issuer": "https://auth.example.com", "token_endpoint": "https://localhost:9443/token"]
                default:
                    return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
                }
                return (
                    HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    try JSONSerialization.data(withJSONObject: body)
                )
            }
            let authorizer = OAuthAuthorizer(
                configuration: .clientCredentials(
                    authentication: .clientSecretPost(clientID: "c", clientSecret: "s")))

            await #expect {
                try await authorizer.handleChallenge(
                    statusCode: 401,
                    headers: ["WWW-Authenticate": "Bearer resource_metadata=\"\(resourceMetadataURL.absoluteString)\""],
                    endpoint: URL(string: "https://mcp.example.com/mcp")!, session: session)
            } throws: { error in
                (error as? OAuthAuthorizationError)?.errorDescription
                    == OAuthAuthorizationError.makePrivateIPAddressBlocked(
                        context: "Token endpoint", url: "https://localhost:9443/token"
                    ).errorDescription
            }
            let urls = await requested.urls
            #expect(urls.contains(asMetadataURL))
            #expect(!urls.contains { OAuthURLPolicy.isLoopback($0) })
        }

        @Test("Throws discovery failed when every candidate answers 404")
        func testFetchAuthorizationServerMetadataThrowsWhenAllAbsent() async throws {
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            await #expect {
                try await makeClient().fetchAuthorizationServerMetadata(
                    candidates: [URL(string: "https://auth.example.com")!],
                    session: session
                )
            } throws: { error in
                guard case .authorizationServerMetadataDiscoveryFailed = error as? OAuthAuthorizationError else {
                    return false
                }
                return true
            }
        }

        @Test("A 5xx is not an absence of metadata", arguments: [500, 503, 429])
        func testFetchAuthorizationServerMetadataUnavailable(status: Int) async throws {
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data())
            }
            let error = await #expect(throws: OAuthAuthorizationError.self) {
                try await makeClient().fetchAuthorizationServerMetadata(
                    candidates: [URL(string: "https://auth.example.com")!],
                    session: session
                )
            }
            #expect(error?.code == .metadataUnavailable)
        }

        @Test("Protected resource metadata falls back only when every candidate answers 404 or 410")
        func testProtectedResourceFallbackNeedsAbsence() async throws {
            let fallback = URL(string: "https://mcp.example.com")!
            let candidates = [
                URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource/mcp")!,
                URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource")!,
            ]
            for (statuses, synthesized) in [([404, 410], true), ([404, 503], false), ([200, 404], false)] {
                let (session, key) = makeIsolatedSession()
                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    let index = candidates.firstIndex(of: request.url!) ?? 0
                    return (
                        HTTPURLResponse(
                            url: request.url!, statusCode: statuses[index], httpVersion: nil, headerFields: nil)!,
                        Data("not json".utf8)
                    )
                }
                let result = try? await makeClient().fetchProtectedResourceMetadata(
                    candidates: candidates, fallbackIssuer: fallback, session: session)
                #expect((result?.isFallback == true) == synthesized, "statuses \(statuses)")
            }
        }

        @Test("A network error is not an absence of metadata")
        func testProtectedResourceNetworkError() async throws {
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in throw URLError(.notConnectedToInternet) }
            let error = await #expect(throws: OAuthAuthorizationError.self) {
                try await makeClient().fetchProtectedResourceMetadata(
                    candidates: [URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource")!],
                    fallbackIssuer: URL(string: "https://mcp.example.com")!, session: session)
            }
            #expect(error?.code == .metadataUnavailable)
        }

        @Test("metadataUnavailable redacts userinfo and query from the failed URL")
        func testMetadataUnavailableRedactsURL() async throws {
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                (HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!, Data())
            }
            let sensitiveURL = URL(
                string: "https://user:secret-pass@mcp.example.com/.well-known/oauth-protected-resource?token=secret-tok"
            )!
            let error = await #expect(throws: OAuthAuthorizationError.self) {
                try await makeClient().fetchProtectedResourceMetadata(
                    candidates: [sensitiveURL],
                    fallbackIssuer: nil,
                    session: session)
            }
            #expect(error?.code == .metadataUnavailable)
            #expect(error?.url == "https://mcp.example.com/.well-known/oauth-protected-resource")
            #expect(error?.detail == "HTTP 503")
            for text in [error?.url ?? "", error?.description ?? "", error?.errorDescription ?? ""] {
                #expect(!text.contains("secret-pass"))
                #expect(!text.contains("secret-tok"))
            }
        }

        @Test("Metadata of a trusted issuer is accepted with another issuer value")
        func testTrustedIssuer() async throws {
            let (session, key) = makeIsolatedSession()
            let body = try makeASMetadataBody(issuer: "https://AUTH.example.com/realms/x/")
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            let issuer = URL(string: "https://auth.example.com/realms/x")!
            await #expect(throws: OAuthAuthorizationError.self) {
                try await makeClient().fetchAuthorizationServerMetadata(candidates: [issuer], session: session)
            }
            let (server, _) = try await makeClient().fetchAuthorizationServerMetadata(
                candidates: [issuer], trustedIssuer: issuer, session: session)
            #expect(server == issuer)
        }
    }

    /// The URLs a mock session was asked for.
    actor RequestedURLs {
        private(set) var urls: [URL] = []

        func append(_ url: URL) { urls.append(url) }
    }

#endif
#endif
