import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

struct HTTPAuthenticationChallengeError: Error {
    let statusCode: Int
    let headers: [String: String]
}

/// Parsed representation of a `WWW-Authenticate` challenge (`Bearer` per RFC 6750 §3,
/// `DPoP` per RFC 9449 §7.1, syntax per RFC 9110 §11.6.1).
///
/// Servers return this challenge in `401 Unauthorized` and `403 Forbidden` responses
/// to indicate that a token is required or that the presented token lacks
/// sufficient scope.
///
/// ``HTTPAuthorizationChallenge/bearerChallenge`` and ``HTTPAuthorizationChallenge/dpopChallenge``
/// produce instances of this type.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#scope-challenge-handling
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#runtime-insufficient-scope-errors
/// - SeeAlso: [RFC 6750 §3](https://www.rfc-editor.org/rfc/rfc6750.html#section-3)
/// - SeeAlso: [RFC 9110 §11.6.1](https://www.rfc-editor.org/rfc/rfc9110.html#section-11.6.1)
public struct OAuthChallenge: Hashable, Sendable {
    /// Raw key-value parameters extracted from the challenge.
    public let parameters: [String: String]

    /// Creates a challenge from raw parsed parameters.
    /// - Parameter parameters: Key-value pairs from the `WWW-Authenticate` header.
    public init(parameters: [String: String]) {
        self.parameters = parameters
    }

    /// The `resource_metadata` parameter, parsed as a URL.
    ///
    /// Points to the server's RFC 9728 Protected Resource Metadata document.
    /// When present, ``OAuthAuthorizer`` uses this URL as the highest-priority
    /// discovery candidate.
    ///
    /// - Complexity: O(*n*), where *n* is the length of the `resource_metadata` parameter value.
    public var resourceMetadataURL: URL? {
        guard let value = parameters["resource_metadata"] else { return nil }
        return URL(string: value)
    }

    /// The `scope` parameter from the challenge, split on whitespace (RFC 6750 §3).
    ///
    /// Returns `nil` when the `scope` parameter is absent, and an empty set (`[]`) when
    /// `scope` is present but empty or whitespace-only (preserving the distinction from an
    /// omitted parameter for ``OAuthScopeSelecting/selectScopes(challengeScopes:scopesSupported:)``).
    ///
    /// - Complexity: O(*n*), where *n* is the length of the `scope` parameter value.
    public var scopes: Set<String>? {
        guard let value = parameters["scope"] else { return nil }
        return Set(value.split(whereSeparator: { $0.isWhitespace }).map(String.init))
    }

    /// Replaced by ``scopes``.
    @available(*, unavailable, message: "Use scopes, a Set<String>")
    public var scope: String? { fatalError() }

    /// The `error` parameter from the challenge (e.g., `"invalid_token"`, `"insufficient_scope"`).
    public var error: String? {
        parameters["error"]
    }

    /// The `error_description` parameter from the challenge.
    public var errorDescription: String? {
        parameters["error_description"]
    }
}

extension OAuthChallenge: CustomStringConvertible, CustomDebugStringConvertible {
    /// A redacted description listing sorted parameter names without raw `WWW-Authenticate` values.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``parameters``.
    public var description: String {
        "OAuthChallenge(parameters: \(sortedParameterNames))"
    }

    /// The same redacted summary as ``description``.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``parameters``.
    public var debugDescription: String { description }

    fileprivate var sortedParameterNames: [String] {
        LogRedaction.sortedHeaderNames(of: parameters)
    }
}

extension OAuthChallenge: CustomReflectable {
    /// A mirror listing sorted sanitized parameter names without raw values, for `dump(_:)` and debuggers.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``parameters``.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: ["parameters": sortedParameterNames],
            displayStyle: .struct)
    }
}

/// Renamed to ``OAuthChallenge``.
@available(*, unavailable, renamed: "OAuthChallenge")
public typealias OAuthBearerChallenge = OAuthChallenge

/// Client-side wrapper for discovered RFC 9728 Protected Resource Metadata,
/// preserving missing-`resource` handling and synthetic fallback tracking.
struct DiscoveredProtectedResourceMetadata: Decodable, Sendable, Equatable {
    let resource: String?
    let authorizationServers: [URL]
    let scopesSupported: [String]?
    /// Whether the resource accepts only DPoP-bound tokens (RFC 9449 §5.2).
    var dpopBoundAccessTokensRequired: Bool? = nil
    /// Whether this was synthesized because the server publishes no
    /// metadata: the authorization server is the server's origin.
    var isFallback = false

    enum CodingKeys: String, CodingKey {
        case resource
        case authorizationServers = "authorization_servers"
        case scopesSupported = "scopes_supported"
        case dpopBoundAccessTokensRequired = "dpop_bound_access_tokens_required"
    }
}

/// RFC8414/OIDC authorization server metadata.
struct OAuthAuthorizationServerMetadata: Decodable, Sendable, Equatable {
    let issuer: URL?
    let authorizationEndpoint: URL?
    let tokenEndpoint: URL?
    let registrationEndpoint: URL?
    let codeChallengeMethodsSupported: [String]?
    let tokenEndpointAuthMethodsSupported: [String]?
    let clientIDMetadataDocumentSupported: Bool?
    /// Whether authorization responses carry `iss` (RFC 9207).
    var authorizationResponseIssParameterSupported: Bool? = nil
    /// The JWS algorithms the server accepts in DPoP proofs (RFC 9449 §5.1).
    var dpopSigningAlgValuesSupported: [String]? = nil
    /// The scope values the authorization server supports (RFC 8414 §2), read
    /// for `offline_access` (SEP-2207).
    var scopesSupported: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case registrationEndpoint = "registration_endpoint"
        case codeChallengeMethodsSupported = "code_challenge_methods_supported"
        case tokenEndpointAuthMethodsSupported = "token_endpoint_auth_methods_supported"
        case clientIDMetadataDocumentSupported = "client_id_metadata_document_supported"
        case authorizationResponseIssParameterSupported = "authorization_response_iss_parameter_supported"
        case dpopSigningAlgValuesSupported = "dpop_signing_alg_values_supported"
        case scopesSupported = "scopes_supported"
    }

    /// The endpoints a 2025-03-26 server without metadata serves at its root:
    /// `/authorize`, `/token` and `/register`.
    static func defaultEndpoints(issuer: URL) -> OAuthAuthorizationServerMetadata {
        OAuthAuthorizationServerMetadata(
            issuer: issuer,
            authorizationEndpoint: issuer.appendingPathComponent("authorize"),
            tokenEndpoint: issuer.appendingPathComponent("token"),
            registrationEndpoint: issuer.appendingPathComponent("register"),
            codeChallengeMethodsSupported: [OAuthCodeChallengeMethod.s256],
            tokenEndpointAuthMethodsSupported: nil,
            clientIDMetadataDocumentSupported: nil)
    }
}

/// Issuer identifier comparison (RFC 8414 §3.3, RFC 9207 §2.4).
enum OAuthIssuer {
    /// Simple string comparison, except that a root issuer with and without
    /// its trailing slash (`https://as.example` and `https://as.example/`)
    /// name the same server.
    static func matches(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        let (shorter, longer) = lhs.count < rhs.count ? (lhs, rhs) : (rhs, lhs)
        // The shorter one must be a bare origin. Its parts are checked rather
        // than the origin rebuilt from them, so the result does not depend on
        // how a Foundation version spells an IPv6 host.
        guard longer == shorter + "/",
            let components = URLComponents(string: shorter), components.scheme != nil,
            components.host?.isEmpty == false, components.user == nil, components.password == nil,
            components.path.isEmpty, components.query == nil, components.fragment == nil
        else { return false }
        return true
    }
}

struct OAuthTokenResponse: Decodable, Sendable, Equatable {
    let accessToken: String
    let tokenType: String
    let expiresIn: Int?
    let scope: String?
    let refreshToken: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case scope
        case refreshToken = "refresh_token"
    }
}

extension OAuthTokenResponse {
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = try container.decode(String.self, forKey: .accessToken)
        // `token_type` is compared case-insensitively; whitespace is dropped once here.
        tokenType = try container.decode(String.self, forKey: .tokenType)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        expiresIn = try container.decodeIfPresent(Int.self, forKey: .expiresIn)
        scope = try container.decodeIfPresent(String.self, forKey: .scope)
        refreshToken = try container.decodeIfPresent(String.self, forKey: .refreshToken)
    }
}

struct OAuthTokenErrorResponse: Decodable {
    let error: String
}

/// An OAuth 2.1 access token and its associated metadata (RFC 6749 §5.1, RFC 8707 §2).
///
/// Stored by ``OAuthTokenStorage`` and produced by ``OAuthAuthorizer`` after a successful
/// token request. Use ``isExpired(at:skew:)`` to check validity before use.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#token-handling
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#resource-parameter-implementation
public struct OAuthAccessToken: Hashable, Codable, Sendable {
    /// An OAuth `token_type` value, such as `Bearer` or `DPoP` (RFC 6749 §5.1, RFC 9449 §5).
    ///
    /// Open to values added in a later revision. Unlike other open types in this module,
    /// equality and hashing are case-insensitive as required by RFC 6749 §5.1 and RFC 9449 §5.
    public struct TokenType: RawRepresentable, Hashable, Codable, Sendable,
        CustomStringConvertible, ExpressibleByStringLiteral
    {
        /// The wire `token_type` string.
        public let rawValue: String

        /// Creates a token type from its wire string.
        ///
        /// - Parameter rawValue: The wire `token_type` string.
        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        /// Creates a token type from a string literal.
        ///
        /// - Parameter value: The wire `token_type` string.
        public init(stringLiteral value: String) {
            self.rawValue = value
        }

        /// The wire `token_type` string.
        public var description: String { rawValue }

        /// Compares token types case-insensitively (RFC 6749 §5.1, RFC 9449 §5).
        ///
        /// - Parameters:
        ///   - lhs: A token type to compare.
        ///   - rhs: Another token type to compare.
        /// - Returns: `true` if `lhs` and `rhs` match case-insensitively.
        public static func == (lhs: TokenType, rhs: TokenType) -> Bool {
            lhs.rawValue.lowercased() == rhs.rawValue.lowercased()
        }

        /// Hashes the token type case-insensitively to match ``==(_:_:)``.
        ///
        /// - Parameter hasher: The hasher to use when combining the components of this instance.
        public func hash(into hasher: inout Hasher) {
            hasher.combine(rawValue.lowercased())
        }

        /// A Bearer token (`"Bearer"`, RFC 6750).
        public static let bearer: TokenType = "Bearer"

        /// A DPoP-bound token (`"DPoP"`, RFC 9449).
        public static let dpop: TokenType = "DPoP"
    }

    /// The raw token string for use in the `Authorization` header.
    public let value: String

    /// The token type returned by the authorization server: ``TokenType/bearer`` or ``TokenType/dpop``.
    public let tokenType: TokenType

    /// The UTC date after which the token is considered expired, or `nil` if no expiry was specified.
    public let expiresAt: Date?

    /// The set of OAuth scopes granted with this token.
    public let scopes: Set<String>

    /// The issuer URL of the authorization server that issued this token.
    ///
    /// Used to detect when the active authorization server changes between requests,
    /// triggering a token invalidation.
    public let authorizationServer: URL?

    /// The refresh token, if the authorization server issued one alongside the access token.
    public let refreshToken: String?

    /// The OAuth `client_id` this token was issued to, if the authorizer had one at storage time.
    ///
    /// Captures the `client_id` held by the authorizer's ``OAuthConfiguration/authentication`` when
    /// the token was saved — including identifiers assigned by Dynamic Client Registration
    /// (RFC 7591). `nil` when no `client_id` was configured (for example, the placeholder used
    /// before registration completes).
    public let clientID: String?

    /// The JWK thumbprint of the key a DPoP-bound token is bound to
    /// (RFC 7638), or `nil` for a Bearer token.
    public let keyThumbprint: String?

    private enum CodingKeys: String, CodingKey {
        case value
        case tokenType
        case expiresAt
        case scopes
        case authorizationServer
        case refreshToken
        case clientID
        case keyThumbprint
    }

    /// Creates an access token record.
    ///
    /// - Parameters:
    ///   - value: The raw access token string for use in the `Authorization` header.
    ///   - tokenType: The token type returned by the authorization server. Defaults to ``TokenType/bearer``.
    ///   - expiresAt: The UTC date after which the token is considered expired, or `nil` if unknown.
    ///   - scopes: The set of OAuth scopes granted with this token. Defaults to an empty set.
    ///   - authorizationServer: The issuer URL of the authorization server that issued this token, if known.
    ///   - refreshToken: The refresh token issued alongside the access token, if any.
    ///   - clientID: The OAuth `client_id` the token was issued to, if known.
    ///   - keyThumbprint: The RFC 7638 JWK thumbprint of the bound DPoP key, or `nil` for a Bearer token.
    public init(
        value: String,
        tokenType: TokenType = .bearer,
        expiresAt: Date? = nil,
        scopes: Set<String> = [],
        authorizationServer: URL? = nil,
        refreshToken: String? = nil,
        clientID: String? = nil,
        keyThumbprint: String? = nil
    ) {
        self.value = value
        self.tokenType = tokenType
        self.expiresAt = expiresAt
        self.scopes = scopes
        self.authorizationServer = authorizationServer
        self.refreshToken = refreshToken
        self.clientID = clientID
        self.keyThumbprint = keyThumbprint
    }

    /// Whether the token is DPoP-bound (`token_type` `DPoP`).
    public var isDPoPBound: Bool {
        tokenType == .dpop
    }

    /// Returns `true` if the token has expired or will expire within the skew window.
    ///
    /// - Parameters:
    ///   - date: The reference time to compare against. Defaults to `Date()`.
    ///   - skew: Clock skew buffer. Defaults to 30 seconds.
    ///     Tokens are considered expired when `date + skew >= expiresAt`.
    /// - Returns: `false` if `expiresAt` is `nil` (no expiry).
    public func isExpired(at date: Date = Date(), skew: Duration = .seconds(30)) -> Bool {
        guard let expiresAt else { return false }
        let skewSeconds = Double(skew.components.seconds) + Double(skew.components.attoseconds) * 1e-18
        return date.addingTimeInterval(max(0, skewSeconds)) >= expiresAt
    }

    /// Replaced by ``isExpired(at:skew:)``.
    @available(*, unavailable, message: "Use isExpired(at:skew:); skew is a Duration")
    public func isExpired(now: Date = Date(), skewSeconds: TimeInterval = 30) -> Bool { fatalError() }
}

extension OAuthAccessToken {
    /// Default clock skew buffer applied by ``isExpired(at:skew:)``.
    static let defaultExpirySkew: Duration = .seconds(30)
}

extension OAuthAccessToken: CustomStringConvertible, CustomDebugStringConvertible {
    /// A redacted summary of the access token that omits ``value`` and ``refreshToken``.
    ///
    /// Read the raw token values directly from ``value`` and ``refreshToken`` when needed.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``scopes``.
    public var description: String {
        let server = authorizationServer.map(LogRedaction.url) ?? "nil"
        let refresh = refreshToken != nil ? "<redacted>" : "nil"
        let expiry = Self.safeDateDescription(expiresAt)
        let redactedClientID = clientID.map(LogRedaction.clientID) ?? "nil"
        return "OAuthAccessToken(value: <redacted>, tokenType: \(sanitizedTokenType), "
            + "expiresAt: \(expiry), scopes: \(sanitizedScopes), "
            + "authorizationServer: \(server), refreshToken: \(refresh), "
            + "clientID: \(redactedClientID), keyThumbprint: \(sanitizedKeyThumbprint ?? "nil"))"
    }

    /// The same redacted summary as ``description``.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``scopes``.
    public var debugDescription: String { description }

    fileprivate var sanitizedTokenType: String {
        LogRedaction.peerText(tokenType.rawValue)
    }

    fileprivate var sanitizedScopes: [String] {
        scopes.map(LogRedaction.urlIfPresent).sorted()
    }

    fileprivate var sanitizedKeyThumbprint: String? {
        keyThumbprint.map { LogRedaction.peerText($0) }
    }

    /// Formats a `Date?` without trapping on Linux or Windows when `timeIntervalSinceReferenceDate`
    /// is non-finite or outside `Date.distantPast...Date.distantFuture`.
    fileprivate static func safeDateDescription(_ date: Date?) -> String {
        guard let date else { return "nil" }
        let interval = date.timeIntervalSinceReferenceDate
        return interval.isFinite && (Date.distantPast...Date.distantFuture).contains(date)
            ? "\(date)"
            : "\(interval)"
    }

    fileprivate var safeExpiresAtForMirror: Any {
        guard let expiresAt else { return Optional<Date>.none as Any }
        let interval = expiresAt.timeIntervalSinceReferenceDate
        return interval.isFinite && (Date.distantPast...Date.distantFuture).contains(expiresAt)
            ? (expiresAt as Any)
            : ("\(interval)" as Any)
    }
}

extension OAuthAccessToken: CustomReflectable {
    /// A mirror with the same redactions as ``description``, for `dump(_:)` and debuggers.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``scopes``.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "value": "<redacted>",
                "tokenType": sanitizedTokenType,
                "expiresAt": safeExpiresAtForMirror,
                "scopes": sanitizedScopes,
                "authorizationServer": authorizationServer.map(LogRedaction.url) as Any,
                "refreshToken": (refreshToken != nil ? "<redacted>" : nil) as Any,
                "clientID": clientID.map(LogRedaction.clientID) as Any,
                "keyThumbprint": sanitizedKeyThumbprint as Any,
            ],
            displayStyle: .struct)
    }
}

/// Token introspection result passed from the caller's token verifier to ``BearerTokenValidator``.
///
/// The validator uses this to enforce expiry and audience checks before allowing a request through.
/// Produce an instance in your ``BearerTokenValidator/TokenVerifier`` closure after verifying
/// the token's signature and extracting its claims.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#token-handling
public struct BearerTokenInfo: Sendable, Equatable {
    /// Audience values from the token (`aud` JWT claim or introspection response).
    ///
    /// `nil` indicates an opaque token whose audience cannot be inspected;
    /// ``BearerTokenValidator`` skips the audience check in that case.
    public let audience: [String]?

    /// Scopes granted by the token.
    public let scopes: Set<String>?

    /// UTC date after which the token is considered expired.
    ///
    /// `nil` means no expiry information is available and the expiry check is skipped.
    public let expiresAt: Date?

    /// Creates token introspection information.
    ///
    /// - Parameters:
    ///   - audience: The token's audience values (`aud` claim or introspection response), or `nil` if unavailable.
    ///   - scopes: The scopes granted by the token, or `nil` if unavailable.
    ///   - expiresAt: The UTC date after which the token is considered expired, or `nil` if unavailable.
    public init(
        audience: [String]? = nil,
        scopes: Set<String>? = nil,
        expiresAt: Date? = nil
    ) {
        self.audience = audience
        self.scopes = scopes
        self.expiresAt = expiresAt
    }
}

struct OAuthClientRegistrationResponse: Decodable {
    let clientID: String
    let clientSecret: String?
    let tokenEndpointAuthMethod: String?
    /// Unix timestamp after which `clientSecret` is no longer valid, per RFC 7591 §3.2.
    /// A value of `0` means the secret does not expire.
    let clientSecretExpiresAt: Int64?

    enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case clientSecret = "client_secret"
        case tokenEndpointAuthMethod = "token_endpoint_auth_method"
        case clientSecretExpiresAt = "client_secret_expires_at"
    }
}

/// RFC 9728 §2 OAuth Protected Resource Metadata.
///
/// Use this type to construct or parse the metadata document that MCP servers serve
/// at `/.well-known/oauth-protected-resource` per the MCP authorization specification.
///
/// Pair with ``ProtectedResourceMetadataResponder`` to automatically serve this
/// document in the server's validation pipeline.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#authorization-server-discovery
/// - SeeAlso: https://www.rfc-editor.org/rfc/rfc9728.html#section-2
public struct OAuthProtectedResourceMetadata: Codable, Hashable, Sendable {
    /// The canonical resource identifier (`resource`, RFC 8707).
    public var resource: String

    /// Authorization server issuer identifiers that protect this resource (`authorization_servers`).
    public var authorizationServers: [String]?

    /// URL of the protected resource's JSON Web Key Set document (`jwks_uri`).
    public var jwksURI: URL?

    /// OAuth scope values supported by this resource server (`scopes_supported`).
    public var scopesSupported: [String]?

    /// Supported methods of sending Bearer tokens to this resource (`bearer_methods_supported`).
    public var bearerMethodsSupported: [String]?

    /// JWS signing algorithms supported by this resource server (`resource_signing_alg_values_supported`).
    public var resourceSigningAlgValuesSupported: [String]?

    /// Human-readable name of the protected resource (`resource_name`).
    public var resourceName: String?

    /// URL of developer documentation for the protected resource (`resource_documentation`).
    public var resourceDocumentation: URL?

    /// URL of the protected resource's data usage policy (`resource_policy_uri`).
    public var resourcePolicyURI: URL?

    /// URL of the protected resource's terms of service (`resource_tos_uri`).
    public var resourceTOSURI: URL?

    /// Whether the protected resource supports mutual-TLS client certificate-bound access tokens
    /// (`tls_client_certificate_bound_access_tokens`).
    public var tlsClientCertificateBoundAccessTokens: Bool?

    /// Supported RFC 9396 `authorization_details` type values (`authorization_details_types_supported`).
    public var authorizationDetailsTypesSupported: [String]?

    /// JWS algorithms supported for validating DPoP proofs (`dpop_signing_alg_values_supported`, RFC 9449 §5.2).
    public var dpopSigningAlgValuesSupported: [String]?

    /// Whether the protected resource requires DPoP-bound access tokens
    /// (`dpop_bound_access_tokens_required`, RFC 9449 §5.2).
    public var dpopBoundAccessTokensRequired: Bool?

    private enum CodingKeys: String, CodingKey {
        case resource
        case authorizationServers = "authorization_servers"
        case jwksURI = "jwks_uri"
        case scopesSupported = "scopes_supported"
        case bearerMethodsSupported = "bearer_methods_supported"
        case resourceSigningAlgValuesSupported = "resource_signing_alg_values_supported"
        case resourceName = "resource_name"
        case resourceDocumentation = "resource_documentation"
        case resourcePolicyURI = "resource_policy_uri"
        case resourceTOSURI = "resource_tos_uri"
        case tlsClientCertificateBoundAccessTokens = "tls_client_certificate_bound_access_tokens"
        case authorizationDetailsTypesSupported = "authorization_details_types_supported"
        case dpopSigningAlgValuesSupported = "dpop_signing_alg_values_supported"
        case dpopBoundAccessTokensRequired = "dpop_bound_access_tokens_required"
    }

    /// Creates protected resource metadata.
    ///
    /// - Parameters:
    ///   - resource: The canonical RFC 8707 resource identifier (`resource`).
    ///   - authorizationServers: Authorization server issuer identifiers protecting this resource (`authorization_servers`).
    ///   - jwksURI: URL of the protected resource's JSON Web Key Set document (`jwks_uri`).
    ///   - scopesSupported: OAuth scope values supported by this resource server (`scopes_supported`).
    ///   - bearerMethodsSupported: Supported methods of sending Bearer tokens (`bearer_methods_supported`).
    ///   - resourceSigningAlgValuesSupported: JWS signing algorithms supported by this resource server (`resource_signing_alg_values_supported`).
    ///   - resourceName: Human-readable name of the protected resource (`resource_name`).
    ///   - resourceDocumentation: URL of developer documentation for the protected resource (`resource_documentation`).
    ///   - resourcePolicyURI: URL of the protected resource's data usage policy (`resource_policy_uri`).
    ///   - resourceTOSURI: URL of the protected resource's terms of service (`resource_tos_uri`).
    ///   - tlsClientCertificateBoundAccessTokens: Whether mutual-TLS certificate-bound tokens are supported (`tls_client_certificate_bound_access_tokens`).
    ///   - authorizationDetailsTypesSupported: Supported RFC 9396 `authorization_details` type values (`authorization_details_types_supported`).
    ///   - dpopSigningAlgValuesSupported: JWS algorithms supported for validating DPoP proofs (`dpop_signing_alg_values_supported`).
    ///   - dpopBoundAccessTokensRequired: Whether the resource requires DPoP-bound access tokens (`dpop_bound_access_tokens_required`).
    public init(
        resource: String,
        authorizationServers: [String]? = nil,
        jwksURI: URL? = nil,
        scopesSupported: [String]? = nil,
        bearerMethodsSupported: [String]? = nil,
        resourceSigningAlgValuesSupported: [String]? = nil,
        resourceName: String? = nil,
        resourceDocumentation: URL? = nil,
        resourcePolicyURI: URL? = nil,
        resourceTOSURI: URL? = nil,
        tlsClientCertificateBoundAccessTokens: Bool? = nil,
        authorizationDetailsTypesSupported: [String]? = nil,
        dpopSigningAlgValuesSupported: [String]? = nil,
        dpopBoundAccessTokensRequired: Bool? = nil
    ) {
        self.resource = resource
        self.authorizationServers = authorizationServers
        self.jwksURI = jwksURI
        self.scopesSupported = scopesSupported
        self.bearerMethodsSupported = bearerMethodsSupported
        self.resourceSigningAlgValuesSupported = resourceSigningAlgValuesSupported
        self.resourceName = resourceName
        self.resourceDocumentation = resourceDocumentation
        self.resourcePolicyURI = resourcePolicyURI
        self.resourceTOSURI = resourceTOSURI
        self.tlsClientCertificateBoundAccessTokens = tlsClientCertificateBoundAccessTokens
        self.authorizationDetailsTypesSupported = authorizationDetailsTypesSupported
        self.dpopSigningAlgValuesSupported = dpopSigningAlgValuesSupported
        self.dpopBoundAccessTokensRequired = dpopBoundAccessTokensRequired
    }

    /// Decodes protected resource metadata leniently, decoding unparsable optional URL strings as `nil`.
    ///
    /// - Parameter decoder: The decoder to read data from.
    /// - Throws: `DecodingError` if the required `resource` field is missing or any typed field has an invalid type.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        resource = try container.decode(String.self, forKey: .resource)
        authorizationServers = try container.decodeIfPresent([String].self, forKey: .authorizationServers)
        jwksURI = Self.decodeOptionalURL(container, forKey: .jwksURI)
        scopesSupported = try container.decodeIfPresent([String].self, forKey: .scopesSupported)
        bearerMethodsSupported = try container.decodeIfPresent([String].self, forKey: .bearerMethodsSupported)
        resourceSigningAlgValuesSupported = try container.decodeIfPresent(
            [String].self, forKey: .resourceSigningAlgValuesSupported)
        resourceName = try container.decodeIfPresent(String.self, forKey: .resourceName)
        resourceDocumentation = Self.decodeOptionalURL(container, forKey: .resourceDocumentation)
        resourcePolicyURI = Self.decodeOptionalURL(container, forKey: .resourcePolicyURI)
        resourceTOSURI = Self.decodeOptionalURL(container, forKey: .resourceTOSURI)
        tlsClientCertificateBoundAccessTokens = try container.decodeIfPresent(
            Bool.self, forKey: .tlsClientCertificateBoundAccessTokens)
        authorizationDetailsTypesSupported = try container.decodeIfPresent(
            [String].self, forKey: .authorizationDetailsTypesSupported)
        dpopSigningAlgValuesSupported = try container.decodeIfPresent(
            [String].self, forKey: .dpopSigningAlgValuesSupported)
        dpopBoundAccessTokensRequired = try container.decodeIfPresent(
            Bool.self, forKey: .dpopBoundAccessTokensRequired)
    }

    private static func decodeOptionalURL(
        _ container: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys
    ) -> URL? {
        guard let raw = try? container.decodeIfPresent(String.self, forKey: key),
            !raw.isEmpty,
            !raw.contains(where: \.isWhitespace),
            let url = URL(string: raw),
            url.scheme != nil
        else { return nil }
        return url
    }
}

/// Renamed to ``OAuthProtectedResourceMetadata``.
@available(
    *, unavailable, renamed: "OAuthProtectedResourceMetadata",
    message: "authorizationServers is now [String]? instead of [URL]"
)
public typealias OAuthProtectedResourceServerMetadata = OAuthProtectedResourceMetadata
