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

// MARK: - No-Redirect Session Delegate

/// `@unchecked Sendable`: `NSObject` is not `Sendable` on Linux; this delegate
/// has no stored mutable state.
final class OAuthNoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate,
    @unchecked Sendable
{
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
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

    /// Builds the authorization request URL.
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

        var queryItems: [URLQueryItem] = [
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
            queryItems.append(.init(name: OAuthParameterName.scope, value: scope))
        }

        components.queryItems = queryItems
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

        #if canImport(FoundationNetworking)
            let configuration = session.configuration.withoutURLCache()
        #else
            let configuration = session.configuration
        #endif
        let noRedirectDelegate = OAuthNoRedirectSessionDelegate()
        let noRedirectSession = URLSession(
            configuration: configuration,
            delegate: noRedirectDelegate,
            delegateQueue: nil
        )
        // Not `invalidateAndCancel()`: the request has ended when this runs,
        // and on swift-corelibs-foundation cancelling a task that has just
        // finished completes it again, so `data(for:)` resumes its
        // continuation twice and traps.
        defer { noRedirectSession.finishTasksAndInvalidate() }

        let (_, response) = try await noRedirectSession.data(for: request)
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
