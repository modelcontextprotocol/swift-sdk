import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Internal protocol for OAuth dynamic client registration.
protocol OAuthClientRegistering: Sendable {
    func register(
        configuration: OAuthConfiguration,
        asMetadata: OAuthAuthorizationServerMetadata,
        allowingLoopback: Bool,
        session: URLSession
    ) async throws -> (
        response: OAuthClientRegistrationResponse,
        updatedAuthentication: OAuthConfiguration.TokenEndpointAuthentication
    )?
}

/// Stateless OAuth dynamic client registration logic.
///
/// Handles Client ID Metadata Document (CIMD) detection and RFC 7591 dynamic registration.
/// State tracking (`clientRegistrationAttempted`, `clientSecretExpiresAt`) is the caller's responsibility.
struct OAuthClientRegistrar: Sendable {
    let urlValidator: OAuthURLValidator

    init(urlValidator: OAuthURLValidator) {
        self.urlValidator = urlValidator
    }

    /// Attempts to register the client, if applicable.
    ///
    /// Returns `nil` if registration is not needed:
    /// - Credentials are already configured (not `.none`)
    /// - The client ID is not empty and not a URL: a pre-registered public client
    /// - CIMD is in use and the server supports it
    /// - No registration endpoint is available and the client ID is a non-CIMD URL on a server without CIMD
    ///
    /// Throws ``OAuthAuthorizationError/registrationInformationRequired`` when
    /// the client ID is empty and the server has no registration endpoint.
    /// Throws ``OAuthAuthorizationError/privateIPAddressBlocked(context:url:)``
    /// before a request when the registration endpoint is on a private
    /// address, or on a loopback host unless `allowingLoopback`.
    /// Throws ``OAuthAuthorizationError/registrationRequestFailed(statusCode:oauthError:)``
    /// for a non-2xx or non-HTTP response, and
    /// ``OAuthAuthorizationError/registrationResponseInvalid`` for a 2xx response that is
    /// not a client information response.
    func register(
        configuration: OAuthConfiguration,
        asMetadata: OAuthAuthorizationServerMetadata,
        allowingLoopback: Bool,
        session: URLSession
    ) async throws -> (
        response: OAuthClientRegistrationResponse,
        updatedAuthentication: OAuthConfiguration.TokenEndpointAuthentication
    )? {
        let clientID: String
        let isCIMD: Bool
        switch configuration.authentication.method {
        case .publicClient:
            clientID = configuration.authentication.clientID
            isCIMD = false
        case .dynamicRegistration:
            clientID = ""
            isCIMD = false
        case .clientIDMetadataDocument(let url):
            clientID = url.absoluteString
            isCIMD = true
        case .clientSecretBasic, .clientSecretPost, .privateKeyJWT:
            return nil
        }

        let hasClientIDMetadataDocument = isHTTPSURLWithPath(clientID)
        let supportsClientIDMetadataDocument = asMetadata.clientIDMetadataDocumentSupported == true

        if supportsClientIDMetadataDocument,
            isCIMD || clientIDLooksLikeURL(clientID),
            !hasClientIDMetadataDocument
        {
            throw OAuthAuthorizationError.invalidClientIDMetadataURL(clientID)
        }

        if hasClientIDMetadataDocument, supportsClientIDMetadataDocument {
            return nil
        }

        // A plain client ID was issued by the authorization server in advance.
        if !isCIMD, !clientID.isEmpty, !clientIDLooksLikeURL(clientID) {
            return nil
        }

        guard let registrationEndpoint = asMetadata.registrationEndpoint else {
            if hasClientIDMetadataDocument && !supportsClientIDMetadataDocument {
                throw OAuthAuthorizationError.clientIDMetadataDocumentNotSupported(clientID: clientID)
            }
            // No client ID, and no way to get one: do not send an empty client_id.
            if clientID.isEmpty {
                throw OAuthAuthorizationError.registrationInformationRequired
            }
            return nil
        }
        try urlValidator.validateAuthorizationServerAndHost(
            registrationEndpoint, context: "Client registration endpoint", allowingLoopback: allowingLoopback)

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
            "token_endpoint_auth_method": configuration.authentication.methodName,
        ]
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
            throw OAuthAuthorizationError.registrationRequestFailed(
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

        let updatedAuth = OAuthClientRegistrar.updatedAuthentication(
            from: registration, current: configuration.authentication)
        return (response: registration, updatedAuthentication: updatedAuth)
    }

    /// Derives the updated token endpoint authentication from a registration response.
    ///
    /// Updates the client ID (and secret, if issued) while preserving the authentication method.
    static func updatedAuthentication(
        from registration: OAuthClientRegistrationResponse,
        current: OAuthConfiguration.TokenEndpointAuthentication
    ) -> OAuthConfiguration.TokenEndpointAuthentication {
        current.registered(clientID: registration.clientID, clientSecret: registration.clientSecret)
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

    private func clientIDLooksLikeURL(_ value: String) -> Bool {
        guard let url = URL(string: value),
            let scheme = url.scheme,
            !scheme.isEmpty
        else {
            return false
        }
        return true
    }
}

extension OAuthClientRegistrar: OAuthClientRegistering {}
