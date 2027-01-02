import Foundation
import Testing

@testable import MCP

// MARK: - Helpers

/// A server with a `confirm` tool that asks for a confirmation, a `rounds`
/// tool that asks twice, and a `prompt` prompt that asks for a topic.
private func makeRoundTripServer(
    protection: RequestStateProtection = .ephemeral(),
    calls: Counter = Counter()
) async -> Server {
    let server = Server(
        info: .init(name: "mrtr", version: "1.0"),
        capabilities: .init(prompts: .init(), resources: .init(), tools: .init()),
        requestStateProtection: protection)
    await server.setHandler(for: CallTool.self) { params, _ in
        await calls.increment()
        let responses = params.inputResponses ?? [:]
        switch params.name {
        case "confirm":
            guard let answer = responses["confirm"]?.elicitation else {
                return .inputRequired(
                    .requests(["confirm": .elicitation(message: "Proceed?")], requestState: "pending:\(params.name)"))
            }
            return .init(content: [.text("\(answer.action.rawValue) \(params.requestState ?? "-")")])
        case "rounds":
            if params.requestState == "two", let root = responses["roots"]?.roots?.first {
                return .init(content: [.text("root \(root.uri)")])
            }
            if params.requestState == "one", responses["model"]?.sampling != nil {
                return .inputRequired(.requests(["roots": .listRoots()], requestState: "two"))
            }
            return .inputRequired(
                .requests(
                    ["model": .sampling(.init(messages: [.user(.text("Hi"))], maxTokens: 10))], requestState: "one"))
        case "both":
            var result = CallTool.Result(content: [.text("done")])
            result.inputRequirement = .requests(["confirm": .elicitation(message: "Proceed?")])
            return result
        case "forever":
            return .inputRequired(.requestState("again"))
        case "empty":
            return .inputRequired(.requests([:]))
        default:
            throw MCPError.invalidParams("Unknown tool \(params.name)")
        }
    }
    await server.setHandler(for: GetPrompt.self) { params, _ in
        guard let topic = params.inputResponses?["topic"]?.elicitation?.content?["topic"]?.stringValue else {
            return .inputRequired(.requests(["topic": .elicitation(message: "Topic?")]))
        }
        return .init(messages: [.user(.text("About \(topic)"))])
    }
    await server.setHandler(for: ReadResource.self) { params, _ in
        guard params.inputResponses?["ok"]?.elicitation?.action == .accept else {
            return .inputRequired(.requests(["ok": .elicitation(message: "Read \(params.uri)?")]))
        }
        return .init(contents: [.text("secret", uri: params.uri)])
    }
    return server
}

private actor Recorder<Element: Sendable> {
    private(set) var values: [Element] = []
    func record(_ value: Element) { values.append(value) }
}

/// A client method the SDK does not know, asked for as an input request.
private enum Approve: MCP.Method {
    static let name = "example/approve"

    struct Parameters: Hashable, Codable, Sendable {
        let taskId: String
        let src: String
    }

    typealias Result = Value
}

private func connect(
    _ server: Server,
    mode: Client.ProtocolMode = .automatic,
    capabilities: Client.Capabilities = .init(sampling: .init(), elicitation: .init(), roots: .init()),
    multiRoundTrip: Client.Configuration.MultiRoundTripOptions = .init(),
    configure: (Client) async -> Void = { _ in }
) async throws -> Client {
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)
    let client = Client(
        info: .init(name: "probe", version: "1.0"), capabilities: capabilities,
        configuration: .init(protocolMode: mode, multiRoundTrip: multiRoundTrip))
    await configure(client)
    try await client.connect(transport: clientTransport)
    return client
}

/// Registers handlers that answer every input request.
@available(*, deprecated, message: "Uses the deprecated roots and sampling APIs (SEP-2577)")
private func answerEverything(_ client: Client, elicitations: Counter = Counter()) async {
    await client.setElicitationHandler { _, _ in
        await elicitations.increment()
        return .init(action: .accept, content: ["topic": "swift"])
    }
    await client.withSamplingHandler { _ in
        .init(model: "test", role: .assistant, content: .text("Hello"))
    }
    await client.withRootsHandler { [Root(uri: "file:///work", name: "work")] }
}

private func text(_ result: CallTool.Result) -> String? {
    if case .text(let text, _, _)? = result.content.first { return text }
    return nil
}

// MARK: - Wire format

@Suite("Multi Round-Trip Wire Format")
struct MultiRoundTripWireTests {
    @Test("Input requests encode as method and params")
    func testInputRequestCoding() throws {
        let requests: [String: InputRequest] = [
            "name": .elicitation(message: "Name?"),
            "model": .sampling(.init(messages: [.user(.text("Hi"))], maxTokens: 5)),
            "roots": .listRoots(),
        ]
        let value = try Value(encoding: requests)
        #expect(value.objectValue?["name"]?.objectValue?["method"] == "elicitation/create")
        #expect(value.objectValue?["model"]?.objectValue?["method"] == "sampling/createMessage")
        #expect(value.objectValue?["roots"] == ["method": "roots/list", "params": [:]])
        #expect(try [String: InputRequest](decoding: value) == requests)

        // A method the SDK does not know as an input request is kept.
        #expect(
            try InputRequest(decoding: ["method": "tools/call", "params": [:]])
                == .unknown(method: "tools/call", params: [:]))

        // listRoots preserves _meta on encode/decode, accepts omitted params, and rejects malformed _meta.
        let rootsMeta: Metadata = ["vendor.example/scope": .object(["tier": .int(2)])]
        let withMeta = InputRequest.listRoots(meta: rootsMeta)
        let withMetaWire = try Value(encoding: withMeta)
        #expect(
            withMetaWire == [
                "method": "roots/list",
                "params": ["_meta": ["vendor.example/scope": ["tier": 2]]],
            ])
        #expect(try InputRequest(decoding: withMetaWire) == withMeta)
        #expect(try InputRequest(decoding: ["method": "roots/list"]) == .listRoots())
        #expect(try InputRequest(decoding: ["method": "roots/list", "params": .null]) == .listRoots())
        #expect(throws: DecodingError.self) {
            _ = try InputRequest(decoding: ["method": "roots/list", "params": ["_meta": "bad"]])
        }
    }

    @Test("InputRequest.listRoots(meta:) forwards _meta to client ListRoots handler in both 2026-07-28 and 2025-11-25")
    func testListRootsInputRequestForwardsMeta() async throws {
        let expectedMeta: Metadata = ["vendor.example/trace": .object(["step": .string("roots")])]
        for mode in [Client.ProtocolMode.automatic, .handshake] {
            let server = Server(info: .init(name: "roots-meta", version: "1.0"), capabilities: [.tools])
            await server.setHandler(for: CallTool.self) { params, _ in
                if let roots = params.inputResponses?["r"]?.roots {
                    return .init(content: [.text(roots.first?.uri ?? "none")])
                }
                return .inputRequired(.requests(["r": .listRoots(meta: expectedMeta)]))
            }
            let receivedMeta = Recorder<Metadata?>()
            let client = try await connect(server, mode: mode) { client in
                await client.setHandler(for: ListRoots.self) { _, context in
                    await receivedMeta.record(context.meta)
                    return .init(roots: [Root(uri: "file:///meta-ok")])
                }
            }
            defer { Task { await client.disconnect(); await server.stop() } }

            let result = try await client.callTool(name: "check")
            #expect(text(result) == "file:///meta-ok")
            let recorded = await receivedMeta.values
            #expect(recorded.count == 1)
            #expect(recorded.first??["vendor.example/trace"] == .object(["step": .string("roots")]))
        }
    }

    @Test("2025-11-25 task input requests merge custom _meta with the real related-task ID across all InputRequest cases")
    func testTaskInputRequestsMergeRelatedTaskAcrossAllCasesOnHandshake() async throws {
        let customMeta: Metadata = [
            "vendor.example/trace": .object(["step": .string("task-input")]),
            MetaKey.relatedTask: .object(["taskId": .string("spoofed-task-id")]),
        ]
        let server = Server(info: .init(name: "task-meta", version: "1.0"), capabilities: [.tools])
        let manager = TaskManager(configuration: .init(pollInterval: .milliseconds(10)))
        await server.serveTasks(with: manager)
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [Tool(name: "check-task", description: nil, inputSchema: [:], execution: .taskRequired)])
        }
        let serverTaskID = Recorder<String?>()
        await server.setHandler(for: CallTool.self) { _, context in
            try await context.runAsTask { task in
                await serverTaskID.record(task.taskID)
                let replies = try await task.requestInput([
                    "r": .listRoots(meta: customMeta),
                    "ef": .elicitation(message: "Confirm?", meta: customMeta),
                    "eu": .elicitation(
                        message: "Authorize",
                        url: "https://example.com/auth",
                        elicitationID: "elicit-url",
                        meta: customMeta
                    ),
                    "ex": .elicitation(
                        .unknown(
                            mode: "custom-mode",
                            [
                                "mode": "custom-mode",
                                "message": "Custom",
                                "_meta": .object(customMeta.fields),
                            ]
                        )
                    ),
                    "s": .sampling(.init(messages: [.user("Hi")], maxTokens: 8, meta: customMeta)),
                    "u": .unknown(
                        method: Approve.name,
                        params: [
                            "taskId": "payload",
                            "src": "s",
                            "_meta": .object(customMeta.fields),
                        ]
                    ),
                ])
                let rootURI = replies["r"]?.roots?.first?.uri ?? "none"
                let formAction = replies["ef"]?.elicitation?.action.rawValue ?? "none"
                let urlAction = replies["eu"]?.elicitation?.action.rawValue ?? "none"
                let unknownElicitAction = replies["ex"]?.elicitation?.action.rawValue ?? "none"
                let model = replies["s"]?.sampling?.model ?? "none"
                let approved: Bool
                if case .unknown(let value)? = replies["u"] {
                    approved = value.objectValue?["ok"]?.boolValue ?? false
                } else {
                    approved = false
                }
                return .init(
                    content: [.text("\(rootURI)|\(formAction)|\(urlAction)|\(unknownElicitAction)|\(model)|\(approved)")])
            }
        }

        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let rootsMeta = Recorder<Metadata?>()
        let elicitationMeta = Recorder<Metadata?>()
        let samplingMeta = Recorder<Metadata?>()
        let unknownMeta = Recorder<Metadata?>()
        let client = Client(
            info: .init(name: "probe", version: "1.0"),
            capabilities: [.roots, .elicitation(form: true, url: true), .sampling],
            configuration: .init(
                protocolMode: .handshake,
                tasks: .init(minimumPollInterval: .milliseconds(5))
            )
        )
        await client.setHandler(for: ListRoots.self) { _, context in
            await rootsMeta.record(context.meta)
            return .init(roots: [Root(uri: "file:///task-root")])
        }
        await client.setElicitationHandler { _, context in
            await elicitationMeta.record(context.meta)
            return .accept([:])
        }
        await client.setHandler(for: CreateSamplingMessage.self) { _, context in
            await samplingMeta.record(context.meta)
            return .init(model: "m1", role: .assistant, content: .text("ok"))
        }
        await client.setHandler(for: Approve.self) { _, context in
            await unknownMeta.record(context.meta)
            return ["ok": true]
        }
        try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect(); await server.stop() } }
        _ = try await client.listTools()

        let result = try await client.callTool(name: "check-task")
        #expect(text(result) == "file:///task-root|accept|accept|accept|m1|true")
        let actualTaskID = try #require(await serverTaskID.values.first ?? nil)
        let recordedElicitations = await elicitationMeta.values
        #expect(recordedElicitations.count == 3)
        let allMetas =
            await rootsMeta.values
            + recordedElicitations
            + (await samplingMeta.values)
            + (await unknownMeta.values)
        #expect(allMetas.count == 6)
        for maybeMeta in allMetas {
            let meta = try #require(maybeMeta)
            #expect(meta["vendor.example/trace"] == .object(["step": .string("task-input")]))
            #expect(meta.relatedTaskID == actualTaskID)
            #expect(meta.relatedTaskID != "spoofed-task-id")
        }
    }

    @Test("Input responses decode by shape")
    func testInputResponseShapes() throws {
        let responses = try [String: InputResponse](
            decoding: [
                "a": ["action": "accept", "content": ["name": "Ada"]],
                "b": ["role": "assistant", "content": ["type": "text", "text": "Hi"], "model": "m"],
                "c": ["roots": [["uri": "file:///x"]]],
            ])
        #expect(responses["a"]?.elicitation?.content?["name"] == "Ada")
        #expect(responses["b"]?.sampling?.model == "m")
        #expect(responses["c"]?.roots?.first?.uri == "file:///x")
        // Plain results on the wire.
        #expect(try Value(encoding: responses["a"]!) == ["action": "accept", "content": ["name": "Ada"]])
    }

    @Test("Input-required results carry resultType and no content")
    func testInputRequiredResultCoding() throws {
        let result = CallTool.Result.inputRequired(.requests(["x": .listRoots()], requestState: "s"))
        #expect(result.resultType == .inputRequired)
        let value = try Value(encoding: result)
        #expect(
            value == [
                "resultType": "input_required", "inputRequests": ["x": ["method": "roots/list", "params": [:]]],
                "requestState": "s",
            ])
        let decoded = try CallTool.Result(decoding: value)
        #expect(decoded == result)
        #expect(decoded.content.isEmpty)

        // A result without resultType is complete.
        let complete = try CallTool.Result(decoding: ["content": []])
        #expect(complete.resultType == .complete)
        #expect(try Value(encoding: complete).objectValue?["resultType"] == nil)
        #expect(try CallTool.Result(decoding: ["resultType": "complete", "content": []]) == CallTool.Result())

        let prompt = try GetPrompt.Result(decoding: ["resultType": "input_required", "requestState": "p"])
        #expect(prompt.resultType == .inputRequired && prompt.messages.isEmpty)
        #expect(prompt.inputRequirement == .requestState("p"))
        #expect(throws: DecodingError.self) {
            try ReadResource.Result(decoding: ["resultType": "input_required"])
        }
    }

    @Test("Mutating inputRequirement keeps resultType, equality, and wire output in sync")
    func testMutatingInputRequirementStaysInSync() throws {
        // CallTool.Result: clearing inputRequirement returns to complete and encodes content.
        var tool = CallTool.Result.inputRequired(.requestState("s"))
        tool.inputRequirement = nil
        tool.content = [.text("done")]
        #expect(tool.resultType == .complete)
        #expect(tool == CallTool.Result(content: [.text("done")]))
        let toolCompleteWire = try Value(encoding: tool)
        #expect(toolCompleteWire == ["content": [["type": "text", "text": "done"]]])
        #expect(try CallTool.Result(decoding: toolCompleteWire) == tool)

        // CallTool.Result: setting inputRequirement on a constructed result matches factory and round-trips.
        var builtTool = CallTool.Result()
        builtTool.inputRequirement = .requestState("s")
        let factoryTool = CallTool.Result.inputRequired(.requestState("s"))
        #expect(builtTool.resultType == .inputRequired)
        #expect(builtTool == factoryTool)
        #expect(builtTool.hashValue == factoryTool.hashValue)
        #expect(try CallTool.Result(decoding: Value(encoding: builtTool)) == builtTool)

        // CallTool.Result: setting inputRequirement overrides an unknown future resultType.
        var futureTool = try CallTool.Result(decoding: ["resultType": "future_kind", "content": []])
        #expect(futureTool.resultType == ResultType(rawValue: "future_kind"))
        futureTool.inputRequirement = .requestState("f")
        #expect(futureTool.resultType == .inputRequired)
        #expect(try Value(encoding: futureTool) == ["resultType": "input_required", "requestState": "f"])
        futureTool.inputRequirement = nil
        #expect(futureTool.resultType == .complete)
        #expect(try Value(encoding: futureTool) == ["content": []])

        // CallTool.Result: task creation equality and task precedence over inputRequirement.
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var taskResult = CallTool.Result.creating(
            TaskSnapshot(taskID: "t1", status: .working, createdAt: now, lastUpdatedAt: now))
        let decodedTaskResult = try CallTool.Result(decoding: Value(encoding: taskResult))
        #expect(decodedTaskResult == taskResult)
        #expect(decodedTaskResult.resultType == .task)
        taskResult.inputRequirement = .requestState("ignored-by-task")
        #expect(taskResult.resultType == .task)

        // GetPrompt.Result
        var prompt = try GetPrompt.Result(decoding: ["resultType": "input_required", "requestState": "p"])
        prompt.inputRequirement = nil
        prompt.messages = [.user(.text("hi"))]
        #expect(prompt.resultType == .complete)
        #expect(prompt == GetPrompt.Result(messages: [.user(.text("hi"))]))
        #expect(try Value(encoding: prompt).objectValue?["resultType"] == nil)
        #expect(try GetPrompt.Result(decoding: Value(encoding: prompt)) == prompt)

        var builtPrompt = GetPrompt.Result(messages: [])
        builtPrompt.inputRequirement = .requestState("p")
        #expect(builtPrompt == GetPrompt.Result.inputRequired(.requestState("p")))
        #expect(try GetPrompt.Result(decoding: Value(encoding: builtPrompt)) == builtPrompt)

        var futurePrompt = try GetPrompt.Result(decoding: ["resultType": "future_kind", "messages": []])
        #expect(futurePrompt.resultType == ResultType(rawValue: "future_kind"))
        futurePrompt.inputRequirement = .requestState("fp")
        #expect(futurePrompt.resultType == .inputRequired)
        #expect(try Value(encoding: futurePrompt) == ["resultType": "input_required", "requestState": "fp"])
        futurePrompt.inputRequirement = nil
        #expect(futurePrompt.resultType == .complete)
        #expect(try Value(encoding: futurePrompt) == ["messages": []])

        // ReadResource.Result
        var resource = try ReadResource.Result(decoding: ["resultType": "input_required", "requestState": "r"])
        resource.inputRequirement = nil
        resource.contents = [.text("body", uri: "file:///a")]
        #expect(resource.resultType == .complete)
        #expect(resource == ReadResource.Result(contents: [.text("body", uri: "file:///a")]))
        #expect(try Value(encoding: resource).objectValue?["resultType"] == nil)
        #expect(try ReadResource.Result(decoding: Value(encoding: resource)) == resource)

        var builtResource = ReadResource.Result(contents: [])
        builtResource.inputRequirement = .requestState("r")
        #expect(builtResource == ReadResource.Result.inputRequired(.requestState("r")))
        #expect(try ReadResource.Result(decoding: Value(encoding: builtResource)) == builtResource)

        var futureResource = try ReadResource.Result(decoding: ["resultType": "future_kind", "contents": []])
        #expect(futureResource.resultType == ResultType(rawValue: "future_kind"))
        futureResource.inputRequirement = .requestState("fr")
        #expect(futureResource.resultType == .inputRequired)
        #expect(try Value(encoding: futureResource) == ["resultType": "input_required", "requestState": "fr"])
        futureResource.inputRequirement = nil
        #expect(futureResource.resultType == .complete)
        #expect(try Value(encoding: futureResource) == ["contents": []])
    }

    @Test("Params carry inputResponses and requestState; null responses are rejected")
    func testParameterCoding() throws {
        let params = CallTool.Parameters(
            name: "t", inputResponses: ["a": .elicitation(.init(action: .decline))], requestState: "s")
        let value = try Value(encoding: params)
        #expect(value.objectValue?["inputResponses"] == ["a": ["action": "decline"]])
        #expect(value.objectValue?["requestState"] == "s")
        #expect(try CallTool.Parameters(decoding: value) == params)

        #expect(throws: DecodingError.self) {
            try CallTool.Parameters(decoding: ["name": "t", "inputResponses": .null])
        }
        #expect(throws: DecodingError.self) {
            try GetPrompt.Parameters(decoding: ["name": "p", "inputResponses": ["a": 1]])
        }
    }
}

// MARK: - Request state

@Suite("Request State Protection")
struct RequestStateTests {
    private let key = Data(repeating: 7, count: 32)
    private let other = Data(repeating: 9, count: 32)

    @Test("The AES-GCM codec round-trips and rejects modified tokens")
    func testCodec() throws {
        let codec = try AESGCMRequestStateCodec(keys: [key])
        let token = try codec.seal(Data("hello".utf8))
        #expect(token.hasPrefix("v1."))
        #expect(!token.contains("hello"))
        #expect(try codec.unseal(token) == Data("hello".utf8))
        #expect(try codec.seal(Data("hello".utf8)) != token)

        var tampered = Array(token)
        tampered[tampered.count - 3] = tampered[tampered.count - 3] == "A" ? "B" : "A"
        #expect(throws: InvalidRequestStateError.self) { try codec.unseal(String(tampered)) }
        #expect(throws: InvalidRequestStateError.self) { try codec.unseal(token + "-TAMPERED") }
        #expect(throws: InvalidRequestStateError.self) { try codec.unseal("v2." + token.dropFirst(3)) }
        #expect(throws: InvalidRequestStateError.self) { try codec.unseal("garbage") }
    }

    @Test("Keys rotate: every key unseals, the first seals")
    func testRotation() throws {
        let old = try AESGCMRequestStateCodec(keys: [key])
        let token = try old.seal(Data("x".utf8))
        let rotated = try AESGCMRequestStateCodec(keys: [other, key])
        #expect(try rotated.unseal(token) == Data("x".utf8))
        let retired = try AESGCMRequestStateCodec(keys: [other])
        #expect(throws: InvalidRequestStateError.self) { try retired.unseal(token) }
        #expect(try old.unseal(try AESGCMRequestStateCodec(keys: [key, other]).seal(Data("y".utf8))) == Data("y".utf8))

        let emptyErr = #expect(throws: AESGCMRequestStateCodec.KeyError.self) { try AESGCMRequestStateCodec(keys: []) }
        #expect(emptyErr?.reason == .noKeys)
        let shortErr = #expect(throws: AESGCMRequestStateCodec.KeyError.self) {
            try AESGCMRequestStateCodec(keys: [Data(count: 16)])
        }
        #expect(shortErr?.reason == .keyTooShort)
        #expect(shortErr?.index == 0)
        #expect(shortErr?.byteCount == 16)
        let dupErr = #expect(throws: AESGCMRequestStateCodec.KeyError.self) {
            try AESGCMRequestStateCodec(keys: [key, key])
        }
        #expect(dupErr?.reason == .duplicateKey)
        #expect(dupErr?.index == 1)
    }

    @Test("Invalid key lists throw AESGCMRequestStateCodec.KeyError with structured Reason and LocalizedError")
    func testKeyErrors() throws {
        let noKeys = try #require(#expect(throws: AESGCMRequestStateCodec.KeyError.self) {
            _ = try AESGCMRequestStateCodec(keys: [])
        })
        #expect(noKeys.reason == .noKeys)
        #expect(AESGCMRequestStateCodec.KeyError.Reason.noKeys ~= noKeys)
        #expect(noKeys.localizedDescription == noKeys.message)
        #expect(noKeys.description == noKeys.message)

        let tooShort = try #require(#expect(throws: AESGCMRequestStateCodec.KeyError.self) {
            _ = try AESGCMRequestStateCodec(keys: [key, Data(count: 16)])
        })
        #expect(tooShort.reason == .keyTooShort)
        #expect(tooShort.index == 1)
        #expect(tooShort.byteCount == 16)
        #expect(AESGCMRequestStateCodec.KeyError.Reason.keyTooShort ~= tooShort)

        let dup = try #require(#expect(throws: AESGCMRequestStateCodec.KeyError.self) {
            _ = try AESGCMRequestStateCodec(keys: [key, key])
        })
        #expect(dup.reason == .duplicateKey)
        #expect(dup.index == 1)
        #expect(AESGCMRequestStateCodec.KeyError.Reason.duplicateKey ~= dup)

        let protNoKeys = #expect(throws: AESGCMRequestStateCodec.KeyError.self) {
            _ = try RequestStateProtection(keys: [])
        }
        #expect(protNoKeys?.reason == .noKeys)
        let protTooShort = #expect(throws: AESGCMRequestStateCodec.KeyError.self) {
            _ = try RequestStateProtection(keys: [key, Data(count: 16)])
        }
        #expect(protTooShort?.reason == .keyTooShort)
        #expect(protTooShort?.index == 1)
        #expect(protTooShort?.byteCount == 16)
        let protDup = #expect(throws: AESGCMRequestStateCodec.KeyError.self) {
            _ = try RequestStateProtection(keys: [key, key])
        }
        #expect(protDup?.reason == .duplicateKey)
        #expect(protDup?.index == 1)

        let invalidState = InvalidRequestStateError("tampered token")
        #expect(invalidState.description == "tampered token")
        #expect(invalidState.errorDescription == "Invalid or expired requestState")
        #expect(invalidState.localizedDescription == "Invalid or expired requestState")
        #expect(!invalidState.localizedDescription.contains("tampered token"))
    }

    @Test("Sealed state is bound to the request, the time window, the audience and the principal")
    func testBindings() async throws {
        let principal = PrincipalResolver { $0.clientInfo?.name }
        let protection = try RequestStateProtection(keys: [key], timeToLive: .seconds(60), principal: principal)
        let boundary = RequestStateBoundary(protection: protection, audience: "srv")
        let alice = Server.HandlerContext(
            requestID: 1, method: CallTool.name, clientInfo: .init(name: "alice", version: "1"))
        let bob = Server.HandlerContext(
            requestID: 2, method: CallTool.name, clientInfo: .init(name: "bob", version: "1"))
        func bound(_ target: String, _ arguments: Value) -> () -> RequestStateBoundary.Binding {
            { RequestStateBoundary.binding(target: target, arguments: arguments) }
        }
        let binding = bound("t", ["a": 1, "b": "x"])
        let now = Date()
        let token = try await boundary.seal("state", method: CallTool.name, binding: binding(), context: alice, now: now)

        #expect(
            try await boundary.unseal(token, method: CallTool.name, binding: binding, context: alice, now: now).state
                == "state")
        // Argument order does not matter.
        #expect(
            try await boundary.unseal(
                token, method: CallTool.name, binding: bound("t", ["b": "x", "a": 1]), context: alice, now: now
            ).state == "state")

        func reason(_ body: () async throws -> RequestStateBoundary.Verified) async -> String? {
            do {
                _ = try await body()
                return nil
            } catch {
                return (error as? InvalidRequestStateError)?.reason
            }
        }
        #expect(
            await reason { try await boundary.unseal(token, method: GetPrompt.name, binding: binding, context: alice, now: now) }
                == "request binding")
        #expect(
            await reason {
                try await boundary.unseal(
                    token, method: CallTool.name, binding: bound("u", ["a": 1, "b": "x"]), context: alice, now: now)
            } == "request binding")
        #expect(
            await reason {
                try await boundary.unseal(
                    token, method: CallTool.name, binding: bound("t", ["a": 2, "b": "x"]), context: alice, now: now)
            } == "request binding")
        #expect(
            await reason { try await boundary.unseal(token, method: CallTool.name, binding: binding, context: alice, now: now + 61) }
                == "expired")
        #expect(
            await reason { try await boundary.unseal(token, method: CallTool.name, binding: binding, context: alice, now: now - 120) }
                == "issued in the future")
        #expect(
            await reason { try await boundary.unseal(token, method: CallTool.name, binding: binding, context: bob, now: now) }
                == "principal")
        let elsewhere = RequestStateBoundary(protection: protection, audience: "other")
        #expect(
            await reason { try await elsewhere.unseal(token, method: CallTool.name, binding: binding, context: alice, now: now) }
                == "audience")
    }

    @Test("Sealed state is bound to the method, target, and audience by their code points")
    func testBindingsMatchExactly() async throws {
        let protection = try RequestStateProtection(keys: [key])
        // "Kelvin" and "\u{212A}elvin" (KELVIN SIGN): equal as Swift strings,
        // different names on the wire.
        let (name, sign) = ("Kelvin", "\u{212A}elvin")
        let boundary = RequestStateBoundary(protection: protection, audience: name)
        let binding = RequestStateBoundary.binding(target: name, arguments: [:])
        let token = try await boundary.seal("state", method: "\(name)/run", binding: binding, context: nil)
        #expect(try await boundary.unseal(token, method: "\(name)/run", binding: { binding }, context: nil).state == "state")

        func reason(_ body: () async throws -> RequestStateBoundary.Verified) async -> String? {
            do {
                _ = try await body()
                return nil
            } catch {
                return (error as? InvalidRequestStateError)?.reason
            }
        }
        #expect(
            await reason { try await boundary.unseal(token, method: "\(sign)/run", binding: { binding }, context: nil) }
                == "request binding")
        let other = RequestStateBoundary.binding(target: sign, arguments: [:])
        #expect(
            await reason { try await boundary.unseal(token, method: "\(name)/run", binding: { other }, context: nil) }
                == "request binding")
        let otherAudience = RequestStateBoundary(protection: protection, audience: sign)
        #expect(
            await reason { try await otherAudience.unseal(token, method: "\(name)/run", binding: { binding }, context: nil) }
                == "audience")
    }

    @Test("Each token has its own id and expiry; the binding is computed only for an authentic token")
    func testTokenIDs() async throws {
        let boundary = RequestStateBoundary(protection: try RequestStateProtection(keys: [key]), audience: "srv")
        let binding = RequestStateBoundary.binding(target: "t", arguments: [:])
        let first = try await boundary.unseal(
            try await boundary.seal("s", method: CallTool.name, binding: binding, context: nil), method: CallTool.name,
            binding: { binding }, context: nil)
        let second = try await boundary.unseal(
            try await boundary.seal("s", method: CallTool.name, binding: binding, context: nil), method: CallTool.name,
            binding: { binding }, context: nil)
        #expect(first.tokenID != second.tokenID)
        #expect(first.expiry.timeIntervalSinceNow > 590)

        var computed = 0
        do {
            _ = try await boundary.unseal("v1.garbage", method: CallTool.name, binding: {
                computed += 1
                return binding
            }, context: nil)
            Issue.record("Expected InvalidRequestStateError")
        } catch is InvalidRequestStateError {}
        #expect(computed == 0)
    }

    @Test("An async PrincipalResolver binds state across suspending lookups")
    func testAsyncPrincipalResolver() async throws {
        let calls = Counter()
        let resolver = PrincipalResolver { context in
            await Task.yield()
            await calls.increment()
            guard let name = context.clientInfo?.name else { return nil }
            return "tenant:\(name)"
        }
        let protection = try RequestStateProtection(keys: [key], principal: resolver)
        let boundary = RequestStateBoundary(protection: protection, audience: "srv")
        let binding = RequestStateBoundary.binding(target: "t", arguments: [:])
        let alice = Server.HandlerContext(
            requestID: 1, method: CallTool.name, clientInfo: .init(name: "alice", version: "1"))
        let bob = Server.HandlerContext(
            requestID: 2, method: CallTool.name, clientInfo: .init(name: "bob", version: "1"))

        let token = try await boundary.seal("state", method: CallTool.name, binding: binding, context: alice)
        #expect(try await boundary.unseal(token, method: CallTool.name, binding: { binding }, context: alice).state == "state")
        await #expect(throws: InvalidRequestStateError("principal")) {
            _ = try await boundary.unseal(token, method: CallTool.name, binding: { binding }, context: bob)
        }
        #expect(await calls.value == 3)
    }
}

// MARK: - Server and client

@Suite("Multi Round-Trip Requests")
struct MultiRoundTripTests {
    @Test("The client fulfills input requests and retries until complete (2026-07-28)")
    @available(*, deprecated, message: "Uses the deprecated roots and sampling APIs (SEP-2577)")
    func testClientLoop() async throws {
        let calls = Counter()
        let elicitations = Counter()
        let server = await makeRoundTripServer(calls: calls)
        let client = try await connect(server) { await answerEverything($0, elicitations: elicitations) }
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(await client.connectionInfo?.isStateless == true)

        let content = try await client.callTool(name: "confirm").content
        // The handler sees the plaintext state it wrote.
        #expect(content == [.text("accept pending:confirm")])
        #expect(await calls.value == 2)
        #expect(await elicitations.value == 1)

        let rounds = try await client.send(CallTool.request(.init(name: "rounds"))).value
        #expect(text(rounds) == "root file:///work")
        #expect(await calls.value == 5)

        let prompt = try await client.getPrompt(name: "p")
        #expect(prompt.messages == [.user(.text("About swift"))])
        let contents = try await client.readResource(uri: "test://doc").contents
        #expect(contents == [.text("secret", uri: "test://doc")])
    }

    @Test("The server seals requestState and rejects modified state")
    func testSealedState() async throws {
        let server = await makeRoundTripServer()
        let client = try await connect(server, multiRoundTrip: .init(isEnabled: false))
        defer { Task { await client.disconnect(); await server.stop() } }

        let first = try await client.send(CallTool.request(.init(name: "confirm"))).value
        #expect(first.resultType == .inputRequired)
        guard case .requests(let requests, requestState: let sealedState)? = first.inputRequirement else {
            Issue.record("Expected .requests inputRequirement, got \(String(describing: first.inputRequirement))")
            return
        }
        let sealed = try #require(sealedState)
        #expect(sealed.hasPrefix("v1.") && !sealed.contains("pending"))
        #expect(requests["confirm"] == .elicitation(message: "Proceed?"))

        let answer: [String: InputResponse] = ["confirm": .elicitation(.init(action: .accept))]
        let second = try await client.send(
            CallTool.request(.init(name: "confirm", inputResponses: answer, requestState: sealed))
        ).value
        #expect(text(second) == "accept pending:confirm")

        for forged in [sealed + "x", "pending:confirm"] {
            await #expect(throws: MCPError.invalidParams("Invalid or expired requestState")) {
                _ = try await client.send(
                    CallTool.request(.init(name: "confirm", inputResponses: answer, requestState: forged))
                ).value
            }
        }
        // State minted for one tool fails for another.
        await #expect(throws: MCPError.invalidParams("Invalid or expired requestState")) {
            _ = try await client.send(
                CallTool.request(.init(name: "rounds", inputResponses: answer, requestState: sealed))
            ).value
        }
        // The convenience method does not hide an input-required result.
        await #expect(throws: MCPError.self) { _ = try await client.callTool(name: "confirm") }
    }

    @Test("Without protection the state crosses the wire as written")
    func testUnprotectedState() async throws {
        #expect(!RequestStateProtection.unprotected.isEnabled)
        #expect(RequestStateProtection.ephemeral().isEnabled)

        let server = await makeRoundTripServer(protection: .unprotected)
        let client = try await connect(server, multiRoundTrip: .init(isEnabled: false))
        defer { Task { await client.disconnect(); await server.stop() } }
        let result = try await client.send(CallTool.request(.init(name: "confirm"))).value
        #expect(
            result.inputRequirement
                == .requests(["confirm": .elicitation(message: "Proceed?")], requestState: "pending:confirm"))

        let answer: [String: InputResponse] = ["confirm": .elicitation(.init(action: .accept))]
        let echoed = try await client.send(
            CallTool.request(.init(name: "confirm", inputResponses: answer, requestState: "pending:confirm"))
        ).value
        #expect(text(echoed) == "accept pending:confirm")

        let custom = try await client.send(
            CallTool.request(.init(name: "confirm", inputResponses: answer, requestState: "plain-text"))
        ).value
        #expect(text(custom) == "accept plain-text")
    }

    @Test("An async RequestStateCodec seals and unseals end-to-end through Server")
    func testAsyncRequestStateCodec() async throws {
        let codec = try AsyncRequestStateCodec(key: Data(repeating: 11, count: 32))
        let protection = RequestStateProtection(codec: codec)
        #expect(protection.isEnabled)
        let server = await makeRoundTripServer(protection: protection)
        let client = try await connect(server, multiRoundTrip: .init(isEnabled: false))
        defer { Task { await client.disconnect(); await server.stop() } }

        let first = try await client.send(CallTool.request(.init(name: "confirm"))).value
        guard case .requests(_, requestState: let sealedState)? = first.inputRequirement else {
            Issue.record("Expected .requests inputRequirement, got \(String(describing: first.inputRequirement))")
            return
        }
        let sealed = try #require(sealedState)
        #expect(sealed.hasPrefix("async.v1.") && !sealed.contains("pending"))
        #expect(await codec.sealCalls.value == 1)

        let answer: [String: InputResponse] = ["confirm": .elicitation(.init(action: .accept))]
        let second = try await client.send(
            CallTool.request(.init(name: "confirm", inputResponses: answer, requestState: sealed))
        ).value
        #expect(text(second) == "accept pending:confirm")
        #expect(await codec.unsealCalls.value == 1)

        await #expect(throws: MCPError.invalidParams("Invalid or expired requestState")) {
            _ = try await client.send(
                CallTool.request(.init(name: "confirm", inputResponses: answer, requestState: "forged"))
            ).value
        }
        #expect(await codec.unsealCalls.value == 2)
    }

    @Test("RequestStateBoundary.unseal propagates CancellationError from an async RequestStateCodec")
    func testRequestStateBoundaryPropagatesCodecCancellation() async throws {
        struct CancellingCodec: RequestStateCodec {
            func seal(_ plaintext: Data) async throws -> String { "tok" }
            func unseal(_ token: String) async throws -> Data { throw CancellationError() }
        }
        let boundary = RequestStateBoundary(
            protection: RequestStateProtection(codec: CancellingCodec()),
            audience: "aud"
        )
        let binding = RequestStateBoundary.Binding(target: "t", digest: "")
        await #expect(throws: CancellationError.self) {
            _ = try await boundary.unseal("tok", method: CallTool.name, binding: { binding }, context: nil)
        }
    }

    @Test("An async PrincipalResolver in RequestStateProtection binds state across requests on Server")
    func testAsyncPrincipalResolverEndToEnd() async throws {
        let calls = Counter()
        let resolver = PrincipalResolver { context in
            await Task.yield()
            await calls.increment()
            return context.clientInfo?.name
        }
        let protection = try RequestStateProtection(keys: [Data(repeating: 13, count: 32)], principal: resolver)
        let server = await makeRoundTripServer(protection: protection)
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }

        func call(
            id: Int, caller: String, requestState: String? = nil,
            inputResponses: [String: Value]? = nil
        ) async throws -> Value {
            var params: [String: Value] = [
                "name": "confirm",
                "_meta": [
                    MetaKey.protocolVersion: .string(Version.v2026_07_28),
                    MetaKey.clientCapabilities: ["elicitation": [:]],
                    MetaKey.clientInfo: ["name": .string(caller), "version": "1"],
                ],
            ]
            if let requestState { params["requestState"] = .string(requestState) }
            if let inputResponses { params["inputResponses"] = .object(inputResponses) }
            let message: Value = ["jsonrpc": "2.0", "id": .int(id), "method": .string(CallTool.name), "params": .object(params)]
            let encoded = String(decoding: try JSONEncoder().encode(message), as: UTF8.self)
            return try #require(try await wire.send(encoded).first)
        }

        let first = try await call(id: 1, caller: "alice")
        let sealed = try #require(first.objectValue?["result"]?.objectValue?["requestState"]?.stringValue)

        let answer: [String: Value] = ["confirm": ["action": "accept"]]
        let wrongCaller = try await call(id: 2, caller: "bob", requestState: sealed, inputResponses: answer)
        #expect(wrongCaller.objectValue?["error"]?.objectValue?["code"] == -32602)

        let sameCaller = try await call(id: 3, caller: "alice", requestState: sealed, inputResponses: answer)
        #expect(
            sameCaller.objectValue?["result"]?.objectValue?["content"]
                == [["type": "text", "text": "accept pending:confirm"]])
        #expect(await calls.value == 3)
    }

    @Test("Input requests the client cannot fulfill fail with -32021")
    func testMissingCapabilities() async throws {
        let server = await makeRoundTripServer()
        let client = try await connect(server, capabilities: .init(sampling: .init()))
        defer { Task { await client.disconnect(); await server.stop() } }
        do {
            _ = try await client.callTool(name: "confirm")
            Issue.record("Expected -32021")
        } catch let error as MCPError {
            #expect(error.code == -32021)
            #expect(error.data == ["requiredCapabilities": ["elicitation": ["form": [:]]]])
        }
    }

    @Test(
        "A form elicitation needs form elicitation: a URL-only client gets -32021, an empty declaration is form",
        arguments: [Client.ProtocolMode.automatic, .handshake])
    @available(*, deprecated, message: "Uses the deprecated roots and sampling APIs (SEP-2577)")
    func testFormElicitationCapability(mode: Client.ProtocolMode) async throws {
        let server = await makeRoundTripServer()
        let urlOnly = try await connect(
            server, mode: mode, capabilities: .init(elicitation: .init(form: nil, url: .init()))
        ) { await answerEverything($0) }
        await #expect {
            _ = try await urlOnly.callTool(name: "confirm")
        } throws: { error in
            let error = error as? MCPError
            return error?.code == -32021
                && error?.data == ["requiredCapabilities": ["elicitation": ["form": [:]]]]
        }
        await urlOnly.disconnect()
        await server.stop()

        for elicitation in [Client.Capabilities.Elicitation(), .init(form: nil, url: nil), .init(url: .init())] {
            let server = await makeRoundTripServer()
            let client = try await connect(server, mode: mode, capabilities: .init(elicitation: elicitation)) {
                await answerEverything($0)
            }
            let content = try await client.callTool(name: "confirm").content
            #expect(content == [.text("accept pending:confirm", annotations: nil, meta: nil)], "\(elicitation)")
            await client.disconnect()
            await server.stop()
        }
    }

    /// A server whose `speak` tool asks for an elicitation of an unknown mode.
    private func makeUnknownModeServer() async -> Server {
        let server = Server(info: .init(name: "mrtr", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, _ in
            if params.inputResponses?["voice"] != nil {
                return .init(content: [.text("answered", annotations: nil, meta: nil)])
            }
            return .inputRequired(
                .requests(
                    ["voice": .elicitation(.unknown(mode: .init(rawValue: "voice"), ["message": "Say it"]))],
                    requestState: "s"))
        }
        return server
    }

    @Test("An elicitation of an unknown mode needs only the elicitation capability")
    func testUnknownModeCapability() async throws {
        // A client without elicitation is told to declare it, with no sub-capability.
        let server = await makeUnknownModeServer()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        try await clientEnd.connect()
        var incoming = await clientEnd.receive().makeAsyncIterator()
        func next() async throws -> Value { try JSONDecoder().decode(Value.self, from: try #require(try await incoming.next())) }
        try await clientEnd.send(
            Data(
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"roots":{}},"clientInfo":{"name":"raw","version":"1"}}}"#
                    .utf8))
        _ = try await next()
        try await clientEnd.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        try await clientEnd.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"speak"}}"#.utf8))
        let error = try await next().objectValue?["error"]?.objectValue
        #expect(error?["code"] == -32021)
        #expect(error?["data"] == ["requiredCapabilities": ["elicitation": [:]]])
        await clientEnd.disconnect()
        await server.stop()
    }

    @Test(
        "An elicitation of an unknown mode reaches a client with only URL elicitation",
        arguments: [Client.ProtocolMode.automatic, .handshake])
    func testUnknownModeEndToEnd(mode: Client.ProtocolMode) async throws {
        let server = await makeUnknownModeServer()
        let client = try await connect(
            server, mode: mode, capabilities: .init(elicitation: .init(form: nil, url: .init()))
        ) {
            await $0.setElicitationHandler { _, _ in .init(action: .decline) }
        }
        let content = try await client.callTool(name: "speak").content
        #expect(content == [.text("answered", annotations: nil, meta: nil)])
        await client.disconnect()
        await server.stop()
    }

    @Test(
        "An input request of an unknown method reaches the client's handler for it, and its result the tool",
        arguments: [Client.ProtocolMode.automatic, .handshake])
    func testUnknownInputRequestEndToEnd(mode: Client.ProtocolMode) async throws {
        let server = Server(info: .init(name: "mrtr", version: "1.0"), capabilities: .init(tools: .init()))
        let request: Value = ["taskId": "t1", "src": "data:,hi"]
        let response: Value = ["approved": true, "note": "data:,ok"]
        await server.setHandler(for: CallTool.self) { params, _ in
            guard let answer = params.inputResponses?["approve"] else {
                return .inputRequired(.requests(["approve": .unknown(method: Approve.name, params: request)]))
            }
            // The result reaches the tool as the client's handler returned it.
            return .init(content: [.text(answer == .unknown(response) ? "kept" : "\(answer)", annotations: nil, meta: nil)])
        }
        let received = Recorder<Approve.Parameters>()
        let client = try await connect(server, mode: mode, capabilities: .init()) { client in
            await client.setHandler(for: Approve.self) { params, _ in
                await received.record(params)
                return response
            }
        }
        let content = try await client.callTool(name: "approve").content
        #expect(content == [.text("kept", annotations: nil, meta: nil)])
        #expect(await received.values == [.init(taskId: "t1", src: "data:,hi")])
        await client.disconnect()
        await server.stop()
    }

    @Test(
        "A data: URL string in a sampling prompt and its result is kept as written",
        arguments: [Client.ProtocolMode.automatic, .handshake])
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func testDataURLStringsInKnownKinds(mode: Client.ProtocolMode) async throws {
        let server = Server(info: .init(name: "mrtr", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, _ in
            guard let sampled = params.inputResponses?["model"]?.sampling else {
                return .inputRequired(
                    .requests(["model": .sampling(.init(messages: [.user(.text("data:,hello"))], maxTokens: 10))]))
            }
            guard case .single(.text(let text, _, _)) = sampled.content else { throw MCPError.internalError("Not text") }
            return .init(content: [.text(text, annotations: nil, meta: nil)])
        }
        let prompts = Recorder<Sampling.Message.Content>()
        let client = try await connect(server, mode: mode) { client in
            await client.withSamplingHandler { params in
                await prompts.record(params.messages[0].content)
                return .init(model: "test", role: .assistant, content: .text("data:,hi"))
            }
        }
        let content = try await client.callTool(name: "sample").content
        #expect(content == [.text("data:,hi", annotations: nil, meta: nil)])
        #expect(await prompts.values == [.text("data:,hello")])
        await client.disconnect()
        await server.stop()
    }

    @Test("A result with content and input requests is a server error")
    @available(*, deprecated, message: "Uses the deprecated roots and sampling APIs (SEP-2577)")
    func testContentAndInput() async throws {
        let server = await makeRoundTripServer()
        let client = try await connect(server) { await answerEverything($0) }
        defer { Task { await client.disconnect(); await server.stop() } }
        await #expect(throws: MCPError.self) { _ = try await client.callTool(name: "both") }
        do {
            _ = try await client.callTool(name: "both")
        } catch let error as MCPError {
            #expect(error.code == -32603)
        }
    }

    @Test(
        "An input-required result with nothing to answer is a server error",
        arguments: [Client.ProtocolMode.automatic, .handshake])
    @available(*, deprecated, message: "Uses the deprecated roots and sampling APIs (SEP-2577)")
    func testEmptyInputRequests(mode: Client.ProtocolMode) async throws {
        let calls = Counter()
        let server = await makeRoundTripServer(calls: calls)
        let client = try await connect(server, mode: mode) { await answerEverything($0) }
        defer { Task { await client.disconnect(); await server.stop() } }
        await #expect {
            _ = try await client.callTool(name: "empty")
        } throws: { error in
            (error as? MCPError)?.code == -32603
        }
        // Refused at once: no round is retried.
        #expect(await calls.value == 1)
    }

    @Test("Zero input-request limit refuses before any handler runs", arguments: [0, -1])
    func zeroInputRequests(limit: Int) async throws {
        let calls = Counter()
        let inputs = Counter()
        let server = await makeRoundTripServer(calls: calls)
        let client = try await connect(server, multiRoundTrip: .init(maximumInputRequests: limit)) { client in
            await client.setElicitationHandler { _, _ in
                await inputs.increment()
                return .init(action: .accept)
            }
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        await #expect(throws: MCPError.internalError(
            "tools/call: the server asked for 1 inputs at once, more than 0")) {
            _ = try await client.callTool(name: "confirm")
        }
        #expect(await calls.value == 1)
        #expect(await inputs.value == 0)
    }

    @Test("The client gives up after the configured rounds")
    func testMaxRounds() async throws {
        let calls = Counter()
        let server = await makeRoundTripServer(calls: calls)
        let client = try await connect(server, multiRoundTrip: .init(maximumRounds: 3))
        defer { Task { await client.disconnect(); await server.stop() } }
        await #expect(throws: MCPError.self) { _ = try await client.callTool(name: "forever") }
        #expect(await calls.value == 4)
    }

    @Test("A missing client handler fails the call")
    func testMissingHandler() async throws {
        let server = await makeRoundTripServer()
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }
        await #expect(throws: MCPError.methodNotFound("No handler registered for elicitation/create")) {
            _ = try await client.callTool(name: "confirm")
        }
    }

    @Test("For handshake clients the server fulfills input requests itself")
    @available(*, deprecated, message: "Uses the deprecated roots and sampling APIs (SEP-2577)")
    func testLegacyBridge() async throws {
        let calls = Counter()
        let elicitations = Counter()
        let server = await makeRoundTripServer(calls: calls)
        let client = try await connect(server, mode: .handshake) {
            await answerEverything($0, elicitations: elicitations)
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(await client.connectionInfo?.isStateless == false)

        let content = try await client.callTool(name: "confirm").content
        #expect(content == [.text("accept pending:confirm")])
        #expect(await calls.value == 2)
        #expect(await elicitations.value == 1)

        let rounds = try await client.send(CallTool.request(.init(name: "rounds"))).value
        #expect(text(rounds) == "root file:///work")
        let prompt = try await client.getPrompt(name: "p")
        #expect(prompt.messages == [.user(.text("About swift"))])

        // State sent by a handshake client is not part of its protocol and is dropped.
        let forged = try await client.send(
            CallTool.request(
                .init(
                    name: "confirm", inputResponses: ["confirm": .elicitation(.init(action: .decline))],
                    requestState: "forged"))
        ).value
        #expect(text(forged) == "accept pending:confirm")
    }

    @Test("The server bridge stops after the round limit")
    func testLegacyBridgeLimit() async throws {
        let calls = Counter()
        let server = await makeRoundTripServer(calls: calls)
        let client = try await connect(server, mode: .handshake)
        defer { Task { await client.disconnect(); await server.stop() } }
        await #expect(throws: MCPError.self) { _ = try await client.callTool(name: "forever") }
        #expect(await calls.value == MRTR.maxRounds)
    }

    @Test("A consume hook rejects a replayed requestState")
    func testReplayRejected() async throws {
        let seen = TokenLedger()
        let protection = try RequestStateProtection(
            keys: [Data(repeating: 7, count: 32)], consume: { id, _ in await seen.insert(id) })
        let server = await makeRoundTripServer(protection: protection)
        let client = try await connect(server, multiRoundTrip: .init(isEnabled: false))
        defer { Task { await client.disconnect(); await server.stop() } }

        let first = try await client.send(CallTool.request(.init(name: "confirm"))).value
        guard case .requests(_, requestState: let state?) = first.inputRequirement else {
            Issue.record("Expected requestState in inputRequirement, got \(String(describing: first.inputRequirement))")
            return
        }
        let answer: [String: InputResponse] = ["confirm": .elicitation(.init(action: .accept))]
        let retry = try await client.send(
            CallTool.request(.init(name: "confirm", inputResponses: answer, requestState: state))
        ).value
        #expect(text(retry) == "accept pending:confirm")
        await #expect {
            _ = try await client.send(
                CallTool.request(.init(name: "confirm", inputResponses: answer, requestState: state))
            ).value
        } throws: { error in
            (error as? MCPError)?.code == -32602
        }
    }

    @Test("A consume hook that throws fails the round with -32603, not as a replay")
    func testConsumeFailure() async throws {
        struct StoreDown: Error {}
        let protection = try RequestStateProtection(
            keys: [Data(repeating: 7, count: 32)], consume: { _, _ in throw StoreDown() })
        let server = await makeRoundTripServer(protection: protection)
        let client = try await connect(server, multiRoundTrip: .init(isEnabled: false))
        defer { Task { await client.disconnect(); await server.stop() } }

        let first = try await client.send(CallTool.request(.init(name: "confirm"))).value
        guard case .requests(_, requestState: let state?) = first.inputRequirement else {
            Issue.record("Expected requestState in inputRequirement, got \(String(describing: first.inputRequirement))")
            return
        }
        let answer: [String: InputResponse] = ["confirm": .elicitation(.init(action: .accept))]
        await #expect {
            _ = try await client.send(
                CallTool.request(.init(name: "confirm", inputResponses: answer, requestState: state))
            ).value
        } throws: { error in
            (error as? MCPError)?.code == -32603
        }
    }

    @Test("The client refuses a result with more input requests than the limit, before any handler runs")
    @available(*, deprecated, message: "Uses the deprecated roots and sampling APIs (SEP-2577)")
    func testInputRequestLimit() async throws {
        let server = Server(info: .init(name: "many", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, _ in
            var requests: [String: InputRequest] = [:]
            for index in 0..<17 { requests["e\(index)"] = .elicitation(message: "Q\(index)?") }
            return .inputRequired(.requests(requests, requestState: "s"))
        }
        let elicitations = Counter()
        let client = try await connect(server) { await answerEverything($0, elicitations: elicitations) }
        defer { Task { await client.disconnect(); await server.stop() } }

        await #expect {
            _ = try await client.callTool(name: "t")
        } throws: { error in
            (error as? MCPError)?.code == -32603
        }
        #expect(await elicitations.value == 0)
    }

    @Test("cancelRequest during a round cancels the running input handlers")
    func testCancelDuringRound() async throws {
        let server = await makeRoundTripServer()
        let started = Counter()
        let cancelled = Counter()
        let client = try await connect(server) { client in
            await client.setElicitationHandler { _, _ in
                await started.increment()
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    await cancelled.increment()
                    throw error
                }
                return .init(action: .accept)
            }
        }
        defer { Task { await client.disconnect(); await server.stop() } }

        let context = try await client.send(CallTool.request(.init(name: "confirm")))
        try #require(await eventually { await started.value > 0 })
        try await client.cancelRequest(context.id)
        await #expect(throws: (any Error).self) { _ = try await context.value }
        #expect(await eventually { await cancelled.value == 1 })
    }

    @Test("cancelRequest right after send ends the exchange before any round")
    @available(*, deprecated, message: "Uses the deprecated roots and sampling APIs (SEP-2577)")
    func testCancelBeforeFirstResponse() async throws {
        let server = await makeRoundTripServer()
        let elicitations = Counter()
        let client = try await connect(server) { await answerEverything($0, elicitations: elicitations) }
        defer { Task { await client.disconnect(); await server.stop() } }

        let context = try await client.send(CallTool.request(.init(name: "confirm")))
        try await client.cancelRequest(context.id)
        await #expect(throws: (any Error).self) { _ = try await context.value }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await elicitations.value == 0)
    }

    @Test("disconnect cancels the input handlers of a round in progress")
    func testDisconnectCancelsRound() async throws {
        let server = await makeRoundTripServer()
        let started = Counter()
        let cancelled = Counter()
        let client = try await connect(server) { client in
            await client.setElicitationHandler { _, _ in
                await started.increment()
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    await cancelled.increment()
                    throw error
                }
                return .init(action: .accept)
            }
        }
        let context = try await client.send(CallTool.request(.init(name: "confirm")))
        try #require(await eventually { await started.value > 0 })
        await client.disconnect()
        await #expect(throws: (any Error).self) { _ = try await context.value }
        #expect(await eventually { await cancelled.value == 1 })
        await server.stop()
    }

    @Test("The handshake bridge waits between state-only rounds")
    func testBridgeBackoff() async throws {
        let calls = Counter()
        let server = Server(info: .init(name: "poll", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, _ in
            await calls.increment()
            if await calls.value < 3 { return .inputRequired(.requestState("working")) }
            return .init(content: [.text("done")])
        }
        let client = try await connect(server, mode: .handshake)
        defer { Task { await client.disconnect(); await server.stop() } }

        let start = ContinuousClock.now
        let content = try await client.callTool(name: "job").content
        #expect(content == [.text("done")])
        #expect(ContinuousClock.now - start >= .milliseconds(150))
        #expect(await calls.value == 3)
    }

    @Test("The handshake bridge checks client capabilities without strict mode")
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func testBridgeChecksCapabilities() async throws {
        let server = await makeRoundTripServer()
        let samplings = Counter()
        let client = try await connect(server, mode: .handshake, capabilities: .init(roots: .init())) { client in
            await client.withSamplingHandler { _ in
                await samplings.increment()
                return .init(model: "test", role: .assistant, content: .text("Hello"))
            }
        }
        defer { Task { await client.disconnect(); await server.stop() } }

        await #expect {
            _ = try await client.callTool(name: "rounds")
        } throws: { error in
            (error as? MCPError)?.code == -32021
        }
        #expect(await samplings.value == 0)
    }

    @Test("A client error to a bridged request fails the call with -32603")
    func testBridgeClientError() async throws {
        let server = await makeRoundTripServer()
        let client = try await connect(server, mode: .handshake) { client in
            await client.setElicitationHandler { _, _ in throw MCPError.invalidParams("no UI") }
        }
        defer { Task { await client.disconnect(); await server.stop() } }

        await #expect {
            _ = try await client.callTool(name: "confirm")
        } throws: { error in
            guard let error = error as? MCPError, error.code == -32603 else { return false }
            return error.localizedDescription.contains(CreateElicitation.name)
        }
    }

    @Test("Cancelling a bridged call withdraws its input request and calls the handler no more")
    func testBridgeCancellation() async throws {
        let calls = Counter()
        let server = await makeRoundTripServer(calls: calls)
        let cancellations = CancelLog()
        let started = Counter()
        // The client may run this handler in its receive loop, so it is
        // released once the call is cancelled.
        let (gate, open) = AsyncStream<Void>.makeStream()
        let client = try await connect(server, mode: .handshake) { client in
            await client.setElicitationHandler { _, _ in
                await started.increment()
                for await _ in gate { break }
                return .init(action: .accept)
            }
            await client.addNotificationHandler(for: CancelledNotification.self) { message in
                await cancellations.add(message.params.requestID)
            }
        }
        defer { Task { await client.disconnect(); await server.stop() } }

        let context = try await client.send(CallTool.request(.init(name: "confirm")))
        try #require(await eventually { await started.value > 0 })
        try await client.cancelRequest(context.id)
        try await Task.sleep(for: .milliseconds(50))
        open.yield()
        #expect(await eventually { await !cancellations.ids.isEmpty })
        #expect(await cancellations.ids.count == 1)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await calls.value == 1)
    }

    @Test(
        "A bridged call cancelled before it asks for input sends no input request",
        .timeLimit(.minutes(2)))
    func testBridgeCancelledBeforeAsking() async throws {
        let (server, progress) = await makeLateAskingServer()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let peer = RawPeer(clientEnd)
        try await peer.start()
        try await peer.initialize(capabilities: #"{"elicitation":{}}"#)

        try await peer.send(#"{"jsonrpc":"2.0","id":"call","method":"tools/call","params":{"name":"late"}}"#)
        try #require(await eventually { await progress.started > 0 })
        try await peer.send(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"call"}}"#)
        #expect(await eventually { await progress.returned == 1 })
        try await Task.sleep(for: .milliseconds(100))
        try await peer.sync("after-return")

        let elicitation = await peer.first(within: .milliseconds(100)) {
            $0.objectValue?["method"]?.stringValue == CreateElicitation.name
        }
        #expect(elicitation == nil)
        await peer.stop()
        await server.stop()
    }

    @Test(
        "A bridged input request withdrawn while it is being sent is followed by notifications/cancelled",
        .timeLimit(.minutes(2)))
    func testBridgeWithdrawWhileSending() async throws {
        let (server, progress) = await makeLateAskingServer()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let peer = RawPeer(clientEnd)
        try await peer.start()
        try await peer.initialize(capabilities: #"{"elicitation":{}}"#)

        // The handler returns as the cancellation arrives, so the withdraw
        // lands before, during or after the registration of the request.
        let trials = 30
        for trial in 1...trials {
            try await peer.send(
                #"{"jsonrpc":"2.0","id":"call-\#(trial)","method":"tools/call","params":{"name":"gated"}}"#)
            try #require(await eventually { await progress.started >= trial })
            async let cancel: Void = peer.send(
                #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"call-\#(trial)"}}"#)
            await progress.release()
            try await cancel
            try #require(await eventually { await progress.returned >= trial })
        }
        try await Task.sleep(for: .milliseconds(100))
        try await peer.sync("after-trials")

        @Sendable func unanswered() async -> [Value] {
            let received = await peer.received
            let withdrawn = Set(
                received.compactMap { message -> Value? in
                    guard message.objectValue?["method"]?.stringValue == CancelledNotification.name else { return nil }
                    return message.objectValue?["params"]?.objectValue?["requestId"]
                })
            return received.compactMap { message -> Value? in
                guard message.objectValue?["method"]?.stringValue == CreateElicitation.name,
                    let id = message.objectValue?["id"], !withdrawn.contains(id)
                else { return nil }
                return id
            }
        }
        #expect(await eventually { await unanswered().isEmpty })
        #expect(await unanswered() == [], "input requests sent and never withdrawn")
        #expect(await progress.returned == trials)
        await peer.stop()
        await server.stop()
    }

    @Test("A batched call that needs bridged input does not block the connection")
    func testBatchedBridge() async throws {
        let server = await makeRoundTripServer()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        try await clientEnd.connect()
        defer { Task { await clientEnd.disconnect(); await server.stop() } }
        var incoming = await clientEnd.receive().makeAsyncIterator()

        func next() async throws -> Value { try JSONDecoder().decode(Value.self, from: try #require(try await incoming.next())) }
        try await clientEnd.send(
            Data(
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"elicitation":{}},"clientInfo":{"name":"raw","version":"1"}}}"#
                    .utf8))
        _ = try await next()
        try await clientEnd.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        try await clientEnd.send(
            Data(#"[{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"confirm"}}]"#.utf8))
        let elicitation = try await next()
        #expect(elicitation.objectValue?["method"]?.stringValue == CreateElicitation.name)
        let id = String(decoding: try JSONEncoder().encode(try #require(elicitation.objectValue?["id"])), as: UTF8.self)
        try await clientEnd.send(Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"action":"accept"}}"#.utf8))
        let batch = try await next()
        #expect(batch.arrayValue?.first?.objectValue?["id"] == 2)
        #expect(batch.arrayValue?.first?.objectValue?["result"] != nil)
    }
}

private struct AsyncRequestStateCodec: RequestStateCodec {
    let inner: AESGCMRequestStateCodec
    let sealCalls = Counter()
    let unsealCalls = Counter()

    init(key: Data) throws {
        self.inner = try AESGCMRequestStateCodec(keys: [key])
    }

    func seal(_ payload: Data) async throws -> String {
        await Task.yield()
        await sealCalls.increment()
        return "async." + (try inner.seal(payload))
    }

    func unseal(_ token: String) async throws -> Data {
        await Task.yield()
        await unsealCalls.increment()
        guard token.hasPrefix("async.") else {
            throw InvalidRequestStateError("missing prefix")
        }
        return try inner.unseal(String(token.dropFirst("async.".count)))
    }
}

private actor TokenLedger {
    private var seen: Set<String> = []
    func insert(_ id: String) -> Bool { seen.insert(id).inserted }
}

private actor CancelLog {
    private(set) var ids: [ID?] = []
    func add(_ id: ID?) { ids.append(id) }
}

private actor AskProgress {
    private(set) var started = 0
    private(set) var returned = 0
    private var released = 0
    func start() { started += 1 }
    func finish() { returned += 1 }
    func release() { released += 1 }
    func isReleased(_ round: Int) -> Bool { released >= round }
}

/// A server whose tools ignore cancellation and then ask for an
/// elicitation: `late` once its call is cancelled, `gated` once the test
/// calls `release()`.
private func makeLateAskingServer() async -> (Server, AskProgress) {
    let progress = AskProgress()
    let server = Server(info: .init(name: "late", version: "1.0"), capabilities: .init(tools: .init()))
    await server.setHandler(for: CallTool.self) { params, _ in
        if params.inputResponses != nil {
            return .init(content: [.text("answered", annotations: nil, meta: nil)])
        }
        await progress.start()
        let round = await progress.started
        switch params.name {
        case "late":
            for _ in 0..<1000 where !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        default:
            for _ in 0..<1000 where await !progress.isReleased(round) { try? await Task.sleep(for: .microseconds(100)) }
        }
        await progress.finish()
        return .inputRequired(.requests(["confirm": .elicitation(message: "Proceed?")]))
    }
    return (server, progress)
}

// #539: 2026-07-28 removed `elicitationId` from URL-mode elicitation; 2025-11-25 requires it.
@Suite("URL elicitation without an elicitationId", .timeLimit(.minutes(2)))
struct URLElicitationWithoutIDTests {
    private static let url = "https://example.com/connect"

    private func makeServer(elicitationID: String = "") async -> Server {
        let server = Server(info: .init(name: "url", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, _ in
            if let reply = params.inputResponses?["eu"]?.elicitation {
                return .init(content: [.text(reply.action.rawValue)])
            }
            return .inputRequired(
                .requests(
                    ["eu": .elicitation(message: "Connect", url: Self.url, elicitationID: elicitationID)],
                    requestState: "s"))
        }
        return server
    }

    /// Connects a raw client end at 2025-11-25 and returns a reader for what the server sends.
    private func handshake(
        _ server: Server
    ) async throws -> (InMemoryTransport, () async throws -> Value) {
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        try await clientEnd.connect()
        var incoming = await clientEnd.receive().makeAsyncIterator()
        let next: () async throws -> Value = {
            try JSONDecoder().decode(Value.self, from: try #require(try await incoming.next()))
        }
        try await clientEnd.send(
            Data(
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"elicitation":{"url":{}}},"clientInfo":{"name":"raw","version":"1"}}}"#
                    .utf8))
        _ = try await next()
        try await clientEnd.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        try await clientEnd.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"connect"}}"#.utf8))
        return (clientEnd, next)
    }

    @Test("2026-07-28: input_required leaves elicitationId out, even when the handler set one",
          arguments: ["", "abc"])
    func statelessWire(elicitationID: String) async throws {
        let server = await makeServer(elicitationID: elicitationID)
        let (client, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        try await client.connect()
        var incoming = await client.receive().makeAsyncIterator()
        let meta =
            #"{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{"elicitation":{"url":{}}}}"#
        try await client.send(
            Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"connect","_meta":\#(meta)}}"#.utf8))
        let reply = try JSONDecoder().decode(Value.self, from: try #require(try await incoming.next()))
        let params = reply.objectValue?["result"]?.objectValue?["inputRequests"]?.objectValue?["eu"]?
            .objectValue?["params"]?.objectValue
        #expect(params?["url"] == .string(Self.url))
        #expect(params?["mode"] == "url")
        #expect(params?.keys.contains("elicitationId") == false)
        await client.disconnect()
        await server.stop()
    }

    @Test("2026-07-28: the client handler gets .url with an empty ID")
    func statelessClient() async throws {
        let received = Recorder<CreateElicitation.Parameters>()
        let server = await makeServer()
        let client = try await connect(
            server, capabilities: .init(elicitation: .init(form: .init(), url: .init()))
        ) { client in
            await client.setElicitationHandler { params, _ in
                await received.record(params)
                return .init(action: .accept)
            }
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(await client.connectionInfo?.isStateless == true)

        let result = try await client.callTool(name: "connect")
        #expect(result.content == [.text("accept")])
        let delivered = await received.values
        #expect(delivered.count == 1)
        guard case .url(let urlParams)? = delivered.first else {
            Issue.record("Expected URL mode, got \(String(describing: delivered.first))")
            return
        }
        #expect(urlParams.url == Self.url)
        #expect(urlParams.elicitationID == "")
    }

    @Test("v2 task snapshots leave elicitationId out of input requests")
    func taskSnapshot() throws {
        let record = TaskRecord(
            id: "t", protocolVersion: "2026-07-28", method: "tools/call", createdAt: Date(),
            status: .inputRequired,
            inputRequests: ["eu": .elicitation(message: "Connect", url: Self.url, elicitationID: "abc")])
        let snapshot = record.snapshot(detailed: true)
        let encoded = try Value(encoding: snapshot)
        let params = encoded.objectValue?["inputRequests"]?.objectValue?["eu"]?.objectValue?["params"]?
            .objectValue
        #expect(params?["url"] == .string(Self.url))
        #expect(params?.keys.contains("elicitationId") == false)
        // The stored request keeps its ID.
        #expect(record.inputRequests["eu"] == .elicitation(message: "Connect", url: Self.url, elicitationID: "abc"))
    }

    @Test("A hand-built v2 task snapshot leaves elicitationId out, over the wire too")
    func handBuiltTaskSnapshot() async throws {
        let request = InputRequest.elicitation(message: "Connect", url: Self.url, elicitationID: "abc")
        let snapshot = TaskSnapshot(
            taskID: "t", status: .inputRequired, createdAt: Date(), inputRequests: ["eu": request])
        let params = try Value(encoding: snapshot).objectValue?["inputRequests"]?.objectValue?["eu"]?
            .objectValue?["params"]?.objectValue
        #expect(params?["url"] == .string(Self.url))
        #expect(params?.keys.contains("elicitationId") == false)
        #expect(snapshot.inputRequests?["eu"] == request)

        // A custom tasks/get handler returns it as is.
        let server = Server(info: .init(name: "url", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: GetTask.self) { _, _ in snapshot }
        let (client, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        try await client.connect()
        var incoming = await client.receive().makeAsyncIterator()
        let meta =
            #"{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
        try await client.send(
            Data(#"{"jsonrpc":"2.0","id":1,"method":"tasks/get","params":{"taskId":"t","_meta":\#(meta)}}"#.utf8))
        let reply = try JSONDecoder().decode(Value.self, from: try #require(try await incoming.next()))
        let wire = reply.objectValue?["result"]?.objectValue?["inputRequests"]?.objectValue?["eu"]?
            .objectValue?["params"]?.objectValue
        #expect(wire?["url"] == .string(Self.url))
        #expect(wire?.keys.contains("elicitationId") == false)
        await client.disconnect()
        await server.stop()
    }

    @Test("2025-11-25: an input request without an ID is sent with a generated one")
    func handshakeBridge() async throws {
        let server = await makeServer()
        let (clientEnd, next) = try await handshake(server)
        let request = try await next().objectValue
        #expect(request?["method"] == "elicitation/create")
        let params = request?["params"]?.objectValue
        #expect(params?["url"] == .string(Self.url))
        let generated = try #require(params?["elicitationId"]?.stringValue)
        #expect(!generated.isEmpty)

        let id = try #require(request?["id"])
        let answer: Value = ["jsonrpc": "2.0", "id": id, "result": ["action": "accept"]]
        try await clientEnd.send(try JSONEncoder().encode(answer))
        let result = try await next().objectValue?["result"]?.objectValue
        #expect(result?["content"] == [["type": "text", "text": "accept"]])
        await clientEnd.disconnect()
        await server.stop()
    }

    @Test("2025-11-25: an input request's own ID is sent as is")
    func handshakeBridgeKeepsID() async throws {
        let server = await makeServer(elicitationID: "abc")
        let (clientEnd, next) = try await handshake(server)
        let request = try await next().objectValue
        #expect(request?["params"]?.objectValue?["elicitationId"] == "abc")
        await clientEnd.disconnect()
        await server.stop()
    }

    @Test("2025-11-25: requestElicitation with an empty elicitationID throws and sends nothing")
    func handshakeDirect() async throws {
        let thrown = Recorder<MCPError>()
        let server = Server(info: .init(name: "url", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, context in
            do {
                _ = try await context.requestElicitation(
                    message: "Connect", url: URL(string: Self.url)!, elicitationID: "")
            } catch let error as MCPError {
                await thrown.record(error)
            }
            return .init(content: [.text("done")])
        }
        let (clientEnd, next) = try await handshake(server)
        // The next message is the tools/call result, not an elicitation/create request.
        let response = try await next().objectValue
        #expect(response?["id"] == 2)
        #expect(response?["result"]?.objectValue?["content"] == [["type": "text", "text": "done"]])
        #expect(
            await thrown.values
                == [.invalidParams("elicitationID must not be empty: 2025-11-25 requires elicitationId")])
        await clientEnd.disconnect()
        await server.stop()
    }

    @Test("2025-11-25: the client refuses a URL-mode request without elicitationId")
    func handshakeClientRefuses() async throws {
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        let client = Client(
            info: .init(name: "c", version: "1"),
            capabilities: .init(elicitation: .init(form: .init(), url: .init())), configuration: .handshake)
        let received = Recorder<CreateElicitation.Parameters>()
        await client.setElicitationHandler { params, _ in
            await received.record(params)
            return .decline
        }
        try await serverEnd.connect()
        var incoming = await serverEnd.receive().makeAsyncIterator()
        defer { Task { await client.disconnect(); await serverEnd.disconnect() } }
        let connecting = Task { try await client.connect(transport: clientEnd) }
        let initialize = try JSONDecoder().decode(Value.self, from: #require(try await incoming.next()))
        let initID = try #require(initialize.objectValue?["id"])
        let reply: Value = [
            "jsonrpc": "2.0", "id": initID,
            "result": ["protocolVersion": "2025-11-25", "capabilities": [:],
                       "serverInfo": ["name": "s", "version": "1"]],
        ]
        try await serverEnd.send(JSONEncoder().encode(reply))
        _ = try await connecting.value
        _ = try await incoming.next()  // notifications/initialized

        for (id, elicitationID) in [("missing", nil), ("empty", "")] as [(String, String?)] {
            var params: [String: Value] = ["mode": "url", "message": "Connect", "url": .string(Self.url)]
            if let elicitationID { params["elicitationId"] = .string(elicitationID) }
            let request: Value = [
                "jsonrpc": "2.0", "id": .string(id), "method": "elicitation/create", "params": .object(params),
            ]
            try await serverEnd.send(JSONEncoder().encode(request))
            let response = try JSONDecoder().decode(Value.self, from: #require(try await incoming.next()))
            expectWire(response, matches: ["id": .string(id), "error": [
                "code": -32602,
                "message": "Invalid params: URL-mode elicitation requires elicitationId at this protocol version",
            ]])
        }
        #expect(await received.values.isEmpty)
    }
}
