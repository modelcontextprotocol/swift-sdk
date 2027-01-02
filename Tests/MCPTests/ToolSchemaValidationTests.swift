import Foundation
import Logging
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
    enum Mode: Sendable {
        /// Every check throws with this reason.
        case throwing(JSONSchemaValidationError.Reason)
        /// Checks against the output schema (the one that mentions `sum`) throw; others pass.
        case throwingOnOutput
        case manyIssues
        /// Checks against the output schema report twelve issues whose instance locations
        /// and messages carry the result's data; others pass.
        case leakyOutputIssues
    }
    let mode: Mode
    struct Prepared: PreparedJSONSchema {
        let mode: Mode
        let isOutput: Bool
        func validate(_ instance: Value) throws(JSONSchemaValidationError) -> JSONSchemaValidationResult {
            switch mode {
            case .throwing(let reason):
                throw JSONSchemaValidationError(reason, "engine detail quoting \(instance)")
            case .throwingOnOutput:
                if isOutput { throw JSONSchemaValidationError(.invalidSchema, "engine detail quoting \(instance)") }
                return .valid
            case .leakyOutputIssues:
                guard isOutput else { return .valid }
                // Eleven distinct keyword locations, one repeated, one with an escape sequence.
                let keywords = ["/properties/sum/type", "/properties/sum/type", "/k\u{1B}[31m"] + (1...9).map { "/allOf/\($0)" }
                return .init(issues: keywords.map {
                    .init(instanceLocation: "/secret-user-key", keywordLocation: $0, message: "quotes secret-user-value")
                })
            case .manyIssues:
                return .init(issues: (1...7).map {
                    .init(
                        instanceLocation: "/\($0)", keywordLocation: "/k",
                        message: "bad\u{0}\u{1B}[31m\u{85}\u{202E}\u{2066}\u{200F}\u{2028}\u{2029} \(String(repeating: "x", count: 300))")
                })
            }
        }
    }
    func compile(_ schema: Value) throws(JSONSchemaValidationError) -> any PreparedJSONSchema {
        Prepared(mode: mode, isOutput: schema.objectValue?["properties"]?.objectValue?["sum"] != nil)
    }
}

private let addTool = Tool(
    name: "add",
    inputSchema: ["type": "object", "properties": ["a": ["type": "integer"], "b": ["type": "integer"]], "required": ["a", "b"]],
    outputSchema: ["type": "object", "properties": ["sum": ["type": "integer"]], "required": ["sum"]])

private func call(_ server: Server, _ name: String, _ args: [String: Value]) async throws -> CallTool.Result {
    try await server.callRegisteredTool(.init(name: name, arguments: args), context: .init(requestID: 1, method: CallTool.name))
}

@Suite("Tool schema validation", .timeLimit(.minutes(2)))
struct ToolSchemaValidationTests {
    @Test("Valid arguments and a conforming result pass")
    func validCallPasses() async throws {
        let server = Server(name: "s", version: "1", schemaEngine: TinyEngine())
        await server.addTool(addTool) { args, _ in
            .structured(["sum": .int((args["a"]?.intValue ?? 0) + (args["b"]?.intValue ?? 0))])
        }
        let result = try await call(server, "add", ["a": 1, "b": 2])
        #expect(!result.isError)
        #expect(result.structuredContent == ["sum": 3])
    }

    @Test("Invalid arguments become a tool error, and the handler does not run")
    func invalidArgumentsBecomeToolErrorAndHandlerDoesNotRun() async throws {
        let server = Server(name: "s", version: "1", schemaEngine: TinyEngine())
        let ran = Locked(false)
        await server.addTool(addTool) { _, _ in ran.withLock { $0 = true }; return .structured(["sum": 0]) }
        let result = try await call(server, "add", ["a": "x"])
        #expect(result.content == [.text("Invalid arguments for tool 'add': /: missing b; /a: expected integer")])
        #expect(ran.withLock { $0 } == false)
    }

    @Test("The typed overload validates before decoding")
    func typedOverloadValidatesBeforeDecoding() async throws {
        struct Args: Decodable, Sendable { let a: Int; let b: Int }
        struct Out: Encodable, Sendable { let sum: Int }
        let server = Server(name: "s", version: "1", schemaEngine: TinyEngine())
        await server.addTool(addTool, arguments: Args.self, output: Out.self) { a, _ in Out(sum: a.a + a.b) }
        let bad = try await call(server, "add", ["a": 1])
        #expect(bad.isError)
        let good = try await call(server, "add", ["a": 1, "b": 1])
        #expect(good.structuredContent == ["sum": 2])
    }

    @Test("A nonconforming result is a -32603 with a generic message")
    func badOutputIsAnInternalErrorWithAGenericMessage() async throws {
        let server = Server(name: "s", version: "1", schemaEngine: TinyEngine())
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

    @Test("An unusable schema fails closed with -32603")
    func unusableSchemaFailsClosedWithInternalError() async throws {
        let server = Server(name: "s", version: "1", schemaEngine: TinyEngine())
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

    private func refused(_ schema: Value) -> Bool {
        do { try SchemaPrecheck.check(schema); return false } catch { return error.reason == .unresolvedReference }
    }

    @Test("Only a real base can establish a network resource")
    func resourceIdentityRequiresARealBase() throws {
        for keyword in ["$ref", "$dynamicRef"] {
            #expect(refused([
                "$defs": ["a": ["$id": "//example.invalid/a"]],
                keyword: "https://example.invalid/a",
            ]))
            #expect(refused([
                "$id": "//example.invalid/root/",
                "$defs": ["a": ["$id": "a"]],
                keyword: "https://example.invalid/root/a",
            ]))
            #expect(refused([
                "$id": "local", "$defs": ["a": ["$id": "//example.invalid/root/", keyword: "child"]],
            ]))
            // With a real base the resource inherits a known scheme (RFC 3986 section 5.2).
            try SchemaPrecheck.check([
                "$id": "https://example.invalid/root",
                "$defs": ["a": ["$id": "//example.invalid/a"]],
                keyword: "https://example.invalid/a",
            ])
        }
    }

    @Test("The bundled 2020-12 documents match exactly apart from scheme, host and fragment")
    func bundledMetaSchemas() throws {
        let base = "https://json-schema.org/draft/2020-12/"
        for name in [
            "schema", "meta/core", "meta/applicator", "meta/unevaluated", "meta/validation",
            "meta/meta-data", "meta/format-annotation", "meta/format-assertion", "meta/content",
        ] {
            try SchemaPrecheck.check(["$ref": .string(base + name)])
        }
        try SchemaPrecheck.check(["$ref": "HTTPS://JSON-SCHEMA.ORG/draft/2020-12/schema#meta"])
        for name in ["other", "../other", "SCHEMA", "schema?query", "meta/core/"] {
            #expect(refused(["$ref": .string(base + name)]))
        }
        #expect(refused(["$ref": " \tHTTPS://example.invalid/schema "]))
        #expect(refused(["$dynamicRef": "\u{1F}//example.invalid/schema\n"]))
    }

    @Test("An $id may end in an empty fragment but cannot declare a resource with a nonempty one")
    func resourceIdentifiersWithFragments() throws {
        for keyword in ["$ref", "$dynamicRef"] {
            #expect(refused([
                "$defs": ["a": ["$id": "https://example.invalid/a#name"]],
                keyword: "https://example.invalid/a",
            ]))
            #expect(refused([
                "$id": "https://example.invalid/root",
                "$defs": ["a": ["$id": "a#name"]],
                keyword: "a",
            ]))
            #expect(refused([
                "$id": "https://example.invalid/root/#name",
                "$defs": ["a": ["$id": "a"]],
                keyword: "https://example.invalid/root/a",
            ]))
            try SchemaPrecheck.check([
                "$id": "https://example.invalid/root#",
                "$defs": ["a": ["$id": "a#"]],
                keyword: "https://example.invalid/a",
            ])
        }
    }

    @Test("A padded reference cannot match a bundled document or a declared network resource")
    func paddedReferences() throws {
        for keyword in ["$ref", "$dynamicRef"] {
            #expect(refused([keyword: " https://json-schema.org/draft/2020-12/schema"]))
            #expect(refused([
                "$id": "https://example.invalid/root",
                keyword: "https://example.invalid/root\u{1F}",
            ]))
            #expect(refused([
                "$id": "https://example.invalid/root",
                "$defs": ["a": ["$id": "a"]],
                keyword: "\ta",
            ]))
            // The same declared resource with no padding is resolved locally.
            try SchemaPrecheck.check([
                "$id": "https://example.invalid/root",
                "$defs": ["a": ["$id": "a"]],
                keyword: "a",
            ])
        }
    }

    @Test("An empty reference identifies its enclosing resource")
    func emptyReferenceUsesCurrentBase() throws {
        for reference in ["", "#"] {
            try SchemaPrecheck.check(["$id": "https://example.invalid/root", "$ref": .string(reference)])
            try SchemaPrecheck.check([
                "$id": "https://example.invalid/root",
                "$defs": ["a": ["$id": "relative", "$dynamicRef": .string(reference)]],
            ])
        }
    }

    @Test("The pre-check refuses only references that would need fetching")
    func sdkRefusesOnlyReferencesThatWouldNeedFetching() throws {
        // Strict both ways: a refusal must be for a reference, and an allowed schema
        // must pass without any error.
        func allowed(_ schema: Value, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(throws: Never.self, sourceLocation: sourceLocation) { try SchemaPrecheck.check(schema) }
        }
        #expect(refused(["properties": ["a": ["$ref": "http://169.254.169.254/x"]]]))
        #expect(refused(["$dynamicRef": "file:///etc/passwd"]))
        #expect(refused(["allOf": [["$ref": "HTTPS://example.com/x"]]]))
        // Data and unknown keywords are not schema positions.
        for keyword in ["const", "default", "x-extension"] {
            allowed([keyword: ["$ref": "https://example.com/x"]])
        }
        allowed(["enum": [["$ref": "https://example.com/x"]]])
        allowed(["examples": [["$ref": "https://example.com/x"]]])
        // A reference to an $id declared in the document resolves offline.
        allowed(["$defs": ["a": ["$id": "https://example.com/a", "type": "string"]], "$ref": "https://example.com/a"])
        // Relative references resolve against the nearest enclosing $id.
        let nested: Value = [
            "$id": "https://example.com/root/",
            "$defs": [
                "b": ["$id": "b.json", "$defs": ["c": ["$id": "c.json"]], "$ref": "c.json#/type"]
            ],
            "$ref": "b.json",
        ]
        allowed(nested)
        // The prototype's first check compared raw $id strings and refused this one.
        allowed(["$id": "https://example.com/root/", "$defs": ["b": ["$id": "b.json"]], "$ref": "https://example.com/root/b.json"])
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
        allowed(["dependencies": ["a": ["b", "c"]]])
        // Spellings Foundation cannot parse are still checked.
        #expect(refused(["$ref": "https://example.com/a b"]))
        #expect(refused(["$id": "https://example.com/root/", "$ref": "a b.json"]))
        // Scheme and host compare case-insensitively.
        allowed(["$defs": ["a": ["$id": "https://Example.COM/a"]], "$ref": "HTTPS://example.com/a"])
        // The 2020-12 meta-schemas are bundled by engines, not fetched.
        allowed(["$ref": "https://json-schema.org/draft/2020-12/schema"])
        // Self-referencing pointers terminate.
        allowed(["$defs": ["a": ["$ref": "#/$defs/a"]], "$ref": "#/$defs/a"])
        // Without a base, or with a non-fetching scheme, resolution is the engine's job.
        allowed(["$ref": "other.json"])
        allowed(["$ref": "urn:example:missing"])
        allowed(["$ref": "#/$defs/missing"])
        // A network-path reference without a base names a host: refused.
        #expect(refused(["$ref": "//169.254.169.254/x"]))
        #expect(refused(["allOf": [["$ref": "//evil.test/schema.json#/a"]]]))
        // A relative $id gives no absolute base, so a network-path reference still names a host.
        #expect(refused(["$id": "tool", "properties": ["a": ["$ref": "//evil.test/s"]]]))
        #expect(refused(["$defs": ["b": ["$id": "b.json", "$ref": "//evil.test/s"]]]))
        allowed(["$id": "tool", "$defs": ["a": ["type": "string"]], "properties": ["a": ["$ref": "#/$defs/a"]]])
        // Under an absolute base it resolves to that scheme and is checked as such.
        #expect(refused(["$id": "https://example.com/root", "$ref": "//evil.test/s"]))
        allowed(["$id": "urn:example:root", "$ref": "//evil.test/s"])
        // An $id under an older dialect's keyword, or under a pointer target, is no resource
        // a 2020-12 engine knows, so it cannot vouch for a network URI.
        #expect(refused(["definitions": ["a": ["$id": "https://evil.test/a"]], "$ref": "https://evil.test/a"]))
        #expect(refused(["dependencies": ["a": ["$id": "https://evil.test/a"]], "$ref": "https://evil.test/a"]))
        #expect(refused(["const": ["$id": "https://evil.test/a"], "allOf": [["$ref": "#/const"], ["$ref": "https://evil.test/a"]]]))
        allowed(["$defs": ["a": ["$id": "https://example.com/a"]], "$ref": "https://example.com/a"])
        // Depth: 64 levels pass, 65 are refused.
        func nesting(_ levels: Int) -> Value {
            var schema: Value = ["type": "string"]
            for _ in 0..<levels { schema = ["not": schema] }
            return schema
        }
        allowed(nesting(64))
        do throws(JSONSchemaValidationError) {
            try SchemaPrecheck.check(nesting(65))
            Issue.record("65 levels must be refused")
        } catch {
            #expect(error.reason == .limitExceeded)
        }
    }

    @Test("Without an engine nothing is checked")
    func withoutEngineNothingChanges() async throws {
        let server = Server(name: "s", version: "1")
        await server.addTool(addTool) { _, _ in .structured(["sum": "three"]) }
        let result = try await call(server, "add", ["a": "x"])
        #expect(!result.isError)
    }

    // 2025-11-25 tasks (task-augmented requests) and 2026-07-28 tasks (the extension).
    @Test(
        "A task's result is checked when the task finishes",
        arguments: [Client.ProtocolMode.handshake, .stateless(version: Version.v2026_07_28)])
    func taskResultIsCheckedWhenTheTaskFinishes(mode: Client.ProtocolMode) async throws {
        let server = Server(info: .init(name: "s", version: "1"), schemaEngine: TinyEngine())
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
                protocolMode: mode,
                tasks: .init(minimumPollInterval: .milliseconds(5))))
        try await client.connect(transport: ct)
        defer { Task { await client.disconnect(); await server.stop() } }
        // At 2025-11-25 the client augments the call with `task` from the listed tool.
        _ = try await client.listTools()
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

    @Test("A check the engine cannot finish fails closed")
    func engineFailureFailsClosed() async throws {
        let ran = Locked(false)
        // A spent budget on the arguments: a tool error naming only the reason, never the
        // engine's message, since smaller arguments could pass.
        let budget = Server(name: "s", version: "1", schemaEngine: ScriptedEngine(mode: .throwing(.limitExceeded)))
        await budget.addTool(addTool) { _, _ in ran.withLock { $0 = true }; return .structured(["sum": 3]) }
        let result = try await call(budget, "add", ["a": 1, "b": 2])
        #expect(result.isError)
        #expect(result.content == [.text("The arguments of tool 'add' could not be validated (limitExceeded).")])
        // Any other engine failure on the arguments is the schema's fault: -32603, no retry.
        let fault = Server(name: "s", version: "1", schemaEngine: ScriptedEngine(mode: .throwing(.unresolvedReference)))
        await fault.addTool(addTool) { _, _ in ran.withLock { $0 = true }; return .structured(["sum": 3]) }
        await #expect(throws: MCPError.internalError("Tool schema cannot be used")) { try await call(fault, "add", ["a": 1, "b": 2]) }
        #expect(ran.withLock { $0 } == false)
        // An engine failure on the result: -32603 after the handler ran.
        let output = Server(name: "s", version: "1", schemaEngine: ScriptedEngine(mode: .throwingOnOutput))
        await output.addTool(addTool) { _, _ in ran.withLock { $0 = true }; return .structured(["sum": 3]) }
        await #expect(throws: MCPError.internalError("Tool result does not match its output schema")) {
            try await call(output, "add", ["a": 1, "b": 2])
        }
        #expect(ran.withLock { $0 } == true)
    }

    @Test("Diagnostic limits count retained Unicode scalars and stop at the first extra one")
    func diagnosticScalarLimits() {
        let hidden = "\u{0}\u{7F}\u{85}\u{9F}\u{061C}\u{200E}\u{2028}\u{2029}\u{202E}\u{2069}\u{FFFF}"
        #expect(ToolSchemaChecks.modelText("a" + hidden + "b" + hidden, limit: 2) == "ab")
        #expect(ToolSchemaChecks.modelText("a" + hidden + "bc", limit: 2) == "ab...")
        #expect(ToolSchemaChecks.modelText("文🧪", limit: 2) == "文🧪")
        let long = "x" + String(repeating: "\u{301}", count: 100_000)
        #expect(ToolSchemaChecks.modelText(long, limit: 2) == "x\u{301}...")
        let reason = JSONSchemaValidationError.Reason(rawValue: hidden + long)
        #expect(reason.logText == "x" + String(repeating: "\u{301}", count: 63) + "...")
        let error = JSONSchemaValidationError(.invalidSchema, long)
        #expect(error.logText.unicodeScalars.count == 512 + 3)
    }

    @Test("An engine's own reason is cut and stripped before it is logged or shown")
    func engineDefinedReasonIsSanitized() async throws {
        let forged = JSONSchemaValidationError.Reason(rawValue: "spent\u{1B}[2J\n\u{2028}forged entry" + String(repeating: "x", count: 100))
        let expected = "spent[2Jforged entry" + String(repeating: "x", count: 44) + "..."
        // On the arguments, a reason other than limitExceeded is a schema fault: logged.
        let log = CapturingLogHandler(minimumLevel: .error)
        let server = Server(name: "s", version: "1", schemaEngine: ScriptedEngine(mode: .throwing(forged)))
        await server.addTool(addTool) { _, _ in .structured(["sum": 3]) }
        let (ct, st) = InMemoryTransport.makePair(logger: Logger(label: "test", factory: { _ in log }))
        try await server.start(transport: st)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: .handshake))
        try await client.connect(transport: ct)
        await #expect(throws: MCPError.internalError("Tool schema cannot be used")) {
            try await client.callTool(name: "add", arguments: ["a": 1, "b": 2])
        }
        await client.disconnect()
        await server.stop()
        let entry = try #require(log.entries.first { $0.message == "Tool arguments could not be validated" })
        #expect(entry.metadata["reason"] == .string(expected))
        #expect(entry.metadata["tool"] == "add")
        // The engine's message, which may quote the arguments, is not logged.
        #expect(!"\(entry.metadata)".contains("engine detail"))
    }

    @Test("A custom tools/call handler that delegates is checked")
    func customCallToolHandlerThatDelegatesIsChecked() async throws {
        let server = Server(name: "s", version: "1", schemaEngine: TinyEngine())
        await server.addTool(addTool) { _, _ in .structured(["sum": 3]) }
        await server.setHandler(for: CallTool.self) { [weak server] params, context in
            guard let server else { throw MCPError.internalError("Server is gone") }
            return try await server.callRegisteredTool(params, context: context)
        }
        let (ct, st) = InMemoryTransport.makePair()
        try await server.start(transport: st)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: .handshake))
        try await client.connect(transport: ct)
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(try await client.callTool(name: "add", arguments: ["a": "x"]).isError)
        #expect(try await client.callTool(name: "add", arguments: ["a": 1, "b": 2]).structuredContent == ["sum": 3])
    }

    @Test("Missing structured content needs an explicit non-object type on handshake revisions")
    func missingStructuredContent() async throws {
        let schemas: [Value] = [
            ["$defs": ["result": ["type": "object"]], "$ref": "#/$defs/result"],
            ["allOf": [["type": "object"]]],
            ["properties": ["sum": ["type": "integer"]], "required": ["sum"]],
            ["type": ["array", "object"]], ["type": ["object"]], false, true,
        ]
        let server = Server(name: "s", version: "1", schemaEngine: TinyEngine())
        for (index, schema) in schemas.enumerated() {
            let name = "tool-\(index)"
            await server.addTool(Tool(name: name, outputSchema: schema)) { _, _ in .text("unstructured") }
            await #expect(throws: MCPError.internalError("Tool result does not match its output schema")) {
                try await call(server, name, [:])
            }
        }
        let (ct, st) = InMemoryTransport.makePair()
        try await server.start(transport: st)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: .handshake))
        try await client.connect(transport: ct)
        for index in schemas.indices {
            await #expect(throws: MCPError.internalError("Tool result does not match its output schema")) {
                try await client.callTool(name: "tool-\(index)")
            }
        }
        await client.disconnect()
        await server.stop()
    }

    @Test("Only a nonempty list of non-object types permits text-only handshake results")
    func outputTypeLists() {
        for (types, permitsText) in [(["array", "null"], true), (["object", "string"], false), ([], false)] {
            let tool = Tool(name: "union", outputSchema: ["type": .array(types.map(Value.string))])
            let checks = ToolSchemaChecks(tool: tool, engine: TinyEngine())
            let handshake = Version.profile(for: Version.v2025_11_25)
            let stateless = Version.profile(for: Version.v2026_07_28)
            #expect((checks.checkResult(.text("value"), profile: handshake) == nil) == permitsText)
            #expect((checks.checkResult(.text("value"), profile: nil) == nil) == permitsText)
            #expect(checks.checkResult(.text("value"), profile: stateless) != nil)
        }
    }

    @Test("A non-object output schema is checked by revision")
    func nonObjectOutputSchemaDiffersByRevision() async throws {
        // A tool whose output schema is not an object can return no structuredContent at
        // 2025-11-25 (it must be an object there), but must return it at 2026-07-28.
        let list = Tool(name: "list", outputSchema: ["type": "array"])
        for (mode, passes) in [(Client.ProtocolMode.handshake, true), (.stateless(version: Version.v2026_07_28), false)] {
            let server = Server(name: "s", version: "1", schemaEngine: TinyEngine())
            await server.addTool(list) { _, _ in .text("[1, 2]") }
            let (ct, st) = InMemoryTransport.makePair()
            try await server.start(transport: st)
            let client = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: mode))
            try await client.connect(transport: ct)
            do {
                let result = try await client.callTool(name: "list")
                #expect(passes, "\(mode)")
                #expect(!result.isError)
            } catch let error as MCPError {
                #expect(!passes, "\(mode)")
                #expect(error.code == -32603)
            }
            await client.disconnect()
            await server.stop()
        }
    }

    @Test(
        "An explicit array result needs a protocol revision that supports it",
        arguments: [Client.ProtocolMode.handshake, .stateless(version: Version.v2026_07_28)])
    func explicitArrayResult(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "s", version: "1", schemaEngine: TinyEngine())
        await server.addTool(Tool(name: "list", outputSchema: ["type": "array"])) { _, _ in
            .structured([1, 2])
        }
        // A direct call without a wire revision still checks the value against its schema.
        #expect(try await call(server, "list", [:]).structuredContent == [1, 2])
        let (ct, st) = InMemoryTransport.makePair()
        try await server.start(transport: st)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: mode))
        try await client.connect(transport: ct)
        if mode == .handshake {
            await #expect(throws: MCPError.internalError("Tool result does not match its output schema")) {
                try await client.callTool(name: "list")
            }
        } else {
            #expect(try await client.callTool(name: "list").structuredContent == [1, 2])
        }
        await client.disconnect()
        await server.stop()
    }

    @Test("The model sees at most five sanitized issues")
    func modelSeesAtMostFiveSanitizedIssues() async throws {
        let server = Server(name: "s", version: "1", schemaEngine: ScriptedEngine(mode: .manyIssues))
        await server.addTool(addTool) { _, _ in .structured(["sum": 3]) }
        let result = try await call(server, "add", ["a": 1, "b": 2])
        guard case .text(let message, _, _)? = result.content.first else {
            Issue.record("expected text, got \(result.content)")
            return
        }
        #expect(message.hasPrefix("Invalid arguments for tool 'add': /1: bad[31m x"))
        #expect(message.hasSuffix(" (2 more)"))
        #expect(message.components(separatedBy: "; ").count == 5)
        #expect(!message.unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) })
        #expect(!message.unicodeScalars.contains { [0x202E, 0x2066, 0x200F, 0x2028, 0x2029].contains($0.value) })
        #expect(message.count < 5 * 220 + 80)
    }

    @Test(
        "The client sees a tool error or a generic internal error",
        arguments: [Client.ProtocolMode.handshake, .stateless(version: Version.v2026_07_28)])
    func clientSeesAToolErrorOrAGenericInternalError(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "s", version: "1", schemaEngine: TinyEngine())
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

    @Test("An output failure logs schema positions, never result data")
    func outputFailureLogNamesSchemaPositionsOnly() async throws {
        func failureLog(engine: some JSONSchemaEngine, result: CallTool.Result) async throws -> CapturingLogHandler.Entry? {
            let log = CapturingLogHandler(minimumLevel: .error)
            let server = Server(name: "s", version: "1", schemaEngine: engine)
            await server.addTool(addTool) { _, _ in result }
            let (ct, st) = InMemoryTransport.makePair(logger: Logger(label: "test", factory: { _ in log }))
            try await server.start(transport: st)
            let client = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: .handshake))
            try await client.connect(transport: ct)
            await #expect(throws: MCPError.internalError("Tool result does not match its output schema")) {
                try await client.callTool(name: "add", arguments: ["a": 1, "b": 2])
            }
            await client.disconnect()
            await server.stop()
            let failures = log.entries.filter { $0.message == "Tool result does not match its output schema" }
            #expect(failures.count == 1)
            return failures.first
        }

        // The result's keys and values never reach the log.
        let leaky = try #require(
            try await failureLog(
                engine: ScriptedEngine(mode: .leakyOutputIssues),
                result: .structured(["secret-user-key": "secret-user-value"])))
        #expect(leaky.metadata["tool"] == "add")
        #expect(leaky.metadata["issueCount"] == "12")
        #expect(leaky.metadata["reason"] == nil)
        // Distinct, in the engine's order, without hidden characters, at most ten.
        let expected = ["/properties/sum/type", "/k[31m"] + (1...8).map { "/allOf/\($0)" }
        #expect(leaky.metadata["keywordLocations"] == .array(expected.map { .string($0) }))
        #expect(!"\(leaky.metadata)".contains("secret"))

        // A real check: the location of the failing keyword in the output schema.
        let typed = try #require(try await failureLog(engine: TinyEngine(), result: .structured(["sum": "secret-user-value"])))
        #expect(typed.metadata["keywordLocations"] == .array([.string("/properties/sum/type")]))
        #expect(typed.metadata["issueCount"] == "1")
        #expect(!"\(typed.metadata)".contains("secret"))

        // A thrown error may quote the result in its message. Keep only the reason.
        let thrown = try #require(
            try await failureLog(
                engine: ScriptedEngine(mode: .throwingOnOutput),
                result: .structured(["sum": "secret-user-value"])))
        #expect(thrown.metadata["tool"] == "add")
        #expect(thrown.metadata["reason"] == "could not be validated (invalidSchema)")
        #expect(thrown.metadata["keywordLocations"] == nil)
        #expect(thrown.metadata["issueCount"] == nil)
        #expect(!"\(thrown.metadata)".contains("engine detail"))
        #expect(!"\(thrown.metadata)".contains("secret"))

        // No issue applies: the reason only.
        let missing = try #require(try await failureLog(engine: TinyEngine(), result: .text("secret-user-value")))
        #expect(missing.metadata["reason"] == "no structured content")
        #expect(missing.metadata["keywordLocations"] == nil)
        #expect(missing.metadata["issueCount"] == nil)
        #expect(!"\(missing.metadata)".contains("secret"))
    }

    @Test(
        "Invalid arguments on a task call are a tool error, and the handler does not run",
        arguments: [Client.ProtocolMode.handshake, .stateless(version: Version.v2026_07_28)])
    func taskCallWithInvalidArgumentsIsAToolError(mode: Client.ProtocolMode) async throws {
        let server = Server(info: .init(name: "s", version: "1"), schemaEngine: TinyEngine())
        await server.serveTasks()
        let ran = Locked(false)
        var tool = addTool
        tool.execution = .taskRequired
        await server.addTool(tool) { _, context in
            ran.withLock { $0 = true }
            return try await context.runAsTask { _ in .structured(["sum": 3]) }
        }
        let (ct, st) = InMemoryTransport.makePair()
        try await server.start(transport: st)
        let client = Client(
            info: .init(name: "c", version: "1"),
            configuration: .init(protocolMode: mode, tasks: .init(minimumPollInterval: .milliseconds(5))))
        try await client.connect(transport: ct)
        defer { Task { await client.disconnect(); await server.stop() } }
        // At 2025-11-25 the client augments the call with `task` from the listed tool.
        _ = try await client.listTools()
        let result: CallTool.Result
        switch try await client.submitToolCall(name: "add", arguments: ["a": "x"]) {
        case .task(let handle):
            // A task-augmented request (2025-11-25) must be answered with a task: the
            // tool error is its result.
            #expect(mode == .handshake)
            result = try await handle.result()
        case .completed(let completed):
            // The tasks extension (2026-07-28) lets the server answer directly.
            #expect(mode != .handshake)
            result = completed
        }
        #expect(result.isError)
        #expect(result.content == [.text("Invalid arguments for tool 'add': /: missing b; /a: expected integer")])
        #expect(ran.withLock { $0 } == false)
    }

    @Test("A tool with an unusable schema stays listed")
    func unusableSchemaToolStaysListed() async throws {
        let server = Server(name: "s", version: "1", schemaEngine: TinyEngine())
        await server.addTool(addTool) { _, _ in .structured(["sum": 3]) }
        await server.addTool(Tool(name: "remote", inputSchema: ["$ref": "https://example.com/schema.json"])) { _, _ in
            .text("must not run")
        }
        let (ct, st) = InMemoryTransport.makePair()
        try await server.start(transport: st)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: .handshake))
        try await client.connect(transport: ct)
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(try await client.listTools().tools.map(\.name).sorted() == ["add", "remote"])
        do {
            _ = try await client.callTool(name: "remote")
            Issue.record("expected -32603")
        } catch let error as MCPError {
            #expect(error.code == -32603)
        }
    }

    @Test("The released initializers keep their signatures")
    func releasedInitializersKeepTheirSignatures() {
        // schemaEngine: arrives through new overloads; the released signatures stay.
        let byName: (String, String, String?, Server.Capabilities?, Server.Configuration, RequestStateProtection, Server.AdmissionCheck?) -> Server =
            Server.init(name:version:instructions:capabilities:configuration:requestStateProtection:admissionCheck:)
        let byInfo: (Implementation, String?, Server.Capabilities?, Server.Configuration, RequestStateProtection, Server.AdmissionCheck?) -> Server =
            Server.init(info:instructions:capabilities:configuration:requestStateProtection:admissionCheck:)
        #expect(byName("s", "1", nil, nil, .default, .ephemeral(), nil).schemaEngine == nil)
        #expect(byInfo(.init(name: "s", version: "1"), nil, nil, .default, .ephemeral(), nil).schemaEngine == nil)
    }
}
