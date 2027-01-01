import Foundation
import Logging
import Testing

@testable import MCP

// SEP-986: the tool name format of the specification. The SDK refuses no
// name; it logs a warning once for each name.

@Suite("Tool names (SEP-986)")
struct ToolNameTests {
    @Test("Names with the recommended format", arguments: [
        "getUser", "DATA_EXPORT_v2", "admin.tools.list", "a", "tool-1", "_", String(repeating: "a", count: 128),
    ])
    func valid(name: String) {
        #expect(Tool.isValidName(name))
        #expect(Tool.nameProblem(name) == nil)
    }

    @Test("Names without the recommended format", arguments: [
        "", String(repeating: "a", count: 129), "get user", "a,b", "a/b", "café", "ツール", "tab\t", "a:b",
    ])
    func invalid(name: String) {
        #expect(!Tool.isValidName(name))
    }

    @Test("The problem names the cause")
    func problems() {
        #expect(Tool.nameProblem("") == "the name is empty")
        #expect(Tool.nameProblem(String(repeating: "a", count: 129)) == "the name has 129 characters, more than 128")
        #expect(
            Tool.nameProblem("get user, now") == #"the name has characters other than A-Z, a-z, 0-9, _, - and .: " ", ",""#)
        // Characters that are not printable ASCII are not logged as they are.
        #expect(Tool.nameProblem("a\nb") == #"the name has characters other than A-Z, a-z, 0-9, _, - and .: "?""#)
        // Names are case-sensitive: these are two names, both valid.
        #expect(Tool.isValidName("getUser") && Tool.isValidName("GetUser"))
    }

    @Test("Each name is reported once; the set of names has a limit")
    func reportedOnce() {
        var warnings = ToolNameWarnings()
        let first = warnings.warnings(for: ["ok", "bad name", "dup", "dup", "bad name"], checkDuplicates: true)
        #expect(first.map(\.name) == ["bad name", "dup", "bad name"])
        #expect(warnings.warnings(for: ["bad name", "dup", "dup"], checkDuplicates: true).isEmpty)
        #expect(warnings.warnings(for: ["x y", "x y"], checkDuplicates: false).map(\.name) == ["x y"])

        var limited = ToolNameWarnings()
        _ = limited.warnings(for: (0..<1000).map { "bad \($0)" }, checkDuplicates: false)
        #expect(limited.warnings(for: ["bad 1000"], checkDuplicates: false).isEmpty)
    }

    /// A name of `count` distinct scalars from U+0100: none is a name
    /// character, and each is three bytes or fewer in UTF-8.
    private static func distinctScalars(_ count: Int) -> String {
        var scalars = String.UnicodeScalarView()
        var value: UInt32 = 0x100
        var appended = 0
        while appended < count {
            if let scalar = Unicode.Scalar(value) {
                scalars.append(scalar)
                appended += 1
            }
            value += 1
        }
        return String(scalars)
    }

    @Test("A long name is reported for its length, without a scan of its characters")
    func longNames() {
        // 30,000 distinct characters: scanning them for the list took
        // seconds (quadratic); the length alone decides.
        let long = Self.distinctScalars(30_000)
        let start = ContinuousClock.now
        let problem = Tool.nameProblem(long)
        var warnings = ToolNameWarnings()
        let logged = warnings.warnings(for: [long, long], checkDuplicates: true)
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(problem == "the name has characters other than A-Z, a-z, 0-9, _, - and ., and \(long.utf8.count) bytes in UTF-8")
        #expect(logged.map(\.problem.utf8.count).allSatisfy { $0 < 200 })
        #expect(logged.count == 2)
        // The long name is not kept, and it is reported once.
        #expect(warnings.logged.allSatisfy { $0.utf8.count < 2 * Tool.maximumNameLength })
        #expect(warnings.warnings(for: [long, long], checkDuplicates: true).isEmpty)
        // Another long name with the same beginning is another name.
        #expect(warnings.warnings(for: [long + "x"], checkDuplicates: false).count == 1)

        let ascii = String(repeating: "a b", count: 1000)
        #expect(Tool.nameProblem(ascii) == "the name has 3000 characters, more than 128")
        // A name within the length lists a few of its characters.
        let short = Self.distinctScalars(40)
        #expect(Tool.nameProblem(short)?.components(separatedBy: "\", \"").count == Tool.maximumListedCharacters)
    }
}

@Suite("Tool names on the wire (SEP-986)", .timeLimit(.minutes(2)))
struct ToolNameWarningTests {
    private let listed = ["getUser", "get user", "get user", "dup", "dup", "x/y"]

    private func serverWarnings(_ log: CapturingLogHandler) -> [String] {
        log.messages.filter { $0.hasPrefix("Tool name does not follow the specification (SEP-986)") }
    }

    private func clientWarnings(_ log: CapturingLogHandler) -> [String] {
        log.messages.filter { $0.hasPrefix("The server listed a tool whose name does not follow") }
    }

    @Test("Server and client list every tool, and warn once for each name", arguments: [
        Client.ProtocolMode.handshake, .automatic,
    ])
    func listed(mode: Client.ProtocolMode) async throws {
        let log = CapturingLogHandler()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair(
            logger: Logger(label: "test") { _ in log })
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let names = listed
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: names.map { Tool(name: $0, description: nil, inputSchema: ["type": "object"]) })
        }
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: mode))
        try await client.connect(transport: clientEnd)
        defer { Task { await client.disconnect(); await server.stop() } }

        for _ in 0..<2 {
            #expect(try await client.listTools().tools.map(\.name) == listed)
        }
        // The server: "get user" and "x/y" have the wrong format; "get user"
        // and "dup" are listed twice.
        let fromServer = serverWarnings(log)
        #expect(fromServer.count == 4)
        #expect(fromServer.contains { $0.hasSuffix("tool names should be unique within a server") })
        // The client checks the format only.
        #expect(clientWarnings(log).count == 2)
    }

    @Test("A reconnected client and a restarted server warn again", arguments: [false, true])
    func reconnect(handshake: Bool) async throws {
        let log = CapturingLogHandler()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let names = listed
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: names.map { Tool(name: $0, description: nil, inputSchema: ["type": "object"]) })
        }
        // At 2026-07-28, or over a second `initialize` after the restart.
        let client = Client(info: .init(name: "c", version: "1"), configuration: handshake ? .handshake : .default)
        for round in 1...2 {
            let (clientEnd, serverEnd) = InMemoryTransport.makePair(
                logger: Logger(label: "test") { _ in log })
            try await server.start(transport: serverEnd)
            try await client.connect(transport: clientEnd)
            _ = try await client.listTools()
            #expect(serverWarnings(log).count == 4 * round)
            #expect(clientWarnings(log).count == 2 * round)
            await client.disconnect()
            await server.stop()
        }
    }
}

// #109: `inputSchema` is a `Value`, so `nil` (`Value.null`) or a schema
// without `"type": "object"` compiles. The server lists the tool and logs a
// warning once for it.
@Suite("Tool input schemas", .timeLimit(.minutes(2)))
struct ToolInputSchemaTests {
    private static let warningPrefix = "Tool inputSchema does not follow the specification"

    private func warnedTools(_ log: CapturingLogHandler) -> [String] {
        log.entries.filter { $0.message.hasPrefix(Self.warningPrefix) }.compactMap { $0.metadata["tool"]?.description }
    }

    @Test("Schemas the specification allows", arguments: [
        ["type": "object"] as Value,
        ["type": "object", "properties": ["a": ["type": "string"]], "required": ["a"]],
    ])
    func valid(schema: Value) {
        #expect(Tool.inputSchemaProblem(schema) == nil)
    }

    @Test("Schemas the specification does not allow", arguments: [
        nil, Value.null, "object", 1, [["type": "object"]], [:], ["type": "string"], ["properties": [:]],
    ] as [Value?])
    func invalid(schema: Value?) {
        #expect(Tool.inputSchemaProblem(schema) != nil)
    }

    @Test("SEP-986 name warnings do not use up the inputSchema warning budget")
    func separateBudget() {
        var warnings = ToolNameWarnings()
        let badNames = (0..<1000).map { "bad name \($0)" }
        #expect(warnings.warnings(for: badNames, checkDuplicates: false).count == 1000)
        #expect(warnings.warnings(for: ["bad name 1000"], checkDuplicates: false).isEmpty)
        #expect(warnings.inputSchemaWarnings(for: [("emptySchema", [:])]).map(\.name) == ["emptySchema"])
    }

    @Test("A compliant inputSchema records no warning key")
    func compliantRecordsNothing() {
        var warnings = ToolNameWarnings()
        #expect(warnings.inputSchemaWarnings(for: [("ok", ["type": "object"])]).isEmpty)
        #expect(warnings.loggedInputSchemas.isEmpty)
        #expect(warnings.logged.isEmpty)
    }

    @Test("The server lists every tool and warns once for each invalid inputSchema")
    func listed() async throws {
        let log = CapturingLogHandler()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair(
            logger: Logger(label: "test") { _ in log })
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let tools = [
            Tool(name: "ok", description: nil),
            Tool(name: "nullSchema", description: nil, inputSchema: nil),
            Tool(name: "stringSchema", description: nil, inputSchema: "object"),
            Tool(name: "emptySchema", description: nil, inputSchema: [:]),
            Tool(name: "stringType", description: nil, inputSchema: ["type": "string"]),
            Tool(name: "untyped", description: nil, inputSchema: ["properties": [:]]),
        ]
        await server.setHandler(for: ListTools.self) { _, _ in .init(tools: tools) }
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"))
        try await client.connect(transport: clientEnd)
        defer { Task { await client.disconnect(); await server.stop() } }

        for _ in 0..<2 {
            #expect(try await client.listTools().tools.map(\.name) == tools.map(\.name))
        }
        #expect(warnedTools(log) == ["nullSchema", "stringSchema", "emptySchema", "stringType", "untyped"])
    }

    @Test("A registered tool with an invalid inputSchema is warned about once")
    func registry() async throws {
        let log = CapturingLogHandler()
        let (clientEnd, serverEnd) = InMemoryTransport.makePair(
            logger: Logger(label: "test") { _ in log })
        let server = Server(info: .init(name: "s", version: "1"))
        await server.addTool(Tool(name: "ok")) { _, _ in .text("ok") }
        await server.addTool(Tool(name: "emptySchema", inputSchema: [:])) { _, _ in .text("empty") }
        try await server.start(transport: serverEnd)
        let client = Client(info: .init(name: "c", version: "1"))
        try await client.connect(transport: clientEnd)
        defer { Task { await client.disconnect(); await server.stop() } }

        for _ in 0..<2 {
            #expect(try await client.listTools().tools.map(\.name) == ["ok", "emptySchema"])
        }
        #expect(warnedTools(log) == ["emptySchema"])
    }

    /// A `tools/list` handler that is not typed as ``ListTools``, so the
    /// server post-processes its result as a `Value`.
    private enum ValueListTools: MCP.Method {
        static let name = ListTools.name
        typealias Parameters = Value
        typealias Result = Value
    }

    @Test("A Value-based tools/list result with a missing or null inputSchema is warned about")
    func valueResult() async throws {
        let log = CapturingLogHandler()
        let mock = MockTransport(logger: Logger(label: "test") { _ in log })
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: ValueListTools.self) { _, _ in
            [
                "tools": [
                    ["name": "ok", "inputSchema": ["type": "object"]],
                    ["name": "missingSchema"],
                    ["name": "nullSchema", "inputSchema": .null],
                ]
            ]
        }
        try await server.start(transport: mock)
        defer { Task { await server.stop() } }

        let meta =
            #"{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
        await mock.queue(data: Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":\#(meta)}}"#.utf8))
        try await mock.waitForSentMessages()
        let reply = try JSONDecoder().decode(Response<AnyMethod>.self, from: try #require(await mock.sentData.first))
        #expect(try reply.result.get().objectValue?["tools"]?.arrayValue?.count == 3)
        #expect(Set(warnedTools(log)) == ["missingSchema", "nullSchema"])
        let problems = log.entries.filter { $0.message.hasPrefix(Self.warningPrefix) }.map(\.message)
        #expect(problems.contains { $0.hasSuffix("the tool has no inputSchema") })
        #expect(problems.contains { $0.hasSuffix("inputSchema is not a JSON object") })
    }
}
