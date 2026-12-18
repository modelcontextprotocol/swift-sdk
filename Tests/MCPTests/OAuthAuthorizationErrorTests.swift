import Foundation
import Testing

@testable import MCP

@Suite("OAuthAuthorizationError")
struct OAuthAuthorizationErrorTests {
    private func throwing(_ error: OAuthAuthorizationError) throws {
        throw error
    }

    @Test("A static member catches every error with its code")
    func catchByCode() {
        do {
            try throwing(
                OAuthAuthorizationError(code: .tokenRequestFailed, statusCode: 400, oauthError: "invalid_grant"))
            Issue.record("Expected an error")
        } catch OAuthAuthorizationError.dpopRequired {
            Issue.record("Matched another code")
        } catch OAuthAuthorizationError.tokenRequestFailed {
        } catch {
            Issue.record("Unexpected error \(error)")
        }
    }

    @Test("A switch matches by code")
    func switchByCode() {
        let error = OAuthAuthorizationError.makePrivateIPAddressBlocked(
            context: "Token endpoint", url: "https://10.0.0.1")
        switch error {
        case .privateIPAddressBlocked: break
        default: Issue.record("Expected privateIPAddressBlocked")
        }
        switch error.code {
        case .privateIPAddressBlocked: break
        default: Issue.record("Expected privateIPAddressBlocked")
        }
    }

    @Test("Equality compares every property")
    func equality() {
        let failed = OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 400, oauthError: nil)
        #expect(failed == .makeTokenRequestFailed(statusCode: 400, oauthError: nil))
        #expect(failed != .makeTokenRequestFailed(statusCode: 401, oauthError: nil))
        #expect(failed != .tokenRequestFailed)
        #expect(OAuthAuthorizationError.dpopRequired == .dpopRequired)
    }

    @Test("catch matches an error built with a status while equality distinguishes statuses")
    func catchByCodeAndDistinguishStatuses() {
        let unauthorized = OAuthAuthorizationError(code: .tokenRequestFailed, statusCode: 401)
        let badRequest = OAuthAuthorizationError(code: .tokenRequestFailed, statusCode: 400)
        #expect(unauthorized != badRequest)

        var matched = false
        do {
            try throwing(unauthorized)
        } catch OAuthAuthorizationError.tokenRequestFailed {
            matched = true
        } catch {
            Issue.record("Unexpected error \(error)")
        }
        #expect(matched)
    }

    @Test("The factories keep their details")
    func details() {
        let mismatch = OAuthAuthorizationError.makeIssuedTokenTypeMismatch(expected: "a", actual: nil)
        #expect(mismatch.code == .issuedTokenTypeMismatch)
        #expect(mismatch.expected == ["a"])
        #expect(mismatch.actual == [])
        #expect(mismatch.errorDescription == "Token exchange issued no token type, expected a")
        let failed = OAuthAuthorizationError.makeTokenRequestFailed(statusCode: 400, oauthError: "invalid_grant")
        #expect(failed.statusCode == 400)
        #expect(failed.oauthError == "invalid_grant")
        #expect(failed.errorDescription == "Token request failed with status 400 (oauth_error: invalid_grant)")
        let statusless = OAuthAuthorizationError.makeTokenRequestFailed(statusCode: nil, oauthError: nil)
        #expect(statusless.code == .tokenRequestFailed)
        #expect(statusless.statusCode == nil)
        #expect(statusless.errorDescription == "Token request failed with status unknown")
        let blocked = OAuthAuthorizationError.makeInsecureEndpoint(context: "Token endpoint", url: "http://a")
        #expect(blocked.errorDescription == "Token endpoint must use https or loopback http: http://a")
    }

    @Test("The registration and authorization endpoint errors have their own descriptions")
    func registrationAndAuthorizationEndpointDescriptions() {
        let refused = OAuthAuthorizationError.makeRegistrationRequestFailed(
            statusCode: 400, oauthError: "invalid_redirect_uri")
        #expect(refused.errorDescription == "Client registration failed with status 400 (oauth_error: invalid_redirect_uri)")
        let notHTTP = OAuthAuthorizationError.makeRegistrationRequestFailed(statusCode: nil, oauthError: nil)
        #expect(notHTTP.errorDescription == "Client registration failed with status unknown")
        #expect(
            OAuthAuthorizationError.registrationResponseInvalid.errorDescription
                == "Client registration response is invalid")
        let invalidRegistration = OAuthAuthorizationError.makeRegistrationResponseInvalid(
            "unsupported token_endpoint_auth_method 'tls_client_auth'")
        #expect(invalidRegistration.code == .registrationResponseInvalid)
        #expect(invalidRegistration.detail == "unsupported token_endpoint_auth_method 'tls_client_auth'")
        #expect(
            invalidRegistration.errorDescription
                == "Client registration response is invalid: unsupported token_endpoint_auth_method 'tls_client_auth'")
        #expect(OAuthAuthorizationError.registrationResponseInvalid ~= invalidRegistration)
        #expect(OAuthAuthorizationError.registrationResponseInvalid != invalidRegistration)
        let emptyDetail = OAuthAuthorizationError(code: .registrationResponseInvalid, detail: "")
        #expect(OAuthAuthorizationError.registrationResponseInvalid ~= emptyDetail)
        #expect(OAuthAuthorizationError.registrationResponseInvalid != emptyDetail)
        #expect(emptyDetail.errorDescription == "Client registration response is invalid")
        #expect(
            OAuthAuthorizationError.registrationInformationRequired.errorDescription
                == "No supported client registration mechanism was available; provide pre-registered client credentials")
        let unsupportedAuthMethods = OAuthAuthorizationError.makeRegistrationInformationRequired(
            "authorization server advertises no supported token_endpoint_auth_method for grant 'authorization_code': [private_key_jwt]")
        #expect(OAuthAuthorizationError.registrationInformationRequired ~= unsupportedAuthMethods)
        #expect(OAuthAuthorizationError.registrationInformationRequired != unsupportedAuthMethods)
        #expect(unsupportedAuthMethods.errorDescription?.contains("private_key_jwt") == true)
        let emptyRegInfoDetail = OAuthAuthorizationError(code: .registrationInformationRequired, detail: "")
        #expect(OAuthAuthorizationError.registrationInformationRequired ~= emptyRegInfoDetail)
        #expect(
            emptyRegInfoDetail.errorDescription
                == "No supported client registration mechanism was available; provide pre-registered client credentials")
        #expect(
            OAuthAuthorizationError.authorizationEndpointMissing.errorDescription
                == "Authorization server metadata is missing authorization_endpoint")
        let invalid = OAuthAuthorizationError.makeAuthorizationEndpointInvalid(url: "https://as.example/authorize")
        #expect(invalid.url == "https://as.example/authorize")
        #expect(
            invalid.errorDescription
                == "Authorization endpoint cannot be made into an authorization request URL: https://as.example/authorize")
    }

    @Test("A code the SDK does not know has a description")
    func unknownCode() {
        let error = OAuthAuthorizationError(code: .init(rawValue: "deviceCodeExpired"))
        #expect(error.errorDescription == "OAuth authorization failed: deviceCodeExpired")
        switch error.code {
        case .tokenRequestFailed: Issue.record("Matched a known code")
        default: break
        }
    }

    @Test("Renamed error codes have matching raw values")
    func renamedErrorCodesAndRawValues() {
        #expect(
            OAuthAuthorizationError.Code.protectedResourceMetadataDiscoveryFailed.rawValue
                == "protectedResourceMetadataDiscoveryFailed")
        #expect(
            OAuthAuthorizationError.Code.clientIDMetadataDocumentNotSupported.rawValue
                == "clientIDMetadataDocumentNotSupported")
        #expect(OAuthAuthorizationError.Code.insecureEndpoint.rawValue == "insecureEndpoint")

        #expect(
            OAuthAuthorizationError.protectedResourceMetadataDiscoveryFailed.code
                == .protectedResourceMetadataDiscoveryFailed)
        #expect(
            OAuthAuthorizationError.makeClientIDMetadataDocumentNotSupported(
                clientID: "https://client.example/meta.json"
            ).code == .clientIDMetadataDocumentNotSupported)
        #expect(
            OAuthAuthorizationError.makeInsecureEndpoint(context: "test", url: "http://example.com").code
                == .insecureEndpoint)
    }

    @Test("Pattern matching catches insecureEndpoint by code")
    func catchInsecureEndpointByCode() {
        var matched = false
        do {
            throw OAuthAuthorizationError.makeInsecureEndpoint(context: "test", url: "http://example.com")
        } catch OAuthAuthorizationError.insecureEndpoint {
            matched = true
        } catch {
            Issue.record("Unexpected error \(error)")
        }
        #expect(matched)
    }

    @Test("OAuthAuthorizationError supports metadataUnavailable pattern matching, Code Codable, and CustomStringConvertible")
    func metadataUnavailableAndCodeCodable() throws {
        let error = OAuthAuthorizationError.makeMetadataUnavailable(
            url: URL(string: "https://user:pass@auth.example.com/.well-known/oauth?secret=1")!,
            reason: "HTTP 503")
        #expect(error.code == .metadataUnavailable)
        #expect(error.code.rawValue == "metadataUnavailable")
        #expect(error.url == "https://auth.example.com/.well-known/oauth")
        #expect(error.detail == "HTTP 503")
        #expect(error.description == "Authorization metadata at https://auth.example.com/.well-known/oauth is unavailable: HTTP 503")
        #expect(error.localizedDescription == error.description)

        // Match via OAuthAuthorizationError.~=
        #expect(OAuthAuthorizationError.metadataUnavailable ~= error)
        #expect(!(OAuthAuthorizationError.dpopRequired ~= error))
        var matchedByCode = false
        do {
            try throwing(error)
        } catch OAuthAuthorizationError.metadataUnavailable {
            matchedByCode = true
        } catch {
            Issue.record("Unexpected error \(error)")
        }
        #expect(matchedByCode)

        // Codable wire format is a single JSON string.
        let encoded = try JSONEncoder().encode(OAuthAuthorizationError.Code.metadataUnavailable)
        #expect(String(data: encoded, encoding: .utf8) == #""metadataUnavailable""#)
        let decoded = try JSONDecoder().decode(OAuthAuthorizationError.Code.self, from: encoded)
        #expect(decoded == .metadataUnavailable)
    }
}
