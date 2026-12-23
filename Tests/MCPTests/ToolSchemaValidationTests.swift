import Foundation
import Testing

@testable import MCP

/// A deliberately tiny engine for tests: `type`, `properties`, `required`, local `$ref`.
private struct TinyEngine: JSONSchemaEngine {
    struct Compiled: PreparedJSONSchema {
        let root: Value
        func validate(_ instance: Value) throws(JSONSchemaValidationError) -> JSONSchemaValidationResult {
            var issues: [JSONSchemaValidationResult.Issue] = []
            try check(instance, root, "", "", &issues, depth: 0)
            return .init(issues: issues)
        }
        func check(_ v: Value, _ s: Value, _ at: String, _ kw: String,
                   _ issues: inout [JSONSchemaValidationResult.Issue], depth: Int) throws(JSONSchemaValidationError) {
            guard depth < 32 else { throw JSONSchemaValidationError(.limitExceeded, "too deep") }
            guard let s = s.objectValue else { return }
            if let ref = s["$ref"]?.stringValue {
                let name = String(ref.dropFirst("#/$defs/".count))
                guard let target = root.objectValue?["$defs"]?.objectValue?[name] else {
                    throw JSONSchemaValidationError(.unresolvedReference, ref)
                }
                try check(v, target, at, kw + "/$ref", &issues, depth: depth + 1)
            }
            if let type = s["type"]?.stringValue {
                let ok: Bool = switch (type, v) {
                case ("object", .object), ("array", .array), ("string", .string), ("boolean", .bool),
                     ("integer", .int), ("number", .int), ("number", .double), ("null", .null): true
                default: false
                }
                if !ok { issues.append(.init(instanceLocation: at, keywordLocation: kw + "/type", message: "expected \(type)")) }
            }
            if let object = v.objectValue {
                for case .string(let key) in s["required"]?.arrayValue ?? [] where object[key] == nil {
                    issues.append(.init(instanceLocation: at, keywordLocation: kw + "/required", message: "missing \(key)"))
                }
                for (key, sub) in s["properties"]?.objectValue ?? [:] {
                    if let child = object[key] {
                        try check(child, sub, at + "/" + key, kw + "/properties/" + key, &issues, depth: depth + 1)
                    }
                }
            }
        }
    }
    func compile(_ schema: Value) throws(JSONSchemaValidationError) -> any PreparedJSONSchema {
        if let dialect = schema.objectValue?["$schema"]?.stringValue,
            dialect != "https://json-schema.org/draft/2020-12/schema"
        {
            throw JSONSchemaValidationError(.unsupportedDialect, dialect)
        }
        return Compiled(root: schema)
    }
}

/// An engine whose checks cannot finish, or that reports many issues with hostile text.
private struct ScriptedEngine: JSONSchemaEngine {
    enum Mode: Sendable { case throwing, manyIssues }
    let mode: Mode
    struct Prepared: PreparedJSONSchema {
        let mode: Mode
        func validate(_ instance: Value) throws(JSONSchemaValidationError) -> JSONSchemaValidationResult {
            switch mode {
            case .throwing:
                throw JSONSchemaValidationError(.limitExceeded, "budget spent on \(instance)")
            case .manyIssues:
                return .init(issues: (1...7).map {
                    .init(instanceLocation: "/\($0)", keywordLocation: "/k", message: "bad\u{0}\u{1B}[31m \(String(repeating: "x", count: 300))")
                })
            }
        }
    }
    func compile(_ schema: Value) throws(JSONSchemaValidationError) -> any PreparedJSONSchema { Prepared(mode: mode) }
}

private let addTool = Tool(
    name: "add",
    inputSchema: ["type": "object", "properties": ["a": ["type": "integer"], "b": ["type": "integer"]], "required": ["a", "b"]],
    outputSchema: ["type": "object", "properties": ["sum": ["type": "integer"]], "required": ["sum"]])

private func call(_ server: Server, _ name: String, _ args: [String: Value]) async throws -> CallTool.Result {
    try await server.callRegisteredTool(.init(name: name, arguments: args), context: .init(requestID: 1, method: CallTool.name))
}

@Suite("Tool schema validation")
struct ToolSchemaValidationTests {
    @Test func validCallPasses() async throws {
        let server = Server(name: "s", version: "1", schemaValidator: TinyEngine())
        await server.addTool(addTool) { args, _ in
            .structured(["sum": .int((args["a"]?.intValue ?? 0) + (args["b"]?.intValue ?? 0))])
        }
        let result = try await call(server, "add", ["a": 1, "b": 2])
        #expect(!result.isError)
        #expect(result.structuredContent == ["sum": 3])
    }

    @Test func invalidArgumentsBecomeToolErrorAndHandlerDoesNotRun() async throws {
        let server = Server(name: "s", version: "1", schemaValidator: TinyEngine())
        let ran = Locked(false)
        await server.addTool(addTool) { _, _ in ran.withLock { $0 = true }; return .structured(["sum": 0]) }
        let result = try await call(server, "add", ["a": "x"])
        #expect(result.content == [.text("Invalid arguments for tool 'add': /: missing b; /a: expected integer")])
        #expect(ran.withLock { $0 } == false)
    }

    @Test func typedOverloadValidatesBeforeDecoding() async throws {
        struct Args: Decodable, Sendable { let a: Int; let b: Int }
        struct Out: Encodable, Sendable { let sum: Int }
        let server = Server(name: "s", version: "1", schemaValidator: TinyEngine())
        await server.addTool(addTool, arguments: Args.self, output: Out.self) { a, _ in Out(sum: a.a + a.b) }
        let bad = try await call(server, "add", ["a": 1])
        #expect(bad.isError)
        let good = try await call(server, "add", ["a": 1, "b": 1])
        #expect(good.structuredContent == ["sum": 2])
    }

    @Test func badOutputIsAnInternalErrorWithAGenericMessage() async throws {
        let server = Server(name: "s", version: "1", schemaValidator: TinyEngine())
        await server.addTool(addTool) { _, _ in .structured(["sum": "three"]) }
        await #expect(throws: MCPError.internalError("Tool result does not match its output schema")) {
            try await call(server, "add", ["a": 1, "b": 2])
        }
        await server.addTool(addTool) { _, _ in .text("no structured content") }
        await #expect(throws: MCPError.self) { try await call(server, "add", ["a": 1, "b": 2]) }
        // A tool error is the tool's own verdict and passes through unchecked.
        await server.addTool(addTool) { _, _ in .error("tool failed") }
        let toolError = try await call(server, "add", ["a": 1, "b": 2])
        #expect(toolError.content == [.text("tool failed")])
    }

    @Test func unusableSchemaFailsClosedWithInternalError() async throws {
        let server = Server(name: "s", version: "1", schemaValidator: TinyEngine())
        let ran = Locked(false)
        let remote = Tool(name: "remote", inputSchema: ["$ref": "https://example.com/schema.json"])
        await server.addTool(remote) { _, _ in ran.withLock { $0 = true }; return .text("must not run") }
        await #expect(throws: MCPError.internalError("Tool schema cannot be used")) { try await call(server, "remote", [:]) }
        let draft7 = Tool(name: "d7", inputSchema: ["$schema": "http://json-schema.org/draft-07/schema#", "type": "object"])
        await server.addTool(draft7) { _, _ in ran.withLock { $0 = true }; return .text("must not run") }
        await #expect(throws: MCPError.self) { try await call(server, "d7", [:]) }
        let output = Tool(name: "t", outputSchema: ["$ref": "https://example.com/out.json"])
        await server.addTool(output) { _, _ in ran.withLock { $0 = true }; return .structured(["a": 1]) }
        await #expect(throws: MCPError.self) { try await call(server, "t", [:]) }
        #expect(ran.withLock { $0 } == false)
    }

    @Test func sdkRefusesOnlyReferencesThatWouldNeedFetching() throws {
        func refused(_ schema: Value) -> Bool {
            do { try SchemaPrecheck.check(schema); return false } catch { return error.reason == .unresolvedReference }
        }
        #expect(refused(["properties": ["a": ["$ref": "http://169.254.169.254/x"]]]))
        #expect(refused(["$dynamicRef": "file:///etc/passwd"]))
        #expect(refused(["allOf": [["$ref": "HTTPS://example.com/x"]]]))
        // Data and unknown keywords are not schema positions.
        for keyword in ["const", "default", "x-extension"] {
            #expect(!refused([keyword: ["$ref": "https://example.com/x"]]))
        }
        #expect(!refused(["enum": [["$ref": "https://example.com/x"]]]))
        #expect(!refused(["examples": [["$ref": "https://example.com/x"]]]))
        // A reference to an $id declared in the document resolves offline.
        #expect(!refused(["$defs": ["a": ["$id": "https://example.com/a", "type": "string"]], "$ref": "https://example.com/a"]))
        // Relative references resolve against the nearest enclosing $id.
        let nested: Value = [
            "$id": "https://example.com/root/",
            "$defs": [
                "b": ["$id": "b.json", "$defs": ["c": ["$id": "c.json"]], "$ref": "c.json#/type"]
            ],
            "$ref": "b.json",
        ]
        #expect(!refused(nested))
        // The prototype's first check compared raw $id strings and refused this one.
        #expect(!refused(["$id": "https://example.com/root/", "$defs": ["b": ["$id": "b.json"]], "$ref": "https://example.com/root/b.json"]))
        #expect(refused(["$id": "https://example.com/root/", "$ref": "other.json"]))
        // A pointer reference makes its target a schema, even under data or unknown keywords.
        #expect(refused(["const": ["$ref": "https://example.com/x"], "$ref": "#/const"]))
        #expect(refused(["x-hidden": ["a": ["$ref": "https://example.com/x"]], "allOf": [["$ref": "#/x-hidden/a"]]]))
        #expect(refused(["default": ["$ref": "https://example.com/x"], "$ref": "#%2Fdefault"]))
        #expect(refused(["$id": "https://example.com/root", "examples": [["$ref": "http://evil.test/"]], "$ref": "https://example.com/root#/examples/0"]))
        // A pointer into another resource resolves relative references against that resource.
        #expect(refused([
            "$defs": ["b": ["$id": "https://example.com/b/", "const": ["$ref": "evil.json"]]],
            "$ref": "#/$defs/b/const",
        ]))
        // Older dialects' subschema keywords are checked too.
        #expect(refused(["dependencies": ["a": ["$ref": "https://example.com/x"]]]))
        #expect(refused(["additionalItems": ["$ref": "https://example.com/x"]]))
        #expect(!refused(["dependencies": ["a": ["b", "c"]]]))
        // Spellings Foundation cannot parse are still checked.
        #expect(refused(["$ref": "https://example.com/a b"]))
        #expect(refused(["$id": "https://example.com/root/", "$ref": "a b.json"]))
        // Scheme and host compare case-insensitively.
        #expect(!refused(["$defs": ["a": ["$id": "https://Example.COM/a"]], "$ref": "HTTPS://example.com/a"]))
        // The 2020-12 meta-schemas are bundled by engines, not fetched.
        #expect(!refused(["$ref": "https://json-schema.org/draft/2020-12/schema"]))
        // Self-referencing pointers terminate.
        #expect(!refused(["$defs": ["a": ["$ref": "#/$defs/a"]], "$ref": "#/$defs/a"]))
        // Without a base, or with a non-fetching scheme, resolution is the engine's job.
        #expect(!refused(["$ref": "other.json"]))
        #expect(!refused(["$ref": "urn:example:missing"]))
        #expect(!refused(["$ref": "#/$defs/missing"]))
        var deep: Value = ["type": "string"]
        for _ in 0..<70 { deep = ["items": deep] }
        #expect(throws: JSONSchemaValidationError.self) { try SchemaPrecheck.check(deep) }
    }

    @Test func withoutValidatorNothingChanges() async throws {
        let server = Server(name: "s", version: "1")
        await server.addTool(addTool) { _, _ in .structured(["sum": "three"]) }
        let result = try await call(server, "add", ["a": "x"])
        #expect(!result.isError)
    }

    @Test func taskResultIsCheckedWhenTheTaskFinishes() async throws {
        let server = Server(info: .init(name: "s", version: "1"), schemaValidator: TinyEngine())
        await server.serveTasks()
        var tool = addTool
        tool.execution = .taskRequired
        await server.addTool(tool) { args, context in
            let a = args["a"]?.intValue ?? 0
            return try await context.runAsTask { _ in a == 0 ? .structured(["sum": "three"]) : .structured(["sum": 3]) }
        }
        let (ct, st) = InMemoryTransport.makePair()
        try await server.start(transport: st)
        let client = Client(
            info: .init(name: "c", version: "1"),
            configuration: .init(
                protocolMode: .stateless(version: Version.v2026_07_28),
                tasks: .init(minimumPollInterval: .milliseconds(5))))
        try await client.connect(transport: ct)
        defer { Task { await client.disconnect(); await server.stop() } }
        // A conforming result passes, so the failure below comes from the check.
        guard case .task(let good) = try await client.submitToolCall(name: "add", arguments: ["a": 1, "b": 2]) else {
            Issue.record("expected a task")
            return
        }
        #expect(try await good.result().structuredContent == ["sum": 3])
        guard case .task(let bad) = try await client.submitToolCall(name: "add", arguments: ["a": 0, "b": 2]) else {
            Issue.record("expected a task")
            return
        }
        do {
            _ = try await bad.result()
            Issue.record("expected the task to fail")
        } catch let error as MCPError {
            #expect(error.code == -32603)
        }
    }

    @Test func engineFailureFailsClosed() async throws {
        let server = Server(name: "s", version: "1", schemaValidator: ScriptedEngine(mode: .throwing))
        let ran = Locked(false)
        await server.addTool(addTool) { _, _ in ran.withLock { $0 = true }; return .structured(["sum": 3]) }
        // Arguments: a tool error naming only the reason, never the engine's message.
        let result = try await call(server, "add", ["a": 1, "b": 2])
        #expect(result.isError)
        #expect(result.content == [.text("The arguments of tool 'add' could not be validated (limitExceeded).")])
        #expect(ran.withLock { $0 } == false)
    }

    @Test func modelSeesAtMostFiveSanitizedIssues() async throws {
        let server = Server(name: "s", version: "1", schemaValidator: ScriptedEngine(mode: .manyIssues))
        await server.addTool(addTool) { _, _ in .structured(["sum": 3]) }
        let result = try await call(server, "add", ["a": 1, "b": 2])
        guard case .text(let message, _, _)? = result.content.first else {
            Issue.record("expected text, got \(result.content)")
            return
        }
        #expect(message.hasPrefix("Invalid arguments for tool 'add': /1: bad[31m x"))
        #expect(message.hasSuffix(" (2 more)"))
        #expect(message.components(separatedBy: "; ").count == 5)
        #expect(!message.unicodeScalars.contains { $0.value < 0x20 })
        #expect(message.count < 5 * 220 + 80)
    }

    @Test(arguments: [Client.ProtocolMode.handshake, .stateless(version: Version.v2026_07_28)])
    func clientSeesAToolErrorOrAGenericInternalError(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "s", version: "1", schemaValidator: TinyEngine())
        await server.addTool(addTool) { args, _ in
            // Answers with the wrong type whenever a is 0, to break the output schema.
            args["a"]?.intValue == 0 ? .structured(["sum": "secret-user-data"]) : .structured(["sum": 3])
        }
        let (ct, st) = InMemoryTransport.makePair()
        try await server.start(transport: st)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: mode))
        try await client.connect(transport: ct)
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(try await client.callTool(name: "add", arguments: ["a": 1, "b": 2]).structuredContent == ["sum": 3])
        #expect(try await client.callTool(name: "add", arguments: ["a": "x"]).isError)
        do {
            _ = try await client.callTool(name: "add", arguments: ["a": 0, "b": 2])
            Issue.record("expected -32603")
        } catch let error as MCPError {
            #expect(error.code == -32603)
            #expect(!"\(error)".contains("secret-user-data"))
            #expect(!"\(error)".contains("sum"))
        }
    }

    @Test func releasedInitializersKeepTheirSignatures() {
        // schemaValidator: arrives through new overloads; the released signatures stay.
        let byName: (String, String, String?, Server.Capabilities?, Server.Configuration, RequestStateProtection, Server.AdmissionCheck?) -> Server =
            Server.init(name:version:instructions:capabilities:configuration:requestStateProtection:admissionCheck:)
        let byInfo: (Implementation, String?, Server.Capabilities?, Server.Configuration, RequestStateProtection, Server.AdmissionCheck?) -> Server =
            Server.init(info:instructions:capabilities:configuration:requestStateProtection:admissionCheck:)
        #expect(byName("s", "1", nil, nil, .default, .ephemeral(), nil).schemaValidator == nil)
        #expect(byInfo(.init(name: "s", version: "1"), nil, nil, .default, .ephemeral(), nil).schemaValidator == nil)
    }
}
