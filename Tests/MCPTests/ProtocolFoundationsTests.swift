import Foundation
import Testing

@testable import MCP

private func json(_ value: some Encodable) throws -> [String: Any] {
    let data = try JSONEncoder().encode(value)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func decode<T: Decodable>(_ type: T.Type, _ object: [String: Any]) throws -> T {
    try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: object))
}

@Suite("MCPError Wire Format Tests")
struct MCPErrorWireTests {
    @Test("New protocol error codes")
    func testCodes() throws {
        #expect(MCPError.headerMismatch(nil).code == -32020)
        #expect(MCPError.missingRequiredClientCapabilities(.init()).code == -32021)
        #expect(MCPError.unsupportedProtocolVersion(supported: []).code == -32022)
        #expect(MCPError.resourceNotFound(uri: "x://y").code == -32602)

        // MCPError.Code Codable encodes as a single JSON integer.
        let encoded = try JSONEncoder().encode(MCPError.Code.invalidParams)
        #expect(String(data: encoded, encoding: .utf8) == "-32602")
        #expect(try JSONDecoder().decode(MCPError.Code.self, from: encoded) == .invalidParams)

        // MCPError CustomStringConvertible formats code and errorDescription without leaking secrets or duplicating messages.
        let error = MCPError.invalidParams("missing name")
        #expect(error.description == "[-32602] Invalid params: missing name")
        #expect("\(error)" == "[-32602] Invalid params: missing name")

        let httpWrapped = MCPError.transportError(
            HTTPStatusError(statusCode: 429, headers: ["Set-Cookie": "session=secret-val"]))
        #expect(httpWrapped.description.hasPrefix("[-32001] Transport error: Too many requests"))
        #expect(httpWrapped.description.contains("Set-Cookie"))
        #expect(!httpWrapped.description.contains("secret-val"))

        let oauthWrapped = MCPError.transportError(OAuthAuthorizationError.dpopRequired)
        #expect(oauthWrapped.description == "[-32001] Transport error: \(OAuthAuthorizationError.dpopRequired.description)")

        #if HTTPClient || !canImport(FoundationNetworking)
        let urlError = URLError(
            .cannotConnectToHost,
            userInfo: [
                NSURLErrorFailingURLStringErrorKey: "https://user:secret-pass@mcp.example.com/mcp?token=secret-tok"
            ])
        let urlWrapped = MCPError.transportError(urlError)
        #expect(!urlWrapped.description.contains("secret-pass"))
        #expect(!urlWrapped.description.contains("secret-tok"))
        #endif
    }

    @Test("Resource not found carries data.uri")
    func testResourceNotFound() throws {
        let object = try json(MCPError.resourceNotFound(uri: "test://missing"))
        #expect(object["code"] as? Int == -32602)
        #expect((object["data"] as? [String: Any])?["uri"] as? String == "test://missing")

        let decoded = try decode(MCPError.self, object)
        #expect(decoded == .resourceNotFound(uri: "test://missing"))
    }

    @Test("Legacy -32002 with data.uri decodes as resource not found")
    func testLegacyResourceNotFound() throws {
        let decoded = try decode(
            MCPError.self,
            ["code": -32002, "message": "Resource not found", "data": ["uri": "a://b"]])
        guard case .resourceNotFound(let uri, _) = decoded else {
            Issue.record("Expected resourceNotFound, got \(decoded)")
            return
        }
        #expect(uri == "a://b")
    }

    @Test("Invalid params without uri stays invalid params")
    func testInvalidParamsDecode() throws {
        let decoded = try decode(
            MCPError.self, ["code": -32602, "message": "Invalid params", "data": ["detail": "bad"]])
        #expect(decoded == .invalidParams("bad"))
    }

    @Test("Unsupported protocol version round-trips supported and requested")
    func testUnsupportedProtocolVersion() throws {
        let error = MCPError.unsupportedProtocolVersion(
            supported: ["2026-07-28", "2025-11-25"], requested: "2099-01-01")
        let object = try json(error)
        let data = try #require(object["data"] as? [String: Any])
        #expect(data["supported"] as? [String] == ["2026-07-28", "2025-11-25"])
        #expect(data["requested"] as? String == "2099-01-01")
        #expect(try decode(MCPError.self, object) == error)
    }

    @Test("Missing capability carries requiredCapabilities")
    func testMissingCapability() throws {
        let required = Client.Capabilities(sampling: .init())
        let object = try json(MCPError.missingRequiredClientCapabilities(required))
        let data = try #require(object["data"] as? [String: Any])
        #expect((data["requiredCapabilities"] as? [String: Any])?["sampling"] != nil)

        guard case .missingRequiredClientCapabilities(let decoded, _) = try decode(MCPError.self, object)
        else {
            Issue.record("Expected missingRequiredClientCapabilities")
            return
        }
        #expect(decoded.sampling != nil)
    }

    @Test("Header mismatch round-trips")
    func testHeaderMismatch() throws {
        let error = MCPError.headerMismatch("Mcp-Method does not match")
        #expect(try decode(MCPError.self, json(error)) == error)
    }

    @Test("Server error keeps its message and data")
    func testServerErrorData() throws {
        let error = MCPError.serverError(code: -32010, message: "busy", data: ["retryAfter": 5])
        let object = try json(error)
        #expect(object["message"] as? String == "busy")
        #expect(try decode(MCPError.self, object) == error)
    }

    @Test("-32000 and -32001 from the wire are server errors")
    func testImplementationDefinedCodes() throws {
        for code in [-32000, -32001] {
            let decoded = try decode(MCPError.self, ["code": code, "message": "custom"])
            #expect(decoded == .serverError(code: MCPError.Code(rawValue: code), message: "custom"))
        }
    }

    @Test("An unknown error code round-trips byte for byte")
    func testUnknownCodeRoundTrip() throws {
        let wire = #"{"code":-31999,"message":"x"}"#
        let decoded = try JSONDecoder().decode(MCPError.self, from: Data(wire.utf8))
        #expect(decoded == .serverError(code: -31999, message: "x"))
        #expect(decoded.code == -31999)
        #expect(try wireString(decoded) == wire)
    }

    @Test("-32021 without readable requiredCapabilities keeps its data")
    func testMissingCapabilitiesWithoutPayload() throws {
        let bare = try decode(MCPError.self, ["code": -32021, "message": "Needs sampling"])
        #expect(bare == .serverError(code: -32021, message: "Needs sampling"))
        #expect(bare.code == -32021)

        let malformed = try decode(
            MCPError.self,
            ["code": -32021, "message": "Needs sampling", "data": ["requiredCapabilities": "sampling"]])
        #expect(
            malformed
                == .serverError(code: -32021, message: "Needs sampling", data: ["requiredCapabilities": "sampling"]))

        let readable = try decode(
            MCPError.self,
            ["code": -32021, "message": "Needs sampling", "data": ["requiredCapabilities": ["sampling": [String: Any]()]]])
        #expect(readable == .missingRequiredClientCapabilities(.init(sampling: .init()), message: "Needs sampling"))
    }

    @Test("URL elicitation required round-trips")
    func testURLElicitationRequired() throws {
        let error = MCPError.urlElicitationRequired(
            message: "Sign in",
            elicitations: [.init(elicitationID: "e1", url: "https://example.com", message: "m")])
        #expect(try decode(MCPError.self, json(error)) == error)

        let empty = try decode(
            MCPError.self, ["code": -32042, "message": "Sign in", "data": ["elicitations": [Any]()]])
        #expect(empty == .urlElicitationRequired(message: "Sign in", elicitations: []))
    }

    @Test("URLElicitationInfo encodes wire keys with mode url and round-trips")
    func testURLElicitationInfoWireGolden() throws {
        let info = URLElicitationInfo(elicitationID: "e", url: "u", message: "m")
        let wire = try wireString(info)
        #expect(wire == #"{"elicitationId":"e","message":"m","mode":"url","url":"u"}"#)
        let decoded = try JSONDecoder().decode(URLElicitationInfo.self, from: Data(wire.utf8))
        #expect(decoded == info)
        #expect(decoded.elicitationID == "e")
    }

    @Test("-32042 without an elicitations array keeps its data")
    func testURLElicitationWithoutArray() throws {
        let bare = try decode(MCPError.self, ["code": -32042, "message": "Sign in"])
        #expect(bare == .serverError(code: -32042, message: "Sign in"))

        let challenges: Value = ["challenges": ["scheme": "Bearer"]]
        let withoutElicitations = try decode(
            MCPError.self,
            ["code": -32042, "message": "Sign in", "data": ["challenges": ["scheme": "Bearer"]]])
        #expect(withoutElicitations == .serverError(
            code: -32042, message: "Sign in", data: challenges))

        let invalidArray: Value = ["elicitations": "unexpected", "challenges": ["scheme": "Bearer"]]
        let malformed = try decode(
            MCPError.self,
            ["code": -32042, "message": "Sign in",
             "data": ["elicitations": "unexpected", "challenges": ["scheme": "Bearer"]]])
        #expect(malformed == .serverError(code: -32042, message: "Sign in", data: invalidArray))

        let encoded = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(malformed))
        expectWire(encoded, matches: [
            "code": -32042, "message": "Sign in", "data": invalidArray,
        ])
    }

    @Test("-32042 with an undecodable elicitation keeps its data")
    func testURLElicitationWithInvalidItem() throws {
        let valid: Value = ["mode": "url", "elicitationId": "e1",
                            "url": "https://example.com", "message": "Continue"]
        let invalid: Value = ["elicitationId": "e2", "url": "https://example.com"]
        for items in [[Value.int(42)], [valid, invalid]] {
            let data: Value = ["elicitations": .array(items)]
            let error = try decode(MCPError.self, [
                "code": -32042, "message": "Sign in", "data": try json(data),
            ])
            #expect(error == .serverError(code: -32042, message: "Sign in", data: data))
            let encoded = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(error))
            expectWire(encoded, matches: ["code": -32042, "message": "Sign in", "data": data])
        }
    }

    @Test("-32042 with other data beside valid elicitations keeps its data")
    func testURLElicitationWithAdditionalData() throws {
        let item: Value = ["mode": "url", "elicitationId": "e1",
                           "url": "https://example.com", "message": "Continue"]
        let data: Value = ["elicitations": .array([item]), "challenges": ["scheme": "Bearer"]]
        let error = try decode(MCPError.self, [
            "code": -32042, "message": "Sign in", "data": try json(data),
        ])
        #expect(error == .serverError(code: -32042, message: "Sign in", data: data))
        let encoded = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(error))
        expectWire(encoded, matches: ["code": -32042, "message": "Sign in", "data": data])
    }

    @Test("-32042 with an extra elicitation field keeps its data")
    func testURLElicitationWithAdditionalItemField() throws {
        let item: Value = ["mode": "url", "elicitationId": "e1", "url": "https://example.com",
                           "message": "Continue", "extra": "value"]
        let data: Value = ["elicitations": .array([item])]
        let error = try decode(MCPError.self, [
            "code": -32042, "message": "Sign in", "data": try json(data),
        ])
        #expect(error == .serverError(code: -32042, message: "Sign in", data: data))
        let encoded = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(error))
        expectWire(encoded, matches: ["code": -32042, "message": "Sign in", "data": data])
    }

    @Test("URL elicitation metadata stays available through the error code")
    func testURLElicitationWithMetadata() throws {
        let item: Value = [
            "mode": "url", "elicitationId": "e1", "url": "https://example.com/connect",
            "message": "Continue", "_meta": [:],
        ]
        for data: Value in [
            ["elicitations": .array([item])],
            ["elicitations": .array([item]), "_meta": ["source": "test"]],
        ] {
            let error = try decode(MCPError.self, [
                "code": -32042, "message": "Sign in", "data": try json(data),
            ])
            #expect(error == .serverError(code: -32042, message: "Sign in", data: data))
            #expect(error.code == .urlElicitationRequired)
            #expect(error.recoverySuggestion == "Visit https://example.com/connect to complete the required authentication or input")
            let encoded = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(error))
            expectWire(encoded, matches: ["code": -32042, "message": "Sign in", "data": data])
        }
    }

    @Test("-32042 with form mode is not treated as a URL elicitation")
    func testURLElicitationWithFormMode() throws {
        let item: Value = ["mode": "form", "elicitationId": "e1",
                           "url": "https://example.com", "message": "Continue"]
        let data: Value = ["elicitations": .array([item])]
        let error = try decode(MCPError.self, [
            "code": -32042, "message": "Sign in", "data": try json(data),
        ])
        #expect(error == .serverError(code: .urlElicitationRequired, message: "Sign in", data: data))
        #expect(error.code == .urlElicitationRequired)
        #expect(error.data == data)
        #expect(error.recoverySuggestion == "Complete the required URL-based elicitation")
        let encoded = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(error))
        expectWire(encoded, matches: ["code": -32042, "message": "Sign in", "data": data])
    }

    @Test(
        "Errors round-trip with and without a detail",
        arguments: [
            MCPError.parseError(nil), .parseError("x"), .invalidRequest(nil), .invalidRequest("x"),
            .methodNotFound(nil), .methodNotFound("x"), .invalidParams(nil), .invalidParams("x"),
            .internalError(nil), .internalError("x"),
            .headerMismatch(nil), .headerMismatch("x"), .resourceNotFound(uri: "a://b"),
            .resourceNotFound(uri: "a://b", message: "Gone"),
            .missingRequiredClientCapabilities(.init(sampling: .init())),
            .missingRequiredClientCapabilities(.init(), message: "Needs sampling"),
        ])
    func testRoundTrip(error: MCPError) throws {
        let decoded = try decode(MCPError.self, json(error))
        #expect(decoded == error)
        #expect(decoded.errorDescription == error.errorDescription)
    }

    @Test("A peer message without data.detail is not repeated in the description")
    func testPeerMessageWithoutDetail() throws {
        let bare = try decode(MCPError.self, ["code": -32601, "message": "Method not found"])
        #expect(bare == .methodNotFound(nil))

        let prefixed = try decode(MCPError.self, ["code": -32601, "message": "Method not found: x/y"])
        #expect(prefixed == .methodNotFound("x/y"))
        #expect(prefixed.errorDescription == "Method not found: x/y")

        let custom = try decode(MCPError.self, ["code": -32601, "message": "Unknown method x/y"])
        #expect(custom == .methodNotFound("Unknown method x/y"))

        let internalError = try decode(MCPError.self, ["code": -32603, "message": "Internal error: boom"])
        #expect(internalError == .internalError("boom"))
        #expect(internalError.errorDescription == "Internal error: boom")
    }

    @Test("Error data sends data: URL strings as given")
    func testErrorDataKeepsDataURLStrings() throws {
        let uri = "data:,abc"
        let missing = MCPError.missingRequiredClientCapabilities(
            .init(experimental: ["x": .string(uri)]))
        let required = try #require(
            (json(missing)["data"] as? [String: Any])?["requiredCapabilities"] as? [String: Any])
        #expect((required["experimental"] as? [String: Any])?["x"] as? String == uri)

        let elicitation = MCPError.urlElicitationRequired(
            message: "m", elicitations: [.init(elicitationID: "e", url: uri, message: "m")])
        let items = try #require(
            (json(elicitation)["data"] as? [String: Any])?["elicitations"] as? [[String: Any]])
        #expect(items.first?["url"] as? String == uri)
    }

    @Test("Server error data keeps data: URL strings")
    func testServerErrorDataURL() throws {
        let error = try JSONDecoder().decode(
            MCPError.self,
            from: Data(#"{"code":-32010,"message":"m","data":{"u":"data:,hi"}}"#.utf8))
        #expect(error == .serverError(code: -32010, message: "m", data: ["u": "data:,hi"]))
        #expect(error.data == ["u": .string("data:,hi")])
        #expect(try wireString(error) == #"{"code":-32010,"data":{"u":"data:,hi"},"message":"m"}"#)
    }

    @Test("Lifecycle error cases have code -32603, nil data, descriptions, distinctness, and match Code.internalError")
    func testLifecycleErrorCases() {
        let cases: [MCPError] = [.notConnected, .alreadyConnected, .requestFinished]

        for error in cases {
            #expect(error.code == .internalError)
            #expect(error.code == -32603)
            #expect(error.data == nil)
            #expect(error.errorDescription?.isEmpty == false)

            var matched = false
            do {
                throw error
            } catch MCPError.Code.internalError {
                matched = true
            } catch {
                Issue.record("Expected MCPError.Code.internalError to match \(error)")
            }
            #expect(matched)
        }

        #expect(MCPError.notConnected == .notConnected)
        #expect(MCPError.alreadyConnected == .alreadyConnected)
        #expect(MCPError.requestFinished == .requestFinished)

        let distinct: [MCPError] = [
            .notConnected,
            .alreadyConnected,
            .requestFinished,
            .internalError(nil),
            .connectionClosed,
        ]
        #expect(Set(distinct).count == distinct.count)
        for i in distinct.indices {
            for j in distinct.indices where i != j {
                #expect(distinct[i] != distinct[j])
            }
        }
    }
}

@Suite("Envelope _meta Tests")
struct EnvelopeMetaTests {
    @Test("Request _meta is sent as params._meta")
    func testRequestMetaEncoded() throws {
        var meta = Metadata()
        meta.protocolVersion = Version.v2026_07_28
        let request = ListTools.request(.init(), meta: meta)

        let params = try #require(try json(request)["params"] as? [String: Any])
        let encodedMeta = try #require(params["_meta"] as? [String: Any])
        #expect(encodedMeta[MetaKey.protocolVersion] as? String == Version.v2026_07_28)
    }

    @Test("Empty parameters with _meta encode as an object")
    func testEmptyParamsWithMeta() throws {
        let request = Ping.request(meta: Metadata(fields: ["k": "v"]))
        let params = try #require(try json(request)["params"] as? [String: Any])
        #expect((params["_meta"] as? [String: Any])?["k"] as? String == "v")
    }

    @Test("Parameter-level _meta wins on conflict and keys are merged")
    func testMetaMerge() throws {
        let params = CallTool.Parameters(
            name: "t", meta: Metadata(fields: ["shared": "params", "own": 1]))
        let request = CallTool.request(
            params, meta: Metadata(fields: ["shared": "request", "extra": true]))

        let encoded = try #require(try json(request)["params"] as? [String: Any])
        let meta = try #require(encoded["_meta"] as? [String: Any])
        #expect(meta["shared"] as? String == "params")
        #expect(meta["own"] as? Int == 1)
        #expect(meta["extra"] as? Bool == true)
    }

    @Test("Decoding fills request _meta from params")
    func testRequestMetaDecoded() throws {
        let decoded = try decode(
            Request<ListTools>.self,
            [
                "jsonrpc": "2.0", "id": 1, "method": "tools/list",
                "params": ["_meta": [MetaKey.logLevel: "warning"]],
            ])
        #expect(decoded.meta?.logLevel == .warning)

        let bare = try decode(
            Request<ListTools>.self, ["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        #expect(bare.meta == nil)
    }

    @Test("Notification _meta round-trips")
    func testNotificationMeta() throws {
        var message = ToolListChangedNotification.message()
        message.meta = Metadata(fields: [MetaKey.subscriptionID: 7])
        let params = try #require(try json(message)["params"] as? [String: Any])
        #expect((params["_meta"] as? [String: Any])?[MetaKey.subscriptionID] as? Int == 7)

        let decoded = try JSONDecoder().decode(
            Message<ToolListChangedNotification>.self, from: JSONEncoder().encode(message))
        #expect(decoded.meta?[MetaKey.subscriptionID] == 7)
    }

    @Test("Strings that look like data URLs are sent as given when _meta is merged")
    func testDataURLStringsSurviveMetaMerge() throws {
        let uri = "data:text/plain,hello%20world"
        let request = ReadResource.request(
            .init(uri: uri), meta: Metadata(fields: [MetaKey.protocolVersion: "2026-07-28"]))
        let params = try #require(try json(request)["params"] as? [String: Any])
        #expect(params["uri"] as? String == uri)
        #expect((params["_meta"] as? [String: Any])?[MetaKey.protocolVersion] as? String == "2026-07-28")

        let base64 = "data:image/png;base64,iVBORw0KGgo="
        let call = CallTool.request(
            .init(name: "t", arguments: ["image": .string(base64)]),
            meta: Metadata(fields: ["k": "v"]))
        let callParams = try #require(try json(call)["params"] as? [String: Any])
        #expect((callParams["arguments"] as? [String: Any])?["image"] as? String == base64)
    }

    @Test("Type-erased requests and responses keep data: URL strings")
    func testTypeErasedHopsKeepDataURLStrings() throws {
        let uri = "data:,abc"
        let request = try AnyRequest(ReadResource.request(.init(uri: uri)))
        #expect((try json(request)["params"] as? [String: Any])?["uri"] as? String == uri)

        let response = try AnyResponse(
            CallTool.response(id: 1, result: .init(content: [.text("data:,hello")])))
        let content = (try json(response)["result"] as? [String: Any])?["content"] as? [[String: Any]]
        #expect(content?.first?["text"] as? String == "data:,hello")
    }

    @Test("A Value result keeps data: URL strings for the caller")
    func testPendingValueResult() async throws {
        let result: Value = try await withCheckedThrowingContinuation { continuation in
            AnyPendingRequest(PendingRequest<Value>(continuation: continuation))
                .resume(returning: Value.object(["u": .string("data:,hi")]))
        }
        #expect(result == ["u": .string("data:,hi")])
    }

    @Test("Typed _meta accessors")
    func testMetaAccessors() throws {
        var meta = Metadata()
        meta.clientCapabilities = Client.Capabilities(roots: .init(listChanged: true))
        meta.clientInfo = Implementation(name: "c", version: "1")
        meta.serverInfo = Implementation(name: "s", version: "2")
        meta.logLevel = .error

        let decoded = try JSONDecoder().decode(Metadata.self, from: JSONEncoder().encode(meta))
        #expect(decoded.clientCapabilities?.roots?.listChanged == true)
        #expect(decoded.clientInfo?.name == "c")
        #expect(decoded.serverInfo?.version == "2")
        #expect(decoded.logLevel == .error)

        meta.clientInfo = Implementation(name: "c", version: "1", icons: [Icon(src: "data:,abc")])
        let info = try #require(json(meta)[MetaKey.clientInfo] as? [String: Any])
        #expect((info["icons"] as? [[String: Any]])?.first?["src"] as? String == "data:,abc")

        meta.clientInfo = nil
        #expect(meta[MetaKey.clientInfo] == nil)
        #expect(Metadata(fields: [MetaKey.clientCapabilities: "bad"]).clientCapabilities == nil)
    }
}

@Suite("Capability Extensions Tests")
struct CapabilityExtensionsTests {
    @Test("Server capabilities encode extensions and experimental")
    func testServerExtensions() throws {
        let capabilities = Server.Capabilities(
            tools: .init(),
            experimental: ["feature": ["enabled": true]],
            extensions: ["io.modelcontextprotocol/tasks": [:]])
        let object = try json(capabilities)
        #expect((object["extensions"] as? [String: Any])?["io.modelcontextprotocol/tasks"] != nil)
        #expect(try JSONDecoder().decode(Server.Capabilities.self, from: JSONEncoder().encode(capabilities)) == capabilities)
    }

    @Test("Client capabilities accept object-valued experimental entries")
    func testClientExperimentalObjects() throws {
        let decoded = try decode(
            Client.Capabilities.self,
            ["experimental": ["x": ["nested": 1]], "extensions": ["ext/a": ["v": 2]]])
        #expect(decoded.experimental?["x"]?.objectValue?["nested"] == 1)
        #expect(decoded.extensions?["ext/a"]?.objectValue?["v"] == 2)
    }
}

@Suite("Result Type and Cache Hint Tests")
struct ResultTypeAndCacheTests {
    @Test("Cache hints are omitted when unset")
    func testCacheHintsOmitted() throws {
        let object = try json(ListTools.Result(tools: []))
        #expect(object["ttlMs"] == nil)
        #expect(object["cacheScope"] == nil)
    }

    @Test("Cache hints round-trip on every cacheable result")
    func testCacheHintsRoundTrip() throws {
        let tools = ListTools.Result(tools: [], timeToLive: .seconds(60), cacheScope: .public)
        #expect(try JSONDecoder().decode(ListTools.Result.self, from: JSONEncoder().encode(tools)) == tools)
        let object = try json(tools)
        #expect(object["ttlMs"] as? Int == 60_000)
        #expect(object["cacheScope"] as? String == "public")

        let prompts = ListPrompts.Result(prompts: [], timeToLive: .zero, cacheScope: .private)
        #expect(try JSONDecoder().decode(ListPrompts.Result.self, from: JSONEncoder().encode(prompts)) == prompts)
        let resources = ListResources.Result(resources: [], timeToLive: .milliseconds(1), cacheScope: .private)
        #expect(try JSONDecoder().decode(ListResources.Result.self, from: JSONEncoder().encode(resources)) == resources)
        let templates = ListResourceTemplates.Result(templates: [], timeToLive: .milliseconds(2), cacheScope: .public)
        #expect(
            try JSONDecoder().decode(ListResourceTemplates.Result.self, from: JSONEncoder().encode(templates))
                == templates)
        let read = ReadResource.Result(contents: [], timeToLive: .milliseconds(3), cacheScope: .private)
        #expect(try JSONDecoder().decode(ReadResource.Result.self, from: JSONEncoder().encode(read)) == read)
    }

    @Test("Unknown cache scopes and out-of-range TTLs do not fail a result")
    func testLenientCacheHints() throws {
        let unknown = try decode(ListTools.Result.self, ["tools": [], "cacheScope": "team", "ttlMs": 1500.9])
        #expect(unknown.cacheScope == CacheScope(rawValue: "team"))
        #expect(unknown.timeToLive == .milliseconds(1500))

        for bad: Any in [-5, "soon", 1e300, ["x": 1]] {
            let result = try decode(ListTools.Result.self, ["tools": [], "ttlMs": bad, "cacheScope": 3])
            #expect(result.timeToLive == nil)
            #expect(result.cacheScope == nil)
        }
        #expect(CacheScope.public.rawValue == "public")
        #expect(CacheScope.private == "private")
    }

    @Test("Result type defaults to complete")
    func testResultType() throws {
        #expect(Value.object([:]).resultType == .complete)
        #expect(Value.object(["resultType": "input_required"]).resultType == .inputRequired)
        #expect(try JSONDecoder().decode(ResultType.self, from: JSONEncoder().encode(ResultType.inputRequired)) == .inputRequired)
        #expect(ResultType.complete.rawValue == "complete")
    }

    @Test("Millisecond fields decode leniently on every result", arguments: millisecondCases)
    func testMillisecondsOnEveryResult(literal: String, expected: Int?) throws {
        let skill = Skill(
            uri: "skill://a/SKILL.md", frontmatter: ["name": "a", "description": "d"], resources: .dynamic)
        let results: [any Codable & CacheableResult] = [
            ListTools.Result(tools: []),
            ListPrompts.Result(prompts: []),
            ListResources.Result(resources: []),
            ListResourceTemplates.Result(templates: []),
            ReadResource.Result(contents: []),
            DiscoverServer.Result(supportedVersions: [Version.v2026_07_28], capabilities: .init()),
            ListSkills.Result(skills: [skill]),
            GetSkill.Result(skill: skill),
        ]
        let expectedDuration = expected.map { Duration.milliseconds($0) }
        for result in results {
            #expect(try cacheTTL(of: result, member: #""ttlMs":\#(literal)"#) == expectedDuration, "\(type(of: result))")
            #expect(try cacheTTL(of: result, member: nil) == nil, "\(type(of: result))")
        }
    }

    @Test("Cache hints encode as integers")
    func testCacheHintsEncodeAsIntegers() throws {
        #expect(
            try wireString(ListTools.Result(tools: [], timeToLive: .zero, cacheScope: .private))
                == #"{"cacheScope":"private","tools":[],"ttlMs":0}"#)
        #expect(
            try wireString(ListTools.Result(tools: [], timeToLive: .seconds(60), cacheScope: .public))
                == #"{"cacheScope":"public","tools":[],"ttlMs":60000}"#)
        #expect(
            try wireString(ListTools.Result(tools: [], timeToLive: .microseconds(500)))
                == #"{"tools":[],"ttlMs":1}"#)
        #expect(try wireString(ListTools.Result(tools: [])) == #"{"tools":[]}"#)
        let negative = try JSONDecoder().decode(ListTools.Result.self, from: Data(#"{"tools":[],"ttlMs":-5}"#.utf8))
        #expect(negative.timeToLive == nil)
        #expect(try wireString(TaskMetadata(timeToLive: .milliseconds(1500))) == #"{"ttl":1500}"#)
    }

    @Test("A configured cache hint keeps its keys")
    func testConfiguredCacheHintKeys() throws {
        #expect(try wireString(CacheHint(timeToLive: .seconds(60), scope: .public)) == #"{"scope":"public","ttlMs":60000}"#)
        let saved = #"{"strict":false,"cacheHints":{"tools/list":{"ttlMs":1500,"scope":"public"}}}"#
        let configuration = try JSONDecoder().decode(Server.Configuration.self, from: Data(saved.utf8))
        #expect(configuration.cacheHints == [ListTools.name: CacheHint(timeToLive: .milliseconds(1500), scope: .public)])
        #expect(try wireString(configuration).contains(#""cacheHints":{"tools/list":{"scope":"public","ttlMs":1500}}"#))
        #expect(try wireString(configuration).contains(#""defaultCacheHint":{"scope":"private","ttlMs":0}"#))

        let customDefault = Server.Configuration(defaultCacheHint: .init(timeToLive: .seconds(30), scope: .public))
        #expect(try wireString(customDefault).contains(#""defaultCacheHint":{"scope":"public","ttlMs":30000}"#))
    }

    @Test(
        "Durations convert to whole milliseconds",
        arguments: [
            (Duration.zero, 0), (.milliseconds(1500), 1500), (.microseconds(1500), 1), (.microseconds(1), 1),
            (.nanoseconds(1), 1), (.seconds(1) + .nanoseconds(999_999), 1000), (.milliseconds(-5), 0),
            (.nanoseconds(-1), 0), (.seconds(-1), 0), (.seconds(Int64.max), Int.max), (.milliseconds(Int.max), Int.max),
            (Duration(secondsComponent: Int64.max / 1000, attosecondsComponent: 808_000_000_000_000_000), Int.max),
        ])
    func testWholeMilliseconds(duration: Duration, expected: Int) {
        #expect(duration.wholeMilliseconds == expected)
    }

    @Test("Milliseconds from the wire become durations")
    func testDurationFromMilliseconds() {
        #expect(Duration(wireMilliseconds: 0) == .zero)
        #expect(Duration(wireMilliseconds: 1500) == .milliseconds(1500))
        #expect(Duration(wireMilliseconds: Int.max).wholeMilliseconds == Int.max)
    }

    @Test("The Duration helpers write integers or null")
    func testDurationHelpers() throws {
        #expect(try wireString(DurationProbe(.milliseconds(1.5))) == #"{"t":1}"#)
        #expect(try wireString(DurationProbe(.milliseconds(1.5), nullWhenAbsent: true)) == #"{"t":1}"#)
        #expect(try wireString(DurationProbe(nil)) == "{}")
        #expect(try wireString(DurationProbe(nil, nullWhenAbsent: true)) == #"{"t":null}"#)
        #expect(try wireString(DurationProbe(.seconds(-1))) == #"{"t":0}"#)
        #expect(try wireString(DurationProbe(.seconds(-1), nullWhenAbsent: true)) == #"{"t":0}"#)
        #expect(try wireString(DurationProbe(.seconds(Int64.max))) == #"{"t":\#(Int.max)}"#)

        let decoder = JSONDecoder()
        #expect(try decoder.decode(DurationProbe.self, from: Data(#"{"t":1500.9}"#.utf8)).t == .milliseconds(1500))
        #expect(try decoder.decode(DurationProbe.self, from: Data(#"{"t":0.4}"#.utf8)).t == .zero)
        #expect(try decoder.decode(DurationProbe.self, from: Data(#"{"t":-1}"#.utf8)).t == nil)
        #expect(try decoder.decode(DurationProbe.self, from: Data(#"{"t":null}"#.utf8)).t == nil)
        #expect(try decoder.decode(DurationProbe.self, from: Data("{}".utf8)).t == nil)
    }

    // The watchOS simulator is 64-bit, so a 32-bit `Int` is compiled (arm64_32
    // device build) but never run: `Int32` stands in for it.
    @Test(
        "Milliseconds past a 32-bit integer saturate it instead of reading as absent",
        arguments: [
            ("1500", 1500), ("1500.9", 1500), ("2147483647", .max), ("2147483648", .max), ("3000000000", .max),
            ("3e9", .max), ("3000000000.5", .max), (String(Int64.max), .max), ("-1", nil), ("1e300", nil),
            (String(UInt64(Int64.max) + 1), nil),
        ] as [(String, Int32?)])
    func testMillisecondsSaturate32Bits(json: String, expected: Int32?) throws {
        let probe = try JSONDecoder().decode(Int32MillisecondsProbe.self, from: Data(#"{"t":\#(json)}"#.utf8))
        #expect(probe.t == expected)
    }
}

/// Millisecond values a peer may send, as JSON literals, with what the SDK
/// reads: whole milliseconds, a fractional value rounded down, a value past
/// `Int.max` (only on 32-bit platforms) clamped to it, and `nil` for anything
/// that is not a non-negative number in `Int64`'s range.
let millisecondCases: [(String, Int?)] = [
    ("0", 0), ("1500", 1500), ("1500.9", 1500), ("0.4", 0), ("1.0", 1), ("1e3", 1000), ("60000.0", 60000),
    (String(Int.max), Int.max), ("3000000000", Int(clamping: 3_000_000_000 as Int64)),
    (String(Int64.max), Int(clamping: Int64.max)), ("-1", nil), ("-0.5", nil), ("1e300", nil),
    (String(UInt64(Int64.max) + 1), nil), (#""5""#, nil), ("null", nil), ("true", nil), ("{}", nil),
]

/// The `timeToLive` that `result` decodes to with `member` added to its JSON, or
/// with no `ttlMs` when `member` is `nil`.
private func cacheTTL<Result: Codable & CacheableResult>(of result: Result, member: String?) throws -> Duration? {
    var json = try wireString(result)
    if let member { json = "{\(member)," + json.dropFirst() }
    return try JSONDecoder().decode(Result.self, from: Data(json.utf8)).timeToLive
}

/// Milliseconds under `t` read as an `Int32`, as `Int` reads on 32-bit platforms.
private struct Int32MillisecondsProbe: Decodable {
    var t: Int32?

    private enum CodingKeys: String, CodingKey {
        case t
    }

    init(from decoder: Decoder) throws {
        t = try decoder.container(keyedBy: CodingKeys.self).decodeMilliseconds(Int32.self, forKey: .t)
    }
}

/// One duration coded through the millisecond layer under `t`.
private struct DurationProbe: Codable {
    var t: Duration?
    var nullWhenAbsent = false

    init(_ t: Duration?, nullWhenAbsent: Bool = false) {
        self.t = t
        self.nullWhenAbsent = nullWhenAbsent
    }

    private enum CodingKeys: String, CodingKey {
        case t
    }

    init(from decoder: Decoder) throws {
        t = try decoder.container(keyedBy: CodingKeys.self).decodeDuration(forKey: .t)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if nullWhenAbsent {
            try container.encodeMillisecondsOrNull(t, forKey: .t)
        } else {
            try container.encodeMilliseconds(t, forKey: .t)
        }
    }
}

@Suite("Icon Tests")
struct IconTests {
    @Test("An icon with an unknown theme preserves it and round-trips losslessly")
    func unknownTheme() throws {
        let icon = try decode(
            Icon.self, ["src": "https://example.com/i.png", "sizes": ["48x48"], "theme": "high-contrast"])
        #expect(icon == Icon(src: "https://example.com/i.png", sizes: ["48x48"], theme: "high-contrast"))
        #expect(icon.theme?.rawValue == "high-contrast")
        #expect(icon.theme?.description == "high-contrast")
        let encoded = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(icon))
        #expect(encoded == ["src": "https://example.com/i.png", "sizes": ["48x48"], "theme": "high-contrast"])
    }

    @Test("tools/list with an unknown icon theme decodes every tool and preserves unknown themes")
    func listWithUnknownTheme() throws {
        let data = Data(
            #"""
            {"tools":[
              {"name":"a","inputSchema":{"type":"object"},
               "icons":[{"src":"https://example.com/a.png","theme":"high-contrast"}]},
              {"name":"b","inputSchema":{"type":"object"},
               "icons":[{"src":"https://example.com/b.png","theme":"dark"}]}
            ]}
            """#.utf8)
        let result = try JSONDecoder().decode(ListTools.Result.self, from: data)
        #expect(result.tools.map(\.name) == ["a", "b"])
        #expect(result.tools.first?.icons == [Icon(src: "https://example.com/a.png", theme: "high-contrast")])
        #expect(result.tools.last?.icons == [Icon(src: "https://example.com/b.png", theme: .dark)])
    }

    @Test("An icon theme that isn't a string fails")
    func nonStringTheme() {
        #expect(throws: DecodingError.self) {
            try decode(Icon.self, ["src": "https://example.com/i.png", "theme": 1])
        }
    }

    @Test("An icon encodes its theme")
    func encodesTheme() throws {
        let icon = Icon(src: "https://example.com/i.png", mimeType: "image/png", theme: .dark)
        expectWire(
            try Value(encoding: icon),
            matches: ["src": "https://example.com/i.png", "mimeType": "image/png", "theme": "dark"])
        expectWireLacks(try Value(encoding: Icon(src: "https://example.com/i.png")), "theme", "mimeType", "sizes")
    }
}

private enum QualifiedPing: MCP.Method {
    static let name = "test/qualifiedPing"
}

private enum QualifiedNote: MCP.Notification {
    static let name = "notifications/test/qualified"
}

@Suite("Qualified Protocol Names")
struct QualifiedProtocolNamesTests {
    @Test("Qualified MCP names compile next to Foundation")
    func qualifiedNamesCompileNextToFoundation() throws {
        let request = QualifiedPing.request(id: .string("1"))
        let requestWire = try wireString(request)
        #expect(requestWire == #"{"id":"1","jsonrpc":"2.0","method":"test/qualifiedPing","params":{}}"#)
        let decodedRequest = try JSONDecoder().decode(Request<QualifiedPing>.self, from: Data(requestWire.utf8))
        #expect(decodedRequest == request)

        let message = QualifiedNote.message()
        let messageWire = try wireString(message)
        #expect(messageWire == #"{"jsonrpc":"2.0","method":"notifications/test/qualified"}"#)
        let decodedMessage = try JSONDecoder().decode(Message<QualifiedNote>.self, from: Data(messageWire.utf8))
        #expect(decodedMessage == message)

        #expect(Foundation.Notification(name: .init("x")).name.rawValue == "x")
    }

    @Test("DiscoverServer request encodes empty params and decodes without params")
    func serverDiscoverEmptyParams() throws {
        let request = DiscoverServer.request(.init(), id: .string("1"))
        let wire = try wireString(request)
        #expect(wire == #"{"id":"1","jsonrpc":"2.0","method":"server/discover","params":{}}"#)

        let withoutParams = Data(#"{"jsonrpc":"2.0","id":"1","method":"server/discover"}"#.utf8)
        let decoded = try JSONDecoder().decode(Request<DiscoverServer>.self, from: withoutParams)
        #expect(decoded == request)
    }
}

@Suite("Acronym Wire Key Goldens")
struct AcronymWireKeyGoldenTests {
    @Test("Renamed acronym properties keep their wire JSON keys")
    func renamedAcronymPropertiesKeepWireKeys() throws {
        let implementation = Implementation(name: "c", version: "1", websiteURL: "https://example.com")
        let implementationWire = try wireString(implementation)
        #expect(implementationWire == #"{"name":"c","version":"1","websiteUrl":"https://example.com"}"#)
        #expect(try JSONDecoder().decode(Implementation.self, from: Data(implementationWire.utf8)) == implementation)

        let toolResult = Sampling.ToolResultContent(toolUseID: "tu-1", content: [])
        let toolResultWire = try wireString(toolResult)
        #expect(toolResultWire == #"{"content":[],"toolUseId":"tu-1"}"#)
        #expect(try JSONDecoder().decode(Sampling.ToolResultContent.self, from: Data(toolResultWire.utf8)) == toolResult)

        let urlParams = CreateElicitation.Parameters.URLMode(
            message: "m", url: "https://example.com", elicitationID: "e-1")
        let urlParamsWire = try wireString(urlParams)
        #expect(urlParamsWire == #"{"elicitationId":"e-1","message":"m","mode":"url","url":"https://example.com"}"#)
        #expect(
            try JSONDecoder().decode(CreateElicitation.Parameters.URLMode.self, from: Data(urlParamsWire.utf8))
                == urlParams)

        let complete = ElicitationCompleteNotification.Parameters(elicitationID: "e-1")
        let completeWire = try wireString(complete)
        #expect(completeWire == #"{"elicitationId":"e-1"}"#)
        #expect(
            try JSONDecoder().decode(
                ElicitationCompleteNotification.Parameters.self, from: Data(completeWire.utf8)) == complete)

        let cancelled = CancelledNotification.Parameters(requestID: .string("r-1"))
        let cancelledWire = try wireString(cancelled)
        #expect(cancelledWire == #"{"requestId":"r-1"}"#)
        #expect(
            try JSONDecoder().decode(CancelledNotification.Parameters.self, from: Data(cancelledWire.utf8))
                == cancelled)

        let getTask = GetTask.Parameters(taskID: "t-1")
        let getTaskWire = try wireString(getTask)
        #expect(getTaskWire == #"{"taskId":"t-1"}"#)
        #expect(try JSONDecoder().decode(GetTask.Parameters.self, from: Data(getTaskWire.utf8)) == getTask)

        let filter = SubscriptionFilter(taskIDs: ["t-1"])
        let filterWire = try wireString(filter)
        #expect(filterWire == #"{"taskIds":["t-1"]}"#)
        #expect(try JSONDecoder().decode(SubscriptionFilter.self, from: Data(filterWire.utf8)) == filter)

        let toolUI = UIToolMetadata(resourceURI: "ui://v")
        let toolUIWire = try wireString(toolUI)
        #expect(toolUIWire == #"{"resourceUri":"ui://v"}"#)
        #expect(try JSONDecoder().decode(UIToolMetadata.self, from: Data(toolUIWire.utf8)) == toolUI)

        let csp = UIResourceMetadata.CSP(baseURIDomains: ["https://example.com"])
        let cspWire = try wireString(csp)
        #expect(cspWire == #"{"baseUriDomains":["https://example.com"]}"#)
        #expect(try JSONDecoder().decode(UIResourceMetadata.CSP.self, from: Data(cspWire.utf8)) == csp)
    }
}
