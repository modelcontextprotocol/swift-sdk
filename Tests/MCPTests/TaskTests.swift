import Foundation
import Logging
import Testing

@testable import MCP

#if HTTPClient && canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// Tasks (SEP-1686, SEP-2663): the wire forms of both generations, and the
// server at 2026-07-28.

private func encoded<T: Encodable>(_ value: T) throws -> Value {
    try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(value))
}

private func decoded<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(T.self, from: Data(json.utf8))
}

private let created = Date(timeIntervalSince1970: 1_790_000_000.25)

private func record(
    _ version: String = Version.v2026_07_28, status: TaskStatus = .working, timeToLive: Duration? = .seconds(60)
) -> TaskRecord {
    TaskRecord(
        id: "t1", protocolVersion: version, method: CallTool.name,
        createdAt: created, timeToLive: timeToLive, pollInterval: .milliseconds(500), status: status)
}

@Suite("Task result decoding")
struct TaskResultDecodingTests {
    private let malformed: Value = ["content": "private tool output"]

    @Test("tasks/result retains an undecodable result")
    func handshakeResult() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init())
        let malformed = self.malformed
        await server.setHandler(for: GetTaskPayload.self) { _, _ in malformed }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect(); await server.stop() } }

        do {
            _ = try await client.waitForTaskResult(id: "t1")
            Issue.record("Expected a response decoding error")
        } catch let error as ResultDecodingError {
            #expect(error.expectedTypeName == String(reflecting: CallTool.Result.self))
            #expect(error.rawResult == malformed)
            #expect(error.underlyingError is DecodingError)
            #expect(!error.description.contains("private tool output"))
        }
    }

    @Test("A completed 2026-07-28 task retains an undecodable result")
    func statelessResult() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init())
        await server.serveTasks()
        let malformed = self.malformed
        await server.setHandler(for: GetTask.self) { params, _ in
            TaskSnapshot(
                taskID: params.taskID, status: .completed, createdAt: created, lastUpdatedAt: created,
                result: malformed)
        }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(
            info: .init(name: "c", version: "1"),
            configuration: .init(
                protocolMode: .stateless(version: Version.v2026_07_28),
                tasks: .init(minimumPollInterval: .milliseconds(5))))
        try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect(); await server.stop() } }

        do {
            _ = try await client.taskHandle(id: "t1").result()
            Issue.record("Expected a response decoding error")
        } catch let error as ResultDecodingError {
            #expect(error.expectedTypeName == String(reflecting: CallTool.Result.self))
            #expect(error.rawResult == malformed)
            #expect(error.underlyingError is DecodingError)
            #expect(!error.localizedDescription.contains("private tool output"))
        }
    }
}

@Suite("Task wire types")
struct TaskWireTests {
    @Test("A 2026-07-28 task uses ttlMs and pollIntervalMs; ttlMs is null without a limit")
    func v2Snapshot() throws {
        let snapshot = record().snapshot(detailed: true)
        let value = try encoded(snapshot)
        #expect(
            value
                == [
                    "taskId": "t1", "status": "working", "createdAt": "2026-09-21T14:13:20.250Z",
                    "lastUpdatedAt": "2026-09-21T14:13:20.250Z", "ttlMs": 60_000, "pollIntervalMs": 500,
                ])
        let unlimited = try encoded(record(timeToLive: nil).snapshot(detailed: true))
        #expect(unlimited.objectValue?["ttlMs"] == .null)
        #expect(unlimited.objectValue?["ttl"] == nil)
    }

    @Test("A 2025-11-25 task uses ttl and pollInterval and carries no outcome")
    func v1Snapshot() throws {
        var completed = record(Version.v2025_11_25, status: .completed, timeToLive: nil)
        completed.result = try encoded(CallTool.Result(content: [.text("ok")]))
        let value = try encoded(completed.snapshot(detailed: true))
        #expect(
            value
                == [
                    "taskId": "t1", "status": "completed", "createdAt": "2026-09-21T14:13:20.250Z",
                    "lastUpdatedAt": "2026-09-21T14:13:20.250Z", "ttl": .null, "pollInterval": 500,
                ])
    }

    @Test("A tool error completes the task at 2026-07-28 and fails it at 2025-11-25")
    func toolErrorStatus() throws {
        for (version, status) in [(Version.v2026_07_28, TaskStatus.completed), (Version.v2025_11_25, .failed)] {
            var errored = record(version, status: .completed)
            errored.result = try encoded(CallTool.Result(content: [.text("no")], isError: true))
            #expect(errored.snapshot(detailed: true).status == status)
        }
    }

    @Test("tasks/get inlines the outcome at 2026-07-28, with resultType")
    func detailedOutcome() throws {
        var completed = record(status: .completed)
        completed.result = try encoded(CallTool.Result(content: [.text("ok")]))
        let result = try encoded(completed.snapshot(detailed: true)).objectValue?["result"]
        #expect(result == ["content": [["type": "text", "text": "ok"]], "resultType": "complete"])
        #expect(completed.snapshot(detailed: false).result == nil)

        var failed = record(status: .failed)
        failed.error = .internalError("boom")
        let error = try encoded(failed.snapshot(detailed: true)).objectValue?["error"]?.objectValue
        #expect(error?["code"] == -32603)
        #expect(try encoded(failed.snapshot(detailed: true)).objectValue?["result"] == nil)

        var waiting = record(status: .inputRequired)
        waiting.inputRequests = ["k": .elicitation(message: "Name?")]
        let requests = try encoded(waiting.snapshot(detailed: true)).objectValue?["inputRequests"]?.objectValue
        #expect(requests?["k"]?.objectValue?["method"] == "elicitation/create")
    }

    @Test("Decoding tells the generations apart and reads ttl leniently")
    func decodeGenerations() throws {
        let v1 = try decoded(
            TaskSnapshot.self,
            #"{"taskId":"a","status":"working","createdAt":"2026-09-21T14:13:20.250Z","lastUpdatedAt":"2026-09-21T14:13:20.250Z","ttl":1000.7,"pollInterval":200}"#)
        #expect(v1.generation == .v1)
        #expect(v1.timeToLive == .milliseconds(1000))
        #expect(v1.pollInterval == .milliseconds(200))
        let v2 = try decoded(
            TaskSnapshot.self,
            #"{"taskId":"a","status":"some_new_status","createdAt":"2026-09-21T14:13:20.250Z","ttlMs":null}"#)
        #expect(v2.generation == .v2)
        #expect(v2.timeToLive == nil)
        #expect(v2.status == "some_new_status")
        #expect(!v2.status.isTerminal)
        #expect(v2.lastUpdatedAt == created)
    }

    @Test("TaskSnapshot decodes ISO 8601 timestamps and rejects missing or malformed ones")
    func snapshotTimestamps() throws {
        let fractionalExpected = Date(timeIntervalSince1970: 1_767_323_045.678)
        let wholeExpected = Date(timeIntervalSince1970: 1_767_323_045)

        let fractional = try decoded(
            TaskSnapshot.self,
            #"{"taskId":"t1","status":"working","createdAt":"2026-01-02T03:04:05.678Z","lastUpdatedAt":"2026-01-02T03:04:05Z","ttlMs":null}"#
        )
        #expect(fractional.createdAt == fractionalExpected)
        #expect(fractional.lastUpdatedAt == wholeExpected)

        let whole = try decoded(
            TaskSnapshot.self,
            #"{"taskId":"t2","status":"working","createdAt":"2026-01-02T03:04:05Z","lastUpdatedAt":"2026-01-02T03:04:05.678Z","ttlMs":null}"#
        )
        #expect(whole.createdAt == wholeExpected)
        #expect(whole.lastUpdatedAt == fractionalExpected)

        // Missing lastUpdatedAt falls back to createdAt.
        let fallback = try decoded(
            TaskSnapshot.self,
            #"{"taskId":"t3","status":"working","createdAt":"2026-01-02T03:04:05.678Z","ttlMs":null}"#)
        #expect(fallback.createdAt == fractionalExpected)
        #expect(fallback.lastUpdatedAt == fractionalExpected)

        // Missing createdAt or malformed createdAt / lastUpdatedAt throws DecodingError.
        for bad in [
            #"{"taskId":"t","status":"working","ttlMs":null}"#,
            #"{"taskId":"t","status":"working","createdAt":"not-a-date","ttlMs":null}"#,
            #"{"taskId":"t","status":"working","createdAt":"2026-01-02T03:04:05Z","lastUpdatedAt":"not-a-date","ttlMs":null}"#,
        ] {
            #expect(throws: DecodingError.self) {
                try decoded(TaskSnapshot.self, bad)
            }
        }
    }

    @Test("A task decoded from the 2025-11-25 form equals the same task built in code")
    func equalityIgnoresGeneration() throws {
        let wholeSecond = Date(timeIntervalSince1970: 1_790_000_000)
        let decodedV1 = try decoded(
            TaskSnapshot.self,
            #"{"taskId":"t","status":"working","createdAt":"2026-09-21T14:13:20Z","ttl":1000}"#)
        let built = TaskSnapshot(
            taskID: "t", status: .working, createdAt: wholeSecond,
            lastUpdatedAt: wholeSecond, timeToLive: .seconds(1))
        #expect(decodedV1.generation == .v1)
        #expect(built.generation == .v2)
        #expect(decodedV1 == built)
        #expect(decodedV1.hashValue == built.hashValue)
        #expect(Set([decodedV1, built, built.shaped(as: .v1)]).count == 1)
        // The form still selects the encoding.
        #expect(try encoded(decodedV1).objectValue?["ttl"] == 1000)
        #expect(try encoded(built).objectValue?["ttlMs"] == 1000)
    }

    @Test("Task timing fields decode leniently in both generations", arguments: millisecondCases)
    func lenientTimings(literal: String, expected: Int?) throws {
        let expectedDuration = expected.map { Duration.milliseconds($0) }
        let v2 = try decoded(
            TaskSnapshot.self,
            #"{"taskId":"a","status":"working","createdAt":"2026-09-21T14:13:20.250Z","ttlMs":\#(literal),"pollIntervalMs":\#(literal)}"#)
        #expect(v2.generation == .v2)
        #expect(v2.timeToLive == expectedDuration)
        #expect(v2.pollInterval == expectedDuration)
        let v1 = try decoded(
            TaskSnapshot.self,
            #"{"taskId":"a","status":"working","createdAt":"2026-09-21T14:13:20.250Z","ttl":\#(literal),"pollInterval":\#(literal)}"#)
        #expect(v1.generation == .v1)
        #expect(v1.timeToLive == expectedDuration)
        #expect(v1.pollInterval == expectedDuration)
        #expect(try decoded(TaskMetadata.self, #"{"ttl":\#(literal)}"#).timeToLive == expectedDuration)
        #expect(try decoded(TaskMetadata.self, "{}").timeToLive == nil)
    }

    @Test("Task payloads from other SDKs decode")
    func otherSDKPayloads() throws {
        // The result that creates a task at 2025-11-25, as the TypeScript SDK sends it.
        let created = try decoded(
            CallTool.Result.self,
            #"{"task":{"taskId":"t","status":"working","createdAt":"2026-01-01T00:00:00Z","lastUpdatedAt":"2026-01-01T00:00:00Z","ttl":60000,"pollInterval":100}}"#
        )
        let task = try #require(created.task)
        #expect(task.generation == .v1)
        #expect(task.timeToLive == .seconds(60))
        #expect(task.pollInterval == .milliseconds(100))
        // Floats from a dynamically typed peer, and null.
        let float = try decoded(
            TaskSnapshot.self,
            #"{"taskId":"t","status":"working","createdAt":"2026-09-21T14:13:20.250Z","ttlMs":300000.0,"pollIntervalMs":null}"#)
        #expect(float.timeToLive == .seconds(300))
        #expect(float.pollInterval == nil)
        let unlimited = try decoded(
            TaskSnapshot.self,
            #"{"taskId":"t","status":"working","createdAt":"2026-09-21T14:13:20.250Z","ttl":null,"pollInterval":5000.0}"#)
        #expect(unlimited.generation == .v1)
        #expect(unlimited.timeToLive == nil)
        #expect(unlimited.pollInterval == .seconds(5))
    }

    @Test("Task timing fields encode as integers")
    func timingGoldens() throws {
        #expect(try wireString(TaskMetadata(timeToLive: .seconds(60))) == #"{"ttl":60000}"#)
        #expect(try wireString(TaskMetadata(timeToLive: .milliseconds(1500))) == #"{"ttl":1500}"#)
        #expect(try wireString(TaskMetadata()) == "{}")
        #expect(
            try wireString(record(timeToLive: .seconds(60)).snapshot(detailed: false))
                == #"{"createdAt":"2026-09-21T14:13:20.250Z","lastUpdatedAt":"2026-09-21T14:13:20.250Z","pollIntervalMs":500,"status":"working","taskId":"t1","ttlMs":60000}"#
        )
        #expect(
            try wireString(record(Version.v2025_11_25, timeToLive: nil).snapshot(detailed: false))
                == #"{"createdAt":"2026-09-21T14:13:20.250Z","lastUpdatedAt":"2026-09-21T14:13:20.250Z","pollInterval":500,"status":"working","taskId":"t1","ttl":null}"#
        )
    }

    @Test("A stored task record keeps its keys")
    func storedRecordKeys() throws {
        let fixture =
            #"{"createdAt":811692800.25,"id":"t1","inputRequests":{},"lastUpdatedAt":811692800.25,"method":"tools/call","pollIntervalMs":500,"protocolVersion":"2026-07-28","status":"working","ttlMs":60000}"#
        let decodedRecord = try decoded(TaskRecord.self, fixture)
        #expect(decodedRecord == record())
        #expect(try wireString(decodedRecord) == fixture)

        let unlimited = TaskRecord(
            id: "t2", protocolVersion: Version.v2026_07_28, method: CallTool.name,
            createdAt: created, timeToLive: nil, pollInterval: nil, status: .working)
        let unlimitedWire = try wireString(unlimited)
        #expect(
            unlimitedWire
                == #"{"createdAt":811692800.25,"id":"t2","inputRequests":{},"lastUpdatedAt":811692800.25,"method":"tools/call","protocolVersion":"2026-07-28","status":"working"}"#
        )
        #expect(try decoded(TaskRecord.self, unlimitedWire) == unlimited)
    }

    @Test("The result that creates a task: flat at 2026-07-28, nested at 2025-11-25")
    func createTaskResult() throws {
        let v2 = CallTool.Result.creating(record().snapshot(detailed: false))
        let flat = try encoded(v2)
        #expect(flat.objectValue?["resultType"] == "task")
        #expect(flat.objectValue?["taskId"] == "t1")
        #expect(flat.objectValue?["ttlMs"] == 60_000)
        #expect(flat.objectValue?["task"] == nil)
        #expect(flat.objectValue?["content"] == nil)
        let decodedV2 = try JSONDecoder().decode(CallTool.Result.self, from: JSONEncoder().encode(v2))
        #expect(decodedV2.resultType == .task)
        #expect(decodedV2.task?.taskID == "t1")
        #expect(decodedV2.content.isEmpty)

        let v1 = CallTool.Result.creating(record(Version.v2025_11_25).snapshot(detailed: false))
        let nested = try encoded(v1)
        #expect(nested.objectValue?["resultType"] == nil)
        #expect(nested.objectValue?["task"]?.objectValue?["ttl"] == 60_000)
        #expect(nested.objectValue?["taskId"] == nil)
        let decodedV1 = try JSONDecoder().decode(CallTool.Result.self, from: JSONEncoder().encode(v1))
        #expect(decodedV1.task?.generation == .v1)
        #expect(decodedV1.resultType == .task)
    }

    @Test("A tool result with content and a task argument echo is not a task")
    func contentIsNotTask() throws {
        let result = try decoded(
            CallTool.Result.self, #"{"content":[{"type":"text","text":"hi"}],"task":{"taskId":"x"}}"#)
        #expect(result.task == nil)
        #expect(result.content.count == 1)
    }

    @Test("tasks/cancel: an empty acknowledgement at 2026-07-28, the task at 2025-11-25")
    func cancelResult() throws {
        #expect(try encoded(CancelTask.Result()) == [:])
        #expect(try decoded(CancelTask.Result.self, #"{"resultType":"complete"}"#).task == nil)
        let v1 = CancelTask.Result(task: record(Version.v2025_11_25, status: .cancelled).snapshot(detailed: false))
        let value = try encoded(v1)
        #expect(value.objectValue?["status"] == "cancelled")
        #expect(value.objectValue?["ttl"] == 60_000)
        #expect(try JSONDecoder().decode(CancelTask.Result.self, from: JSONEncoder().encode(v1)) == v1)
    }

    @Test("tasks/update reads responses of any shape and rejects null")
    func updateParameters() throws {
        let params = try decoded(
            UpdateTask.Parameters.self,
            #"{"taskId":"t","inputResponses":{"a":{"action":"accept","content":{"x":1}},"b":{"ignored":true}}}"#)
        #expect(params.inputResponses["a"]?.elicitation?.action == .accept)
        #expect(params.inputResponses["b"] == .unknown(["ignored": true]))
        #expect(throws: DecodingError.self) {
            try decoded(UpdateTask.Parameters.self, #"{"taskId":"t","inputResponses":null}"#)
        }
    }

    @Test("Tool.execution and CallTool's task member round-trip")
    func toolExecution() throws {
        let tool = Tool(
            name: "t", description: nil, inputSchema: [:], execution: .init(taskSupport: .required))
        let value = try encoded(tool)
        #expect(value.objectValue?["execution"] == ["taskSupport": "required"])
        #expect(try JSONDecoder().decode(Tool.self, from: JSONEncoder().encode(tool)) == tool)
        #expect(try decoded(Tool.self, #"{"name":"t","inputSchema":{},"execution":"bad"}"#).execution == nil)
        #expect(Tool(name: "u", description: nil, inputSchema: [:]).taskSupport == .forbidden)

        let params = CallTool.Parameters(name: "t", task: .init(timeToLive: .seconds(5)))
        #expect(try encoded(params).objectValue?["task"] == ["ttl": 5000])
        #expect(try decoded(CallTool.Parameters.self, #"{"name":"t","task":{"ttl":-4}}"#).task == TaskMetadata())
    }

    @Test("Profiles: tasks are core at 2025-11-25 and an extension at 2026-07-28")
    func profiles() {
        #expect(Version.profile(for: Version.v2025_06_18).taskGeneration == nil)
        #expect(Version.profile(for: Version.v2025_11_25).taskGeneration == .v1)
        #expect(Version.profile(for: Version.v2025_11_25).usesTaskAugmentation)
        #expect(Version.profile(for: Version.v2026_07_28).taskGeneration == .v2)
        #expect(Version.profile(for: Version.v2026_07_28).usesTasksExtension)
        #expect(!Version.profile(for: Version.v2026_07_28).usesTaskAugmentation)
    }

    @Test("Timestamps and identifiers")
    func helpers() {
        #expect(TaskTimestamp.string(from: Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00.000Z")
        #expect(TaskTimestamp.date(from: "2026-09-21T14:13:20.250Z") == created)
        #expect(TaskTimestamp.date(from: "2026-09-21T14:13:20Z") != nil)
        #expect(TaskTimestamp.date(from: "yesterday") == nil)
        let ids = Set((0..<100).map { _ in TaskIdentifier.make() })
        #expect(ids.count == 100)
        #expect(ids.allSatisfy { $0.count == 22 && !$0.contains("+") && !$0.contains("/") && !$0.contains("=") })
    }

    // Seconds since 1970, not `Date`s: on Linux `Date.description` traps for some of these
    // dates, and Swift Testing prints each argument.
    @Test(
        "A stored date outside 1970 to 9999 is written as the nearer bound, and reads back",
        arguments: [
            (1_790_000_000.25, "2026-09-21T14:13:20.250Z", 1_790_000_000.25), (0, "1970-01-01T00:00:00.000Z", 0),
            (253_402_300_799, "9999-12-31T23:59:59.000Z", 253_402_300_799),
            (-1, "1970-01-01T00:00:00.000Z", 0), (-1e12, "1970-01-01T00:00:00.000Z", 0),
            (-.infinity, "1970-01-01T00:00:00.000Z", 0), (.nan, "1970-01-01T00:00:00.000Z", 0),
            (253_402_300_800, "9999-12-31T23:59:59.000Z", 253_402_300_799),
            (.infinity, "9999-12-31T23:59:59.000Z", 253_402_300_799),
        ] as [(TimeInterval, String, TimeInterval)])
    func outOfRangeTimestamps(seconds: TimeInterval, expected: String, readBack: TimeInterval) throws {
        let date = Date(timeIntervalSince1970: seconds)
        let string = TaskTimestamp.string(from: date)
        #expect(string == expected)
        let parsed = try #require(TaskTimestamp.date(from: string))
        #expect(abs(parsed.timeIntervalSince1970 - readBack) < 0.001)
        let record = TaskRecord(
            id: "t", protocolVersion: Version.v2026_07_28, method: CallTool.name, createdAt: date,
            timeToLive: nil, pollInterval: nil)
        let snapshot = record.snapshot(detailed: true)
        let wire = try encoded(snapshot).objectValue
        #expect(wire?["createdAt"] == .string(expected))
        #expect(wire?["lastUpdatedAt"] == .string(expected))
    }

    @Test(
        "A date just before the 2001 reference epoch clamps milliseconds to 999 instead of emitting .1000Z",
        arguments: [-1e-17, -Double.leastNormalMagnitude, -Double.leastNonzeroMagnitude])
    func subFemtosecondNegativeReferenceDate(intervalSinceReferenceDate: TimeInterval) throws {
        let date = Date(timeIntervalSinceReferenceDate: intervalSinceReferenceDate)
        let string = TaskTimestamp.string(from: date)
        #expect(string == "2000-12-31T23:59:59.999Z")
        let parsed = try #require(TaskTimestamp.date(from: string))
        #expect(abs(parsed.timeIntervalSinceReferenceDate - (-0.001)) < 0.0005)
    }

    @Test("Mcp-Name carries the task id of tasks/get, tasks/update and tasks/cancel")
    func nameHeader() {
        for method in [GetTask.name, UpdateTask.name, CancelTask.name] {
            #expect(MCPRequestHeaders.nameValue(method: method, params: ["taskId": "abc"]) == "abc")
        }
        #expect(MCPRequestHeaders.nameValue(method: GetTaskPayload.name, params: ["taskId": "abc"]) == nil)
        #expect(MCPRequestHeaders.nameValue(method: GetTask.name, params: [:]) == nil)
    }

    @Test("related-task metadata")
    func relatedTask() {
        var meta = Metadata()
        meta.relatedTaskID = "t9"
        #expect(meta[MetaKey.relatedTask] == ["taskId": "t9"])
        #expect(meta.relatedTaskID == "t9")
    }
}

// MARK: - Server at 2026-07-28

private let tasksCapabilities: Value = ["elicitation": [:], "extensions": [ExtensionID.tasks: [:]]]

private func message(id: Int, method: String, params: [String: Value] = [:], capabilities: Value) -> String {
    var params = params
    var meta = params["_meta"]?.objectValue ?? [:]
    meta[MetaKey.protocolVersion] = .string(Version.v2026_07_28)
    meta[MetaKey.clientCapabilities] = capabilities
    params["_meta"] = .object(meta)
    let value: Value = ["jsonrpc": "2.0", "id": .int(id), "method": .string(method), "params": .object(params)]
    return String(decoding: try! JSONEncoder().encode(value), as: UTF8.self)
}

/// A server with the task tools of ``TaskServer``.
private func makeTaskServer(
    manager: TaskManager, cancelled: Flag = Flag(), ran: Counter = Counter(),
    withdrawInput: ValidationGate = ValidationGate(),
    finishGiveUp: ValidationGate = ValidationGate(),
    versions: [String] = Version.stateless + Version.handshake
) async -> Server {
    let server = Server(
        info: .init(name: "tasks", version: "1"), capabilities: .init(tools: .init()),
        configuration: .init(protocolVersions: versions))
    await server.serveTasks(with: manager)
    await server.setHandler(for: ListTools.self) { _, _ in .init(tools: TaskServer.tools) }
    await server.setHandler(for: CallTool.self) { params, context in
        let seconds = params.arguments?["seconds"]?.intValue ?? 0
        switch params.name {
        case "sync":
            return .init(content: [.text("sync")])
        case "ask":
            return try await context.runAsTask { task in
                let answer = try await task.requestElicitation(message: "Name?")
                return .init(content: [.text(answer.content?["name"]?.stringValue ?? "?")])
            }
        case "askTwice":
            return try await context.runAsTask { task in
                let first = try await task.requestInput(["q": .elicitation(message: "One?")])
                let second = try await task.requestInput(["q": .elicitation(message: "Two?")])
                let names = [first["q"], second["q"]].map { $0?.elicitation?.content?["name"]?.stringValue ?? "?" }
                return .init(content: [.text(names.joined(separator: ","))])
            }
        case "askKelvin":
            return try await context.runAsTask { task in
                let answer = try await task.requestInput(["K": .elicitation(message: "Name?")])
                return .init(content: [.text(answer["K"]?.elicitation?.content?["name"]?.stringValue ?? "?")])
            }
        case "toolError":
            return try await context.runAsTask { _ in .init(content: [.text("bad")], isError: true) }
        case "dataText":
            return try await context.runAsTask { _ in TaskServer.dataResult }
        case "lateAnswer":
            let created = try await context.runAsTask { _ in
                await ran.increment()
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    await cancelled.set()
                    throw error
                }
                return .init(content: [.text("late")])
            }
            // Still answering when the client gives up: the handler returns
            // only once its call is cancelled.
            try? await Task.sleep(for: .seconds(30))
            return created
        case "giveUp":
            return try await context.runAsTask { task in
                let ask = Task { try await task.requestInput(["q": .elicitation(message: "Anyone?")]) }
                await withdrawInput.wait()
                ask.cancel()
                _ = await ask.result
                await finishGiveUp.wait()
                return .init(content: [.text("gave up")])
            }
        case "progress":
            return try await context.runAsTask { task in
                try await Task.sleep(for: .milliseconds(20))
                try await task.reportProgress(1, total: 2, message: "half")
                return .init(content: [.text("done")])
            }
        case "protocolError":
            return try await context.runAsTask { _ in throw MCPError.invalidParams("nope") }
        case "plainError":
            struct Plain: Error {}
            return try await context.runAsTask { _ in throw Plain() }
        default:
            return try await context.runAsTask(timeToLive: params.arguments?["ttlMs"]?.intValue.map { .milliseconds($0) }) {
                task in
                await ran.increment()
                do {
                    try await Task.sleep(for: .milliseconds(seconds * 1000))
                } catch {
                    await cancelled.set()
                    throw error
                }
                return .init(content: [.text(task.isTask ? "task" : "inline")])
            }
        }
    }
    return server
}

/// A server with task tools, driven by raw JSON-RPC.
private struct TaskServer {
    let wire: WireExchange
    let cancelled = Flag()
    let ran = Counter()
    let withdrawInput = ValidationGate()
    let finishGiveUp = ValidationGate()
    private let ids = Counter()

    static let tools: [Tool] = [
        Tool(name: "sync", description: nil, inputSchema: [:]),
        Tool(name: "slow", description: nil, inputSchema: [:], execution: .init(taskSupport: .optional)),
        Tool(name: "must", description: nil, inputSchema: [:], execution: .init(taskSupport: .required)),
        Tool(name: "ask", description: nil, inputSchema: [:], execution: .init(taskSupport: .optional)),
        Tool(name: "askTwice", description: nil, inputSchema: [:], execution: .init(taskSupport: .optional)),
        Tool(name: "askKelvin", description: nil, inputSchema: [:], execution: .init(taskSupport: .optional)),
        Tool(name: "toolError", description: nil, inputSchema: [:], execution: .init(taskSupport: .optional)),
        Tool(name: "protocolError", description: nil, inputSchema: [:], execution: .init(taskSupport: .optional)),
        Tool(name: "plainError", description: nil, inputSchema: [:], execution: .init(taskSupport: .optional)),
        Tool(name: "forbidden", description: nil, inputSchema: [:], execution: .init(taskSupport: .forbidden)),
        Tool(name: "progress", description: nil, inputSchema: [:], execution: .init(taskSupport: .optional)),
        Tool(name: "giveUp", description: nil, inputSchema: [:], execution: .init(taskSupport: .optional)),
        Tool(name: "lateAnswer", description: nil, inputSchema: [:], execution: .init(taskSupport: .optional)),
        Tool(name: "dataText", description: nil, inputSchema: [:], execution: .init(taskSupport: .optional)),
        Tool(name: "sometimes", description: nil, inputSchema: [:], execution: .init(taskSupport: "sometimes")),
    ]

    /// A result whose strings are `data:` URLs, which must reach the client as written.
    static let dataResult = CallTool.Result(
        content: [.text("data:,hello")], structuredContent: ["s": "data:,hello"] as Value?)

    init(manager: TaskManager = TaskManager()) async throws {
        let server = await makeTaskServer(
            manager: manager, cancelled: cancelled, ran: ran,
            withdrawInput: withdrawInput, finishGiveUp: finishGiveUp)
        wire = WireExchange(server: server)
        try await wire.start()
    }

    /// Sends a request and returns its response.
    func request(
        _ method: String, _ params: [String: Value] = [:], capabilities: Value = tasksCapabilities
    ) async throws -> Value {
        await ids.increment()
        let id = await ids.value
        _ = try await wire.send(
            message(id: id, method: method, params: params, capabilities: capabilities), expecting: 0)
        return try #require(await sentMessage(wire) { $0.objectValue?["id"] == .int(id) })
    }

    func result(
        _ method: String, _ params: [String: Value] = [:], capabilities: Value = tasksCapabilities,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> [String: Value] {
        let reply = try await request(method, params, capabilities: capabilities)
        return try #require(reply.objectValue?["result"]?.objectValue, "\(reply)", sourceLocation: sourceLocation)
    }

    func errorCode(_ method: String, _ params: [String: Value] = [:], capabilities: Value = tasksCapabilities)
        async throws -> Int?
    {
        try await request(method, params, capabilities: capabilities).objectValue?["error"]?.objectValue?["code"]?
            .intValue
    }

    func call(_ tool: String, _ arguments: [String: Value] = [:], capabilities: Value = tasksCapabilities)
        async throws -> [String: Value]
    {
        try await result(CallTool.name, ["name": .string(tool), "arguments": .object(arguments)], capabilities: capabilities)
    }

    func get(_ id: String) async throws -> [String: Value] {
        try await result(GetTask.name, ["taskId": .string(id)])
    }

    /// Polls `tasks/get` until the task's status is `status` or terminal.
    func wait(_ id: String, for status: String? = nil) async throws -> [String: Value] {
        let deadline = ContinuousClock.now + .seconds(30)
        while true {
            let task = try await get(id)
            let current = task["status"]?.stringValue ?? ""
            if current == status || TaskStatus(rawValue: current).isTerminal || ContinuousClock.now > deadline {
                return task
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func stop() async {
        await withdrawInput.open()
        await finishGiveUp.open()
        await wire.stop()
    }
}

@Suite("Tasks at 2026-07-28")
struct StatelessTaskServerTests {
    @Test("server/discover declares the extension and not the 2025-11-25 slot")
    func discover() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let result = try await server.result(DiscoverServer.name)
        let capabilities = result["capabilities"]?.objectValue
        #expect(capabilities?["extensions"]?.objectValue?[ExtensionID.tasks] == [:])
        #expect(capabilities?["tasks"] == nil)
    }

    @Test("A task tool runs inline for a client that did not declare the extension")
    func undeclaredRunsInline() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let result = try await server.call("slow", capabilities: [:])
        #expect(result["resultType"] == "complete")
        #expect(result["taskId"] == nil)
        #expect(result["content"] == [["type": "text", "text": "inline"]])
    }

    @Test("A task: created flat, readable at once, completed with the result inlined")
    func lifecycle() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let created = try await server.call("slow")
        #expect(created["resultType"] == "task")
        let id = try #require(created["taskId"]?.stringValue)
        #expect(created["status"] == "working")
        #expect(created["ttlMs"]?.intValue == 3_600_000)
        #expect(created["pollIntervalMs"]?.intValue == 1000)
        for absent in ["task", "result", "error", "inputRequests", "requestState", "content", "ttl", "pollInterval"] {
            #expect(created[absent] == nil, "\(absent)")
        }

        let done = try await server.wait(id)
        #expect(done["status"] == "completed")
        #expect(done["resultType"] == "complete")
        let result = try #require(done["result"]?.objectValue)
        #expect(result["content"] == [["type": "text", "text": "task"]])
        #expect(result["resultType"] == "complete")
        #expect(result["_meta"]?.objectValue?[MetaKey.relatedTask] == nil)
        #expect(await server.ran.value == 1)
    }

    @Test("A sync tool never becomes a task, even with a legacy task hint")
    func syncTool() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let result = try await server.result(
            CallTool.name, ["name": "sync", "task": ["ttl": 60000, "pollInterval": 100]])
        #expect(result["resultType"] == "complete")
        #expect(result["content"] == [["type": "text", "text": "sync"]])
        let forbidden = try await server.call("forbidden")
        #expect(forbidden["resultType"] == "complete")
    }

    @Test("A tool with an unknown taskSupport runs inline, as a forbidden one")
    func unknownSupport() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        for capabilities in [tasksCapabilities, [:]] {
            let result = try await server.call("sometimes", capabilities: capabilities)
            #expect(result["resultType"] == "complete")
            #expect(result["taskId"] == nil)
            #expect(result["content"] == [["type": "text", "text": "inline"]])
        }
    }

    @Test("A data: URL string in a result is sent as written, inline and as a task")
    func dataStrings() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let inline = try await server.call("dataText", capabilities: [:])
        #expect(inline["resultType"] == "complete")
        let created = try await server.call("dataText")
        let id = try #require(created["taskId"]?.stringValue)
        #expect(try await server.wait(id)["status"] == "completed")
        // The inline result and the completed task's tasks/get.
        expectDataStrings(await rawSent(server.wire, containing: "data:"), count: 2)
    }

    @Test("A required tool refuses an undeclared client with -32021 before its handler runs")
    func requiredTool() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let reply = try await server.request(CallTool.name, ["name": "must"], capabilities: [:])
        let error = try #require(reply.objectValue?["error"]?.objectValue)
        #expect(error["code"] == -32021)
        #expect(
            error["data"]?.objectValue?["requiredCapabilities"]?.objectValue?["extensions"]?.objectValue?[
                ExtensionID.tasks] == [:])
        #expect(await server.ran.value == 0)
        let created = try await server.call("must")
        #expect(created["resultType"] == "task")
    }

    @Test("Task methods need the extension: -32021 before the task is looked up")
    func gatedMethods() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        for (method, params) in [
            (GetTask.name, ["taskId": "nope"]), (UpdateTask.name, ["taskId": "nope", "inputResponses": [:]]),
            (CancelTask.name, ["taskId": "nope"]),
        ] as [(String, [String: Value])] {
            #expect(try await server.errorCode(method, params, capabilities: [:]) == -32021, "\(method)")
            #expect(try await server.errorCode(method, params) == -32602, "\(method)")
        }
    }

    @Test("tasks/result and tasks/list do not exist at 2026-07-28")
    func removedMethods() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        #expect(try await server.errorCode(GetTaskPayload.name, ["taskId": "x"]) == -32601)
        #expect(try await server.errorCode(ListTasks.name) == -32601)
    }

    @Test("tools/list omits execution at 2026-07-28")
    func listStripsExecution() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let tools = try await server.result(ListTools.name)["tools"]?.arrayValue ?? []
        #expect(tools.count == TaskServer.tools.count)
        #expect(tools.allSatisfy { $0.objectValue?["execution"] == nil })
    }

    @Test("Cancel acknowledges, cancels the work, and acknowledges again once terminal")
    func cancel() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let id = try #require(try await server.call("slow", ["seconds": 30])["taskId"]?.stringValue)
        let ack = try await server.result(CancelTask.name, ["taskId": .string(id)])
        #expect(ack["resultType"] == "complete")
        #expect(Set(ack.keys).isSubset(of: ["resultType", "_meta"]))
        #expect(try await server.get(id)["status"] == "cancelled")
        let deadline = ContinuousClock.now + .seconds(30)
        while await !server.cancelled.isSet, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await server.cancelled.isSet)
        let again = try await server.result(CancelTask.name, ["taskId": .string(id)])
        #expect(again["resultType"] == "complete")
        #expect(try await server.get(id)["status"] == "cancelled")
    }

    @Test("Outcomes: a tool error completes, a protocol error fails, other errors fail with -32603")
    func outcomes() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let toolError = try await server.wait(try #require(try await server.call("toolError")["taskId"]?.stringValue))
        #expect(toolError["status"] == "completed")
        #expect(toolError["result"]?.objectValue?["isError"] == true)

        let protocolError = try await server.wait(
            try #require(try await server.call("protocolError")["taskId"]?.stringValue))
        #expect(protocolError["status"] == "failed")
        #expect(protocolError["error"]?.objectValue?["code"] == -32602)
        #expect(protocolError["result"] == nil)

        let plain = try await server.wait(try #require(try await server.call("plainError")["taskId"]?.stringValue))
        #expect(plain["status"] == "failed")
        #expect(plain["error"]?.objectValue?["code"] == -32603)
    }

    @Test("Input: reported on tasks/get, answered with tasks/update, then resumed")
    func input() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let id = try #require(try await server.call("ask")["taskId"]?.stringValue)
        let waiting = try await server.wait(id, for: "input_required")
        #expect(waiting["status"] == "input_required")
        let requests = try #require(waiting["inputRequests"]?.objectValue)
        let key = try #require(requests.keys.first)
        #expect(requests[key]?.objectValue?["method"] == "elicitation/create")

        // Unknown keys are ignored; a response of the wrong kind is refused.
        let ignored = try await server.result(
            UpdateTask.name, ["taskId": .string(id), "inputResponses": ["other": ["ignored": true]]])
        #expect(ignored["resultType"] == "complete")
        #expect(try await server.get(id)["status"] == "input_required")
        #expect(
            try await server.errorCode(
                UpdateTask.name, ["taskId": .string(id), "inputResponses": [key: ["roots": []]]]) == -32602)

        let ack = try await server.result(
            UpdateTask.name,
            ["taskId": .string(id), "inputResponses": [key: ["action": "accept", "content": ["name": "Ada"]]]])
        #expect(ack["resultType"] == "complete")
        #expect(ack["status"] == nil)
        let done = try await server.wait(id)
        #expect(done["status"] == "completed")
        #expect(done["result"]?.objectValue?["content"] == [["type": "text", "text": "Ada"]])
    }

    @Test("Input: a response key answers only the request key with the same code points")
    func inputKeysMatchExactly() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let id = try #require(try await server.call("askKelvin")["taskId"]?.stringValue)
        let waiting = try await server.wait(id, for: "input_required")
        #expect(waiting["inputRequests"]?.objectValue?.keys.sorted() == ["K"])

        // U+212A KELVIN SIGN: equal to "K" as a Swift string, another key.
        let answer: Value = ["action": "accept", "content": ["name": "Ada"]]
        let ignored = try await server.result(
            UpdateTask.name, ["taskId": .string(id), "inputResponses": ["\u{212A}": answer]])
        #expect(ignored["resultType"] == "complete")
        let still = try await server.get(id)
        #expect(still["status"] == "input_required")
        #expect(still["inputRequests"]?.objectValue?.keys.sorted() == ["K"])

        _ = try await server.result(UpdateTask.name, ["taskId": .string(id), "inputResponses": ["K": answer]])
        let done = try await server.wait(id)
        #expect(done["status"] == "completed")
        #expect(done["result"]?.objectValue?["content"] == [["type": "text", "text": "Ada"]])
    }

    @Test("A task id names only the task with the same code points")
    func taskIDsMatchExactly() async throws {
        let manager = TaskManager()
        try await manager.store.insert(
            TaskRecord(
                id: "task-K", protocolVersion: Version.v2026_07_28, method: CallTool.name,
                createdAt: Date(), timeToLive: nil, pollInterval: .milliseconds(10), status: .completed,
                result: try Value(encoding: CallTool.Result(content: [.text("stored")]))))
        let server = try await TaskServer(manager: manager)
        defer { Task { await server.stop() } }

        #expect(try await server.get("task-K")["taskId"] == "task-K")
        // U+212A KELVIN SIGN: equal to "K" as a Swift string, another id.
        let sign = "task-\u{212A}"
        #expect(try await server.errorCode(GetTask.name, ["taskId": .string(sign)]) == -32602)
        #expect(try await server.errorCode(CancelTask.name, ["taskId": .string(sign)]) == -32602)
        #expect(
            try await server.errorCode(
                UpdateTask.name, ["taskId": .string(sign), "inputResponses": ["k": ["action": "decline"]]]) == -32602)
    }

    @Test("InMemoryTaskStore and TaskManager match task IDs and owners by exact code points")
    func storeAndManagerMatchIDsAndOwnersExactly() async throws {
        // U+212A KELVIN SIGN equals "K" under Swift canonical equality.
        let (kelvinID, signID) = ("task-K", "task-\u{212A}")
        let (kelvinOwner, signOwner) = ("owner-K", "owner-\u{212A}")

        // InMemoryTaskStore keeps canonically equivalent IDs and owners distinct.
        let store = InMemoryTaskStore()
        let first = TaskRecord(
            id: kelvinID, protocolVersion: Version.v2026_07_28, method: CallTool.name,
            createdAt: Date(), owner: kelvinOwner, timeToLive: nil, pollInterval: .milliseconds(10), status: .completed)
        let second = TaskRecord(
            id: signID, protocolVersion: Version.v2026_07_28, method: CallTool.name,
            createdAt: Date(), owner: signOwner, timeToLive: nil, pollInterval: .milliseconds(10), status: .completed)
        await store.insert(first)
        await store.insert(second)
        #expect(await store.record(id: kelvinID)?.id.isExactly(kelvinID) == true)
        #expect(await store.record(id: signID)?.id.isExactly(signID) == true)
        #expect(await store.records(owner: kelvinOwner).map(\.id).map(ExactString.init) == [ExactString(kelvinID)])
        #expect(await store.records(owner: signOwner).map(\.id).map(ExactString.init) == [ExactString(signID)])
        await store.remove(id: signID)
        #expect(await store.record(id: kelvinID) != nil)
        #expect(await store.record(id: signID) == nil)

        // A canonical String-keyed custom store must not have an expired task removed
        // when looked up under a mismatched spelling, and must remove by the record's own ID.
        actor CanonicalStore: TaskStore {
            var tasks: [String: TaskRecord] = [:]
            private(set) var removedIDs: [String] = []
            func insert(_ record: TaskRecord) { tasks[record.id] = record }
            func record(id: String) -> TaskRecord? { tasks[id] }
            func update(_ record: TaskRecord) { tasks[record.id] = record }
            func remove(id: String) {
                removedIDs.append(id)
                tasks[id] = nil
            }
            func records(owner: String?) -> [TaskRecord] { tasks.values.filter { $0.owner == owner } }
            func removeExpired(asOf date: Date) -> [String] { [] }
        }
        let customStore = CanonicalStore()
        let expired = TaskRecord(
            id: kelvinID, protocolVersion: Version.v2026_07_28, method: CallTool.name,
            createdAt: Date().addingTimeInterval(-60), owner: kelvinOwner, timeToLive: .milliseconds(1),
            pollInterval: .milliseconds(10), status: .working)
        await customStore.insert(expired)
        let customManager = TaskManager(store: customStore, principal: PrincipalResolver { $0.clientInfo?.name })
        let kelvinContext = Server.HandlerContext(
            requestID: 1, method: CallTool.name, clientInfo: .init(name: kelvinOwner, version: "1"))
        let signContext = Server.HandlerContext(
            requestID: 2, method: CallTool.name, clientInfo: .init(name: signOwner, version: "1"))

        // Mismatched spelling must return nil without expiring or removing the real task.
        #expect(try await customManager.lookup(signID, context: kelvinContext, generation: .v2) == nil)
        #expect(await customStore.removedIDs.isEmpty)
        // Exact spelling expires and removes by the record's exact ID.
        #expect(try await customManager.lookup(kelvinID, context: kelvinContext, generation: .v2) == nil)
        #expect(await customStore.removedIDs.map(ExactString.init) == [ExactString(kelvinID)])

        // Owner isolation in lookup, list, and per-principal capacity.
        let ownerManager = TaskManager(
            configuration: .init(maximumActiveTasks: 10, maximumActiveTasksPerPrincipal: 1),
            principal: PrincipalResolver { $0.clientInfo?.name })
        let createdForKelvin = try #require(
            try await ownerManager.create(
                context: kelvinContext, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: nil, pollInterval: nil))
        #expect(try await ownerManager.lookup(createdForKelvin.id, context: kelvinContext, generation: .v2) != nil)
        #expect(try await ownerManager.lookup(createdForKelvin.id, context: signContext, generation: .v2) == nil)
        #expect(try await ownerManager.listPage(context: signContext, generation: .v2, cursor: nil, limit: 10).tasks.isEmpty)
        // Per-principal limit of 1 for kelvinOwner does not block canonically equivalent signOwner.
        let createdForSign = try await ownerManager.create(
            context: signContext, method: CallTool.name, protocolVersion: Version.v2026_07_28,
            requestedTTL: nil, ttl: nil, pollInterval: nil)
        #expect(createdForSign != nil)
        // Second task for kelvinOwner is blocked by its own per-principal limit of 1.
        let blockedForKelvin = try await ownerManager.create(
            context: kelvinContext, method: CallTool.name, protocolVersion: Version.v2026_07_28,
            requestedTTL: nil, ttl: nil, pollInterval: nil)
        #expect(blockedForKelvin == nil)
    }

    @Test("Input keys stay unique for the life of the task")
    func inputKeys() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let id = try #require(try await server.call("askTwice")["taskId"]?.stringValue)
        var keys: [String] = []
        for name in ["A", "B"] {
            var waiting = try await server.wait(id, for: "input_required")
            // The status changes before the second request is recorded.
            while waiting["inputRequests"]?.objectValue?.keys.first.map({ !keys.contains($0) }) != true {
                try await Task.sleep(for: .milliseconds(5))
                waiting = try await server.get(id)
            }
            let key = try #require(waiting["inputRequests"]?.objectValue?.keys.first)
            keys.append(key)
            _ = try await server.result(
                UpdateTask.name,
                ["taskId": .string(id), "inputResponses": [key: ["action": "accept", "content": ["name": .string(name)]]]])
        }
        #expect(keys == ["q", "q#2"])
        let done = try await server.wait(id)
        #expect(done["result"]?.objectValue?["content"] == [["type": "text", "text": "A,B"]])
    }

    @Test("Input the client cannot answer fails the task with -32021")
    func inputWithoutCapability() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let capabilities: Value = ["extensions": [ExtensionID.tasks: [:]]]
        let id = try #require(try await server.call("ask", capabilities: capabilities)["taskId"]?.stringValue)
        let done = try await server.wait(id)
        #expect(done["status"] == "failed")
        #expect(done["error"]?.objectValue?["code"] == -32021)
    }

    @Test("Run inline, work cannot ask for input at 2026-07-28")
    func inlineInput() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let reply = try await server.request(
            CallTool.name, ["name": "ask"], capabilities: ["elicitation": [:]])
        #expect(reply.objectValue?["error"]?.objectValue?["code"] == -32021)
    }

    @Test("A task lives for its ttlMs and is gone after it")
    func expiry() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let start = ContinuousClock.now
        let created = try await server.call("slow", ["ttlMs": 1000])
        let id = try #require(created["taskId"]?.stringValue)
        #expect(created["ttlMs"] == 1000)
        let read = try await server.request(GetTask.name, ["taskId": .string(id)])
        // The task is only certain to be alive while less than its ttl passed
        // since before it was created; a loaded machine can take longer.
        if ContinuousClock.now - start < .milliseconds(1000) {
            #expect(read.objectValue?["result"]?.objectValue?["taskId"] == .string(id))
        }
        #expect(await eventually { (try? await server.errorCode(GetTask.name, ["taskId": .string(id)])) == -32602 })
    }

    @Test("A call cancelled after it created its task cancels the task, and gets no answer")
    func cancelledCreation() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let call = message(id: 77, method: CallTool.name, params: ["name": "lateAnswer"], capabilities: tasksCapabilities)
        try await server.wire.send(call, expecting: 0)
        let started = ContinuousClock.now + .seconds(30)
        while await server.ran.value == 0, ContinuousClock.now < started { try await Task.sleep(for: .milliseconds(5)) }
        try await server.wire.send(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":77}}"#, expecting: 0)
        let cancelled = ContinuousClock.now + .seconds(30)
        while await !server.cancelled.isSet, ContinuousClock.now < cancelled { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await server.cancelled.isSet)
        try await Task.sleep(for: .milliseconds(400))
        let answer = try await sentMessage(server.wire, timeout: .milliseconds(50)) { $0.objectValue?["id"] == 77 }
        #expect(answer == nil)
    }

    @Test("Input the work stops waiting for is withdrawn from the task")
    func withdrawnInput() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let id = try #require(try await server.call("giveUp")["taskId"]?.stringValue)
        let waiting = try await server.wait(id, for: "input_required")
        #expect(waiting["status"] == "input_required")
        #expect(waiting["inputRequests"]?.objectValue?.keys.sorted() == ["q"])
        await server.withdrawInput.open()
        var later = try await server.get(id)
        let deadline = ContinuousClock.now + .seconds(30)
        while later["status"] == "input_required", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            later = try await server.get(id)
        }
        #expect(later["status"] == "working")
        #expect(later["inputRequests"] == nil)
        await server.finishGiveUp.open()
        let done = try await server.wait(id)
        #expect(done["result"]?.objectValue?["content"] == [["type": "text", "text": "gave up"]])
    }

    @Test("Work handed to another system: complete(id:with:) finishes the task and ends the work")
    func externalCompletion() async throws {
        let manager = TaskManager()
        let ended = Flag()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.serveTasks(with: manager)
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [Tool(name: "job", description: nil, inputSchema: [:], execution: .init(taskSupport: .required))])
        }
        await server.setHandler(for: CallTool.self) { _, context in
            try await context.runAsTask { task in
                do {
                    try await task.waitUntilFinished()
                } catch {
                    await ended.set()
                    throw error
                }
            }
        }
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }
        let created = try await wire.send(
            message(id: 1, method: CallTool.name, params: ["name": "job"], capabilities: tasksCapabilities))
        let id = try #require(created.first?.objectValue?["result"]?.objectValue?["taskId"]?.stringValue)
        try await manager.complete(id: id, with: .init(content: [.text("from the job")]))
        let got = try await wire.send(
            message(id: 2, method: GetTask.name, params: ["taskId": .string(id)], capabilities: tasksCapabilities))
        let task = try #require(got.first?.objectValue?["result"]?.objectValue)
        #expect(task["status"] == "completed")
        #expect(task["result"]?.objectValue?["content"] == [["type": "text", "text": "from the job"]])
        let deadline = ContinuousClock.now + .seconds(30)
        while await !ended.isSet, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await ended.isSet)
        try await manager.fail(id: id, with: .internalError("late"))
        #expect(try await manager.record(id: id)?.status == .completed)
    }

    @Test("Work handed to another system: fail(id:with:) fails the task and ends waitUntilFinished()")
    func externalFailure() async throws {
        let manager = TaskManager()
        let ended = Flag()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.serveTasks(with: manager)
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [Tool(name: "job", description: nil, inputSchema: [:], execution: .init(taskSupport: .required))])
        }
        await server.setHandler(for: CallTool.self) { _, handlerContext in
            try await handlerContext.runAsTask { context in
                do {
                    try await context.waitUntilFinished()
                } catch {
                    await ended.set()
                    throw error
                }
            }
        }
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }
        let created = try await wire.send(
            message(id: 1, method: CallTool.name, params: ["name": "job"], capabilities: tasksCapabilities))
        let id = try #require(created.first?.objectValue?["result"]?.objectValue?["taskId"]?.stringValue)
        try await manager.fail(id: id, with: .internalError("job failed"))
        let got = try await wire.send(
            message(id: 2, method: GetTask.name, params: ["taskId": .string(id)], capabilities: tasksCapabilities))
        let task = try #require(got.first?.objectValue?["result"]?.objectValue)
        #expect(task["status"] == "failed")
        #expect(task["statusMessage"]?.stringValue?.contains("job failed") == true)
        let deadline = ContinuousClock.now + .seconds(30)
        while await !ended.isSet, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await ended.isSet)
    }

    @Test("A failed task says why in its status message")
    func failureMessage() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let done = try await server.wait(try #require(try await server.call("protocolError")["taskId"]?.stringValue))
        #expect(done["statusMessage"]?.stringValue?.contains("nope") == true)
    }

    private struct TaskBridgedURLError: CustomNSError, LocalizedError, Sendable {
        static var errorDomain: String { "NSURLErrorDomain" }
        let errorCode: Int
        let failingURL: URL
        let localizedMessage: String?

        var errorUserInfo: [String: Any] {
            var info: [String: Any] = [
                "NSErrorFailingURLKey": failingURL,
                "NSErrorFailingURLStringKey": failingURL.absoluteString,
            ]
            if let localizedMessage { info[NSLocalizedDescriptionKey] = localizedMessage }
            return info
        }

        var errorDescription: String? { localizedMessage }
    }

    private static func makeTaskURLError(code: Int, url: URL, localizedMessage: String? = nil) -> any Swift.Error {
        #if HTTPClient || !canImport(FoundationNetworking)
            var userInfo: [String: Any] = [
                NSURLErrorFailingURLErrorKey: url,
                NSURLErrorFailingURLStringErrorKey: url.absoluteString,
            ]
            if let localizedMessage {
                userInfo[NSLocalizedDescriptionKey] = localizedMessage
            }
            let urlCode: URLError.Code = switch code {
            case -1001: .timedOut
            case -1004: .cannotConnectToHost
            default: .unknown
            }
            return URLError(urlCode, userInfo: userInfo)
        #else
            return TaskBridgedURLError(errorCode: code, failingURL: url, localizedMessage: localizedMessage)
        #endif
    }

    @Test("A task failing with transportError(URLError) omits the failing URL from statusMessage")
    func transportErrorStatusMessageOmitsURL() async throws {
        let manager = TaskManager()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.serveTasks(with: manager)
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [Tool(name: "upstream", description: nil, inputSchema: [:], execution: .init(taskSupport: .required))])
        }
        await server.setHandler(for: CallTool.self) { _, handlerContext in
            try await handlerContext.runAsTask { _ in
                let upstreamURL = URL(string: "https://user:pass-secret@internal.example.com/v1?k=query-secret")!
                let urlError = Self.makeTaskURLError(code: -1004, url: upstreamURL)
                throw MCPError.transportError(urlError)
            }
        }
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }

        let created = try await wire.send(
            message(id: 1, method: CallTool.name, params: ["name": "upstream"], capabilities: tasksCapabilities))
        let id = try #require(created.first?.objectValue?["result"]?.objectValue?["taskId"]?.stringValue)

        let deadline = ContinuousClock.now + .seconds(30)
        var task: [String: Value] = [:]
        while ContinuousClock.now < deadline {
            let got = try await wire.send(
                message(id: 2, method: GetTask.name, params: ["taskId": .string(id)], capabilities: tasksCapabilities))
            task = got.first?.objectValue?["result"]?.objectValue ?? [:]
            if task["status"] == "failed" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(task["status"] == "failed")
        let statusMessage = try #require(task["statusMessage"]?.stringValue)
        #expect(statusMessage == "Transport error: URLError(code: -1004)")
        #expect(!statusMessage.contains("internal.example.com"))
        #expect(!statusMessage.contains("pass-secret"))
        #expect(!statusMessage.contains("query-secret"))
    }

    @Test("A task failing with unwrapped URLError, ResultDecodingError, OAuthAuthorizationError, or ServerCardError omits URLs")
    func unwrappedURLErrorStatusMessageOmitsURL() async throws {
        let manager = TaskManager()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.serveTasks(with: manager)
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [
                Tool(name: "urlerr", description: nil, inputSchema: [:], execution: .init(taskSupport: .required)),
                Tool(name: "nserr", description: nil, inputSchema: [:], execution: .init(taskSupport: .required)),
                Tool(name: "decodeerr", description: nil, inputSchema: [:], execution: .init(taskSupport: .required)),
                Tool(name: "oautherr", description: nil, inputSchema: [:], execution: .init(taskSupport: .required)),
                Tool(name: "carderr", description: nil, inputSchema: [:], execution: .init(taskSupport: .required)),
                Tool(name: "inlineerr", description: nil, inputSchema: [:], execution: .init(taskSupport: .optional)),
            ])
        }
        await server.setHandler(for: CallTool.self) { params, handlerContext in
            try await handlerContext.runAsTask { _ in
                let upstreamURL = URL(string: "https://user:pass-secret@internal.example.com/v1?k=query-secret")!
                let urlError = Self.makeTaskURLError(
                    code: -1001,
                    url: upstreamURL,
                    localizedMessage: "timed out calling \(upstreamURL.absoluteString)"
                )
                switch params.name {
                case "urlerr", "inlineerr":
                    throw urlError
                case "nserr":
                    throw NSError(
                        domain: "NSURLErrorDomain",
                        code: -1003,
                        userInfo: [
                            "NSErrorFailingURLStringKey": upstreamURL.absoluteString,
                            NSLocalizedDescriptionKey: "cannot find \(upstreamURL.absoluteString)",
                        ]
                    )
                case "decodeerr":
                    throw ResultDecodingError(
                        expectedTypeName: "Demo.Result",
                        rawResult: ["secret": "raw-body-secret"],
                        underlyingError: urlError
                    )
                case "oautherr":
                    throw OAuthAuthorizationError(
                        code: .authorizationServerMetadataDiscoveryFailed,
                        url: upstreamURL.absoluteString,
                        detail: "failed"
                    )
                default:
                    throw ServerCardError(.insecureURL, "Rejected http://internal.example.com/card?k=query-secret")
                }
            }
        }
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }

        let taskCases: [(Int, String, String)] = [
            (1, "urlerr", "Internal error: URLError(code: -1001)"),
            (3, "nserr", "Internal error: URLError(code: -1003)"),
            (5, "decodeerr", "Internal error: ResultDecodingError(Demo.Result): URLError(code: -1001)"),
            (7, "oautherr", "Internal error: OAuthAuthorizationError(code: authorizationServerMetadataDiscoveryFailed)"),
            (9, "carderr", "Internal error: ServerCardError(insecureURL)"),
        ]
        for (reqID, toolName, expectedMessage) in taskCases {
            let created = try await wire.send(
                message(id: reqID, method: CallTool.name, params: ["name": .string(toolName)], capabilities: tasksCapabilities)
            )
            let id = try #require(created.first?.objectValue?["result"]?.objectValue?["taskId"]?.stringValue)

            let deadline = ContinuousClock.now + .seconds(30)
            var task: [String: Value] = [:]
            while ContinuousClock.now < deadline {
                let got = try await wire.send(
                    message(
                        id: reqID + 1, method: GetTask.name, params: ["taskId": .string(id)],
                        capabilities: tasksCapabilities)
                )
                task = got.first?.objectValue?["result"]?.objectValue ?? [:]
                if task["status"] == "failed" { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(task["status"] == "failed")
            let statusMessage = try #require(task["statusMessage"]?.stringValue)
            #expect(statusMessage == expectedMessage)
            #expect(!statusMessage.contains("internal.example.com"))
            #expect(!statusMessage.contains("pass-secret"))
            #expect(!statusMessage.contains("query-secret"))
            #expect(!statusMessage.contains("raw-body-secret"))
        }

        // Inline runAsTask (when client does not declare task capability) also routes through internalWireError.
        let inlineReply = try await wire.send(
            message(id: 20, method: CallTool.name, params: ["name": "inlineerr"], capabilities: [:])
        )
        let inlineErr = try #require(inlineReply.first?.objectValue?["error"]?.objectValue)
        let inlineMessage = try #require(inlineErr["message"]?.stringValue)
        #expect(inlineMessage == "Internal error: URLError(code: -1001)")
        #expect(!inlineMessage.contains("internal.example.com"))
        #expect(!inlineMessage.contains("pass-secret"))
        #expect(!inlineMessage.contains("query-secret"))
    }

    @Test("Without a principal hook only the overall limit applies")
    func noPrincipalLimit() async throws {
        let manager = TaskManager(configuration: .init(maximumActiveTasks: 3, maximumActiveTasksPerPrincipal: 1))
        let server = try await TaskServer(manager: manager)
        defer { Task { await server.stop() } }
        for _ in 0..<3 {
            #expect(try await server.call("slow", ["seconds": 30])["resultType"] == "task")
        }
        #expect(try await server.call("slow")["content"] == [["type": "text", "text": "inline"]])

        let bound = TaskManager(
            configuration: .init(maximumActiveTasksPerPrincipal: 1), principal: PrincipalResolver { _ in "one" })
        let other = try await TaskServer(manager: bound)
        defer { Task { await other.stop() } }
        #expect(try await other.call("slow", ["seconds": 30])["resultType"] == "task")
        #expect(try await other.call("slow")["content"] == [["type": "text", "text": "inline"]])
    }

    @Test("The maximum TTL shortens a longer one")
    func maximumTTL() async throws {
        let server = try await TaskServer(manager: TaskManager(configuration: .init(maximumTimeToLive: .seconds(2))))
        defer { Task { await server.stop() } }
        #expect(try await server.call("slow")["ttlMs"] == 2000)
    }

    @Test("At the task limit an optional tool runs inline and a required one fails")
    func capacity() async throws {
        let manager = TaskManager(configuration: .init(maximumActiveTasks: 1))
        let server = try await TaskServer(manager: manager)
        defer { Task { await server.stop() } }
        let first = try await server.call("slow", ["seconds": 30])
        #expect(first["resultType"] == "task")
        #expect(try await server.call("slow")["content"] == [["type": "text", "text": "inline"]])
        #expect(try await server.errorCode(CallTool.name, ["name": "must"]) == -32603)
        _ = try await server.result(CancelTask.name, ["taskId": try #require(first["taskId"])])
        #expect(try await server.call("slow")["resultType"] == "task")
    }

    @Test("With a principal, another caller cannot see the task")
    func principal() async throws {
        let manager = TaskManager(principal: PrincipalResolver { context in context.clientInfo?.name })
        let server = try await TaskServer(manager: manager)
        defer { Task { await server.stop() } }
        func meta(_ name: String) -> [String: Value] {
            ["_meta": [MetaKey.clientInfo: ["name": .string(name), "version": "1"]]]
        }
        var params = meta("alice")
        params["name"] = "slow"
        let id = try #require(try await server.result(CallTool.name, params)["taskId"])
        var get = meta("alice")
        get["taskId"] = id
        #expect(try await server.result(GetTask.name, get)["taskId"] == id)
        get = meta("mallory")
        get["taskId"] = id
        #expect(try await server.errorCode(GetTask.name, get) == -32602)
        #expect(try await server.errorCode(CancelTask.name, get) == -32602)
        #expect(try await manager.record(id: try #require(id.stringValue))?.owner == "alice")
    }

    @Test("A handler-registered task method is not replaced by serveTasks")
    func applicationHandlerWins() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: GetTask.self) { params, _ in
            TaskSnapshot(taskID: params.taskID, status: .completed, createdAt: created, lastUpdatedAt: created)
        }
        await server.serveTasks()
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }
        let reply = try await wire.send(
            message(id: 1, method: GetTask.name, params: ["taskId": "mine"], capabilities: tasksCapabilities))
        #expect(reply.first?.objectValue?["result"]?.objectValue?["status"] == "completed")
    }

    @Test("A server without serveTasks answers task methods with -32601")
    func withoutTasks() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }
        let reply = try await wire.send(
            message(id: 1, method: GetTask.name, params: ["taskId": "x"], capabilities: tasksCapabilities))
        #expect(reply.first?.objectValue?["error"]?.objectValue?["code"] == -32601)
        let discover = try await wire.send(message(id: 2, method: DiscoverServer.name, capabilities: [:]))
        #expect(
            discover.first?.objectValue?["result"]?.objectValue?["capabilities"]?.objectValue?["extensions"] == nil)
    }

    @Test("An input-required round may end in a task")
    func roundTripThenTask() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.serveTasks()
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [Tool(name: "t", description: nil, inputSchema: [:], execution: .init(taskSupport: .required))])
        }
        await server.setHandler(for: CallTool.self) { params, context in
            guard let name = params.inputResponses?["n"]?.elicitation?.content?["name"]?.stringValue else {
                return .inputRequired(.requests(["n": .elicitation(message: "Name?")]))
            }
            return try await context.runAsTask { _ in .init(content: [.text("Hello, \(name)")]) }
        }
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }
        let first = try await wire.send(message(id: 1, method: CallTool.name, params: ["name": "t"], capabilities: tasksCapabilities))
        let round = try #require(first.first?.objectValue?["result"]?.objectValue)
        #expect(round["resultType"] == "input_required")
        #expect(round["taskId"] == nil)
        let second = try await wire.send(
            message(
                id: 2, method: CallTool.name,
                params: ["name": "t", "inputResponses": ["n": ["action": "accept", "content": ["name": "Bo"]]]],
                capabilities: tasksCapabilities))
        let task = try #require(second.first?.objectValue?["result"]?.objectValue)
        #expect(task["resultType"] == "task")
        #expect(task["requestState"] == nil)
    }
}

@Suite("Tasks over HTTP at 2026-07-28")
struct StatelessHTTPTaskTests {
    private func request(_ body: String, name: String?) -> HTTPRequest {
        var headers = [
            "Content-Type": "application/json", "Accept": "application/json, text/event-stream",
            "MCP-Protocol-Version": Version.v2026_07_28,
        ]
        if let method = (try? JSONDecoder().decode(Value.self, from: Data(body.utf8)))?.objectValue?["method"]?.stringValue {
            headers[MCPRequestHeaders.method] = method
        }
        if let name { headers[MCPRequestHeaders.name] = name }
        return HTTPRequest(method: "POST", headers: headers, body: Data(body.utf8), path: "/mcp")
    }

    @Test("Mcp-Name must carry the task id")
    func nameHeader() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.serveTasks()
        let transport = StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }
        let body = message(id: 1, method: GetTask.name, params: ["taskId": "abc"], capabilities: tasksCapabilities)

        let matching = await transport.handleRequest(request(body, name: "abc"))
        #expect(matching.statusCode == 400)
        let unknown = try JSONDecoder().decode(Value.self, from: #require(matching.bodyData))
        #expect(unknown.objectValue?["error"]?.objectValue?["code"] == -32602)

        for name in ["other", nil] as [String?] {
            let response = await transport.handleRequest(request(body, name: name))
            let value = try JSONDecoder().decode(Value.self, from: #require(response.bodyData))
            #expect(response.statusCode == 400)
            #expect(value.objectValue?["error"]?.objectValue?["code"] == -32020, "\(name ?? "missing")")
        }
    }
}

// MARK: - Client at 2026-07-28

private actor Answers {
    private(set) var messages: [String] = []
    func record(_ message: String) { messages.append(message) }
}

/// A connected client and server of the task tools.
private func connectTaskClient(
    manager: TaskManager = TaskManager(configuration: .init(pollInterval: .milliseconds(10))),
    tasks: Client.Configuration.TaskOptions? = .init(minimumPollInterval: .milliseconds(5)),
    multiRoundTrip: Client.Configuration.MultiRoundTripOptions = .enabled,
    cancelled: Flag = Flag(),
    ran: Counter = Counter(),
    elicit: (@Sendable (String) async throws -> CreateElicitation.Result)? = nil
) async throws -> (Client, Server) {
    let server = await makeTaskServer(manager: manager, cancelled: cancelled, ran: ran)
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)
    let client = Client(
        info: .init(name: "c", version: "1"),
        capabilities: .init(elicitation: elicit == nil ? nil : .init()),
        configuration: .init(
            protocolMode: .stateless(version: Version.v2026_07_28), multiRoundTrip: multiRoundTrip, tasks: tasks))
    if let elicit {
        await client.setElicitationHandler { params, _ in
            guard case .form(let form) = params else { return .init(action: .decline) }
            return try await elicit(form.message)
        }
    }
    try await client.connect(transport: clientTransport)
    return (client, server)
}

private func text(_ result: CallTool.Result) -> String? {
    if case .text(let text, _, _)? = result.content.first { return text }
    return nil
}

@Suite("Client tasks at 2026-07-28")
struct ClientTaskTests {
    @Test("With tasks configured, callTool declares the extension and drives the task")
    func drivesTask() async throws {
        let (client, server) = try await connectTaskClient()
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(text(try await client.callTool(name: "slow")) == "task")
        #expect(text(try await client.callTool(name: "sync")) == "sync")
    }

    @Test("A deny-all input limit fails a task's input request before any handler runs", arguments: [0, -1])
    func zeroTaskInputRequests(limit: Int) async throws {
        let inputs = Counter()
        let (client, server) = try await connectTaskClient(
            multiRoundTrip: .init(maximumInputRequests: limit)
        ) { _ in
            await inputs.increment()
            return .init(action: .accept, content: ["name": "Ada"])
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        await #expect {
            _ = try await client.callTool(name: "ask")
        } throws: { error in
            guard case .internalError(let detail?) = error as? MCPError else { return false }
            return detail.hasSuffix("asked for 1 inputs at once, more than 0")
        }
        #expect(await inputs.value == 0)
    }

    @Test("Without tasks configured, the server runs the work inline")
    func inlineWithoutConfiguration() async throws {
        let (client, server) = try await connectTaskClient(tasks: nil)
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(text(try await client.callTool(name: "slow")) == "inline")
        await #expect(throws: MCPError.self) { try await client.callTool(name: "must") }
    }

    @Test("Input requests are answered with the client's handlers")
    func answersInput() async throws {
        let answers = Answers()
        let (client, server) = try await connectTaskClient { message in
            await answers.record(message)
            let name = message == "Two?" ? "B" : message == "One?" ? "A" : "Ada"
            return .init(action: .accept, content: ["name": .string(name)])
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(text(try await client.callTool(name: "ask")) == "Ada")
        #expect(text(try await client.callTool(name: "askTwice")) == "A,B")
        #expect(await answers.messages == ["Name?", "One?", "Two?"])
    }

    @Test("Outcomes: a tool error is returned, a protocol error is thrown")
    func outcomes() async throws {
        let (client, server) = try await connectTaskClient()
        defer { Task { await client.disconnect(); await server.stop() } }
        let toolError = try await client.callTool(name: "toolError")
        #expect(toolError.isError == true)
        #expect(text(toolError) == "bad")
        do {
            _ = try await client.callTool(name: "protocolError")
            Issue.record("Expected an error")
        } catch let error as MCPError {
            #expect(error.code == -32602)
        }
    }

    @Test("A task cancelled on the server throws TaskCancelledError")
    func cancelledOnServer() async throws {
        let manager = TaskManager(configuration: .init(pollInterval: .milliseconds(10)))
        let (client, server) = try await connectTaskClient(manager: manager)
        defer { Task { await client.disconnect(); await server.stop() } }
        let created = try await client.startToolCall(name: "slow", arguments: ["seconds": 30]).value
        let task = try #require(created.task)
        #expect(created.resultType == .task)
        let handle = client.taskHandle(for: task)
        #expect(try await handle.snapshot().status == .working)
        try await manager.cancel(id: task.taskID)
        await #expect(throws: TaskCancelledError(taskID: task.taskID, statusMessage: "The task was cancelled")) {
            try await handle.result()
        }
    }

    @Test("A throwing input handler cancels the task")
    func handlerFailureCancels() async throws {
        struct Refused: Error {}
        let manager = TaskManager(configuration: .init(pollInterval: .milliseconds(10)))
        let (client, server) = try await connectTaskClient(manager: manager) { _ in throw Refused() }
        defer { Task { await client.disconnect(); await server.stop() } }
        let created = try await client.startToolCall(name: "ask").value
        let id = try #require(created.task?.taskID)
        await #expect(throws: (any Error).self) { try await client.taskHandle(id: id).result() }
        let deadline = ContinuousClock.now + .seconds(30)
        while try await manager.record(id: id)?.status != .cancelled, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try await manager.record(id: id)?.status == .cancelled)
    }

    @Test("Cancelling the caller cancels the task on the server")
    func callerCancellation() async throws {
        let cancelled = Flag()
        let ran = Counter()
        let (client, server) = try await connectTaskClient(cancelled: cancelled, ran: ran)
        defer { Task { await client.disconnect(); await server.stop() } }
        let call = Task { try await client.callTool(name: "slow", arguments: ["seconds": 30]) }
        // The task runs on the server before the caller gives up.
        var deadline = ContinuousClock.now + .seconds(10)
        while await ran.value == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await ran.value == 1)
        call.cancel()
        _ = await call.result
        deadline = ContinuousClock.now + .seconds(10)
        while await !cancelled.isSet, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await cancelled.isSet)
    }

    @Test("cancelTask acknowledges at 2026-07-28 and the task reads as cancelled")
    func cancelTask() async throws {
        let (client, server) = try await connectTaskClient()
        defer { Task { await client.disconnect(); await server.stop() } }
        let created = try await client.startToolCall(name: "slow", arguments: ["seconds": 30]).value
        let id = try #require(created.task?.taskID)
        #expect(try await client.cancelTask(id: id).task == nil)
        #expect(try await client.getTask(id: id).status == .cancelled)
        await #expect(throws: MCPError.self) { try await client.getTask(id: "unknown") }

        // cancelTask returns the full CancelTask.Result, preserving _meta alongside any snapshot.
        let metaServer = Server(info: .init(name: "s", version: "1"), capabilities: .init())
        await metaServer.setHandler(for: CancelTask.self) { params, _ in
            CancelTask.Result(
                task: TaskSnapshot(taskID: params.taskID, status: .cancelled, createdAt: Date()),
                meta: Metadata(fields: ["vendor.example/reason": "user-request"]))
        }
        let (ct, st) = InMemoryTransport.makePair()
        try await metaServer.start(transport: st)
        let metaClient = Client(info: .init(name: "c", version: "1"))
        try await metaClient.connect(transport: ct)
        defer { Task { await metaClient.disconnect(); await metaServer.stop() } }
        let cancelledResult = try await metaClient.cancelTask(id: "t-meta")
        #expect(cancelledResult.task?.taskID == "t-meta")
        #expect(cancelledResult.task?.status == .cancelled)
        #expect(cancelledResult.meta?["vendor.example/reason"] == .string("user-request"))
    }

    @Test("A connection that closes while result() waits between polls ends it with the connection's error")
    func connectionClosedBetweenPolls() async throws {
        // The server suggests 10 s between polls.
        let server = await makeTaskServer(manager: TaskManager(configuration: .init(pollInterval: .seconds(10))))
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(
            info: .init(name: "c", version: "1"),
            configuration: .init(protocolMode: .stateless(version: Version.v2026_07_28), tasks: .init()))
        try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect(); await server.stop() } }
        let created = try await client.startToolCall(name: "slow", arguments: ["seconds": 30]).value
        let handle = client.taskHandle(for: try #require(created.task))
        let drive = Task { try await handle.result() }
        let deadline = ContinuousClock.now + .seconds(30)
        while await client.taskPollerCount() == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await client.taskPollerCount() == 1)

        let closed = ContinuousClock.now
        await serverTransport.disconnect()
        await #expect(throws: MCPError.connectionClosed) { try await drive.value }
        #expect(ContinuousClock.now - closed < .seconds(3))
        #expect(await client.taskPollerCount() == 0)
    }

    @Test("A task notification wakes only the poller of the task with the same code points")
    func taskNotificationsMatchExactly() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        let initialize = Task {
            try await transport.waitForSentMessages()
            let data = try #require(await transport.sentMessages.last?.data(using: .utf8))
            let request = try JSONDecoder().decode(Request<Initialize>.self, from: data)
            try await transport.queue(
                response: Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake, capabilities: .init(tools: .init()),
                        serverInfo: .init(name: "s", version: "1"), instructions: nil)))
        }
        try await client.connect(transport: transport)
        try await initialize.value
        defer { Task { await client.disconnect() } }
        func notify(_ escapedID: String) async {
            await transport.queue(
                data: Data(
                    #"{"jsonrpc":"2.0","method":"notifications/tasks/status","params":{"taskId":"\#(escapedID)","status":"working","createdAt":"2026-01-01T00:00:00Z","lastUpdatedAt":"2026-01-01T00:00:00Z","ttlMs":null}}"#
                        .utf8))
        }

        let exact = Task { try await client.waitForTask("task-K", timeout: .seconds(60)) }
        #expect(await eventually { await client.taskPollerCount() == 1 })

        // U+212A KELVIN SIGN: equal to "K" as a Swift string, another task.
        // Its poller returns once the notification is handled.
        await notify(#"task-\u212A"#)
        let sign = await outcome(within: .seconds(10)) {
            try await client.waitForTask("task-\u{212A}", timeout: .seconds(60))
        }
        #expect(!sign.didTimeOut, "the notification did not reach its own task")
        #expect(await client.taskPollerCount() == 1, "the notification woke the poller of another task")

        await notify("task-K")
        let woken = await outcome(within: .seconds(10)) { try await exact.value }
        #expect(!woken.didTimeOut)
        #expect(await client.taskPollerCount() == 0)
    }

    @Test("Poll intervals are kept within the configured bounds")
    func pollBounds() throws {
        let options = Client.Configuration.TaskOptions(
            minimumPollInterval: .milliseconds(100), maximumPollInterval: .seconds(2),
            defaultPollInterval: .milliseconds(700))
        #expect(options.pollInterval(suggested: .milliseconds(5)) == .milliseconds(100))
        #expect(options.pollInterval(suggested: .seconds(60)) == .seconds(2))
        #expect(options.pollInterval(suggested: nil) == .milliseconds(700))
        #expect(options.pollInterval(suggested: .milliseconds(250)) == .milliseconds(250))
        #expect(options.pollInterval(suggested: .milliseconds(Int.max)) == options.maximumPollInterval)
        #expect(options.pollInterval(suggested: .zero) == options.minimumPollInterval)

        let configuration = Client.Configuration(tasks: options)
        let data = try JSONEncoder().encode(configuration)
        #expect(try JSONDecoder().decode(Client.Configuration.self, from: data) == configuration)
        let old = try JSONDecoder().decode(Client.Configuration.self, from: Data(#"{"strict":false}"#.utf8))
        #expect(old.tasks == nil)
        let partial = try JSONDecoder().decode(Client.Configuration.TaskOptions.self, from: Data("{}".utf8))
        #expect(partial == .init())
    }

    @Test("Saved task options write durations in milliseconds")
    func savedTaskOptions() throws {
        #expect(
            try wireString(Client.Configuration.TaskOptions())
                == #"{"augmentation":"whenRequired","defaultPollIntervalMs":1000,"maximumPollIntervalMs":30000,"minimumPollIntervalMs":100}"#
        )
        let options = Client.Configuration.TaskOptions(
            minimumPollInterval: .microseconds(2500), maximumPollInterval: .seconds(Int64.max),
            defaultPollInterval: .seconds(-1), augmentation: .whenSupported, requestedTimeToLive: .seconds(90))
        let saved = try wireString(options)
        #expect(
            saved
                == #"{"augmentation":"whenSupported","defaultPollIntervalMs":0,"maximumPollIntervalMs":\#(Int.max),"minimumPollIntervalMs":2,"requestedTimeToLiveMs":90000}"#
        )
        let loaded = try JSONDecoder().decode(Client.Configuration.TaskOptions.self, from: Data(saved.utf8))
        #expect(loaded.minimumPollInterval == .milliseconds(2))
        #expect(loaded.maximumPollInterval == .milliseconds(Int.max))
        #expect(loaded.defaultPollInterval == .zero)
        #expect(loaded.requestedTimeToLive == .seconds(90))
        let invalid = #"{"minimumPollIntervalMs":-5,"defaultPollIntervalMs":"soon","requestedTimeToLiveMs":null}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(Client.Configuration.TaskOptions.self, from: Data(invalid.utf8))
        }
    }

    @Test("Task options saved with the old duration form still decode")
    func oldTaskOptions() throws {
        func old(_ duration: Duration) throws -> String {
            String(decoding: try JSONEncoder().encode(duration), as: UTF8.self)
        }
        let saved = """
            {"minimumPollInterval":\(try old(.milliseconds(5))),"maximumPollInterval":\(try old(.seconds(3))),\
            "defaultPollInterval":\(try old(.milliseconds(1500))),"requestedTTL":\(try old(.seconds(60)))}
            """
        let options = try JSONDecoder().decode(Client.Configuration.TaskOptions.self, from: Data(saved.utf8))
        #expect(
            options
                == .init(
                    minimumPollInterval: .milliseconds(5), maximumPollInterval: .seconds(3),
                    defaultPollInterval: .milliseconds(1500), requestedTimeToLive: .seconds(60)))
        // The millisecond key wins over the old one.
        let both = Data(#"{"requestedTimeToLiveMs":1000,"requestedTTL":\#(try old(.seconds(60)))}"#.utf8)
        #expect(try JSONDecoder().decode(Client.Configuration.TaskOptions.self, from: both).requestedTimeToLive == .seconds(1))
        #expect(!(try wireString(options).contains("requestedTTL")))
    }
}

// MARK: - Server at 2025-11-25

private func handshakeMessage(id: Int, method: String, params: [String: Value] = [:]) -> String {
    let value: Value = ["jsonrpc": "2.0", "id": .int(id), "method": .string(method), "params": .object(params)]
    return String(decoding: try! JSONEncoder().encode(value), as: UTF8.self)
}

/// A task server driven by raw JSON-RPC over an `initialize` session.
private struct HandshakeTaskServer {
    let wire: WireExchange
    let cancelled = Flag()
    let initializeResult: [String: Value]
    private let ids = Counter()

    init(
        manager: TaskManager = TaskManager(
            configuration: .init(pollInterval: .milliseconds(10), sendsStatusNotifications: false)),
        version: String = Version.v2025_11_25, capabilities: Value = ["elicitation": [:]],
        logger: Logger? = nil
    ) async throws {
        let server = await makeTaskServer(manager: manager, cancelled: cancelled)
        wire = WireExchange(server: server, logger: logger)
        try await wire.start()
        let reply = try await wire.send(
            handshakeMessage(
                id: 0, method: Initialize.name,
                params: [
                    "protocolVersion": .string(version), "capabilities": capabilities,
                    "clientInfo": ["name": "c", "version": "1"],
                ]))
        initializeResult = reply.first?.objectValue?["result"]?.objectValue ?? [:]
        try await wire.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, expecting: 0)
    }

    func nextID() async -> Int {
        await ids.increment()
        return await ids.value
    }

    /// Sends a request and returns every message up to its response.
    func exchange(_ method: String, _ params: [String: Value] = [:], expecting count: Int = 1) async throws
        -> (id: Int, messages: [Value])
    {
        let id = await nextID()
        return (id, try await wire.send(handshakeMessage(id: id, method: method, params: params), expecting: count))
    }

    /// Sends a request and returns its response, skipping notifications.
    func request(_ method: String, _ params: [String: Value] = [:]) async throws -> Value {
        let (id, messages) = try await exchange(method, params)
        if let reply = messages.first(where: { $0.objectValue?["id"] == .int(id) }) { return reply }
        let reply = try await sentMessage(wire) { $0.objectValue?["id"] == .int(id) && $0.objectValue?["method"] == nil }
        return try #require(reply)
    }

    func result(_ method: String, _ params: [String: Value] = [:]) async throws -> [String: Value] {
        let reply = try await request(method, params)
        return try #require(reply.objectValue?["result"]?.objectValue, "\(reply)")
    }

    func errorCode(_ method: String, _ params: [String: Value] = [:]) async throws -> Int? {
        try await request(method, params).objectValue?["error"]?.objectValue?["code"]?.intValue
    }

    /// Calls a tool with `task`, and returns the task.
    func create(_ tool: String, _ arguments: [String: Value] = [:], ttl: Int? = nil) async throws -> [String: Value] {
        var task: [String: Value] = [:]
        if let ttl { task["ttl"] = .int(ttl) }
        let result = try await self.result(
            CallTool.name, ["name": .string(tool), "arguments": .object(arguments), "task": .object(task)])
        return try #require(result["task"]?.objectValue, "\(result)")
    }

    func wait(_ id: Value, for status: String? = nil) async throws -> [String: Value] {
        let deadline = ContinuousClock.now + .seconds(30)
        while true {
            let task = try await result(GetTask.name, ["taskId": id])
            let current = task["status"]?.stringValue ?? ""
            if current == status || TaskStatus(rawValue: current).isTerminal || ContinuousClock.now > deadline {
                return task
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func stop() async { await wire.stop() }
}

@Suite("Tasks at 2025-11-25")
struct HandshakeTaskServerTests {
    @Test("initialize declares the tasks capability; list only with a principal")
    func capabilities() async throws {
        let plain = try await HandshakeTaskServer()
        defer { Task { await plain.stop() } }
        let tasks = plain.initializeResult["capabilities"]?.objectValue?["tasks"]
        #expect(tasks == ["cancel": [:], "requests": ["tools": ["call": [:]]]])
        #expect(plain.initializeResult["capabilities"]?.objectValue?["extensions"] == nil)

        let bound = try await HandshakeTaskServer(manager: TaskManager(principal: PrincipalResolver { _ in "me" }))
        defer { Task { await bound.stop() } }
        #expect(bound.initializeResult["capabilities"]?.objectValue?["tasks"]?.objectValue?["list"] == [:])

        let old = try await HandshakeTaskServer(version: Version.v2025_06_18)
        defer { Task { await old.stop() } }
        #expect(old.initializeResult["capabilities"]?.objectValue?["tasks"] == nil)
        let tools = try await old.result(ListTools.name)["tools"]?.arrayValue ?? []
        #expect(tools.allSatisfy { $0.objectValue?["execution"] == nil })
    }

    @Test("tools/list carries execution at 2025-11-25")
    func listKeepsExecution() async throws {
        let server = try await HandshakeTaskServer()
        defer { Task { await server.stop() } }
        let tools = try await server.result(ListTools.name)["tools"]?.arrayValue ?? []
        let slow = tools.first { $0.objectValue?["name"] == "slow" }
        #expect(slow?.objectValue?["execution"] == ["taskSupport": "optional"])
    }

    @Test("An augmented call creates a nested task; tasks/result returns the result with related-task")
    func lifecycle() async throws {
        let server = try await HandshakeTaskServer()
        defer { Task { await server.stop() } }
        let task = try await server.create("slow", ttl: 60_000)
        #expect(task["status"] == "working")
        #expect(task["ttl"] == 60_000)
        #expect(task["pollInterval"] == 10)
        #expect(task["ttlMs"] == nil)
        let id = try #require(task["taskId"])

        let polled = try await server.result(GetTask.name, ["taskId": id])
        #expect(polled["taskId"] == id)
        #expect(polled["ttl"] == 60_000)
        #expect(polled["resultType"] == nil)

        let result = try await server.result(GetTaskPayload.name, ["taskId": id])
        #expect(result["content"] == [["type": "text", "text": "task"]])
        #expect(result["_meta"]?.objectValue?[MetaKey.relatedTask] == ["taskId": id])
        #expect(try await server.result(GetTask.name, ["taskId": id])["status"] == "completed")
    }

    @Test("Augmentation must match the tool: -32601 otherwise")
    func toolLevelNegotiation() async throws {
        let server = try await HandshakeTaskServer()
        defer { Task { await server.stop() } }
        for tool in ["sync", "forbidden"] {
            #expect(try await server.errorCode(CallTool.name, ["name": .string(tool), "task": [:]]) == -32601)
        }
        #expect(try await server.errorCode(CallTool.name, ["name": "must"]) == -32601)
        let inline = try await server.result(CallTool.name, ["name": "slow"])
        #expect(inline["content"] == [["type": "text", "text": "inline"]])
        #expect(inline["task"] == nil)
    }

    @Test("A tool with an unknown taskSupport is forbidden: inline without task, -32601 with it")
    func unknownSupport() async throws {
        let server = try await HandshakeTaskServer()
        defer { Task { await server.stop() } }
        let inline = try await server.result(CallTool.name, ["name": "sometimes"])
        #expect(inline["content"] == [["type": "text", "text": "inline"]])
        #expect(inline["task"] == nil)
        #expect(try await server.errorCode(CallTool.name, ["name": "sometimes", "task": [:]]) == -32601)
    }

    @Test("A data: URL string in a result is sent as written, inline and by tasks/result")
    func dataStrings() async throws {
        let server = try await HandshakeTaskServer()
        defer { Task { await server.stop() } }
        _ = try await server.result(CallTool.name, ["name": "dataText"])
        let id = try #require(try await server.create("dataText")["taskId"])
        _ = try await server.result(GetTaskPayload.name, ["taskId": id])
        expectDataStrings(await rawSent(server.wire, containing: "data:"), count: 2)
    }

    @Test("A tool error fails the task; tasks/result returns the tool's result")
    func toolError() async throws {
        let server = try await HandshakeTaskServer()
        defer { Task { await server.stop() } }
        let id = try #require(try await server.create("toolError")["taskId"])
        let result = try await server.result(GetTaskPayload.name, ["taskId": id])
        #expect(result["isError"] == true)
        #expect(try await server.result(GetTask.name, ["taskId": id])["status"] == "failed")
    }

    @Test("A protocol error: tasks/result returns the same JSON-RPC error")
    func protocolError() async throws {
        let server = try await HandshakeTaskServer()
        defer { Task { await server.stop() } }
        let id = try #require(try await server.create("protocolError")["taskId"])
        #expect(try await server.errorCode(GetTaskPayload.name, ["taskId": id]) == -32602)
        #expect(try await server.wait(id)["status"] == "failed")
    }

    @Test("Cancel returns the cancelled task; a terminal task cannot be cancelled")
    func cancel() async throws {
        let server = try await HandshakeTaskServer()
        defer { Task { await server.stop() } }
        let id = try #require(try await server.create("slow", ["seconds": 30])["taskId"])
        let cancelled = try await server.result(CancelTask.name, ["taskId": id])
        #expect(cancelled["status"] == "cancelled")
        #expect(cancelled["taskId"] == id)
        #expect(try await server.errorCode(CancelTask.name, ["taskId": id]) == -32602)
        #expect(try await server.errorCode(GetTaskPayload.name, ["taskId": id]) == -32603)
        #expect(try await server.errorCode(CancelTask.name, ["taskId": "nope"]) == -32602)
    }

    @Test("Input is sent on the tasks/result stream with related-task")
    func input() async throws {
        let log = CapturingLogHandler()
        let server = try await HandshakeTaskServer(logger: Logger(label: "test") { _ in log })
        defer { Task { await server.stop() } }
        let id = try #require(try await server.create("ask")["taskId"])
        #expect(try await server.wait(id, for: "input_required")["status"] == "input_required")

        let (resultID, messages) = try await server.exchange(GetTaskPayload.name, ["taskId": id])
        let elicitation = try #require(messages.first?.objectValue)
        #expect(elicitation["method"] == "elicitation/create")
        let params = try #require(elicitation["params"]?.objectValue)
        #expect(params["_meta"]?.objectValue?[MetaKey.relatedTask] == ["taskId": id])
        let requestID = try #require(elicitation["id"])

        let response: Value = [
            "jsonrpc": "2.0", "id": requestID, "result": ["action": "accept", "content": ["name": "Ada"]],
        ]
        let replies = try await server.wire.send(String(decoding: try JSONEncoder().encode(response), as: UTF8.self))
        let final = try #require(replies.first { $0.objectValue?["id"] == .int(resultID) }?.objectValue?["result"])
        #expect(final.objectValue?["content"] == [["type": "text", "text": "Ada"]])
        #expect(final.objectValue?["_meta"]?.objectValue?[MetaKey.relatedTask] == ["taskId": id])
        // The input belongs to tasks/result (SEP-2260).
        #expect(!log.messages.contains { $0.contains("SEP-2260") })
    }

    @Test("Cancelling a task withdraws the input requests tasks/result sent, and tasks/result ends")
    func cancelWhileDelivering() async throws {
        let server = try await HandshakeTaskServer()
        defer { Task { await server.stop() } }
        let id = try #require(try await server.create("ask")["taskId"])
        _ = try await server.wait(id, for: "input_required")
        let (resultID, messages) = try await server.exchange(GetTaskPayload.name, ["taskId": id])
        let requestID = try #require(messages.first?.objectValue?["id"])
        #expect(try await server.result(CancelTask.name, ["taskId": id])["status"] == "cancelled")
        let reply = try await sentMessage(server.wire) { $0.objectValue?["id"] == .int(resultID) }
        #expect(reply?.objectValue?["error"]?.objectValue?["code"] == -32603)
        let withdrawn = try await sentMessage(server.wire) {
            $0.objectValue?["method"] == "notifications/cancelled"
                && $0.objectValue?["params"]?.objectValue?["requestId"] == requestID
        }
        #expect(withdrawn != nil)
    }

    @Test("A client error answering input fails the task")
    func inputFailure() async throws {
        let server = try await HandshakeTaskServer()
        defer { Task { await server.stop() } }
        let id = try #require(try await server.create("ask")["taskId"])
        _ = try await server.wait(id, for: "input_required")
        let (resultID, messages) = try await server.exchange(GetTaskPayload.name, ["taskId": id])
        let requestID = try #require(messages.first?.objectValue?["id"])
        let failure: Value = ["jsonrpc": "2.0", "id": requestID, "error": ["code": -32600, "message": "no"]]
        let replies = try await server.wire.send(String(decoding: try JSONEncoder().encode(failure), as: UTF8.self))
        let reply = try #require(replies.first { $0.objectValue?["id"] == .int(resultID) })
        #expect(reply.objectValue?["error"]?.objectValue?["code"] == -32603)
        #expect(try await server.result(GetTask.name, ["taskId": id])["status"] == "failed")
    }

    @Test("tasks/list needs a principal, pages by cursor and shows only the caller's tasks")
    func list() async throws {
        let plain = try await HandshakeTaskServer()
        defer { Task { await plain.stop() } }
        #expect(try await plain.errorCode(ListTasks.name) == -32601)

        let server = try await HandshakeTaskServer(
            manager: TaskManager(principal: PrincipalResolver { context in context.clientInfo?.name }))
        defer { Task { await server.stop() } }
        let first = try #require(try await server.create("slow")["taskId"])
        let second = try #require(try await server.create("slow")["taskId"])
        let listed = try await server.result(ListTasks.name)
        #expect(listed["tasks"]?.arrayValue?.compactMap { $0.objectValue?["taskId"] } == [first, second])
        #expect(listed["nextCursor"] == nil)
        #expect(try await server.errorCode(ListTasks.name, ["cursor": "bogus"]) == -32602)
    }

    @Test("A tasks/list cursor names only the task with the same code points")
    func listCursorMatchesExactly() async throws {
        let manager = TaskManager(principal: PrincipalResolver { context in context.clientInfo?.name })
        try await manager.store.insert(
            TaskRecord(
                id: "task-K", protocolVersion: Version.v2025_11_25, method: CallTool.name,
                createdAt: Date(), owner: "c", timeToLive: nil, pollInterval: .milliseconds(10)))
        let server = try await HandshakeTaskServer(manager: manager)
        defer { Task { await server.stop() } }
        let listed = try await server.result(ListTasks.name, ["cursor": "task-K"])
        #expect(listed["tasks"]?.arrayValue?.compactMap { $0.objectValue?["taskId"] } == ["task-K"])
        // U+212A KELVIN SIGN: equal to "K" as a Swift string, another id.
        #expect(try await server.errorCode(ListTasks.name, ["cursor": "task-\u{212A}"]) == -32602)
    }

    @Test("tasks/update does not exist at 2025-11-25; a v1 task is not visible at 2026-07-28")
    func generations() async throws {
        let server = try await HandshakeTaskServer()
        defer { Task { await server.stop() } }
        #expect(try await server.errorCode(UpdateTask.name, ["taskId": "x", "inputResponses": [:]]) == -32601)
        let id = try #require(try await server.create("slow", ["seconds": 30])["taskId"])
        let stateless = try await server.wire.send(
            message(id: 900, method: GetTask.name, params: ["taskId": id], capabilities: tasksCapabilities))
        #expect(stateless.first?.objectValue?["error"]?.objectValue?["code"] == -32602)
    }

    @Test("Run inline on a handshake connection, work asks for input with server requests")
    func inlineBridge() async throws {
        let server = try await HandshakeTaskServer()
        defer { Task { await server.stop() } }
        let (callID, messages) = try await server.exchange(CallTool.name, ["name": "ask"])
        let elicitation = try #require(messages.first?.objectValue)
        #expect(elicitation["method"] == "elicitation/create")
        #expect(elicitation["params"]?.objectValue?["_meta"]?.objectValue?[MetaKey.relatedTask] == nil)
        let response: Value = [
            "jsonrpc": "2.0", "id": try #require(elicitation["id"]),
            "result": ["action": "accept", "content": ["name": "Inline"]],
        ]
        let replies = try await server.wire.send(String(decoding: try JSONEncoder().encode(response), as: UTF8.self))
        let result = replies.first { $0.objectValue?["id"] == .int(callID) }?.objectValue?["result"]
        #expect(result?.objectValue?["content"] == [["type": "text", "text": "Inline"]])
    }

    @Test("Before 2025-11-25 a task hint is ignored and the work runs inline")
    func olderRevision() async throws {
        let server = try await HandshakeTaskServer(version: Version.v2025_06_18)
        defer { Task { await server.stop() } }
        let result = try await server.result(CallTool.name, ["name": "must", "task": [:]])
        #expect(result["content"] == [["type": "text", "text": "inline"]])
        #expect(try await server.errorCode(GetTask.name, ["taskId": "x"]) == -32601)
    }
}

// MARK: - Client at 2025-11-25

private func connectHandshakeClient(
    manager: TaskManager = TaskManager(configuration: .init(pollInterval: .milliseconds(10))),
    tasks: Client.Configuration.TaskOptions? = .init(minimumPollInterval: .milliseconds(5)),
    elicit: (@Sendable (String) async throws -> CreateElicitation.Result)? = nil
) async throws -> (Client, Server) {
    let server = await makeTaskServer(manager: manager)
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)
    let client = Client(
        info: .init(name: "c", version: "1"),
        capabilities: .init(elicitation: elicit == nil ? nil : .init()),
        configuration: .init(protocolMode: .handshake, tasks: tasks))
    if let elicit {
        await client.setElicitationHandler { params, _ in
            guard case .form(let form) = params else { return .init(action: .decline) }
            return try await elicit(form.message)
        }
    }
    try await client.connect(transport: clientTransport)
    _ = try await client.listTools()
    return (client, server)
}

@Suite("Client tasks at 2025-11-25")
struct HandshakeClientTaskTests {
    @Test("A required tool is called as a task; an optional one inline, by default")
    func whenRequired() async throws {
        let (client, server) = try await connectHandshakeClient()
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(await client.connectionInfo?.capabilities.tasks?.requests?.tools?.call != nil)
        #expect(text(try await client.callTool(name: "must")) == "task")
        #expect(text(try await client.callTool(name: "slow")) == "inline")
    }

    @Test("whenSupported calls optional tools as tasks; never calls none")
    func policies() async throws {
        let (client, server) = try await connectHandshakeClient(
            tasks: .init(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported))
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(text(try await client.callTool(name: "slow")) == "task")
        #expect(text(try await client.callTool(name: "sync")) == "sync")

        let (never, other) = try await connectHandshakeClient(tasks: .init(augmentation: .never))
        defer { Task { await never.disconnect(); await other.stop() } }
        await #expect(throws: MCPError.methodNotFound("The tool runs only as a task")) {
            try await never.callTool(name: "must")
        }
    }

    @Test("Input arrives through tasks/result and the client's handlers")
    func input() async throws {
        let (client, server) = try await connectHandshakeClient(
            tasks: .init(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported)
        ) { _ in .init(action: .accept, content: ["name": "Ada"]) }
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(text(try await client.callTool(name: "ask")) == "Ada")
    }

    @Test("Outcomes: a failed task's tool error is returned, a protocol error thrown")
    func outcomes() async throws {
        let (client, server) = try await connectHandshakeClient(
            tasks: .init(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported))
        defer { Task { await client.disconnect(); await server.stop() } }
        let toolError = try await client.callTool(name: "toolError")
        #expect(toolError.isError == true)
        await #expect(throws: MCPError.self) { try await client.callTool(name: "protocolError") }
    }

    @Test("Low level: create, read, cancel, list")
    func lowLevel() async throws {
        let manager = TaskManager(
            configuration: .init(pollInterval: .milliseconds(10)), principal: PrincipalResolver { _ in "me" })
        let (client, server) = try await connectHandshakeClient(
            manager: manager, tasks: .init(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported))
        defer { Task { await client.disconnect(); await server.stop() } }
        let created = try await client.startToolCall(name: "slow", arguments: ["seconds": 30]).value
        let task = try #require(created.task)
        #expect(task.generation == .v1)
        #expect(try await client.getTask(id: task.taskID).status == .working)
        #expect(try await client.listTasks().tasks.map(\.taskID) == [task.taskID])
        let cancelled = try await client.cancelTask(id: task.taskID)
        #expect(cancelled.task?.status == .cancelled)
        await #expect(throws: TaskCancelledError.self) { try await client.taskHandle(for: task).result() }
    }

    @Test("A task cancelled while tasks/result waits throws TaskCancelledError")
    func cancelledDuringResult() async throws {
        let manager = TaskManager(configuration: .init(pollInterval: .milliseconds(10)))
        let (client, server) = try await connectHandshakeClient(
            manager: manager, tasks: .init(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported)
        ) { _ in
            try await Task.sleep(for: .seconds(30))
            return .init(action: .decline)
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        let created = try await client.startToolCall(name: "ask").value
        let task = try #require(created.task)
        let drive = Task { try await client.taskHandle(for: task).result() }
        var status = try await client.getTask(id: task.taskID).status
        let deadline = ContinuousClock.now + .seconds(30)
        while status != .inputRequired, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            status = try await client.getTask(id: task.taskID).status
        }
        try await Task.sleep(for: .milliseconds(50))
        let start = ContinuousClock.now
        try await manager.cancel(id: task.taskID)
        await #expect(throws: TaskCancelledError.self) { try await drive.value }
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test(
        "A client asks for a task lifetime in whole milliseconds",
        arguments: [
            (Duration.seconds(Int64.max), String(Int.max)), (.microseconds(1500), "1"), (.seconds(-1), "0"),
        ])
    func requestedLifetime(requested: Duration, ttl: String) async throws {
        let server = await makeTaskServer(manager: TaskManager())
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let transport = FlakyTransport(clientTransport)
        let client = Client(
            info: .init(name: "c", version: "1"),
            configuration: .init(protocolMode: .handshake, tasks: .init(requestedTimeToLive: requested)))
        try await client.connect(transport: transport)
        defer { Task { await client.disconnect(); await server.stop() } }
        _ = try await client.listTools()

        #expect(try await client.startToolCall(name: "must").value.task != nil)
        let call = try #require(
            await transport.sent.last {
                (try? JSONDecoder().decode(Value.self, from: Data($0.utf8)))?.objectValue?["method"] == "tools/call"
            })
        #expect(call.contains(#""task":{"ttl":\#(ttl)}"#))
    }

    @Test("A tool the client has not listed is called without a task")
    func unlisted() async throws {
        let server = await makeTaskServer(manager: TaskManager())
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(
            info: .init(name: "c", version: "1"), configuration: .init(protocolMode: .handshake, tasks: .init()))
        try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect(); await server.stop() } }
        await #expect(throws: MCPError.self) { try await client.callTool(name: "must") }
    }

    @Test("Task support listed on one connection does not apply on the next")
    func supportForgottenOnReconnect() async throws {
        let (client, first) = try await connectHandshakeClient(
            tasks: .init(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported))
        defer { Task { await client.disconnect(); await first.stop() } }
        #expect(text(try await client.callTool(name: "slow")) == "task")
        #expect(text(try await client.callTool(name: "sometimes")) == "inline")

        // The next server lists `slow` without execution: a call with `task` gets -32601.
        let next = Server(info: .init(name: "next", version: "1"), capabilities: .init(tools: .init()))
        await next.serveTasks(with: TaskManager())
        await next.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [Tool(name: "slow", description: nil, inputSchema: [:])])
        }
        await next.setHandler(for: CallTool.self) { _, context in
            try await context.runAsTask { task in .init(content: [.text(task.isTask ? "task" : "inline")]) }
        }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await next.start(transport: serverTransport)
        defer { Task { await next.stop() } }
        await client.disconnect()
        try await client.connect(transport: clientTransport)
        #expect(await client.connectionInfo?.capabilities.tasks?.requests?.tools?.call != nil)
        #expect(text(try await client.callTool(name: "slow")) == "inline")
    }
}

// MARK: - Every revision

@Suite("Tasks at every revision")
struct TaskRevisionMatrixTests {
    @Test(
        "A task tool runs inline before 2025-11-25 and as a task from it on",
        arguments: [Version.v2024_11_05, Version.v2025_03_26, Version.v2025_06_18, Version.v2025_11_25, Version.v2026_07_28])
    func revision(version: String) async throws {
        let server = await makeTaskServer(
            manager: TaskManager(configuration: .init(pollInterval: .milliseconds(10))), versions: [version])
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let stateless = Version.stateless.contains(version)
        let client = Client(
            info: .init(name: "c", version: "1"),
            configuration: .init(
                protocolMode: stateless ? .stateless(version: version) : .handshake,
                tasks: .init(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported)))
        try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(await client.connectionInfo?.protocolVersion == version)
        let tools = try await client.listTools().tools
        let profile = Version.profile(for: version)
        let expected = profile.taskGeneration == nil ? "inline" : "task"
        #expect(text(try await client.callTool(name: "slow")) == expected)
        #expect(text(try await client.callTool(name: "must")) == expected)
        #expect(tools.contains { $0.execution != nil } == (profile.taskGeneration == .v1))
        let declared = await client.connectionInfo?.capabilities
        #expect((declared?.tasks != nil) == (profile.taskGeneration == .v1))
        #expect((declared?.extensions?[ExtensionID.tasks] != nil) == (profile.taskGeneration == .v2))
    }
}

// MARK: - Notifications

/// Waits until the server sent a message that satisfies `match`.
private func sentMessage(
    _ wire: WireExchange, timeout: Duration = .seconds(30), where match: (Value) -> Bool
) async throws -> Value? {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        for data in await wire.transport.sentData {
            if let value = try? JSONDecoder().decode(Value.self, from: data), match(value) { return value }
        }
        try await Task.sleep(for: .milliseconds(5))
    }
    return nil
}

/// The raw JSON of the messages the server sent that contain `text`. A
/// decoded `Value` cannot tell a `data:` URL string from its base64 form.
private func rawSent(_ wire: WireExchange, containing text: String) async -> [String] {
    await wire.transport.sentData.map { String(decoding: $0, as: UTF8.self) }.filter { $0.contains(text) }
}

/// Records an issue unless there are `count` messages and each carries the
/// strings of ``TaskServer/dataResult`` as written.
private func expectDataStrings(
    _ messages: [String], count: Int, sourceLocation: SourceLocation = #_sourceLocation
) {
    #expect(messages.count == count, "\(messages)", sourceLocation: sourceLocation)
    for message in messages {
        #expect(message.contains(#""text":"data:,hello""#), "\(message)", sourceLocation: sourceLocation)
        #expect(message.contains(#""s":"data:,hello""#), "\(message)", sourceLocation: sourceLocation)
        #expect(!message.contains("base64"), "\(message)", sourceLocation: sourceLocation)
    }
}

@Suite("Task notifications")
struct TaskNotificationTests {
    @Test("2025-11-25: the server sends notifications/tasks/status on status changes, without related-task")
    func statusNotifications() async throws {
        let server = try await HandshakeTaskServer(
            manager: TaskManager(configuration: .init(pollInterval: .milliseconds(10))))
        defer { Task { await server.stop() } }
        let id = try #require(try await server.create("slow")["taskId"])
        let note = try await sentMessage(server.wire) {
            $0.objectValue?["method"] == "notifications/tasks/status"
                && $0.objectValue?["params"]?.objectValue?["status"] == "completed"
        }
        let params = try #require(note?.objectValue?["params"]?.objectValue)
        #expect(params["taskId"] == id)
        #expect(params["ttl"] != nil)
        #expect(params["_meta"]?.objectValue?[MetaKey.relatedTask] == nil)
    }

    @Test("2025-11-25: a task that expired before it finished is no longer tracked for notifications")
    func expiredTaskForgotten() async throws {
        let server = try await HandshakeTaskServer(
            manager: TaskManager(configuration: .init(pollInterval: .milliseconds(10))))
        defer { Task { await server.stop() } }
        let created = Date()
        _ = try await server.create("slow", ["seconds": 2], ttl: 50)
        #expect(await server.wire.server.trackedTaskCount() == 1)
        // The first task expires while it still works, so it sends no last change.
        while Date().timeIntervalSince(created) < 0.25 {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try await server.create("slow", ["seconds": 2])
        #expect(await server.wire.server.trackedTaskCount() == 1)
    }

    @Test("2025-11-25: status notifications can be turned off")
    func statusNotificationsOff() async throws {
        let server = try await HandshakeTaskServer()
        defer { Task { await server.stop() } }
        let id = try #require(try await server.create("slow")["taskId"])
        #expect(try await server.wait(id)["status"] == "completed")
        let note = try await sentMessage(server.wire, timeout: .milliseconds(100)) {
            $0.objectValue?["method"] == "notifications/tasks/status"
        }
        #expect(note == nil)
    }

    @Test("2025-11-25: progress uses the call's token for the task's lifetime")
    func progress() async throws {
        let server = try await HandshakeTaskServer()
        defer { Task { await server.stop() } }
        let result = try await server.result(
            CallTool.name, ["name": "progress", "task": [:], "_meta": ["progressToken": "p1"]])
        #expect(result["task"] != nil)
        let note = try await sentMessage(server.wire) { $0.objectValue?["method"] == "notifications/progress" }
        #expect(note?.objectValue?["params"]?.objectValue?["progressToken"] == "p1")
        #expect(note?.objectValue?["params"]?.objectValue?["message"] == "half")
    }

    @Test("2026-07-28: a task reports no progress")
    func noProgressAtV2() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let created = try await server.result(CallTool.name, ["name": "progress", "_meta": ["progressToken": "p2"]])
        let id = try #require(created["taskId"]?.stringValue)
        #expect(try await server.wait(id)["status"] == "completed")
        let note = try await sentMessage(server.wire, timeout: .milliseconds(100)) {
            $0.objectValue?["method"] == "notifications/progress"
        }
        #expect(note == nil)
    }

    @Test("2026-07-28: listen streams name tasks; the acknowledgement keeps the caller's")
    func listenTaskIDs() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        let id = try #require(try await server.call("slow", ["seconds": 30])["taskId"])
        let listen = try await server.wire.send(
            message(
                id: 500, method: OpenSubscriptionStream.name,
                params: ["notifications": ["taskIds": [id, "nope", id]]], capabilities: tasksCapabilities))
        let ack = try #require(listen.first?.objectValue)
        #expect(ack["method"] == "notifications/subscriptions/acknowledged")
        #expect(ack["params"]?.objectValue?["notifications"]?.objectValue?["taskIds"] == [id])

        _ = try await server.result(CancelTask.name, ["taskId": id])
        let note = try await sentMessage(server.wire) {
            $0.objectValue?["method"] == "notifications/tasks"
                && $0.objectValue?["params"]?.objectValue?["status"] == "cancelled"
        }
        let params = try #require(note?.objectValue?["params"]?.objectValue)
        #expect(params["taskId"] == id)
        #expect(params["ttlMs"] != nil)
        #expect(params["_meta"]?.objectValue?[MetaKey.subscriptionID] == 500)
    }

    @Test("2026-07-28: complete(id:with:) and the task notification keep data: URL strings as written")
    func listenDataStrings() async throws {
        let manager = TaskManager()
        let server = try await TaskServer(manager: manager)
        defer { Task { await server.stop() } }
        let id = try #require(try await server.call("slow", ["seconds": 30])["taskId"]?.stringValue)
        _ = try await server.wire.send(
            message(
                id: 500, method: OpenSubscriptionStream.name,
                params: ["notifications": ["taskIds": [.string(id)]]], capabilities: tasksCapabilities))
        try await manager.complete(id: id, with: TaskServer.dataResult)
        let note = try await sentMessage(server.wire) {
            $0.objectValue?["method"] == "notifications/tasks"
                && $0.objectValue?["params"]?.objectValue?["status"] == "completed"
        }
        #expect(note != nil)
        _ = try await server.get(id)
        // The notification and tasks/get.
        expectDataStrings(await rawSent(server.wire, containing: "data:"), count: 2)
    }

    @Test("2026-07-28: naming tasks on a listen stream needs the extension")
    func listenNeedsExtension() async throws {
        let server = try await TaskServer()
        defer { Task { await server.stop() } }
        #expect(
            try await server.errorCode(
                OpenSubscriptionStream.name, ["notifications": ["taskIds": ["x"]]], capabilities: [:]) == -32021)
    }

    @Test("A status notification wakes the client before the poll interval")
    func clientWakesEarly() async throws {
        let manager = TaskManager(configuration: .init(pollInterval: .seconds(10)))
        let (client, server) = try await connectHandshakeClient(
            manager: manager, tasks: .init(augmentation: .whenSupported))
        defer { Task { await client.disconnect(); await server.stop() } }
        let start = ContinuousClock.now
        #expect(text(try await client.callTool(name: "slow")) == "task")
        #expect(ContinuousClock.now - start < .seconds(5))
    }
}

// MARK: - Late answers

@Suite("Late task answers")
struct LateTaskAnswerTests {
    @Test(
        "A tools/call cancelled before its answer arrives: a task in the late answer is cancelled",
        arguments: LatePeer.revisions)
    func clientCancelsOrphan(revision: String) async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await serverTransport.connect()
        let answers = LatePeer(revision: revision)
        let seen = Answers()
        // A hand-driven peer: holds the tools/call until the client cancels
        // it, then answers it with a task.
        let peer = Task {
            var call: Value?
            for try await data in await serverTransport.receive() {
                let message = try JSONDecoder().decode(Value.self, from: data)
                let object = message.objectValue ?? [:]
                let method = object["method"]?.stringValue ?? ""
                let params = object["params"]?.objectValue ?? [:]
                await seen.record(method)
                var reply: Value?
                switch method {
                case CallTool.name:
                    call = message
                    if params["task"] != nil { await seen.record("augmented") }
                case CancelledNotification.name:
                    reply = [
                        "jsonrpc": "2.0", "id": call?.objectValue?["id"] ?? .null, "result": answers.created("orphan"),
                    ]
                default:
                    if method == CancelTask.name { await seen.record("cancel \(params["taskId"]?.stringValue ?? "?")") }
                    if let result = answers.result(method, params: params) {
                        reply = ["jsonrpc": "2.0", "id": object["id"] ?? .null, "result": result]
                    }
                }
                if let reply { try await serverTransport.send(JSONEncoder().encode(reply)) }
            }
        }
        defer { peer.cancel() }
        let client = Client(info: .init(name: "c", version: "1"), configuration: answers.configuration)
        try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }
        _ = try await client.listTools()

        let call = Task { try await client.callTool(name: "anything") }
        var deadline = ContinuousClock.now + .seconds(10)
        while await !seen.messages.contains(CallTool.name), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        call.cancel()
        _ = await call.result
        deadline = ContinuousClock.now + .seconds(10)
        while await !seen.messages.contains("cancel orphan"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await seen.messages.contains("cancel orphan"))
        #expect(await seen.messages.contains("augmented") == answers.nests)
    }

    @Test(
        "A tools/call cancelled while its task answer is on the way: the task is cancelled",
        .timeLimit(.minutes(2)), arguments: LatePeer.revisions)
    func cancelRacesAnswer(revision: String) async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await serverTransport.connect()
        let answers = LatePeer(revision: revision)
        let race = CallRace()
        // A hand-driven peer: answers each tools/call with a new task and, at
        // once, cancels the caller, so the answer and the cancellation race.
        let peer = Task {
            var count = 0
            for try await data in await serverTransport.receive() {
                let object = try JSONDecoder().decode(Value.self, from: data).objectValue ?? [:]
                let method = object["method"]?.stringValue
                let params = object["params"]?.objectValue ?? [:]
                var result: Value?
                switch method {
                case CallTool.name:
                    count += 1
                    await race.created("t\(count)", augmented: params["task"] != nil)
                    result = answers.created(.string("t\(count)"))
                case CancelTask.name:
                    await race.cancelled(params["taskId"]?.stringValue ?? "?")
                    result = answers.result(method, params: params)
                default:
                    result = answers.result(method, params: params)
                }
                if let result {
                    let reply: Value = ["jsonrpc": "2.0", "id": object["id"] ?? .null, "result": result]
                    try await serverTransport.send(JSONEncoder().encode(reply))
                }
                if method == CallTool.name { await race.cancelCaller() }
            }
        }
        defer { peer.cancel() }
        let client = Client(info: .init(name: "c", version: "1"), configuration: answers.configuration)
        try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }
        _ = try await client.listTools()

        for _ in 0..<CallRace.calls {
            let call = Task { try await client.callTool(name: "anything") }
            await race.setCaller(call)
            _ = await call.result
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while await !race.isSettled, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Every call reached the peer and created a task, which was cancelled.
        #expect(await race.isSettled)
        let orphans = await race.orphans
        #expect(orphans.isEmpty, "tasks never cancelled: \(orphans)")
        #expect(await race.augmentedCalls == (answers.nests ? CallRace.calls : 0))
    }
}

/// The answers of a hand-driven peer that serves tasks and one tool,
/// `anything`, that runs only as a task. At 2025-11-25 the client connects
/// with `initialize`, asks for the task in `tools/call`, and the created task
/// is nested in `task`; at 2026-07-28 it discovers the server and the result
/// is the task.
private struct LatePeer {
    static let revisions = [Version.v2025_11_25, Version.v2026_07_28]
    let revision: String

    /// Whether a created task is nested in `task` (2025-11-25).
    var nests: Bool { Version.profile(for: revision).usesTaskAugmentation }

    var configuration: Client.Configuration {
        .init(protocolMode: nests ? .handshake : .stateless(version: revision), tasks: .init())
    }

    /// The answer to a `tools/call` that creates task `id`.
    func created(_ id: Value) -> Value {
        nests ? ["task": task(id)] : task(id, ["resultType": "task"])
    }

    /// The result of another request, or `nil` for a message it leaves unanswered.
    func result(_ method: String?, params: [String: Value]) -> Value? {
        let taskID = params["taskId"] ?? .null
        let complete: [String: Value] = nests ? [:] : ["resultType": "complete"]
        switch method {
        case Initialize.name:
            return [
                "protocolVersion": .string(revision),
                "capabilities": ["tools": [:], "tasks": ["cancel": [:], "requests": ["tools": ["call": [:]]]]],
                "serverInfo": ["name": "peer", "version": "1"],
            ]
        case DiscoverServer.name:
            return [
                "resultType": "complete", "supportedVersions": .array([.string(revision)]),
                "capabilities": ["tools": [:], "extensions": [ExtensionID.tasks: [:]]],
                "_meta": [MetaKey.serverInfo: ["name": "peer", "version": "1"]],
            ]
        case ListTools.name:
            let tool: Value = [
                "name": "anything", "inputSchema": ["type": "object"], "execution": ["taskSupport": "required"],
            ]
            return .object(complete.merging(["tools": [tool]]) { $1 })
        case GetTask.name:
            return task(taskID, complete)
        case CancelTask.name:
            // 2025-11-25 answers with the task, 2026-07-28 with an empty result.
            return nests ? task(taskID, ["status": "cancelled"]) : .object(complete)
        default:
            return nil
        }
    }

    /// A working task, in the field names of the revision, with `extra` fields.
    private func task(_ id: Value, _ extra: [String: Value] = [:]) -> Value {
        var task: [String: Value] = [
            "taskId": id, "status": "working",
            "createdAt": "2026-01-01T00:00:00Z", "lastUpdatedAt": "2026-01-01T00:00:00Z",
        ]
        task[nests ? "ttl" : "ttlMs"] = 60000
        task[nests ? "pollInterval" : "pollIntervalMs"] = 1000
        return .object(task.merging(extra) { $1 })
    }
}

/// The tasks a racing peer created, and the ones the client cancelled. The
/// window (the caller cancelled, its `cancelRequest` not run yet, the answer
/// handled) is narrow, so the test makes many calls.
private actor CallRace {
    static let calls = 500
    private var caller: Task<CallTool.Result, Error>?
    private var cancelPending = false
    private var createdTasks: Set<String> = []
    private var cancelledTasks: Set<String> = []

    /// The peer may see the call before the test hands over its task.
    func setCaller(_ task: Task<CallTool.Result, Error>) {
        if cancelPending {
            cancelPending = false
            task.cancel()
        } else {
            caller = task
        }
    }
    func cancelCaller() {
        if let caller {
            caller.cancel()
            self.caller = nil
        } else {
            cancelPending = true
        }
    }
    func created(_ id: String, augmented: Bool) {
        createdTasks.insert(id)
        if augmented { augmentedCalls += 1 }
    }
    func cancelled(_ id: String) { cancelledTasks.insert(id) }
    /// The calls that asked for a task (`task` in `tools/call`, 2025-11-25).
    private(set) var augmentedCalls = 0
    var isSettled: Bool { createdTasks.count == Self.calls && cancelledTasks.isSuperset(of: createdTasks) }
    var orphans: [String] { createdTasks.subtracting(cancelledTasks).sorted() }
}

// MARK: - Lifecycle edges

/// A store that counts its reads of one task and `listPage` calls.
private actor CountingTaskStore: TaskStore {
    private let base = InMemoryTaskStore()
    private(set) var reads = 0
    private(set) var listPageCalls = 0

    func insert(_ record: TaskRecord) async throws { await base.insert(record) }
    func record(id: String) async throws -> TaskRecord? {
        reads += 1
        return await base.record(id: id)
    }
    func update(_ record: TaskRecord) async throws { await base.update(record) }
    func remove(id: String) async throws { await base.remove(id: id) }
    func records(owner: String?) async throws -> [TaskRecord] { await base.records(owner: owner) }
    func records(owner: String?, startingAt cursor: String?, limit: Int) async throws -> [TaskRecord] {
        listPageCalls += 1
        return try await base.records(owner: owner, startingAt: cursor, limit: limit)
    }
    func removeExpired(asOf date: Date) async throws -> [String] { await base.removeExpired(asOf: date) }
}

/// A minimal custom store implementing only the non-defaulted `TaskStore` requirements,
/// exercising the protocol's default `records(owner:startingAt:limit:)` and
/// `update(_:ifUnchangedFrom:)` implementations.
private actor MinimalTaskStore: TaskStore {
    private var tasks: [ExactString: TaskRecord] = [:]

    func insert(_ record: TaskRecord) { tasks[ExactString(record.id)] = record }
    func record(id: String) -> TaskRecord? { tasks[ExactString(id)] }
    func update(_ record: TaskRecord) {
        let key = ExactString(record.id)
        guard tasks[key] != nil else { return }
        tasks[key] = record
    }
    func remove(id: String) { tasks[ExactString(id)] = nil }
    func records(owner: String?) -> [TaskRecord] {
        let exactOwner = owner.map(ExactString.init)
        return tasks.values.filter { $0.owner.map(ExactString.init) == exactOwner }.sorted {
            ($0.createdAt, $0.id) < ($1.createdAt, $1.id)
        }
    }
    func removeExpired(asOf date: Date) -> [String] {
        let expired = tasks.values.filter { $0.isExpired(at: date) }.map(\.id)
        for id in expired { tasks[ExactString(id)] = nil }
        return expired
    }
}

/// Wraps `InMemoryTaskStore` so tests can inject concurrent writes immediately before
/// compare-and-swap updates and observe conflict handling deterministically.
private actor HookedTaskStore: TaskStore {
    private let base = InMemoryTaskStore()
    private var beforeCASQueue: [@Sendable (TaskRecord, TaskRecord) async throws -> Void] = []
    private var afterCASQueue: [@Sendable (TaskRecord, TaskRecord, Bool) async throws -> Void] = []
    private var alwaysConflict = false
    private var remainingConflicts = 0
    private var casError: (any Error)?
    private(set) var casConflicts = 0

    func onNextCAS(_ hook: @escaping @Sendable (TaskRecord, TaskRecord) async throws -> Void) {
        beforeCASQueue.append(hook)
    }

    func afterNextCAS(_ hook: @escaping @Sendable (TaskRecord, TaskRecord, Bool) async throws -> Void) {
        afterCASQueue.append(hook)
    }

    func setAlwaysConflict(_ enabled: Bool) {
        alwaysConflict = enabled
    }

    func setConflictCount(_ count: Int) {
        remainingConflicts = count
    }

    func setCASError(_ error: (any Error)?) {
        casError = error
    }

    func insert(_ record: TaskRecord) async throws { await base.insert(record) }
    func record(id: String) async throws -> TaskRecord? { await base.record(id: id) }
    func update(_ record: TaskRecord) async throws { await base.update(record) }
    func update(_ record: TaskRecord, ifUnchangedFrom expected: TaskRecord) async throws -> Bool {
        if !beforeCASQueue.isEmpty {
            let hook = beforeCASQueue.removeFirst()
            try await hook(record, expected)
        }
        if let casError {
            throw casError
        }
        if alwaysConflict || remainingConflicts > 0 {
            if remainingConflicts > 0 { remainingConflicts -= 1 }
            casConflicts += 1
            return false
        }
        let updated = try await base.update(record, ifUnchangedFrom: expected)
        if !updated { casConflicts += 1 }
        if !afterCASQueue.isEmpty {
            let hook = afterCASQueue.removeFirst()
            try await hook(record, expected, updated)
        }
        return updated
    }
    func remove(id: String) async throws { await base.remove(id: id) }
    func records(owner: String?) async throws -> [TaskRecord] { await base.records(owner: owner) }
    func records(owner: String?, startingAt cursor: String?, limit: Int) async throws -> [TaskRecord] {
        try await base.records(owner: owner, startingAt: cursor, limit: limit)
    }
    func removeExpired(asOf date: Date) async throws -> [String] { await base.removeExpired(asOf: date) }
}

/// Starts `server` on a mock transport and completes `initialize` at 2025-11-25.
private func startHandshake(_ server: Server) async throws -> WireExchange {
    let wire = WireExchange(server: server)
    try await wire.start()
    try await wire.send(
        handshakeMessage(
            id: 0, method: Initialize.name,
            params: [
                "protocolVersion": .string(Version.v2025_11_25), "capabilities": ["elicitation": [:]],
                "clientInfo": ["name": "c", "version": "1"],
            ]))
    try await wire.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, expecting: 0)
    return wire
}

private func encodedMessage(_ value: Value) throws -> String {
    String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
}

@Suite("Task lifecycle edges")
struct TaskLifecycleEdgeTests {
    @Test("Task support is read from the caller's own tools/list, not an earlier caller's")
    func perCallerTaskSupport() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.serveTasks()
        // Only caller b may run `special` as a task.
        await server.setHandler(for: ListTools.self) { _, context in
            let b = context.clientInfo?.name == "b"
            return .init(tools: [
                Tool(name: "special", description: nil, inputSchema: [:], execution: b ? .init(taskSupport: .optional) : nil)
            ])
        }
        await server.setHandler(for: CallTool.self) { _, context in
            try await context.runAsTask { task in .init(content: [.text(task.isTask ? "task" : "inline")]) }
        }
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }
        func call(_ id: Int, as caller: String) async throws -> [String: Value] {
            let params: [String: Value] = [
                "name": "special", "_meta": [MetaKey.clientInfo: ["name": .string(caller), "version": "1"]],
            ]
            let replies = try await wire.send(
                message(id: id, method: CallTool.name, params: params, capabilities: tasksCapabilities))
            return try #require(replies.first?.objectValue?["result"]?.objectValue)
        }
        #expect(try await call(1, as: "a")["content"] == [["type": "text", "text": "inline"]])
        #expect(try await call(2, as: "b")["resultType"] == "task")
    }

    @Test("Cancelling a tools/call cancels the tools/list pass it waits for")
    func cancelsToolListPass() async throws {
        let started = Flag()
        let cancelled = Flag()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.serveTasks()
        await server.setHandler(for: ListTools.self) { _, _ in
            await started.set()
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                await cancelled.set()
                throw error
            }
            return .init(tools: [])
        }
        await server.setHandler(for: CallTool.self) { _, _ in .init(content: []) }
        let wire = try await startHandshake(server)
        defer { Task { await wire.stop() } }

        try await wire.send(handshakeMessage(id: 7, method: CallTool.name, params: ["name": "t"]), expecting: 0)
        #expect(await eventually { await started.isSet })
        try await wire.send(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7}}"#, expecting: 0)
        #expect(await eventually { await cancelled.isSet })
        #expect(try await sentMessage(wire, timeout: .milliseconds(200)) { $0.objectValue?["id"] == 7 } == nil)
    }

    @Test("At the task limit, expired tasks are reclaimed before a call is refused")
    func limitReclaimsExpired() async throws {
        let server = try await TaskServer(manager: TaskManager(configuration: .init(maximumActiveTasks: 2)))
        defer { Task { await server.stop() } }
        for _ in 0..<2 {
            #expect(try await server.call("slow", ["seconds": 30, "ttlMs": 200])["resultType"] == "task")
        }
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await server.call("must")["resultType"] == "task")
        #expect(await eventually { await server.cancelled.isSet })
    }

    @Test("tasks/result ends when its task expires while waiting for input")
    func expiresWhileDelivering() async throws {
        let manager = TaskManager(configuration: .init(pollInterval: .milliseconds(10), sendsStatusNotifications: false))
        let server = try await HandshakeTaskServer(manager: manager)
        defer { Task { await server.stop() } }
        let id = try #require(try await server.create("ask", ttl: 60_000)["taskId"])
        _ = try await server.wait(id, for: "input_required")
        let (resultID, messages) = try await server.exchange(GetTaskPayload.name, ["taskId": id])
        #expect(messages.first?.objectValue?["method"] == "elicitation/create")
        // The task expires while tasks/result waits for the answer.
        await manager.expireNow(try #require(id.stringValue))
        let reply = try await sentMessage(server.wire) {
            $0.objectValue?["id"] == .int(resultID) && $0.objectValue?["method"] == nil
        }
        #expect(reply?.objectValue?["error"]?.objectValue?["code"] == -32602)
    }

    @Test("Change waiters are removed when they time out and when the task expires")
    func changeWaitersAreRemoved() async throws {
        let manager = TaskManager()
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)
        let record = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: nil, pollInterval: nil))
        for _ in 0..<500 {
            try await manager.waitForChange(record.id, from: record, timeout: .milliseconds(1))
        }
        #expect(await manager.changeWaiterCount(record.id) == 0)

        let short = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .milliseconds(100), pollInterval: nil))
        let waiter = Task { try await manager.waitForChange(short.id, from: short, timeout: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(200))
        _ = try await manager.record(id: short.id)
        try await waiter.value
        #expect(await manager.changeWaiterCount(short.id) == 0)
    }

    @Test("Waiting on a task with the longest lifetime a client can ask for ends at its timeout")
    func longestLifetimeWait() async throws {
        let manager = TaskManager(configuration: .init(maximumTimeToLive: nil))
        let record = try #require(
            try await manager.create(
                context: Server.HandlerContext(requestID: 1, method: CallTool.name), method: CallTool.name,
                protocolVersion: Version.v2025_11_25, requestedTTL: .milliseconds(Int.max), ttl: nil, pollInterval: nil))
        #expect(record.timeToLive == .milliseconds(Int.max))
        try await manager.waitForChange(record.id, from: record, timeout: .milliseconds(1))
        #expect(await manager.changeWaiterCount(record.id) == 0)
    }

    // Creation dates a `TaskStore` may return, from a corrupt row or another epoch unit:
    // not finite, or finite but past the range of `Duration`. They are seconds since the
    // reference date, not `Date`s: Swift Testing prints each argument, and on Linux
    // `Date.description` traps for some of these dates.
    @Test(
        "Waiting on a stored task with a creation date out of range ends instead of trapping",
        .timeLimit(.minutes(2)),
        arguments: [
            Double.infinity, -.infinity, .nan, 1e300, -1e300, 1e21,
            Date.distantFuture.timeIntervalSinceReferenceDate,
        ])
    func outOfRangeCreationDateWait(createdAt: TimeInterval) async throws {
        let store = CountingTaskStore()
        let record = TaskRecord(
            id: "foreign", protocolVersion: Version.v2025_11_25, method: CallTool.name,
            createdAt: Date(timeIntervalSinceReferenceDate: createdAt), timeToLive: .seconds(60),
            pollInterval: .milliseconds(50))
        try await store.insert(record)
        let manager = TaskManager(store: store)
        let start = ContinuousClock.now
        try await manager.waitForChange(record.id, from: record, timeout: .milliseconds(100))
        let elapsed = ContinuousClock.now - start
        // Already-expired dates (`-.infinity`, `-1e300`) finish at once without polling; `NaN`
        // and future dates keep the timeout and wait for the poll interval instead of busy-spinning.
        if createdAt.isNaN || createdAt > 0 {
            #expect(await store.reads == 1)
            #expect(elapsed >= .milliseconds(40))
        } else {
            #expect(await store.reads == 0)
        }
    }

    @Test(
        "Waiting on a foreign task with a non-positive poll interval still sleeps",
        .timeLimit(.minutes(2)),
        arguments: [Duration.zero, .milliseconds(-5)])
    func foreignNonPositivePollIntervalSleeps(pollInterval: Duration) async throws {
        let store = InMemoryTaskStore()
        let record = TaskRecord(
            id: "foreign", protocolVersion: Version.v2025_11_25, method: CallTool.name,
            createdAt: Date(), timeToLive: .seconds(60), pollInterval: pollInterval)
        await store.insert(record)
        let manager = TaskManager(store: store, configuration: .init(pollInterval: .milliseconds(60)))
        let start = ContinuousClock.now
        try await manager.waitForChange(record.id, from: record, timeout: .milliseconds(200))
        let elapsed = ContinuousClock.now - start
        #expect(elapsed >= .milliseconds(45))
    }

    @Test(
        "Waiting on a foreign task with no poll interval clamps a non-positive configured interval",
        .timeLimit(.minutes(2)))
    func foreignZeroConfiguredPollIntervalSleeps() async throws {
        let store = InMemoryTaskStore()
        let record = TaskRecord(
            id: "foreign", protocolVersion: Version.v2025_11_25, method: CallTool.name,
            createdAt: Date(), timeToLive: .seconds(60), pollInterval: nil)
        await store.insert(record)
        let manager = TaskManager(store: store, configuration: .init(pollInterval: .zero))
        let start = ContinuousClock.now
        for _ in 0..<20 {
            try await manager.waitForChange(record.id, from: record, timeout: .milliseconds(200))
        }
        let elapsed = ContinuousClock.now - start
        #expect(elapsed >= .milliseconds(15))
    }

    @Test("TaskRecord change detection treats two NaN dates as unchanged")
    func taskRecordIsUnchangedWithNaNDates() {
        let nanDate = Date(timeIntervalSinceReferenceDate: .nan)
        let base = TaskRecord(
            id: "t", protocolVersion: Version.v2025_11_25, method: CallTool.name,
            createdAt: nanDate, timeToLive: .seconds(60), pollInterval: .milliseconds(50), lastUpdatedAt: nanDate)
        #expect(base.isUnchanged(from: base))
        var statusChanged = base
        statusChanged.status = .completed
        #expect(!statusChanged.isUnchanged(from: base))
        var updatedDate = base
        updatedDate.lastUpdatedAt = Date(timeIntervalSince1970: 0)
        #expect(!updatedDate.isUnchanged(from: base))
    }

    // The clock starts before the task is created, so the task expires at least 200 ms
    // after it, and a sleep never ends early: the lower bound holds under any load.
    @Test(
        "A wait on a task that runs here ends at its expiry, before a longer timeout",
        .timeLimit(.minutes(2)))
    func waitEndsAtExpiry() async throws {
        let manager = TaskManager()
        let start = ContinuousClock.now
        let record = try #require(
            try await manager.create(
                context: Server.HandlerContext(requestID: 1, method: CallTool.name), method: CallTool.name,
                protocolVersion: Version.v2026_07_28, requestedTTL: nil, ttl: .milliseconds(200), pollInterval: nil))
        try await manager.waitForChange(record.id, from: record, timeout: .seconds(120))
        let elapsed = ContinuousClock.now - start
        #expect(elapsed >= .milliseconds(150))
        #expect(elapsed < .seconds(60))
    }

    @Test(
        "A wait on a stored task that runs elsewhere ends at its expiry, before its poll interval",
        .timeLimit(.minutes(2)))
    func foreignWaitEndsAtExpiry() async throws {
        let store = InMemoryTaskStore()
        let start = ContinuousClock.now
        let record = TaskRecord(
            id: "foreign", protocolVersion: Version.v2026_07_28, method: CallTool.name,
            createdAt: Date(), timeToLive: .milliseconds(200), pollInterval: .seconds(120))
        await store.insert(record)
        let manager = TaskManager(store: store)
        try await manager.waitForChange(record.id, from: record, timeout: .seconds(120))
        let elapsed = ContinuousClock.now - start
        #expect(elapsed >= .milliseconds(150))
        #expect(elapsed < .seconds(60))
    }

    @Test("tasks/result polls a task that runs in another process at its poll interval")
    func foreignTaskIsPolled() async throws {
        let store = CountingTaskStore()
        try await store.insert(
            TaskRecord(
                id: "foreign", protocolVersion: Version.v2025_11_25, method: CallTool.name,
                createdAt: Date(), timeToLive: nil, pollInterval: .milliseconds(100)))
        let server = try await HandshakeTaskServer(manager: TaskManager(store: store))
        defer { Task { await server.stop() } }
        try await server.wire.send(
            handshakeMessage(id: 99, method: GetTaskPayload.name, params: ["taskId": "foreign"]), expecting: 0)
        try await Task.sleep(for: .milliseconds(1500))
        // A lookup and a check of the store each interval.
        #expect(await store.reads <= 40)
    }

    @Test("tasks/update fails for an unfinished task that runs in another process")
    func foreignTaskUpdateFails() async throws {
        let store = InMemoryTaskStore()
        await store.insert(
            TaskRecord(
                id: "foreign", protocolVersion: Version.v2026_07_28, method: CallTool.name,
                createdAt: Date(), timeToLive: nil, pollInterval: .milliseconds(100), status: .inputRequired,
                inputRequests: ["k": .elicitation(message: "Name?", requestedSchema: .init())]))
        let server = try await TaskServer(manager: TaskManager(store: store))
        defer { Task { await server.stop() } }
        let code = try await server.errorCode(
            UpdateTask.name, ["taskId": "foreign", "inputResponses": ["k": ["action": "decline"]]])
        #expect(code == -32603)
    }

    @Test("Input cut off by a broken connection is sent again by the next tasks/result")
    func inputSurvivesBrokenConnection() async throws {
        let manager = TaskManager(configuration: .init(pollInterval: .milliseconds(10), sendsStatusNotifications: false))
        let first = try await HandshakeTaskServer(manager: manager)
        let id = try #require(try await first.create("ask")["taskId"])
        _ = try await first.wait(id, for: "input_required")
        await first.wire.transport.setFailSend(true)
        try await first.wire.send(
            handshakeMessage(id: 50, method: GetTaskPayload.name, params: ["taskId": id]), expecting: 0)
        try await Task.sleep(for: .milliseconds(200))
        await first.stop()
        let taskID = try #require(id.stringValue)
        #expect(try await manager.record(id: taskID)?.status == .inputRequired)

        let second = try await HandshakeTaskServer(manager: manager)
        defer { Task { await second.stop() } }
        let (resultID, messages) = try await second.exchange(GetTaskPayload.name, ["taskId": id])
        let elicitation = try #require(messages.first?.objectValue)
        #expect(elicitation["method"] == "elicitation/create")
        let response: Value = [
            "jsonrpc": "2.0", "id": try #require(elicitation["id"]),
            "result": ["action": "accept", "content": ["name": "Ada"]],
        ]
        let replies = try await second.wire.send(try encodedMessage(response))
        let final = try #require(replies.first { $0.objectValue?["id"] == .int(resultID) }?.objectValue?["result"])
        #expect(final.objectValue?["content"] == [["type": "text", "text": "Ada"]])
    }

    @Test("Input being delivered when the server stops is sent again by the next tasks/result")
    func inputSurvivesStop() async throws {
        let manager = TaskManager(configuration: .init(pollInterval: .milliseconds(10), sendsStatusNotifications: false))
        let first = try await HandshakeTaskServer(manager: manager)
        let id = try #require(try await first.create("ask")["taskId"])
        _ = try await first.wait(id, for: "input_required")
        let (_, sent) = try await first.exchange(GetTaskPayload.name, ["taskId": id])
        #expect(sent.first?.objectValue?["method"] == "elicitation/create")
        await first.stop()
        try await Task.sleep(for: .milliseconds(100))
        let taskID = try #require(id.stringValue)
        #expect(try await manager.record(id: taskID)?.status == .inputRequired)

        let second = try await HandshakeTaskServer(manager: manager)
        defer { Task { await second.stop() } }
        let (_, messages) = try await second.exchange(GetTaskPayload.name, ["taskId": id])
        #expect(messages.first?.objectValue?["method"] == "elicitation/create")
    }

    @Test("With a principal hook, a caller it returns nil for gets no tasks and sees none")
    func nilPrincipal() async throws {
        let manager = TaskManager(principal: PrincipalResolver { context in context.clientInfo?.name })
        let server = try await TaskServer(manager: manager)
        defer { Task { await server.stop() } }
        // These requests carry no clientInfo.
        #expect(try await server.errorCode(CallTool.name, ["name": "must"]) == -32603)
        #expect(try await server.call("slow")["content"] == [["type": "text", "text": "inline"]])
        try await manager.store.insert(
            TaskRecord(
                id: "ownerless", protocolVersion: Version.v2026_07_28, method: CallTool.name,
                createdAt: Date(), timeToLive: nil, pollInterval: .milliseconds(10)))
        #expect(try await server.errorCode(GetTask.name, ["taskId": "ownerless"]) == -32602)
        #expect(try await server.errorCode(CancelTask.name, ["taskId": "ownerless"]) == -32602)

        let anonymous = TaskManager(principal: PrincipalResolver { _ in nil })
        try await anonymous.store.insert(
            TaskRecord(
                id: "ownerless", protocolVersion: Version.v2025_11_25, method: CallTool.name,
                createdAt: Date(), timeToLive: nil, pollInterval: .milliseconds(10)))
        let handshake = try await HandshakeTaskServer(manager: anonymous)
        defer { Task { await handshake.stop() } }
        #expect(try await handshake.result(ListTasks.name)["tasks"] == [])
        #expect(try await handshake.errorCode(GetTask.name, ["taskId": "ownerless"]) == -32602)
    }

    @Test("An async PrincipalResolver isolates tasks across suspending lookups")
    func asyncPrincipalResolver() async throws {
        let calls = Counter()
        let manager = TaskManager(
            principal: PrincipalResolver { context in
                await Task.yield()
                await calls.increment()
                guard let name = context.clientInfo?.name else { return nil }
                return "principal:\(name)"
            })
        let server = try await TaskServer(manager: manager)
        defer { Task { await server.stop() } }

        func meta(_ name: String) -> [String: Value] {
            ["_meta": [MetaKey.clientInfo: ["name": .string(name), "version": "1"]]]
        }
        var params = meta("alice")
        params["name"] = "slow"
        let id = try #require(try await server.result(CallTool.name, params)["taskId"])
        let taskID = try #require(id.stringValue)
        #expect(try await manager.record(id: taskID)?.owner == "principal:alice")

        var get = meta("alice")
        get["taskId"] = id
        #expect(try await server.result(GetTask.name, get)["taskId"] == id)

        get = meta("bob")
        get["taskId"] = id
        #expect(try await server.errorCode(GetTask.name, get) == -32602)
        #expect(try await server.errorCode(CancelTask.name, get) == -32602)
        #expect(await calls.value >= 4)
    }

    @Test("TaskStore.records(owner:startingAt:limit:) pages across multiple pages and rejects unknown cursors")
    func taskStorePagination() async throws {
        func verify(_ store: any TaskStore) async throws {
            let base = Date()
            for index in 0..<5 {
                try await store.insert(
                    TaskRecord(
                        id: "t\(index)", protocolVersion: Version.v2025_11_25,
                        method: CallTool.name, createdAt: base.addingTimeInterval(Double(index)),
                        owner: "alice", timeToLive: .seconds(600), pollInterval: .milliseconds(10)))
            }
            try await store.insert(
                TaskRecord(
                    id: "bob-0", protocolVersion: Version.v2025_11_25,
                    method: CallTool.name, createdAt: base.addingTimeInterval(0.5),
                    owner: "bob", timeToLive: .seconds(600), pollInterval: .milliseconds(10)))

            #expect(try await store.records(owner: "alice", startingAt: nil, limit: 2).map(\.id) == ["t0", "t1"])
            #expect(try await store.records(owner: "alice", startingAt: "t2", limit: 2).map(\.id) == ["t2", "t3"])
            #expect(try await store.records(owner: "alice", startingAt: "t4", limit: 2).map(\.id) == ["t4"])
            #expect(try await store.records(owner: "alice", startingAt: "t1", limit: 0).isEmpty)

            for badCursor in ["unknown", "bob-0"] {
                await #expect {
                    _ = try await store.records(owner: "alice", startingAt: badCursor, limit: 2)
                } throws: { error in
                    (error as? MCPError)?.code == -32602
                }
            }

            // Interleave an expired task and another generation to exercise TaskManager.listPage paging.
            try await store.insert(
                TaskRecord(
                    id: "expired-1", protocolVersion: Version.v2025_11_25,
                    method: CallTool.name, createdAt: base.addingTimeInterval(-60),
                    owner: "alice", timeToLive: .milliseconds(1), pollInterval: .milliseconds(10)))
            try await store.insert(
                TaskRecord(
                    id: "v2-1", protocolVersion: Version.v2026_07_28,
                    method: CallTool.name, createdAt: base.addingTimeInterval(2.5),
                    owner: "alice", timeToLive: .seconds(600), pollInterval: .milliseconds(10)))

            let manager = TaskManager(store: store, principal: PrincipalResolver { $0.clientInfo?.name })
            let alice = Server.HandlerContext(
                requestID: 1, method: ListTasks.name, clientInfo: .init(name: "alice", version: "1"))

            let page1 = try await manager.listPage(context: alice, generation: .v1, cursor: nil, limit: 2)
            #expect(page1.tasks.map(\.id) == ["t0", "t1"])
            #expect(page1.nextCursor == "t2")

            let page2 = try await manager.listPage(context: alice, generation: .v1, cursor: page1.nextCursor, limit: 2)
            #expect(page2.tasks.map(\.id) == ["t2", "t3"])
            #expect(page2.nextCursor == "t4")

            let page3 = try await manager.listPage(context: alice, generation: .v1, cursor: page2.nextCursor, limit: 2)
            #expect(page3.tasks.map(\.id) == ["t4"])
            #expect(page3.nextCursor == nil)

            for badCursor in ["unknown", "bob-0", "expired-1", "v2-1"] {
                await #expect {
                    _ = try await manager.listPage(context: alice, generation: .v1, cursor: badCursor, limit: 2)
                } throws: { error in
                    (error as? MCPError)?.code == -32602
                }
            }
        }

        try await verify(InMemoryTaskStore())
        try await verify(MinimalTaskStore())
    }

    @Test("TaskManager.listPage throws CancellationError immediately for a pre-cancelled task")
    func listPageThrowsForPreCancelledTask() async throws {
        let store = CountingTaskStore()
        let principalCalls = Counter()
        let manager = TaskManager(
            store: store,
            configuration: .init(pollInterval: .milliseconds(10)),
            principal: PrincipalResolver { _ in
                await principalCalls.increment()
                return nil
            }
        )
        let context = Server.HandlerContext(
            requestID: 1, method: ListTasks.name, protocolVersion: Version.v2025_11_25)

        let cancelledListing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await manager.listPage(context: context, generation: .v1, cursor: nil, limit: 10)
        }
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledListing.value
        }
        #expect(await store.listPageCalls == 0)
        #expect(await principalCalls.value == 0)
    }

    @Test("TaskManager.listPage throws CancellationError when cancelled while resolving principal")
    func listPageThrowsWhenCancelledDuringPrincipalResolution() async throws {
        let store = CountingTaskStore()
        let gate = ValidationGate()
        defer { Task { await gate.open() } }

        let manager = TaskManager(
            store: store,
            configuration: .init(pollInterval: .milliseconds(10)),
            principal: PrincipalResolver { _ in
                await gate.wait()
                return nil
            }
        )
        let context = Server.HandlerContext(
            requestID: 1, method: ListTasks.name, protocolVersion: Version.v2025_11_25)

        let listing = Task {
            try await manager.listPage(context: context, generation: .v1, cursor: nil, limit: 10)
        }
        #expect(await eventually { await gate.arrivals == 1 })
        listing.cancel()
        await gate.open()

        await #expect(throws: CancellationError.self) {
            _ = try await listing.value
        }
        #expect(await store.listPageCalls == 0)
    }

    @Test("TaskManager.failInput wakes sibling input waiters before store persistence finishes", .timeLimit(.minutes(2)))
    func failInputWakesSiblingWaitersBeforePersistenceFinishes() async throws {
        let store = HookedTaskStore()
        let manager = TaskManager(store: store)
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)
        let record = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))

        let reqTask = Task {
            try await manager.requestInput(
                record.id,
                ["a1": .elicitation(message: "A1?"), "a2": .elicitation(message: "A2?")])
        }
        defer { reqTask.cancel() }

        #expect(await eventually {
            guard let stored = try? await store.record(id: record.id) else { return false }
            return stored.inputRequests["a1"] != nil && stored.inputRequests["a2"] != nil
        })

        let siblingWait = Task {
            try await manager.waitUntilFinishedOrInputWithdrawn(record.id, keys: [ExactString("a2")])
        }
        defer { siblingWait.cancel() }

        // Ensure siblingWait is parked inside TaskManager.changeWaiters before triggering failInput.
        #expect(await eventually { await manager.changeWaiterCount(record.id) == 1 })

        let persistGate = ValidationGate()
        defer { Task { await persistGate.open() } }
        await store.onNextCAS { updated, _ in
            guard updated.id == record.id, updated.inputRequests["a1"] == nil else { return }
            await persistGate.wait()
        }

        let failTask = Task {
            await manager.failInput(record.id, ["a1"], .invalidRequest("client declined"))
        }
        #expect(await eventually { await persistGate.arrivals == 1 })

        // Sibling waiter must wake immediately while persistNonTerminal is still blocked in store.
        #expect(await manager.changeWaiterCount(record.id) == 0)
        try await siblingWait.value
        #expect(await persistGate.arrivals == 1)

        await persistGate.open()
        await failTask.value
        await #expect(throws: MCPError.self) {
            _ = try await reqTask.value
        }
    }

    @Test("Shared store: cancel from another manager wins over a racing finish")
    func sharedStoreCancelWinsOverFinish() async throws {
        let store = HookedTaskStore()
        let manager1 = TaskManager(store: store)
        let manager2 = TaskManager(store: store)
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)
        let record = try #require(
            try await manager1.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))

        let (gate, release) = AsyncStream<Void>.makeStream()
        let (observed, emitObserved) = AsyncStream<TaskRecord>.makeStream()
        let observerToken = await manager1.addObserver { updated in
            if updated.id == record.id && updated.status.isTerminal {
                emitObserved.yield(updated)
            }
        }
        defer { Task { await manager1.removeObserver(observerToken) } }

        let taskContext = TaskContext(taskID: record.id, handlerContext: context, manager: manager1, bridge: nil)
        await manager1.start(record.id, { _ in
            for await _ in gate { break }
            return CallTool.Result(content: [.text("late result")])
        }, context: taskContext)

        let cancelled = try await manager2.cancel(id: record.id)
        #expect(cancelled?.status == .cancelled)

        release.yield()
        release.finish()

        var finalOnManager1: TaskRecord?
        for await terminal in observed {
            finalOnManager1 = terminal
            break
        }
        #expect(finalOnManager1?.status == .cancelled)
        #expect(finalOnManager1?.result == nil)
        #expect(await store.casConflicts == 1)

        let stored = try await store.record(id: record.id)
        #expect(stored?.status == .cancelled)
        #expect(stored?.result == nil)
        #expect(try await manager1.record(id: record.id)?.status == .cancelled)
        #expect(try await manager2.record(id: record.id)?.status == .cancelled)
    }

    @Test("Shared store: completion right before cancel CAS preserves completed status and result")
    func sharedStoreCompleteWinsOverCancel() async throws {
        let store = HookedTaskStore()
        let manager1 = TaskManager(store: store)
        let manager2 = TaskManager(store: store)
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)
        let record = try #require(
            try await manager1.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))

        let toolResult = CallTool.Result(content: [.text("done")])
        let expectedResult = try Value(encoding: toolResult)

        await store.onNextCAS { _, _ in
            try await manager1.complete(id: record.id, with: toolResult)
        }

        let cancelled = try await manager2.cancel(id: record.id)
        #expect(cancelled?.status == .completed)
        #expect(cancelled?.result == expectedResult)
        #expect(await store.casConflicts == 1)

        let stored = try await store.record(id: record.id)
        #expect(stored?.status == .completed)
        #expect(stored?.result == expectedResult)
        #expect(try await manager1.record(id: record.id)?.status == .completed)
        #expect(try await manager2.record(id: record.id)?.status == .completed)
    }

    @Test("Shared store: non-terminal statusMessage conflict retries once and preserves cancel and complete")
    func sharedStoreNonTerminalConflictRetries() async throws {
        let store = HookedTaskStore()
        let manager1 = TaskManager(store: store)
        let manager2 = TaskManager(store: store)
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)

        let toCancel = try #require(
            try await manager1.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        await store.onNextCAS { _, _ in
            await manager1.setStatusMessage(toCancel.id, "halfway done")
        }
        let cancelled = try await manager2.cancel(id: toCancel.id)
        #expect(cancelled?.status == .cancelled)
        #expect(cancelled?.statusMessage == "halfway done")
        #expect(await store.casConflicts == 1)
        let storedCancelled = try await store.record(id: toCancel.id)
        #expect(storedCancelled?.status == .cancelled)
        #expect(storedCancelled?.statusMessage == "halfway done")

        let toComplete = try #require(
            try await manager1.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let toolResult = CallTool.Result(content: [.text("finished")])
        let expectedResult = try Value(encoding: toolResult)
        await store.onNextCAS { _, expected in
            var updated = expected
            updated.statusMessage = "almost done"
            updated.lastUpdatedAt = Date()
            try await store.update(updated)
        }
        try await manager1.complete(id: toComplete.id, with: toolResult)
        #expect(await store.casConflicts == 2)
        let storedCompleted = try await store.record(id: toComplete.id)
        #expect(storedCompleted?.status == .completed)
        #expect(storedCompleted?.statusMessage == "almost done")
        #expect(storedCompleted?.result == expectedResult)
        #expect(try await manager2.record(id: toComplete.id)?.result == expectedResult)
    }

    @Test("Shared store: multiple consecutive non-terminal conflicts retry and preserve cancel and complete")
    func sharedStoreMultipleConflictsRetry() async throws {
        let store = HookedTaskStore()
        let manager1 = TaskManager(store: store)
        let manager2 = TaskManager(store: store)
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)

        let toComplete = try #require(
            try await manager1.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        for step in 1...3 {
            await store.onNextCAS { _, expected in
                var updated = expected
                updated.statusMessage = "step-\(step)"
                updated.lastUpdatedAt = Date()
                try await store.update(updated)
            }
        }
        let toolResult = CallTool.Result(content: [.text("done-after-retries")])
        let expectedResult = try Value(encoding: toolResult)
        try await manager1.complete(id: toComplete.id, with: toolResult)
        #expect(await store.casConflicts == 3)
        let stored = try await store.record(id: toComplete.id)
        #expect(stored?.status == .completed)
        #expect(stored?.statusMessage == "step-3")
        #expect(stored?.result == expectedResult)
        #expect(try await manager2.record(id: toComplete.id)?.status == .completed)
    }

    @Test("Shared store: exhausted CAS conflicts fail requestInput cleanly and do not leave zombie active tasks")
    func sharedStoreExhaustedConflictsDoNotHangOrLeak() async throws {
        let store = HookedTaskStore()
        let manager = TaskManager(store: store)
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)
        let record = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))

        await store.setAlwaysConflict(true)

        // requestInput must throw instead of hanging on slot.value() when persistence fails.
        do {
            _ = try await manager.requestInput(
                record.id,
                ["q": .elicitation(message: "Need input", requestedSchema: .init())]
            )
            Issue.record("Expected requestInput to fail on exhausted CAS conflicts")
        } catch let error as MCPError {
            #expect(error.code == .internalError)
        }

        // cancel must throw on exhausted CAS conflicts and retire local state so a retry succeeds.
        do {
            _ = try await manager.cancel(id: record.id)
            Issue.record("Expected cancel to fail on exhausted CAS conflicts")
        } catch let error as MCPError {
            #expect(error.code == .internalError)
        }
        // Store still reports the underlying record, and retrying cancel succeeds.
        await store.setAlwaysConflict(false)
        let second = try await manager.cancel(id: record.id)
        #expect(second?.status == .cancelled)
    }

    @Test("Re-entrancy: setStatusMessage resuming after expire or retire does not resurrect task or emit post-terminal change")
    func reentrancyDoesNotResurrectRetiredOrExpiredTask() async throws {
        let store = HookedTaskStore()
        let manager = TaskManager(store: store)
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)
        let record = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))

        actor Observed {
            var statuses: [(id: String, status: TaskStatus)] = []
            private var waiters: [(id: String, status: TaskStatus, continuation: CheckedContinuation<Void, Never>)] = []

            func append(id: String, status: TaskStatus) {
                statuses.append((id, status))
                var remaining: [(id: String, status: TaskStatus, continuation: CheckedContinuation<Void, Never>)] = []
                for waiter in waiters {
                    if waiter.id == id && waiter.status == status {
                        waiter.continuation.resume()
                    } else {
                        remaining.append(waiter)
                    }
                }
                waiters = remaining
            }

            func waitFor(id: String, status: TaskStatus) async {
                if statuses.contains(where: { $0.id == id && $0.status == status }) { return }
                await withCheckedContinuation { continuation in
                    waiters.append((id, status, continuation))
                }
            }

            func statuses(for id: String) -> [TaskStatus] {
                statuses.filter { $0.id == id }.map(\.status)
            }
        }
        let observed = Observed()
        let barrierTarget = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let token = await manager.addObserver { updated in
            await observed.append(id: updated.id, status: updated.status)
        }
        defer { Task { await manager.removeObserver(token) } }

        // Expire the task AFTER base.update succeeds so persist returns .updated(finalRecord)
        // while active[key] is nil, directly binding the .updated resurrection invariant.
        await store.afterNextCAS { _, _, didUpdate in
            #expect(didUpdate)
            await manager.expireNow(record.id)
        }
        await manager.setStatusMessage(record.id, "late-status")

        // Task must stay removed (not resurrected in active) and emit no post-expiry change.
        #expect(try await manager.record(id: record.id) == nil)
        #expect(try await store.record(id: record.id) == nil)
        _ = try await manager.cancel(id: barrierTarget.id)
        await observed.waitFor(id: barrierTarget.id, status: .cancelled)
        #expect(await observed.statuses(for: record.id).isEmpty)

        // Also test racing setStatusMessage against concurrent requestInput so inputRequests are never clobbered
        // and stale superseded mutations do not emit out-of-order observer notifications.
        let record2 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))

        let (enteredStatusCAS, signalEntered) = AsyncStream<Void>.makeStream()
        let (releaseStatusCAS, signalRelease) = AsyncStream<Void>.makeStream()
        await store.onNextCAS { _, _ in
            signalEntered.yield()
            signalEntered.finish()
            for await _ in releaseStatusCAS { break }
        }

        let statusTask = Task {
            await manager.setStatusMessage(record2.id, "working-hard")
        }
        for await _ in enteredStatusCAS { break }

        let inputTask = Task {
            try await manager.requestInput(
                record2.id,
                ["confirm": .elicitation(message: "Proceed?", requestedSchema: .init())]
            )
        }

        // Wait until requestInput has written inputRequests into active state before releasing setStatusMessage.
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let current = try await manager.record(id: record2.id), !current.inputRequests.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        signalRelease.yield()
        signalRelease.finish()
        await statusTask.value

        // Wait for requestInput's persisted .inputRequired notification on the same observer stream.
        await observed.waitFor(id: record2.id, status: .inputRequired)

        // active must still contain the pending input request, and submitting must resolve inputTask.
        let afterStatus = try #require(try await manager.record(id: record2.id))
        #expect(afterStatus.status == .inputRequired)
        #expect(afterStatus.inputRequests.keys.contains("confirm"))

        try await manager.submit(record2.id, ["confirm": .elicitation(.init(action: .accept, content: [:]))])
        let responses = try await inputTask.value
        #expect(responses["confirm"] != nil)

        try await manager.complete(id: record2.id, with: .init(content: [.text("ok")]))
        await observed.waitFor(id: record2.id, status: .completed)
        // Observer saw .inputRequired (from requestInput), .working (from submit), and .completed — never a duplicate stale .working from the superseded setStatusMessage.
        #expect(await observed.statuses(for: record2.id) == [.inputRequired, .working, .completed])
    }

    @Test("Shared store: store deletion (.missing) and remote terminal transition racing requestInput and submit")
    func sharedStoreMissingAndAdoptTerminalDuringInput() async throws {
        let store = HookedTaskStore()
        let manager1 = TaskManager(store: store)
        let manager2 = TaskManager(store: store)
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)

        // 1. Store deletes task before requestInput CAS -> adoptMissing throws CancellationError.
        let missingTask = try #require(
            try await manager1.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        await store.onNextCAS { _, _ in
            try await store.remove(id: missingTask.id)
        }
        do {
            _ = try await manager1.requestInput(
                missingTask.id,
                ["k": .elicitation(message: "Hi", requestedSchema: .init())]
            )
            Issue.record("Expected CancellationError when task vanished from store")
        } catch is CancellationError {
            // Expected
        }
        #expect(try await manager1.record(id: missingTask.id) == nil)

        // 2. Another manager cancels task right before requestInput CAS -> adoptTerminal throws CancellationError.
        let racedInput = try #require(
            try await manager1.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        await store.onNextCAS { _, _ in
            _ = try await manager2.cancel(id: racedInput.id)
        }
        do {
            _ = try await manager1.requestInput(
                racedInput.id,
                ["k": .elicitation(message: "Hi", requestedSchema: .init())]
            )
            Issue.record("Expected CancellationError when remote manager cancelled task")
        } catch is CancellationError {
            // Expected
        }
        #expect(try await manager1.record(id: racedInput.id)?.status == .cancelled)

        // 3. Another manager cancels task right before submit CAS -> adoptTerminal fails waiting input slot.
        let racedSubmit = try #require(
            try await manager1.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let waiter = Task {
            try await manager1.requestInput(
                racedSubmit.id,
                ["k": .elicitation(message: "Hi", requestedSchema: .init())]
            )
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let current = try await store.record(id: racedSubmit.id), !current.inputRequests.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        await store.onNextCAS { _, _ in
            _ = try await manager2.cancel(id: racedSubmit.id)
        }
        try await manager1.submit(racedSubmit.id, ["k": .elicitation(.init(action: .accept, content: [:]))])
        do {
            _ = try await waiter.value
            Issue.record("Expected CancellationError on waiter when remote manager cancelled before submit CAS")
        } catch is CancellationError {
            // Expected
        }
        #expect(try await manager1.record(id: racedSubmit.id)?.status == .cancelled)
    }

    @Test("submit .conflict keeps exchanges intact so partial and complete retries succeed")
    func submitConflictPreservesExchangesForRetry() async throws {
        let store = HookedTaskStore()
        let manager = TaskManager(store: store)
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)

        // 1. Multi-key exchange: partial submit hits .conflict; retry with updated answer must deliver the retry answer.
        let multi = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let multiTask = Task {
            try await manager.requestInput(
                multi.id,
                [
                    "a": .elicitation(message: "First", requestedSchema: .init()),
                    "b": .elicitation(message: "Second", requestedSchema: .init()),
                ])
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let current = try await store.record(id: multi.id), current.inputRequests.count == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        await store.setAlwaysConflict(true)
        do {
            try await manager.submit(multi.id, ["a": .elicitation(.init(action: .accept, content: ["v": .string("stale")]))])
            Issue.record("Expected submit to throw on .conflict")
        } catch let error as MCPError {
            #expect(error.code == .internalError)
        }
        await store.setAlwaysConflict(false)

        // Both keys must remain pending and retry with updated value for "a" must win.
        let afterPartialConflict = try #require(try await manager.record(id: multi.id))
        #expect(Set(afterPartialConflict.inputRequests.keys) == ["a", "b"])
        try await manager.submit(multi.id, ["a": .elicitation(.init(action: .accept, content: ["v": .string("fresh")]))])
        try await manager.submit(multi.id, ["b": .elicitation(.init(action: .accept, content: ["v": .string("second")]))])
        let multiResponses = try await multiTask.value
        if case .elicitation(let resA) = multiResponses["a"] {
            #expect(resA.content?["v"] == .string("fresh"))
        } else {
            Issue.record("Expected elicitation response for a")
        }
        #expect(multiResponses["b"] != nil)

        // 2. Single-key (completing) exchange: .conflict must not fail the waiting requestInput or orphan the request.
        let single = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let singleTask = Task {
            try await manager.requestInput(
                single.id,
                ["only": .elicitation(message: "Confirm", requestedSchema: .init())])
        }
        let deadline2 = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline2 {
            if let current = try await store.record(id: single.id), current.inputRequests.count == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        await store.setAlwaysConflict(true)
        do {
            try await manager.submit(single.id, ["only": .elicitation(.init(action: .decline))])
            Issue.record("Expected submit to throw on .conflict")
        } catch let error as MCPError {
            #expect(error.code == .internalError)
        }
        await store.setAlwaysConflict(false)

        let afterSingleConflict = try #require(try await manager.record(id: single.id))
        #expect(afterSingleConflict.status == .inputRequired)
        #expect(Set(afterSingleConflict.inputRequests.keys) == ["only"])
        try await manager.submit(single.id, ["only": .elicitation(.init(action: .accept, content: ["ok": .bool(true)]))])
        let singleResponses = try await singleTask.value
        if case .elicitation(let resOnly) = singleResponses["only"] {
            #expect(resOnly.action == .accept)
        } else {
            Issue.record("Expected elicitation response for only")
        }
    }

    @Test("Throwing TaskStore errors propagate from persist instead of fabricating .updated")
    func throwingStorePropagatesFromPersist() async throws {
        struct StoreBoom: Error, Sendable {}
        let store = HookedTaskStore()
        let manager = TaskManager(store: store)
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)

        // 1. complete(id:with:) throws on store error and succeeds on retry.
        let rec1 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        await store.setCASError(StoreBoom())
        await #expect(throws: StoreBoom.self) {
            try await manager.complete(id: rec1.id, with: .init(content: [.text("done")]))
        }
        #expect(try await store.record(id: rec1.id)?.status == .working)
        await store.setCASError(nil)
        try await manager.complete(id: rec1.id, with: .init(content: [.text("done")]))
        #expect(try await store.record(id: rec1.id)?.status == .completed)

        // 2. cancel(id:) throws on store error and succeeds on retry.
        let rec2 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        await store.setCASError(StoreBoom())
        await #expect(throws: StoreBoom.self) {
            _ = try await manager.cancel(id: rec2.id)
        }
        #expect(try await store.record(id: rec2.id)?.status == .working)
        await store.setCASError(nil)
        let cancelled = try await manager.cancel(id: rec2.id)
        #expect(cancelled?.status == .cancelled)

        // 3. requestInput throws on store error without hanging or leaving orphaned inputRequests.
        let rec3 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        await store.setCASError(StoreBoom())
        await #expect(throws: StoreBoom.self) {
            _ = try await manager.requestInput(
                rec3.id,
                ["q": .elicitation(message: "Need", requestedSchema: .init())])
        }
        await store.setCASError(nil)
        #expect(try await manager.record(id: rec3.id)?.inputRequests.isEmpty == true)

        // 4. submit throws on store error and keeps the exchange alive for retry.
        let inputTask = Task {
            try await manager.requestInput(
                rec3.id,
                ["q2": .elicitation(message: "Need again", requestedSchema: .init())])
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let current = try await store.record(id: rec3.id), current.inputRequests.keys.contains("q2") { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await store.setCASError(StoreBoom())
        await #expect(throws: StoreBoom.self) {
            try await manager.submit(rec3.id, ["q2": .elicitation(.init(action: .accept, content: [:]))])
        }
        await store.setCASError(nil)
        try await manager.submit(rec3.id, ["q2": .elicitation(.init(action: .accept, content: [:]))])
        let answered = try await inputTask.value
        #expect(answered["q2"] != nil)
    }

    @Test("finish preserves active work on retryable complete failures and uses CAS-only retries for terminal transitions")
    func finishConflictHandling() async throws {
        struct TransientBoom: Error, Sendable {}
        let store = HookedTaskStore()
        let manager = TaskManager(store: store)
        let remoteManager = TaskManager(store: store)
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)

        // 1. complete(id:with:) with active waitUntilFinished() work does not cancel work
        // before persist settles, so retryable .conflict and .failed never overwrite store as .cancelled.
        let manual = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (workStarted, signalWorkStarted) = AsyncStream<Void>.makeStream()
        let manualContext = TaskContext(
            taskID: manual.id, handlerContext: context, manager: manager, bridge: nil)
        await manager.start(
            manual.id,
            { taskContext in
                signalWorkStarted.yield()
                signalWorkStarted.finish()
                try await taskContext.waitUntilFinished()
            },
            context: manualContext)
        for await _ in workStarted { break }

        await store.setAlwaysConflict(true)
        do {
            try await manager.complete(id: manual.id, with: .init(content: [.text("manual-result")]))
            Issue.record("Expected complete to throw on exhausted CAS conflict")
        } catch let error as MCPError {
            #expect(error.code == .internalError)
        }
        await store.setAlwaysConflict(false)
        #expect(try await store.record(id: manual.id)?.status == .working)

        await store.setCASError(TransientBoom())
        await #expect(throws: TransientBoom.self) {
            try await manager.complete(id: manual.id, with: .init(content: [.text("manual-result")]))
        }
        await store.setCASError(nil)
        #expect(try await store.record(id: manual.id)?.status == .working)

        try await manager.complete(id: manual.id, with: .init(content: [.text("manual-result")]))
        let completedManual = try #require(try await store.record(id: manual.id))
        #expect(completedManual.status == .completed)
        #expect(completedManual.result == (try Value(encoding: CallTool.Result(content: [.text("manual-result")]))))

        // 2. Background work tolerates >8 transient CAS conflicts via CAS retries (no blind store.update).
        let bg = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        await store.setConflictCount(12)
        let taskContext = TaskContext(
            taskID: bg.id, handlerContext: context, manager: manager, bridge: nil)
        await manager.start(bg.id, { _ in .init(content: [.text("bg-result")]) }, context: taskContext)
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if try await store.record(id: bg.id)?.status == .completed { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let storedBg = try #require(try await store.record(id: bg.id))
        #expect(storedBg.status == .completed)
        #expect(storedBg.result == (try Value(encoding: CallTool.Result(content: [.text("bg-result")]))))

        // 3. A remote terminal cancellation wins over a contending local completion (no TOCTOU overwrite).
        let raced = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        await store.onNextCAS { _, _ in
            _ = try await remoteManager.cancel(id: raced.id)
        }
        let racedContext = TaskContext(
            taskID: raced.id, handlerContext: context, manager: manager, bridge: nil)
        await manager.start(raced.id, { _ in .init(content: [.text("late-result")]) }, context: racedContext)
        let deadline2 = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline2 {
            if let current = try await store.record(id: raced.id), current.status.isTerminal { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try await store.record(id: raced.id)?.status == .cancelled)
    }

    @Test("start does not spawn work for a task already marked terminal while cancel persist is in flight")
    func startSkipsTerminalTaskInCancelWindow() async throws {
        let store = HookedTaskStore()
        let manager = TaskManager(store: store)
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)
        let record = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))

        let (enteredCancelCAS, signalEntered) = AsyncStream<Void>.makeStream()
        let (releaseCancelCAS, signalRelease) = AsyncStream<Void>.makeStream()
        await store.onNextCAS { _, _ in
            signalEntered.yield()
            signalEntered.finish()
            for await _ in releaseCancelCAS { break }
        }

        let cancelTask = Task { try await manager.cancel(id: record.id) }
        for await _ in enteredCancelCAS { break }

        actor Flag {
            var ran = false
            func mark() { ran = true }
        }
        let bodyRan = Flag()
        let taskContext = TaskContext(
            taskID: record.id, handlerContext: context, manager: manager, bridge: nil)
        await manager.start(
            record.id,
            { _ in
                await bodyRan.mark()
                return .init(content: [.text("should-not-run")])
            },
            context: taskContext)

        signalRelease.yield()
        signalRelease.finish()
        let cancelled = try await cancelTask.value
        #expect(cancelled?.status == .cancelled)
        #expect(await bodyRan.ran == false)
    }

    @Test("Concurrent rollbacks, conflict reconciliation, and suppressed observer notifications stay consistent")
    func concurrentRollbackAndConflictReconciliation() async throws {
        struct Boom: Error, Sendable {}
        let store = HookedTaskStore()
        let manager = TaskManager(store: store)
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)

        // 1. T3 + T6: requestInput persists while concurrent setStatusMessage is in flight
        // (suppressing requestInput's observer notification); when setStatusMessage hits .failed,
        // its rollback must NOT clobber inputRequests and MUST flush the pending observer notification.
        let rec1 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        actor Observed {
            var statuses: [TaskStatus] = []
            func append(_ status: TaskStatus) { statuses.append(status) }
        }
        let observed = Observed()
        let observerToken = await manager.addObserver { record in
            if record.id == rec1.id { await observed.append(record.status) }
        }
        defer { Task { await manager.removeObserver(observerToken) } }

        let (enteredInputCAS, signalInputCAS) = AsyncStream<Void>.makeStream()
        let (releaseInputCAS, signalReleaseInput) = AsyncStream<Void>.makeStream()
        await store.onNextCAS { _, _ in
            signalInputCAS.yield()
            signalInputCAS.finish()
            for await _ in releaseInputCAS { break }
        }
        await store.onNextCAS { _, _ in
            throw Boom()
        }

        let inputTask = Task {
            try await manager.requestInput(
                rec1.id, ["a": .elicitation(message: "Need A", requestedSchema: .init())])
        }
        for await _ in enteredInputCAS { break }

        let statusTask = Task {
            await manager.setStatusMessage(rec1.id, "transient")
        }
        // Wait until setStatusMessage has mutated active[key] before letting requestInput finish persist.
        let statusDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < statusDeadline {
            if try await manager.record(id: rec1.id)?.statusMessage == "transient" { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        signalReleaseInput.yield()
        signalReleaseInput.finish()
        await statusTask.value

        let afterRollback = try #require(try await manager.record(id: rec1.id))
        #expect(afterRollback.status == .inputRequired)
        #expect(Set(afterRollback.inputRequests.keys) == ["a"])
        #expect(afterRollback.statusMessage == nil)

        let obsDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < obsDeadline {
            if await observed.statuses.contains(.inputRequired) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await observed.statuses.contains(.inputRequired))

        try await manager.submit(rec1.id, ["a": .elicitation(.init(action: .accept, content: [:]))])
        _ = try await inputTask.value

        // 2. T4: failInput hitting .conflict(latest) must reconcile against active exchanges
        // so dead inputRequests are not resurrected.
        let rec2 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let deadInput = Task {
            try await manager.requestInput(
                rec2.id, ["dead": .elicitation(message: "Will fail", requestedSchema: .init())])
        }
        let rec2Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < rec2Deadline {
            if let current = try await store.record(id: rec2.id), current.inputRequests.keys.contains("dead") { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await store.setAlwaysConflict(true)
        await manager.failInput(rec2.id, ["dead"], MCPError.invalidRequest("rejected"))
        await store.setAlwaysConflict(false)

        do {
            _ = try await deadInput.value
            Issue.record("Expected deadInput to fail")
        } catch let error as MCPError {
            #expect(error.code == .invalidRequest)
        }
        let afterFailConflict = try #require(try await manager.record(id: rec2.id))
        #expect(afterFailConflict.inputRequests.isEmpty)
        #expect(afterFailConflict.status == .working)

        // 3. T8: submit suspended in persist when concurrent failInput removes the exchange
        // must NOT resurrect the removed key if submit hits .conflict or .failed.
        let rec3 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let doomedInput = Task {
            try await manager.requestInput(
                rec3.id, ["gone": .elicitation(message: "Doomed", requestedSchema: .init())])
        }
        let rec3Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < rec3Deadline {
            if let current = try await store.record(id: rec3.id), current.inputRequests.keys.contains("gone") { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let (enteredSubmitCAS, signalSubmitCAS) = AsyncStream<Void>.makeStream()
        let (releaseSubmitCAS, signalReleaseSubmit) = AsyncStream<Void>.makeStream()
        await store.onNextCAS { _, _ in
            signalSubmitCAS.yield()
            signalSubmitCAS.finish()
            for await _ in releaseSubmitCAS { break }
            throw Boom()
        }
        let submitTask = Task {
            try await manager.submit(rec3.id, ["gone": .elicitation(.init(action: .accept, content: [:]))])
        }
        for await _ in enteredSubmitCAS { break }
        let failTask = Task {
            await manager.failInput(rec3.id, ["gone"], MCPError.invalidRequest("aborted"))
        }
        do {
            _ = try await doomedInput.value
            Issue.record("Expected doomedInput to fail")
        } catch let error as MCPError {
            #expect(error.code == .invalidRequest)
        }
        signalReleaseSubmit.yield()
        signalReleaseSubmit.finish()
        await #expect(throws: Boom.self) {
            try await submitTask.value
        }
        await failTask.value
        let afterSubmitFail = try #require(try await manager.record(id: rec3.id))
        #expect(afterSubmitFail.inputRequests.isEmpty)
        #expect(afterSubmitFail.status == .working)
    }

    @Test("Rollback does not suppress queued follow-up observer updates or flush pending notifications early")
    func rollbackMutationOrderingAndPendingNotificationFlushing() async throws {
        struct Boom: Error, Sendable {}
        let store = HookedTaskStore()
        let manager = TaskManager(store: store)
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)

        actor Observed {
            var records: [TaskRecord] = []
            func append(_ record: TaskRecord) { records.append(record) }
        }
        let observed = Observed()
        let observerToken = await manager.addObserver { record in
            await observed.append(record)
        }
        defer { Task { await manager.removeObserver(observerToken) } }

        // 1. F16: A failing requestInput whose follow-up setStatusMessage is already queued
        // must not advance `mutations[key]` and suppress the follow-up's observer notification.
        let rec1 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (enteredFail, signalEnteredFail) = AsyncStream<Void>.makeStream()
        let (releaseFail, signalReleaseFail) = AsyncStream<Void>.makeStream()
        await store.onNextCAS { _, _ in
            signalEnteredFail.yield()
            signalEnteredFail.finish()
            for await _ in releaseFail { break }
            throw Boom()
        }

        let failingInput = Task {
            try await manager.requestInput(
                rec1.id, ["x": .elicitation(message: "Will fail", requestedSchema: .init())])
        }
        for await _ in enteredFail { break }

        let followUpStatus = Task {
            await manager.setStatusMessage(rec1.id, "kept")
        }
        let queueDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < queueDeadline {
            if try await manager.record(id: rec1.id)?.statusMessage == "kept" { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        signalReleaseFail.yield()
        signalReleaseFail.finish()

        await #expect(throws: Boom.self) { _ = try await failingInput.value }
        await followUpStatus.value

        let rec1Final = try #require(try await manager.record(id: rec1.id))
        #expect(rec1Final.statusMessage == "kept")
        #expect(rec1Final.inputRequests.isEmpty)
        let obs1Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < obs1Deadline {
            if await observed.records.contains(where: { $0.id == rec1.id && $0.statusMessage == "kept" }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await observed.records.contains(where: { $0.id == rec1.id && $0.statusMessage == "kept" }))

        // 2. F17: M1 (requestInput) persists while M2 and M3 (setStatusMessage) are queued.
        // M2 fails while M3 is still in flight -> M2 must NOT flush M3's unpersisted state.
        // When M3 also fails -> M3 reverts statusMessage to persisted nil and flushes M1's .inputRequired.
        let rec2 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (enteredM1, signalM1) = AsyncStream<Void>.makeStream()
        let (releaseM1, signalReleaseM1) = AsyncStream<Void>.makeStream()
        let (enteredM3, signalM3) = AsyncStream<Void>.makeStream()
        let (releaseM3, signalReleaseM3) = AsyncStream<Void>.makeStream()
        await store.onNextCAS { _, _ in
            signalM1.yield()
            signalM1.finish()
            for await _ in releaseM1 { break }
        }
        await store.onNextCAS { _, _ in
            throw Boom()
        }
        await store.onNextCAS { _, _ in
            signalM3.yield()
            signalM3.finish()
            for await _ in releaseM3 { break }
            throw Boom()
        }

        let m1 = Task {
            try await manager.requestInput(
                rec2.id, ["k": .elicitation(message: "Need k", requestedSchema: .init())])
        }
        for await _ in enteredM1 { break }

        let m2 = Task { await manager.setStatusMessage(rec2.id, "m2-fail") }
        let m2Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < m2Deadline {
            if try await manager.record(id: rec2.id)?.statusMessage == "m2-fail" { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let m3 = Task { await manager.setStatusMessage(rec2.id, "m3-fail") }
        let m3Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < m3Deadline {
            if try await manager.record(id: rec2.id)?.statusMessage == "m3-fail" { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        signalReleaseM1.yield()
        signalReleaseM1.finish()
        for await _ in enteredM3 { break }
        await m2.value

        // M2 has failed while M3 is still in flight: observer must NOT have received "m3-fail".
        #expect(await observed.records.contains(where: { $0.id == rec2.id && $0.statusMessage == "m3-fail" }) == false)

        signalReleaseM3.yield()
        signalReleaseM3.finish()
        await m3.value

        let rec2After = try #require(try await manager.record(id: rec2.id))
        #expect(rec2After.status == .inputRequired)
        #expect(rec2After.statusMessage == nil)

        let obs2Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < obs2Deadline {
            if await observed.records.contains(where: {
                $0.id == rec2.id && $0.status == .inputRequired && $0.statusMessage == nil
            }) {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let rec2Observed = await observed.records.filter { $0.id == rec2.id }
        #expect(rec2Observed.contains(where: { $0.status == .inputRequired && $0.statusMessage == nil }))
        #expect(rec2Observed.contains(where: { $0.statusMessage == "m2-fail" || $0.statusMessage == "m3-fail" }) == false)

        try await manager.submit(rec2.id, ["k": .elicitation(.init(action: .accept, content: [:]))])
        _ = try await m1.value

        // 3. F18: Failing setStatusMessage superseded by a failing requestInput restores
        // lastPersistedStatusMessage and never broadcasts the failed message to observers.
        let rec3 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (enteredR3M1, signalR3M1) = AsyncStream<Void>.makeStream()
        let (releaseR3M1, signalReleaseR3M1) = AsyncStream<Void>.makeStream()
        await store.onNextCAS { _, _ in
            signalR3M1.yield()
            signalR3M1.finish()
            for await _ in releaseR3M1 { break }
        }
        await store.onNextCAS { _, _ in throw Boom() }
        await store.onNextCAS { _, _ in throw Boom() }

        let r3m1 = Task {
            try await manager.requestInput(
                rec3.id, ["keep": .elicitation(message: "Keep", requestedSchema: .init())])
        }
        for await _ in enteredR3M1 { break }

        let r3m2 = Task { await manager.setStatusMessage(rec3.id, "failed-msg") }
        let r3m2Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < r3m2Deadline {
            if try await manager.record(id: rec3.id)?.statusMessage == "failed-msg" { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let r3m3 = Task {
            try await manager.requestInput(
                rec3.id, ["drop": .elicitation(message: "Drop", requestedSchema: .init())])
        }
        let r3m3Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < r3m3Deadline {
            if try await manager.record(id: rec3.id)?.inputRequests.keys.contains("drop") == true { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        signalReleaseR3M1.yield()
        signalReleaseR3M1.finish()
        await r3m2.value
        await #expect(throws: Boom.self) { _ = try await r3m3.value }

        let rec3After = try #require(try await manager.record(id: rec3.id))
        #expect(rec3After.status == .inputRequired)
        #expect(Set(rec3After.inputRequests.keys) == ["keep"])
        #expect(rec3After.statusMessage == nil)

        let obs3Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < obs3Deadline {
            if await observed.records.contains(where: {
                $0.id == rec3.id && $0.status == .inputRequired && $0.statusMessage == nil
            }) {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let rec3Observed = await observed.records.filter { $0.id == rec3.id }
        #expect(rec3Observed.contains(where: { $0.status == .inputRequired && $0.statusMessage == nil }))
        #expect(rec3Observed.contains(where: { $0.statusMessage == "failed-msg" }) == false)

        try await manager.submit(rec3.id, ["keep": .elicitation(.init(action: .accept, content: [:]))])
        _ = try await r3m1.value

        // 4. F19: Serialized post-persist settlement guarantees M1 settles before M2 starts CAS,
        // even across differing task priorities.
        let rec4 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (enteredR4M1, signalR4M1) = AsyncStream<Void>.makeStream()
        let (releaseR4M1, signalReleaseR4M1) = AsyncStream<Void>.makeStream()
        await store.onNextCAS { _, _ in
            signalR4M1.yield()
            signalR4M1.finish()
            for await _ in releaseR4M1 { break }
        }
        await store.onNextCAS { _, _ in throw Boom() }

        let r4m1 = Task(priority: .background) {
            await manager.setStatusMessage(rec4.id, "persisted-first")
        }
        for await _ in enteredR4M1 { break }
        let r4m2 = Task(priority: .userInitiated) {
            await manager.setStatusMessage(rec4.id, "failed-second")
        }
        let r4Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < r4Deadline {
            if try await manager.record(id: rec4.id)?.statusMessage == "failed-second" { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        signalReleaseR4M1.yield()
        signalReleaseR4M1.finish()
        await r4m2.value
        await r4m1.value

        #expect(try await manager.record(id: rec4.id)?.statusMessage == "persisted-first")
        let obs4Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < obs4Deadline {
            if await observed.records.contains(where: { $0.id == rec4.id && $0.statusMessage == "persisted-first" }) {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await observed.records.contains(where: { $0.id == rec4.id && $0.statusMessage == "persisted-first" }))

        // 5. F20: A superseded requestInput hitting .conflict(latest) records pendingObserverNotification
        // so an external update in `latest` is flushed if the follow-up mutation fails.
        let rec5 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (enteredR5M1, signalR5M1) = AsyncStream<Void>.makeStream()
        let (releaseR5M1, signalReleaseR5M1) = AsyncStream<Void>.makeStream()
        await store.onNextCAS { _, _ in
            signalR5M1.yield()
            signalR5M1.finish()
            for await _ in releaseR5M1 { break }
            // Simulate another process persisting "external-msg" while forcing M1 (1 + 8 CASes) to conflict.
            if var ext = try await store.record(id: rec5.id) {
                ext.statusMessage = "external-msg"
                ext.lastUpdatedAt = Date()
                try await store.update(ext)
            }
            await store.setConflictCount(9)
        }
        for _ in 0..<8 {
            await store.onNextCAS { _, _ in }
        }
        await store.onNextCAS { _, _ in
            throw Boom()
        }

        let r5m1 = Task {
            try await manager.requestInput(
                rec5.id, ["c": .elicitation(message: "Conflict", requestedSchema: .init())])
        }
        for await _ in enteredR5M1 { break }

        let r5m2 = Task { await manager.setStatusMessage(rec5.id, "local-fail") }
        let r5Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < r5Deadline {
            if try await manager.record(id: rec5.id)?.statusMessage == "local-fail" { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        signalReleaseR5M1.yield()
        signalReleaseR5M1.finish()

        do {
            _ = try await r5m1.value
            Issue.record("Expected r5m1 to fail with internalError on conflict")
        } catch let error as MCPError {
            #expect(error.code == .internalError)
        }
        await r5m2.value

        #expect(try await manager.record(id: rec5.id)?.statusMessage == "external-msg")
        let obs5Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < obs5Deadline {
            if await observed.records.contains(where: { $0.id == rec5.id && $0.statusMessage == "external-msg" }) {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await observed.records.contains(where: { $0.id == rec5.id && $0.statusMessage == "external-msg" }))
    }

    @Test("Concurrent terminal settlements emit only one observer notification")
    func concurrentTerminalSettlementsNotifyOnce() async throws {
        let store = HookedTaskStore()
        let manager = TaskManager(store: store, configuration: .init(pollInterval: .milliseconds(10)))
        actor Recorder {
            var records: [TaskRecord] = []
            func append(_ record: TaskRecord) { records.append(record) }
        }
        let observed = Recorder()
        let token = await manager.addObserver { record in
            await observed.append(record)
        }
        defer { Task { await manager.removeObserver(token) } }

        let context = Server.HandlerContext(requestID: 1, method: CallTool.name)

        // Case 1: complete() racing with fail() (both settle through `finish`)
        let rec1 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (entered1, signalEntered1) = AsyncStream<Void>.makeStream()
        let (release1, signalRelease1) = AsyncStream<Void>.makeStream()
        actor Flag {
            var value = false
            func set() { value = true }
        }
        let finishSecondCASRan = Flag()
        await store.onNextCAS { _, _ in
            signalEntered1.yield()
            signalEntered1.finish()
            for await _ in release1 { break }
        }
        await store.onNextCAS { updated, _ in
            if updated.id == rec1.id && updated.status == .failed {
                await finishSecondCASRan.set()
            }
        }

        let completeTask1 = Task {
            try await manager.complete(id: rec1.id, with: .init(content: [.text("done")]))
        }
        for await _ in entered1 { break }

        let failTask1 = Task {
            try await manager.fail(id: rec1.id, with: .internalError("late failure"))
        }
        let failEnteredDeadline = ContinuousClock.now + .seconds(30)
        while await manager.inFlightTerminalCount(rec1.id) < 2 {
            if ContinuousClock.now >= failEnteredDeadline {
                Issue.record("Timed out waiting for fail(id:with:) to enter persist")
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await manager.inFlightTerminalCount(rec1.id) == 2)

        signalRelease1.yield()
        signalRelease1.finish()
        try await completeTask1.value
        try await failTask1.value
        #expect(await finishSecondCASRan.value)

        let rec1Sentinel = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        await manager.setStatusMessage(rec1Sentinel.id, "flush-1")

        let flush1Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < flush1Deadline {
            if await observed.records.contains(where: { $0.id == rec1Sentinel.id && $0.statusMessage == "flush-1" }) {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let rec1Notifications = await observed.records.filter { $0.id == rec1.id && $0.status.isTerminal }
        #expect(rec1Notifications.count == 1)
        #expect(rec1Notifications.first?.status == TaskStatus.completed)

        // Case 2: complete() racing with cancel()
        let rec2 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (entered2, signalEntered2) = AsyncStream<Void>.makeStream()
        let (release2, signalRelease2) = AsyncStream<Void>.makeStream()
        let cancelSecondCASRan = Flag()
        await store.onNextCAS { _, _ in
            signalEntered2.yield()
            signalEntered2.finish()
            for await _ in release2 { break }
        }
        await store.onNextCAS { updated, _ in
            if updated.id == rec2.id && updated.status == .cancelled {
                await cancelSecondCASRan.set()
            }
        }

        let completeTask2 = Task {
            try await manager.complete(id: rec2.id, with: .init(content: [.text("done-2")]))
        }
        for await _ in entered2 { break }
        let cancelTask2 = Task {
            return try await manager.cancel(id: rec2.id)
        }
        let cancelEnteredDeadline = ContinuousClock.now + .seconds(30)
        while await manager.inFlightTerminalCount(rec2.id) < 2 {
            if ContinuousClock.now >= cancelEnteredDeadline {
                Issue.record("Timed out waiting for cancel(id:) to enter persist")
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await manager.inFlightTerminalCount(rec2.id) == 2)
        // In-flight cancel must not prematurely expose `.cancelled` before persist settles.
        #expect(try await manager.record(id: rec2.id)?.status == .working)
        signalRelease2.yield()
        signalRelease2.finish()
        try await completeTask2.value
        let cancelResult = try await cancelTask2.value
        #expect(await cancelSecondCASRan.value)
        #expect(cancelResult?.status == TaskStatus.completed)

        let rec2Sentinel = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        await manager.setStatusMessage(rec2Sentinel.id, "flush-2")

        let flush2Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < flush2Deadline {
            if await observed.records.contains(where: { $0.id == rec2Sentinel.id && $0.statusMessage == "flush-2" }) {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let rec2Notifications = await observed.records.filter { $0.id == rec2.id && $0.status.isTerminal }
        #expect(rec2Notifications.count == 1)
        #expect(rec2Notifications.first?.status == TaskStatus.completed)

        // Case 3 (F24): cancel() on a task not in `active` (shared store) must not cache `.cancelled`
        // or emit a duplicate observer notification when another settlement already completed it.
        let remote = TaskRecord(
            id: "remote-task-f24",
            protocolVersion: Version.v2026_07_28,
            method: CallTool.name,
            createdAt: Date(),
            timeToLive: .seconds(60),
            pollInterval: .milliseconds(10)
        )
        try await store.insert(remote)
        await store.onNextCAS { updated, _ in
            if updated.id == remote.id {
                // Simulate another manager completing the task before cancel's CAS runs.
                var completed = remote
                completed.status = .completed
                completed.result = try Value(encoding: CallTool.Result(content: [.text("remote-done")]))
                completed.lastUpdatedAt = Date()
                try await store.update(completed)
            }
        }
        let remoteCancelResult = try await manager.cancel(id: remote.id)
        #expect(remoteCancelResult?.status == TaskStatus.completed)

        let rec3Sentinel = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        await manager.setStatusMessage(rec3Sentinel.id, "flush-3")
        let flush3Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < flush3Deadline {
            if await observed.records.contains(where: { $0.id == rec3Sentinel.id && $0.statusMessage == "flush-3" }) {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let remoteNotifications = await observed.records.filter { $0.id == remote.id && $0.status.isTerminal }
        #expect(remoteNotifications.isEmpty)
    }

    @Test("TaskManager.cancel preserves active work and input exchanges when persist fails or conflicts")
    func cancelPreservesWorkAndExchangesWhenPersistFailsOrConflicts() async throws {
        struct TransientStoreError: Error, Sendable {}

        let store = HookedTaskStore()
        let manager = TaskManager(store: store, configuration: .init(pollInterval: .milliseconds(10)))
        let server = Server(info: .init(name: "s", version: "1"), capabilities: [.tools])
        await server.serveTasks(with: manager)
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [Tool(name: "ask", description: nil, inputSchema: [:], execution: .taskRequired)])
        }
        await server.setHandler(for: CallTool.self) { _, context in
            try await context.runAsTask { task in
                let reply = try await task.requestElicitation(
                    message: "Name?", requestedSchema: .init())
                return .init(content: [.text(reply.content?["name"]?.stringValue ?? "none")])
            }
        }

        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(
            info: .init(name: "c", version: "1"),
            capabilities: [.elicitation],
            configuration: .init(
                protocolMode: .stateless(version: Version.v2026_07_28),
                tasks: .init(minimumPollInterval: .milliseconds(5))))
        try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect(); await server.stop() } }

        // Start a task that blocks on an elicitation exchange.
        let started = try await client.startToolCall(name: "ask")
        let taskID = try #require(try await started.value.task?.taskID)
        let waitInputDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < waitInputDeadline {
            if let rec = try await store.record(id: taskID), rec.status == .inputRequired { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        // 1. While cancel(id:) is suspended in persist, record(id:) must NOT expose `.cancelled`,
        //    and when persist throws a transient error, active work and the pending exchange survive.
        let (enteredFailCAS, signalEnteredFailCAS) = AsyncStream<Void>.makeStream()
        let (releaseFailCAS, signalReleaseFailCAS) = AsyncStream<Void>.makeStream()
        await store.onNextCAS { _, _ in
            signalEnteredFailCAS.yield()
            signalEnteredFailCAS.finish()
            for await _ in releaseFailCAS { break }
            throw TransientStoreError()
        }
        let failingCancel = Task { try await manager.cancel(id: taskID) }
        for await _ in enteredFailCAS { break }
        #expect(try await manager.record(id: taskID)?.status == .inputRequired)

        signalReleaseFailCAS.yield()
        signalReleaseFailCAS.finish()
        await #expect(throws: TransientStoreError.self) {
            _ = try await failingCancel.value
        }
        let afterError = try #require(try await manager.record(id: taskID))
        #expect(afterError.status == .inputRequired)
        #expect(!afterError.inputRequests.isEmpty)

        // 2. When cancel(id:) exhausts CAS retries with `.conflict`, active work and the exchange still survive.
        await store.setAlwaysConflict(true)
        do {
            _ = try await manager.cancel(id: taskID)
            Issue.record("Expected cancel(id:) to throw internalError on CAS conflict")
        } catch let error as MCPError {
            #expect(error.code == .internalError)
        }
        await store.setAlwaysConflict(false)

        let afterConflict = try #require(try await manager.record(id: taskID))
        #expect(afterConflict.status == .inputRequired)
        let inputKey = try #require(afterConflict.inputRequests.keys.first)

        // 3. Submitting the answer still wakes the surviving work and completes the task cleanly.
        _ = try await manager.submit(
            taskID,
            [inputKey: .elicitation(.init(action: .accept, content: ["name": .string("survived")]))])
        let completeDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < completeDeadline {
            if try await manager.record(id: taskID)?.status == .completed { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let finished = try #require(try await manager.record(id: taskID))
        #expect(finished.status == .completed)
        #expect(finished.snapshot(detailed: true).callToolResult?.content.first == .text("survived"))
    }

    @Test("TaskManager.start defers work during in-flight cancel and spawns it if cancel fails")
    func startDefersWorkDuringInFlightCancelAndRecoversOnFailure() async throws {
        struct TransientCancelError: Error, Sendable {}
        actor WorkFlag {
            private(set) var ran = false
            func markRan() { ran = true }
        }

        let store = HookedTaskStore()
        let manager = TaskManager(store: store, configuration: .init(pollInterval: .milliseconds(10)))
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name, protocolVersion: Version.v2026_07_28)

        // 1. If cancel(id:) fails while start(_:_:context:) was called mid-cancel,
        //    the deferred work must not be dropped: it runs once cancel settles.
        let rec1 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (entered1, signalEntered1) = AsyncStream<Void>.makeStream()
        let (release1, signalRelease1) = AsyncStream<Void>.makeStream()
        await store.onNextCAS { updated, _ in
            guard updated.id == rec1.id, updated.status == .cancelled else { return }
            signalEntered1.yield()
            signalEntered1.finish()
            for await _ in release1 { break }
            throw TransientCancelError()
        }

        let failingCancel = Task { try await manager.cancel(id: rec1.id) }
        for await _ in entered1 { break }
        #expect(await manager.inFlightTerminalCount(rec1.id) == 1)

        let flag1 = WorkFlag()
        let taskContext1 = TaskContext(
            taskID: rec1.id, handlerContext: context, manager: manager, bridge: nil, progress: nil)
        await manager.start(
            rec1.id,
            { _ in
                await flag1.markRan()
                return .text("recovered-after-cancel-failure")
            },
            context: taskContext1)
        // Work must remain deferred while cancellation is still in flight.
        #expect(await !flag1.ran)

        signalRelease1.yield()
        signalRelease1.finish()
        await #expect(throws: TransientCancelError.self) {
            _ = try await failingCancel.value
        }

        let completeDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < completeDeadline {
            if try await manager.record(id: rec1.id)?.status == .completed { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await flag1.ran)
        let rec1Final = try #require(try await manager.record(id: rec1.id))
        #expect(rec1Final.status == .completed)
        #expect(rec1Final.snapshot(detailed: true).callToolResult?.content.first == .text("recovered-after-cancel-failure"))

        // 2. If cancel(id:) succeeds while start(_:_:context:) was deferred,
        //    the deferred work is discarded and never runs.
        let rec2 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (entered2, signalEntered2) = AsyncStream<Void>.makeStream()
        let (release2, signalRelease2) = AsyncStream<Void>.makeStream()
        await store.onNextCAS { updated, _ in
            guard updated.id == rec2.id, updated.status == .cancelled else { return }
            signalEntered2.yield()
            signalEntered2.finish()
            for await _ in release2 { break }
        }

        let succeedingCancel = Task { try await manager.cancel(id: rec2.id) }
        for await _ in entered2 { break }

        let flag2 = WorkFlag()
        let taskContext2 = TaskContext(
            taskID: rec2.id, handlerContext: context, manager: manager, bridge: nil, progress: nil)
        await manager.start(
            rec2.id,
            { _ in
                await flag2.markRan()
                return .text("should-not-run")
            },
            context: taskContext2)
        signalRelease2.yield()
        signalRelease2.finish()
        let rec2Final = try #require(try await succeedingCancel.value)
        #expect(rec2Final.status == .cancelled)
        #expect(await !flag2.ran)
    }

    @Test("TaskManager.start defers work during in-flight complete and fail", .timeLimit(.minutes(2)))
    func startDefersWorkDuringInFlightCompleteAndFail() async throws {
        struct TransientFinishError: Error, Sendable {}
        actor WorkFlag {
            private(set) var ran = false
            func markRan() { ran = true }
        }

        let store = HookedTaskStore()
        let manager = TaskManager(store: store, configuration: .init(pollInterval: .milliseconds(10)))
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name, protocolVersion: Version.v2026_07_28)

        // 1. In-flight complete(id:with:) that fails to persist releases deferred work.
        let rec1 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (entered1, signalEntered1) = AsyncStream<Void>.makeStream()
        let (release1, signalRelease1) = AsyncStream<Void>.makeStream()
        defer { signalRelease1.finish() }
        await store.onNextCAS { updated, _ in
            guard updated.id == rec1.id, updated.status == .completed else {
                Issue.record("Unexpected CAS for rec1: \(updated.id) \(updated.status)")
                signalEntered1.finish()
                return
            }
            signalEntered1.yield()
            signalEntered1.finish()
            for await _ in release1 { break }
            throw TransientFinishError()
        }

        let failingComplete = Task {
            try await manager.complete(id: rec1.id, with: .init(content: [.text("failed-complete")]))
        }
        for await _ in entered1 { break }
        #expect(await manager.inFlightTerminalCount(rec1.id) == 1)

        let flag1 = WorkFlag()
        let taskContext1 = TaskContext(
            taskID: rec1.id, handlerContext: context, manager: manager, bridge: nil, progress: nil)
        await manager.start(
            rec1.id,
            { _ in
                await flag1.markRan()
                return .text("recovered-after-complete-failure")
            },
            context: taskContext1)
        // Deterministically assert work is deferred rather than spawned while complete is in flight.
        #expect(await !manager.hasActiveWork(rec1.id))
        #expect(await manager.hasDeferredWork(rec1.id))
        #expect(await !flag1.ran)

        signalRelease1.yield()
        signalRelease1.finish()
        await #expect(throws: TransientFinishError.self) {
            try await failingComplete.value
        }

        let completeDeadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < completeDeadline {
            if try await manager.record(id: rec1.id)?.status == .completed { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await !manager.hasDeferredWork(rec1.id))
        #expect(await flag1.ran)
        let rec1Final = try #require(try await manager.record(id: rec1.id))
        #expect(rec1Final.status == .completed)
        #expect(rec1Final.snapshot(detailed: true).callToolResult?.content.first == .text("recovered-after-complete-failure"))

        // 2. In-flight complete(id:with:) that succeeds discards deferred work.
        let rec2 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (entered2, signalEntered2) = AsyncStream<Void>.makeStream()
        let (release2, signalRelease2) = AsyncStream<Void>.makeStream()
        defer { signalRelease2.finish() }
        await store.onNextCAS { updated, _ in
            guard updated.id == rec2.id, updated.status == .completed else {
                Issue.record("Unexpected CAS for rec2: \(updated.id) \(updated.status)")
                signalEntered2.finish()
                return
            }
            signalEntered2.yield()
            signalEntered2.finish()
            for await _ in release2 { break }
        }

        let succeedingComplete = Task {
            try await manager.complete(id: rec2.id, with: .init(content: [.text("completed-before-start")]))
        }
        for await _ in entered2 { break }
        #expect(await manager.inFlightTerminalCount(rec2.id) == 1)

        let flag2 = WorkFlag()
        let taskContext2 = TaskContext(
            taskID: rec2.id, handlerContext: context, manager: manager, bridge: nil, progress: nil)
        await manager.start(
            rec2.id,
            { _ in
                await flag2.markRan()
                return .text("should-not-run")
            },
            context: taskContext2)
        #expect(await !manager.hasActiveWork(rec2.id))
        #expect(await manager.hasDeferredWork(rec2.id))

        signalRelease2.yield()
        signalRelease2.finish()
        try await succeedingComplete.value
        #expect(await !manager.hasDeferredWork(rec2.id))
        #expect(await !manager.hasActiveWork(rec2.id))
        let rec2Final = try #require(try await manager.record(id: rec2.id))
        #expect(rec2Final.status == .completed)
        #expect(rec2Final.snapshot(detailed: true).callToolResult?.content.first == .text("completed-before-start"))
        #expect(await !flag2.ran)

        // 3. In-flight fail(id:with:) that succeeds discards deferred work; one that fails releases it.
        let rec3 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (entered3, signalEntered3) = AsyncStream<Void>.makeStream()
        let (release3, signalRelease3) = AsyncStream<Void>.makeStream()
        defer { signalRelease3.finish() }
        await store.onNextCAS { updated, _ in
            guard updated.id == rec3.id, updated.status == .failed else {
                Issue.record("Unexpected CAS for rec3: \(updated.id) \(updated.status)")
                signalEntered3.finish()
                return
            }
            signalEntered3.yield()
            signalEntered3.finish()
            for await _ in release3 { break }
        }

        let succeedingFail = Task {
            try await manager.fail(id: rec3.id, with: .internalError("failed-before-start"))
        }
        for await _ in entered3 { break }
        #expect(await manager.inFlightTerminalCount(rec3.id) == 1)

        let flag3 = WorkFlag()
        let taskContext3 = TaskContext(
            taskID: rec3.id, handlerContext: context, manager: manager, bridge: nil, progress: nil)
        await manager.start(
            rec3.id,
            { _ in
                await flag3.markRan()
                return .text("should-not-run")
            },
            context: taskContext3)
        #expect(await !manager.hasActiveWork(rec3.id))
        #expect(await manager.hasDeferredWork(rec3.id))

        signalRelease3.yield()
        signalRelease3.finish()
        try await succeedingFail.value
        #expect(await !manager.hasDeferredWork(rec3.id))
        let rec3Final = try #require(try await manager.record(id: rec3.id))
        #expect(rec3Final.status == .failed)
        #expect(await !flag3.ran)

        // 4. Failing fail(id:with:) propagates persist errors and still releases deferred work.
        let rec4 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (entered4, signalEntered4) = AsyncStream<Void>.makeStream()
        let (release4, signalRelease4) = AsyncStream<Void>.makeStream()
        defer { signalRelease4.finish() }
        await store.onNextCAS { updated, _ in
            guard updated.id == rec4.id, updated.status == .failed else {
                Issue.record("Unexpected CAS for rec4: \(updated.id) \(updated.status)")
                signalEntered4.finish()
                return
            }
            signalEntered4.yield()
            signalEntered4.finish()
            for await _ in release4 { break }
            throw TransientFinishError()
        }
        let failingFail = Task {
            try await manager.fail(id: rec4.id, with: .internalError("transient-fail"))
        }
        for await _ in entered4 { break }
        #expect(await manager.inFlightTerminalCount(rec4.id) == 1)

        let flag4 = WorkFlag()
        let taskContext4 = TaskContext(
            taskID: rec4.id, handlerContext: context, manager: manager, bridge: nil, progress: nil)
        await manager.start(
            rec4.id,
            { _ in
                await flag4.markRan()
                return .text("recovered-after-fail-error")
            },
            context: taskContext4)
        #expect(await !manager.hasActiveWork(rec4.id))
        #expect(await manager.hasDeferredWork(rec4.id))

        signalRelease4.yield()
        signalRelease4.finish()
        await #expect(throws: TransientFinishError.self) {
            try await failingFail.value
        }
        let deadline4 = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline4 {
            if try await manager.record(id: rec4.id)?.status == .completed { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await flag4.ran)
        #expect(try await manager.record(id: rec4.id)?.status == .completed)

        // 5. Concurrent cancel + complete (ref-counted terminating == 2): deferred work waits until BOTH settle.
        let rec5 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (entered5a, signalEntered5a) = AsyncStream<Void>.makeStream()
        let (release5a, signalRelease5a) = AsyncStream<Void>.makeStream()
        let (entered5b, signalEntered5b) = AsyncStream<Void>.makeStream()
        let (release5b, signalRelease5b) = AsyncStream<Void>.makeStream()
        defer {
            signalRelease5a.finish()
            signalRelease5b.finish()
        }
        await store.onNextCAS { updated, _ in
            guard updated.id == rec5.id, updated.status == .completed else {
                Issue.record("Unexpected CAS for rec5a: \(updated.id) \(updated.status)")
                signalEntered5a.finish()
                return
            }
            signalEntered5a.yield()
            signalEntered5a.finish()
            for await _ in release5a { break }
            throw TransientFinishError()
        }
        await store.onNextCAS { updated, _ in
            guard updated.id == rec5.id, updated.status == .cancelled else {
                Issue.record("Unexpected CAS for rec5b: \(updated.id) \(updated.status)")
                signalEntered5b.finish()
                return
            }
            signalEntered5b.yield()
            signalEntered5b.finish()
            for await _ in release5b { break }
            throw TransientFinishError()
        }
        let complete5 = Task { try await manager.complete(id: rec5.id, with: .text("c5")) }
        for await _ in entered5a { break }
        let cancel5 = Task { try await manager.cancel(id: rec5.id) }
        let wait5Deadline = ContinuousClock.now + .seconds(30)
        while await manager.inFlightTerminalCount(rec5.id) < 2 {
            if ContinuousClock.now >= wait5Deadline {
                Issue.record("Timed out waiting for second terminal persist")
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await manager.inFlightTerminalCount(rec5.id) == 2)

        let flag5 = WorkFlag()
        let taskContext5 = TaskContext(
            taskID: rec5.id, handlerContext: context, manager: manager, bridge: nil, progress: nil)
        await manager.start(
            rec5.id,
            { _ in
                await flag5.markRan()
                return .text("after-both-failed")
            },
            context: taskContext5)
        #expect(await !manager.hasActiveWork(rec5.id))
        #expect(await manager.hasDeferredWork(rec5.id))

        // First terminal fails; second (cancel) is still in flight so work MUST remain deferred.
        signalRelease5a.yield()
        signalRelease5a.finish()
        await #expect(throws: TransientFinishError.self) { try await complete5.value }
        for await _ in entered5b { break }
        #expect(await manager.inFlightTerminalCount(rec5.id) == 1)
        #expect(await !manager.hasActiveWork(rec5.id))
        #expect(await manager.hasDeferredWork(rec5.id))

        // Second terminal fails too; deferred work now spawns and completes.
        signalRelease5b.yield()
        signalRelease5b.finish()
        await #expect(throws: TransientFinishError.self) { _ = try await cancel5.value }
        let deadline5 = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline5 {
            if try await manager.record(id: rec5.id)?.status == .completed { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await flag5.ran)
        #expect(try await manager.record(id: rec5.id)?.status == .completed)

        // 6. Background work finishing (`fromWorkToken != nil`) paused in persist blocks a duplicate `start`,
        //    and retires cleanly on failure without spawning deferred work.
        let rec6 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (entered6, signalEntered6) = AsyncStream<Void>.makeStream()
        let (release6, signalRelease6) = AsyncStream<Void>.makeStream()
        defer { signalRelease6.finish() }
        await store.onNextCAS { updated, _ in
            guard updated.id == rec6.id, updated.status == .completed else {
                Issue.record("Unexpected CAS for rec6: \(updated.id) \(updated.status)")
                signalEntered6.finish()
                return
            }
            signalEntered6.yield()
            signalEntered6.finish()
            for await _ in release6 { break }
            throw TransientFinishError()
        }
        let taskContext6 = TaskContext(
            taskID: rec6.id, handlerContext: context, manager: manager, bridge: nil, progress: nil)
        await manager.start(rec6.id, { _ in .text("first-work") }, context: taskContext6)
        for await _ in entered6 { break }
        // `work[key]` was already cleared before persist; `terminating[key]` must still defer a second start.
        #expect(await manager.inFlightTerminalCount(rec6.id) == 1)
        #expect(await !manager.hasActiveWork(rec6.id))

        let flag6 = WorkFlag()
        await manager.start(
            rec6.id,
            { _ in
                await flag6.markRan()
                return .text("duplicate-should-not-run")
            },
            context: taskContext6)
        #expect(await !manager.hasActiveWork(rec6.id))
        #expect(await manager.hasDeferredWork(rec6.id))

        signalRelease6.yield()
        signalRelease6.finish()
        let deadline6 = ContinuousClock.now + .seconds(30)
        while await manager.inFlightTerminalCount(rec6.id) > 0 && ContinuousClock.now < deadline6 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await manager.inFlightTerminalCount(rec6.id) == 0)
        #expect(await !manager.hasDeferredWork(rec6.id))
        #expect(await !flag6.ran)

        // 7. Exhausted CAS conflict in complete(id:with:) (`fromWorkToken == nil`) releases deferred work.
        let rec7 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (entered7, signalEntered7) = AsyncStream<Void>.makeStream()
        let (release7, signalRelease7) = AsyncStream<Void>.makeStream()
        let (workRelease7, signalWorkRelease7) = AsyncStream<Void>.makeStream()
        defer {
            signalRelease7.finish()
            signalWorkRelease7.finish()
        }
        await store.setAlwaysConflict(true)
        await store.onNextCAS { updated, _ in
            guard updated.id == rec7.id, updated.status == .completed else {
                Issue.record("Unexpected CAS for rec7: \(updated.id) \(updated.status)")
                signalEntered7.finish()
                return
            }
            signalEntered7.yield()
            signalEntered7.finish()
            for await _ in release7 { break }
        }
        let conflictingComplete = Task {
            try await manager.complete(id: rec7.id, with: .text("conflict-complete"))
        }
        for await _ in entered7 { break }
        #expect(await manager.inFlightTerminalCount(rec7.id) == 1)

        let flag7 = WorkFlag()
        let taskContext7 = TaskContext(
            taskID: rec7.id, handlerContext: context, manager: manager, bridge: nil, progress: nil)
        await manager.start(
            rec7.id,
            { _ in
                await flag7.markRan()
                for await _ in workRelease7 { break }
                return .text("recovered-after-complete-conflict")
            },
            context: taskContext7)
        #expect(await !manager.hasActiveWork(rec7.id))
        #expect(await manager.hasDeferredWork(rec7.id))

        signalRelease7.yield()
        signalRelease7.finish()
        do {
            try await conflictingComplete.value
            Issue.record("Expected complete(id:with:) to throw internalError on CAS conflict")
        } catch let error as MCPError {
            #expect(error.code == .internalError)
        }
        await store.setAlwaysConflict(false)
        signalWorkRelease7.yield()
        signalWorkRelease7.finish()
        let deadline7 = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline7 {
            if try await manager.record(id: rec7.id)?.status == .completed { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await flag7.ran)
        let rec7Final = try #require(try await manager.record(id: rec7.id))
        #expect(rec7Final.status == .completed)
        #expect(rec7Final.snapshot(detailed: true).callToolResult?.content.first == .text("recovered-after-complete-conflict"))

        // 8. Exhausted CAS conflict in background work finish (`fromWorkToken != nil`) retires and discards deferred work.
        let rec8 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (entered8, signalEntered8) = AsyncStream<Void>.makeStream()
        let (release8, signalRelease8) = AsyncStream<Void>.makeStream()
        defer { signalRelease8.finish() }
        await store.setAlwaysConflict(true)
        await store.onNextCAS { updated, _ in
            guard updated.id == rec8.id, updated.status == .completed else {
                Issue.record("Unexpected CAS for rec8: \(updated.id) \(updated.status)")
                signalEntered8.finish()
                return
            }
            signalEntered8.yield()
            signalEntered8.finish()
            for await _ in release8 { break }
        }
        let taskContext8 = TaskContext(
            taskID: rec8.id, handlerContext: context, manager: manager, bridge: nil, progress: nil)
        await manager.start(rec8.id, { _ in .text("first-work-conflict") }, context: taskContext8)
        for await _ in entered8 { break }
        #expect(await manager.inFlightTerminalCount(rec8.id) == 1)

        let flag8 = WorkFlag()
        await manager.start(
            rec8.id,
            { _ in
                await flag8.markRan()
                return .text("duplicate-after-conflict-should-not-run")
            },
            context: taskContext8)
        #expect(await !manager.hasActiveWork(rec8.id))
        #expect(await manager.hasDeferredWork(rec8.id))

        signalRelease8.yield()
        signalRelease8.finish()
        let deadline8 = ContinuousClock.now + .seconds(30)
        while await manager.inFlightTerminalCount(rec8.id) > 0 && ContinuousClock.now < deadline8 {
            try await Task.sleep(for: .milliseconds(5))
        }
        await store.setAlwaysConflict(false)
        #expect(await manager.inFlightTerminalCount(rec8.id) == 0)
        #expect(await !manager.hasDeferredWork(rec8.id))
        #expect(await !flag8.ran)
    }

    @Test("Failed withdrawInput and failInput persists do not resurrect dead inputRequests", .timeLimit(.minutes(2)))
    func failedWithdrawAndFailInputDoNotResurrectDeadInputRequests() async throws {
        struct TransientStoreError: Error, Sendable {}

        let store = HookedTaskStore()
        let manager = TaskManager(store: store, configuration: .init(pollInterval: .milliseconds(10)))
        let context = Server.HandlerContext(requestID: 1, method: CallTool.name, protocolVersion: Version.v2026_07_28)

        // 1. Failed withdrawInput persist followed by setStatusMessage heals both cache and store,
        //    and clears removedInputKeys once persisted.
        let rec1 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let reqTask1 = Task {
            try await manager.requestInput(rec1.id, ["ask": .elicitation(message: "Name?")])
        }
        defer { reqTask1.cancel() }
        let wait1Deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < wait1Deadline {
            if let stored = try await store.record(id: rec1.id), stored.status == .inputRequired { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        _ = try #require(try await store.record(id: rec1.id)?.inputRequests["ask"])

        let (withdrawFailed, signalWithdrawFailed) = AsyncStream<Void>.makeStream()
        await store.onNextCAS { updated, _ in
            guard updated.id == rec1.id, updated.inputRequests.isEmpty else {
                Issue.record("Unexpected CAS for rec1 withdraw: \(updated.id) \(updated.inputRequests.keys)")
                signalWithdrawFailed.finish()
                return
            }
            signalWithdrawFailed.yield()
            signalWithdrawFailed.finish()
            throw TransientStoreError()
        }
        reqTask1.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await reqTask1.value
        }
        for await _ in withdrawFailed { break }
        _ = try #require(try await store.record(id: rec1.id)?.inputRequests["ask"])
        #expect(await manager.removedInputKeyCount(rec1.id) == 1)

        await manager.setStatusMessage(rec1.id, "moving-on")
        let active1 = try #require(try await manager.record(id: rec1.id))
        let stored1 = try #require(try await store.record(id: rec1.id))
        #expect(active1.status == .working)
        #expect(active1.inputRequests.isEmpty)
        #expect(active1.statusMessage == "moving-on")
        #expect(stored1.status == .working)
        #expect(stored1.inputRequests.isEmpty)
        #expect(stored1.statusMessage == "moving-on")
        #expect(await manager.removedInputKeyCount(rec1.id) == 0)

        // 2. Failed failInput on one key of a multi-key exchange while a second live exchange remains,
        //    followed by a new requestInput and then submit: dead keys never resurrect and live exchanges survive.
        let rec2 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let reqTask2a = Task {
            try await manager.requestInput(
                rec2.id,
                ["a1": .elicitation(message: "A1?"), "a2": .elicitation(message: "A2?")])
        }
        let reqTask2b = Task {
            try await manager.requestInput(rec2.id, ["b": .elicitation(message: "B?")])
        }
        defer {
            reqTask2a.cancel()
            reqTask2b.cancel()
        }
        let wait2Deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < wait2Deadline {
            if let stored = try await store.record(id: rec2.id),
                stored.inputRequests.keys.contains("a1"),
                stored.inputRequests.keys.contains("a2"),
                stored.inputRequests.keys.contains("b")
            {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let beforeFail2 = try #require(try await store.record(id: rec2.id))
        #expect(Set(beforeFail2.inputRequests.keys) == ["a1", "a2", "b"])

        // Fail only "a1" (partial key of multi-key exchange a1/a2); persist fails so store keeps a1 & a2.
        await store.onNextCAS { updated, _ in
            guard updated.id == rec2.id, updated.inputRequests["a1"] == nil else { return }
            throw TransientStoreError()
        }
        await manager.failInput(rec2.id, ["a1"], .invalidRequest("client declined"))
        await #expect(throws: MCPError.self) {
            _ = try await reqTask2a.value
        }
        #expect(try await store.record(id: rec2.id)?.inputRequests["a1"] != nil)
        #expect(try await store.record(id: rec2.id)?.inputRequests["a2"] != nil)

        // Follow-up requestInput prunes dead a1 & a2 while adding c, leaving only b and c.
        let reqTask2c = Task {
            try await manager.requestInput(rec2.id, ["c": .elicitation(message: "C?")])
        }
        defer { reqTask2c.cancel() }
        let wait2cDeadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < wait2cDeadline {
            if let stored = try await store.record(id: rec2.id), stored.inputRequests["c"] != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let afterReq2cActive = try #require(try await manager.record(id: rec2.id))
        let afterReq2cStored = try #require(try await store.record(id: rec2.id))
        #expect(afterReq2cActive.status == .inputRequired)
        #expect(Set(afterReq2cActive.inputRequests.keys) == ["b", "c"])
        #expect(Set(afterReq2cStored.inputRequests.keys) == ["b", "c"])

        // Now withdraw "c" with a failed persist, then answer "b" via submit: "c" must not resurrect.
        let (withdraw2cFailed, signalWithdraw2cFailed) = AsyncStream<Void>.makeStream()
        await store.onNextCAS { updated, _ in
            guard updated.id == rec2.id, updated.inputRequests["c"] == nil else {
                Issue.record("Unexpected CAS for rec2 withdraw c: \(updated.id) \(updated.inputRequests.keys)")
                signalWithdraw2cFailed.finish()
                return
            }
            signalWithdraw2cFailed.yield()
            signalWithdraw2cFailed.finish()
            throw TransientStoreError()
        }
        reqTask2c.cancel()
        await #expect(throws: CancellationError.self) { _ = try await reqTask2c.value }
        for await _ in withdraw2cFailed { break }
        _ = try #require(try await store.record(id: rec2.id)?.inputRequests["c"])

        try await manager.submit(rec2.id, ["b": .elicitation(.init(action: .accept, content: [:]))])
        let bReply = try await reqTask2b.value
        #expect(bReply["b"]?.elicitation?.action == .accept)
        let final2Active = try #require(try await manager.record(id: rec2.id))
        let final2Stored = try #require(try await store.record(id: rec2.id))
        #expect(final2Active.status == .working)
        #expect(final2Active.inputRequests.isEmpty)
        #expect(final2Stored.status == .working)
        #expect(final2Stored.inputRequests.isEmpty)
        #expect(await manager.removedInputKeyCount(rec2.id) == 0)

        // 3. In-flight setStatusMessage started BEFORE failInput settling AFTER failInput
        //    must be reconciled by applyPersistedUpdate and never resurrect failed keys.
        let rec3 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let reqTask3 = Task {
            try await manager.requestInput(rec3.id, ["ask": .elicitation(message: "Confirm?")])
        }
        defer { reqTask3.cancel() }
        let wait3Deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < wait3Deadline {
            if let stored = try await store.record(id: rec3.id), stored.status == .inputRequired { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        _ = try #require(try await store.record(id: rec3.id)?.inputRequests["ask"])

        let (msgEntered, signalMsgEntered) = AsyncStream<Void>.makeStream()
        let (msgRelease, signalMsgRelease) = AsyncStream<Void>.makeStream()
        defer { signalMsgRelease.finish() }
        await store.onNextCAS { updated, _ in
            guard updated.id == rec3.id, updated.statusMessage == "early-msg" else {
                Issue.record("Unexpected CAS for rec3 early-msg: \(updated.id) \(String(describing: updated.statusMessage))")
                signalMsgEntered.finish()
                return
            }
            signalMsgEntered.yield()
            signalMsgEntered.finish()
            for await _ in msgRelease { break }
        }
        let msgTask3 = Task { await manager.setStatusMessage(rec3.id, "early-msg") }
        for await _ in msgEntered { break }

        // Fail the input while early-msg is paused in CAS, with failInput's persist failing.
        await store.onNextCAS { updated, _ in
            guard updated.id == rec3.id, updated.inputRequests.isEmpty else { return }
            throw TransientStoreError()
        }
        let failTask3 = Task { await manager.failInput(rec3.id, ["ask"], .invalidRequest("no")) }
        await #expect(throws: MCPError.self) { _ = try await reqTask3.value }
        signalMsgRelease.yield()
        signalMsgRelease.finish()
        await msgTask3.value
        await failTask3.value

        let afterRace3 = try #require(try await manager.record(id: rec3.id))
        #expect(afterRace3.status == .working)
        #expect(afterRace3.inputRequests.isEmpty)
        #expect(afterRace3.statusMessage == "early-msg")

        // Follow-up setStatusMessage heals the store too after the earlier failed failInput.
        await manager.setStatusMessage(rec3.id, "healed-3")
        let healed3Active = try #require(try await manager.record(id: rec3.id))
        let healed3Stored = try #require(try await store.record(id: rec3.id))
        #expect(healed3Active.status == .working)
        #expect(healed3Active.inputRequests.isEmpty)
        #expect(healed3Active.statusMessage == "healed-3")
        #expect(healed3Stored.status == .working)
        #expect(healed3Stored.inputRequests.isEmpty)
        #expect(healed3Stored.statusMessage == "healed-3")

        // 3b. Direct oracle for applyPersistedUpdate reconciliation when `mutations[key] == mutation`
        //     holds on an `.updated` record carrying a stale key from the store (not in `removedInputKeys`).
        let rec3b = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        var staleInStore = rec3b
        staleInStore.status = .inputRequired
        staleInStore.inputRequests["ghost"] = .elicitation(message: "Ghost?")
        staleInStore.lastUpdatedAt = Date()
        try await store.update(staleInStore)

        // setStatusMessage misses first CAS, retries against `staleInStore`, and gets `.updated`
        // still carrying `"ghost"`; applyPersistedUpdate must reconcile it against live exchanges.
        await manager.setStatusMessage(rec3b.id, "reconcile-only")
        let active3b = try #require(try await manager.record(id: rec3b.id))
        #expect(active3b.status == .working)
        #expect(active3b.inputRequests.isEmpty)
        #expect(active3b.statusMessage == "reconcile-only")

        // 4. Active-task requestInput failure records removedInputKeys, expireNow clears non-empty
        //    removedInputKeys, and expiring while requestInput persist is in flight does not leak.
        let rec4a = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        await store.onNextCAS { updated, _ in
            guard updated.id == rec4a.id, updated.inputRequests["ephemeral"] != nil else { return }
            throw TransientStoreError()
        }
        await #expect(throws: TransientStoreError.self) {
            _ = try await manager.requestInput(rec4a.id, ["ephemeral": .elicitation(message: "Ephemeral?")])
        }
        #expect(await manager.removedInputKeyCount(rec4a.id) == 1)
        await manager.expireNow(rec4a.id)
        #expect(await manager.removedInputKeyCount(rec4a.id) == 0)

        // Active-task requestInput failure followed by a live write prunes any partially persisted key.
        let rec4b = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        await store.onNextCAS { updated, _ in
            guard updated.id == rec4b.id, updated.inputRequests["partial"] != nil else { return }
            // Simulate a store that persisted the write before returning an error.
            try await store.update(updated)
            throw TransientStoreError()
        }
        await #expect(throws: TransientStoreError.self) {
            _ = try await manager.requestInput(rec4b.id, ["partial": .elicitation(message: "Partial?")])
        }
        #expect(await manager.removedInputKeyCount(rec4b.id) == 1)
        _ = try #require(try await store.record(id: rec4b.id)?.inputRequests["partial"])
        await manager.setStatusMessage(rec4b.id, "prune-partial")
        let stored4b = try #require(try await store.record(id: rec4b.id))
        #expect(stored4b.status == .working)
        #expect(stored4b.inputRequests.isEmpty)
        #expect(stored4b.statusMessage == "prune-partial")
        #expect(await manager.removedInputKeyCount(rec4b.id) == 0)

        let rec4 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let (req4Entered, signalReq4Entered) = AsyncStream<Void>.makeStream()
        let (req4Release, signalReq4Release) = AsyncStream<Void>.makeStream()
        defer { signalReq4Release.finish() }
        await store.onNextCAS { updated, _ in
            guard updated.id == rec4.id, updated.inputRequests["late"] != nil else {
                Issue.record("Unexpected CAS for rec4 late: \(updated.id) \(updated.inputRequests.keys)")
                signalReq4Entered.finish()
                return
            }
            signalReq4Entered.yield()
            signalReq4Entered.finish()
            for await _ in req4Release { break }
            throw TransientStoreError()
        }
        let reqTask4 = Task {
            try await manager.requestInput(rec4.id, ["late": .elicitation(message: "Late?")])
        }
        for await _ in req4Entered { break }
        await manager.expireNow(rec4.id)
        signalReq4Release.yield()
        signalReq4Release.finish()
        await #expect(throws: TransientStoreError.self) { _ = try await reqTask4.value }
        #expect(await manager.removedInputKeyCount(rec4.id) == 0)

        // 4c. Exhausted CAS conflict on requestInput records removedInputKeys on an active task
        //     and a follow-up non-terminal write clears the count back to 0.
        let rec4c = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        await store.setAlwaysConflict(true)
        do {
            _ = try await manager.requestInput(rec4c.id, ["conflicted": .elicitation(message: "Conflict?")])
            await store.setAlwaysConflict(false)
            Issue.record("Expected requestInput to throw internalError on CAS conflict")
        } catch let error as MCPError {
            await store.setAlwaysConflict(false)
            #expect(error.code == .internalError)
        } catch {
            await store.setAlwaysConflict(false)
            throw error
        }
        #expect(await manager.removedInputKeyCount(rec4c.id) == 1)
        await manager.setStatusMessage(rec4c.id, "after-conflict")
        let stored4c = try #require(try await store.record(id: rec4c.id))
        #expect(stored4c.status == .working)
        #expect(stored4c.inputRequests.isEmpty)
        #expect(stored4c.statusMessage == "after-conflict")
        #expect(await manager.removedInputKeyCount(rec4c.id) == 0)

        // 5. Partial subtraction in clearPersistedRemovedInputKeys: when a newer removal fails
        //    while an earlier pruning write is in flight, completing the earlier write subtracts
        //    only its captured dead snapshot and keeps the newer dead key until a follow-up write.
        let rec5 = try #require(
            try await manager.create(
                context: context, method: CallTool.name, protocolVersion: Version.v2026_07_28,
                requestedTTL: nil, ttl: .seconds(60), pollInterval: nil))
        let reqTask5a = Task {
            try await manager.requestInput(rec5.id, ["a": .elicitation(message: "A?")])
        }
        let reqTask5b = Task {
            try await manager.requestInput(rec5.id, ["b": .elicitation(message: "B?")])
        }
        defer {
            reqTask5a.cancel()
            reqTask5b.cancel()
        }
        let wait5Deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < wait5Deadline {
            if let stored = try await store.record(id: rec5.id),
                stored.inputRequests.keys.contains("a"),
                stored.inputRequests.keys.contains("b")
            {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let beforeFail5 = try #require(try await store.record(id: rec5.id))
        try #require(Set(beforeFail5.inputRequests.keys) == ["a", "b"])

        // Fail removal of "a" so store keeps "a" and removedInputKeys holds {"a"}.
        await store.onNextCAS { updated, _ in
            guard updated.id == rec5.id, updated.inputRequests["a"] == nil else {
                Issue.record("Unexpected CAS for rec5 fail a: \(updated.id) \(updated.inputRequests.keys)")
                return
            }
            throw TransientStoreError()
        }
        await manager.failInput(rec5.id, ["a"], .invalidRequest("fail-a"))
        await #expect(throws: MCPError.self) { _ = try await reqTask5a.value }
        _ = try #require(try await store.record(id: rec5.id)?.inputRequests["a"])
        #expect(await manager.removedInputKeyCount(rec5.id) == 1)

        // Start a pruning setStatusMessage that captures dead = {"a"}. Its first CAS misses
        // because store still has "a"; pause on its retry attempt right before it succeeds.
        let (msg5Entered, signalMsg5Entered) = AsyncStream<Void>.makeStream()
        let (msg5Release, signalMsg5Release) = AsyncStream<Void>.makeStream()
        defer { signalMsg5Release.finish() }
        await store.onNextCAS { updated, _ in
            guard updated.id == rec5.id, updated.statusMessage == "prune-a" else {
                Issue.record("Unexpected initial CAS for rec5 prune-a: \(updated.id) \(String(describing: updated.statusMessage))")
                signalMsg5Entered.finish()
                return
            }
        }
        await store.onNextCAS { updated, _ in
            guard updated.id == rec5.id, updated.statusMessage == "prune-a" else {
                Issue.record("Unexpected retry CAS for rec5 prune-a: \(updated.id) \(String(describing: updated.statusMessage))")
                signalMsg5Entered.finish()
                return
            }
            signalMsg5Entered.yield()
            signalMsg5Entered.finish()
            for await _ in msg5Release { break }
        }
        let msgTask5 = Task { await manager.setStatusMessage(rec5.id, "prune-a") }
        for await _ in msg5Entered { break }

        // While msgTask5 is paused, fail "b" with a failing persist so removedInputKeys holds {"a", "b"}.
        await store.onNextCAS { updated, _ in
            guard updated.id == rec5.id, updated.inputRequests.isEmpty else {
                Issue.record("Unexpected CAS for rec5 fail b: \(updated.id) \(updated.inputRequests.keys)")
                return
            }
            throw TransientStoreError()
        }
        let failTask5b = Task { await manager.failInput(rec5.id, ["b"], .invalidRequest("fail-b")) }
        await #expect(throws: MCPError.self) { _ = try await reqTask5b.value }
        #expect(await manager.removedInputKeyCount(rec5.id) == 2)

        // Release msgTask5: it prunes "a" and subtracts only {"a"}, retaining "b" in removedInputKeys.
        signalMsg5Release.yield()
        signalMsg5Release.finish()
        await msgTask5.value
        await failTask5b.value

        #expect(await manager.removedInputKeyCount(rec5.id) == 1)
        _ = try #require(try await store.record(id: rec5.id)?.inputRequests["b"])
        #expect(try await store.record(id: rec5.id)?.inputRequests["a"] == nil)

        // A follow-up write now prunes the retained "b" from the store and brings the count to 0.
        await manager.setStatusMessage(rec5.id, "prune-b")
        let active5 = try #require(try await manager.record(id: rec5.id))
        let stored5 = try #require(try await store.record(id: rec5.id))
        #expect(active5.status == .working)
        #expect(active5.inputRequests.isEmpty)
        #expect(active5.statusMessage == "prune-b")
        #expect(stored5.status == .working)
        #expect(stored5.inputRequests.isEmpty)
        #expect(stored5.statusMessage == "prune-b")
        #expect(await manager.removedInputKeyCount(rec5.id) == 0)
    }

    @Test("Server serveTaskPayload preserves input on submit conflict and serveCancelTask errors on cancel conflict")
    func serverServeTaskPayloadAndCancelConflictHandling() async throws {
        // 1. T7: Over 2025-11-25, when manager.submit hits .conflict inside tasks/result,
        // Server must release input and return an internal error instead of calling failInput,
        // so a follow-up tasks/result can complete the task.
        let store = HookedTaskStore()
        let manager = TaskManager(store: store, configuration: .init(pollInterval: .milliseconds(10)))
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.serveTasks(with: manager)
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [Tool(name: "ask", description: nil, inputSchema: [:], execution: .init(taskSupport: .required))])
        }
        await server.setHandler(for: CallTool.self) { _, context in
            try await context.runAsTask { task in
                let reply = try await task.requestElicitation(
                    message: "Name?", requestedSchema: .init())
                return .init(content: [.text(reply.content?["name"]?.stringValue ?? "none")])
            }
        }

        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(
            info: .init(name: "c", version: "1"),
            capabilities: .init(elicitation: .init()),
            configuration: .init(protocolMode: .handshake, tasks: .init()))
        actor Attempt {
            var count = 0
            func next() -> Int {
                count += 1
                return count
            }
        }
        let attempt = Attempt()
        await client.setElicitationHandler { _, _ in
            let n = await attempt.next()
            if n == 1 {
                // Force manager.submit's CAS to conflict after the client replies.
                await store.setAlwaysConflict(true)
            }
            return .init(action: .accept, content: ["name": .string("attempt-\(n)")])
        }
        try await client.connect(transport: clientTransport)
        _ = try await client.listTools()
        defer { Task { await client.disconnect(); await server.stop() } }

        let started = try await client.startToolCall(name: "ask")
        let taskID = try #require(try await started.value.task?.taskID)
        let waitInputDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < waitInputDeadline {
            if let rec = try await store.record(id: taskID), rec.status == .inputRequired { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        do {
            _ = try await client.send(GetTaskPayload.request(.init(taskID: taskID))).value
            Issue.record("Expected tasks/result to fail with internalError on submit CAS conflict")
        } catch let error as MCPError {
            #expect(error.code == .internalError)
        }
        await store.setAlwaysConflict(false)

        // Task must STILL be waiting for input (not failed by failInput!).
        let stillWaiting = try #require(try await manager.record(id: taskID))
        #expect(stillWaiting.status == .inputRequired)

        let retried = try await client.send(GetTaskPayload.request(.init(taskID: taskID))).value
        let decodedResult = try JSONDecoder().decode(
            CallTool.Result.self, from: JSONEncoder().encode(retried))
        #expect(text(decodedResult) == "attempt-2")

        // 2. T10: tasks/cancel returns JSON-RPC -32603 on CAS conflict in both v1 (2025-11-25) and v2 (2026-07-28).
        let v1Task = try await client.startToolCall(name: "ask")
        let v1ID = try #require(try await v1Task.value.task?.taskID)
        let v1Deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < v1Deadline {
            if let rec = try await store.record(id: v1ID), rec.status == .inputRequired { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await store.setAlwaysConflict(true)
        do {
            _ = try await client.send(CancelTask.request(.init(taskID: v1ID))).value
            Issue.record("Expected v1 tasks/cancel to fail on CAS conflict")
        } catch let error as MCPError {
            #expect(error.code == .internalError)
        }
        await store.setAlwaysConflict(false)
        _ = try await client.send(CancelTask.request(.init(taskID: v1ID))).value

        // v2 (2026-07-28)
        let storeV2 = HookedTaskStore()
        let managerV2 = TaskManager(store: storeV2)
        let serverV2 = Server(info: .init(name: "s2", version: "1"), capabilities: .init(tools: .init()))
        await serverV2.serveTasks(with: managerV2)
        let recordV2 = try #require(
            try await managerV2.create(
                context: Server.HandlerContext(requestID: 1, method: CallTool.name),
                method: CallTool.name,
                protocolVersion: Version.v2026_07_28,
                requestedTTL: nil,
                ttl: .seconds(60),
                pollInterval: nil))
        let (ct2, st2) = InMemoryTransport.makePair()
        try await serverV2.start(transport: st2)
        let clientV2 = Client(
            info: .init(name: "c2", version: "1"),
            configuration: .init(protocolMode: .stateless(version: Version.v2026_07_28), tasks: .init()))
        try await clientV2.connect(transport: ct2)
        defer { Task { await clientV2.disconnect(); await serverV2.stop() } }

        await storeV2.setAlwaysConflict(true)
        do {
            _ = try await clientV2.send(CancelTask.request(.init(taskID: recordV2.id))).value
            Issue.record("Expected v2 tasks/cancel to fail on CAS conflict")
        } catch let error as MCPError {
            #expect(error.code == .internalError)
        }
        await storeV2.setAlwaysConflict(false)
        _ = try await clientV2.send(CancelTask.request(.init(taskID: recordV2.id))).value
        #expect(try await storeV2.record(id: recordV2.id)?.status == .cancelled)
    }
}

/// Fails the next send of a method once armed, as a dropped connection does.
private actor FlakyTransport: TransportWrapper {
    nonisolated let wrapped: any Transport
    private var failing: String?
    /// Every message sent, as JSON text.
    private(set) var sent: [String] = []

    init(_ wrapped: any Transport) { self.wrapped = wrapped }

    func failNext(_ method: String) { failing = method }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        sent.append(String(decoding: data, as: UTF8.self))
        if let failing, (try? JSONDecoder().decode(Value.self, from: data))?.objectValue?["method"] == .string(failing) {
            self.failing = nil
            throw MCPError.transportError(POSIXError(.ECONNRESET))
        }
        try await wrapped.send(data, options: options)
    }
}

@Suite("Client task edges")
struct ClientTaskEdgeTests {
    @Test("A transport error while polling leaves the task running")
    func transportErrorKeepsTask() async throws {
        let manager = TaskManager(configuration: .init(pollInterval: .milliseconds(10)))
        let server = await makeTaskServer(manager: manager)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let transport = FlakyTransport(clientTransport)
        let client = Client(
            info: .init(name: "c", version: "1"),
            configuration: .init(
                protocolMode: .stateless(version: Version.v2026_07_28), tasks: .init(minimumPollInterval: .milliseconds(5))))
        try await client.connect(transport: transport)
        defer { Task { await client.disconnect(); await server.stop() } }

        let task = try #require(try await client.startToolCall(name: "slow", arguments: ["seconds": 1]).value.task)
        await transport.failNext(GetTask.name)
        do {
            _ = try await client.taskHandle(for: task).result()
            Issue.record("Expected the poll to fail")
        } catch MCPError.transportError {}
        // Without the fix, the client cancels the task, and this throws TaskCancelledError.
        #expect(text(try await client.taskHandle(id: task.taskID).result()) == "task")
        #expect(try await manager.record(id: task.taskID)?.status == .completed)
    }
    @Test("A task created already finished is read with tasks/get for its outcome")
    func createdFinished() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let stamp = Date()
        await server.setHandler(for: GetTask.self) { params, _ in
            var task = TaskSnapshot(
                taskID: params.taskID, status: params.taskID == "done" ? .completed : .failed, createdAt: stamp,
                lastUpdatedAt: stamp)
            if params.taskID == "done" {
                task.result = try Value(encoding: CallTool.Result(content: [.text("stored")]))
            } else {
                task.error = .invalidParams("bad input")
            }
            return task
        }
        await server.serveTasks()
        await server.setHandler(for: CallTool.self) { params, _ in
            .creating(
                TaskSnapshot(
                    taskID: params.name, status: params.name == "done" ? .completed : .failed, createdAt: stamp,
                    lastUpdatedAt: stamp))
        }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(
            info: .init(name: "c", version: "1"),
            configuration: .init(
                protocolMode: .stateless(version: Version.v2026_07_28), tasks: .init(minimumPollInterval: .milliseconds(5))))
        try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect(); await server.stop() } }

        #expect(text(try await client.callTool(name: "done")) == "stored")
        do {
            _ = try await client.callTool(name: "failed")
            Issue.record("Expected an error")
        } catch let error as MCPError {
            #expect(error.code == -32602)
        }
    }

    @Test("A tools/call that fails to send is no longer awaited")
    func failedSendForgetsToolCall() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        let initialize = Task {
            try await transport.waitForSentMessages()
            guard let sent = await transport.sentMessages.last,
                let request = try? JSONDecoder().decode(Request<Initialize>.self, from: Data(sent.utf8))
            else { return }
            try await transport.queue(
                response: Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake, capabilities: .init(tools: .init()),
                        serverInfo: .init(name: "s", version: "1"), instructions: nil)))
        }
        try await client.connect(transport: transport)
        initialize.cancel()
        defer { Task { await client.disconnect() } }

        await transport.setFailSend(true)
        await #expect(throws: MCPError.self) { try await client.callTool(name: "t") }
        #expect(await client.pendingToolCalls.isEmpty)
    }
}
