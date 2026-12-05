import Testing

import struct Foundation.Date
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder
import class Foundation.JSONSerialization

@testable import MCP

@Suite("Meta Fields")
struct MetaFieldsTests {
    private struct Payload: Codable, Hashable, Sendable {
        let message: String
    }

    private enum TestMethod: Method {
        static let name = "test.general"
        typealias Parameters = Payload
        typealias Result = Payload
    }

    @Test("Tool encoding and decoding with general fields")
    func testToolGeneralFields() throws {
        let meta = Metadata(fields: [
            "vendor.example/outputTemplate": .string("ui://widget/kanban-board.html")
        ])

        let tool = Tool(
            name: "kanban-board",
            description: "Display kanban widget",
            inputSchema: try Value(encoding: ["type": "object"]),
            title: "Kanban Board",
            meta: meta
        )

        let data = try JSONEncoder().encode(tool)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        let metaObject = json?["_meta"] as? [String: Any]
        #expect(
            metaObject?["vendor.example/outputTemplate"] as? String
                == "ui://widget/kanban-board.html")

        let decoded = try JSONDecoder().decode(Tool.self, from: data)
        #expect(
            decoded.meta?["vendor.example/outputTemplate"]
                == .string("ui://widget/kanban-board.html")
        )
    }

    @Test("Meta keys allow nested prefixes")
    func testMetaKeyNestedPrefixes() throws {
        let meta = Metadata(fields: [
            "vendor.example/toolInvocation/invoking": .bool(true)
        ])

        let tool = Tool(
            name: "invoke",
            description: "Invoke tool",
            inputSchema: [:],
            meta: meta
        )

        let data = try JSONEncoder().encode(tool)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let metaObject = json?["_meta"] as? [String: Any]
        #expect(metaObject?["vendor.example/toolInvocation/invoking"] as? Bool == true)

        let decoded = try JSONDecoder().decode(Tool.self, from: data)
        #expect(decoded.meta?["vendor.example/toolInvocation/invoking"] == .bool(true))
    }

    @Test("Resource content encodes meta")
    func testResourceContentGeneralFields() throws {
        let meta = Metadata(fields: [
            "vendor.example/widgetPrefersBorder": .bool(true)
        ])

        let content = Resource.Content.text(
            "<div>Widget</div>",
            uri: "ui://widget/kanban-board.html",
            mimeType: "text/html",
            meta: meta
        )

        let data = try JSONEncoder().encode(content)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let metaObject = json?["_meta"] as? [String: Any]

        #expect(metaObject?["vendor.example/widgetPrefersBorder"] as? Bool == true)

        let decoded = try JSONDecoder().decode(Resource.Content.self, from: data)
        #expect(decoded.meta?["vendor.example/widgetPrefersBorder"] == .bool(true))
    }

    @Test("Initialize.Result encoding with meta")
    func testInitializeResultGeneralFields() throws {
        let meta = Metadata(fields: ["vendor.example/build": .string("v1.0.0")])

        let result = Initialize.Result(
            protocolVersion: "2024-11-05",
            capabilities: Server.Capabilities(),
            serverInfo: Implementation(name: "test", version: "1.0"),
            instructions: "Test server",
            meta: meta
        )

        let data = try JSONEncoder().encode(result)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        let metaObject = json?["_meta"] as? [String: Any]
        #expect(metaObject?["vendor.example/build"] as? String == "v1.0.0")

        let decoded = try JSONDecoder().decode(Initialize.Result.self, from: data)
        #expect(decoded.meta?["vendor.example/build"] == .string("v1.0.0"))
    }

    @Test("ListTools.Result encoding with meta")
    func testListToolsResultGeneralFields() throws {
        let meta = Metadata(fields: ["vendor.example/page": .int(1)])

        let tool = Tool(
            name: "test",
            description: "A test tool",
            inputSchema: try Value(encoding: ["type": "object"])
        )

        let result = ListTools.Result(
            tools: [tool],
            nextCursor: "page2",
            meta: meta
        )

        let data = try JSONEncoder().encode(result)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        let metaObject = json?["_meta"] as? [String: Any]
        #expect(metaObject?["vendor.example/page"] as? Int == 1)

        let decoded = try JSONDecoder().decode(ListTools.Result.self, from: data)
        #expect(decoded.meta?["vendor.example/page"] == .int(1))
    }

    @Test("CallTool.Result encoding with meta")
    func testCallToolResultGeneralFields() throws {
        let meta = Metadata(fields: ["vendor.example/executionTime": .int(150)])

        let result = CallTool.Result(
            content: [.text("Result data")],
            isError: false,
            meta: meta
        )

        let data = try JSONEncoder().encode(result)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        let metaObject = json?["_meta"] as? [String: Any]
        #expect(metaObject?["vendor.example/executionTime"] as? Int == 150)

        let decoded = try JSONDecoder().decode(CallTool.Result.self, from: data)
        #expect(decoded.meta?["vendor.example/executionTime"] == .int(150))
    }

    @Test("ListResources.Result encoding with meta")
    func testListResourcesResultGeneralFields() throws {
        let meta = Metadata(fields: ["vendor.example/cacheControl": .string("max-age=3600")])

        let resource = Resource(
            name: "test.txt",
            uri: "file://test.txt",
            description: "Test resource",
            mimeType: "text/plain"
        )

        let result = ListResources.Result(
            resources: [resource],
            nextCursor: nil,
            meta: meta
        )

        let data = try JSONEncoder().encode(result)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]

        let metaObject = json["_meta"] as! [String: Any]
        #expect(metaObject["vendor.example/cacheControl"] as? String == "max-age=3600")

        let decoded = try JSONDecoder().decode(ListResources.Result.self, from: data)
        #expect(decoded.meta?["vendor.example/cacheControl"] == Value.string("max-age=3600"))
    }

    @Test("ReadResource.Result encoding with meta")
    func testReadResourceResultGeneralFields() throws {
        let meta = Metadata(fields: ["vendor.example/encoding": .string("utf-8")])

        let result = ReadResource.Result(
            contents: [.text("file contents", uri: "file://test.txt")],
            meta: meta
        )

        let data = try JSONEncoder().encode(result)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        let metaObject = json?["_meta"] as? [String: Any]
        #expect(metaObject?["vendor.example/encoding"] as? String == "utf-8")

        let decoded = try JSONDecoder().decode(ReadResource.Result.self, from: data)
        #expect(decoded.meta?["vendor.example/encoding"] == .string("utf-8"))
    }

    @Test("ListPrompts.Result encoding with meta")
    func testListPromptsResultGeneralFields() throws {
        let meta = Metadata(fields: ["vendor.example/category": .string("system")])

        let prompt = Prompt(
            name: "greeting",
            description: "A greeting prompt"
        )

        let result = ListPrompts.Result(
            prompts: [prompt],
            nextCursor: nil,
            meta: meta
        )

        let data = try JSONEncoder().encode(result)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        let metaObject = json?["_meta"] as? [String: Any]
        #expect(metaObject?["vendor.example/category"] as? String == "system")

        let decoded = try JSONDecoder().decode(ListPrompts.Result.self, from: data)
        #expect(decoded.meta?["vendor.example/category"] == .string("system"))
    }

    @Test("GetPrompt.Result encoding with meta")
    func testGetPromptResultGeneralFields() throws {
        let meta = Metadata(fields: ["vendor.example/version": .int(2)])

        let message = Prompt.Message.user("Hello")

        let result = GetPrompt.Result(
            messages: [message],
            description: "A test prompt",
            meta: meta
        )

        let data = try JSONEncoder().encode(result)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]

        let metaObject = json["_meta"] as! [String: Any]
        #expect(metaObject["vendor.example/version"] as? Int == 2)

        let decoded = try JSONDecoder().decode(GetPrompt.Result.self, from: data)
        #expect(decoded.meta?["vendor.example/version"] == Value.int(2))
    }

    @Test("CreateSamplingMessage.Result encoding with meta")
    func testSamplingResultGeneralFields() throws {
        let meta = Metadata(fields: ["vendor.example/model-version": .string("gpt-4-0613")])

        let result = CreateSamplingMessage.Result(
            model: "gpt-4",
            stopReason: .endTurn,
            role: .assistant,
            content: .text("Hello!"),
            meta: meta
        )

        let data = try JSONEncoder().encode(result)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        let metaObject = json?["_meta"] as? [String: Any]
        #expect(metaObject?["vendor.example/model-version"] as? String == "gpt-4-0613")

        let decoded = try JSONDecoder().decode(CreateSamplingMessage.Result.self, from: data)
        #expect(decoded.meta?["vendor.example/model-version"] == .string("gpt-4-0613"))
    }

    @Test("CreateElicitation.Result encoding with meta")
    func testElicitationResultGeneralFields() throws {
        let meta = Metadata(fields: ["vendor.example/timestamp": .int(1_640_000_000)])

        let result = CreateElicitation.Result(
            action: .accept,
            content: ["response": .string("user input")],
            meta: meta
        )

        let data = try JSONEncoder().encode(result)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        let metaObject = json?["_meta"] as? [String: Any]
        #expect(metaObject?["vendor.example/timestamp"] as? Int == 1_640_000_000)

        let decoded = try JSONDecoder().decode(CreateElicitation.Result.self, from: data)
        #expect(decoded.meta?["vendor.example/timestamp"] == .int(1_640_000_000))
    }

    struct MetaWireCase: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let isEnvelope: Bool
        let encodeAndVerifyRoundTrip: @Sendable () throws -> Value

        init<T: Codable & Equatable & Sendable>(
            _ name: String,
            isEnvelope: Bool = false,
            make: @escaping @Sendable (Metadata) -> T
        ) {
            self.testDescription = name
            self.isEnvelope = isEnvelope
            self.encodeAndVerifyRoundTrip = {
                let meta = Metadata(fields: ["k": .string("v")])
                let original = make(meta)
                let data = try JSONEncoder().encode(original)
                let decoded = try JSONDecoder().decode(T.self, from: data)
                #expect(decoded == original, "Round-trip equality failed for \(name)")
                return try JSONDecoder().decode(Value.self, from: data)
            }
        }
    }

    static let metaWireCases: [MetaWireCase] = [
        MetaWireCase("DiscoverServer.Result") {
            DiscoverServer.Result(
                supportedVersions: [Version.v2026_07_28],
                capabilities: .init(),
                meta: $0
            )
        },
        MetaWireCase("Initialize.Result") {
            Initialize.Result(
                protocolVersion: Version.v2025_11_25,
                capabilities: .init(),
                serverInfo: .init(name: "s", version: "1"),
                meta: $0
            )
        },
        MetaWireCase("Request<Ping>", isEnvelope: true) {
            Ping.request(id: .number(1), meta: $0)
        },
        MetaWireCase("Message<InitializedNotification>", isEnvelope: true) {
            Message<InitializedNotification>(
                Empty(),
                meta: $0
            )
        },
        MetaWireCase("ServerCard") {
            ServerCard(name: "com.example/s", version: "1.0.0", description: "Server", meta: $0)
        },
        MetaWireCase("Skill") {
            Skill(uri: "skill://s/SKILL.md", frontmatter: ["name": "s"], resources: .dynamic, meta: $0)
        },
        MetaWireCase("ListSkills.Result") {
            ListSkills.Result(skills: [], meta: $0)
        },
        MetaWireCase("GetSkill.Result") {
            GetSkill.Result(
                skill: Skill(uri: "skill://s/SKILL.md", frontmatter: ["name": "s"], resources: .dynamic),
                meta: $0
            )
        },
        MetaWireCase("ReadResourceDirectory.Result") {
            ReadResourceDirectory.Result(resources: [], meta: $0)
        },
        MetaWireCase("OpenSubscriptionStream.Result") {
            OpenSubscriptionStream.Result(meta: $0)
        },
        MetaWireCase("TaskSnapshot") {
            TaskSnapshot(
                taskID: "t1",
                status: .working,
                createdAt: Date(timeIntervalSince1970: 1_767_225_600),
                lastUpdatedAt: Date(timeIntervalSince1970: 1_767_225_600),
                meta: $0
            )
        },
        MetaWireCase("Request<GetTask>", isEnvelope: true) {
            GetTask.request(.init(taskID: "t1"), id: .number(1), meta: $0)
        },
        MetaWireCase("Request<UpdateTask>", isEnvelope: true) {
            UpdateTask.request(.init(taskID: "t1", inputResponses: [:]), id: .number(1), meta: $0)
        },
        MetaWireCase("Request<CancelTask>", isEnvelope: true) {
            CancelTask.request(.init(taskID: "t1"), id: .number(1), meta: $0)
        },
        MetaWireCase("Request<GetTaskPayload>", isEnvelope: true) {
            GetTaskPayload.request(.init(taskID: "t1"), id: .number(1), meta: $0)
        },
        MetaWireCase("ListTasks.Result") {
            ListTasks.Result(tasks: [], meta: $0)
        },
        MetaWireCase("CreateElicitation.Parameters.Form") {
            CreateElicitation.Parameters.Form(message: "Enter", meta: $0)
        },
        MetaWireCase("CreateElicitation.Parameters.URLMode") {
            CreateElicitation.Parameters.URLMode(
                message: "Auth",
                url: "https://example.com",
                elicitationID: "e1",
                meta: $0
            )
        },
        MetaWireCase("CreateElicitation.Result") {
            CreateElicitation.Result(action: .accept, meta: $0)
        },
        MetaWireCase("Root") {
            Root(uri: "file:///tmp", meta: $0)
        },
        MetaWireCase("ListRoots.Result") {
            ListRoots.Result(roots: [], meta: $0)
        },
        MetaWireCase("Sampling.Message") {
            Sampling.Message.user(.text("hi"), meta: $0)
        },
        MetaWireCase("Sampling.ToolUseContent") {
            Sampling.ToolUseContent(id: "u1", name: "t", input: [:], meta: $0)
        },
        MetaWireCase("Sampling.ToolResultContent") {
            Sampling.ToolResultContent(toolUseID: "u1", content: [.text("ok")], meta: $0)
        },
        MetaWireCase("CreateSamplingMessage.Parameters") {
            CreateSamplingMessage.Parameters(messages: [.user(.text("hi"))], maxTokens: 10, meta: $0)
        },
        MetaWireCase("CreateSamplingMessage.Result") {
            CreateSamplingMessage.Result(model: "m", role: .assistant, content: .text("hi"), meta: $0)
        },
        MetaWireCase("Complete.Result") {
            Complete.Result(completion: .init(values: ["a"]), meta: $0)
        },
        MetaWireCase("Prompt") {
            Prompt(name: "p", meta: $0)
        },
        MetaWireCase("ListPrompts.Result") {
            ListPrompts.Result(prompts: [], meta: $0)
        },
        MetaWireCase("GetPrompt.Result") {
            GetPrompt.Result(messages: [], meta: $0)
        },
        MetaWireCase("Resource") {
            Resource(name: "r", uri: "file:///r", meta: $0)
        },
        MetaWireCase("Resource.Content") {
            Resource.Content.text("hi", uri: "file:///r", meta: $0)
        },
        MetaWireCase("Resource.Template") {
            Resource.Template(uriTemplate: "file:///{id}", name: "t", meta: $0)
        },
        MetaWireCase("ListResources.Result") {
            ListResources.Result(resources: [], meta: $0)
        },
        MetaWireCase("ReadResource.Result") {
            ReadResource.Result(contents: [], meta: $0)
        },
        MetaWireCase("ListResourceTemplates.Result") {
            ListResourceTemplates.Result(templates: [], meta: $0)
        },
        MetaWireCase("Tool") {
            Tool(name: "t", description: "d", inputSchema: ["type": "object"], meta: $0)
        },
        MetaWireCase("ListTools.Result") {
            ListTools.Result(tools: [], meta: $0)
        },
        MetaWireCase("CallTool.Parameters") {
            CallTool.Parameters(name: "t", meta: $0)
        },
        MetaWireCase("CallTool.Result") {
            CallTool.Result(content: [.text("ok")], meta: $0)
        },
    ]

    @Test(
        "Every public type with meta encodes as wire _meta and round-trips",
        arguments: MetaFieldsTests.metaWireCases
    )
    func testAllMetaTypesEncodeAsWireMeta(_ testCase: MetaWireCase) throws {
        let encoded = try testCase.encodeAndVerifyRoundTrip()
        if testCase.isEnvelope {
            expectWire(encoded, matches: ["params": ["_meta": ["k": "v"]]])
            expectWireLacks(encoded, "meta")
            let params = try #require(encoded.objectValue?["params"])
            expectWireLacks(params, "meta")
        } else {
            expectWire(encoded, matches: ["_meta": ["k": "v"]])
            expectWireLacks(encoded, "meta")
        }
    }

    @Test("Metadata supports empty init, dictionary literals, and settable subscript")
    func testMetadataEmptyLiteralAndSettableSubscript() throws {
        let empty = Metadata()
        #expect(empty.fields.isEmpty)
        #expect(empty["a"] == nil)
        #expect(empty.progressToken == nil)
        #expect(try wireString(empty) == "{}")

        var meta: Metadata = ["a": 1, "b": "two"]
        #expect(meta["a"] == .int(1))
        #expect(meta["b"] == .string("two"))
        #expect(meta == Metadata(fields: ["a": 1, "b": "two"]))

        meta["x"] = .bool(true)
        meta["a"] = nil
        meta["b"] = "updated"
        #expect(meta["x"] == .bool(true))
        #expect(meta["a"] == nil)
        #expect(meta["b"] == .string("updated"))
        #expect(try wireString(meta) == #"{"b":"updated","x":true}"#)

        let decoded = try JSONDecoder().decode(Metadata.self, from: try JSONEncoder().encode(meta))
        #expect(decoded == meta)

        meta["progressToken"] = "tok-1"
        #expect(meta.progressToken == "tok-1")
        meta["progressToken"] = nil
        #expect(meta.progressToken == nil)
    }
}
