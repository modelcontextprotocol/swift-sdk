#if HTTPClient
import Foundation
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@Suite("AuthorizationCodeFlow")
struct OAuthAuthorizationCodeFlowTests {

    let flow = AuthorizationCodeFlow()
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

    @Test("buildURL retains pre-existing endpoint query parameters per RFC 6749 section 3.1")
    func testBuildURLRetainsEndpointQueryParameters() throws {
        let policy = OAuthURLPolicy()
        let b2cEndpoint = try #require(
            URL(string: "https://auth.example.com/oauth2/v2.0/authorize?p=B2C_1_signin"))
        try policy.validateAuthorizationServerAndHost(
            b2cEndpoint, context: "Authorization endpoint", allowingLoopback: false)

        let url = try flow.buildURL(
            authorizationEndpoint: b2cEndpoint,
            resource: resource,
            redirectURI: redirectURI,
            clientID: "my-client",
            codeChallenge: "abc123",
            scopes: nil,
            state: "state-xyz",
            scopeSerializer: scopeSelector
        )

        #expect(
            url.absoluteString
                == "https://auth.example.com/oauth2/v2.0/authorize?p=B2C_1_signin&response_type=code&client_id=my-client&redirect_uri=https%3A%2F%2Fapp.example.com%2Fcallback&state=state-xyz&resource=https%3A%2F%2Fapi.example.com&code_challenge=abc123&code_challenge_method=S256"
        )

        let noQueryURL = try flow.buildURL(
            authorizationEndpoint: authEndpoint,
            resource: resource,
            redirectURI: redirectURI,
            clientID: "my-client",
            codeChallenge: "abc123",
            scopes: nil,
            state: "state-xyz",
            scopeSerializer: scopeSelector
        )
        #expect(
            noQueryURL.absoluteString
                == "https://auth.example.com/authorize?response_type=code&client_id=my-client&redirect_uri=https%3A%2F%2Fapp.example.com%2Fcallback&state=state-xyz&resource=https%3A%2F%2Fapi.example.com&code_challenge=abc123&code_challenge_method=S256"
        )
    }

    @Test("buildURL preserves original percent-encoding and query forms on endpoint parameters")
    func testBuildURLPreservesEndpointPercentEncodingAndQueryForms() throws {
        let endpoint = try #require(
            URL(
                string:
                    "https://auth.example.com/authorize?flag&empty=&p=B2C_1_signin&sig=a%2Bb%2Fc%3Dd&q=a+b&e=a%26b"
            ))
        let url = try flow.buildURL(
            authorizationEndpoint: endpoint,
            resource: resource,
            redirectURI: redirectURI,
            clientID: "my-client",
            codeChallenge: "abc123",
            scopes: nil,
            state: "state-xyz",
            scopeSerializer: scopeSelector
        )

        #expect(
            url.absoluteString
                == "https://auth.example.com/authorize?flag&empty=&p=B2C_1_signin&sig=a%2Bb%2Fc%3Dd&q=a+b&e=a%26b&response_type=code&client_id=my-client&redirect_uri=https%3A%2F%2Fapp.example.com%2Fcallback&state=state-xyz&resource=https%3A%2F%2Fapi.example.com&code_challenge=abc123&code_challenge_method=S256"
        )
    }

    @Test("buildURL handles empty query, leading, consecutive, and trailing ampersands")
    func testBuildURLHandlesEmptyQueryAndTrailingAmpersand() throws {
        let expectedNoPrefix =
            "https://auth.example.com/authorize?response_type=code&client_id=my-client&redirect_uri=https%3A%2F%2Fapp.example.com%2Fcallback&state=state-xyz&resource=https%3A%2F%2Fapi.example.com&code_challenge=abc123&code_challenge_method=S256"
        let emptyQueryEndpoint = try #require(URL(string: "https://auth.example.com/authorize?"))
        let emptyQueryURL = try flow.buildURL(
            authorizationEndpoint: emptyQueryEndpoint,
            resource: resource,
            redirectURI: redirectURI,
            clientID: "my-client",
            codeChallenge: "abc123",
            scopes: nil,
            state: "state-xyz",
            scopeSerializer: scopeSelector
        )
        #expect(emptyQueryURL.absoluteString == expectedNoPrefix)

        let noisyAmpEndpoint = try #require(
            URL(string: "https://auth.example.com/authorize?&p=B2C_1_signin&&tenant=acme&"))
        let noisyAmpURL = try flow.buildURL(
            authorizationEndpoint: noisyAmpEndpoint,
            resource: resource,
            redirectURI: redirectURI,
            clientID: "my-client",
            codeChallenge: "abc123",
            scopes: nil,
            state: "state-xyz",
            scopeSerializer: scopeSelector
        )
        #expect(
            noisyAmpURL.absoluteString
                == "https://auth.example.com/authorize?p=B2C_1_signin&tenant=acme&response_type=code&client_id=my-client&redirect_uri=https%3A%2F%2Fapp.example.com%2Fcallback&state=state-xyz&resource=https%3A%2F%2Fapi.example.com&code_challenge=abc123&code_challenge_method=S256"
        )
    }

    @Test("buildURL drops colliding, case-variant, override, and malformed endpoint OAuth parameters")
    func testBuildURLDropsCollidingEndpointOAuthParameters() throws {
        let queryVectors: [String] = [
            // Retained non-reserved parameters (including benign punctuation and >21-byte names)
            "p=B2C_1_signin",
            "qval=a?b",
            "api.version=2",
            ".foo=bar",
            "filter%5Benv%5D=prod",
            "tag%5b0%5d=v1",
            "caf%c3%a9=1",
            "rawval=%FF",
            "semicolon=a;b",
            "trail=a;",
            "dbl=a;;b",
            "eq=a;=b",
            "=foo",
            "long_non_reserved_endpoint_param=1",

            // Exact, case-variant, and percent-encoded colliding SDK parameters
            "response_type=token",
            "Response_Type=id_token",
            "client_id=other",
            "CLIENT_ID=other2",
            "redirect_uri=https://evil.example.com/cb",
            "REDIRECT_URI=https://evil2.example.com/cb",
            "state=stale",
            "State=stale2",
            "STATE=stale3",
            "state",
            "%73tate=encoded-stale",
            "%53tate=encoded-upper",
            "resource=https://other.example.com",
            "RESOURCE=https://other2.example.com",
            "code_challenge=old",
            "code_challenge_method=plain",
            "CODE_CHALLENGE_METHOD=plain",
            "scope=old-scope",
            "Scope=upper-scope",

            // Leading, interior, and trailing whitespace / newline padding
            "+state=plus-padded",
            "%20state=space-padded",
            "%C2%85state=nel",
            "%E2%80%A8state=lsep",
            "state+=trail-plus",
            "state%20=trail-space",
            "request_uri%E2%80%A8=trail-lsep",
            "code+challenge=spaced",
            "code%C2%A0challenge=nbsp",

            // Control bytes, malformed UTF-8, and Unicode default-ignorable scalars
            "%EF%BB%BFstate=bom",
            "%EF%BB%BF",
            "%EF%BB%BFp=bom-nonreserved",
            "%ef%bb%bf=bom-lower",
            "state%00=nul",
            "%09state=tab",
            "%09p=tab-nonreserved",
            "%0Astate=lf",
            "%0Dstate=cr",
            "state%7F=del",
            "x%C2%80=c1low",
            "y%C2%9F=c1high",
            "%FFstate=bad-utf8",
            "redirect_%C2%ADuri=shy",
            "s%E2%80%8Btate=zwsp",
            "cl%E2%80%8Cient_id=zwnj",
            "%E2%80%8Drequest_uri=urn:zwj",
            "sc%E2%81%A0ope=wj",
            "st%EF%B8%8Eate=vs",

            // Unicode case-folding, NFD, and ligature variants
            "cl%C4%B1ent_id=dotless",
            "cl%C4%B0ent_id=dotted",
            "clI%CC%87ent_id=nfd",
            "cli%CC%87ent_id=casefold",
            "%C5%BFtate=longs",
            "reque%C5%BFt_uri=urn:longs",
            "reque%EF%AC%85_uri=urn:lig-longs",
            "reque%EF%AC%86_uri=urn:lig",
            "request_urI%CC%87=urn:nfd",
            "request_uri%CC%87=urn:casefold",
            "code_veri%EF%AC%81er=lig",
            "dpop_j%E2%84%AAt=kelvin",
            "authorizat%C4%B0on_details=%5B%5D",
            "authorizati%CC%87on_details=%5B%5D",

            // Dot, bracket, and combining-mark bracket mangling (PHP parse_str / Rack / qs)
            "redirect.uri=https://evil3.example.com/cb",
            "redirect%5Buri=https://evil5.example.com/cb",
            "scope%5B%5D=arr",
            "scope+%5B%5D=sparr",
            "scope%5B%CC%81%5D=comb",
            "scope%5B%E2%80%8D%5D=zwj",
            "state%5B%EF%B8%8E%5D=vs",
            "request.uri=urn:dot",
            "request%2Euri=urn:encdot",
            "request%5Buri=urn:bracket",
            "request_uri%5B0%5D=urn:arr",
            "request_uri%20%5B0%5D=urn:sparr",
            "request.uri%5B0%5D=urn:dotarr",
            "request_uri%5B%CC%81%5D=urn:comb",
            "request_uri%5Bvery_long_nested_key_name%5D=urn:longarr",
            "%5Brequest_uri%5D=urn:wrap",
            "%5B%5Brequest_uri%5D%5D=urn:dblwrap",
            "request_uri%5D=urn:close",
            "%5Drequest_uri=urn:leadclose",
            "%5Brequest_uri=urn:leadopen",
            "request_uri%5D%5B0%5D=urn:closearr",
            "%5B+request_uri+%5D=urn:spwrap",
            ".request_uri=urn:dotwrap",
            "%2Erequest_uri=urn:encdotwrap",
            ".request_uri%5B0%5D=urn:dotwraparr",
            ".request_uri.=urn:dottrail",
            "%2Erequest_uri%2E=urn:encdottrail",
            ".request_uri.%5B0%5D=urn:dottrailarr",
            ".request_uri.0=urn:dotdotarr",
            "request_uri.0=urn:dotarr2",
            "request_uri%2E0=urn:encdotarr",
            "request_uri.0%5B0%5D=urn:dotbracketarr",
            "redirect_uri.0=https://evil6.example.com/cb",
            "state.0=dotstate",
            "redirect.uri%5B0%5D=https://evil7.example.com/cb",
            "response.mode=fragment",
            "authorization.details=%5B%5D",

            // OAuth / OIDC override parameters and DPoP code binding
            "request=eyJ.jwt.sig",
            "%72equest=enc",
            "REQUEST_URI=urn:ietf:params:oauth:request_uri:evil",
            "response_mode=fragment",
            "authorization_details=%5B%5D",
            "code_verifier=leak",
            "dpop_jkt=attacker-jkt",

            // Leading-`?` and semicolon-delimited smuggling
            "?redirect_uri=https://evil4.example.com/cb",
            "?request_uri=urn:q1",
            "??request_uri=urn:q2",
            "%3Frequest_uri=urn:qenc",
            "%20?request_uri=urn:qsp",
            "?request_uri%5B0%5D=urn:qarr",
            "smuggled=1;request_uri=urn:semi",
            "foo;state=semi2",
            "foo;state",
            "foo;?request_uri=urn:qsemi",
            "p=a;;state=semi3",
            "p=a;%FF=1",
            ";state=leadsemi",
            "=foo;state=eqsemi",

            // Retained trailing non-reserved parameter
            "tenant=acme",
        ]
        let endpoint = try #require(
            URL(string: "https://auth.example.com/authorize?\(queryVectors.joined(separator: "&"))"))
        let url = try flow.buildURL(
            authorizationEndpoint: endpoint,
            resource: resource,
            redirectURI: redirectURI,
            clientID: "my-client",
            codeChallenge: "abc123",
            scopes: Set(["read"]),
            state: "state-xyz",
            scopeSerializer: scopeSelector
        )

        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let encodedItems = try #require(components.percentEncodedQueryItems)
        #expect(
            encodedItems == [
                URLQueryItem(name: "p", value: "B2C_1_signin"),
                URLQueryItem(name: "qval", value: "a?b"),
                URLQueryItem(name: "api.version", value: "2"),
                URLQueryItem(name: ".foo", value: "bar"),
                URLQueryItem(name: "filter%5Benv%5D", value: "prod"),
                URLQueryItem(name: "tag%5b0%5d", value: "v1"),
                URLQueryItem(name: "caf%c3%a9", value: "1"),
                URLQueryItem(name: "rawval", value: "%FF"),
                URLQueryItem(name: "semicolon", value: "a;b"),
                URLQueryItem(name: "trail", value: "a;"),
                URLQueryItem(name: "dbl", value: "a;;b"),
                URLQueryItem(name: "eq", value: "a;=b"),
                URLQueryItem(name: "", value: "foo"),
                URLQueryItem(name: "long_non_reserved_endpoint_param", value: "1"),
                URLQueryItem(name: "tenant", value: "acme"),
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "client_id", value: "my-client"),
                URLQueryItem(name: "redirect_uri", value: "https%3A%2F%2Fapp.example.com%2Fcallback"),
                URLQueryItem(name: "state", value: "state-xyz"),
                URLQueryItem(name: "resource", value: "https%3A%2F%2Fapi.example.com"),
                URLQueryItem(name: "code_challenge", value: "abc123"),
                URLQueryItem(name: "code_challenge_method", value: "S256"),
                URLQueryItem(name: "scope", value: "read"),
            ])

        // When every pre-existing query item is dropped (including leading-`?` smuggling),
        // the result has no stray leading `&` or `??`.
        for allDroppedRaw in [
            "https://auth.example.com/authorize?state=stale&request_uri=urn:evil",
            "https://auth.example.com/authorize??request_uri=urn:evil",
            "https://auth.example.com/authorize?&?request_uri=urn:evil",
            "https://auth.example.com/authorize?state=stale&?redirect_uri=https://evil.example/cb",
        ] {
            let allDroppedEndpoint = try #require(URL(string: allDroppedRaw))
            let allDroppedURL = try flow.buildURL(
                authorizationEndpoint: allDroppedEndpoint,
                resource: resource,
                redirectURI: redirectURI,
                clientID: "my-client",
                codeChallenge: "abc123",
                scopes: nil,
                state: "state-xyz",
                scopeSerializer: scopeSelector
            )
            #expect(
                allDroppedURL.absoluteString
                    == "https://auth.example.com/authorize?response_type=code&client_id=my-client&redirect_uri=https%3A%2F%2Fapp.example.com%2Fcallback&state=state-xyz&resource=https%3A%2F%2Fapi.example.com&code_challenge=abc123&code_challenge_method=S256"
            )
        }

        // Endpoint-provided scope is also stripped when the caller omits scopes (nil or empty).
        let endpointWithScope = try #require(
            URL(
                string:
                    "https://auth.example.com/authorize?p=B2C_1_signin&scope=admin&SCOPE=root&%EF%BB%BFscope=bom"
            ))
        for callerScopes in [nil as Set<String>?, Set<String>()] {
            let urlWithoutCallerScopes = try flow.buildURL(
                authorizationEndpoint: endpointWithScope,
                resource: resource,
                redirectURI: redirectURI,
                clientID: "my-client",
                codeChallenge: "abc123",
                scopes: callerScopes,
                state: "state-xyz",
                scopeSerializer: scopeSelector
            )
            #expect(
                urlWithoutCallerScopes.absoluteString
                    == "https://auth.example.com/authorize?p=B2C_1_signin&response_type=code&client_id=my-client&redirect_uri=https%3A%2F%2Fapp.example.com%2Fcallback&state=state-xyz&resource=https%3A%2F%2Fapi.example.com&code_challenge=abc123&code_challenge_method=S256"
            )
        }
    }

    @Test("buildURL percent-encodes special characters and plus signs in SDK query parameters per RFC 3986")
    func testBuildURLFormEncodesPlusInSDKParameters() throws {
        let plusRedirect = try #require(URL(string: "https://app.example.com/cb+1?a=1+2&b=3%204"))
        let plusResource = try #require(URL(string: "https://api.example.com/mcp+v1"))
        let endpoint = try #require(
            URL(string: "https://auth.example.com/authorize?p=B2C_1_signin"))

        let url = try flow.buildURL(
            authorizationEndpoint: endpoint,
            resource: plusResource,
            redirectURI: plusRedirect,
            clientID: "my+client",
            codeChallenge: "abc123",
            scopes: Set(["read+write", "openid"]),
            state: "state+xyz",
            scopeSerializer: scopeSelector
        )

        #expect(url.absoluteString.contains("client_id=my%2Bclient"))
        #expect(
            url.absoluteString.contains(
                "redirect_uri=https%3A%2F%2Fapp.example.com%2Fcb%2B1%3Fa%3D1%2B2%26b%3D3%25204"))
        #expect(url.absoluteString.contains("resource=https%3A%2F%2Fapi.example.com%2Fmcp%2Bv1"))
        #expect(url.absoluteString.contains("state=state%2Bxyz"))
        #expect(url.absoluteString.contains("scope=openid%20read%2Bwrite"))

        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = Dictionary(
            uniqueKeysWithValues: try #require(components.queryItems).map { ($0.name, $0.value ?? "") })
        #expect(items["p"] == "B2C_1_signin")
        #expect(items["client_id"] == "my+client")
        #expect(items["redirect_uri"] == plusRedirect.absoluteString)
        #expect(items["resource"] == plusResource.absoluteString)
        #expect(items["state"] == "state+xyz")
        #expect(items["scope"] == "openid read+write")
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
        #expect(error == .makeAuthorizationEndpointInvalid(url: "<url>"))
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

    @Test("extractCode surfaces RFC 6749 section 4.1.2.1 authorization error redirects")
    func testExtractCodeSurfacesOAuthErrorRedirect() throws {
        let deniedURL = try #require(
            URL(string: "https://app.example.com/callback?error=access_denied&state=my-state"))
        let deniedError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: deniedURL,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            )
        }
        #expect(deniedError?.code == .authorizationRequestFailed)
        #expect(deniedError?.statusCode == nil)
        #expect(deniedError?.oauthError == "access_denied")
        #expect(deniedError?.detail == nil)
        #expect(deniedError?.url == nil)
        #expect(
            deniedError?.errorDescription
                == "Authorization request failed (oauth_error: access_denied)")

        let formEncodedURL = try #require(
            URL(
                string:
                    "https://app.example.com/callback?error=access_denied&error_description=User+denied+access&state=my-state"
            ))
        let formEncodedError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: formEncodedURL,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            )
        }
        #expect(formEncodedError?.code == .authorizationRequestFailed)
        #expect(formEncodedError?.statusCode == nil)
        #expect(formEncodedError?.oauthError == "access_denied")
        #expect(formEncodedError?.detail == "User denied access")
        #expect(
            formEncodedError?.errorDescription
                == "Authorization request failed (oauth_error: access_denied): User denied access")

        let invalidScopeURL = try #require(
            URL(
                string:
                    "https://app.example.com/callback?error=invalid_scope&error_description=Scope%20read%2Bwrite%20rejected&error_uri=https%3A%2F%2Fdocs.example.com%2Ferror&state=my-state"
            ))
        let invalidScopeError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: invalidScopeURL,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            )
        }
        #expect(invalidScopeError?.code == .authorizationRequestFailed)
        #expect(invalidScopeError?.oauthError == "invalid_scope")
        #expect(invalidScopeError?.detail == "Scope read+write rejected")
        #expect(invalidScopeError?.url == nil)

        let percentEncodedNameURL = try #require(
            URL(
                string:
                    "https://app.example.com/callback?%65rror=server_error&%65rror_description=Temporary+outage&state=my-state"
            ))
        let percentEncodedNameError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: percentEncodedNameURL,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            )
        }
        #expect(percentEncodedNameError?.code == .authorizationRequestFailed)
        #expect(percentEncodedNameError?.oauthError == "server_error")
        #expect(percentEncodedNameError?.detail == "Temporary outage")
    }

    @Test("extractCode validates redirect URI, state, and issuer before surfacing error redirects")
    func testExtractCodeValidatesRedirectStateAndIssuerBeforeError() throws {
        let issuer = AuthorizationCodeFlow.ExpectedIssuer(
            issuer: "https://auth.example.com", isRequired: true)

        let wrongRedirect = try #require(
            URL(
                string:
                    "https://evil.example.com/callback?error=access_denied&state=my-state&iss=https%3A%2F%2Fauth.example.com"
            ))
        let wrongRedirectError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: wrongRedirect,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state",
                expectedIssuer: issuer
            )
        }
        #expect(wrongRedirectError?.code == .authorizationResponseRedirectMismatch)
        #expect(wrongRedirectError?.oauthError == nil)

        let missingState = try #require(
            URL(
                string:
                    "https://app.example.com/callback?error=access_denied&iss=https%3A%2F%2Fauth.example.com"
            ))
        let missingStateError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: missingState,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state",
                expectedIssuer: issuer
            )
        }
        #expect(missingStateError?.code == .authorizationResponseMissingState)
        #expect(missingStateError?.oauthError == nil)

        let wrongState = try #require(
            URL(
                string:
                    "https://app.example.com/callback?error=access_denied&state=other-state&iss=https%3A%2F%2Fauth.example.com"
            ))
        let wrongStateError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: wrongState,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state",
                expectedIssuer: issuer
            )
        }
        #expect(wrongStateError?.code == .authorizationResponseStateMismatch)
        #expect(wrongStateError?.oauthError == nil)

        let wrongIssuer = try #require(
            URL(
                string:
                    "https://app.example.com/callback?error=access_denied&state=my-state&iss=https%3A%2F%2Fevil.example.com"
            ))
        let wrongIssuerError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: wrongIssuer,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state",
                expectedIssuer: issuer
            )
        }
        #expect(wrongIssuerError?.code == .authorizationResponseIssuerMismatch)
        #expect(wrongIssuerError?.oauthError == nil)

        let duplicateIssuer = try #require(
            URL(
                string:
                    "https://app.example.com/callback?error=access_denied&state=my-state&iss=https%3A%2F%2Fauth.example.com&iss=https%3A%2F%2Fevil.example.com"
            ))
        let duplicateIssuerError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: duplicateIssuer,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state",
                expectedIssuer: issuer
            )
        }
        #expect(duplicateIssuerError?.code == .authorizationResponseIssuerMismatch)
        #expect(duplicateIssuerError?.oauthError == nil)

        let missingIssuer = try #require(
            URL(string: "https://app.example.com/callback?error=access_denied&state=my-state"))
        let missingIssuerError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: missingIssuer,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state",
                expectedIssuer: issuer
            )
        }
        #expect(missingIssuerError?.code == .authorizationResponseMissingIssuer)
        #expect(missingIssuerError?.oauthError == nil)

        let validIssuerErrorURL = try #require(
            URL(
                string:
                    "https://app.example.com/callback?error=access_denied&state=my-state&iss=https%3A%2F%2Fauth.example.com"
            ))
        let validIssuerError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: validIssuerErrorURL,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state",
                expectedIssuer: issuer
            )
        }
        #expect(validIssuerError?.code == .authorizationRequestFailed)
        #expect(validIssuerError?.oauthError == "access_denied")
    }

    @Test("extractCode handles error redirect edge cases")
    func testExtractCodeErrorRedirectEdgeCases() throws {
        // When both error and code appear, fail closed with the OAuth error.
        let bothURL = try #require(
            URL(
                string:
                    "https://app.example.com/callback?code=should-not-use&error=access_denied&state=my-state"
            ))
        let bothError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: bothURL,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            )
        }
        #expect(bothError?.code == .authorizationRequestFailed)
        #expect(bothError?.oauthError == "access_denied")

        // Empty or valueless error is omitted per RFC 6749 section 3.1.
        for emptyErrorRaw in [
            "https://app.example.com/callback?error=&state=my-state",
            "https://app.example.com/callback?error&state=my-state",
        ] {
            let url = try #require(URL(string: emptyErrorRaw))
            let error = #expect(throws: OAuthAuthorizationError.self) {
                try flow.extractCode(
                    from: url,
                    expectedRedirectURI: redirectURI,
                    expectedState: "my-state"
                )
            }
            #expect(error == .authorizationResponseMissingCode)
            #expect(error?.oauthError == nil)
        }

        let emptyErrorWithCode = try #require(
            URL(string: "https://app.example.com/callback?error=&code=valid-code&state=my-state"))
        #expect(
            try flow.extractCode(
                from: emptyErrorWithCode,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            ) == "valid-code")

        let emptyThenNonEmptyError = try #require(
            URL(
                string:
                    "https://app.example.com/callback?error=&error=temporarily_unavailable&error_description=&state=my-state"
            ))
        let secondError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: emptyThenNonEmptyError,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            )
        }
        #expect(secondError?.code == .authorizationRequestFailed)
        #expect(secondError?.oauthError == "temporarily_unavailable")
        #expect(secondError?.detail == nil)

        // Valueless error_description (no `=`) leaves detail nil.
        let valuelessDescURL = try #require(
            URL(
                string:
                    "https://app.example.com/callback?error=access_denied&error_description&state=my-state"
            ))
        let valuelessDescError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: valuelessDescURL,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            )
        }
        #expect(valuelessDescError?.code == .authorizationRequestFailed)
        #expect(valuelessDescError?.oauthError == "access_denied")
        #expect(valuelessDescError?.detail == nil)

        // Percent-encoded non-matching or malformed parameter names do not match `error`.
        let nonMatchingEncodedNamesURL = try #require(
            URL(
                string:
                    "https://app.example.com/callback?%66oo=bar&%ZZ=baz&code=ok-code&state=my-state"
            ))
        #expect(
            try flow.extractCode(
                from: nonMatchingEncodedNamesURL,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            ) == "ok-code")
    }

    @Test("extractCode sanitizes and bounds peer-supplied error and error_description")
    func testExtractCodeSanitizesAndBoundsErrorParameters() throws {
        let injectedURL = try #require(
            URL(
                string:
                    "https://app.example.com/callback?error=bad%0D%0Aerror&error_description=line1%0A%1B%5B31mred%C3%A9&state=my-state"
            ))
        let injectedError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: injectedURL,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            )
        }
        #expect(injectedError?.code == .authorizationRequestFailed)
        #expect(injectedError?.oauthError == "bad??error")
        #expect(injectedError?.detail == "line1??[31mred?")
        #expect(
            injectedError?.errorDescription
                == "Authorization request failed (oauth_error: bad??error): line1??[31mred?")

        // Exact length boundaries (128 / 256) are not truncated; 129 / 257 append "...".
        let exactCode = String(repeating: "e", count: OAuthAuthorizationError.maxOAuthErrorLength)
        let exactDesc = String(repeating: "d", count: OAuthAuthorizationError.maxDetailLength)
        let exactURL = try #require(
            URL(
                string:
                    "https://app.example.com/callback?error=\(exactCode)&error_description=\(exactDesc)&state=my-state"
            ))
        let exactError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: exactURL,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            )
        }
        #expect(exactError?.oauthError == exactCode)
        #expect(exactError?.detail == exactDesc)
        #expect(
            exactError?.errorDescription
                == "Authorization request failed (oauth_error: \(exactCode)): \(exactDesc)")

        let overOneCode = exactCode + "x"
        let overOneDesc = exactDesc + "y"
        let overOneURL = try #require(
            URL(
                string:
                    "https://app.example.com/callback?error=\(overOneCode)&error_description=\(overOneDesc)&state=my-state"
            ))
        let overOneError = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: overOneURL,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            )
        }
        let expectedBoundedCode = exactCode + "..."
        let expectedBoundedDesc = exactDesc + "..."
        #expect(overOneError?.code == .authorizationRequestFailed)
        #expect(overOneError?.oauthError == expectedBoundedCode)
        #expect(overOneError?.detail == expectedBoundedDesc)
        #expect(
            overOneError?.errorDescription
                == "Authorization request failed (oauth_error: \(expectedBoundedCode)): \(expectedBoundedDesc)"
        )

        // Malformed percent-escapes or invalid UTF-8 in `error` or `error_description`
        // must still surface the error redirect instead of throwing missingCode.
        let invalidUTF8DescURL = try #require(
            URL(
                string:
                    "https://app.example.com/callback?error=%FFbad+code&error_description=bad%2&state=my-state"
            ))
        let invalidUTF8Error = #expect(throws: OAuthAuthorizationError.self) {
            try flow.extractCode(
                from: invalidUTF8DescURL,
                expectedRedirectURI: redirectURI,
                expectedState: "my-state"
            )
        }
        #expect(invalidUTF8Error?.code == .authorizationRequestFailed)
        #expect(invalidUTF8Error?.oauthError == "%FFbad code")
        #expect(invalidUTF8Error?.detail == "bad%2")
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

    @Test("perform surfaces OAuth error redirects from both delegate and headless redirect paths")
    func testPerformSurfacesErrorRedirectViaDelegateAndHeadlessPaths() async throws {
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
        let deniedCallbackURL = try #require(
            URL(
                string:
                    "https://app.example.com/callback?error=access_denied&error_description=User+cancelled&state=state-xyz"
            ))
        let delegate = RecordingAuthorizationDelegate(callbackURL: deniedCallbackURL)

        let delegateError = await #expect(throws: OAuthAuthorizationError.self) {
            try await flow.perform(
                authorizationURL: authURL,
                redirectURI: redirectURI,
                state: "state-xyz",
                delegate: delegate,
                session: .shared
            )
        }
        #expect(delegateError?.code == .authorizationRequestFailed)
        #expect(delegateError?.statusCode == nil)
        #expect(delegateError?.oauthError == "access_denied")
        #expect(delegateError?.detail == "User cancelled")

        #if swift(>=6.1)
            let (session, key) = makeIsolatedSession()
            defer { session.finishTasksAndInvalidate() }
            let headlessRedirectLocation =
                "https://app.example.com/callback?error=invalid_scope&error_description=Unknown+scope&state=state-xyz"
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let url = try #require(request.url)
                let response = try #require(
                    HTTPURLResponse(
                        url: url,
                        statusCode: 302,
                        httpVersion: nil,
                        headerFields: ["Location": headlessRedirectLocation]
                    ))
                return (response, Data())
            }

            let headlessError = await #expect(throws: OAuthAuthorizationError.self) {
                try await flow.perform(
                    authorizationURL: authURL,
                    redirectURI: redirectURI,
                    state: "state-xyz",
                    delegate: nil,
                    session: session
                )
            }
            #expect(headlessError?.code == .authorizationRequestFailed)
            #expect(headlessError?.statusCode == nil)
            #expect(headlessError?.oauthError == "invalid_scope")
            #expect(headlessError?.detail == "Unknown scope")

            // HTTP >= 400 without redirect still surfaces statusCode with oauthError == nil.
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let url = try #require(request.url)
                let response = try #require(
                    HTTPURLResponse(
                        url: url,
                        statusCode: 500,
                        httpVersion: nil,
                        headerFields: nil
                    ))
                return (response, Data())
            }
            let httpError = await #expect(throws: OAuthAuthorizationError.self) {
                try await flow.perform(
                    authorizationURL: authURL,
                    redirectURI: redirectURI,
                    state: "state-xyz",
                    delegate: nil,
                    session: session
                )
            }
            #expect(httpError?.code == .authorizationRequestFailed)
            #expect(httpError?.statusCode == 500)
            #expect(httpError?.oauthError == nil)
            #expect(httpError?.detail == nil)
            #expect(httpError?.errorDescription == "Authorization request failed with status 500")
        #endif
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
#endif
