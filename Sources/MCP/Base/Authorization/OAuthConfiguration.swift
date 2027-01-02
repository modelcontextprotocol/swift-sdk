#if HTTPClient
import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

import Crypto

/// Configuration for OAuth 2.1 authorization used by ``HTTPClientTransport``.
///
/// Authorization is optional and disabled by default. Pass an
/// `OAuthAuthorizer(configuration:)` to `HTTPClientTransport(endpoint:authorizer:)` to
/// enable automatic Bearer or DPoP token acquisition.
///
/// Build a configuration with one of the grant factories —
/// ``authorizationCode(authentication:redirectURI:delegate:)``,
/// ``clientCredentials(authentication:)``,
/// ``jwtBearer(assertionProvider:authentication:)``, or
/// ``enterpriseManaged(authentication:authorizationServer:identityProvider:idTokenProvider:allowsDiscoveredAuthorizationServer:)``
/// — then adjust any optional properties.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#authorization-flow-steps
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#client-registration-approaches
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization#client-registration
public struct OAuthConfiguration: Sendable {
    /// The OAuth 2.1 grant type to use for token acquisition (RFC 6749 §4.1, §4.4; RFC 7523).
    ///
    /// New grant types can appear in a minor release, so a `switch` needs a `default`.
    ///
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#authorization-flow-steps
    /// - SeeAlso: https://modelcontextprotocol.io/extensions/auth/oauth-client-credentials
    public struct GrantType: Hashable, Sendable, CustomStringConvertible {
        /// The `grant_type` value of the token request.
        public let rawValue: String

        init(rawValue: String) {
            self.rawValue = rawValue
        }

        /// The `grant_type` string.
        public var description: String { rawValue }

        /// OAuth 2.1 authorization_code flow with PKCE (RFC 6749 §4.1).
        public static let authorizationCode = GrantType(rawValue: OAuthGrantTypeValue.authorizationCode)

        /// OAuth 2.1 client_credentials flow (RFC 6749 §4.4).
        public static let clientCredentials = GrantType(rawValue: OAuthGrantTypeValue.clientCredentials)

        /// RFC 7523 JWT bearer grant (`urn:ietf:params:oauth:grant-type:jwt-bearer`).
        ///
        /// The token request presents the JWT that ``OAuthConfiguration/assertionProvider``
        /// returns: an identity assertion (ID-JAG) for enterprise-managed authorization
        /// (SEP-990), or a workload identity token (SEP-1933). No client registration
        /// happens.
        public static let jwtBearer = GrantType(rawValue: OAuthGrantTypeValue.jwtBearer)
    }

    /// How the client authenticates to the OAuth token endpoint (RFC 6749 §2.3, RFC 7523 §2.2, §3).
    ///
    /// Create one with a static member, such as
    /// ``clientSecretBasic(clientID:clientSecret:)`` or ``dynamicRegistration``.
    /// New methods can appear in a minor release.
    ///
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#client-registration-approaches
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization#client-registration
    /// - SeeAlso: [RFC 6749 §2.3](https://www.rfc-editor.org/rfc/rfc6749.html#section-2.3)
    /// - SeeAlso: [RFC 7523 §2.2](https://www.rfc-editor.org/rfc/rfc7523.html#section-2.2)
    public struct TokenEndpointAuthentication: Sendable, Equatable {
        enum Method: Sendable {
            case clientSecretBasic(clientSecret: String)
            case clientSecretPost(clientSecret: String)
            case publicClient
            case dynamicRegistration
            case unauthenticated
            case clientIDMetadataDocument(URL)
            case privateKeyJWT(ClientAssertionProvider)
        }

        /// The client ID, or `""` for ``dynamicRegistration`` before registration completes
        /// or ``unauthenticated``.
        public let clientID: String

        let method: Method
        let signingQueue: SecureEnclaveSigningQueue?

        init(clientID: String, method: Method, signingQueue: SecureEnclaveSigningQueue? = nil) {
            self.clientID = clientID
            self.method = method
            self.signingQueue = signingQueue
        }

        /// Creates `client_secret_basic` authentication using the `Authorization` header (RFC 6749 §2.3.1).
        ///
        /// - Parameters:
        ///   - clientID: The OAuth client identifier.
        ///   - clientSecret: The OAuth client secret.
        /// - Returns: A token endpoint authentication using HTTP Basic credentials.
        public static func clientSecretBasic(clientID: String, clientSecret: String) -> Self {
            Self(clientID: clientID, method: .clientSecretBasic(clientSecret: clientSecret))
        }

        /// Creates `client_secret_post` authentication using form parameters (RFC 6749 §2.3.1).
        ///
        /// - Parameters:
        ///   - clientID: The OAuth client identifier.
        ///   - clientSecret: The OAuth client secret.
        /// - Returns: A token endpoint authentication that sends credentials in the request body.
        public static func clientSecretPost(clientID: String, clientSecret: String) -> Self {
            Self(clientID: clientID, method: .clientSecretPost(clientSecret: clientSecret))
        }

        /// Creates pre-registered public client authentication (`token_endpoint_auth_method=none`).
        ///
        /// - Parameter clientID: The pre-registered OAuth client identifier.
        /// - Returns: A public client token endpoint authentication.
        public static func publicClient(clientID: String) -> Self {
            Self(clientID: clientID, method: .publicClient)
        }

        /// Client that registers dynamically with the authorization server (RFC 7591).
        ///
        /// Negotiates `token_endpoint_auth_method` from the authorization server's
        /// `token_endpoint_auth_methods_supported` metadata (`none`, `client_secret_basic`,
        /// or `client_secret_post`) and adopts the method and credentials returned in the
        /// registration response.
        public static var dynamicRegistration: Self {
            Self(clientID: "", method: .dynamicRegistration)
        }

        /// No client authentication at the token endpoint.
        ///
        /// Sends no client credentials and performs no dynamic client registration.
        /// Used by default for ``OAuthConfiguration/jwtBearer(assertionProvider:authentication:)``,
        /// where the JWT assertion identifies the client.
        public static var unauthenticated: Self {
            Self(clientID: "", method: .unauthenticated)
        }

        /// Creates public client authentication identified by a Client ID Metadata Document URL (SEP-991).
        ///
        /// - Parameter url: The HTTPS URL of the client's metadata document.
        /// - Returns: A token endpoint authentication using `url` as the client identifier.
        public static func clientIDMetadataDocument(_ url: URL) -> Self {
            Self(clientID: url.absoluteString, method: .clientIDMetadataDocument(url))
        }

        /// Creates `private_key_jwt` authentication using a custom ``OAuthConfiguration/ClientAssertionProvider`` (RFC 7523 §2.2).
        ///
        /// - Parameters:
        ///   - clientID: The OAuth client identifier.
        ///   - assertionProvider: A closure that produces a signed JWT client assertion for each token request.
        /// - Returns: A `private_key_jwt` token endpoint authentication.
        public static func privateKeyJWT(
            clientID: String,
            assertionProvider: @escaping ClientAssertionProvider
        ) -> Self {
            Self(clientID: clientID, method: .privateKeyJWT(assertionProvider))
        }

        /// Creates `private_key_jwt` authentication signed with an ES256 ``OAuthSigningKey`` (RFC 7523 §3).
        ///
        /// The built-in signer sets `iss` and `sub` to `clientID`, `aud` to the authorization
        /// server's issuer identifier when known (falling back to the token endpoint URL when
        /// the token endpoint is configured without discovery), `iat` to the current time,
        /// `exp` to `iat + lifetime`, and a fresh random `jti`.
        ///
        /// - Parameters:
        ///   - clientID: The OAuth client identifier.
        ///   - key: A P-256 signing key (for example `P256.Signing.PrivateKey` or
        ///     `SecureEnclave.P256.Signing.PrivateKey` on Apple platforms).
        ///   - lifetime: Lifetime of each signed assertion. Defaults to 300 seconds; must be greater than `.zero`.
        /// - Returns: A `private_key_jwt` token endpoint authentication backed by `key`.
        public static func privateKeyJWT(
            clientID: String,
            key: some OAuthSigningKey,
            lifetime: Duration = .seconds(300)
        ) -> Self {
            precondition(lifetime > .zero, "private_key_jwt assertion lifetime must be greater than zero")
            let lifetimeSeconds = max(Int64(1), lifetime.components.seconds)
            let signingQueue = SecureEnclaveSigningQueue(
                for: key,
                label: "com.modelcontextprotocol.mcp.secure-enclave.jwt"
            )
            return Self(
                clientID: clientID,
                method: .privateKeyJWT { context in
                    // RFC 7519 §2 NumericDate as Int64: `Int` is 32 bits on watchOS.
                    let issuedAtSeconds = try Date().jwtNumericDate()
                    let (expirationSeconds, overflow) = issuedAtSeconds.addingReportingOverflow(lifetimeSeconds)
                    if overflow {
                        throw EncodingError.invalidValue(
                            lifetime,
                            EncodingError.Context(
                                codingPath: [],
                                debugDescription:
                                    "private_key_jwt assertion lifetime produces an unrepresentable expiration time"))
                    }

                    // RFC 7523 §3: use the authorization server's issuer as `aud` when known,
                    // falling back to the token endpoint URL when configured without discovery.
                    let header = try JSONSerialization.data(withJSONObject: [
                        JWTClaimName.algorithm: "ES256",
                        JWTClaimName.type: JWTClaimName.typeValue,
                    ])
                    let payload = try JSONSerialization.data(withJSONObject: [
                        JWTClaimName.issuer: context.clientID,
                        JWTClaimName.subject: context.clientID,
                        JWTClaimName.audience: context.issuer ?? context.tokenEndpoint.absoluteString,
                        JWTClaimName.issuedAt: issuedAtSeconds,
                        JWTClaimName.expiration: expirationSeconds,
                        JWTClaimName.jwtID: UUID().uuidString,
                    ])
                    let signingInput = "\(header.base64URLEncodedString()).\(payload.base64URLEncodedString())"
                    let signature = try await key.signOffCooperativePoolIfNeeded(
                        Data(signingInput.utf8),
                        queue: signingQueue
                    ).rawRepresentation
                    return "\(signingInput).\(signature.base64URLEncodedString())"
                },
                signingQueue: signingQueue)
        }

        /// Replaced by ``publicClient(clientID:)`` and ``dynamicRegistration``.
        @available(*, unavailable, message: "Use .publicClient(clientID:), or .dynamicRegistration for an empty client ID")
        public static func none(clientID: String) -> Self { fatalError() }

        /// Replaced by ``privateKeyJWT(clientID:key:lifetime:)`` and ``privateKeyJWT(clientID:assertionProvider:)``.
        @available(
            *, unavailable,
            message:
                "Use .privateKeyJWT(clientID:key:lifetime:), or .privateKeyJWT(clientID:assertionProvider:) with a ClientAssertionProvider"
        )
        public static func privateKeyJWT(clientID: String, assertionFactory: @escaping JWTAssertionFactory) -> Self {
            fatalError()
        }

        /// The `token_endpoint_auth_method` (RFC 7591), for example `client_secret_basic`.
        ///
        /// For ``dynamicRegistration``, returns `"none"` before registration; the actual method is
        /// negotiated from the server's `token_endpoint_auth_methods_supported` during dynamic
        /// client registration.
        public var methodName: String {
            switch method {
            case .clientSecretBasic: return OAuthTokenEndpointAuthMethod.clientSecretBasic
            case .clientSecretPost: return OAuthTokenEndpointAuthMethod.clientSecretPost
            case .publicClient, .dynamicRegistration, .unauthenticated, .clientIDMetadataDocument:
                return OAuthTokenEndpointAuthMethod.none
            case .privateKeyJWT: return OAuthTokenEndpointAuthMethod.privateKeyJWT
            }
        }

        /// Whether this authentication method authenticates with a `client_secret`.
        var usesClientSecret: Bool {
            switch method {
            case .clientSecretBasic, .clientSecretPost:
                return true
            case .publicClient, .dynamicRegistration, .unauthenticated, .clientIDMetadataDocument, .privateKeyJWT:
                return false
            }
        }

        /// Derives updated token endpoint authentication from a client registration response
        /// (RFC 7591 §2, §3.2.1).
        ///
        /// For dynamically registered clients (`.dynamicRegistration`, `.publicClient`, and
        /// `.clientIDMetadataDocument` falling back to DCR), adopts the returned
        /// `token_endpoint_auth_method` and `client_secret`. For already-configured secret or JWT
        /// methods, preserves the configured method while updating the client ID (and secret when
        /// non-empty).
        func registered(
            clientID: String,
            clientSecret: String?,
            tokenEndpointAuthMethod: String? = nil,
            requestedAuthMethod: String? = nil
        ) throws -> Self {
            guard !clientID.isEmpty else {
                throw OAuthAuthorizationError.makeRegistrationResponseInvalid("empty client_id")
            }
            let nonEmptySecret = clientSecret.flatMap { $0.isEmpty ? nil : $0 }
            switch method {
            case .clientSecretBasic(let current):
                return .clientSecretBasic(clientID: clientID, clientSecret: nonEmptySecret ?? current)
            case .clientSecretPost(let current):
                return .clientSecretPost(clientID: clientID, clientSecret: nonEmptySecret ?? current)
            case .publicClient, .dynamicRegistration, .clientIDMetadataDocument:
                let normalizedMethod = tokenEndpointAuthMethod?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                switch normalizedMethod {
                case nil, "":
                    // RFC 7591 §2: `client_secret_basic` is the default when omitted, unless the
                    // client negotiated `client_secret_post`; if no secret was issued, the
                    // registered client is a public client (`none`).
                    if let secret = nonEmptySecret {
                        if requestedAuthMethod == OAuthTokenEndpointAuthMethod.clientSecretPost {
                            return .clientSecretPost(clientID: clientID, clientSecret: secret)
                        }
                        return .clientSecretBasic(clientID: clientID, clientSecret: secret)
                    }
                    return .publicClient(clientID: clientID)
                case OAuthTokenEndpointAuthMethod.none:
                    return .publicClient(clientID: clientID)
                case OAuthTokenEndpointAuthMethod.clientSecretBasic:
                    guard let secret = nonEmptySecret else {
                        throw OAuthAuthorizationError.makeRegistrationResponseInvalid(
                            "token_endpoint_auth_method '\(OAuthTokenEndpointAuthMethod.clientSecretBasic)' requires a non-empty client_secret"
                        )
                    }
                    return .clientSecretBasic(clientID: clientID, clientSecret: secret)
                case OAuthTokenEndpointAuthMethod.clientSecretPost:
                    guard let secret = nonEmptySecret else {
                        throw OAuthAuthorizationError.makeRegistrationResponseInvalid(
                            "token_endpoint_auth_method '\(OAuthTokenEndpointAuthMethod.clientSecretPost)' requires a non-empty client_secret"
                        )
                    }
                    return .clientSecretPost(clientID: clientID, clientSecret: secret)
                case let unsupported?:
                    let sanitized = MCPRequestHeaders.sanitized(unsupported, limit: 64)
                    throw OAuthAuthorizationError.makeRegistrationResponseInvalid(
                        "unsupported token_endpoint_auth_method '\(sanitized)'"
                    )
                }
            case .unauthenticated:
                return self
            case .privateKeyJWT:
                return Self(clientID: clientID, method: method, signingQueue: signingQueue)
            }
        }

        func apply(
            to request: inout URLRequest,
            bodyParameters: inout [String: String],
            tokenEndpoint: URL,
            issuer: String? = nil
        ) async throws {
            switch method {
            case .clientSecretBasic(let clientSecret):
                // RFC 6749 §2.3.1: percent-encode client_id and client_secret with
                // application/x-www-form-urlencoded before concatenation.
                let encodedID = clientID.rfc6749PercentEncoded()
                let encodedSecret = clientSecret.rfc6749PercentEncoded()
                let basic = Data("\(encodedID):\(encodedSecret)".utf8).base64EncodedString()
                request.setValue("Basic \(basic)", forHTTPHeaderField: HTTPHeaderName.authorization)
            case .clientSecretPost(let clientSecret):
                bodyParameters[OAuthParameterName.clientID] = clientID
                bodyParameters[OAuthParameterName.clientSecret] = clientSecret
            case .publicClient:
                if !clientID.isEmpty {
                    bodyParameters[OAuthParameterName.clientID] = clientID
                }
            case .dynamicRegistration, .unauthenticated:
                // Not yet registered or unauthenticated: do not send client credentials.
                break
            case .clientIDMetadataDocument(let url):
                bodyParameters[OAuthParameterName.clientID] = url.absoluteString
            case .privateKeyJWT(let assertionProvider):
                bodyParameters[OAuthParameterName.clientID] = clientID
                bodyParameters[OAuthParameterName.clientAssertionType] =
                    OAuthClientAssertionType.jwtBearer
                let context = ClientAssertionContext(
                    clientID: clientID,
                    tokenEndpoint: tokenEndpoint,
                    issuer: issuer
                )
                bodyParameters[OAuthParameterName.clientAssertion] =
                    try await assertionProvider(context)
            }
        }

        /// Returns whether two authentication values use the same method, client ID, and secret.
        ///
        /// Two `private_key_jwt` values with the same client ID are equal because closures cannot
        /// be compared.
        ///
        /// - Parameters:
        ///   - lhs: A token endpoint authentication value to compare.
        ///   - rhs: Another token endpoint authentication value to compare.
        /// - Returns: `true` if `lhs` and `rhs` represent the same authentication method and credentials.
        public static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.clientID == rhs.clientID else { return false }
            switch (lhs.method, rhs.method) {
            case (.clientSecretBasic(let l), .clientSecretBasic(let r)),
                (.clientSecretPost(let l), .clientSecretPost(let r)):
                return l == r
            case (.publicClient, .publicClient),
                (.dynamicRegistration, .dynamicRegistration),
                (.unauthenticated, .unauthenticated),
                (.privateKeyJWT, .privateKeyJWT):
                return true
            case (.clientIDMetadataDocument(let l), .clientIDMetadataDocument(let r)):
                return l == r
            default:
                return false
            }
        }
    }

    // MARK: - Client Assertions (RFC 7523 §3)

    /// What a `private_key_jwt` client assertion is for (RFC 7523 §3).
    public struct ClientAssertionContext: Sendable {
        /// The client ID: the assertion's `iss` and `sub`.
        public let clientID: String
        /// The token endpoint the assertion is sent to.
        public let tokenEndpoint: URL
        /// The authorization server's issuer identifier, the `aud` RFC 7523 §3 asks for; `nil`
        /// when the token endpoint is configured without discovery.
        public let issuer: String?

        /// Creates a client assertion context.
        ///
        /// - Parameters:
        ///   - clientID: The OAuth client identifier (`iss` and `sub`).
        ///   - tokenEndpoint: The token endpoint URL the assertion is sent to.
        ///   - issuer: The authorization server's issuer identifier (`aud`), or `nil` when configured without discovery.
        public init(clientID: String, tokenEndpoint: URL, issuer: String?) {
            self.clientID = clientID
            self.tokenEndpoint = tokenEndpoint
            self.issuer = issuer
        }
    }

    /// Closure used to generate a `private_key_jwt` client assertion (RFC 7523 §2.2).
    public typealias ClientAssertionProvider = @Sendable (ClientAssertionContext) async throws -> String

    /// Replaced by ``ClientAssertionProvider``.
    @available(
        *, unavailable,
        message: "Use ClientAssertionProvider; it takes a ClientAssertionContext with the issuer (RFC 7523 §3)"
    )
    public typealias JWTAssertionFactory = @Sendable (_ tokenEndpoint: URL, _ clientID: String) async throws -> String

    /// Removed: the P-256 key passed to ``TokenEndpointAuthentication/privateKeyJWT(clientID:key:lifetime:)`` implies ES256.
    @available(*, unavailable, message: "Removed: the P-256 key implies ES256")
    public struct PrivateKeyJWTSigningAlgorithm: Hashable, Sendable {}

    /// Removed: ``TokenEndpointAuthentication/privateKeyJWT(clientID:key:lifetime:)`` checks its lifetime with a precondition.
    @available(
        *, unavailable,
        message: "Removed: privateKeyJWT(clientID:key:lifetime:) checks its lifetime with a precondition"
    )
    public enum PrivateKeyJWTAssertionError: Error, Sendable {
        /// Removed along with ``PrivateKeyJWTAssertionError``.
        case invalidLifetime(TimeInterval)
        /// Removed along with ``PrivateKeyJWTAssertionError``.
        case cryptographyUnavailable
    }

    /// Replaced by ``TokenEndpointAuthentication/privateKeyJWT(clientID:key:lifetime:)``.
    @available(*, unavailable, message: "Use TokenEndpointAuthentication.privateKeyJWT(clientID:key:lifetime:)")
    public static func makePrivateKeyJWTAssertion(
        clientID: String,
        tokenEndpoint: URL,
        privateKeyPEM: String,
        signingAlgorithm: PrivateKeyJWTSigningAlgorithm? = nil,
        audience: String? = nil,
        issuedAt: Date = Date(),
        expiresIn: TimeInterval = 300
    ) throws -> String { fatalError() }

    // MARK: - Authorization Limits

    /// Controls retry behavior for authorization challenges.
    public struct AuthorizationLimits: Hashable, Sendable {
        /// Maximum number of total attempts for a single MCP request, including
        /// the initial attempt (`1` allows no non-nonce retry; the default `3`
        /// allows up to `2` retries).
        public var maximumAuthorizationAttempts: Int {
            didSet { maximumAuthorizationAttempts = max(1, maximumAuthorizationAttempts) }
        }

        /// Maximum number of scope step-up attempts for a resource and operation.
        public var maximumScopeUpgradeAttempts: Int {
            didSet { maximumScopeUpgradeAttempts = max(1, maximumScopeUpgradeAttempts) }
        }

        /// Creates authorization attempt limits.
        ///
        /// Both values are clamped to a minimum of `1`.
        ///
        /// - Parameters:
        ///   - maximumAuthorizationAttempts: Maximum total attempts per request (initial attempt plus retries). Defaults to 3.
        ///   - maximumScopeUpgradeAttempts: Maximum scope step-up attempts per resource+operation. Defaults to 2.
        public init(
            maximumAuthorizationAttempts: Int = 3,
            maximumScopeUpgradeAttempts: Int = 2
        ) {
            self.maximumAuthorizationAttempts = max(1, maximumAuthorizationAttempts)
            self.maximumScopeUpgradeAttempts = max(1, maximumScopeUpgradeAttempts)
        }

        /// The default limits: 3 authorization attempts and 2 scope step-up attempts.
        public static let `default` = AuthorizationLimits()

        /// Renamed to ``maximumAuthorizationAttempts``.
        @available(*, unavailable, renamed: "maximumAuthorizationAttempts")
        public var maxAuthorizationAttempts: Int { fatalError() }

        /// Renamed to ``maximumScopeUpgradeAttempts``.
        @available(*, unavailable, renamed: "maximumScopeUpgradeAttempts")
        public var maxScopeUpgradeAttempts: Int { fatalError() }

        /// Renamed to ``init(maximumAuthorizationAttempts:maximumScopeUpgradeAttempts:)``.
        @available(*, unavailable, renamed: "init(maximumAuthorizationAttempts:maximumScopeUpgradeAttempts:)")
        public init(
            maxAuthorizationAttempts: Int = 3,
            maxScopeUpgradeAttempts: Int = 2
        ) { fatalError() }
    }

    /// Renamed to ``AuthorizationLimits``.
    @available(*, unavailable, renamed: "AuthorizationLimits")
    public typealias RetryPolicy = AuthorizationLimits

    // MARK: - Endpoint Overrides

    /// Optional endpoint overrides for discovery.
    public struct EndpointOverrides: Hashable, Sendable {
        /// Optional override for the protected resource metadata URL.
        public var protectedResourceMetadataURL: URL?

        /// Optional override for the authorization server issuer URL.
        ///
        /// Its metadata is used whatever `issuer` it names, except with the
        /// ``GrantType/jwtBearer`` grant: the issuer is the audience of the
        /// assertion, so it must be this URL (RFC 8414 §3.3), or the grant
        /// fails with
        /// ``OAuthAuthorizationError/authorizationServerIssuerMismatch``.
        public var authorizationServer: URL?

        /// Optional override for the token endpoint.
        ///
        /// Token requests, and with them the assertion of the
        /// ``GrantType/jwtBearer`` grant and the client credentials, go only
        /// here. The authorization server is still discovered from the
        /// protected resource metadata unless ``authorizationServer`` is
        /// set, and its issuer is the
        /// ``AssertionContext/audience`` the assertion provider is asked for;
        /// set ``authorizationServer`` too to fix both.
        public var tokenEndpoint: URL?

        /// Optional override for the resource indicator used in token requests (RFC 8707 §2).
        ///
        /// It must cover the MCP endpoint. ``OAuthAuthorizer`` also stores tokens in its
        /// ``OAuthTokenStorage`` under it. Without it, the key is the endpoint until the
        /// authorizer has read the protected resource metadata, and the metadata's `resource`
        /// after. For a storage that keeps tokens across launches, set it to the server's
        /// resource, so the first request after a launch finds its token.
        public var resource: URL?

        /// Creates endpoint overrides for OAuth discovery.
        ///
        /// A `nil` parameter leaves the corresponding endpoint to automatic discovery.
        ///
        /// - Parameters:
        ///   - protectedResourceMetadataURL: Override for the protected resource metadata URL, or `nil`.
        ///   - authorizationServer: Override for the authorization server issuer URL, or `nil`.
        ///   - tokenEndpoint: Override for the token endpoint URL, or `nil`.
        ///   - resource: Override for the RFC 8707 resource indicator URL, or `nil`.
        public init(
            protectedResourceMetadataURL: URL? = nil,
            authorizationServer: URL? = nil,
            tokenEndpoint: URL? = nil,
            resource: URL? = nil
        ) {
            self.protectedResourceMetadataURL = protectedResourceMetadataURL
            self.authorizationServer = authorizationServer
            self.tokenEndpoint = tokenEndpoint
            self.resource = resource
        }

        /// No overrides; discover every endpoint automatically.
        public static let discovered = EndpointOverrides()

        /// Renamed to ``discovered``.
        @available(*, unavailable, renamed: "discovered")
        public static var none: EndpointOverrides { fatalError() }

        /// Renamed to ``authorizationServer``.
        @available(*, unavailable, renamed: "authorizationServer")
        public var authorizationServerURL: URL? {
            get { fatalError() }
            set { fatalError() }
        }

        /// Renamed to ``init(protectedResourceMetadataURL:authorizationServer:tokenEndpoint:resource:)``.
        @available(*, unavailable, renamed: "init(protectedResourceMetadataURL:authorizationServer:tokenEndpoint:resource:)")
        public init(
            protectedResourceMetadataURL: URL? = nil,
            authorizationServerURL: URL? = nil,
            tokenEndpoint: URL? = nil,
            resource: URL? = nil
        ) { fatalError() }
    }

    // MARK: - Access Token Provider

    /// Context supplied to ``AccessTokenProvider`` after SDK discovery is complete.
    public struct AccessTokenProviderContext: Sendable {
        /// HTTP status code that triggered authorization handling (typically `401` or `403`,
        /// or `0` during proactive refresh).
        public let statusCode: Int
        /// Target MCP endpoint URL.
        public let endpoint: URL
        /// Canonical RFC8707 resource URI for token audience binding.
        public let resource: URL
        /// Selected authorization server issuer URL, if discovered.
        public let authorizationServer: URL?
        /// Authorization endpoint from AS metadata, if available. The SDK has
        /// not checked it: it may be on a loopback or private host.
        public let authorizationEndpoint: URL?
        /// Token endpoint from AS metadata (or configuration override), if
        /// available. One from AS metadata has not been checked: it may be on
        /// a loopback or private host.
        public let tokenEndpoint: URL?
        /// Dynamic registration endpoint from AS metadata, if available. The
        /// SDK has not checked it: it may be on a loopback or private host.
        public let registrationEndpoint: URL?
        /// Scopes parsed from the latest challenge header's `scope` parameter, or `nil` when
        /// absent. An empty set (`[]`) indicates an explicit empty `scope=""` parameter.
        public let challengedScopes: Set<String>?
        /// `scopes_supported` from protected resource metadata, when present.
        public let scopesSupported: [String]?
        /// Scope set selected by SDK for the pending authorization attempt.
        public let requestedScopes: Set<String>?

        /// Replaced by ``challengedScopes``.
        @available(*, unavailable, message: "Use challengedScopes, a Set<String>")
        public var challengedScope: String? { fatalError() }

        /// Creates an access token provider context.
        ///
        /// - Parameters:
        ///   - statusCode: The HTTP status code that triggered authorization (`401`, `403`, or `0` for proactive refresh).
        ///   - endpoint: The target MCP endpoint URL.
        ///   - resource: The canonical RFC 8707 resource URI for token audience binding.
        ///   - authorizationServer: The selected authorization server issuer URL, if discovered.
        ///   - authorizationEndpoint: The authorization endpoint from server metadata, if available.
        ///   - tokenEndpoint: The token endpoint from server metadata or configuration override, if available.
        ///   - registrationEndpoint: The dynamic registration endpoint from server metadata, if available.
        ///   - challengedScopes: The scopes from the latest challenge header's `scope` parameter, if present.
        ///   - scopesSupported: The `scopes_supported` values from protected resource metadata, if present.
        ///   - requestedScopes: The scope set selected by the SDK for the pending authorization attempt, if any.
        public init(
            statusCode: Int,
            endpoint: URL,
            resource: URL,
            authorizationServer: URL?,
            authorizationEndpoint: URL?,
            tokenEndpoint: URL?,
            registrationEndpoint: URL?,
            challengedScopes: Set<String>?,
            scopesSupported: [String]?,
            requestedScopes: Set<String>?
        ) {
            self.statusCode = statusCode
            self.endpoint = endpoint
            self.resource = resource
            self.authorizationServer = authorizationServer
            self.authorizationEndpoint = authorizationEndpoint
            self.tokenEndpoint = tokenEndpoint
            self.registrationEndpoint = registrationEndpoint
            self.challengedScopes = challengedScopes
            self.scopesSupported = scopesSupported
            self.requestedScopes = requestedScopes
        }

        /// Replaced by ``init(statusCode:endpoint:resource:authorizationServer:authorizationEndpoint:tokenEndpoint:registrationEndpoint:challengedScopes:scopesSupported:requestedScopes:)``.
        @available(
            *, unavailable,
            message:
                "Use init(statusCode:endpoint:resource:authorizationServer:authorizationEndpoint:tokenEndpoint:registrationEndpoint:challengedScopes:scopesSupported:requestedScopes:) with challengedScopes: Set<String>?"
        )
        public init(
            statusCode: Int,
            endpoint: URL,
            resource: URL,
            authorizationServer: URL?,
            authorizationEndpoint: URL?,
            tokenEndpoint: URL?,
            registrationEndpoint: URL?,
            challengedScope: String?,
            scopesSupported: [String]?,
            requestedScopes: Set<String>?
        ) {
            fatalError()
        }
    }

    /// Optional provider for externally acquired access tokens.
    ///
    /// Return an ``OAuthAccessToken`` (with optional expiry for proactive refresh) or `nil`
    /// to fall through to the configured grant. Tokens returned by this provider are always
    /// presented as Bearer tokens.
    ///
    /// The provider runs while the authorizer handles a challenge or proactive refresh, and
    /// other challenges of the transport wait for it: it must not send requests through the
    /// transport it authorizes.
    public typealias AccessTokenProvider = @Sendable (
        _ context: AccessTokenProviderContext,
        _ session: URLSession
    ) async throws -> OAuthAccessToken?

    // MARK: - JWT Bearer Assertions

    /// What ``AssertionProvider`` knows when a ``GrantType/jwtBearer`` token
    /// request is about to be sent.
    public struct AssertionContext: Sendable {
        /// The issuer identifier of the authorization server: the audience of the assertion.
        public let audience: String
        /// The canonical RFC 8707 resource URI of the MCP server.
        public let resource: URL
        /// The token endpoint the assertion is sent to.
        public let tokenEndpoint: URL
        /// The scopes the token request asks for, if any.
        public let requestedScopes: Set<String>?

        /// Creates an assertion context.
        ///
        /// - Parameters:
        ///   - audience: The issuer identifier of the authorization server.
        ///   - resource: The canonical RFC 8707 resource URI of the MCP server.
        ///   - tokenEndpoint: The token endpoint URL the assertion is sent to.
        ///   - requestedScopes: The scopes requested for the token, if any.
        public init(audience: String, resource: URL, tokenEndpoint: URL, requestedScopes: Set<String>?) {
            self.audience = audience
            self.resource = resource
            self.tokenEndpoint = tokenEndpoint
            self.requestedScopes = requestedScopes
        }
    }

    /// Returns the JWT presented by a ``GrantType/jwtBearer`` token request.
    ///
    /// Called for every token request; return a fresh assertion each time.
    /// An error thrown here fails the authorization attempt.
    public typealias AssertionProvider = @Sendable (
        _ context: AssertionContext,
        _ session: URLSession
    ) async throws -> String

    // MARK: - Properties

    /// The grant type used for token acquisition.
    public private(set) var grantType: GrantType

    /// The configured token endpoint authentication method.
    public var authentication: TokenEndpointAuthentication

    /// Controls retry behavior for authorization challenges.
    public var authorizationLimits: AuthorizationLimits

    /// Renamed to ``authorizationLimits``.
    @available(*, unavailable, renamed: "authorizationLimits")
    public var retryPolicy: AuthorizationLimits {
        get { fatalError() }
        set { fatalError() }
    }

    /// Optional endpoint overrides for discovery.
    public var endpointOverrides: EndpointOverrides

    /// Package-scoped compatibility option for local environments.
    package var allowLoopbackHTTPAuthorizationServerEndpoints: Bool

    /// Redirect URI used for authorization requests (`nil` for non-interactive grants).
    public var authorizationRedirectURI: URL?

    /// Additional form fields to include in token requests.
    public var additionalTokenRequestParameters: [String: String]

    /// Whether the authorization code grant adds `offline_access` to the
    /// requested scopes, to ask for a refresh token (SEP-2207).
    ///
    /// Off by default. When on, the scope is added to the authorization and
    /// token requests only when the authorization server lists
    /// `offline_access` in its metadata's `scopes_supported` and the request
    /// already carries scopes: a request without a `scope` parameter keeps
    /// the authorization server's default scopes. A refresh of such a token
    /// that names scopes keeps `offline_access`, and `offline_access` added
    /// this way does not count as a new scope step-up attempt. The
    /// authorization server may still issue no refresh token. Other grants
    /// ignore it.
    public var requestsOfflineAccess: Bool = false

    /// The `client_name` sent during dynamic client registration (RFC 7591).
    /// Defaults to `"mcp-swift-sdk"`. Override with your application's name.
    public var clientName: String

    /// The OpenID Connect `application_type` sent during dynamic client
    /// registration (SEP-837).
    ///
    /// Frozen: no case is added in 1.x (OpenID Connect Dynamic Registration defines `native` and `web`).
    public enum ApplicationType: String, Hashable, Sendable {
        /// An app on the user's device: loopback or custom-scheme redirects.
        case native
        /// A web-hosted client: `https` redirects on a non-loopback host.
        case web
    }

    /// The `application_type` sent during dynamic client registration.
    /// `nil` infers it: `web` for the authorization code grant with an
    /// `https` redirect URI on a non-loopback host, otherwise `native`.
    public var applicationType: ApplicationType?

    /// The `application_type` to register with.
    var registrationApplicationType: ApplicationType {
        if let applicationType { return applicationType }
        guard grantType == .authorizationCode,
            let redirectURI = authorizationRedirectURI,
            redirectURI.scheme?.lowercased() == OAuthURLScheme.https,
            let host = redirectURI.host?.lowercased(),
            !OAuthLoopbackHost.isLoopback(host)
        else { return .native }
        return .web
    }

    /// Optional provider for externally acquired access tokens.
    public var accessTokenProvider: AccessTokenProvider?

    /// The assertion source of the ``GrantType/jwtBearer`` grant. Required for
    /// that grant, ignored by the others.
    public var assertionProvider: AssertionProvider?

    /// For the ``GrantType/jwtBearer`` grant, whether the authorization server
    /// named in the MCP server's metadata may receive the assertion.
    ///
    /// Off by default: the assertion goes only to
    /// ``EndpointOverrides/authorizationServer`` or
    /// ``EndpointOverrides/tokenEndpoint``, and the grant fails with
    /// ``OAuthAuthorizationError/authorizationServerNotConfigured`` without
    /// them. When on, the MCP server chooses where the assertion goes; an
    /// assertion whose `aud` is neither that server's issuer nor its token
    /// endpoint is not sent, and neither is one that is not a JWT with an
    /// `aud` claim.
    public var allowsDiscoveredAuthorizationServer: Bool

    /// Sender-constrained tokens (RFC 9449). `nil` uses Bearer tokens.
    /// Tokens from ``accessTokenProvider`` are always used as Bearer tokens.
    public var dpop: DPoP?

    /// Optional delegate for browser-based authorization code flows.
    public var authorizationDelegate: (any OAuthAuthorizationDelegate)?

    /// How long before token expiry ``OAuthAuthorizer`` proactively refreshes a token
    /// when ``OAuthAuthorizer/prepare(for:session:)`` is called.
    ///
    /// Negative values clamp to zero. Set to `.zero` to disable proactive refresh.
    /// Defaults to 60 seconds. A token
    /// issued with a shorter lifetime is refreshed halfway between its issue
    /// and the default 30-second expiry skew of ``OAuthAccessToken/isExpired(at:skew:)``,
    /// and one that lives no longer than that skew is not refreshed proactively. Each
    /// token is tried once: when the refresh fails, the next 401 recovers.
    /// Must be greater than 30 seconds to have any effect, since tokens within the
    /// default skew window are already treated as expired.
    public var proactiveRefreshWindow: Duration {
        didSet { proactiveRefreshWindow = max(.zero, proactiveRefreshWindow) }
    }

    /// Replaced by ``proactiveRefreshWindow``.
    @available(*, unavailable, message: "Use proactiveRefreshWindow, a Duration")
    public var proactiveRefreshWindowSeconds: TimeInterval { fatalError() }

    // MARK: - Grant Factories

    /// Creates a configuration for the authorization code grant with PKCE (RFC 6749 §4.1), where the user signs in through `delegate`.
    ///
    /// - Parameters:
    ///   - authentication: How the client authenticates to the token endpoint.
    ///   - redirectURI: Redirect URI registered for this client.
    ///   - delegate: Delegate that presents the authorization URL to the user and returns the callback URL.
    /// - Returns: An ``OAuthConfiguration`` configured for the authorization code grant.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#authorization-flow-steps
    public static func authorizationCode(
        authentication: TokenEndpointAuthentication,
        redirectURI: URL,
        delegate: any OAuthAuthorizationDelegate
    ) -> Self {
        OAuthConfiguration(
            grantType: .authorizationCode,
            authentication: authentication,
            authorizationRedirectURI: redirectURI,
            authorizationDelegate: delegate
        )
    }

    /// Creates a configuration for the client credentials grant (RFC 6749 §4.4), for a client acting on its own behalf.
    ///
    /// - Parameter authentication: How the client authenticates to the token endpoint.
    /// - Returns: An ``OAuthConfiguration`` configured for the client credentials grant.
    /// - SeeAlso: https://modelcontextprotocol.io/extensions/auth/oauth-client-credentials
    public static func clientCredentials(
        authentication: TokenEndpointAuthentication
    ) -> Self {
        OAuthConfiguration(
            grantType: .clientCredentials,
            authentication: authentication
        )
    }

    /// Creates a configuration for the JWT bearer grant (RFC 7523), presenting `assertionProvider`'s JWT at the token endpoint.
    ///
    /// - Parameters:
    ///   - assertionProvider: Returns a fresh JWT assertion for each token request.
    ///   - authentication: How the client authenticates to the token endpoint. Defaults to ``TokenEndpointAuthentication/unauthenticated`` (no client credentials sent and no dynamic registration).
    /// - Returns: An ``OAuthConfiguration`` configured for the JWT bearer grant.
    public static func jwtBearer(
        assertionProvider: @escaping AssertionProvider,
        authentication: TokenEndpointAuthentication = .unauthenticated
    ) -> Self {
        OAuthConfiguration(
            grantType: .jwtBearer,
            authentication: authentication,
            assertionProvider: assertionProvider
        )
    }

    init(
        grantType: GrantType,
        authentication: TokenEndpointAuthentication,
        authorizationLimits: AuthorizationLimits = .default,
        endpointOverrides: EndpointOverrides = .discovered,
        authorizationRedirectURI: URL? = nil,
        clientName: String = "mcp-swift-sdk",
        applicationType: ApplicationType? = nil,
        additionalTokenRequestParameters: [String: String] = [:],
        accessTokenProvider: AccessTokenProvider? = nil,
        assertionProvider: AssertionProvider? = nil,
        dpop: DPoP? = nil,
        authorizationDelegate: (any OAuthAuthorizationDelegate)? = nil,
        proactiveRefreshWindow: Duration = .seconds(60),
        allowsDiscoveredAuthorizationServer: Bool = false
    ) {
        self.grantType = grantType
        self.authentication = authentication
        self.authorizationLimits = authorizationLimits
        self.endpointOverrides = endpointOverrides
        self.allowLoopbackHTTPAuthorizationServerEndpoints = false
        self.authorizationRedirectURI = authorizationRedirectURI
        self.clientName = clientName
        self.applicationType = applicationType
        self.additionalTokenRequestParameters = additionalTokenRequestParameters
        self.accessTokenProvider = accessTokenProvider
        self.assertionProvider = assertionProvider
        self.dpop = dpop
        self.authorizationDelegate = authorizationDelegate
        self.proactiveRefreshWindow = max(.zero, proactiveRefreshWindow)
        self.allowsDiscoveredAuthorizationServer = allowsDiscoveredAuthorizationServer
    }

    /// Replaced by grant-specific factory methods.
    @available(
        *, unavailable,
        message:
            "Use OAuthConfiguration.authorizationCode(authentication:redirectURI:delegate:), .clientCredentials(authentication:) or .jwtBearer(assertionProvider:authentication:), then set the other properties"
    )
    public init(
        grantType: GrantType = .clientCredentials,
        authentication: TokenEndpointAuthentication,
        retryPolicy: AuthorizationLimits = .default,
        endpointOverrides: EndpointOverrides = .discovered,
        authorizationRedirectURI: URL? = nil,
        clientName: String = "mcp-swift-sdk",
        additionalTokenRequestParameters: [String: String] = [:],
        accessTokenProvider: AccessTokenProvider? = nil,
        authorizationDelegate: (any OAuthAuthorizationDelegate)? = nil,
        proactiveRefreshWindowSeconds: TimeInterval = 60
    ) { fatalError() }
}

/// Delegate that handles user-facing authorization steps for the authorization_code flow.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#authorization-flow-steps
public protocol OAuthAuthorizationDelegate: Sendable {
    /// Presents the authorization URL to the user and returns the redirect URL containing
    /// the authorization code.
    ///
    /// The method runs while the authorizer handles a challenge, and other
    /// challenges of the transport wait for it: it must not send requests
    /// through the transport it authorizes. When it throws (for example, the
    /// user cancelled), challenges that waited for it fail with the same error.
    ///
    /// - Parameters:
    ///   - url: The full authorization request URL to present to the user.
    ///   - redirectURI: The redirect URI the authorization server will redirect back to.
    /// - Returns: The callback redirect URL containing the authorization code and `state` query parameters.
    /// - Throws: An error if the user cancels authorization or the interactive flow fails.
    func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL
}

// MARK: - RFC 6749 Percent-Encoding

extension String {
    /// Percent-encodes the string per RFC 6749 §2.3.1 (application/x-www-form-urlencoded).
    ///
    /// Only unreserved characters (A-Z, a-z, 0-9, `-`, `.`, `_`, `~`) are left unencoded.
    func rfc6749PercentEncoded() -> String {
        // CharacterSet for RFC 3986 unreserved characters.
        var allowed = CharacterSet()
        allowed.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return addingPercentEncoding(withAllowedCharacters: allowed) ?? self
    }
}

// MARK: - JWT NumericDate

extension Date {
    /// Returns the JWT NumericDate of the date (RFC 7519 §2): whole seconds
    /// since 1970-01-01T00:00:00Z UTC, truncated toward zero.
    ///
    /// - Throws: `EncodingError.invalidValue` when the date is not finite or
    ///   the seconds are outside the range of `Int64`. Its value is the
    ///   date's `timeIntervalSince1970`, not the date: describing a NaN date
    ///   traps on Linux.
    func jwtNumericDate() throws -> Int64 {
        let seconds = timeIntervalSince1970
        guard let numericDate = Int64(exactly: seconds.rounded(.towardZero)) else {
            throw EncodingError.invalidValue(
                seconds,
                .init(
                    codingPath: [],
                    debugDescription: "\(seconds) seconds since 1970 is not an Int64 NumericDate (RFC 7519 §2)"))
        }
        return numericDate
    }
}

// MARK: - TokenEndpointAuthentication Descriptions & Reflection

extension OAuthConfiguration.TokenEndpointAuthentication: CustomStringConvertible, CustomDebugStringConvertible {
    /// A redacted summary naming the authentication method and client ID without exposing secrets.
    ///
    /// Client secrets (for `client_secret_basic` and `client_secret_post`) and internal signing
    /// closures are omitted. For Client ID Metadata Documents, user information, queries, and
    /// fragments are stripped from the URL.
    public var description: String {
        switch method {
        case .clientIDMetadataDocument(let url):
            return "TokenEndpointAuthentication(method: \(methodName), metadataURL: \(LogRedaction.url(url)))"
        default:
            return "TokenEndpointAuthentication(method: \(methodName), clientID: \(redactedClientID))"
        }
    }

    /// The same redacted summary as ``description``.
    public var debugDescription: String { description }

    fileprivate var redactedClientID: String {
        if case .clientIDMetadataDocument(let url) = method {
            return LogRedaction.url(url)
        }
        return LogRedaction.clientID(clientID)
    }
}

extension OAuthConfiguration.TokenEndpointAuthentication: CustomReflectable {
    /// A mirror with the same redactions as ``description``, for `dump(_:)` and debuggers.
    public var customMirror: Mirror {
        var children: [(label: String?, value: Any)] = [
            ("clientID", redactedClientID),
            ("method", methodName),
        ]
        if case .clientIDMetadataDocument(let url) = method {
            children.append(("metadataURL", LogRedaction.url(url)))
        }
        return Mirror(self, children: children, displayStyle: .struct)
    }
}

// MARK: - EndpointOverrides & OAuthConfiguration Descriptions & Reflection

extension OAuthConfiguration.EndpointOverrides: CustomStringConvertible, CustomDebugStringConvertible {
    /// A redacted summary of the configured endpoint overrides without URL credentials, queries, or fragments.
    public var description: String {
        "EndpointOverrides("
            + "protectedResourceMetadataURL: \(protectedResourceMetadataURL.map(LogRedaction.url) ?? "nil"), "
            + "authorizationServer: \(authorizationServer.map(LogRedaction.url) ?? "nil"), "
            + "tokenEndpoint: \(tokenEndpoint.map(LogRedaction.url) ?? "nil"), "
            + "resource: \(resource.map(LogRedaction.url) ?? "nil"))"
    }

    /// The same redacted summary as ``description``.
    public var debugDescription: String { description }
}

extension OAuthConfiguration.EndpointOverrides: CustomReflectable {
    /// A mirror with the same redactions as ``description``, for `dump(_:)` and debuggers.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "protectedResourceMetadataURL": protectedResourceMetadataURL.map(LogRedaction.url) as Any,
                "authorizationServer": authorizationServer.map(LogRedaction.url) as Any,
                "tokenEndpoint": tokenEndpoint.map(LogRedaction.url) as Any,
                "resource": resource.map(LogRedaction.url) as Any,
            ],
            displayStyle: .struct)
    }
}

extension OAuthConfiguration: CustomStringConvertible, CustomDebugStringConvertible {
    /// A redacted summary of the OAuth configuration that omits secret values.
    ///
    /// ``additionalTokenRequestParameters`` reports only sorted parameter names without their
    /// values, ``authentication`` and ``dpop`` use their redacted summaries, and all URLs omit
    /// user information, queries, and fragments.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``additionalTokenRequestParameters``.
    public var description: String {
        let paramKeys = LogRedaction.sortedHeaderNames(of: additionalTokenRequestParameters)
        let redirect = authorizationRedirectURI.map(LogRedaction.url) ?? "nil"
        let dpopSummary = dpop.map(\.description) ?? "nil"
        let appType = applicationType.map(\.rawValue) ?? "nil"
        return "OAuthConfiguration("
            + "grantType: \(grantType), "
            + "authentication: \(authentication), "
            + "endpointOverrides: \(endpointOverrides), "
            + "authorizationRedirectURI: \(redirect), "
            + "additionalTokenRequestParameterKeys: \(paramKeys), "
            + "clientName: \(LogRedaction.peerText(clientName)), "
            + "applicationType: \(appType), "
            + "allowsDiscoveredAuthorizationServer: \(allowsDiscoveredAuthorizationServer), "
            + "dpop: \(dpopSummary), "
            + "proactiveRefreshWindow: \(proactiveRefreshWindow))"
    }

    /// The same redacted summary as ``description``.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``additionalTokenRequestParameters``.
    public var debugDescription: String { description }
}

extension OAuthConfiguration: CustomReflectable {
    /// A mirror with the same redactions as ``description``, for `dump(_:)` and debuggers.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``additionalTokenRequestParameters``.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "grantType": grantType,
                "authentication": authentication,
                "authorizationLimits": authorizationLimits,
                "endpointOverrides": endpointOverrides,
                "authorizationRedirectURI": authorizationRedirectURI.map(LogRedaction.url) as Any,
                "additionalTokenRequestParameterKeys": LogRedaction.sortedHeaderNames(
                    of: additionalTokenRequestParameters),
                "clientName": LogRedaction.peerText(clientName),
                "applicationType": applicationType as Any,
                "hasAccessTokenProvider": accessTokenProvider != nil,
                "hasAssertionProvider": assertionProvider != nil,
                "allowsDiscoveredAuthorizationServer": allowsDiscoveredAuthorizationServer,
                "dpop": dpop as Any,
                "hasAuthorizationDelegate": authorizationDelegate != nil,
                "proactiveRefreshWindow": proactiveRefreshWindow,
            ],
            displayStyle: .struct)
    }
}
#endif
