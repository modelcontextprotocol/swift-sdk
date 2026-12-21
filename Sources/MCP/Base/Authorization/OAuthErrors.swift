import Foundation

/// Errors thrown during OAuth 2.1 authorization by ``OAuthAuthorizer``.
///
/// These errors surface when the authorizer is unable to complete the authorization flow,
/// either due to discovery failures, token exchange problems, security policy violations,
/// or authorization code flow issues.
///
/// ``code`` says what failed; the other properties carry the details that code has. New codes
/// can appear in a minor release, so a `switch` needs a `default`. A static member such as
/// ``dpopRequired`` or ``tokenRequestFailed`` matches every error with its code.
/// ``HTTPClientTransport`` throws it wrapped in ``MCPError/transportError(_:)``:
///
/// ```swift
/// do {
///     try await client.connect(transport: transport)
/// } catch MCPError.transportError(let error as OAuthAuthorizationError) {
///     switch error {
///     case .dpopRequired: break  // set OAuthConfiguration.dpop
///     case .tokenRequestFailed: print(error.statusCode ?? 0, error.oauthError ?? "")
///     case .privateIPAddressBlocked: break  // any blocked URL
///     default: print(error.localizedDescription)
///     }
/// }
/// ```
///
/// Authorization, token, and registration error responses carry the OAuth `error` code in
/// ``oauthError`` (RFC 6749 §4.1.2.1, §5.2; RFC 7591 §3.2.2).
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#error-handling
/// - SeeAlso: [RFC 6749 §4.1.2.1](https://www.rfc-editor.org/rfc/rfc6749.html#section-4.1.2.1)
/// - SeeAlso: [RFC 6749 §5.2](https://www.rfc-editor.org/rfc/rfc6749.html#section-5.2)
public struct OAuthAuthorizationError: LocalizedError, CustomStringConvertible, Hashable, Sendable {
    /// What failed.
    ///
    /// Open to new codes in minor releases; a `switch` needs a `default`.
    public struct Code: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible,
        ExpressibleByStringLiteral
    {
        /// The error code identifier.
        public let rawValue: String

        /// Creates an error code from its raw string identifier.
        ///
        /// - Parameter rawValue: The string identifier for the error code.
        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        /// Creates an error code from a string literal.
        ///
        /// - Parameter value: The string identifier for the error code.
        public init(stringLiteral value: String) {
            self.rawValue = value
        }

        /// The error code identifier.
        public var description: String { rawValue }

        /// No authorization server URL could be found in the Protected Resource Metadata.
        public static let missingAuthorizationServer = Code(rawValue: "missingAuthorizationServer")
        /// All Protected Resource Metadata discovery candidates returned errors or invalid documents.
        public static let protectedResourceMetadataDiscoveryFailed = Code(
            rawValue: "protectedResourceMetadataDiscoveryFailed")
        /// All Authorization Server Metadata discovery candidates (RFC 8414 / OIDC) returned errors.
        public static let authorizationServerMetadataDiscoveryFailed = Code(
            rawValue: "authorizationServerMetadataDiscoveryFailed")
        /// The authorization server metadata does not include a `token_endpoint`.
        public static let tokenEndpointMissing = Code(rawValue: "tokenEndpointMissing")
        /// The authorization server metadata does not include an `authorization_endpoint`,
        /// which the authorization code grant needs (RFC 8414 §2).
        public static let authorizationEndpointMissing = Code(rawValue: "authorizationEndpointMissing")
        /// The `authorization_endpoint` of the authorization server metadata can't be made into
        /// an authorization request URL: ``url``, without user information, query or fragment.
        public static let authorizationEndpointInvalid = Code(rawValue: "authorizationEndpointInvalid")
        /// The token endpoint returned a non-2xx HTTP response, or a response that is not
        /// HTTP: ``statusCode`` (`nil` without an HTTP response), ``oauthError``.
        public static let tokenRequestFailed = Code(rawValue: "tokenRequestFailed")
        /// The token response is not a token response (RFC 6749 §5.1), has an empty
        /// `access_token`, or has a token type other than `Bearer` (or `DPoP`, when the request
        /// carried a proof).
        public static let tokenResponseInvalid = Code(rawValue: "tokenResponseInvalid")
        /// A URL that must be a valid resource identifier (RFC 8707) failed validation: ``detail``.
        public static let invalidResourceURI = Code(rawValue: "invalidResourceURI")
        /// The client ID looks like a URL but is not an HTTPS URL with a path, as Client ID
        /// Metadata Documents require: ``clientID``.
        public static let invalidClientIDMetadataURL = Code(rawValue: "invalidClientIDMetadataURL")
        /// The `resource` of the Protected Resource Metadata is not the requested endpoint, or
        /// a request went to a URL outside the resource: ``expected``, ``actual``, and a
        /// ``detail`` when ``HTTPClientTransport`` was redirected to another origin.
        public static let protectedResourceMismatch = Code(rawValue: "protectedResourceMismatch")
        /// The authorization server does not support dynamic registration (or advertises a
        /// non-empty `token_endpoint_auth_methods_supported` list with no method eligible for
        /// dynamic registration under the configured grant, including on CIMD fallback) and no
        /// pre-registered credentials were supplied: optional ``detail``.
        public static let registrationInformationRequired = Code(rawValue: "registrationInformationRequired")
        /// The client registration endpoint returned a non-2xx HTTP response (RFC 7591 §3.2.2),
        /// or a response that is not HTTP: ``statusCode`` (`nil` without an HTTP response),
        /// ``oauthError``.
        public static let registrationRequestFailed = Code(rawValue: "registrationRequestFailed")
        /// The client registration endpoint answered with a 2xx response that is not a valid
        /// client information response (RFC 7591 §3.2.1), has an empty `client_id`, names an
        /// unsupported `token_endpoint_auth_method`, or omits `client_secret` for a secret-based
        /// authentication method: optional ``detail``.
        public static let registrationResponseInvalid = Code(rawValue: "registrationResponseInvalid")
        /// The authorization server supports neither Client ID Metadata Documents nor dynamic
        /// registration: ``clientID``.
        public static let clientIDMetadataDocumentNotSupported = Code(
            rawValue: "clientIDMetadataDocumentNotSupported")
        /// A URL resolves to a private or reserved IP address, or names a
        /// loopback host while the server that named it is not on one,
        /// blocked against SSRF: ``context``, ``url``.
        public static let privateIPAddressBlocked = Code(rawValue: "privateIPAddressBlocked")
        /// An endpoint is neither HTTPS nor loopback HTTP: ``context``, ``url``.
        public static let insecureEndpoint = Code(rawValue: "insecureEndpoint")
        /// An authorization server endpoint is not HTTPS: ``context``, ``url``.
        public static let insecureAuthorizationServerEndpoint = Code(
            rawValue: "insecureAuthorizationServerEndpoint")
        /// The redirect URI is neither HTTPS nor loopback HTTP, or has a fragment: ``url``.
        public static let invalidRedirectURI = Code(rawValue: "invalidRedirectURI")
        /// The authorization endpoint returned an HTTP error or an OAuth error redirect
        /// (RFC 6749 §4.1.2.1): ``statusCode`` (`nil` for a redirect error), ``oauthError``,
        /// and optional ``detail`` for `error_description`.
        public static let authorizationRequestFailed = Code(rawValue: "authorizationRequestFailed")
        /// The authorization response has no `Location` redirect header.
        public static let authorizationResponseMissingRedirectLocation = Code(
            rawValue: "authorizationResponseMissingRedirectLocation")
        /// The redirect URI of the authorization response is not the one requested:
        /// ``expected``, ``actual``.
        public static let authorizationResponseRedirectMismatch = Code(
            rawValue: "authorizationResponseRedirectMismatch")
        /// The authorization response has no `state` parameter.
        public static let authorizationResponseMissingState = Code(rawValue: "authorizationResponseMissingState")
        /// The `state` of the authorization response is not the one sent, which may indicate a
        /// CSRF attack. Raw `state` values are omitted from the error to avoid logging CSRF tokens.
        public static let authorizationResponseStateMismatch = Code(rawValue: "authorizationResponseStateMismatch")
        /// The authorization response has no `code` parameter.
        public static let authorizationResponseMissingCode = Code(rawValue: "authorizationResponseMissingCode")
        /// The authorization server metadata has no `code_challenge_methods_supported`, which
        /// PKCE (RFC 7636) requires.
        public static let pkceCodeChallengeMethodsMissing = Code(rawValue: "pkceCodeChallengeMethodsMissing")
        /// The authorization server does not advertise `S256`; plain PKCE is not accepted:
        /// ``actual`` lists the advertised methods.
        public static let pkceS256NotSupported = Code(rawValue: "pkceS256NotSupported")
        /// The `issuer` of the Authorization Server Metadata is not the URL it was resolved
        /// from (RFC 8414 §3): ``expected``, ``actual``.
        public static let authorizationServerIssuerMismatch = Code(rawValue: "authorizationServerIssuerMismatch")
        /// The `iss` parameter of the authorization response is not the issuer of the
        /// authorization server (RFC 9207, SEP-2468): ``expected``, ``actual``.
        public static let authorizationResponseIssuerMismatch = Code(
            rawValue: "authorizationResponseIssuerMismatch")
        /// The authorization server advertised `iss` in authorization responses, but the
        /// response has none (RFC 9207).
        public static let authorizationResponseMissingIssuer = Code(rawValue: "authorizationResponseMissingIssuer")
        /// The configuration uses ``OAuthConfiguration/GrantType/jwtBearer`` without an
        /// ``OAuthConfiguration/assertionProvider``.
        public static let assertionProviderMissing = Code(rawValue: "assertionProviderMissing")
        /// A token exchange (RFC 8693) issued another token type than the one requested:
        /// ``expected``, ``actual`` (empty when the response has no `issued_token_type`).
        public static let issuedTokenTypeMismatch = Code(rawValue: "issuedTokenTypeMismatch")
        /// The ``OAuthConfiguration/GrantType/jwtBearer`` grant has no configured
        /// authorization server or token endpoint, and
        /// ``OAuthConfiguration/allowsDiscoveredAuthorizationServer`` is off, so the assertion
        /// is not sent to a server the MCP server chose.
        public static let authorizationServerNotConfigured = Code(rawValue: "authorizationServerNotConfigured")
        /// The assertion of a ``OAuthConfiguration/GrantType/jwtBearer`` request is for
        /// another audience than the authorization server, or is not a JWT with an `aud`
        /// claim: ``expected`` (its issuer and token endpoint), ``actual`` (the `aud` claim;
        /// empty when it has none).
        public static let assertionAudienceMismatch = Code(rawValue: "assertionAudienceMismatch")
        /// The protected resource requires DPoP-bound tokens
        /// (`dpop_bound_access_tokens_required`), and ``OAuthConfiguration/dpop`` is not set
        /// or the authorization server issued a Bearer token.
        public static let dpopRequired = Code(rawValue: "dpopRequired")
        /// The authorization server does not accept ES256 DPoP proofs: ``actual`` lists its
        /// `dpop_signing_alg_values_supported`.
        public static let dpopAlgorithmUnsupported = Code(rawValue: "dpopAlgorithmUnsupported")
        /// Metadata could not be fetched from a candidate URL (a network error, an HTTP status
        /// other than 404 or 410, or a body that is not valid metadata): ``url`` (redacted),
        /// ``detail``. Unlike ``protectedResourceMetadataDiscoveryFailed`` and
        /// ``authorizationServerMetadataDiscoveryFailed``, this says nothing about whether the
        /// server publishes metadata, so the SDK does not fall back to default endpoints.
        public static let metadataUnavailable = Code(rawValue: "metadataUnavailable")
    }

    /// What failed.
    public let code: Code

    /// The HTTP status code of the response that failed, for ``Code/tokenRequestFailed``,
    /// ``Code/registrationRequestFailed`` and ``Code/authorizationRequestFailed``; `nil` when
    /// the response was not an HTTP error response (for example, an OAuth error redirect).
    public let statusCode: Int?

    /// The `error` field of the OAuth error response, for ``Code/authorizationRequestFailed``,
    /// ``Code/tokenRequestFailed``, and ``Code/registrationRequestFailed``.
    public let oauthError: String?

    /// Which URL or endpoint failed, for example `"Token endpoint"`.
    public let context: String?

    /// The URL that failed.
    public let url: String?

    /// The client ID that failed.
    public let clientID: String?

    /// Why the value or request failed, for ``Code/invalidResourceURI``,
    /// ``Code/metadataUnavailable``, and optionally ``Code/authorizationRequestFailed``,
    /// ``Code/protectedResourceMismatch``, ``Code/registrationInformationRequired``,
    /// and ``Code/registrationResponseInvalid``.
    public let detail: String?

    /// What the SDK required: one value for most codes, several for
    /// ``Code/assertionAudienceMismatch``.
    public let expected: [String]

    /// What it found instead, or the values the server advertised.
    public let actual: [String]

    /// Creates an authorization error, for example in a custom ``OAuthMetadataDiscovering`` or in tests.
    ///
    /// - Parameters:
    ///   - code: The ``Code`` identifying what failed.
    ///   - statusCode: The HTTP status code of the failed response, if applicable.
    ///   - oauthError: The OAuth `error` field returned by the server, if any.
    ///   - context: A short label identifying which URL or endpoint failed (for example, `"Token endpoint"`).
    ///   - url: The redacted URL that failed validation or the request, if any.
    ///   - clientID: The client identifier involved in the failure, if any.
    ///   - detail: Additional diagnostic detail explaining why a value failed, if any.
    ///   - expected: The expected value or values required by the SDK.
    ///   - actual: The actual value or values observed or advertised by the server.
    public init(
        code: Code,
        statusCode: Int? = nil,
        oauthError: String? = nil,
        context: String? = nil,
        url: String? = nil,
        clientID: String? = nil,
        detail: String? = nil,
        expected: [String] = [],
        actual: [String] = []
    ) {
        self.code = code
        self.statusCode = statusCode
        self.oauthError = oauthError
        self.context = context
        self.url = url
        self.clientID = clientID
        self.detail = detail
        self.expected = expected
        self.actual = actual
    }

    /// Returns whether `error` is an `OAuthAuthorizationError` with the code of `pattern`, so that
    /// `catch OAuthAuthorizationError.dpopRequired` and `case .dpopRequired:` match by code.
    ///
    /// Only the code is compared; inspect ``statusCode``, ``oauthError``, or the other
    /// properties in a `where` clause or inside the `catch` body to filter by detail.
    ///
    /// - Parameters:
    ///   - pattern: The error value whose ``code`` is matched against.
    ///   - error: The thrown error to test.
    /// - Returns: `true` if `error` is an ``OAuthAuthorizationError`` with the same ``code`` as `pattern`.
    public static func ~= (pattern: OAuthAuthorizationError, error: any Error) -> Bool {
        (error as? OAuthAuthorizationError)?.code == pattern.code
    }

    /// Returns whether `error` has the same ``code`` as `pattern`.
    ///
    /// Only the code is compared.
    ///
    /// - Parameters:
    ///   - pattern: The error value whose ``code`` is matched against.
    ///   - error: The error to test.
    /// - Returns: `true` if `error.code == pattern.code`.
    public static func ~= (pattern: OAuthAuthorizationError, error: OAuthAuthorizationError) -> Bool {
        error.code == pattern.code
    }

    /// A human-readable description of the authorization failure.
    public var description: String {
        errorDescription ?? "OAuth authorization failed: \(code)"
    }

    /// A localized human-readable description of the authorization failure.
    public var errorDescription: String? {
        let expected = redactedExpected.joined(separator: ", ")
        let actual = redactedActual.joined(separator: ", ")
        let context = context.map { LogRedaction.displayText($0, limit: 128) } ?? "URL"
        let url = redactedURL ?? ""
        let clientID = redactedClientID ?? ""
        let oauthError = oauthError.map { LogRedaction.displayText($0, limit: 128) }
        let detail = detail.map { LogRedaction.displayText($0, limit: 512) }
        switch code {
        case .missingAuthorizationServer:
            return "No authorization server was found in protected resource metadata"
        case .protectedResourceMetadataDiscoveryFailed:
            return "Failed to discover protected resource metadata"
        case .authorizationServerMetadataDiscoveryFailed:
            return "Failed to discover authorization server metadata"
        case .tokenEndpointMissing:
            return "Authorization server metadata is missing token_endpoint"
        case .authorizationEndpointMissing:
            return "Authorization server metadata is missing authorization_endpoint"
        case .authorizationEndpointInvalid:
            return "Authorization endpoint cannot be made into an authorization request URL: \(url)"
        case .tokenRequestFailed:
            let status = statusCode.map(String.init) ?? "unknown"
            if let oauthError, !oauthError.isEmpty {
                return "Token request failed with status \(status) (oauth_error: \(oauthError))"
            }
            return "Token request failed with status \(status)"
        case .tokenResponseInvalid:
            return "Token response is invalid"
        case .invalidResourceURI:
            return "Invalid resource URI: \(detail ?? "")"
        case .invalidClientIDMetadataURL:
            return "Client ID metadata document URL must use https and include a path: \(clientID)"
        case .protectedResourceMismatch:
            let mismatch = "Protected resource metadata resource mismatch. Expected \(expected), got \(actual)"
            return detail.map { "\(mismatch). \($0)" } ?? mismatch
        case .registrationInformationRequired:
            if let detail, !detail.isEmpty {
                return
                    "No supported client registration mechanism was available (\(detail)); provide pre-registered client credentials"
            }
            return
                "No supported client registration mechanism was available; provide pre-registered client credentials"
        case .registrationRequestFailed:
            let status = statusCode.map(String.init) ?? "unknown"
            if let oauthError, !oauthError.isEmpty {
                return "Client registration failed with status \(status) (oauth_error: \(oauthError))"
            }
            return "Client registration failed with status \(status)"
        case .registrationResponseInvalid:
            if let detail, !detail.isEmpty {
                return "Client registration response is invalid: \(detail)"
            }
            return "Client registration response is invalid"
        case .clientIDMetadataDocumentNotSupported:
            return
                "Authorization server does not support Client ID Metadata Documents; configure pre-registered credentials or ensure the server advertises client_id_metadata_document_supported: \(clientID)"
        case .privateIPAddressBlocked:
            return
                "\(context) resolves to a private or reserved IP address which is blocked for SSRF protection: \(url)"
        case .insecureEndpoint:
            return "\(context) must use https or loopback http: \(url)"
        case .insecureAuthorizationServerEndpoint:
            return "\(context) must use https: \(url)"
        case .invalidRedirectURI:
            return "Redirect URI must use https or loopback http and must not include fragments: \(url)"
        case .authorizationRequestFailed:
            let safeOAuthError = oauthError.flatMap {
                $0.isEmpty ? nil : MCPRequestHeaders.sanitized($0, limit: Self.maxOAuthErrorLength)
            }
            let safeDetail = detail.flatMap {
                $0.isEmpty ? nil : MCPRequestHeaders.sanitized($0, limit: Self.maxDetailLength)
            }
            var message: String
            if let statusCode {
                message = "Authorization request failed with status \(statusCode)"
                if let safeOAuthError {
                    message += " (oauth_error: \(safeOAuthError))"
                }
            } else if let safeOAuthError {
                message = "Authorization request failed (oauth_error: \(safeOAuthError))"
            } else {
                message = "Authorization request failed with status unknown"
            }
            if let safeDetail {
                message += ": \(safeDetail)"
            }
            return message
        case .authorizationResponseMissingRedirectLocation:
            return "Authorization response is missing redirect location"
        case .authorizationResponseRedirectMismatch:
            return "Authorization response redirect URI mismatch. Expected \(expected), got \(actual)"
        case .authorizationResponseMissingState:
            return "Authorization response is missing state"
        case .authorizationResponseStateMismatch:
            return "Authorization response state mismatch"
        case .authorizationResponseMissingCode:
            return "Authorization response is missing the authorization code"
        case .pkceCodeChallengeMethodsMissing:
            return "Authorization server metadata must include code_challenge_methods_supported for PKCE"
        case .pkceS256NotSupported:
            return "Authorization server metadata must support PKCE S256 (advertised: \(actual))"
        case .authorizationServerIssuerMismatch:
            return "Authorization server issuer mismatch. Expected \(expected), got \(actual)"
        case .authorizationResponseIssuerMismatch:
            return "Authorization response issuer mismatch. Expected \(expected), got \(actual)"
        case .authorizationResponseMissingIssuer:
            return "Authorization response is missing the iss parameter the server advertised"
        case .assertionProviderMissing:
            return "The jwt-bearer grant requires an assertion provider"
        case .issuedTokenTypeMismatch:
            return "Token exchange issued \(actual.isEmpty ? "no token type" : actual), expected \(expected)"
        case .authorizationServerNotConfigured:
            return
                "The jwt-bearer grant needs endpointOverrides.authorizationServer or tokenEndpoint, or allowsDiscoveredAuthorizationServer"
        case .assertionAudienceMismatch:
            return "The assertion audience \(actual) is none of \(expected)"
        case .dpopRequired:
            return
                "The protected resource requires DPoP-bound tokens; set OAuthConfiguration.dpop and use an authorization server that issues them"
        case .dpopAlgorithmUnsupported:
            return "The authorization server does not accept ES256 DPoP proofs (supported: \(actual))"
        case .metadataUnavailable:
            let base =
                url.isEmpty
                ? "Authorization metadata is unavailable"
                : "Authorization metadata at \(url) is unavailable"
            if let detail, !detail.isEmpty {
                return "\(base): \(detail)"
            }
            return base
        default:
            return "OAuth authorization failed: \(code)"
        }
    }
}

// MARK: - The errors the SDK throws

/// One static member per code. A pattern matches by code alone:
/// `catch OAuthAuthorizationError.tokenRequestFailed` catches every failed token request,
/// whatever its status. `==` compares every property.
extension OAuthAuthorizationError {
    /// See ``Code/missingAuthorizationServer``.
    public static let missingAuthorizationServer = Self(code: .missingAuthorizationServer)
    /// See ``Code/protectedResourceMetadataDiscoveryFailed``.
    public static let protectedResourceMetadataDiscoveryFailed = Self(
        code: .protectedResourceMetadataDiscoveryFailed)
    /// See ``Code/authorizationServerMetadataDiscoveryFailed``.
    public static let authorizationServerMetadataDiscoveryFailed = Self(
        code: .authorizationServerMetadataDiscoveryFailed)
    /// See ``Code/tokenEndpointMissing``.
    public static let tokenEndpointMissing = Self(code: .tokenEndpointMissing)
    /// See ``Code/authorizationEndpointMissing``.
    public static let authorizationEndpointMissing = Self(code: .authorizationEndpointMissing)
    /// See ``Code/tokenResponseInvalid``.
    public static let tokenResponseInvalid = Self(code: .tokenResponseInvalid)
    /// See ``Code/authorizationResponseMissingRedirectLocation``.
    public static let authorizationResponseMissingRedirectLocation = Self(
        code: .authorizationResponseMissingRedirectLocation)
    /// See ``Code/authorizationResponseMissingState``.
    public static let authorizationResponseMissingState = Self(code: .authorizationResponseMissingState)
    /// See ``Code/authorizationResponseMissingCode``.
    public static let authorizationResponseMissingCode = Self(code: .authorizationResponseMissingCode)
    /// See ``Code/pkceCodeChallengeMethodsMissing``.
    public static let pkceCodeChallengeMethodsMissing = Self(code: .pkceCodeChallengeMethodsMissing)
    /// See ``Code/authorizationResponseMissingIssuer``.
    public static let authorizationResponseMissingIssuer = Self(code: .authorizationResponseMissingIssuer)
    /// See ``Code/assertionProviderMissing``.
    public static let assertionProviderMissing = Self(code: .assertionProviderMissing)
    /// See ``Code/authorizationServerNotConfigured``.
    public static let authorizationServerNotConfigured = Self(code: .authorizationServerNotConfigured)
    /// See ``Code/dpopRequired``.
    public static let dpopRequired = Self(code: .dpopRequired)

    /// Every error with code ``Code/tokenRequestFailed``, for `catch` and `case` patterns.
    public static let tokenRequestFailed = Self(code: .tokenRequestFailed)
    /// Every error with code ``Code/registrationInformationRequired``, for `catch` and `case` patterns.
    public static let registrationInformationRequired = Self(code: .registrationInformationRequired)
    /// Every error with code ``Code/registrationRequestFailed``, for `catch` and `case` patterns.
    public static let registrationRequestFailed = Self(code: .registrationRequestFailed)
    /// Every error with code ``Code/registrationResponseInvalid``, for `catch` and `case` patterns.
    public static let registrationResponseInvalid = Self(code: .registrationResponseInvalid)
    /// Every error with code ``Code/authorizationEndpointInvalid``, for `catch` and `case` patterns.
    public static let authorizationEndpointInvalid = Self(code: .authorizationEndpointInvalid)
    /// Every error with code ``Code/invalidResourceURI``, for `catch` and `case` patterns.
    public static let invalidResourceURI = Self(code: .invalidResourceURI)
    /// Every error with code ``Code/invalidClientIDMetadataURL``, for `catch` and `case` patterns.
    public static let invalidClientIDMetadataURL = Self(code: .invalidClientIDMetadataURL)
    /// Every error with code ``Code/protectedResourceMismatch``, for `catch` and `case` patterns.
    public static let protectedResourceMismatch = Self(code: .protectedResourceMismatch)
    /// Every error with code ``Code/clientIDMetadataDocumentNotSupported``, for `catch` and `case` patterns.
    public static let clientIDMetadataDocumentNotSupported = Self(code: .clientIDMetadataDocumentNotSupported)
    /// Every error with code ``Code/privateIPAddressBlocked``, for `catch` and `case` patterns.
    public static let privateIPAddressBlocked = Self(code: .privateIPAddressBlocked)
    /// Every error with code ``Code/insecureEndpoint``, for `catch` and `case` patterns.
    public static let insecureEndpoint = Self(code: .insecureEndpoint)
    /// Every error with code ``Code/insecureAuthorizationServerEndpoint``, for `catch` and `case` patterns.
    public static let insecureAuthorizationServerEndpoint = Self(code: .insecureAuthorizationServerEndpoint)
    /// Every error with code ``Code/invalidRedirectURI``, for `catch` and `case` patterns.
    public static let invalidRedirectURI = Self(code: .invalidRedirectURI)
    /// Every error with code ``Code/authorizationRequestFailed``, for `catch` and `case` patterns.
    public static let authorizationRequestFailed = Self(code: .authorizationRequestFailed)
    /// Every error with code ``Code/authorizationResponseRedirectMismatch``, for `catch` and `case` patterns.
    public static let authorizationResponseRedirectMismatch = Self(code: .authorizationResponseRedirectMismatch)
    /// Every error with code ``Code/authorizationResponseStateMismatch``, for `catch` and `case` patterns.
    public static let authorizationResponseStateMismatch = Self(code: .authorizationResponseStateMismatch)
    /// Every error with code ``Code/pkceS256NotSupported``, for `catch` and `case` patterns.
    public static let pkceS256NotSupported = Self(code: .pkceS256NotSupported)
    /// Every error with code ``Code/authorizationServerIssuerMismatch``, for `catch` and `case` patterns.
    public static let authorizationServerIssuerMismatch = Self(code: .authorizationServerIssuerMismatch)
    /// Every error with code ``Code/authorizationResponseIssuerMismatch``, for `catch` and `case` patterns.
    public static let authorizationResponseIssuerMismatch = Self(code: .authorizationResponseIssuerMismatch)
    /// Every error with code ``Code/issuedTokenTypeMismatch``, for `catch` and `case` patterns.
    public static let issuedTokenTypeMismatch = Self(code: .issuedTokenTypeMismatch)
    /// Every error with code ``Code/assertionAudienceMismatch``, for `catch` and `case` patterns.
    public static let assertionAudienceMismatch = Self(code: .assertionAudienceMismatch)
    /// Every error with code ``Code/dpopAlgorithmUnsupported``, for `catch` and `case` patterns.
    public static let dpopAlgorithmUnsupported = Self(code: .dpopAlgorithmUnsupported)
    /// Every error with code ``Code/metadataUnavailable``, for `catch` and `case` patterns.
    public static let metadataUnavailable = Self(code: .metadataUnavailable)

    /// Renamed to ``protectedResourceMetadataDiscoveryFailed``.
    @available(*, unavailable, renamed: "protectedResourceMetadataDiscoveryFailed")
    public static var metadataDiscoveryFailed: Self { fatalError() }

    /// Renamed to ``clientIDMetadataDocumentNotSupported``.
    @available(*, unavailable, renamed: "clientIDMetadataDocumentNotSupported")
    public static var cimdNotSupported: Self { fatalError() }

    /// Renamed to ``insecureEndpoint``.
    @available(*, unavailable, renamed: "insecureEndpoint")
    public static var insecureOAuthEndpoint: Self { fatalError() }

    /// Removed in 1.0: PKCE S256 is always available.
    @available(*, unavailable, message: "Never thrown: PKCE S256 is always available")
    public static var pkceS256Unavailable: Self { fatalError() }

    /// Removed in 1.0: create the error with ``init(code:statusCode:oauthError:context:url:clientID:detail:expected:actual:)``.
    @available(
        *, unavailable,
        message:
            "Use OAuthAuthorizationError(code: .tokenRequestFailed, statusCode:oauthError:); to match, catch .tokenRequestFailed and read statusCode or oauthError"
    )
    public static func tokenRequestFailed(statusCode: Int, oauthError: String?) -> Self { fatalError() }

    /// Removed in 1.0: create the error with ``init(code:statusCode:oauthError:context:url:clientID:detail:expected:actual:)``.
    @available(
        *, unavailable,
        message:
            "Use OAuthAuthorizationError(code: .invalidResourceURI, detail:); to match, catch .invalidResourceURI and read detail"
    )
    public static func invalidResourceURI(_ detail: String) -> Self { fatalError() }

    /// Removed in 1.0: create the error with ``init(code:statusCode:oauthError:context:url:clientID:detail:expected:actual:)``.
    @available(
        *, unavailable,
        message:
            "Use OAuthAuthorizationError(code: .invalidClientIDMetadataURL, clientID:); to match, catch .invalidClientIDMetadataURL and read clientID"
    )
    public static func invalidClientIDMetadataURL(_ clientID: String) -> Self { fatalError() }

    /// Removed in 1.0: create the error with ``init(code:statusCode:oauthError:context:url:clientID:detail:expected:actual:)``.
    @available(
        *, unavailable,
        message:
            "Use OAuthAuthorizationError(code: .protectedResourceMismatch, expected:actual:); to match, catch .protectedResourceMismatch and read expected or actual"
    )
    public static func protectedResourceMismatch(expected: String, actual: String) -> Self { fatalError() }

    /// Removed in 1.0: create the error with ``init(code:statusCode:oauthError:context:url:clientID:detail:expected:actual:)``.
    @available(
        *, unavailable,
        message:
            "Use OAuthAuthorizationError(code: .clientIDMetadataDocumentNotSupported, clientID:); to match, catch .clientIDMetadataDocumentNotSupported and read clientID"
    )
    public static func cimdNotSupported(clientID: String) -> Self { fatalError() }

    /// Removed in 1.0: create the error with ``init(code:statusCode:oauthError:context:url:clientID:detail:expected:actual:)``.
    @available(
        *, unavailable,
        message:
            "Use OAuthAuthorizationError(code: .privateIPAddressBlocked, context:url:); to match, catch .privateIPAddressBlocked and read context or url"
    )
    public static func privateIPAddressBlocked(context: String, url: String) -> Self { fatalError() }

    /// Removed in 1.0: create the error with ``init(code:statusCode:oauthError:context:url:clientID:detail:expected:actual:)``.
    @available(
        *, unavailable,
        message:
            "Use OAuthAuthorizationError(code: .insecureEndpoint, context:url:); to match, catch .insecureEndpoint and read context or url"
    )
    public static func insecureOAuthEndpoint(context: String, url: String) -> Self { fatalError() }

    /// Removed in 1.0: create the error with ``init(code:statusCode:oauthError:context:url:clientID:detail:expected:actual:)``.
    @available(
        *, unavailable,
        message:
            "Use OAuthAuthorizationError(code: .insecureAuthorizationServerEndpoint, context:url:); to match, catch .insecureAuthorizationServerEndpoint and read context or url"
    )
    public static func insecureAuthorizationServerEndpoint(context: String, url: String) -> Self { fatalError() }

    /// Removed in 1.0: create the error with ``init(code:statusCode:oauthError:context:url:clientID:detail:expected:actual:)``.
    @available(
        *, unavailable,
        message:
            "Use OAuthAuthorizationError(code: .invalidRedirectURI, url:); to match, catch .invalidRedirectURI and read url"
    )
    public static func invalidRedirectURI(_ url: String) -> Self { fatalError() }

    /// Removed in 1.0: create the error with ``init(code:statusCode:oauthError:context:url:clientID:detail:expected:actual:)``.
    @available(
        *, unavailable,
        message:
            "Use OAuthAuthorizationError(code: .authorizationRequestFailed, statusCode:oauthError:detail:); to match, catch .authorizationRequestFailed and read statusCode, oauthError, or detail"
    )
    public static func authorizationRequestFailed(statusCode: Int) -> Self { fatalError() }

    /// Removed in 1.0: create the error with ``init(code:statusCode:oauthError:context:url:clientID:detail:expected:actual:)``.
    @available(
        *, unavailable,
        message:
            "Use OAuthAuthorizationError(code: .authorizationResponseRedirectMismatch, expected:actual:); to match, catch .authorizationResponseRedirectMismatch and read expected or actual"
    )
    public static func authorizationResponseRedirectMismatch(expected: String, actual: String) -> Self { fatalError() }

    /// Removed in 1.0: create the error with ``init(code:statusCode:oauthError:context:url:clientID:detail:expected:actual:)``.
    @available(
        *, unavailable,
        message:
            "Use OAuthAuthorizationError(code: .authorizationResponseStateMismatch); to match, catch .authorizationResponseStateMismatch"
    )
    public static func authorizationResponseStateMismatch(expected: String, actual: String) -> Self { fatalError() }

    /// Removed in 1.0: create the error with ``init(code:statusCode:oauthError:context:url:clientID:detail:expected:actual:)``.
    @available(
        *, unavailable,
        message:
            "Use OAuthAuthorizationError(code: .pkceS256NotSupported, expected: [\"S256\"], actual:); to match, catch .pkceS256NotSupported and read actual"
    )
    public static func pkceS256NotSupported(advertisedMethods: [String]) -> Self { fatalError() }

    /// Removed in 1.0: create the error with ``init(code:statusCode:oauthError:context:url:clientID:detail:expected:actual:)``.
    @available(
        *, unavailable,
        message:
            "Use OAuthAuthorizationError(code: .authorizationServerIssuerMismatch, expected:actual:); to match, catch .authorizationServerIssuerMismatch and read expected or actual"
    )
    public static func authorizationServerIssuerMismatch(expected: String, actual: String) -> Self { fatalError() }
}

// MARK: - Internal factories

extension OAuthAuthorizationError {
    static let maxOAuthErrorLength = 128
    static let maxDetailLength = 256

    static func makeTokenRequestFailed(statusCode: Int?, oauthError: String?) -> Self {
        Self(code: .tokenRequestFailed, statusCode: statusCode, oauthError: oauthError)
    }

    static func makeRegistrationRequestFailed(statusCode: Int?, oauthError: String?) -> Self {
        Self(code: .registrationRequestFailed, statusCode: statusCode, oauthError: oauthError)
    }

    static func makeRegistrationInformationRequired(_ detail: String) -> Self {
        Self(code: .registrationInformationRequired, detail: detail)
    }

    static func makeRegistrationResponseInvalid(_ detail: String) -> Self {
        Self(code: .registrationResponseInvalid, detail: detail)
    }

    static func makeAuthorizationEndpointInvalid(url: String) -> Self {
        Self(code: .authorizationEndpointInvalid, url: url)
    }

    static func makeInvalidResourceURI(_ detail: String) -> Self {
        Self(code: .invalidResourceURI, detail: detail)
    }

    static func makeInvalidClientIDMetadataURL(_ clientID: String) -> Self {
        Self(code: .invalidClientIDMetadataURL, clientID: clientID)
    }

    static func makeProtectedResourceMismatch(expected: String, actual: String) -> Self {
        Self(code: .protectedResourceMismatch, expected: [expected], actual: [actual])
    }

    static func makeClientIDMetadataDocumentNotSupported(clientID: String) -> Self {
        Self(code: .clientIDMetadataDocumentNotSupported, clientID: clientID)
    }

    static func makePrivateIPAddressBlocked(context: String, url: String) -> Self {
        Self(code: .privateIPAddressBlocked, context: context, url: url)
    }

    static func makeInsecureEndpoint(context: String, url: String) -> Self {
        Self(code: .insecureEndpoint, context: context, url: url)
    }

    static func makeInsecureAuthorizationServerEndpoint(context: String, url: String) -> Self {
        Self(code: .insecureAuthorizationServerEndpoint, context: context, url: url)
    }

    static func makeInvalidRedirectURI(_ url: String) -> Self {
        Self(code: .invalidRedirectURI, url: url)
    }

    static func makeAuthorizationRequestFailed(statusCode: Int) -> Self {
        Self(code: .authorizationRequestFailed, statusCode: statusCode)
    }

    static func makeAuthorizationErrorRedirect(oauthError: String, detail: String?) -> Self {
        Self(code: .authorizationRequestFailed, oauthError: oauthError, detail: detail)
    }

    static func makeAuthorizationResponseRedirectMismatch(expected: String, actual: String) -> Self {
        Self(code: .authorizationResponseRedirectMismatch, expected: [expected], actual: [actual])
    }

    static func makeAuthorizationResponseStateMismatch() -> Self {
        Self(code: .authorizationResponseStateMismatch)
    }

    static func makePKCES256NotSupported(advertisedMethods: [String]) -> Self {
        Self(code: .pkceS256NotSupported, expected: ["S256"], actual: advertisedMethods)
    }

    static func makeAuthorizationServerIssuerMismatch(expected: String, actual: String) -> Self {
        Self(code: .authorizationServerIssuerMismatch, expected: [expected], actual: [actual])
    }

    static func makeAuthorizationResponseIssuerMismatch(expected: String, actual: [String]) -> Self {
        Self(code: .authorizationResponseIssuerMismatch, expected: [expected], actual: actual)
    }

    static func makeIssuedTokenTypeMismatch(expected: String, actual: String?) -> Self {
        Self(code: .issuedTokenTypeMismatch, expected: [expected], actual: actual.map { [$0] } ?? [])
    }

    static func makeAssertionAudienceMismatch(expected: [String], actual: [String]) -> Self {
        Self(code: .assertionAudienceMismatch, expected: expected, actual: actual)
    }

    static func makeDPoPAlgorithmUnsupported(supported: [String]) -> Self {
        Self(code: .dpopAlgorithmUnsupported, expected: ["ES256"], actual: supported)
    }

    static func makeMetadataUnavailable(url: URL, reason: String) -> Self {
        Self(code: .metadataUnavailable, url: OAuthURLPolicy.redacted(url), detail: reason)
    }
}

// MARK: - Descriptions & Reflection

extension OAuthAuthorizationError: CustomDebugStringConvertible {
    /// A redacted structured summary of the authorization error.
    ///
    /// URLs omit user information, queries, and fragments, and
    /// ``Code/authorizationResponseStateMismatch`` omits ``expected`` and ``actual``.
    public var debugDescription: String {
        var parts = ["code: \(code.rawValue)"]
        if let statusCode {
            parts.append("statusCode: \(statusCode)")
        }
        if let sanitizedOAuthError, !sanitizedOAuthError.isEmpty {
            parts.append("oauthError: \(sanitizedOAuthError)")
        }
        if let sanitizedContext, !sanitizedContext.isEmpty {
            parts.append("context: \(sanitizedContext)")
        }
        if let redactedURL, !redactedURL.isEmpty {
            parts.append("url: \(redactedURL)")
        }
        if let redactedClientID, !redactedClientID.isEmpty {
            parts.append("clientID: \(redactedClientID)")
        }
        if let sanitizedDetail, !sanitizedDetail.isEmpty {
            parts.append("detail: \(sanitizedDetail)")
        }
        if code != .authorizationResponseStateMismatch {
            if !redactedExpected.isEmpty {
                parts.append("expected: \(redactedExpected)")
            }
            if !redactedActual.isEmpty {
                parts.append("actual: \(redactedActual)")
            }
        }
        return "OAuthAuthorizationError(\(parts.joined(separator: ", ")))"
    }

    var sanitizedOAuthError: String? {
        oauthError.map { LogRedaction.peerText($0, limit: 128) }
    }

    var sanitizedContext: String? {
        context.map { LogRedaction.peerText($0, limit: 128) }
    }

    var sanitizedDetail: String? {
        detail.map { LogRedaction.peerText($0, limit: 512) }
    }

    var redactedURL: String? {
        url.map(LogRedaction.urlString)
    }

    var redactedClientID: String? {
        clientID.map { raw in
            switch code {
            case .invalidClientIDMetadataURL, .clientIDMetadataDocumentNotSupported:
                return LogRedaction.urlString(raw)
            default:
                return LogRedaction.clientID(raw)
            }
        }
    }

    private var usesURLMismatchValues: Bool {
        switch code {
        case .protectedResourceMismatch,
            .authorizationResponseRedirectMismatch,
            .authorizationServerIssuerMismatch,
            .authorizationResponseIssuerMismatch:
            return true
        default:
            return false
        }
    }

    var redactedExpected: [String] {
        expected.map(usesURLMismatchValues ? LogRedaction.urlString : LogRedaction.urlIfPresent)
    }

    var redactedActual: [String] {
        actual.map(usesURLMismatchValues ? LogRedaction.urlString : LogRedaction.urlIfPresent)
    }
}

extension OAuthAuthorizationError: CustomReflectable {
    /// A mirror with the same redactions as ``debugDescription``, for `dump(_:)` and debuggers.
    public var customMirror: Mirror {
        var children: [(label: String?, value: Any)] = [
            ("code", code),
            ("statusCode", statusCode as Any),
            ("oauthError", sanitizedOAuthError as Any),
            ("context", sanitizedContext as Any),
            ("url", redactedURL as Any),
            ("clientID", redactedClientID as Any),
            ("detail", sanitizedDetail as Any),
        ]
        if code != .authorizationResponseStateMismatch {
            children.append(("expected", redactedExpected))
            children.append(("actual", redactedActual))
        }
        return Mirror(self, children: children, displayStyle: .struct)
    }
}
