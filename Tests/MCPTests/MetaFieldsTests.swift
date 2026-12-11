import Testing

import struct Foundation.Data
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
            role: .assistant,
            content: .text("Hello!"),
            stopReason: .endTurn,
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
        MetaWireCase("Ping.Result") {
            Ping.Result(meta: $0)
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
        MetaWireCase("UpdateTask.Result") {
            UpdateTask.Result(meta: $0)
        },
        MetaWireCase("SubscribeToResource.Result") {
            SubscribeToResource.Result(meta: $0)
        },
        MetaWireCase("UnsubscribeFromResource.Result") {
            UnsubscribeFromResource.Result(meta: $0)
        },
        MetaWireCase("SetLoggingLevel.Result") {
            SetLoggingLevel.Result(meta: $0)
        },
        MetaWireCase("InputRequest.listRoots", isEnvelope: true) {
            InputRequest.listRoots(meta: $0)
        },
        MetaWireCase("InputRequest.elicitation(message:requestedSchema:meta:)", isEnvelope: true) {
            InputRequest.elicitation(message: "Enter", meta: $0)
        },
        MetaWireCase("InputRequest.elicitation(message:url:elicitationID:meta:)", isEnvelope: true) {
            InputRequest.elicitation(
                message: "Auth",
                url: "https://example.com",
                elicitationID: "elicit-2",
                meta: $0
            )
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
        MetaWireCase("CancelTask.Result (stateless)") {
            CancelTask.Result(meta: $0)
        },
        MetaWireCase("Notification.message(meta:)", isEnvelope: true) {
            ToolListChangedNotification.message(meta: $0)
        },
        MetaWireCase("Notification.message(_:meta:)", isEnvelope: true) {
            ResourceUpdatedNotification.message(.init(uri: "file:///a.txt"), meta: $0)
        },
        MetaWireCase("ResourceUpdatedNotification.message(uri:meta:)", isEnvelope: true) {
            ResourceUpdatedNotification.message(uri: "file:///a.txt", meta: $0)
        },
        MetaWireCase("ElicitationCompleteNotification.message(elicitationID:meta:)", isEnvelope: true) {
            ElicitationCompleteNotification.message(elicitationID: "elicit-1", meta: $0)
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
        MetaWireCase("Sampling.Message.Content.ContentBlock.text") {
            Sampling.Message.Content.ContentBlock.text("hi", meta: $0)
        },
        MetaWireCase("Sampling.Message.Content.ContentBlock.image") {
            Sampling.Message.Content.ContentBlock.image(Data([0x89, 0x50]), mimeType: "image/png", meta: $0)
        },
        MetaWireCase("Sampling.Message.Content.ContentBlock.audio") {
            Sampling.Message.Content.ContentBlock.audio(Data([0x52, 0x49]), mimeType: "audio/wav", meta: $0)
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

    @Test("Notification.message factories encode nested _meta and omit params when empty")
    func testNotificationMessageFactoryMeta() throws {
        let nested: Metadata = [
            "vendor.example/trace": .object([
                "spanId": .string("abc"),
                "tags": .array([.string("a"), .int(2)]),
            ])
        ]

        let emptyNoMeta = ToolListChangedNotification.message()
        let emptyNoMetaValue = try Value(encoding: emptyNoMeta)
        expectWireLacks(emptyNoMetaValue, "params")

        let emptyWithMeta = ToolListChangedNotification.message(meta: nested)
        let emptyWithMetaData = try JSONEncoder().encode(emptyWithMeta)
        let emptyWithMetaValue = try JSONDecoder().decode(Value.self, from: emptyWithMetaData)
        expectWire(
            emptyWithMetaValue,
            matches: [
                "jsonrpc": "2.0",
                "method": "notifications/tools/list_changed",
                "params": ["_meta": ["vendor.example/trace": ["spanId": "abc", "tags": ["a", 2]]]],
            ])
        let decodedEmpty = try JSONDecoder().decode(
            Message<ToolListChangedNotification>.self, from: emptyWithMetaData)
        #expect(decodedEmpty == emptyWithMeta)

        let paramWithMeta = ResourceUpdatedNotification.message(
            .init(uri: "file:///notes.md"), meta: nested)
        let paramData = try JSONEncoder().encode(paramWithMeta)
        let paramValue = try JSONDecoder().decode(Value.self, from: paramData)
        expectWire(
            paramValue,
            matches: [
                "jsonrpc": "2.0",
                "method": "notifications/resources/updated",
                "params": [
                    "uri": "file:///notes.md",
                    "_meta": ["vendor.example/trace": ["spanId": "abc", "tags": ["a", 2]]],
                ],
            ])
        let decodedParam = try JSONDecoder().decode(
            Message<ResourceUpdatedNotification>.self, from: paramData)
        #expect(decodedParam == paramWithMeta)
    }

    @Test("CancelTask.Result preserves nested _meta at 2026-07-28 and syncs with TaskSnapshot.meta")
    func testCancelTaskResultMeta() throws {
        let nested: Metadata = ["vendor.example/audit": .object(["actor": .string("bot"), "seq": .int(7)])]
        let updated: Metadata = ["vendor.example/audit": .object(["actor": .string("ops"), "seq": .int(8)])]

        // 2026-07-28 acknowledgement without _meta still encodes as {}.
        let bare = CancelTask.Result()
        #expect(try wireString(bare) == "{}")
        #expect(bare.meta == nil)

        // 2026-07-28 acknowledgement with nested _meta round-trips on the wire.
        var ack = CancelTask.Result(meta: nested)
        let ackData = try JSONEncoder().encode(ack)
        let ackValue = try JSONDecoder().decode(Value.self, from: ackData)
        expectWire(ackValue, matches: ["_meta": ["vendor.example/audit": ["actor": "bot", "seq": 7]]])
        let decodedAck = try JSONDecoder().decode(CancelTask.Result.self, from: ackData)
        #expect(decodedAck == ack)
        #expect(decodedAck.task == nil)
        #expect(decodedAck.meta == nested)

        // Setting meta on a task == nil acknowledgement updates and encodes cleanly.
        ack.meta = updated
        #expect(ack.meta == updated)
        ack.task = nil
        #expect(ack.meta == updated)

        // 2025-11-25 task-backed result keeps task.meta and result.meta synchronized.
        let stamp = Date(timeIntervalSince1970: 1_767_225_600)
        let v1Snapshot = TaskSnapshot(
            taskID: "t-1",
            status: .cancelled,
            createdAt: stamp,
            lastUpdatedAt: stamp,
            timeToLive: nil,
            pollInterval: nil,
            meta: nil
        )
        let v1SnapshotWithMeta = TaskSnapshot(
            taskID: "t-2",
            status: .cancelled,
            createdAt: stamp,
            lastUpdatedAt: stamp,
            timeToLive: nil,
            pollInterval: nil,
            meta: nested
        )

        // Omitting meta on init preserves task.meta.
        let fromTaskMeta = CancelTask.Result(task: v1SnapshotWithMeta)
        #expect(fromTaskMeta.meta == nested)
        let fromTaskWire = try JSONDecoder().decode(Value.self, from: try JSONEncoder().encode(fromTaskMeta))
        expectWire(
            fromTaskWire,
            matches: [
                "taskId": "t-2",
                "status": "cancelled",
                "_meta": ["vendor.example/audit": ["actor": "bot", "seq": 7]],
            ])

        // Transitioning task: nil (with meta) -> snapshot -> nil clears standalone metadata
        // so equality, hashing, and JSON round-trip invariants hold.
        var transitioned = CancelTask.Result(meta: nested)
        transitioned.task = v1Snapshot
        let freshTaskResult = CancelTask.Result(task: v1Snapshot)
        #expect(transitioned == freshTaskResult)
        #expect(transitioned.hashValue == freshTaskResult.hashValue)
        #expect(transitioned.meta == nil)
        let decodedTransitioned = try JSONDecoder().decode(
            CancelTask.Result.self, from: try JSONEncoder().encode(transitioned))
        #expect(decodedTransitioned == transitioned)
        transitioned.task = nil
        #expect(transitioned.meta == nil)
        #expect(transitioned == CancelTask.Result())

        // Passing explicit meta alongside task sets task.meta and round-trips.
        var wrapped = CancelTask.Result(task: v1Snapshot, meta: nested)
        #expect(wrapped.meta == nested)
        #expect(wrapped.task?.meta == nested)
        let wrappedData = try JSONEncoder().encode(wrapped)
        let decodedWrapped = try JSONDecoder().decode(CancelTask.Result.self, from: wrappedData)
        #expect(decodedWrapped == wrapped)
        #expect(decodedWrapped.meta == nested)

        // Passing explicit meta alongside a task that already has meta overwrites task.meta.
        let overwritten = CancelTask.Result(task: v1SnapshotWithMeta, meta: updated)
        #expect(overwritten.meta == updated)
        #expect(overwritten.task?.meta == updated)

        // Annotated 2026-07-28 wire payloads (as emitted by StatelessRequests.annotate) decode cleanly.
        let annotatedJSON = Data(
            #"{"resultType":"complete","_meta":{"io.modelcontextprotocol/serverInfo":{"name":"s","version":"1"},"vendor.example/k":"v"}}"#
                .utf8)
        let decodedAnnotatedCancel = try JSONDecoder().decode(CancelTask.Result.self, from: annotatedJSON)
        #expect(decodedAnnotatedCancel.task == nil)
        #expect(decodedAnnotatedCancel.meta?["vendor.example/k"] == .string("v"))
        #expect(decodedAnnotatedCancel.meta?.serverInfo == Implementation(name: "s", version: "1"))

        let decodedAnnotatedUpdate = try JSONDecoder().decode(UpdateTask.Result.self, from: annotatedJSON)
        #expect(decodedAnnotatedUpdate.meta?["vendor.example/k"] == .string("v"))
        #expect(decodedAnnotatedUpdate.meta?.serverInfo == Implementation(name: "s", version: "1"))

        // Malformed _meta throws DecodingError on both acknowledgement result types.
        let badMetaJSON = Data(#"{"_meta":"bad"}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(CancelTask.Result.self, from: badMetaJSON)
        }
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(UpdateTask.Result.self, from: badMetaJSON)
        }

        // Mutating task?.meta reflects in result.meta and vice versa.
        wrapped.task?.meta = updated
        #expect(wrapped.meta == updated)
        wrapped.meta = nil
        #expect(wrapped.meta == nil)
        #expect(wrapped.task?.meta == nil)
    }

    @Test("Acknowledgement results omit _meta when nil and encode nested _meta via response(id:meta:)")
    func testAcknowledgementResultsWireFormat() throws {
        let nested: Metadata = ["vendor.example/trace": .object(["span": .string("s-9"), "ok": .bool(true)])]
        let expectedMetaWire: Value = ["vendor.example/trace": ["span": "s-9", "ok": true]]

        func assertResponse<M: MCP.Method>(
            id: ID,
            defaultResponse: Response<M>,
            metaResponse: Response<M>,
            extractMeta: (M.Result) -> Metadata?
        ) throws {
            let defaultWire = try JSONDecoder().decode(Value.self, from: try JSONEncoder().encode(defaultResponse))
            expectWire(
                defaultWire,
                matches: [
                    "jsonrpc": "2.0",
                    "id": try Value(encoding: id),
                    "result": [:],
                ])
            let decodedDefault = try JSONDecoder().decode(
                Response<M>.self, from: try JSONEncoder().encode(defaultResponse))
            #expect(decodedDefault == defaultResponse)
            if case .success(let value) = decodedDefault.result {
                #expect(extractMeta(value) == nil)
            } else {
                Issue.record("Expected success result for default \(M.name) response")
            }

            let metaData = try JSONEncoder().encode(metaResponse)
            let metaWire = try JSONDecoder().decode(Value.self, from: metaData)
            expectWire(
                metaWire,
                matches: [
                    "jsonrpc": "2.0",
                    "id": try Value(encoding: id),
                    "result": ["_meta": expectedMetaWire],
                ])
            let decodedMeta = try JSONDecoder().decode(Response<M>.self, from: metaData)
            #expect(decodedMeta == metaResponse)
            if case .success(let value) = decodedMeta.result {
                #expect(extractMeta(value) == nested)
            } else {
                Issue.record("Expected success result for meta \(M.name) response")
            }
        }

        try assertResponse(
            id: 1,
            defaultResponse: UpdateTask.response(id: 1),
            metaResponse: UpdateTask.response(id: 1, meta: nested),
            extractMeta: \.meta
        )
        try assertResponse(
            id: 2,
            defaultResponse: Ping.response(id: 2),
            metaResponse: Ping.response(id: 2, meta: nested),
            extractMeta: \.meta
        )
        try assertResponse(
            id: 3,
            defaultResponse: SubscribeToResource.response(id: 3),
            metaResponse: SubscribeToResource.response(id: 3, meta: nested),
            extractMeta: \.meta
        )
        try assertResponse(
            id: 4,
            defaultResponse: UnsubscribeFromResource.response(id: 4),
            metaResponse: UnsubscribeFromResource.response(id: 4, meta: nested),
            extractMeta: \.meta
        )
        try assertResponse(
            id: 5,
            defaultResponse: SetLoggingLevel.response(id: 5),
            metaResponse: SetLoggingLevel.response(id: 5, meta: nested),
            extractMeta: \.meta
        )
    }
}
