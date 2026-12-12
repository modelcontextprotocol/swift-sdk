import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// MARK: - OAuthAuthorizationCodeFlowing Protocol

/// Internal protocol for driving the OAuth 2.1 authorization code flow.
protocol OAuthAuthorizationCodeFlowing: Sendable {
    func buildURL(
        authorizationEndpoint: URL,
        resource: URL,
        redirectURI: URL,
        clientID: String,
        codeChallenge: String,
        scopes: Set<String>?,
        state: String,
        scopeSerializer: any OAuthScopeSelecting
    ) throws -> URL

    func perform(
        authorizationURL: URL,
        redirectURI: URL,
        state: String,
        issuer: AuthorizationCodeFlow.ExpectedIssuer?,
        delegate: (any OAuthAuthorizationDelegate)?,
        session: URLSession
    ) async throws -> String
}

// MARK: - Authorization Code Flow

/// Handles the browser-facing steps of the OAuth 2.1 authorization_code flow.
///
/// Builds the authorization request URL, drives the redirect (via delegate or direct HTTP),
/// and extracts the authorization code from the callback redirect URL.
struct AuthorizationCodeFlow: Sendable {

    /// Creates an authorization code flow.
    init() {}

    /// The authorization server that must have issued an authorization
    /// response (RFC 9207, SEP-2468).
    struct ExpectedIssuer: Hashable, Sendable {
        /// The issuer identifier from the server's metadata.
        var issuer: String
        /// Whether the server advertised `authorization_response_iss_parameter_supported`,
        /// so a response without `iss` is rejected.
        var isRequired: Bool

        /// Creates the expected issuer of an authorization response.
        init(issuer: String, isRequired: Bool) {
            self.issuer = issuer
            self.isRequired = isRequired
        }
    }

    /// OAuth 2.0/2.1 and OIDC authorization request parameter names owned by
    /// the flow or able to override flow-supplied parameters (RFC 6749 §3.1,
    /// §4.1.1; RFC 7636; RFC 8707; RFC 9101 §5, §6.3; RFC 9126; RFC 9396;
    /// RFC 9449 §10).
    private static let reservedAuthorizationParameters: Set<String> = [
        OAuthParameterName.responseType,
        OAuthParameterName.clientID,
        OAuthParameterName.redirectURI,
        OAuthParameterName.state,
        OAuthParameterName.resource,
        OAuthParameterName.codeChallenge,
        OAuthParameterName.codeChallengeMethod,
        OAuthParameterName.scope,
        OAuthParameterName.codeVerifier,
        OAuthParameterName.request,
        OAuthParameterName.requestURI,
        OAuthParameterName.responseMode,
        OAuthParameterName.authorizationDetails,
        OAuthParameterName.dpopJKT,
    ]

    private static let whitespaceAndNewlineScalars = CharacterSet.whitespacesAndNewlines
    private static let maxReservedParameterUTF8Length =
        reservedAuthorizationParameters.map(\.utf8.count).max() ?? 0

    /// Builds the authorization request URL.
    ///
    /// Retains any pre-existing query parameters on `authorizationEndpoint` (RFC 6749 §3.1),
    /// dropping any that collide with OAuth authorization request parameters.
    ///
    /// - Parameters:
    ///   - authorizationEndpoint: The AS authorization endpoint.
    ///   - resource: The RFC 8707 resource indicator.
    ///   - redirectURI: The redirect URI registered for this client.
    ///   - clientID: The OAuth client identifier.
    ///   - codeChallenge: The PKCE S256 code challenge.
    ///   - scopes: Optional scope set to request.
    ///   - state: The CSRF state nonce.
    ///   - scopeSerializer: Serializes the scope set to a space-separated string.
    /// - Returns: The full authorization request URL with all query parameters.
    /// - Throws: ``OAuthAuthorizationError/authorizationEndpointInvalid`` when
    ///   `authorizationEndpoint` can't be made into a URL with these query parameters.
    func buildURL(
        authorizationEndpoint: URL,
        resource: URL,
        redirectURI: URL,
        clientID: String,
        codeChallenge: String,
        scopes: Set<String>?,
        state: String,
        scopeSerializer: any OAuthScopeSelecting
    ) throws -> URL {
        guard var components = URLComponents(
            url: authorizationEndpoint,
            resolvingAgainstBaseURL: false
        ) else {
            throw OAuthAuthorizationError.makeAuthorizationEndpointInvalid(
                url: OAuthURLPolicy.redacted(authorizationEndpoint))
        }

        var sdkQueryItems: [URLQueryItem] = [
            .init(name: OAuthParameterName.responseType, value: OAuthParameterName.code),
            .init(name: OAuthParameterName.clientID, value: clientID),
            .init(name: OAuthParameterName.redirectURI, value: redirectURI.absoluteString),
            .init(name: OAuthParameterName.state, value: state),
            .init(name: OAuthParameterName.resource, value: resource.absoluteString),
            .init(name: OAuthParameterName.codeChallenge, value: codeChallenge),
            .init(
                name: OAuthParameterName.codeChallengeMethod, value: OAuthCodeChallengeMethod.s256),
        ]

        if let scope = scopes.flatMap(scopeSerializer.serialize) {
            sdkQueryItems.append(.init(name: OAuthParameterName.scope, value: scope))
        }

        // RFC 6749 §3.1, §4.1.1, Appendix B: retain pre-existing endpoint query items
        // in their original percent-encoding, drop reserved OAuth parameters to avoid
        // duplicates or shadowing, and form-encode the SDK's own parameters.
        let existingItems = (components.percentEncodedQueryItems ?? []).filter(
            Self.shouldRetainEndpointQueryItem)
        let encodedSDKItems = sdkQueryItems.map {
            URLQueryItem(
                name: $0.name.rfc6749PercentEncoded(),
                value: $0.value?.rfc6749PercentEncoded()
            )
        }
        components.percentEncodedQueryItems = existingItems + encodedSDKItems

        guard let url = components.url else {
            throw OAuthAuthorizationError.makeAuthorizationEndpointInvalid(
                url: OAuthURLPolicy.redacted(authorizationEndpoint))
        }
        return url
    }

    /// Drives the interactive authorization redirect and returns the authorization code.
    ///
    /// When a delegate is provided, presents the authorization URL and awaits the redirect.
    /// Without a delegate, sends a GET request and captures the redirect `Location` header.
    ///
    /// - Parameters:
    ///   - authorizationURL: The full authorization request URL.
    ///   - redirectURI: The expected redirect URI base for validation.
    ///   - state: The CSRF state nonce to verify in the redirect.
    ///   - issuer: The authorization server that must have issued the response.
    ///   - delegate: Optional user-facing delegate for browser-based flows.
    ///   - session: The `URLSession` used for the no-redirect path.
    /// - Returns: The extracted authorization code.
    func perform(
        authorizationURL: URL,
        redirectURI: URL,
        state: String,
        issuer: ExpectedIssuer? = nil,
        delegate: (any OAuthAuthorizationDelegate)?,
        session: URLSession
    ) async throws -> String {
        if let delegate {
            let redirectURL = try await delegate.presentAuthorizationURL(authorizationURL, redirectURI: redirectURI)
            return try extractCode(
                from: redirectURL,
                expectedRedirectURI: redirectURI,
                expectedState: state,
                expectedIssuer: issuer
            )
        }

        var request = URLRequest(url: authorizationURL)
        request.httpMethod = "GET"
        request.setValue(
            "text/html, \(ContentType.json)", forHTTPHeaderField: HTTPHeaderName.accept)

        let response = try await session.oauthResponse(
            for: request,
            redirects: .none,
            validator: OAuthURLPolicy()
        )
        guard let httpResponse = response as? HTTPURLResponse else {
            throw OAuthAuthorizationError.authorizationResponseMissingRedirectLocation
        }

        guard (300..<400).contains(httpResponse.statusCode) else {
            if httpResponse.statusCode >= 400 {
                throw OAuthAuthorizationError.makeAuthorizationRequestFailed(statusCode: httpResponse.statusCode)
            }
            throw OAuthAuthorizationError.authorizationResponseMissingRedirectLocation
        }

        guard let location = httpResponse.value(forHTTPHeaderField: HTTPHeaderName.location),
            !location.isEmpty,
            let redirectURL = URL(string: location)
        else {
            throw OAuthAuthorizationError.authorizationResponseMissingRedirectLocation
        }

        return try extractCode(
            from: redirectURL,
            expectedRedirectURI: redirectURI,
            expectedState: state,
            expectedIssuer: issuer
        )
    }

    /// Extracts and validates the authorization code from the redirect URL.
    ///
    /// An `iss` parameter must appear once and equal the expected issuer
    /// exactly, without URL normalization; a missing `iss` is rejected when
    /// the server advertised it.
    ///
    /// - Parameters:
    ///   - redirectURL: The redirect URL received from the authorization server.
    ///   - expectedRedirectURI: The redirect URI used in the authorization request.
    ///   - expectedState: The CSRF state nonce sent in the authorization request.
    ///   - expectedIssuer: The authorization server that must have issued the response.
    /// - Returns: The authorization code.
    func extractCode(
        from redirectURL: URL,
        expectedRedirectURI: URL,
        expectedState: String,
        expectedIssuer: ExpectedIssuer? = nil
    ) throws -> String {
        guard
            let redirectComponents = URLComponents(url: redirectURL, resolvingAgainstBaseURL: false),
            let expectedComponents = URLComponents(
                url: expectedRedirectURI, resolvingAgainstBaseURL: false)
        else {
            throw OAuthAuthorizationError.makeAuthorizationResponseRedirectMismatch(
                expected: OAuthURLPolicy.redacted(expectedRedirectURI),
                actual: OAuthURLPolicy.redacted(redirectURL)
            )
        }

        if normalizedRedirectBase(redirectComponents) != normalizedRedirectBase(expectedComponents) {
            throw OAuthAuthorizationError.makeAuthorizationResponseRedirectMismatch(
                expected: OAuthURLPolicy.redacted(expectedRedirectURI),
                actual: OAuthURLPolicy.redacted(redirectURL)
            )
        }

        guard
            let state = redirectComponents.queryItems?.first(where: {
                $0.name == OAuthParameterName.state
            })?.value,
            !state.isEmpty
        else {
            throw OAuthAuthorizationError.authorizationResponseMissingState
        }

        guard state == expectedState else {
            throw OAuthAuthorizationError.makeAuthorizationResponseStateMismatch(
                expected: expectedState,
                actual: state
            )
        }

        if let expectedIssuer {
            // RFC 9207 §2.4: a present `iss` must equal the issuer. A
            // parameter is sent at most once (RFC 6749 §3.1), so an `iss`
            // given twice, or without a value, does not match either.
            let issValues = (redirectComponents.queryItems ?? [])
                .filter { $0.name == OAuthParameterName.issuer }
                .map { $0.value ?? "" }
            if !issValues.isEmpty {
                guard issValues == [expectedIssuer.issuer] else {
                    throw OAuthAuthorizationError.makeAuthorizationResponseIssuerMismatch(
                        expected: expectedIssuer.issuer, actual: issValues.joined(separator: ", "))
                }
            } else if expectedIssuer.isRequired {
                throw OAuthAuthorizationError.authorizationResponseMissingIssuer
            }
        }

        guard
            let code = redirectComponents.queryItems?.first(where: {
                $0.name == OAuthParameterName.code
            })?.value,
            !code.isEmpty
        else {
            throw OAuthAuthorizationError.authorizationResponseMissingCode
        }

        return code
    }

    // MARK: - Private Helpers

    /// Returns whether a pre-existing percent-encoded query item from
    /// `authorizationEndpoint` should be retained ahead of the SDK's parameters.
    private static func shouldRetainEndpointQueryItem(_ item: URLQueryItem) -> Bool {
        // Drop empty separator artifacts from leading, consecutive, or trailing `&`.
        guard !(item.name.isEmpty && item.value == nil) else { return false }

        // Check the primary parameter name and, when the raw pair contains literal `;`,
        // each `;`-separated segment key (for parsers that split on `;` as well as `&`).
        let rawPair = item.value.map { "\(item.name)=\($0)" } ?? item.name
        let segments = rawPair.split(separator: ";", omittingEmptySubsequences: false)
        for (index, segment) in segments.enumerated() {
            // Apply `?? segment` on `index > 0` too so valueless `;param` segments
            // (which semicolon-splitting parsers treat as separate parameters) are
            // rejected when reserved or disallowed (e.g. `foo;state`), while benign
            // valueless segments (e.g. `semicolon=a;b`) remain retained.
            let rawKey = segment.firstIndex(of: "=").map { segment[..<$0] } ?? segment
            if index > 0 && rawKey.isEmpty { continue }
            guard isAllowedEndpointParameterName(rawKey) else { return false }
        }
        return true
    }

    private static func isAllowedEndpointParameterName(_ rawName: Substring) -> Bool {
        // Form-decode `+` as space, percent-decode UTF-8, and reject invalid UTF-8,
        // C0/C1 control scalars (including NUL and NEL), DEL, and Unicode default-ignorable
        // scalars (including U+FEFF BOM, soft hyphen, zero-width controls, word joiner,
        // and variation selectors).
        let formDecoded = rawName.replacingOccurrences(of: "+", with: " ")
        guard let decodedName = formDecoded.removingPercentEncoding else { return false }
        guard
            !decodedName.unicodeScalars.contains(where: { scalar in
                scalar.value < 0x20
                    || (0x7F...0x9F).contains(scalar.value)
                    || scalar.properties.isDefaultIgnorableCodePoint
            })
        else { return false }

        // Normalize for case-insensitive and mangling query parsers (ASP.NET / Azure AD B2C,
        // PHP `parse_str`, Rack/qs, WHATWG URLSearchParams / QueryHelpers leading-`?` strip):
        // drop leading `?` and whitespace/newlines, trim trailing whitespace/newlines, fold
        // whitespace/`.`/`[` to `_`, and check both the full folded name and any bracketed
        // base name before `[` (using unicodeScalars so a combining mark after `[` cannot
        // coalesce into a grapheme cluster).
        let strippedScalars = decodedName.unicodeScalars.drop {
            $0 == "?" || Self.whitespaceAndNewlineScalars.contains($0)
        }
        let trimmed = String(strippedScalars).trimmingCharacters(in: Self.whitespaceAndNewlineScalars)
        if isReservedNormalizedName(trimmed) { return false }
        if let bracket = trimmed.unicodeScalars.firstIndex(of: "[") {
            let base = String(trimmed.unicodeScalars[..<bracket])
                .trimmingCharacters(in: Self.whitespaceAndNewlineScalars)
            if isReservedNormalizedName(base) { return false }
        }
        return true
    }

    private static func isReservedNormalizedName(_ name: String) -> Bool {
        var folded = String()
        folded.reserveCapacity(min(name.utf8.count, Self.maxReservedParameterUTF8Length))
        var previousWasI = false
        for scalar in name.unicodeScalars {
            if previousWasI && scalar.value == 0x0307 {
                // Skip COMBINING DOT ABOVE after ASCII 'I' or 'i' (NFD decomposition
                // and full Unicode case folding of U+0130 'İ').
                previousWasI = false
                continue
            }
            previousWasI = (scalar.value == 0x49 || scalar.value == 0x69)
            switch scalar.value {
            case 0x41...0x5A:  // ASCII 'A'...'Z'
                folded.unicodeScalars.append(UnicodeScalar(UInt8(scalar.value + 0x20)))
            case 0x2E, 0x5B:  // '.', '['
                folded.append("_")
            case 0x21...0x7E:  // Other printable non-whitespace ASCII
                folded.unicodeScalars.append(scalar)
            case 0x0130, 0x0131:  // İ, ı -> i
                folded.append("i")
            case 0x017F:  // ſ -> s
                folded.append("s")
            case 0x212A:  // K -> k
                folded.append("k")
            case 0x00DF, 0x1E9E:  // ß, ẞ -> ss
                folded.append("ss")
            case 0xFB00:  // ﬀ -> ff
                folded.append("ff")
            case 0xFB01:  // ﬁ -> fi
                folded.append("fi")
            case 0xFB02:  // ﬂ -> fl
                folded.append("fl")
            case 0xFB03:  // ﬃ -> ffi
                folded.append("ffi")
            case 0xFB04:  // ﬄ -> ffl
                folded.append("ffl")
            case 0xFB05, 0xFB06:  // ﬅ, ﬆ -> st
                folded.append("st")
            default:
                if Self.whitespaceAndNewlineScalars.contains(scalar) {
                    folded.append("_")
                } else {
                    folded.unicodeScalars.append(scalar)
                }
            }
            if folded.utf8.count > Self.maxReservedParameterUTF8Length {
                return false
            }
        }
        return Self.reservedAuthorizationParameters.contains(folded)
    }

    private func normalizedRedirectBase(_ components: URLComponents) -> String {
        let scheme = components.scheme?.lowercased() ?? ""
        let host = components.host?.lowercased() ?? ""
        let port: Int
        if let explicitPort = components.port {
            port = explicitPort
        } else if scheme == OAuthURLScheme.https {
            port = OAuthDefaultPort.https
        } else if scheme == OAuthURLScheme.http {
            port = OAuthDefaultPort.http
        } else {
            port = -1
        }
        let path = components.path.isEmpty ? "/" : components.path
        return "\(scheme)://\(host):\(port)\(path)"
    }
}

extension AuthorizationCodeFlow: OAuthAuthorizationCodeFlowing {}

/// Removed in 1.0: OAuthAuthorizer runs the authorization code flow itself.
@available(*, unavailable, message: "OAuthAuthorizer runs the authorization code flow itself; present the URL through OAuthAuthorizationDelegate")
public struct OAuthAuthorizationCodeFlow: Sendable {}
