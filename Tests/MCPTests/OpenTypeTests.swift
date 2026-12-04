import Foundation
import Testing

@testable import MCP

@Suite("Open types")
struct OpenTypeTests {
    @Test("Grant types carry their grant_type values")
    func grantTypes() {
        #expect(OAuthConfiguration.GrantType.authorizationCode.rawValue == "authorization_code")
        #expect(OAuthConfiguration.GrantType.clientCredentials.rawValue == "client_credentials")
        #expect(
            OAuthConfiguration.GrantType.jwtBearer.rawValue == "urn:ietf:params:oauth:grant-type:jwt-bearer")
        #expect(OAuthConfiguration.GrantType.jwtBearer != .clientCredentials)
    }

    @Test("Token endpoint authentication keeps its client ID and method")
    func tokenEndpointAuthentication() {
        typealias Authentication = OAuthConfiguration.TokenEndpointAuthentication
        let basic = Authentication.clientSecretBasic(clientID: "c", clientSecret: "s")
        #expect(basic.clientID == "c")
        #expect(basic.methodName == "client_secret_basic")
        #expect(basic == .clientSecretBasic(clientID: "c", clientSecret: "s"))
        #expect(basic != .clientSecretBasic(clientID: "c", clientSecret: "t"))
        #expect(basic != .clientSecretPost(clientID: "c", clientSecret: "s"))
        #expect(Authentication.publicClient(clientID: "c").methodName == "none")
        #expect(Authentication.publicClient(clientID: "c").clientID == "c")
        #expect(Authentication.dynamicRegistration.methodName == "none")
        #expect(Authentication.dynamicRegistration.clientID == "")
        let cimdURL = URL(string: "https://client.example.com/metadata.json")!
        let cimd = Authentication.clientIDMetadataDocument(cimdURL)
        #expect(cimd.methodName == "none")
        #expect(cimd.clientID == cimdURL.absoluteString)
        #expect(cimd == .clientIDMetadataDocument(cimdURL))
        #expect(cimd != .publicClient(clientID: cimdURL.absoluteString))
        let jwt = Authentication.privateKeyJWT(clientID: "c") { _ in "a" }
        #expect(jwt.methodName == "private_key_jwt")
        #expect(jwt == .privateKeyJWT(clientID: "c") { _ in "b" })
        #expect(jwt != .privateKeyJWT(clientID: "d") { _ in "a" })
    }

    @Test("Registration replaces the client ID and keeps the method")
    func registered() {
        typealias Authentication = OAuthConfiguration.TokenEndpointAuthentication
        let post = Authentication.clientSecretPost(clientID: "", clientSecret: "old")
        #expect(post.registered(clientID: "new", clientSecret: nil) == .clientSecretPost(clientID: "new", clientSecret: "old"))
        #expect(post.registered(clientID: "new", clientSecret: "s") == .clientSecretPost(clientID: "new", clientSecret: "s"))
        #expect(Authentication.dynamicRegistration.registered(clientID: "new", clientSecret: "s") == .publicClient(clientID: "new"))
        let cimd = Authentication.clientIDMetadataDocument(URL(string: "https://client.example.com/metadata.json")!)
        #expect(cimd.registered(clientID: "new", clientSecret: nil) == .publicClient(clientID: "new"))
    }

    @Test("OAuthAccessToken.TokenType compares and hashes case-insensitively and round-trips")
    func accessTokenType() throws {
        typealias TokenType = OAuthAccessToken.TokenType
        #expect(TokenType.bearer.rawValue == "Bearer")
        #expect(TokenType.dpop.rawValue == "DPoP")
        #expect(TokenType("bearer") == .bearer)
        #expect(TokenType("BEARER") == .bearer)
        #expect(TokenType("dpop") == .dpop)
        #expect(TokenType("DPOP") == .dpop)
        #expect(TokenType.bearer != .dpop)
        #expect(Set<TokenType>([.bearer, "bearer", "BEARER"]).count == 1)
        #expect(Set<TokenType>([.dpop, "dpop", "DPOP"]).count == 1)
        let custom = try JSONDecoder().decode(TokenType.self, from: Data(#""MAC""#.utf8))
        #expect(custom.rawValue == "MAC")
        #expect(custom == "mac")
        #expect(String(decoding: try JSONEncoder().encode(custom), as: UTF8.self) == #""MAC""#)
    }

    @Test("OAuthTokenExchange.TokenType exposes standard URIs and round-trips custom values")
    func tokenExchangeTokenType() throws {
        typealias TokenType = OAuthTokenExchange.TokenType
        #expect(TokenType.accessToken.rawValue == "urn:ietf:params:oauth:token-type:access_token")
        #expect(TokenType.refreshToken.rawValue == "urn:ietf:params:oauth:token-type:refresh_token")
        #expect(TokenType.idToken.rawValue == "urn:ietf:params:oauth:token-type:id_token")
        #expect(TokenType.jwt.rawValue == "urn:ietf:params:oauth:token-type:jwt")
        #expect(TokenType.saml2.rawValue == "urn:ietf:params:oauth:token-type:saml2")
        #expect(TokenType.idJAG.rawValue == "urn:ietf:params:oauth:token-type:id-jag")
        #expect(TokenType.idToken != .idJAG)
        let custom = try JSONDecoder().decode(TokenType.self, from: Data(#""urn:example:custom""#.utf8))
        #expect(custom == "urn:example:custom")
        #expect(String(decoding: try JSONEncoder().encode(custom), as: UTF8.self) == #""urn:example:custom""#)
    }

    @Test("Bearer validation results compare by outcome")
    func bearerResults() {
        #expect(BearerTokenValidator.Result.invalidToken() == .invalidToken(errorDescription: nil))
        #expect(BearerTokenValidator.Result.invalidToken() != .malformedRequest())
        #expect(
            BearerTokenValidator.Result.insufficientScope(requiredScopes: ["a"])
                != .insufficientScope(requiredScopes: ["b"]))
        #expect(BearerTokenValidator.Result.valid(BearerTokenInfo()) == .valid(BearerTokenInfo()))
    }

    @Test("A valid bearer result exposes its token info, other results none")
    func bearerTokenInfo() {
        let info = BearerTokenInfo(audience: ["https://api.example.com"], scopes: ["read"])
        #expect(BearerTokenValidator.Result.valid(info).tokenInfo == info)
        #expect(BearerTokenValidator.Result.invalidToken().tokenInfo == nil)
        #expect(BearerTokenValidator.Result.insufficientScope(requiredScopes: ["write"]).tokenInfo == nil)
        #expect(BearerTokenValidator.Result.malformedRequest().tokenInfo == nil)
    }

    @Test("A mode the SDK does not know round-trips")
    func unknownModes() throws {
        let toolChoice = try JSONDecoder().decode(
            CreateSamplingMessage.ToolChoice.self, from: Data(#"{"mode":"parallel"}"#.utf8))
        #expect(toolChoice.mode == CreateSamplingMessage.ToolChoice.Mode(rawValue: "parallel"))
        #expect(String(decoding: try JSONEncoder().encode(toolChoice), as: UTF8.self) == #"{"mode":"parallel"}"#)
        let mode = try JSONDecoder().decode(Elicitation.Mode.self, from: Data(#""voice""#.utf8))
        #expect(mode.rawValue == "voice")
        #expect(mode != .form && mode != .url)
        #expect(String(decoding: try JSONEncoder().encode(Elicitation.Mode.url), as: UTF8.self) == #""url""#)
    }
}
