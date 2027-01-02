#if HTTPClient
import Foundation
import Synchronization

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// RFC 8693 token exchange.
///
/// Enterprise-managed authorization (SEP-990) uses it at the enterprise
/// identity provider: the client exchanges the user's ID token for an
/// identity assertion (ID-JAG), then presents the ID-JAG to the MCP
/// authorization server with the ``OAuthConfiguration/GrantType/jwtBearer``
/// grant. ``OAuthConfiguration/enterpriseManaged(authentication:authorizationServer:identityProvider:idTokenProvider:allowsDiscoveredAuthorizationServer:)``
/// combines both steps.
///
/// - SeeAlso: https://modelcontextprotocol.io/extensions/auth/enterprise-managed-authorization
/// - SeeAlso: [RFC 8693](https://www.rfc-editor.org/rfc/rfc8693.html)
/// - SeeAlso: [RFC 7523](https://www.rfc-editor.org/rfc/rfc7523.html)
public enum OAuthTokenExchange {
    /// Token type identifiers (RFC 8693 §3, SEP-990).
    ///
    /// Open to values added in a later revision.
    public struct TokenType: RawRepresentable, Hashable, Codable, Sendable,
        CustomStringConvertible, ExpressibleByStringLiteral
    {
        /// The token type URI.
        public let rawValue: String

        /// Creates a token type from its URI.
        ///
        /// - Parameter rawValue: The token type URI.
        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        /// Creates a token type from a string literal.
        ///
        /// - Parameter value: The token type URI.
        public init(stringLiteral value: String) {
            self.rawValue = value
        }

        /// The token type URI.
        public var description: String { rawValue }

        /// An OAuth 2.0 access token.
        public static let accessToken: TokenType = "urn:ietf:params:oauth:token-type:access_token"
        /// An OAuth 2.0 refresh token.
        public static let refreshToken: TokenType = "urn:ietf:params:oauth:token-type:refresh_token"
        /// An OpenID Connect ID token.
        public static let idToken: TokenType = "urn:ietf:params:oauth:token-type:id_token"
        /// A JWT (RFC 7519 §9).
        public static let jwt: TokenType = "urn:ietf:params:oauth:token-type:jwt"
        /// A base64url-encoded SAML 2.0 assertion.
        public static let saml2: TokenType = "urn:ietf:params:oauth:token-type:saml2"
        /// An Identity Assertion JWT Authorization Grant (SEP-990).
        public static let idJAG: TokenType = "urn:ietf:params:oauth:token-type:id-jag"
    }

    /// The parameters of a token exchange request.
    public struct Request: Sendable, Hashable {
        /// The token to exchange, such as an ID token.
        public var subjectToken: String
        /// The type of ``subjectToken``.
        public var subjectTokenType: TokenType
        /// The type of the token to issue.
        public var requestedTokenType: TokenType
        /// Where the issued token will be used: for an ID-JAG, the issuer of
        /// the MCP authorization server.
        public var audience: String?
        /// The resource the issued token is for (RFC 8707).
        public var resource: URL?
        /// The scopes to request.
        public var scopes: Set<String>?

        /// Creates a token exchange request.
        ///
        /// - Parameters:
        ///   - subjectToken: The security token to exchange, such as an ID token.
        ///   - subjectTokenType: The ``OAuthTokenExchange/TokenType`` of `subjectToken`.
        ///   - requestedTokenType: The ``OAuthTokenExchange/TokenType`` of the token to issue.
        ///   - audience: The target audience for the issued token (for an ID-JAG, the MCP authorization server's issuer), if any.
        ///   - resource: The RFC 8707 target resource URL for the issued token, if any.
        ///   - scopes: The scopes to request for the issued token, if any.
        public init(
            subjectToken: String,
            subjectTokenType: TokenType,
            requestedTokenType: TokenType,
            audience: String? = nil,
            resource: URL? = nil,
            scopes: Set<String>? = nil
        ) {
            self.subjectToken = subjectToken
            self.subjectTokenType = subjectTokenType
            self.requestedTokenType = requestedTokenType
            self.audience = audience
            self.resource = resource
            self.scopes = scopes
        }
    }

    /// A successful token exchange response (RFC 8693 §2.2.1).
    public struct Response: Sendable, Hashable, Codable {
        /// The issued token. For an ID-JAG, the JWT to present to the MCP
        /// authorization server.
        public let accessToken: String
        /// The type of ``accessToken``.
        public let issuedTokenType: TokenType
        /// How the token is used; `N_A` for tokens that are not access tokens.
        /// Empty when the response has none; the SDK does not check it.
        public let tokenType: OAuthAccessToken.TokenType
        /// Lifetime of the issued token, decoded from the integer `expires_in` seconds field.
        public let expiresIn: Duration?
        /// The granted scopes, decoded from the space-separated `scope` field (RFC 6749 §3.3).
        public let scopes: Set<String>?
        /// A refresh token, if the server issued one.
        public let refreshToken: String?

        /// Creates a token exchange response.
        ///
        /// - Parameters:
        ///   - accessToken: The issued security token.
        ///   - issuedTokenType: The ``OAuthTokenExchange/TokenType`` of `accessToken`.
        ///   - tokenType: How the token is used (for example ``OAuthAccessToken/TokenType/bearer`` or `"N_A"`).
        ///   - expiresIn: The lifetime of the issued token, if known.
        ///   - scopes: The granted scopes, if any.
        ///   - refreshToken: A refresh token issued alongside `accessToken`, if any.
        public init(
            accessToken: String,
            issuedTokenType: TokenType,
            tokenType: OAuthAccessToken.TokenType,
            expiresIn: Duration? = nil,
            scopes: Set<String>? = nil,
            refreshToken: String? = nil
        ) {
            self.accessToken = accessToken
            self.issuedTokenType = issuedTokenType
            self.tokenType = tokenType
            self.expiresIn = expiresIn
            self.scopes = scopes
            self.refreshToken = refreshToken
        }

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case issuedTokenType = "issued_token_type"
            case tokenType = "token_type"
            case expiresIn = "expires_in"
            case scope
            case refreshToken = "refresh_token"
        }

        /// Decodes a token exchange response.
        ///
        /// - Parameter decoder: The decoder to read data from.
        /// - Throws: `DecodingError` if `access_token` is missing or any field has an invalid type.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            accessToken = try container.decode(String.self, forKey: .accessToken)
            issuedTokenType = TokenType(
                rawValue: try container.decodeIfPresent(String.self, forKey: .issuedTokenType) ?? "")
            tokenType = OAuthAccessToken.TokenType(
                rawValue: try container.decodeIfPresent(String.self, forKey: .tokenType) ?? "")
            expiresIn = try container.decodeIfPresent(Int64.self, forKey: .expiresIn).map { .seconds($0) }
            if let scopeString = try container.decodeIfPresent(String.self, forKey: .scope) {
                let parsed = Set(scopeString.split(whereSeparator: { $0.isWhitespace }).map(String.init))
                scopes = parsed.isEmpty ? nil : parsed
            } else {
                scopes = nil
            }
            refreshToken = try container.decodeIfPresent(String.self, forKey: .refreshToken)
        }

        /// Encodes the token exchange response into RFC 8693 JSON format.
        ///
        /// - Parameter encoder: The encoder to write data to.
        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(accessToken, forKey: .accessToken)
            if !issuedTokenType.rawValue.isEmpty {
                try container.encode(issuedTokenType, forKey: .issuedTokenType)
            }
            if !tokenType.rawValue.isEmpty {
                try container.encode(tokenType, forKey: .tokenType)
            }
            if let expiresIn {
                // RFC 8693 §2.2.1 / RFC 6749 §5.1: non-negative integer seconds; clamp
                // positive sub-second durations to 1 so a short lifetime is not encoded as expired.
                let seconds: Int64 = expiresIn <= .zero ? 0 : max(Int64(1), expiresIn.components.seconds)
                try container.encode(seconds, forKey: .expiresIn)
            }
            if let scopes, !scopes.isEmpty {
                try container.encode(scopes.sorted().joined(separator: " "), forKey: .scope)
            }
            try container.encodeIfPresent(refreshToken, forKey: .refreshToken)
        }
    }

    /// Exchanges a token at `tokenEndpoint`.
    ///
    /// The request follows no redirects. The endpoint must be `https` and not a
    /// private IP literal.
    ///
    /// - Parameters:
    ///   - request: The tokens and their types, the audience, resource and scopes.
    ///   - tokenEndpoint: The token endpoint of the server that issues the token.
    ///   - authentication: How the client authenticates to that server.
    ///   - issuer: The authorization server's issuer identifier, passed to
    ///     `private_key_jwt` authentication (RFC 7523 §3). `nil` when not known.
    ///   - session: The URL session for the request.
    /// - Returns: The issued token.
    /// - Throws: ``OAuthAuthorizationError/tokenRequestFailed``
    ///   for an error response, ``OAuthAuthorizationError/tokenResponseInvalid`` for a
    ///   response without a token, and
    ///   ``OAuthAuthorizationError/issuedTokenTypeMismatch`` when the
    ///   server issued another token type than requested.
    public static func exchange(
        _ request: Request,
        tokenEndpoint: URL,
        authentication: OAuthConfiguration.TokenEndpointAuthentication,
        issuer: String? = nil,
        session: URLSession = .shared
    ) async throws -> Response {
        try await exchange(
            request,
            tokenEndpoint: tokenEndpoint,
            authentication: authentication,
            issuer: issuer,
            session: session,
            urlPolicy: OAuthURLPolicy())
    }

    static func exchange(
        _ request: Request,
        tokenEndpoint: URL,
        authentication: OAuthConfiguration.TokenEndpointAuthentication,
        issuer: String? = nil,
        session: URLSession = .shared,
        urlPolicy: OAuthURLPolicy
    ) async throws -> Response {
        // The application names this endpoint, so it may be on loopback.
        try urlPolicy.validateAuthorizationServerAndHost(
            tokenEndpoint, context: "Token exchange endpoint", allowingLoopback: true)

        var parameters: [String: String] = [
            OAuthParameterName.grantType: OAuthGrantTypeValue.tokenExchange,
            OAuthParameterName.subjectToken: request.subjectToken,
            OAuthParameterName.subjectTokenType: request.subjectTokenType.rawValue,
            OAuthParameterName.requestedTokenType: request.requestedTokenType.rawValue,
        ]
        if let audience = request.audience {
            parameters[OAuthParameterName.audience] = audience
        }
        if let resource = request.resource {
            parameters[OAuthParameterName.resource] = resource.absoluteString
        }
        if let scopes = request.scopes, !scopes.isEmpty {
            parameters[OAuthParameterName.scope] = scopes.sorted().joined(separator: " ")
        }

        var urlRequest = URLRequest(url: tokenEndpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue(ContentType.formURLEncoded, forHTTPHeaderField: HTTPHeaderName.contentType)
        urlRequest.setValue(ContentType.json, forHTTPHeaderField: HTTPHeaderName.accept)
        try await authentication.apply(
            to: &urlRequest, bodyParameters: &parameters, tokenEndpoint: tokenEndpoint, issuer: issuer)
        urlRequest.httpBody = OAuthFormEncoding.encode(parameters)

        let (data, response) = try await session.oauthData(
            for: urlRequest, redirects: .none, validator: urlPolicy)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw OAuthAuthorizationError(code: .tokenRequestFailed)
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            let oauthError = (try? JSONDecoder().decode(OAuthTokenErrorResponse.self, from: data))?.error
            throw OAuthAuthorizationError.makeTokenRequestFailed(
                statusCode: httpResponse.statusCode, oauthError: oauthError)
        }
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data),
            !decoded.accessToken.isEmpty
        else {
            throw OAuthAuthorizationError.tokenResponseInvalid
        }
        guard decoded.issuedTokenType == request.requestedTokenType else {
            throw OAuthAuthorizationError.makeIssuedTokenTypeMismatch(
                expected: request.requestedTokenType.rawValue,
                actual: decoded.issuedTokenType.rawValue.isEmpty ? nil : decoded.issuedTokenType.rawValue)
        }
        return decoded
    }

    /// Discovers the token endpoint of `issuer` from its authorization server
    /// metadata (RFC 8414) or OpenID configuration.
    ///
    /// The metadata's `issuer` must match. The endpoint it names must be `https`,
    /// may be on a loopback host only when `issuer` is, and never on a private IP
    /// literal (host names are not resolved).
    ///
    /// - Parameters:
    ///   - issuer: The authorization server or identity provider issuer URL.
    ///   - session: The `URLSession` used for metadata discovery requests. Defaults to `.shared`.
    /// - Returns: The validated token endpoint URL from the server's metadata.
    /// - Throws: ``OAuthAuthorizationError/invalidResourceURI`` when `issuer` is not an
    ///   absolute URL with a host, or has a fragment, and
    ///   ``OAuthAuthorizationError/insecureAuthorizationServerEndpoint``
    ///   or ``OAuthAuthorizationError/privateIPAddressBlocked`` when `issuer` is
    ///   refused, before any request;
    ///   ``OAuthAuthorizationError/authorizationServerIssuerMismatch``
    ///   when its metadata names another issuer;
    ///   ``OAuthAuthorizationError/authorizationServerMetadataDiscoveryFailed`` when every
    ///   metadata URL answers 404 or 410; ``OAuthAuthorizationError/metadataUnavailable``
    ///   when a metadata request fails otherwise (a network error, another status, or a body
    ///   that is not metadata); `CancellationError` when cancelled;
    ///   ``OAuthAuthorizationError/tokenEndpointMissing`` when the metadata has no token
    ///   endpoint; and, for the token endpoint, the errors `issuer` is refused with, or
    ///   ``OAuthAuthorizationError/privateIPAddressBlocked`` when its host is a
    ///   loopback host while `issuer` is not.
    public static func discoverTokenEndpoint(
        forIssuer issuer: URL,
        session: URLSession = .shared
    ) async throws -> URL {
        try await discoverTokenEndpoint(forIssuer: issuer, session: session, urlPolicy: OAuthURLPolicy())
    }

    static func discoverTokenEndpoint(
        forIssuer issuer: URL,
        session: URLSession = .shared,
        urlPolicy: OAuthURLPolicy
    ) async throws -> URL {
        let discovery = OAuthDiscoveryClient(
            metadataDiscovery: DefaultOAuthMetadataDiscovery(), urlValidator: urlPolicy)
        // The application names the issuer, so it may be on loopback.
        let (_, metadata) = try await discovery.fetchAuthorizationServerMetadata(
            candidates: [issuer], trustedIssuer: nil, reportRefused: true, allowingLoopback: true, session: session)
        guard let tokenEndpoint = metadata.tokenEndpoint else {
            throw OAuthAuthorizationError.tokenEndpointMissing
        }
        // The provider's metadata names this endpoint: it gets the checks
        // `exchange` applies, and is on loopback only when the provider is.
        try urlPolicy.validateAuthorizationServerAndHost(
            tokenEndpoint, context: "Token exchange endpoint",
            allowingLoopback: OAuthURLPolicy.isLoopback(issuer))
        return tokenEndpoint
    }
}

// MARK: - Enterprise-managed authorization (SEP-990)

extension OAuthConfiguration {
    /// The enterprise identity provider that issues identity assertions
    /// (ID-JAGs) for enterprise-managed authorization (SEP-990).
    public struct EnterpriseIdentityProvider: Sendable {
        /// Where to send the token exchange.
        ///
        /// Frozen: no case is added in 1.x (a token endpoint, or an issuer to discover it from).
        public enum Endpoint: Sendable, Hashable {
            /// The token endpoint of the identity provider.
            case tokenEndpoint(URL)
            /// The issuer of the identity provider; its token endpoint is
            /// discovered from its metadata.
            case issuer(URL)
        }

        /// Where to send the token exchange.
        public var endpoint: Endpoint
        /// How the client authenticates to the identity provider.
        public var authentication: TokenEndpointAuthentication
        /// Accepts loopback `http` endpoints (local tests).
        package var allowsLoopbackHTTP = false

        /// Creates an enterprise identity provider description.
        ///
        /// - Parameters:
        ///   - endpoint: The identity provider's token endpoint or issuer URL for discovery.
        ///   - authentication: How the client authenticates to the identity provider's token endpoint.
        public init(endpoint: Endpoint, authentication: TokenEndpointAuthentication) {
            self.endpoint = endpoint
            self.authentication = authentication
        }
    }

    /// Returns the user's ID token, the subject of the token exchange. The
    /// application obtains it by signing the user in at the identity provider.
    public typealias IDTokenProvider = @Sendable (_ session: URLSession) async throws -> String

    /// Creates a configuration for enterprise-managed authorization (SEP-990).
    ///
    /// For each token request the authorizer:
    /// 1. asks `idTokenProvider` for the user's ID token;
    /// 2. exchanges it at the identity provider for an ID-JAG (RFC 8693), with
    ///    the authorization server's issuer as `audience`, the MCP server as
    ///    `resource` and the requested scopes;
    /// 3. presents the ID-JAG to the MCP authorization server with the
    ///    jwt-bearer grant (RFC 7523), authenticated with `authentication`.
    ///
    /// No client registration happens.
    ///
    /// - Parameters:
    ///   - authentication: The client's credentials at the MCP authorization
    ///     server, usually `.clientSecretBasic` or `.clientSecretPost`.
    ///   - authorizationServer: The issuer of the MCP authorization server, so that
    ///     the MCP server cannot direct the ID-JAG and the client credentials
    ///     elsewhere. Its metadata must name it as `issuer`. `nil` uses the
    ///     server named in the protected resource metadata, and needs
    ///     `allowsDiscoveredAuthorizationServer`.
    ///   - identityProvider: The identity provider and the client's credentials there.
    ///   - idTokenProvider: Returns the user's ID token.
    ///   - allowsDiscoveredAuthorizationServer: With `authorizationServer: nil`, lets the
    ///     MCP server's metadata choose the authorization server. Off by default.
    /// - Returns: An ``OAuthConfiguration`` using the ``OAuthConfiguration/GrantType/jwtBearer``
    ///   grant backed by RFC 8693 token exchange at `identityProvider`. Adjust optional
    ///   properties such as ``authorizationLimits`` or ``additionalTokenRequestParameters``
    ///   on the returned configuration.
    /// - SeeAlso: https://modelcontextprotocol.io/extensions/auth/enterprise-managed-authorization
    /// - SeeAlso: [RFC 8693](https://www.rfc-editor.org/rfc/rfc8693.html)
    /// - SeeAlso: [RFC 7523](https://www.rfc-editor.org/rfc/rfc7523.html)
    public static func enterpriseManaged(
        authentication: TokenEndpointAuthentication,
        authorizationServer: URL?,
        identityProvider: EnterpriseIdentityProvider,
        idTokenProvider: @escaping IDTokenProvider,
        allowsDiscoveredAuthorizationServer: Bool = false
    ) -> Self {
        let urlPolicy = OAuthURLPolicy(
            allowLoopbackHTTPForAuthorizationServer: identityProvider.allowsLoopbackHTTP)
        // The identity provider's token endpoint, found once.
        let resolved = ResolvedEndpoint()
        return OAuthConfiguration(
            grantType: .jwtBearer,
            authentication: authentication,
            endpointOverrides: EndpointOverrides(authorizationServer: authorizationServer),
            assertionProvider: { context, session in
                let subject = try await idTokenProvider(session)
                let tokenEndpoint: URL
                let idpIssuer: String?
                switch identityProvider.endpoint {
                case .tokenEndpoint(let url):
                    tokenEndpoint = url
                    idpIssuer = nil
                case .issuer(let issuer):
                    idpIssuer = issuer.absoluteString
                    if let cached = resolved.url {
                        tokenEndpoint = cached
                    } else {
                        tokenEndpoint = try await OAuthTokenExchange.discoverTokenEndpoint(
                            forIssuer: issuer, session: session, urlPolicy: urlPolicy)
                        resolved.url = tokenEndpoint
                    }
                }
                do {
                    let response = try await OAuthTokenExchange.exchange(
                        OAuthTokenExchange.Request(
                            subjectToken: subject,
                            subjectTokenType: .idToken,
                            requestedTokenType: .idJAG,
                            audience: context.audience,
                            resource: context.resource,
                            scopes: context.requestedScopes),
                        tokenEndpoint: tokenEndpoint,
                        authentication: identityProvider.authentication,
                        issuer: idpIssuer,
                        session: session,
                        urlPolicy: urlPolicy)
                    return response.accessToken
                } catch {
                    // The metadata may have changed: discover it again next
                    // time. A cancelled exchange says nothing about it.
                    if !(error is CancellationError), !Task.isCancelled { resolved.url = nil }
                    throw error
                }
            },
            allowsDiscoveredAuthorizationServer: allowsDiscoveredAuthorizationServer)
    }

    /// A URL shared by the calls of one assertion provider.
    private final class ResolvedEndpoint: Sendable {
        private let stored = Mutex<URL?>(nil)

        var url: URL? {
            get { stored.withLock { $0 } }
            set { stored.withLock { $0 = newValue } }
        }
    }
}

// MARK: - Descriptions & Reflection

extension OAuthTokenExchange.Request: CustomStringConvertible, CustomDebugStringConvertible {
    /// A redacted summary of the token exchange request that omits ``subjectToken``.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``scopes``.
    public var description: String {
        let sortedScopes = sanitizedScopes.map { "\($0)" } ?? "nil"
        let redactedResource = resource.map(LogRedaction.url) ?? "nil"
        return "OAuthTokenExchange.Request(subjectToken: <redacted>, "
            + "subjectTokenType: \(sanitizedSubjectTokenType), requestedTokenType: \(sanitizedRequestedTokenType), "
            + "audience: \(redactedAudience ?? "nil"), resource: \(redactedResource), scopes: \(sortedScopes))"
    }

    /// The same redacted summary as ``description``.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``scopes``.
    public var debugDescription: String { description }

    fileprivate var sanitizedSubjectTokenType: String { LogRedaction.urlIfPresent(subjectTokenType.rawValue) }
    fileprivate var sanitizedRequestedTokenType: String { LogRedaction.urlIfPresent(requestedTokenType.rawValue) }
    fileprivate var redactedAudience: String? { audience.map(LogRedaction.urlIfPresent) }
    fileprivate var sanitizedScopes: [String]? { scopes.map { $0.map(LogRedaction.urlIfPresent).sorted() } }
}

extension OAuthTokenExchange.Request: CustomReflectable {
    /// A mirror with the same redactions as ``description``, for `dump(_:)` and debuggers.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``scopes``.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "subjectToken": "<redacted>",
                "subjectTokenType": sanitizedSubjectTokenType,
                "requestedTokenType": sanitizedRequestedTokenType,
                "audience": redactedAudience as Any,
                "resource": resource.map(LogRedaction.url) as Any,
                "scopes": sanitizedScopes as Any,
            ],
            displayStyle: .struct)
    }
}

extension OAuthTokenExchange.Response: CustomStringConvertible, CustomDebugStringConvertible {
    /// A redacted summary of the token exchange response that omits ``accessToken`` and ``refreshToken``.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``scopes``.
    public var description: String {
        let sortedScopes = sanitizedScopes.map { "\($0)" } ?? "nil"
        let expiry = expiresIn.map { "\($0)" } ?? "nil"
        let refresh = refreshToken != nil ? "<redacted>" : "nil"
        return "OAuthTokenExchange.Response(accessToken: <redacted>, "
            + "issuedTokenType: \(sanitizedIssuedTokenType), tokenType: \(sanitizedTokenType), "
            + "expiresIn: \(expiry), scopes: \(sortedScopes), refreshToken: \(refresh))"
    }

    /// The same redacted summary as ``description``.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``scopes``.
    public var debugDescription: String { description }

    fileprivate var sanitizedIssuedTokenType: String { LogRedaction.urlIfPresent(issuedTokenType.rawValue) }
    fileprivate var sanitizedTokenType: String { LogRedaction.peerText(tokenType.rawValue) }
    fileprivate var sanitizedScopes: [String]? { scopes.map { $0.map(LogRedaction.urlIfPresent).sorted() } }
}

extension OAuthTokenExchange.Response: CustomReflectable {
    /// A mirror with the same redactions as ``description``, for `dump(_:)` and debuggers.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``scopes``.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "accessToken": "<redacted>",
                "issuedTokenType": sanitizedIssuedTokenType,
                "tokenType": sanitizedTokenType,
                "expiresIn": expiresIn as Any,
                "scopes": sanitizedScopes as Any,
                "refreshToken": (refreshToken != nil ? "<redacted>" : nil) as Any,
            ],
            displayStyle: .struct)
    }
}

extension OAuthConfiguration.EnterpriseIdentityProvider.Endpoint: CustomStringConvertible, CustomDebugStringConvertible {
    /// A redacted description stripping userinfo, query, and fragment from the endpoint URL.
    public var description: String {
        switch self {
        case .tokenEndpoint(let url):
            return "tokenEndpoint(\(LogRedaction.url(url)))"
        case .issuer(let url):
            return "issuer(\(LogRedaction.url(url)))"
        }
    }

    /// The same redacted summary as ``description``.
    public var debugDescription: String { description }
}

extension OAuthConfiguration.EnterpriseIdentityProvider.Endpoint: CustomReflectable {
    /// A mirror with the same URL redaction as ``description``, for `dump(_:)` and debuggers.
    public var customMirror: Mirror {
        switch self {
        case .tokenEndpoint(let url):
            return Mirror(self, children: ["tokenEndpoint": LogRedaction.url(url)], displayStyle: .enum)
        case .issuer(let url):
            return Mirror(self, children: ["issuer": LogRedaction.url(url)], displayStyle: .enum)
        }
    }
}

extension OAuthConfiguration.EnterpriseIdentityProvider: CustomStringConvertible, CustomDebugStringConvertible {
    /// A redacted description of the enterprise identity provider with redacted endpoint URL and authentication.
    public var description: String {
        "EnterpriseIdentityProvider(endpoint: \(endpoint), authentication: \(authentication))"
    }

    /// The same redacted summary as ``description``.
    public var debugDescription: String { description }
}

extension OAuthConfiguration.EnterpriseIdentityProvider: CustomReflectable {
    /// A mirror exposing the redacted ``endpoint`` and ``authentication``, for `dump(_:)` and debuggers.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "endpoint": endpoint,
                "authentication": authentication,
            ],
            displayStyle: .struct)
    }
}
#endif
