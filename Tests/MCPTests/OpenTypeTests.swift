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
        // Equality and hashing must agree on default-ignorable code points (no ICU collation divergence).
        let softHyphen: TokenType = "Bea\u{00AD}rer"
        let zeroWidth: TokenType = "Bea\u{200B}rer"
        #expect(softHyphen != .bearer)
        #expect(zeroWidth != .bearer)
        #expect(Set<TokenType>([.bearer, softHyphen, zeroWidth]).count == 3)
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

    private func expectOpenStringWire<T: RawRepresentable & Codable & Equatable>(
        _ type: T.Type,
        known: [(T, String)],
        custom: String
    ) throws where T.RawValue == String {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for (value, raw) in known {
            let golden = #""\#(raw)""#
            #expect(String(decoding: try encoder.encode(value), as: UTF8.self) == golden)
            #expect(try decoder.decode(T.self, from: Data(golden.utf8)) == value)
        }

        let customGolden = #""\#(custom)""#
        let decodedCustom = try decoder.decode(T.self, from: Data(customGolden.utf8))
        #expect(decodedCustom.rawValue == custom)
        #expect(decodedCustom == T(rawValue: custom))
        #expect(String(decoding: try encoder.encode(decodedCustom), as: UTF8.self) == customGolden)

        for badJSON in ["42", "true", "{}", "[]"] {
            do {
                _ = try decoder.decode(T.self, from: Data(badJSON.utf8))
                Issue.record("Expected DecodingError.typeMismatch for \(T.self) from \(badJSON)")
            } catch DecodingError.typeMismatch {
                // Expected
            }
        }
    }

    private func expectOpenStringConformances<
        T: RawRepresentable & Hashable & Sendable & CustomStringConvertible & ExpressibleByStringLiteral
    >(
        known: T,
        expectedRaw: String,
        literal: T,
        customLiteral: T,
        expectedCustomRaw: String
    ) where T.RawValue == String {
        #expect(known.rawValue == expectedRaw)
        #expect(known == literal)
        #expect(known == T(rawValue: expectedRaw))
        #expect(known.description == expectedRaw)
        #expect(String(describing: known) == expectedRaw)
        #expect(customLiteral.rawValue == expectedCustomRaw)
        #expect(customLiteral == T(rawValue: expectedCustomRaw))
        #expect(customLiteral.description == expectedCustomRaw)
        #expect(known != customLiteral)
        #expect(Set([known, literal, customLiteral]).count == 2)
    }

    @Test("Open wire structs encode and decode as JSON strings and reject non-strings with typeMismatch")
    func openStringWireGoldens() throws {
        try expectOpenStringWire(
            ResultType.self,
            known: [(.complete, "complete"), (.inputRequired, "input_required"), (.task, "task")],
            custom: "streaming"
        )
        try expectOpenStringWire(
            CacheScope.self,
            known: [(.public, "public"), (.private, "private")],
            custom: "tenant"
        )
        try expectOpenStringWire(
            TaskStatus.self,
            known: [
                (.working, "working"),
                (.inputRequired, "input_required"),
                (.completed, "completed"),
                (.failed, "failed"),
                (.cancelled, "cancelled"),
            ],
            custom: "paused"
        )
        try expectOpenStringWire(
            TaskSupport.self,
            known: [(.forbidden, "forbidden"), (.optional, "optional"), (.required, "required")],
            custom: "preferred"
        )
        try expectOpenStringWire(
            Client.Configuration.TaskOptions.Augmentation.self,
            known: [
                (.whenRequired, "whenRequired"),
                (.whenSupported, "whenSupported"),
                (.never, "never"),
            ],
            custom: "always"
        )
        try expectOpenStringWire(
            UIToolMetadata.Visibility.self,
            known: [(.model, "model"), (.app, "app")],
            custom: "host"
        )
        try expectOpenStringWire(
            ServerCard.Remote.TransportType.self,
            known: [(.streamableHTTP, "streamable-http"), (.sse, "sse")],
            custom: "websocket"
        )
        try expectOpenStringWire(
            ServerCard.Input.Format.self,
            known: [
                (.string, "string"),
                (.number, "number"),
                (.boolean, "boolean"),
                (.filepath, "filepath"),
            ],
            custom: "secret"
        )
    }

    @Test("Open structs conform to RawRepresentable, CustomStringConvertible, and ExpressibleByStringLiteral")
    func alignedOpenStringConformances() {
        expectOpenStringConformances(
            known: Elicitation.Mode.form,
            expectedRaw: "form",
            literal: "form",
            customLiteral: "voice",
            expectedCustomRaw: "voice"
        )
        expectOpenStringConformances(
            known: CreateSamplingMessage.ToolChoice.Mode.required,
            expectedRaw: "required",
            literal: "required",
            customLiteral: "parallel",
            expectedCustomRaw: "parallel"
        )
        expectOpenStringConformances(
            known: Sampling.StopReason.endTurn,
            expectedRaw: "endTurn",
            literal: "endTurn",
            customLiteral: "contentFilter",
            expectedCustomRaw: "contentFilter"
        )
        expectOpenStringConformances(
            known: ServerCard.Remote.TransportType.streamableHTTP,
            expectedRaw: "streamable-http",
            literal: "streamable-http",
            customLiteral: "websocket",
            expectedCustomRaw: "websocket"
        )
        expectOpenStringConformances(
            known: ServerCard.Input.Format.filepath,
            expectedRaw: "filepath",
            literal: "filepath",
            customLiteral: "secret",
            expectedCustomRaw: "secret"
        )
        expectOpenStringConformances(
            known: ServerCardError.Reason.tooLarge,
            expectedRaw: "tooLarge",
            literal: "tooLarge",
            customLiteral: "customReason",
            expectedCustomRaw: "customReason"
        )
        expectOpenStringConformances(
            known: ServerCard.Mismatch.Field.protocolVersion,
            expectedRaw: "protocolVersion",
            literal: "protocolVersion",
            customLiteral: "description",
            expectedCustomRaw: "description"
        )
        expectOpenStringConformances(
            known: OAuthAuthorizationError.Code.dpopRequired,
            expectedRaw: "dpopRequired",
            literal: "dpopRequired",
            customLiteral: "customCode",
            expectedCustomRaw: "customCode"
        )
        expectOpenStringConformances(
            known: SkillVerificationError.Reason.digestMismatch,
            expectedRaw: "digestMismatch",
            literal: "digestMismatch",
            customLiteral: "customReason",
            expectedCustomRaw: "customReason"
        )
        expectOpenStringConformances(
            known: AppResourceError.Reason.notUIResource,
            expectedRaw: "notUIResource",
            literal: "notUIResource",
            customLiteral: "customReason",
            expectedCustomRaw: "customReason"
        )
    }

    @Test("Error-identifying open structs pattern-match against any Swift.Error")
    func errorIdentifierPatternMatching() {
        let unrelated: any Swift.Error = MCPError.invalidParams("unrelated")

        let oauthError: any Swift.Error = OAuthAuthorizationError(
            code: .tokenRequestFailed, statusCode: 400, oauthError: "invalid_grant")
        switch oauthError {
        case OAuthAuthorizationError.dpopRequired:
            Issue.record("Should not match a different OAuthAuthorizationError code")
        case OAuthAuthorizationError.tokenRequestFailed:
            break
        default:
            Issue.record("Expected OAuthAuthorizationError.tokenRequestFailed to match")
        }
        #expect(OAuthAuthorizationError.tokenRequestFailed ~= oauthError)
        #expect(!(OAuthAuthorizationError.dpopRequired ~= oauthError))
        #expect(!(OAuthAuthorizationError.tokenRequestFailed ~= unrelated))

        let cardError: any Swift.Error = ServerCardError(.tooLarge, "over 1 MiB")
        switch cardError {
        case ServerCardError.Reason.invalidCard:
            Issue.record("Should not match a different ServerCardError.Reason")
        case ServerCardError.Reason.tooLarge:
            break
        default:
            Issue.record("Expected ServerCardError.Reason.tooLarge to match")
        }
        #expect(ServerCardError.Reason.tooLarge ~= cardError)
        #expect(!(ServerCardError.Reason.notACard ~= cardError))
        #expect(!(ServerCardError.Reason.tooLarge ~= unrelated))

        let skillError: any Swift.Error = SkillVerificationError(
            .digestMismatch, uri: "skill://s/SKILL.md", message: "bad digest")
        switch skillError {
        case SkillVerificationError.Reason.sizeMismatch:
            Issue.record("Should not match a different SkillVerificationError.Reason")
        case SkillVerificationError.Reason.digestMismatch:
            break
        default:
            Issue.record("Expected SkillVerificationError.Reason.digestMismatch to match")
        }
        #expect(SkillVerificationError.Reason.digestMismatch ~= skillError)
        #expect(!(SkillVerificationError.Reason.unreadable ~= skillError))
        #expect(!(SkillVerificationError.Reason.digestMismatch ~= unrelated))

        let appError: any Swift.Error = AppResourceError(
            .unsupportedMIMEType, uri: "ui://app", message: "wrong mime")
        switch appError {
        case AppResourceError.Reason.notUIResource:
            Issue.record("Should not match a different AppResourceError.Reason")
        case AppResourceError.Reason.unsupportedMIMEType:
            break
        default:
            Issue.record("Expected AppResourceError.Reason.unsupportedMIMEType to match")
        }
        #expect(AppResourceError.Reason.unsupportedMIMEType ~= appError)
        #expect(!(AppResourceError.Reason.missingContent ~= appError))
        #expect(!(AppResourceError.Reason.unsupportedMIMEType ~= unrelated))

        do {
            throw ServerCardError(.tooLarge, "over 1 MiB")
        } catch ServerCardError.Reason.tooLarge {
            // Expected
        } catch {
            Issue.record("Expected catch ServerCardError.Reason.tooLarge to match, got \(error)")
        }
    }

    @Test("Wire value structs expose mutable var properties")
    func wireStructMutability() {
        var tool = Tool(name: "old", description: "Old", inputSchema: ["type": "object"])
        tool.name = "new"
        tool.description = "New"
        tool.title = "New Title"
        tool.inputSchema = ["type": "object", "additionalProperties": false]
        tool.outputSchema = ["type": "object"]
        tool.meta = ["vendor.example/k": "v"]
        #expect(tool.name == "new")
        #expect(tool.description == "New")
        #expect(tool.title == "New Title")
        #expect(tool.inputSchema == ["type": "object", "additionalProperties": false])
        #expect(tool.outputSchema == ["type": "object"])
        #expect(tool.meta == ["vendor.example/k": "v"])

        var prompt = Prompt(name: "greet")
        prompt.name = "farewell"
        prompt.title = "Farewell"
        prompt.description = "Says goodbye"
        prompt.arguments = [.init(name: "who", isRequired: true)]
        prompt.meta = ["k": 1]
        #expect(prompt.name == "farewell")
        #expect(prompt.title == "Farewell")
        #expect(prompt.description == "Says goodbye")
        #expect(prompt.arguments == [.init(name: "who", isRequired: true)])
        #expect(prompt.meta == ["k": 1])

        var content = Resource.Content(uri: "file:///a", body: .text("a"))
        content.uri = "file:///b"
        content.body = .blob(Data([1, 2]))
        content.mimeType = "application/octet-stream"
        content.meta = ["k": true]
        #expect(content.uri == "file:///b")
        #expect(content.body == .blob(Data([1, 2])))
        #expect(content.mimeType == "application/octet-stream")
        #expect(content.meta == ["k": true])

        var initParams = Initialize.Parameters(
            capabilities: .init(),
            clientInfo: .init(name: "c1", version: "1.0")
        )
        initParams.capabilities = .init(roots: .init(listChanged: true))
        initParams.clientInfo = .init(name: "c2", version: "2.0")
        initParams.protocolVersion = Version.v2025_06_18
        #expect(initParams.capabilities == .init(roots: .init(listChanged: true)))
        #expect(initParams.clientInfo == .init(name: "c2", version: "2.0"))
        #expect(initParams.protocolVersion == Version.v2025_06_18)

        var promptResult = GetPrompt.Result(messages: [.user("hi")])
        promptResult.messages = [.assistant("hello")]
        promptResult.description = "Updated"
        promptResult.meta = ["v": 2]
        #expect(promptResult.messages == [.assistant("hello")])
        #expect(promptResult.description == "Updated")
        #expect(promptResult.meta == ["v": 2])
    }
}
