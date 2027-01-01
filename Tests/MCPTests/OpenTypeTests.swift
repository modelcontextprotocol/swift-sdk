import Foundation
import Testing

@testable import MCP

@Suite("Open types")
struct OpenTypeTests {
    #if HTTPClient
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

    @Test("Registration replaces the client ID and adopts negotiated method and secret")
    func registered() throws {
        typealias Authentication = OAuthConfiguration.TokenEndpointAuthentication
        let post = Authentication.clientSecretPost(clientID: "", clientSecret: "old")
        #expect(
            try post.registered(clientID: "new", clientSecret: nil)
                == .clientSecretPost(clientID: "new", clientSecret: "old"))
        #expect(
            try post.registered(clientID: "new", clientSecret: "s")
                == .clientSecretPost(clientID: "new", clientSecret: "s"))
        #expect(
            try Authentication.dynamicRegistration.registered(clientID: "new", clientSecret: "s")
                == .clientSecretBasic(clientID: "new", clientSecret: "s"))
        #expect(
            try Authentication.dynamicRegistration.registered(
                clientID: "new", clientSecret: "s", tokenEndpointAuthMethod: "none")
                == .publicClient(clientID: "new"))
        #expect(
            try Authentication.dynamicRegistration.registered(clientID: "new", clientSecret: nil)
                == .publicClient(clientID: "new"))
        let cimd = Authentication.clientIDMetadataDocument(URL(string: "https://client.example.com/metadata.json")!)
        #expect(try cimd.registered(clientID: "new", clientSecret: nil) == .publicClient(clientID: "new"))
    }
    #endif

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

    #if HTTPClient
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
    #endif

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
        try expectOpenStringWire(
            Icon.Theme.self,
            known: [(.light, "light"), (.dark, "dark")],
            custom: "high-contrast"
        )
        try expectOpenStringWire(
            Elicitation.RequestedSchema.SchemaType.self,
            known: [(.object, "object")],
            custom: "array"
        )
        try expectOpenStringWire(
            CreateElicitation.Result.Action.self,
            known: [(.accept, "accept"), (.decline, "decline"), (.cancel, "cancel")],
            custom: "defer"
        )
        try expectOpenStringWire(
            OAuthAuthorizationError.Code.self,
            known: [
                (.dpopRequired, "dpopRequired"),
                (.metadataUnavailable, "metadataUnavailable"),
                (.tokenRequestFailed, "tokenRequestFailed"),
            ],
            custom: "futureOAuthCode"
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
        expectOpenStringConformances(
            known: AESGCMRequestStateCodec.KeyError.Reason.noKeys,
            expectedRaw: "noKeys",
            literal: "noKeys",
            customLiteral: "customReason",
            expectedCustomRaw: "customReason"
        )
        expectOpenStringConformances(
            known: Elicitation.RequestedSchema.SchemaType.object,
            expectedRaw: "object",
            literal: "object",
            customLiteral: "array",
            expectedCustomRaw: "array"
        )
        expectOpenStringConformances(
            known: CreateElicitation.Result.Action.accept,
            expectedRaw: "accept",
            literal: "accept",
            customLiteral: "defer",
            expectedCustomRaw: "defer"
        )
        expectOpenStringConformances(
            known: Icon.Theme.light,
            expectedRaw: "light",
            literal: "light",
            customLiteral: "high-contrast",
            expectedCustomRaw: "high-contrast"
        )
    }

    @Test("Elicitation open types preserve unknown wire values")
    func elicitationOpenTypesRoundTrip() throws {
        let schemaJSON = #"{"type":"array","properties":{}}"#
        let schema = try JSONDecoder().decode(Elicitation.RequestedSchema.self, from: Data(schemaJSON.utf8))
        #expect(schema.type == "array")
        let encodedSchema = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(schema))
        #expect(encodedSchema.objectValue?["type"] == .string("array"))

        let resultJSON = #"{"action":"defer","content":{"note":"later"}}"#
        let result = try JSONDecoder().decode(CreateElicitation.Result.self, from: Data(resultJSON.utf8))
        #expect(result.action == "defer")
        let encodedResult = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(result))
        #expect(encodedResult.objectValue?["action"] == .string("defer"))

        let unknownOrigin = Client.HandlerContext.Origin.unknown("viewHost")
        let context = Client.HandlerContext(origin: unknownOrigin, method: "ui/message")
        #expect(context.origin == .unknown("viewHost"))
        #expect(context.requestID == nil)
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

        let keyError: any Swift.Error = AESGCMRequestStateCodec.KeyError(
            .keyTooShort, message: "too short", index: 0, byteCount: 16)
        switch keyError {
        case AESGCMRequestStateCodec.KeyError.Reason.noKeys:
            Issue.record("Should not match a different KeyError.Reason")
        case AESGCMRequestStateCodec.KeyError.Reason.keyTooShort:
            break
        default:
            Issue.record("Expected AESGCMRequestStateCodec.KeyError.Reason.keyTooShort to match")
        }
        #expect(AESGCMRequestStateCodec.KeyError.Reason.keyTooShort ~= keyError)
        #expect(!(AESGCMRequestStateCodec.KeyError.Reason.duplicateKey ~= keyError))
        #expect(!(AESGCMRequestStateCodec.KeyError.Reason.keyTooShort ~= unrelated))

        do {
            throw AESGCMRequestStateCodec.KeyError(.noKeys, message: "empty")
        } catch AESGCMRequestStateCodec.KeyError.Reason.noKeys {
            // Expected
        } catch {
            Issue.record("Expected catch AESGCMRequestStateCodec.KeyError.Reason.noKeys to match, got \(error)")
        }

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

@Suite("Capabilities, Presets, and Descriptors")
struct CapabilityPresetAndDescriptorTests {
    private func sortedJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    @Test("Server.Capabilities array literal and nested presets match explicit initializers on the wire")
    func serverCapabilitiesEquivalenceAndMerging() async throws {
        var expected = Server.Capabilities(
            completions: .init(),
            logging: .init(),
            prompts: .init(listChanged: true),
            resources: .init(subscribe: true, listChanged: true),
            tools: .init(listChanged: true),
            experimental: ["vendor.example/beta": .bool(true)],
            extensions: ["vendor.example/custom": ["version": .int(1)]],
            tasks: .init(
                list: .init(),
                cancel: .init(),
                requests: .init(tools: .init(call: .init()))
            )
        )
        expected.skills = SkillsExtensionSettings(directoryRead: true)

        let fromLiteral: Server.Capabilities = [
            .completions,
            .logging,
            .prompts(listChanged: true),
            .resources(subscribe: true, listChanged: true),
            .tools(listChanged: true),
            .tasks,
            .skills(directoryRead: true),
            .extension("vendor.example/custom", settings: ["version": .int(1)]),
            .experimental("vendor.example/beta", value: .bool(true)),
        ]
        #expect(fromLiteral == expected)
        #expect(try sortedJSON(fromLiteral) == sortedJSON(expected))

        var fromPresets = Server.Capabilities(
            completions: .enabled,
            logging: .enabled,
            prompts: .enabled(listChanged: true),
            resources: .enabled(subscribe: true, listChanged: true),
            tools: .enabled(listChanged: true),
            experimental: ["vendor.example/beta": .bool(true)],
            extensions: ["vendor.example/custom": ["version": .int(1)]],
            tasks: .all
        )
        fromPresets.skills = .enabled(directoryRead: true)
        #expect(fromPresets == expected)
        #expect(try sortedJSON(fromPresets) == sortedJSON(expected))

        // Bare defaults and empty literals
        let emptyLiteral: Server.Capabilities = []
        #expect(emptyLiteral == Server.Capabilities())
        #expect(try sortedJSON(emptyLiteral) == "{}")

        let defaults: Server.Capabilities = [.tools, .prompts, .resources, .skills]
        var expectedDefaults = Server.Capabilities(
            prompts: .enabled,
            resources: .enabled,
            tools: .enabled
        )
        expectedDefaults.skills = .enabled
        #expect(defaults == expectedDefaults)
        #expect(try sortedJSON(defaults) == sortedJSON(expectedDefaults))

        // Granular Tasks presets and Tasks(_:) descriptor
        let partialTasks: Server.Capabilities = [.tasks(cancel: true, toolCalls: true)]
        #expect(partialTasks.tasks == .enabled(cancel: true, toolCalls: true))
        #expect(
            partialTasks.tasks
                == Server.Capabilities.Tasks(
                    list: nil,
                    cancel: .enabled,
                    requests: .toolCalls
                ))
        #expect(
            Server.Capabilities([.tasks(.init(list: .enabled, requests: .init(tools: .init(call: .enabled))))])
                == Server.Capabilities(tasks: .enabled(list: true, toolCalls: true)))

        // Duplicate entries merge flags with logical OR and merge dictionary keys
        let merged: Server.Capabilities = [
            .resources(subscribe: true),
            .resources(listChanged: true),
            .tools,
            .tools(listChanged: true),
            .prompts(listChanged: true),
            .prompts,
            .tasks(list: true),
            .tasks(toolCalls: true),
            .tasks(cancel: true),
            .skills(directoryRead: true),
            .skills,
            .extension("vendor.example/a", settings: ["v": .int(1)]),
            .extension("vendor.example/b"),
            .extension("vendor.example/a", settings: ["v": .int(2)]),
            .experimental("exp/a", value: .int(1)),
            .experimental("exp/b"),
            .experimental("exp/a", value: .int(2)),
        ]
        #expect(merged.resources == .init(subscribe: true, listChanged: true))
        #expect(merged.tools == .init(listChanged: true))
        #expect(merged.prompts == .init(listChanged: true))
        #expect(merged.tasks == .all)
        #expect(merged.skills == .enabled(directoryRead: true))
        #expect(merged.extensions?["vendor.example/a"] == ["v": .int(2)])
        #expect(merged.extensions?["vendor.example/b"] == [:])
        #expect(merged.experimental?["exp/a"] == .int(2))
        #expect(merged.experimental?["exp/b"] == [:])

        // Skills directoryRead OR-merges true regardless of order while distinguishing false from nil
        let skillsTrueThenFalse: Server.Capabilities = [
            .skills(directoryRead: true),
            .skills(directoryRead: false),
        ]
        #expect(skillsTrueThenFalse.skills == .enabled(directoryRead: true))
        let skillsFalseThenTrue: Server.Capabilities = [
            .skills(directoryRead: false),
            .skills(directoryRead: true),
        ]
        #expect(skillsFalseThenTrue.skills == .enabled(directoryRead: true))
        let skillsFalseThenBare: Server.Capabilities = [
            .skills(directoryRead: false),
            .skills,
        ]
        #expect(skillsFalseThenBare.skills == .enabled(directoryRead: false))

        // Dynamic array initializer and Server.init integration
        let dynamic: [Server.Capabilities.Capability] = [.tools, .prompts]
        let server = Server(
            info: Implementation(name: "test", version: "1.0"),
            capabilities: Server.Capabilities(dynamic),
            configuration: .handshake
        )
        #expect(await server.capabilities == [.tools, .prompts])
        #expect(server.configuration == Server.Configuration(protocolVersions: Version.handshake))
    }

    @Test("Client.Capabilities array literal and nested presets match explicit initializers on the wire")
    func clientCapabilitiesEquivalenceAndMerging() async throws {
        var expected = Client.Capabilities(
            sampling: .init(tools: .init(), context: .init()),
            elicitation: .init(form: .init(), url: .init()),
            experimental: ["vendor.example/trace": .bool(true)],
            roots: .init(listChanged: true),
            extensions: ["vendor.example/custom": [:]]
        )
        expected.ui = UIExtensionSettings(mimeTypes: [UIResource.mimeType])

        let fromLiteral: Client.Capabilities = [
            .sampling(tools: true, context: true),
            .elicitation(form: true, url: true),
            .roots(listChanged: true),
            .ui,
            .extension("vendor.example/custom"),
            .experimental("vendor.example/trace", value: .bool(true)),
        ]
        #expect(fromLiteral == expected)
        #expect(try sortedJSON(fromLiteral) == sortedJSON(expected))

        var fromPresets = Client.Capabilities(
            sampling: .enabled(tools: true, context: true),
            elicitation: .all,
            experimental: ["vendor.example/trace": .bool(true)],
            roots: .enabled(listChanged: true),
            extensions: ["vendor.example/custom": [:]]
        )
        fromPresets.ui = .enabled
        #expect(fromPresets == expected)
        #expect(try sortedJSON(fromPresets) == sortedJSON(expected))

        // Empty literal and bare defaults
        let emptyLiteral: Client.Capabilities = []
        #expect(emptyLiteral == Client.Capabilities())
        #expect(try sortedJSON(emptyLiteral) == "{}")

        let bareDefaults: Client.Capabilities = [.roots, .sampling, .elicitation]
        #expect(
            bareDefaults
                == Client.Capabilities(
                    sampling: .enabled,
                    elicitation: .enabled,
                    roots: .enabled
                ))
        #expect(bareDefaults.elicitation?.form != nil)
        #expect(bareDefaults.elicitation?.url == nil)

        // URL-only elicitation
        let urlOnly: Client.Capabilities = [.elicitation(url: true)]
        #expect(urlOnly == Client.Capabilities(elicitation: .enabled(url: true)))
        #expect(urlOnly.elicitation?.form == nil)
        #expect(urlOnly.elicitation?.url != nil)
        #expect(try sortedJSON(urlOnly) == #"{"elicitation":{"url":{}}}"#)

        // Manual sub-capability markers
        #expect(
            Client.Capabilities.Sampling(tools: .enabled, context: .enabled)
                == .enabled(tools: true, context: true))
        #expect(
            Client.Capabilities.Elicitation(form: .enabled, url: .enabled) == .all)

        // Duplicate merging
        let merged: Client.Capabilities = [
            .roots,
            .roots(listChanged: true),
            .sampling(tools: true),
            .sampling(context: true),
            .elicitation,
            .elicitation(url: true),
            .ui,
            .ui(mimeTypes: [UIResource.mimeType, "application/vnd.example+html"]),
            .extension("vendor.example/x", settings: ["flag": .bool(true)]),
            .experimental("exp/x", value: .string("on")),
        ]
        #expect(merged.roots == .init(listChanged: true))
        #expect(merged.sampling == .init(tools: .init(), context: .init()))
        #expect(merged.elicitation == .all)
        #expect(merged.ui == .enabled(mimeTypes: [UIResource.mimeType, "application/vnd.example+html"]))
        #expect(merged.extensions?["vendor.example/x"] == ["flag": .bool(true)])
        #expect(merged.experimental?["exp/x"] == .string("on"))

        // Explicit empty UI MIME types stays empty when standalone
        let emptyUI: Client.Capabilities = [.ui(mimeTypes: [])]
        #expect(emptyUI.ui == UIExtensionSettings(mimeTypes: []))

        // First .ui(mimeTypes:) entry deduplicates in order (single and repeated)
        let deduplicatedSingleUI: Client.Capabilities = [
            .ui(mimeTypes: ["text/html", "text/html", "application/vnd.example+html", "text/html"])
        ]
        #expect(deduplicatedSingleUI.ui == .enabled(mimeTypes: ["text/html", "application/vnd.example+html"]))
        let deduplicatedMultiUI: Client.Capabilities = [
            .ui(mimeTypes: ["text/html", "text/html"]),
            .ui(mimeTypes: ["application/vnd.example+html", "text/html", "application/vnd.example+html"]),
        ]
        #expect(deduplicatedMultiUI.ui == .enabled(mimeTypes: ["text/html", "application/vnd.example+html"]))

        // Configuration & SkillLoadingOptions presets + Client.init integration
        let dynamic: [Client.Capabilities.Capability] = [.elicitation, .ui]
        let client = Client(
            info: Implementation(name: "test", version: "1.0"),
            capabilities: Client.Capabilities(dynamic),
            configuration: .init(
                multiRoundTrip: .disabled,
                tasks: .enabled(augmentation: .whenSupported)
            )
        )
        #expect(await client.capabilities == [.elicitation, .ui])
        #expect(client.configuration.multiRoundTrip == .init(isEnabled: false))
        #expect(client.configuration.tasks == .init(augmentation: .whenSupported))
        #expect(Client.Configuration.handshake == .init(protocolMode: .handshake))
        #expect(Client.Configuration.MultiRoundTripOptions.enabled == .init(isEnabled: true))
        #expect(Client.Configuration.TaskOptions.enabled == .init())
        #expect(Client.SkillLoadingOptions.default == .init())
    }

    @Test("UIResourceMetadata.Permissions array literal matches explicit initializer and wire format")
    func uiResourcePermissions() throws {
        let fromLiteral: UIResourceMetadata.Permissions = [
            .camera, .microphone, .geolocation, .clipboardWrite,
        ]
        let explicit = UIResourceMetadata.Permissions(
            camera: true, microphone: true, geolocation: true, clipboardWrite: true
        )
        #expect(fromLiteral == explicit)
        #expect(try sortedJSON(fromLiteral) == sortedJSON(explicit))
        #expect(
            try sortedJSON(fromLiteral)
                == #"{"camera":{},"clipboardWrite":{},"geolocation":{},"microphone":{}}"#)

        let empty: UIResourceMetadata.Permissions = []
        #expect(empty == UIResourceMetadata.Permissions())
        #expect(try sortedJSON(empty) == "{}")

        let dynamic: [UIResourceMetadata.Permissions.Permission] = [.camera, .camera, .clipboardWrite]
        #expect(UIResourceMetadata.Permissions(dynamic) == .init(camera: true, clipboardWrite: true))

        let metadata = UIResourceMetadata(permissions: [.microphone, .geolocation])
        #expect(metadata.permissions == .init(microphone: true, geolocation: true))
    }

    @Test("SubscriptionFilter array literal and allListChanges match explicit initializer and wire format")
    func subscriptionFilter() throws {
        let fromLiteral: SubscriptionFilter = [
            .toolsListChanged,
            .promptsListChanged,
            .resources(["file:///notes.txt", "file:///todo.md"]),
            .tasks(["task-1"]),
        ]
        let explicit = SubscriptionFilter(
            toolsListChanged: true,
            promptsListChanged: true,
            resourcesListChanged: false,
            resourceSubscriptions: ["file:///notes.txt", "file:///todo.md"],
            taskIDs: ["task-1"]
        )
        #expect(fromLiteral == explicit)
        #expect(try sortedJSON(fromLiteral) == sortedJSON(explicit))

        #expect(
            SubscriptionFilter.allListChanges
                == SubscriptionFilter(
                    toolsListChanged: true,
                    promptsListChanged: true,
                    resourcesListChanged: true
                ))
        #expect(
            SubscriptionFilter.allListChanges
                == [.toolsListChanged, .promptsListChanged, .resourcesListChanged])

        let empty: SubscriptionFilter = []
        #expect(empty == SubscriptionFilter())
        #expect(try sortedJSON(empty) == "{}")

        // Repeated resource and task entries append in order
        let combined: SubscriptionFilter = [
            .resources(["file:///a"]),
            .resources(["file:///b"]),
            .tasks(["t1"]),
            .tasks(["t2"]),
        ]
        #expect(combined.resourceSubscriptions == ["file:///a", "file:///b"])
        #expect(combined.taskIDs == ["t1", "t2"])

        // Explicit empty list distinguishes [] from nil
        let explicitEmpty: SubscriptionFilter = [.resources([]), .tasks([])]
        #expect(explicitEmpty.resourceSubscriptions == [])
        #expect(explicitEmpty.taskIDs == [])

        // Dynamic array initializer
        let entries: [SubscriptionFilter.Entry] = [.resourcesListChanged]
        #expect(SubscriptionFilter(entries) == .init(resourcesListChanged: true))
    }

    @Test("Tool.Execution presets and Tool.Annotations array literal preserve tri-state wire encoding")
    func toolExecutionAndAnnotations() throws {
        #expect(Tool.Execution.taskForbidden == Tool.Execution(taskSupport: .forbidden))
        #expect(Tool.Execution.taskOptional == Tool.Execution(taskSupport: .optional))
        #expect(Tool.Execution.taskRequired == Tool.Execution(taskSupport: .required))

        let searchAnnotations: Tool.Annotations = [.title("Web Search"), .readOnly, .openWorld]
        let expectedSearch = Tool.Annotations(
            title: "Web Search",
            readOnlyHint: true,
            openWorldHint: true
        )
        #expect(searchAnnotations == expectedSearch)
        #expect(searchAnnotations.destructiveHint == nil)
        #expect(searchAnnotations.idempotentHint == nil)
        #expect(try sortedJSON(searchAnnotations) == sortedJSON(expectedSearch))

        let upsertAnnotations: Tool.Annotations = [.nonDestructive, .idempotent, .closedWorld]
        let expectedUpsert = Tool.Annotations(
            destructiveHint: false,
            idempotentHint: true,
            openWorldHint: false
        )
        #expect(upsertAnnotations == expectedUpsert)
        #expect(upsertAnnotations.readOnlyHint == nil)
        #expect(upsertAnnotations.title == nil)
        #expect(try sortedJSON(upsertAnnotations) == sortedJSON(expectedUpsert))

        // Empty annotations stay empty and are omitted when encoding Tool
        let emptyAnnotations: Tool.Annotations = []
        #expect(emptyAnnotations == Tool.Annotations())
        #expect(emptyAnnotations.isEmpty)
        let bareTool = Tool(name: "bare", description: nil, inputSchema: [:], annotations: [])
        #expect(!(try sortedJSON(bareTool)).contains("annotations"))

        // Explicit Bool hints and last-wins override
        let overridden: Tool.Annotations = [
            .title("First"),
            .title("Second"),
            .readOnly,
            .readOnly(false),
            .destructive,
            .destructive(false),
            .idempotent(true),
            .idempotent(false),
            .openWorld(true),
            .openWorld(false),
        ]
        #expect(overridden.title == "Second")
        #expect(overridden.readOnlyHint == false)
        #expect(overridden.destructiveHint == false)
        #expect(overridden.idempotentHint == false)
        #expect(overridden.openWorldHint == false)

        // Dynamic array initializer and Tool integration
        let hints: [Tool.Annotations.Hint] = [.destructive, .openWorld]
        let tool = Tool(
            name: "delete",
            description: "Deletes a resource",
            inputSchema: ["type": "object"],
            annotations: Tool.Annotations(hints),
            execution: .taskRequired
        )
        #expect(tool.annotations == .init(destructiveHint: true, openWorldHint: true))
        #expect(tool.execution == .init(taskSupport: .required))
    }

    @Test("Server and Client name/version convenience initializers forward to Implementation")
    func serverAndClientNameVersionConvenienceInits() async {
        let minimalServer = Server(name: "hello-server", version: "1.0.0")
        #expect(minimalServer.info == Implementation(name: "hello-server", version: "1.0.0"))
        #expect(minimalServer.instructions == nil)
        #expect(await minimalServer.capabilities == [])
        #expect(minimalServer.configuration == .default)

        let configuredServer = Server(
            name: "weather",
            version: "2.0.0",
            instructions: "Use get_weather.",
            capabilities: [.tools, .prompts, .resources(subscribe: true)],
            configuration: .handshake
        )
        #expect(configuredServer.info == Implementation(name: "weather", version: "2.0.0"))
        #expect(configuredServer.instructions == "Use get_weather.")
        #expect(await configuredServer.capabilities == [.tools, .prompts, .resources(subscribe: true)])
        #expect(configuredServer.configuration == .handshake)

        let minimalClient = Client(name: "hello-client", version: "1.0.0")
        #expect(minimalClient.info == Implementation(name: "hello-client", version: "1.0.0"))
        #expect(await minimalClient.capabilities == [])
        #expect(minimalClient.configuration == .default)

        let configuredClient = Client(
            name: "host",
            version: "2.0.0",
            capabilities: [.elicitation, .ui],
            configuration: .handshake
        )
        #expect(configuredClient.info == Implementation(name: "host", version: "2.0.0"))
        #expect(await configuredClient.capabilities == [.elicitation, .ui])
        #expect(configuredClient.configuration == .handshake)
    }

    @Test("CreateElicitation.Result static presets and factories match explicit initializers on the wire")
    func elicitationResultPresetsAndFactories() async throws {
        let meta = Metadata(fields: ["vendor.example/source": "dialog"])

        let bareAccept: CreateElicitation.Result = .accept
        #expect(bareAccept == .init(action: .accept))
        #expect(try sortedJSON(bareAccept) == sortedJSON(CreateElicitation.Result(action: .accept)))

        let contentAccept: CreateElicitation.Result = .accept(["confirm": true])
        #expect(contentAccept == .init(action: .accept, content: ["confirm": true]))
        #expect(
            try sortedJSON(contentAccept)
                == sortedJSON(CreateElicitation.Result(action: .accept, content: ["confirm": true])))

        let metaAccept: CreateElicitation.Result = .accept(["confirm": true], meta: meta)
        #expect(metaAccept == .init(action: .accept, content: ["confirm": true], meta: meta))
        #expect(
            try sortedJSON(metaAccept)
                == sortedJSON(CreateElicitation.Result(action: .accept, content: ["confirm": true], meta: meta)))

        let metaOnlyAccept: CreateElicitation.Result = .accept(meta: meta)
        #expect(metaOnlyAccept == .init(action: .accept, meta: meta))

        let bareDecline: CreateElicitation.Result = .decline
        #expect(bareDecline == .init(action: .decline))
        #expect(try sortedJSON(bareDecline) == sortedJSON(CreateElicitation.Result(action: .decline)))

        let metaDecline: CreateElicitation.Result = .decline(meta: meta)
        #expect(metaDecline == .init(action: .decline, meta: meta))
        #expect(try sortedJSON(metaDecline) == sortedJSON(CreateElicitation.Result(action: .decline, meta: meta)))

        let bareCancel: CreateElicitation.Result = .cancel
        #expect(bareCancel == .init(action: .cancel))
        #expect(try sortedJSON(bareCancel) == sortedJSON(CreateElicitation.Result(action: .cancel)))

        let metaCancel: CreateElicitation.Result = .cancel(meta: meta)
        #expect(metaCancel == .init(action: .cancel, meta: meta))
        #expect(try sortedJSON(metaCancel) == sortedJSON(CreateElicitation.Result(action: .cancel, meta: meta)))

        // End-to-end compile check with setElicitationHandler closure inference
        let client = Client(
            name: "my-host",
            version: "1.0.0",
            capabilities: [.elicitation, .ui],
            configuration: [.tasks(.whenSupported)]
        )
        await client.setElicitationHandler { params, _ in
            switch params {
            case .form:
                return .accept(["confirm": true])
            case .url:
                return .accept
            case .unknown:
                return .decline
            }
        }
        #expect(client.configuration.tasks == .enabled(augmentation: .whenSupported))
    }

    @Test("Client.Configuration and Server.Configuration array literals match explicit initializers")
    func clientAndServerConfigurationOptions() async throws {
        // Empty literals equal default configurations
        let emptyClientConfig: Client.Configuration = []
        #expect(emptyClientConfig == Client.Configuration())
        #expect(emptyClientConfig == .default)
        #expect(try sortedJSON(emptyClientConfig) == sortedJSON(Client.Configuration.default))

        let emptyServerConfig: Server.Configuration = []
        #expect(emptyServerConfig == Server.Configuration())
        #expect(emptyServerConfig == .default)
        #expect(try sortedJSON(emptyServerConfig) == sortedJSON(Server.Configuration.default))

        // Full Client.Configuration option coverage
        let clientConfig: Client.Configuration = [
            .strict,
            .stateless(version: Version.v2026_07_28),
            .logLevel(.warning),
            .discoveryTimeout(.seconds(5)),
            .multiRoundTrip(.disabled),
            .maximumConcurrentServerRequests(8),
            .tasks(
                minimumPollInterval: .milliseconds(20),
                augmentation: .whenSupported,
                requestedTimeToLive: .seconds(600)),
            .maximumContextInclusion(.none),
        ]
        let expectedClientConfig = Client.Configuration(
            isStrict: true,
            protocolMode: .stateless(version: Version.v2026_07_28),
            logLevel: .warning,
            discoveryTimeout: .seconds(5),
            multiRoundTrip: .disabled,
            maximumConcurrentServerRequests: 8,
            tasks: .init(
                minimumPollInterval: .milliseconds(20),
                augmentation: .whenSupported,
                requestedTimeToLive: .seconds(600)),
            maximumContextInclusion: .none
        )
        #expect(clientConfig == expectedClientConfig)
        #expect(try sortedJSON(clientConfig) == sortedJSON(expectedClientConfig))

        // Client option overrides (last wins) and each task option overload
        let augmentedTasks: Client.Configuration = [.tasks(.whenSupported)]
        #expect(augmentedTasks.tasks == .enabled(augmentation: .whenSupported))

        let customTasks: Client.Configuration = [
            .tasks,
            .tasks(.init(minimumPollInterval: .milliseconds(50), augmentation: .never)),
        ]
        #expect(customTasks.tasks == .init(minimumPollInterval: .milliseconds(50), augmentation: .never))

        let disabledTasks: Client.Configuration = [.tasks, .tasks(nil)]
        #expect(disabledTasks.tasks == nil)

        let clientOverrides: Client.Configuration = [
            .strict,
            .strict(false),
            .handshake,
            .automatic,
            .tasks(nil),
            .tasks,
        ]
        #expect(clientOverrides.isStrict == false)
        #expect(clientOverrides.protocolMode == .automatic)
        #expect(clientOverrides.tasks == .enabled)

        let dynamicClientOptions: [Client.Configuration.Option] = [.handshake, .tasks(.whenRequired)]
        #expect(
            Client.Configuration(dynamicClientOptions)
                == Client.Configuration(protocolMode: .handshake, tasks: .enabled))

        // Full Server.Configuration option coverage and cacheHints key merging
        let toolsHint = CacheHint(timeToLive: .seconds(60), scope: .public)
        let promptsHint = CacheHint(timeToLive: .seconds(30), scope: .private)
        let updatedToolsHint = CacheHint(timeToLive: .seconds(120), scope: .public)

        let serverConfig: Server.Configuration = [
            .strict,
            .handshake,
            .cacheHints([ListTools.name: toolsHint]),
            .cacheHints([ListPrompts.name: promptsHint, ListTools.name: updatedToolsHint]),
            .defaultCacheHint(promptsHint),
            .maximumSubscriptionStreams(50),
            .maximumSubscriptionStreamsPerPrincipal(20),
            .maximumSubscriptionsPerStream(16),
        ]
        let expectedServerConfig = Server.Configuration(
            isStrict: true,
            protocolVersions: Version.handshake,
            cacheHints: [ListTools.name: updatedToolsHint, ListPrompts.name: promptsHint],
            defaultCacheHint: promptsHint,
            maximumSubscriptionStreams: 50,
            maximumSubscriptionStreamsPerPrincipal: 20,
            maximumSubscriptionsPerStream: 16
        )
        #expect(serverConfig == expectedServerConfig)
        #expect(try sortedJSON(serverConfig) == sortedJSON(expectedServerConfig))

        // Server option overrides and dynamic array initializer
        let serverOverrides: Server.Configuration = [
            .strict,
            .strict(false),
            .handshake,
            .protocolVersions(Version.stateless),
        ]
        #expect(serverOverrides.isStrict == false)
        #expect(serverOverrides.protocolVersions == Version.stateless)

        let dynamicServerOptions: [Server.Configuration.Option] = [.strict, .handshake]
        let legacyServer = Server(
            name: "legacy",
            version: "1.0.0",
            capabilities: [.tools],
            configuration: Server.Configuration(dynamicServerOptions)
        )
        #expect(legacyServer.configuration == Server.Configuration(isStrict: true, protocolVersions: Version.handshake))
    }

    @Test("TaskManager.Configuration, UIResourceMetadata.CSP, notifications, and ToolChoice presets match explicit initializers")
    func taskManagerCSPNotificationsAndToolChoice() throws {
        // TaskManager.Configuration options & default
        let defaultTaskConfig = TaskManager.Configuration.default
        let emptyTaskConfig: TaskManager.Configuration = []
        #expect(emptyTaskConfig.defaultTimeToLive == defaultTaskConfig.defaultTimeToLive)
        #expect(emptyTaskConfig.pollInterval == defaultTaskConfig.pollInterval)

        let taskConfig: TaskManager.Configuration = [
            .defaultTimeToLive(.seconds(600)),
            .maximumTimeToLive(.seconds(3600)),
            .pollInterval(.milliseconds(25)),
            .maximumActiveTasks(250),
            .maximumActiveTasksPerPrincipal(25),
            .sendsStatusNotifications(false),
        ]
        #expect(taskConfig.defaultTimeToLive == .seconds(600))
        #expect(taskConfig.maximumTimeToLive == .seconds(3600))
        #expect(taskConfig.pollInterval == .milliseconds(25))
        #expect(taskConfig.maximumActiveTasks == 250)
        #expect(taskConfig.maximumActiveTasksPerPrincipal == 25)
        #expect(taskConfig.sendsStatusNotifications == false)
        let manager = TaskManager(configuration: [.defaultTimeToLive(.seconds(600)), .pollInterval(.milliseconds(25))])
        #expect(manager.configuration.defaultTimeToLive == .seconds(600))
        #expect(manager.configuration.pollInterval == .milliseconds(25))
        #expect(emptyTaskConfig == defaultTaskConfig)
        let encodedTaskConfig = try JSONEncoder().encode(taskConfig)
        let taskConfigWire = try JSONDecoder().decode(Value.self, from: encodedTaskConfig).objectValue
        #expect(taskConfigWire?["defaultTimeToLiveMs"] == .int(600_000))
        #expect(taskConfigWire?["maximumTimeToLiveMs"] == .int(3_600_000))
        #expect(taskConfigWire?["pollIntervalMs"] == .int(25))
        #expect(taskConfigWire?["maximumActiveTasks"] == .int(250))
        #expect(taskConfigWire?["maximumActiveTasksPerPrincipal"] == .int(25))
        #expect(taskConfigWire?["sendsStatusNotifications"] == .bool(false))

        let decodedTaskConfig = try JSONDecoder().decode(TaskManager.Configuration.self, from: encodedTaskConfig)
        #expect(decodedTaskConfig == taskConfig)
        #expect(Set([taskConfig, decodedTaskConfig]).count == 1)

        let unlimitedTaskConfig = TaskManager.Configuration(defaultTimeToLive: nil, maximumTimeToLive: nil)
        let unlimitedWire = try JSONDecoder().decode(
            Value.self, from: try JSONEncoder().encode(unlimitedTaskConfig)
        ).objectValue
        #expect(unlimitedWire?["defaultTimeToLiveMs"] == .null)
        #expect(unlimitedWire?["maximumTimeToLiveMs"] == .null)
        let decodedUnlimited = try JSONDecoder().decode(
            TaskManager.Configuration.self, from: try JSONEncoder().encode(unlimitedTaskConfig))
        #expect(decodedUnlimited == unlimitedTaskConfig)
        #expect(Set([taskConfig, unlimitedTaskConfig]).count == 2)

        // Omitted keys decode to defaults, distinct from explicit null TTLs.
        let decodedEmptyObject = try JSONDecoder().decode(
            TaskManager.Configuration.self, from: Data("{}".utf8))
        #expect(decodedEmptyObject == .default)
        let decodedNullPoll = try JSONDecoder().decode(
            TaskManager.Configuration.self, from: Data(#"{"pollIntervalMs": null}"#.utf8))
        #expect(decodedNullPoll == .default)

        // Negative durations and active-task counts clamp on init, option literals, and mutation,
        // preserving Codable round-trip equality.
        var clampedTaskConfig = TaskManager.Configuration(
            defaultTimeToLive: .milliseconds(-50),
            maximumTimeToLive: .seconds(-1),
            pollInterval: .milliseconds(-10),
            maximumActiveTasks: -5,
            maximumActiveTasksPerPrincipal: -2
        )
        #expect(clampedTaskConfig.defaultTimeToLive == .zero)
        #expect(clampedTaskConfig.maximumTimeToLive == .zero)
        #expect(clampedTaskConfig.pollInterval == .zero)
        #expect(clampedTaskConfig.maximumActiveTasks == 0)
        #expect(clampedTaskConfig.maximumActiveTasksPerPrincipal == 0)
        let roundTrippedClamped = try JSONDecoder().decode(
            TaskManager.Configuration.self, from: try JSONEncoder().encode(clampedTaskConfig))
        #expect(roundTrippedClamped == clampedTaskConfig)

        let literalClamped: TaskManager.Configuration = [
            .defaultTimeToLive(.milliseconds(-50)),
            .maximumTimeToLive(.seconds(-1)),
            .pollInterval(.milliseconds(-10)),
            .maximumActiveTasks(-5),
            .maximumActiveTasksPerPrincipal(-2),
        ]
        #expect(literalClamped == clampedTaskConfig)
        let roundTrippedLiteral = try JSONDecoder().decode(
            TaskManager.Configuration.self, from: try JSONEncoder().encode(literalClamped))
        #expect(roundTrippedLiteral == literalClamped)

        clampedTaskConfig.defaultTimeToLive = .milliseconds(-1)
        clampedTaskConfig.maximumTimeToLive = .milliseconds(-1)
        clampedTaskConfig.pollInterval = .milliseconds(-1)
        clampedTaskConfig.maximumActiveTasks = -10
        clampedTaskConfig.maximumActiveTasksPerPrincipal = -3
        #expect(clampedTaskConfig.defaultTimeToLive == .zero)
        #expect(clampedTaskConfig.maximumTimeToLive == .zero)
        #expect(clampedTaskConfig.pollInterval == .zero)
        #expect(clampedTaskConfig.maximumActiveTasks == 0)
        #expect(clampedTaskConfig.maximumActiveTasksPerPrincipal == 0)

        let zeroCounts = try JSONDecoder().decode(
            TaskManager.Configuration.self,
            from: Data(#"{"maximumActiveTasks": 0, "maximumActiveTasksPerPrincipal": 0}"#.utf8))
        #expect(zeroCounts.maximumActiveTasks == 0)
        #expect(zeroCounts.maximumActiveTasksPerPrincipal == 0)

        // Present non-null invalid millisecond durations and negative counts fail decoding.
        for badJSON in [
            #"{"defaultTimeToLiveMs": -1}"#,
            #"{"defaultTimeToLiveMs": "forever"}"#,
            #"{"maximumTimeToLiveMs": -5}"#,
            #"{"maximumTimeToLiveMs": true}"#,
            #"{"pollIntervalMs": -1}"#,
            #"{"pollIntervalMs": "fast"}"#,
            #"{"maximumActiveTasks": -1}"#,
            #"{"maximumActiveTasksPerPrincipal": -5}"#,
        ] {
            #expect(throws: DecodingError.self) {
                _ = try JSONDecoder().decode(TaskManager.Configuration.self, from: Data(badJSON.utf8))
            }
        }

        // UIResourceMetadata.CSP directives & repeated appending
        let csp: UIResourceMetadata.CSP = [
            .connect(["https://api.weather.example"]),
            .connect(["https://ws.weather.example"]),
            .resources(["https://cdn.weather.example"]),
            .frames(["https://embed.weather.example"]),
            .baseURIs(["https://weather.example"]),
        ]
        let expectedCSP = UIResourceMetadata.CSP(
            connectDomains: ["https://api.weather.example", "https://ws.weather.example"],
            resourceDomains: ["https://cdn.weather.example"],
            frameDomains: ["https://embed.weather.example"],
            baseURIDomains: ["https://weather.example"]
        )
        #expect(csp == expectedCSP)
        #expect(try sortedJSON(csp) == sortedJSON(expectedCSP))
        let emptyCSP: UIResourceMetadata.CSP = []
        #expect(emptyCSP == UIResourceMetadata.CSP())
        let uiMeta = UIResourceMetadata(
            csp: [.connect(["https://api.weather.example"])],
            permissions: [.camera],
            prefersBorder: true
        )
        #expect(uiMeta.csp?.connectDomains == ["https://api.weather.example"])

        // Typed notification factories
        let resourceUpdated = ResourceUpdatedNotification.message(uri: "file:///notes.txt")
        #expect(resourceUpdated == ResourceUpdatedNotification.message(.init(uri: "file:///notes.txt")))
        let elicitationComplete = ElicitationCompleteNotification.message(elicitationID: "e-1")
        #expect(elicitationComplete == ElicitationCompleteNotification.message(.init(elicitationID: "e-1")))

        // NotRequired Method.request(id:meta:) generalization
        let listReq = ListTools.request(id: 1, meta: ["k": "v"])
        #expect(listReq == ListTools.request(.init(), id: 1, meta: ["k": "v"]))
        let discoverReq = DiscoverServer.request(id: 2)
        #expect(discoverReq == DiscoverServer.request(.init(), id: 2))

        // CreateSamplingMessage.ToolChoice presets
        #expect(CreateSamplingMessage.ToolChoice.auto == .init(mode: .auto))
        #expect(CreateSamplingMessage.ToolChoice.required == .init(mode: .required))
        #expect(CreateSamplingMessage.ToolChoice.disabled == .init(mode: .none))
        let optionalDisabled: CreateSamplingMessage.ToolChoice? = .disabled
        #expect(optionalDisabled == CreateSamplingMessage.ToolChoice(mode: .none))

        // CreateElicitation.Parameters & InputRequest URL elicitation factories
        let formParams: CreateElicitation.Parameters = .form(
            message: "Confirm",
            requestedSchema: .init(properties: ["ok": ["type": "boolean"]])
        )
        #expect(
            formParams
                == .form(.init(message: "Confirm", requestedSchema: .init(properties: ["ok": ["type": "boolean"]]))))
        let urlParams: CreateElicitation.Parameters = .url(
            message: "Read docs", url: "https://example.com/docs", elicitationID: "docs"
        )
        #expect(urlParams == .url(.init(message: "Read docs", url: "https://example.com/docs", elicitationID: "docs")))
        let urlInput: InputRequest = .elicitation(
            message: "Read docs", url: "https://example.com/docs", elicitationID: "docs"
        )
        #expect(urlInput == .elicitation(urlParams))
    }

    @Test("Handler result factories, array literals, and ContentBlock.textValue match explicit initializers")
    func handlerResultShortcutsAndTextValue() async throws {
        struct Forecast: Encodable {
            let temp: Int
        }

        // CallTool.Result factories & array literal
        let textRes: CallTool.Result = .text("hello")
        #expect(textRes == .init(content: [.text("hello")]))
        #expect(try sortedJSON(textRes) == sortedJSON(CallTool.Result(content: [.text("hello")])))

        let errRes: CallTool.Result = .error("boom")
        #expect(errRes == .init(content: [.text("boom")], isError: true))
        #expect(try sortedJSON(errRes) == sortedJSON(CallTool.Result(content: [.text("boom")], isError: true)))

        let png = Data([0x89, 0x50])
        #expect(CallTool.Result.image(png, mimeType: "image/png") == .init(content: [.image(png, mimeType: "image/png")]))
        #expect(CallTool.Result.audio(png, mimeType: "audio/mpeg") == .init(content: [.audio(png, mimeType: "audio/mpeg")]))
        let embedded = Resource.Content.text("data", uri: "file:///a.txt")
        #expect(CallTool.Result.resource(embedded) == .init(content: [.resource(embedded)]))
        let linked = Resource(name: "a", uri: "file:///a.txt")
        #expect(CallTool.Result.resourceLink(linked) == .init(content: [.resourceLink(linked)]))
        #expect(
            CallTool.Result.structured(["temp": 72])
                == .init(content: [], structuredContent: ["temp": 72]))
        #expect(
            try CallTool.Result.structured(Forecast(temp: 72))
                == .init(content: [], structuredContent: ["temp": 72]))

        let literalToolRes: CallTool.Result = ["Chart ready", .image(png, mimeType: "image/png")]
        #expect(literalToolRes == .init(content: [.text("Chart ready"), .image(png, mimeType: "image/png")]))
        let emptyToolRes: CallTool.Result = []
        #expect(emptyToolRes == CallTool.Result())

        // ContentBlock.textValue
        #expect(literalToolRes.content.compactMap(\.textValue) == ["Chart ready"])

        // Collection-returning Result array literals
        let echo = Tool(name: "echo", description: "Echoes", inputSchema: ["type": "object"])
        let listToolsRes: ListTools.Result = [echo]
        #expect(listToolsRes == .init(tools: [echo]))
        #expect(ListTools.Result([echo]) == listToolsRes)

        let listResourcesRes: ListResources.Result = [linked]
        #expect(listResourcesRes == .init(resources: [linked]))
        #expect(ListResources.Result([linked]) == listResourcesRes)

        let template = Resource.Template(uriTemplate: "file:///logs/{day}", name: "logs")
        let listTemplatesRes: ListResourceTemplates.Result = [template]
        #expect(listTemplatesRes == .init(templates: [template]))
        #expect(ListResourceTemplates.Result([template]) == listTemplatesRes)

        let readResourceRes: ReadResource.Result = [embedded]
        #expect(readResourceRes == .init(contents: [embedded]))
        #expect(ReadResource.Result([embedded]) == readResourceRes)

        let prompt = Prompt(name: "review")
        let listPromptsRes: ListPrompts.Result = [prompt]
        #expect(listPromptsRes == .init(prompts: [prompt]))
        #expect(ListPrompts.Result([prompt]) == listPromptsRes)

        let getPromptRes: GetPrompt.Result = [.user("Review this")]
        #expect(getPromptRes == .init(messages: [.user("Review this")]))
        #expect(GetPrompt.Result([.user("Review this")]) == getPromptRes)

        let root = Root(uri: "file:///workspace")
        let listRootsRes: ListRoots.Result = [root]
        #expect(listRootsRes == .init(roots: [root]))
        #expect(ListRoots.Result([root]) == listRootsRes)
        let emptyRootsResponse: InputResponse = .roots([])
        #expect(emptyRootsResponse == .roots(.init(roots: [])))

        let completeRes: Complete.Result = ["swift", "rust"]
        #expect(completeRes == .init(completion: .init(values: ["swift", "rust"])))
        #expect(
            Complete.Result(values: ["swift"], total: 10, hasMore: true)
                == .init(completion: .init(values: ["swift"], total: 10, hasMore: true)))

        // End-to-end server handler registration check with clean returns
        let server = Server(name: "echo", version: "1.0.0", capabilities: [.tools, .resources, .prompts, .completions])
        await server.setHandler(for: ListTools.self) { _, _ in [echo] }
        await server.setHandler(for: CallTool.self) { params, _ in
            .text(params.arguments?["text"]?.stringValue ?? "")
        }
        await server.setHandler(for: ListResources.self) { _, _ in [linked] }
        await server.setHandler(for: ReadResource.self) { _, _ in [embedded] }
        await server.setHandler(for: ListPrompts.self) { _, _ in [prompt] }
        await server.setHandler(for: GetPrompt.self) { _, _ in [.user("Hi")] }
        await server.setHandler(for: Complete.self) { _, _ in ["swift"] }
    }
}
