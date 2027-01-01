#if HTTPClient
import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Outcome of an OAuth dynamic client registration attempt.
enum OAuthClientRegistrationOutcome: Sendable {
    /// Registration is not needed for the current configuration and server metadata.
    case notNeeded
    /// Dynamic client registration succeeded and produced updated authentication.
    case registered(
        response: OAuthClientRegistrationResponse,
        updatedAuthentication: OAuthConfiguration.TokenEndpointAuthentication
    )
    /// The server returned a 2xx response with a non-empty `client_id` (so a client record
    /// may have been created), but the client cannot use the returned authentication method
    /// or missing secret.
    case rejectedClient(OAuthAuthorizationError)
}

/// Internal protocol for OAuth dynamic client registration.
protocol OAuthClientRegistering: Sendable {
    func registerOutcome(
        configuration: OAuthConfiguration,
        asMetadata: OAuthAuthorizationServerMetadata,
        allowingLoopback: Bool,
        session: URLSession
    ) async throws -> OAuthClientRegistrationOutcome
}

/// Stateless OAuth dynamic client registration logic.
///
/// Handles Client ID Metadata Document (CIMD) detection and RFC 7591 dynamic registration.
/// State tracking (`clientRegistrationAttempted`, `clientSecretExpiresAt`) is the caller's responsibility.
struct OAuthClientRegistrar: Sendable {
    let urlValidator: OAuthURLPolicy

    init(urlValidator: OAuthURLPolicy) {
        self.urlValidator = urlValidator
    }

    /// Attempts to register the client, if applicable, and distinguishes post-creation 2xx
    /// rejections (non-empty `client_id`, where the server may have created a client record)
    /// from transient decode failures and empty `client_id` responses.
    ///
    /// Returns `.notNeeded` if registration is not needed:
    /// - Credentials are already configured (not `.publicClient` with an empty ID,
    ///   `.dynamicRegistration`, or `.clientIDMetadataDocument`)
    /// - The client ID is non-empty for `.publicClient`: a pre-registered public client
    /// - CIMD is in use and the server supports it
    ///
    /// Throws ``OAuthAuthorizationError/registrationInformationRequired`` when dynamic
    /// registration is needed and either the server has no registration endpoint (for
    /// `.dynamicRegistration` / empty `.publicClient`) or its non-empty
    /// `token_endpoint_auth_methods_supported` advertises no method eligible for the
    /// configured grant (including when `.clientIDMetadataDocument` falls back to DCR with a
    /// `registration_endpoint`).
    /// Throws ``OAuthAuthorizationError/clientIDMetadataDocumentNotSupported`` when
    /// `.clientIDMetadataDocument` is used on a server that supports neither CIMD nor dynamic
    /// registration.
    /// Throws ``OAuthAuthorizationError/privateIPAddressBlocked`` before a request when the
    /// registration endpoint is on a private address, or on a loopback host unless
    /// `allowingLoopback`.
    /// Throws ``OAuthAuthorizationError/registrationRequestFailed`` for a non-2xx or non-HTTP
    /// response, and ``OAuthAuthorizationError/registrationResponseInvalid`` for a 2xx
    /// response that is not a valid client information response (RFC 7591 §3.2.1) or has an
    /// empty `client_id`; returns `.rejectedClient` carrying
    /// ``OAuthAuthorizationError/registrationResponseInvalid`` when a 2xx response has a
    /// non-empty `client_id` but names an unsupported `token_endpoint_auth_method` or omits
    /// `client_secret` for a secret-based method.
    func registerOutcome(
        configuration: OAuthConfiguration,
        asMetadata: OAuthAuthorizationServerMetadata,
        allowingLoopback: Bool,
        session: URLSession
    ) async throws -> OAuthClientRegistrationOutcome {
        let clientID: String
        let isCIMD: Bool
        switch configuration.authentication.method {
        case .publicClient:
            clientID = configuration.authentication.clientID
            if !clientID.isEmpty {
                return .notNeeded
            }
            isCIMD = false
        case .dynamicRegistration:
            clientID = ""
            isCIMD = false
        case .clientIDMetadataDocument(let url):
            clientID = url.absoluteString
            isCIMD = true
        case .clientSecretBasic, .clientSecretPost, .privateKeyJWT, .unauthenticated:
            return .notNeeded
        }

        let hasClientIDMetadataDocument = isCIMD && isHTTPSURLWithPath(clientID)
        let supportsClientIDMetadataDocument = asMetadata.clientIDMetadataDocumentSupported == true

        if isCIMD, !hasClientIDMetadataDocument {
            throw OAuthAuthorizationError.makeInvalidClientIDMetadataURL(clientID)
        }

        if hasClientIDMetadataDocument, supportsClientIDMetadataDocument {
            return .notNeeded
        }

        guard let registrationEndpoint = asMetadata.registrationEndpoint else {
            if hasClientIDMetadataDocument && !supportsClientIDMetadataDocument {
                throw OAuthAuthorizationError.makeClientIDMetadataDocumentNotSupported(clientID: clientID)
            }
            // No client ID, and no way to get one: do not send an empty client_id.
            throw OAuthAuthorizationError.registrationInformationRequired
        }
        try urlValidator.validateAuthorizationServerAndHost(
            registrationEndpoint, context: "Client registration endpoint", allowingLoopback: allowingLoopback)

        // RFC 7591 §2: request a token endpoint auth method supported by the AS.
        // If the server explicitly lists supported methods and none are usable for DCR,
        // fail early rather than omitting `token_endpoint_auth_method` (which defaults to
        // `client_secret_basic` per RFC 7591 §2) and causing repeated 400s or orphaned clients.
        let requestedAuthMethod = Self.registrationAuthMethod(
            supportedMethods: asMetadata.tokenEndpointAuthMethodsSupported,
            grantType: configuration.grantType
        )
        if requestedAuthMethod == nil,
            let supportedMethods = asMetadata.tokenEndpointAuthMethodsSupported,
            !supportedMethods.isEmpty
        {
            let maxDisplayedMethods = 8
            let advertised = supportedMethods.prefix(maxDisplayedMethods)
                .map { MCPRequestHeaders.sanitized($0, limit: 64) }
                .joined(separator: ", ")
            let suffix = supportedMethods.count > maxDisplayedMethods ? ", ..." : ""
            throw OAuthAuthorizationError.makeRegistrationInformationRequired(
                "authorization server advertises no supported token_endpoint_auth_method for grant '\(configuration.grantType.rawValue)': [\(advertised)\(suffix)]"
            )
        }

        var request = URLRequest(url: registrationEndpoint)
        request.httpMethod = "POST"
        request.setValue(ContentType.json, forHTTPHeaderField: HTTPHeaderName.contentType)
        request.setValue(ContentType.json, forHTTPHeaderField: HTTPHeaderName.accept)

        let grantTypes: [String]
        let responseTypes: [String]
        if configuration.grantType == .authorizationCode {
            grantTypes = [OAuthGrantTypeValue.authorizationCode, OAuthGrantTypeValue.refreshToken]
            responseTypes = [OAuthParameterName.code]
        } else {
            // The authorizer does not register for the jwt-bearer grant.
            grantTypes = [configuration.grantType.rawValue]
            responseTypes = []
        }

        var registrationPayload: [String: Any] = [
            "client_name": configuration.clientName,
            "application_type": configuration.registrationApplicationType.rawValue,
            "grant_types": grantTypes,
        ]
        if let requestedAuthMethod {
            registrationPayload["token_endpoint_auth_method"] = requestedAuthMethod
        }
        if !responseTypes.isEmpty {
            registrationPayload["response_types"] = responseTypes
        }
        if configuration.grantType == .authorizationCode,
            let redirectURI = configuration.authorizationRedirectURI
        {
            registrationPayload["redirect_uris"] = [redirectURI.absoluteString]
        }

        let httpBody = try JSONSerialization.data(withJSONObject: registrationPayload)

        request.httpBody = httpBody

        let (data, response) = try await session.oauthData(
            for: request, redirects: .none, validator: urlValidator)
        // RFC 7591 §3.2.2: an error response carries an OAuth `error` code.
        guard let httpResponse = response as? HTTPURLResponse,
            (200..<300).contains(httpResponse.statusCode)
        else {
            let oauthError =
                (try? JSONDecoder().decode(OAuthTokenErrorResponse.self, from: data))?.error
            throw OAuthAuthorizationError.makeRegistrationRequestFailed(
                statusCode: (response as? HTTPURLResponse)?.statusCode,
                oauthError: oauthError
            )
        }

        let registration: OAuthClientRegistrationResponse
        do {
            registration = try JSONDecoder().decode(OAuthClientRegistrationResponse.self, from: data)
        } catch {
            throw OAuthAuthorizationError.registrationResponseInvalid
        }

        guard !registration.clientID.isEmpty else {
            throw OAuthAuthorizationError.makeRegistrationResponseInvalid("empty client_id")
        }

        do {
            let updatedAuth = try OAuthClientRegistrar.updatedAuthentication(
                from: registration,
                current: configuration.authentication,
                requestedAuthMethod: requestedAuthMethod
            )
            return .registered(response: registration, updatedAuthentication: updatedAuth)
        } catch let error as OAuthAuthorizationError where error.code == .registrationResponseInvalid {
            return .rejectedClient(error)
        }
    }

    /// Selects the `token_endpoint_auth_method` to send in a dynamic client registration request
    /// (RFC 7591 §2) based on the authorization server's `token_endpoint_auth_methods_supported`
    /// and the configured OAuth grant type.
    ///
    /// For `.clientCredentials` (RFC 6749 §4.4.2), prefers confidential client methods:
    /// `"client_secret_basic"` when metadata is omitted (RFC 8414 §2 default) or advertised,
    /// then `"client_secret_post"`, and never `"none"`.
    /// For `.authorizationCode` and other grants, sends `"none"` explicitly when the server omits
    /// `token_endpoint_auth_methods_supported` (because omitting `token_endpoint_auth_method` in
    /// the registration request defaults to `"client_secret_basic"` per RFC 7591 §2, whereas PKCE
    /// public clients prefer `"none"`), or when `"none"` is advertised; otherwise falls back to
    /// `"client_secret_basic"` then `"client_secret_post"`. Returns `nil` when `supportedMethods`
    /// is present and contains none of the eligible methods; callers fail early with
    /// ``OAuthAuthorizationError/registrationInformationRequired`` when `supportedMethods` is
    /// non-empty, and omit the field only when `supportedMethods` is empty.
    static func registrationAuthMethod(
        supportedMethods: [String]?,
        grantType: OAuthConfiguration.GrantType
    ) -> String? {
        if grantType == .clientCredentials {
            guard let supportedMethods else {
                // RFC 8414 §2 default; RFC 6749 §4.4.2 requires confidential client auth.
                return OAuthTokenEndpointAuthMethod.clientSecretBasic
            }
            if supportedMethods.contains(OAuthTokenEndpointAuthMethod.clientSecretBasic) {
                return OAuthTokenEndpointAuthMethod.clientSecretBasic
            }
            if supportedMethods.contains(OAuthTokenEndpointAuthMethod.clientSecretPost) {
                return OAuthTokenEndpointAuthMethod.clientSecretPost
            }
            return nil
        }

        guard let supportedMethods else {
            // Send "none" explicitly: per RFC 7591 §2, omitting the field defaults to
            // "client_secret_basic", whereas public authorization_code clients prefer "none".
            return OAuthTokenEndpointAuthMethod.none
        }
        if supportedMethods.contains(OAuthTokenEndpointAuthMethod.none) {
            return OAuthTokenEndpointAuthMethod.none
        }
        if supportedMethods.contains(OAuthTokenEndpointAuthMethod.clientSecretBasic) {
            return OAuthTokenEndpointAuthMethod.clientSecretBasic
        }
        if supportedMethods.contains(OAuthTokenEndpointAuthMethod.clientSecretPost) {
            return OAuthTokenEndpointAuthMethod.clientSecretPost
        }
        return nil
    }

    /// Derives the updated token endpoint authentication from a registration response
    /// (RFC 7591 §2, §3.2.1).
    ///
    /// Throws ``OAuthAuthorizationError/registrationResponseInvalid`` when `client_id`
    /// is empty, or (for dynamically registered clients) when a secret-based authentication
    /// method is returned without a non-empty `client_secret` or `token_endpoint_auth_method`
    /// is unsupported. Pre-configured secret, JWT, and unauthenticated modes preserve their
    /// configured method.
    static func updatedAuthentication(
        from registration: OAuthClientRegistrationResponse,
        current: OAuthConfiguration.TokenEndpointAuthentication,
        requestedAuthMethod: String? = nil
    ) throws -> OAuthConfiguration.TokenEndpointAuthentication {
        try current.registered(
            clientID: registration.clientID,
            clientSecret: registration.clientSecret,
            tokenEndpointAuthMethod: registration.tokenEndpointAuthMethod,
            requestedAuthMethod: requestedAuthMethod
        )
    }

    // MARK: - CIMD Helpers

    private func isHTTPSURLWithPath(_ value: String) -> Bool {
        guard let url = URL(string: value),
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else {
            return false
        }
        return components.scheme?.lowercased() == OAuthURLScheme.https
            && !components.path.isEmpty
            && components.path != "/"
    }
}

extension OAuthClientRegistrar: OAuthClientRegistering {}
#endif
