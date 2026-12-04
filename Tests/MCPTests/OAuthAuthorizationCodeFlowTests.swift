import Foundation
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@Suite("OAuthAuthorizationCodeFlow")
struct OAuthAuthorizationCodeFlowTests {

    let flow = OAuthAuthorizationCodeFlow()
    let authEndpoint = URL(string: "https://auth.example.com/authorize")!
    let resource = URL(string: "https://api.example.com")!
    let redirectURI = URL(string: "https://app.example.com/callback")!
    let scopeSelector = DefaultOAuthScopeSelector()

    // MARK: - buildURL

    @Test("buildURL includes all required parameters")
    func testBuildURLRequiredParams() throws {
        let url = try flow.buildURL(
            authorizationEndpoint: authEndpoint,
            resource: resource,
            redirectURI: redirectURI,
            clientID: "my-client",
            codeChallenge: "abc123",
            scopes: nil,
            state: "state-xyz",
            scopeSerializer: scopeSelector
        )
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let items = Dictionary(
            uniqueKeysWithValues: components.queryItems!.map { ($0.name, $0.value ?? "") })

        #expect(items["response_type"] == "code")
        #expect(items["client_id"] == "my-client")
        #expect(items["redirect_uri"] == redirectURI.absoluteString)
        #expect(items["state"] == "state-xyz")
        #expect(items["resource"] == resource.absoluteString)
        #expect(items["code_challenge"] == "abc123")
        #expect(items["code_challenge_method"] == "S256")
    }

    @Test("buildURL includes scope when provided")
    func testBuildURLWithScope() throws {
        let url = try flow.buildURL(
            authorizationEndpoint: authEndpoint,
            resource: resource,
            redirectURI: redirectURI,
            clientID: "my-client",
            codeChallenge: "abc123",
            scopes: Set(["read", "write"]),
            state: "state-xyz",
            scopeSerializer: scopeSelector
        )
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let items = Dictionary(
            uniqueKeysWithValues: components.queryItems!.map { ($0.name, $0.value ?? "") })

        let scope = items["scope"] ?? ""
        #expect(scope.contains("read"))
        #expect(scope.contains("write"))
    }

    @Test("buildURL omits scope for nil scopes")
    func testBuildURLOmitsScopeWhenNil() throws {
        let url = try flow.buildURL(
            authorizationEndpoint: authEndpoint,
            resource: resource,
            redirectURI: redirectURI,
            clientID: "my-client",
            codeChallenge: "abc123",
            scopes: nil,
            state: "state-xyz",
            scopeSerializer: scopeSelector
        )
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let items = components.queryItems ?? []
        #expect(!items.contains(where: { $0.name == "scope" }))
    }

    @Test("buildURL omits scope for empty scope set")
    func testBuildURLOmitsScopeWhenEmpty() throws {
        let url = try flow.buildURL(
            authorizationEndpoint: authEndpoint,
            resource: resource,
            redirectURI: redirectURI,
            clientID: "my-client",
            codeChallenge: "abc123",
            scopes: Set(),
            state: "state-xyz",
            scopeSerializer: scopeSelector
        )
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let items = components.queryItems ?? []
        #expect(!items.contains(where: { $0.name == "scope" }))
    }

    /// A URL that `URLComponents` can't read: an unclosed IPv6 literal, which only a
    /// `CFURL` made from raw bytes keeps. `URL(string:)` and `URL(dataRepresentation:)`
    /// reject it on every platform, so on Linux there is no such URL.
    static func unreadableAuthorizationEndpoint(_ string: String = "https://[::1/authorize") -> URL? {
        #if canImport(Darwin)
            let bytes = Array(string.utf8)
            return CFURLCreateWithBytes(
                nil, bytes, bytes.count, CFStringBuiltInEncodings.UTF8.rawValue, nil) as URL?
        #else
            return nil
        #endif
    }

    @Test(
        "buildURL throws authorizationEndpointInvalid, without the endpoint's secrets, for an endpoint URLComponents can't read",
        .enabled(
            if: Self.unreadableAuthorizationEndpoint() != nil,
            "Only a CFURL on Darwin makes a URL that URLComponents can't read"))
    func testBuildURLThrowsForUnreadableEndpoint() throws {
        let endpoint = try #require(
            Self.unreadableAuthorizationEndpoint("https://user:pw-secret@[::1/authorize?token=q-secret#f-secret"))
        try #require(URLComponents(url: endpoint, resolvingAgainstBaseURL: false) == nil)

        let error = #expect(throws: OAuthAuthorizationError.self) {
            try flow.buildURL(
                authorizationEndpoint: endpoint,
                resource: resource,
                redirectURI: redirectURI,
                clientID: "my-client",
                codeChallenge: "abc123",
                scopes: nil,
                state: "state-xyz",
                scopeSerializer: scopeSelector
            )
        }
        // Errors are logged: a URL that can't be read is named by a placeholder.
        #expect(error == .authorizationEndpointInvalid(url: "<url>"))
        for text in [error?.errorDescription ?? "", "\(String(describing: error))"] {
            for secret in ["pw-secret", "q-secret", "f-secret"] {
                #expect(!text.contains(secret), "\(text)")
            }
        }
    }

    // MARK: - extractCode

    @Test("extractCode returns code from valid redirect URL")
    func testExtractCodeSuccess() throws {
        let redirectURL = URL(string:
            "https://app.example.com/callback?code=auth-code-123&state=my-state")!
        let code = try flow.extractCode(
            from: redirectURL,
            expectedRedirectURI: redirectURI,
            expectedState: "my-state"
        )
        #expect(code == "auth-code-123")
    }

    @Test("extractCode throws state mismatch")
    func testExtractCodeThrowsStateMismatch() {
        let redirectURL = URL(string:
            "https://app.example.com/callback?code=auth-code-123&state=wrong-state")!
        #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: redirectURL,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            )
        }
    }

    @Test("extractCode throws missing state")
    func testExtractCodeThrowsMissingState() {
        let redirectURL = URL(string:
            "https://app.example.com/callback?code=auth-code-123")!
        #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: redirectURL,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            )
        }
    }

    @Test("extractCode throws missing code")
    func testExtractCodeThrowsMissingCode() {
        let redirectURL = URL(string:
            "https://app.example.com/callback?state=my-state")!
        #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: redirectURL,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            )
        }
    }

    @Test("extractCode throws redirect URI mismatch without leaking code or state")
    func testExtractCodeThrowsRedirectMismatch() {
        let redirectURL = URL(string:
            "https://evil.example.com/callback?code=auth-code-secret&state=csrf-state-secret#frag-secret")!
        let error = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: redirectURL,
                expectedRedirectURI: redirectURI,
                expectedState: "csrf-state-secret"
            )
        }
        #expect(error?.code == .authorizationResponseRedirectMismatch)
        let description = error?.errorDescription ?? ""
        #expect(description.contains("https://evil.example.com/callback"))
        #expect(!description.contains("auth-code-secret"), "\(description)")
        #expect(!description.contains("csrf-state-secret"), "\(description)")
        #expect(!description.contains("frag-secret"), "\(description)")
    }

    @Test("extractCode normalizes host case in redirect URI comparison")
    func testExtractCodeCaseInsensitiveHost() throws {
        let redirectURL = URL(string:
            "https://APP.EXAMPLE.COM/callback?code=auth-code-123&state=my-state")!
        let code = try flow.extractCode(
            from: redirectURL,
            expectedRedirectURI: redirectURI,
            expectedState: "my-state"
        )
        #expect(code == "auth-code-123")
    }

    // MARK: - perform with delegate

    private actor RecordingAuthorizationDelegate: OAuthAuthorizationDelegate {
        var capturedURL: URL?
        var capturedRedirectURI: URL?
        let callbackURL: URL

        init(callbackURL: URL) {
            self.callbackURL = callbackURL
        }

        func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
            capturedURL = url
            capturedRedirectURI = redirectURI
            return callbackURL
        }
    }

    @Test("perform passes both authorization URL and redirectURI to delegate")
    func testPerformPassesRedirectURIToDelegate() async throws {
        let authURL = try flow.buildURL(
            authorizationEndpoint: authEndpoint,
            resource: resource,
            redirectURI: redirectURI,
            clientID: "my-client",
            codeChallenge: "abc123",
            scopes: nil,
            state: "state-xyz",
            scopeSerializer: scopeSelector
        )
        let callbackURL = URL(string: "https://app.example.com/callback?code=delegate-code&state=state-xyz")!
        let delegate = RecordingAuthorizationDelegate(callbackURL: callbackURL)

        let code = try await flow.perform(
            authorizationURL: authURL,
            redirectURI: redirectURI,
            state: "state-xyz",
            delegate: delegate,
            session: .shared
        )

        #expect(code == "delegate-code")
        #expect(await delegate.capturedURL == authURL)
        #expect(await delegate.capturedRedirectURI == redirectURI)
    }

    #if canImport(FoundationNetworking)
        // With a URL cache, swift-corelibs-foundation can fail a task
        // cancelled during its cache lookup after it has left the session's
        // registry, which traps.
        @Test("Without a delegate, the authorization request runs in a session with no URL cache")
        func performSessionHasNoURLCache() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [URLCacheProbe.self]
            #expect(configuration.urlCache != nil)
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            let path = "/authorize/\(UUID().uuidString)"
            var components = URLComponents(string: "https://auth.example.com\(path)")!
            components.queryItems = [
                URLQueryItem(name: "redirect_uri", value: redirectURI.absoluteString),
                URLQueryItem(name: "state", value: "my-state"),
            ]
            let code = try await flow.perform(
                authorizationURL: components.url!,
                redirectURI: redirectURI,
                state: "my-state",
                delegate: nil,
                session: session
            )
            #expect(code == "probe")
            #expect(URLCacheProbe.hadURLCache(path: path) == false)
        }
    #endif
}
