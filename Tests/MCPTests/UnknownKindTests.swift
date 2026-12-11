import Foundation
import Testing

@testable import MCP

/// Decodes `json` as `T`, and returns `T` with its encoding as a `Value`.
private func roundTrip<T: Codable>(_ type: T.Type, _ json: String) throws -> (T, Value) {
    let decoded = try JSONDecoder().decode(T.self, from: Data(json.utf8))
    let encoded = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(decoded))
    return (decoded, encoded)
}

private func value(_ json: String) throws -> Value {
    try JSONDecoder().decode(Value.self, from: Data(json.utf8))
}

@Suite("Unknown kinds")
struct UnknownKindTests {
    private let block = #"{"type":"hologram","uri":"holo://1","frames":[1,2],"_meta":{"k":"v"}}"#

    @Test("A tool content block of an unknown type is kept and encodes back to the same value")
    func toolContent() throws {
        let (content, encoded) = try roundTrip(Tool.Content.self, block)
        guard case .unknown(let type, let body) = content else {
            Issue.record("Expected an unknown block, got \(content)")
            return
        }
        #expect(type == "hologram")
        #expect(body == (try value(block)))
        #expect(encoded == (try value(block)))
    }

    @Test("An unknown block does not fail the result that carries it")
    func callToolResult() throws {
        let json = #"{"content":[{"type":"text","text":"hi"},\#(block)]}"#
        let (result, _) = try roundTrip(CallTool.Result.self, json)
        #expect(result.content.count == 2)
        #expect(result.content.last == .unknown(type: "hologram", try value(block)))
    }

    @Test("A constructed unknown block is encoded with its type")
    func constructedBlock() throws {
        let content = Tool.Content.unknown(type: "hologram", ["uri": "holo://1"])
        let encoded = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(content))
        #expect(encoded == ["type": "hologram", "uri": "holo://1"])
    }

    @Test("Prompt, sampling and tool result blocks keep unknown types")
    func otherBlocks() throws {
        let expected = try value(block)
        let (prompt, promptEncoded) = try roundTrip(Prompt.Message.Content.self, block)
        #expect(prompt == .unknown(type: "hologram", expected))
        #expect(promptEncoded == expected)
        let (sampling, samplingEncoded) = try roundTrip(Sampling.Message.Content.ContentBlock.self, block)
        #expect(sampling == .unknown(type: "hologram", expected))
        #expect(samplingEncoded == expected)
        let (toolResult, toolResultEncoded) = try roundTrip(Sampling.ToolResultContent.ContentBlock.self, block)
        #expect(toolResult == .unknown(type: "hologram", expected))
        #expect(toolResultEncoded == expected)
    }

    @Test("A tool can return an unknown block, and the client receives it")
    func endToEnd() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let body: Value = ["type": "hologram", "uri": "holo://1"]
        await server.setHandler(for: CallTool.self) { _, _ in
            .init(content: [.unknown(type: "hologram", body)])
        }
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "c", version: "1"))
        try await client.connect(transport: clientTransport)
        let content = try await client.callTool(name: "show").content
        #expect(content == [.unknown(type: "hologram", body)])
        await client.disconnect()
        await server.stop()
    }

    @Test("An input request of an unknown method is kept")
    func inputRequest() throws {
        let json = #"{"method":"tasks/approve","params":{"taskId":"t1"}}"#
        let (request, encoded) = try roundTrip(InputRequest.self, json)
        #expect(request == .unknown(method: "tasks/approve", params: ["taskId": "t1"]))
        #expect(request.method == "tasks/approve")
        #expect(encoded == (try value(json)))
        #expect(request.isSupported(by: .init()))
    }

    @Test("An input request of an unknown method is written back with its method and params only")
    func inputRequestWithoutParams() throws {
        for json in [#"{"method":"tasks/approve"}"#, #"{"method":"tasks/approve","params":null,"extra":1}"#] {
            let (request, encoded) = try roundTrip(InputRequest.self, json)
            #expect(request == .unknown(method: "tasks/approve", params: [:]))
            #expect(encoded == ["method": "tasks/approve", "params": [:]])
        }
    }

    @Test("An input response of an unknown shape is kept")
    func inputResponse() throws {
        let json = #"{"approved":true}"#
        let (response, encoded) = try roundTrip(InputResponse.self, json)
        #expect(response == .unknown(["approved": true]))
        #expect(encoded == (try value(json)))
        #expect(try InputResponse(method: "tasks/approve", result: ["approved": true]) == .unknown(["approved": true]))
        let (sampling, _) = try roundTrip(
            InputResponse.self, #"{"role":"assistant","content":{"type":"text","text":"hi"},"model":"m"}"#)
        #expect(sampling.sampling != nil)
    }

    @Test("An input response that shares a key with a known kind but not its schema is kept")
    func inputResponseSharedKey() throws {
        for json in [
            #"{"action":3}"#,
            #"{"action":"approve","approvedBy":"alice","ticketId":42}"#,
            #"{"content":"x","other":1}"#,
            #"{"model":true}"#,
            #"{"roots":"all"}"#,
        ] {
            let (response, encoded) = try roundTrip(InputResponse.self, json)
            #expect(response == .unknown(try value(json)), "\(json)")
            #expect(encoded == (try value(json)))
        }
        // A future elicitation action with only elicitation keys still decodes as .elicitation.
        let (futureElicitation, futureEncoded) = try roundTrip(
            InputResponse.self, #"{"action":"defer","content":{"note":"later"}}"#)
        #expect(futureElicitation.elicitation?.action == "defer")
        #expect(futureEncoded == ["action": "defer", "content": ["note": "later"]])
        // Presence of "model" keeps sampling and unknown responses out of .elicitation.
        let samplingWithAction = try JSONDecoder().decode(
            InputResponse.self,
            from: Data(
                #"{"action":"accept","role":"assistant","content":{"type":"text","text":"hi"},"model":"m"}"#.utf8))
        #expect(samplingWithAction.sampling?.model == "m")
        let (actionWithModel, _) = try roundTrip(InputResponse.self, #"{"action":"defer","model":"m"}"#)
        #expect(actionWithModel == .unknown(["action": "defer", "model": "m"]))
        // Known elicitation actions still decode as .elicitation with extra keys.
        let knownWithExtra = try JSONDecoder().decode(
            InputResponse.self, from: Data(#"{"action":"accept","extra":1}"#.utf8))
        #expect(knownWithExtra.elicitation?.action == .accept)
        // One such response does not fail the parameters that carry it.
        let params = try CallTool.Parameters(
            decoding: ["name": "t", "inputResponses": ["a": ["action": 3], "b": ["action": "accept"]]])
        #expect(params.inputResponses?["a"] == .unknown(["action": 3]))
        #expect(params.inputResponses?["b"]?.elicitation?.action == .accept)
        let (roots, _) = try roundTrip(InputResponse.self, #"{"roots":[{"uri":"file:///x"}]}"#)
        #expect(roots.roots?.first?.uri == "file:///x")
    }

    @Test("A sampling input response with a non-base64 image is kept as unknown")
    func inputResponseInvalidImage() throws {
        let json = #"{"role":"assistant","content":{"type":"image","data":"%%%","mimeType":"image/png"},"model":"m"}"#
        let (response, encoded) = try roundTrip(InputResponse.self, json)
        #expect(response == .unknown(try value(json)))
        #expect(encoded == (try value(json)))
        let valid = json.replacingOccurrences(of: "%%%", with: "iVBORw==")
        let (sampling, _) = try roundTrip(InputResponse.self, valid)
        #expect(sampling.sampling?.content == .image(Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png"))
    }

    @Test("Unknown blocks keep data: URL strings as written")
    func unknownBlockDataURL() throws {
        let json = #"{"type":"hologram","src":"data:,hi","frames":["data:text/plain,a%20b"],"_meta":{"k":"data:,x"}}"#
        let preserved = try JSONDecoder().decode(Value.self, from: Data(json.utf8))
        #expect(preserved.objectValue?["src"] == .string("data:,hi"))

        func check<T: Codable>(_ type: T.Type, _ json: String) throws -> T {
            let decoded = try JSONDecoder().decode(T.self, from: Data(json.utf8))
            let encoded = try JSONEncoder().encode(decoded)
            let expected = try JSONDecoder().decode(Value.self, from: Data(json.utf8))
            #expect(try JSONDecoder().decode(Value.self, from: encoded) == expected, "\(T.self)")
            return decoded
        }
        #expect(try check(Tool.Content.self, json) == .unknown(type: "hologram", preserved))
        #expect(try check(Prompt.Message.Content.self, json) == .unknown(type: "hologram", preserved))
        #expect(try check(Sampling.Message.Content.ContentBlock.self, json) == .unknown(type: "hologram", preserved))
        #expect(try check(Sampling.ToolResultContent.ContentBlock.self, json) == .unknown(type: "hologram", preserved))
        let mode = #"{"mode":"voice","message":"Say it","prompt":"data:,hi"}"#
        let params = try check(CreateElicitation.Parameters.self, mode)
        #expect(params == .unknown(mode: .init(rawValue: "voice"), ["mode": "voice", "message": "Say it", "prompt": "data:,hi"]))
    }

    @Test("A tool's unknown block with a data: URL string reaches the client as written")
    func unknownBlockDataURLEndToEnd() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let body: Value = ["type": "hologram", "src": "data:,hi"]
        await server.setHandler(for: CallTool.self) { _, _ in
            .init(content: [.unknown(type: "hologram", body)])
        }
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "c", version: "1"))
        try await client.connect(transport: clientTransport)
        let content = try await client.callTool(name: "show").content
        #expect(content == [.unknown(type: "hologram", body)])
        await client.disconnect()
        await server.stop()
    }

    @Test("Input requests and responses keep data: URL strings as written")
    func inputDataURL() throws {
        /// Encodes `value`, decodes it with a plain decoder, and checks that
        /// the decoded value is `value` and encodes to the same JSON.
        func check<T: Codable & Equatable>(_ value: T) throws {
            let json = try JSONEncoder().encode(value)
            let decoded = try JSONDecoder().decode(T.self, from: json)
            #expect(decoded == value, "\(value)")
            let reencoded = try JSONEncoder().encode(decoded)
            let expected = try JSONDecoder().decode(Value.self, from: json)
            #expect(try JSONDecoder().decode(Value.self, from: reencoded) == expected, "\(value)")
        }
        try check(InputResponse.unknown(.object(["src": "data:,hi"])))
        try check(InputRequest.unknown(method: "example/approve", params: ["src": "data:,hi", "list": ["data:,x"]]))
        try check(InputResponse.sampling(.init(model: "m", role: .assistant, content: .text("data:,hi"))))
        try check(InputRequest.sampling(.init(messages: [.user(.text("data:,hello"))], maxTokens: 10)))
        try check(InputRequest.elicitation(message: "data:,hello"))
        try check(InputResponse.roots(.init(roots: [Root(uri: "file:///x", name: "data:,hi")])))

        // A request's params, as handed to the client's handler.
        let sampling = InputRequest.sampling(.init(messages: [.user(.text("data:,hello"))], maxTokens: 10))
        #expect(
            try sampling.params().objectValue?["messages"]?.arrayValue?.first?.objectValue?["content"]
                == ["type": "text", "text": "data:,hello"])

        // A known result keeps a string in a `Value` field.
        let accept = Data(#"{"action":"accept","content":{"x":"data:,hi"}}"#.utf8)
        let elicitation = try JSONDecoder().decode(InputResponse.self, from: accept).elicitation
        #expect(elicitation?.content?["x"] == .string("data:,hi"))
        // A client handler's result is sent on as the handler returned it.
        let returned = try InputResponse(
            method: CreateElicitation.name, result: ["action": "accept", "content": ["x": "data:,hi"]])
        #expect(returned.elicitation?.content?["x"] == .string("data:,hi"))
        #expect(try Value(encoding: returned) == ["action": "accept", "content": ["x": "data:,hi"]])
    }

    @Test("Elicitation parameters of an unknown mode are kept")
    func elicitationMode() throws {
        let json = #"{"mode":"voice","message":"Say it","language":"en"}"#
        let (params, encoded) = try roundTrip(CreateElicitation.Parameters.self, json)
        #expect(params == .unknown(mode: .init(rawValue: "voice"), try value(json)))
        #expect(encoded == (try value(json)))
        // The SDK cannot know the sub-capability of a mode it does not know:
        // any elicitation declaration is enough, and a missing one is named
        // without a sub-capability.
        let request = InputRequest.elicitation(params)
        let both = Client.Capabilities(elicitation: .init(form: .init(), url: .init()))
        let urlOnly = Client.Capabilities(elicitation: .init(form: nil, url: .init()))
        let supported = [both, urlOnly, .init()].map { request.isSupported(by: $0) }
        #expect(supported == [true, true, false])
        var missing = Client.Capabilities()
        request.require(in: &missing)
        #expect(missing.elicitation == .init(form: nil, url: nil))
        #expect(try Value(encoding: missing) == ["elicitation": [:]])
        let (form, _) = try roundTrip(
            CreateElicitation.Parameters.self, #"{"message":"m","requestedSchema":{"type":"object","properties":{}}}"#)
        guard case .form = form else {
            Issue.record("Expected a form, got \(form)")
            return
        }
    }
}

@Suite("MCPError.Code")
struct MCPErrorCodeTests {
    @Test("Every error has its code")
    func codes() {
        #expect(MCPError.invalidParams(nil).code == .invalidParams)
        #expect(MCPError.resourceNotFound(uri: "a").code == .invalidParams)
        #expect(MCPError.unsupportedProtocolVersion(supported: []).code == .unsupportedProtocolVersion)
        #expect(MCPError.serverError(code: -32050, message: "m").code == -32050)
        #expect(MCPError.Code.urlElicitationRequired.rawValue == -32042)
    }

    @Test("Switching on error.code matches named codes, integer literals, and ranges")
    func switchCode() {
        func branch(for error: MCPError) -> String {
            switch error.code {
            case .invalidRequest:
                return "invalidRequest"
            case -32602:
                return "invalidParams"
            case -32099 ... -32000:
                return "serverError"
            default:
                return "default"
            }
        }
        #expect(branch(for: .invalidRequest(nil)) == "invalidRequest")
        #expect(branch(for: .invalidParams(nil)) == "invalidParams")
        #expect(branch(for: .serverError(code: -32050, message: "m")) == "serverError")
        #expect(branch(for: .serverError(code: -31000, message: "m")) == "default")
    }

    @Test("A code matches in a catch clause")
    func catchByCode() {
        do {
            throw MCPError.serverError(code: -32050, message: "Quota exceeded")
        } catch MCPError.Code.unsupportedProtocolVersion {
            Issue.record("Matched another code")
        } catch MCPError.Code(rawValue: -32050) {
        } catch {
            Issue.record("Unexpected error \(error)")
        }
    }

    @Test("A named code matches a thrown MCPError in a catch clause")
    func catchByNamedCode() {
        var matched = false
        do {
            throw MCPError.unsupportedProtocolVersion(supported: ["2026-07-28"], requested: "2099-01-01")
        } catch MCPError.Code.unsupportedProtocolVersion {
            matched = true
        } catch {
            Issue.record("Unexpected error \(error)")
        }
        #expect(matched)
    }

    @Test("A code without a case decodes as a server error")
    func unknownCode() throws {
        let error = try JSONDecoder().decode(
            MCPError.self, from: Data(#"{"code":-32077,"message":"New","data":{"a":1}}"#.utf8))
        #expect(error == .serverError(code: -32077, message: "New", data: ["a": 1]))
        #expect(error.code == -32077)
    }
}
