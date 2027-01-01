import Foundation
import Logging
import Testing

@testable import MCP

#if canImport(FoundationModels) && !os(tvOS)
    import FoundationModels
#endif

// MARK: - Test helpers

private let protocolModes: [Client.ProtocolMode] = [.handshake, .automatic]

private func connectPair(
    server: Server,
    mode: Client.ProtocolMode,
    clientCapabilities: Client.Capabilities = [],
    clientConfiguration: Client.Configuration? = nil,
    logger: Logger? = nil,
    configureClient: (Client) async -> Void = { _ in }
) async throws -> Client {
    let (clientTransport, serverTransport) = InMemoryTransport.makePair(logger: logger)
    try await server.start(transport: serverTransport)
    var config = clientConfiguration ?? Client.Configuration()
    config.protocolMode = mode
    let client = Client(
        name: "test-client",
        version: "1.0.0",
        capabilities: clientCapabilities,
        configuration: config
    )
    await configureClient(client)
    _ = try await client.connect(transport: clientTransport)
    return client
}

private struct MathArguments: Decodable, Sendable {
    let a: Int
    let b: Int
}

private struct OptionalGreetingArguments: Decodable, Sendable {
    let name: String?
}

private struct WeatherQuery: Decodable, Sendable {
    let city: String
}

private struct WeatherReport: Codable, Sendable, Equatable {
    let city: String
    let celsius: Int
    let sunny: Bool
}

private struct LargeUIntOutput: Encodable, Sendable {
    let max: UInt64
}

private struct LocalizedFailure: LocalizedError {
    var errorDescription: String? { "Custom localized failure" }
}

private struct NilDescriptionLocalizedFailure: LocalizedError {
    var errorDescription: String? { nil }
}

private struct OpaqueFailure: Error {}

private enum InternalPriorityToken: String, Decodable, Sendable {
    case low
    case high
}

private struct NestedBatchArguments: Decodable, Sendable {
    struct Item: Decodable, Sendable {
        let count: Int
    }
    let items: [Item]
    let priority: InternalPriorityToken?
}

private struct DictionaryValuesArguments: Decodable, Sendable {
    let counts: [String: Int]
}

private struct RootArrayArguments: Decodable, Sendable {
    init(from decoder: Decoder) throws {
        _ = try decoder.unkeyedContainer()
    }
}

private struct RootValueNotFoundArguments: Decodable, Sendable {
    init(from decoder: Decoder) throws {
        throw DecodingError.valueNotFound(
            String.self,
            DecodingError.Context(codingPath: [], debugDescription: "SECRET_ROOT_VALUE_NOT_FOUND")
        )
    }
}

private struct RootDataCorruptedArguments: Decodable, Sendable {
    init(from decoder: Decoder) throws {
        throw DecodingError.dataCorrupted(
            DecodingError.Context(codingPath: [], debugDescription: "SECRET_ROOT_DATA_CORRUPTED")
        )
    }
}

private struct MCPErrorDecodableArguments: Decodable, Sendable {
    init(from decoder: Decoder) throws {
        throw MCPError.invalidRequest("Custom decode MCP error")
    }
}

private struct NonFiniteDoubleOutput: Encodable, Sendable {
    let value: Double
}

private actor FailingInsertTaskStore: TaskStore {
    struct DatabaseError: Error, Sendable {}

    private let base = InMemoryTaskStore()

    func insert(_ record: TaskRecord) async throws {
        throw DatabaseError()
    }

    func record(id: String) async throws -> TaskRecord? {
        await base.record(id: id)
    }

    func update(_ record: TaskRecord) async throws {
        await base.update(record)
    }

    func removeExpired(asOf date: Date) async throws -> [String] {
        await base.removeExpired(asOf: date)
    }

    func remove(id: String) async throws {
        await base.remove(id: id)
    }

    func records(owner: String?) async throws -> [TaskRecord] {
        await base.records(owner: owner)
    }
}

private enum TestSentinelNotification: MCP.Notification {
    static let name = "notifications/test/sentinel"
}

private func flushServerAndClientNotifications(
    server: Server,
    sentinel: Counter,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    await server.flushHandshakeListChanged()
    let target = await sentinel.value + 1
    try await server.notify(TestSentinelNotification.message())
    #expect(
        await eventually { await sentinel.value >= target },
        sourceLocation: sourceLocation
    )
}

// MARK: - High-Level Server API Tests

@Suite("High-Level Server API Tests", .timeLimit(.minutes(2)))
struct HighLevelServerTests {
    // MARK: - Tools

    @Test("addTool supports raw Value, Decodable, and Encodable structured output", arguments: protocolModes)
    func toolRegistrationVariants(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "tools-server", version: "1.0.0")

        await server.addTool(
            Tool(
                name: "echo",
                description: "Echoes text",
                inputSchema: ["type": "object", "properties": ["text": ["type": "string"]]]
            )
        ) { arguments, _ in
            let text = arguments["text"]?.stringValue ?? "(empty)"
            return .text(text)
        }

        await server.addTool(
            Tool(
                name: "add",
                description: "Adds two integers",
                inputSchema: [
                    "type": "object",
                    "properties": ["a": ["type": "integer"], "b": ["type": "integer"]],
                    "required": ["a", "b"],
                ]
            ),
            arguments: MathArguments.self
        ) { args, _ in
            .text("\(args.a + args.b)")
        }

        await server.addTool(
            Tool(
                name: "weather",
                description: "Structured weather report",
                inputSchema: [
                    "type": "object",
                    "properties": ["city": ["type": "string"]],
                    "required": ["city"],
                ],
                outputSchema: [
                    "type": "object",
                    "properties": [
                        "city": ["type": "string"],
                        "celsius": ["type": "integer"],
                        "sunny": ["type": "boolean"],
                    ],
                    "required": ["city", "celsius", "sunny"],
                ]
            ),
            arguments: WeatherQuery.self,
            output: WeatherReport.self
        ) { args, _ in
            WeatherReport(city: args.city, celsius: 21, sunny: true)
        }

        await server.addTool(
            Tool(
                name: "greet_optional",
                description: "Optional name",
                inputSchema: ["type": "object", "properties": ["name": ["type": "string"]]]
            ),
            arguments: OptionalGreetingArguments.self
        ) { args, _ in
            .text("Hello, \(args.name ?? "world")!")
        }

        await server.addTool(
            Tool(
                name: "plain_string_output",
                description: "Returns non-object output",
                inputSchema: ["type": "object"]
            ),
            arguments: OptionalGreetingArguments.self,
            output: String.self
        ) { args, _ in
            "Hi \(args.name ?? "there")"
        }

        let caps = await server.capabilities
        #expect(caps.tools == .init(listChanged: true))

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        // Preserves registration order
        let listed = try await client.listTools().tools
        #expect(listed.map(\.name) == ["echo", "add", "weather", "greet_optional", "plain_string_output"])

        // Raw Value with and without arguments
        let echoWithArg = try await client.callTool(name: "echo", arguments: ["text": "hello"])
        #expect(echoWithArg.content.first?.textValue == "hello")
        #expect(!echoWithArg.isError)

        let echoNoArgs = try await client.callTool(name: "echo")
        #expect(echoNoArgs.content.first?.textValue == "(empty)")

        // Strongly typed Decodable
        let sum = try await client.callTool(name: "add", arguments: ["a": 4, "b": 7])
        #expect(sum.content.first?.textValue == "11")
        #expect(!sum.isError)

        // Missing optional arguments (nil treated as {})
        let optionalResult = try await client.callTool(name: "greet_optional")
        #expect(optionalResult.content.first?.textValue == "Hello, world!")

        // Structured output includes BOTH structuredContent and serialized JSON text fallback
        let weather = try await client.callTool(name: "weather", arguments: ["city": "Cork"])
        #expect(!weather.isError)
        #expect(weather.structuredContent == ["city": "Cork", "celsius": 21, "sunny": true])
        let jsonText = try #require(weather.content.first?.textValue)
        let decodedReport = try JSONDecoder().decode(WeatherReport.self, from: Data(jsonText.utf8))
        #expect(decodedReport == WeatherReport(city: "Cork", celsius: 21, sunny: true))

        // Non-object Output omits structuredContent (per spec, structuredContent is an object)
        let plainOut = try await client.callTool(name: "plain_string_output")
        #expect(plainOut.structuredContent == nil)
        #expect(plainOut.content.first?.textValue == "Hi there")

        // Invalid arguments return isError = true (SEP-1303), not a protocol error
        let missingArg = try await client.callTool(name: "add", arguments: ["a": 1])
        #expect(missingArg.isError)
        #expect(missingArg.content.first?.textValue?.contains("b") == true)

        let wrongType = try await client.callTool(name: "add", arguments: ["a": "oops", "b": 2])
        #expect(wrongType.isError)

        // Unknown tool throws -32602
        do {
            _ = try await client.callTool(name: "nonexistent")
            Issue.record("Expected invalidParams for unknown tool")
        } catch let error as MCPError {
            #expect(error.code == .invalidParams)
        }
    }

    @Test("Tool argument decoding sanitizes paths, hides debugDescription, and supports non-object outputs", arguments: protocolModes)
    func decodingErrorsAndNonObjectOutputs(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "decode-edge-server", version: "1.0.0")

        await server.addTool(
            Tool(name: "add", description: "Adds two ints"),
            arguments: MathArguments.self
        ) { args, _ in
            .text("\(args.a + args.b)")
        }

        await server.addTool(
            Tool(name: "nested", description: "Nested batch"),
            arguments: NestedBatchArguments.self
        ) { args, _ in
            .text("\(args.items.count)")
        }

        await server.addTool(
            Tool(name: "dict_counts", description: "Dictionary counts"),
            arguments: DictionaryValuesArguments.self
        ) { args, _ in
            .text("\(args.counts.count)")
        }

        await server.addTool(
            Tool(name: "weather_out", description: "Weather with output"),
            arguments: WeatherQuery.self,
            output: WeatherReport.self
        ) { args, _ in
            WeatherReport(city: args.city, celsius: 20, sunny: true)
        }

        await server.addTool(
            Tool(name: "array_out", description: "Returns array output"),
            arguments: OptionalGreetingArguments.self,
            output: [Int].self
        ) { _, _ in
            [1, 2, 3]
        }

        await server.addTool(
            Tool(name: "number_out", description: "Returns numeric output"),
            arguments: OptionalGreetingArguments.self,
            output: Int.self
        ) { _, _ in
            42
        }

        await server.addTool(
            Tool(name: "root_type_mismatch", description: "Root typeMismatch"),
            arguments: RootArrayArguments.self
        ) { _, _ in
            .text("never")
        }

        await server.addTool(
            Tool(name: "root_value_not_found", description: "Root valueNotFound"),
            arguments: RootValueNotFoundArguments.self
        ) { _, _ in
            .text("never")
        }

        await server.addTool(
            Tool(name: "root_data_corrupted", description: "Root dataCorrupted"),
            arguments: RootDataCorruptedArguments.self
        ) { _, _ in
            .text("never")
        }

        await server.addTool(
            Tool(name: "uint64_max", description: "Returns UInt64.max in structured output"),
            arguments: OptionalGreetingArguments.self,
            output: LargeUIntOutput.self
        ) { _, _ in
            LargeUIntOutput(max: UInt64.max)
        }

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        // .valueNotFound (null for non-optional field) — fixed format without debugDescription
        let nullField = try await client.callTool(name: "add", arguments: ["a": .null, "b": 2])
        #expect(nullField.isError)
        let nullMessage = try #require(nullField.content.first?.textValue)
        #expect(nullMessage == "Invalid arguments for tool 'add': Missing value for argument 'a'.")

        // .typeMismatch with nested struct + array coding path
        let nestedMismatch = try await client.callTool(
            name: "nested",
            arguments: ["items": [["count": "not-an-int"]]]
        )
        #expect(nestedMismatch.isError)
        let nestedMessage = try #require(nestedMismatch.content.first?.textValue)
        #expect(nestedMessage == "Invalid arguments for tool 'nested': Invalid type for argument 'items[0].count'.")

        // .dataCorrupted on enum raw value must NOT expose Swift type name or untrusted raw value
        let sentinel = "UNTRUSTED_SENTINEL_VALUE_999"
        let corrupted = try await client.callTool(
            name: "nested",
            arguments: ["items": [], "priority": .string(sentinel)]
        )
        #expect(corrupted.isError)
        let corruptedMessage = try #require(corrupted.content.first?.textValue)
        #expect(corruptedMessage == "Invalid arguments for tool 'nested': Invalid value for argument 'priority'.")
        #expect(!corruptedMessage.contains("InternalPriorityToken"))
        #expect(!corruptedMessage.contains(sentinel))

        // Untrusted dictionary keys with control chars and excessive length are sanitized
        let controlKey = "bad\n\r\u{0000}key"
        let controlMismatch = try await client.callTool(
            name: "dict_counts",
            arguments: ["counts": .object([controlKey: .string("wrong")])]
        )
        #expect(controlMismatch.isError)
        let controlMessage = try #require(controlMismatch.content.first?.textValue)
        #expect(controlMessage == "Invalid arguments for tool 'dict_counts': Invalid type for argument 'counts.bad???key'.")
        #expect(!controlMessage.contains("\n"))
        #expect(!controlMessage.contains("\0"))

        let longKey = String(repeating: "k", count: 200)
        let longMismatch = try await client.callTool(
            name: "dict_counts",
            arguments: ["counts": .object([longKey: .string("wrong")])]
        )
        #expect(longMismatch.isError)
        let longMessage = try #require(longMismatch.content.first?.textValue)
        #expect(longMessage.contains("..."))
        #expect(longMessage.count < 220)

        // Decoding error on addTool(_:arguments:output:handler:)
        let badOutputToolArgs = try await client.callTool(name: "weather_out", arguments: ["city": 123])
        #expect(badOutputToolArgs.isError)
        #expect(
            badOutputToolArgs.content.first?.textValue
                == "Invalid arguments for tool 'weather_out': Invalid type for argument 'city'."
        )

        // Array and numeric Encodable outputs emit JSON text without structuredContent
        let arrayRes = try await client.callTool(name: "array_out")
        #expect(!arrayRes.isError)
        #expect(arrayRes.structuredContent == nil)
        #expect(arrayRes.content.first?.textValue == "[1,2,3]")

        let numberRes = try await client.callTool(name: "number_out")
        #expect(!numberRes.isError)
        #expect(numberRes.structuredContent == nil)
        #expect(numberRes.content.first?.textValue == "42")

        // Root-level DecodingErrors (empty codingPath) use safe generic messages without debugDescription
        let rootMismatch = try await client.callTool(name: "root_type_mismatch")
        #expect(rootMismatch.isError)
        #expect(
            rootMismatch.content.first?.textValue
                == "Invalid arguments for tool 'root_type_mismatch': Invalid argument types."
        )

        let rootValueNotFound = try await client.callTool(name: "root_value_not_found")
        #expect(rootValueNotFound.isError)
        let rootValueMsg = try #require(rootValueNotFound.content.first?.textValue)
        #expect(rootValueMsg == "Invalid arguments for tool 'root_value_not_found': Missing required argument value.")
        #expect(!rootValueMsg.contains("SECRET_ROOT_VALUE_NOT_FOUND"))

        let rootCorrupted = try await client.callTool(name: "root_data_corrupted")
        #expect(rootCorrupted.isError)
        let rootCorruptedMsg = try #require(rootCorrupted.content.first?.textValue)
        #expect(rootCorruptedMsg == "Invalid arguments for tool 'root_data_corrupted': Invalid arguments.")
        #expect(!rootCorruptedMsg.contains("SECRET_ROOT_DATA_CORRUPTED"))

        // Structured output and JSON text block must serialize identical numbers for UInt64.max
        let uint64Res = try await client.callTool(name: "uint64_max")
        #expect(!uint64Res.isError)
        let structured = try #require(uint64Res.structuredContent)
        let textJSON = try #require(uint64Res.content.first?.textValue)
        let sortedEncoder = JSONEncoder()
        sortedEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let structuredJSON = String(decoding: try sortedEncoder.encode(structured), as: UTF8.self)
        #expect(textJSON == structuredJSON)
    }

    @Test("All closure-based addTool overloads unify error conversion and cancellation", arguments: protocolModes)
    func closureToolErrorHandlingAndCancellation(mode: Client.ProtocolMode) async throws {
        struct ModeArg: Decodable, Sendable {
            let mode: String
        }
        struct SimpleOut: Encodable, Sendable {
            let ok: Bool
        }
        struct NonFiniteOut: Encodable, Sendable {
            let value: Double
        }

        let manager = TaskManager(configuration: [.pollInterval(.milliseconds(10))])
        let server = Server(name: "error-handling-server", version: "1.0.0")
        await server.serveTasks(with: manager)

        await server.addTool(Tool(name: "raw_err", description: "Raw error tool")) { args, _ in
            switch args["mode"]?.stringValue {
            case "localized": throw LocalizedFailure()
            case "nil-localized": throw NilDescriptionLocalizedFailure()
            case "opaque": throw OpaqueFailure()
            case "mcp": throw MCPError.invalidRequest("Raw MCP error")
            case "cancel": throw CancellationError()
            default: return .text("ok")
            }
        }

        await server.addTool(
            Tool(name: "decodable_err", description: "Decodable error tool"),
            arguments: ModeArg.self
        ) { args, _ in
            switch args.mode {
            case "localized": throw LocalizedFailure()
            case "nil-localized": throw NilDescriptionLocalizedFailure()
            case "opaque": throw OpaqueFailure()
            case "mcp": throw MCPError.invalidRequest("Decodable MCP error")
            case "cancel": throw CancellationError()
            default: return .text("ok")
            }
        }

        await server.addTool(
            Tool(name: "output_err", description: "Output error tool"),
            arguments: ModeArg.self,
            output: SimpleOut.self
        ) { args, _ in
            switch args.mode {
            case "localized": throw LocalizedFailure()
            case "nil-localized": throw NilDescriptionLocalizedFailure()
            case "opaque": throw OpaqueFailure()
            case "mcp": throw MCPError.invalidRequest("Output MCP error")
            case "cancel": throw CancellationError()
            default: return SimpleOut(ok: true)
            }
        }

        await server.addTool(
            Tool(name: "output_nan", description: "Returns non-finite Double"),
            arguments: ModeArg.self,
            output: NonFiniteOut.self
        ) { args, _ in
            NonFiniteOut(value: args.mode == "inf" ? .infinity : .nan)
        }

        await server.addTool(
            Tool(name: "output_task_err", description: "Task-backed output error tool", execution: .taskRequired),
            arguments: ModeArg.self,
            output: SimpleOut.self
        ) { args, _ in
            switch args.mode {
            case "localized": throw LocalizedFailure()
            case "opaque": throw OpaqueFailure()
            case "mcp": throw MCPError.invalidRequest("Task output MCP error")
            default: return SimpleOut(ok: true)
            }
        }

        let client = try await connectPair(
            server: server,
            mode: mode,
            clientConfiguration: [.tasks(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported)]
        )
        defer { Task { await client.disconnect(); await server.stop() } }
        _ = try await client.listTools()

        for toolName in ["raw_err", "decodable_err", "output_err"] {
            let localized = try await client.callTool(name: toolName, arguments: ["mode": "localized"])
            #expect(localized.isError)
            #expect(localized.content.first?.textValue == "Custom localized failure")

            let nilLocalized = try await client.callTool(name: toolName, arguments: ["mode": "nil-localized"])
            #expect(nilLocalized.isError)
            #expect(nilLocalized.content.first?.textValue == "The tool failed.")

            let opaque = try await client.callTool(name: toolName, arguments: ["mode": "opaque"])
            #expect(opaque.isError)
            #expect(opaque.content.first?.textValue == "The tool failed.")
            #expect(opaque.content.first?.textValue?.contains("OpaqueFailure") == false)

            do {
                _ = try await client.callTool(name: toolName, arguments: ["mode": "mcp"])
                Issue.record("Expected MCPError for \(toolName)")
            } catch let error as MCPError {
                #expect(error.code == .invalidRequest)
            }
        }

        // Non-finite Double output encoding failure converts to generic isError: true without leaking internals
        for modeVal in ["nan", "inf"] {
            let nonFinite = try await client.callTool(name: "output_nan", arguments: ["mode": .string(modeVal)])
            #expect(nonFinite.isError)
            #expect(nonFinite.content.first?.textValue == "The tool failed.")
        }

        // Task-backed output: overload converts errors cleanly to isError: true and preserves MCPError
        let taskLocalized = try await client.callTool(name: "output_task_err", arguments: ["mode": "localized"])
        #expect(taskLocalized.isError)
        #expect(taskLocalized.content.first?.textValue == "Custom localized failure")

        let taskOpaque = try await client.callTool(name: "output_task_err", arguments: ["mode": "opaque"])
        #expect(taskOpaque.isError)
        #expect(taskOpaque.content.first?.textValue == "The tool failed.")

        do {
            _ = try await client.callTool(name: "output_task_err", arguments: ["mode": "mcp"])
            Issue.record("Expected MCPError for output_task_err")
        } catch let error as MCPError {
            #expect(error.code == .invalidRequest)
        }

        // CancellationError and errors thrown while Task.isCancelled propagate as CancellationError
        let directContext = Server.HandlerContext(requestID: 1, method: CallTool.name)
        for toolName in ["raw_err", "decodable_err", "output_err"] {
            await #expect(throws: CancellationError.self) {
                _ = try await server.callRegisteredTool(
                    CallTool.Parameters(name: toolName, arguments: ["mode": "cancel"]),
                    context: directContext
                )
            }
            let cancelledTask = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await server.callRegisteredTool(
                    CallTool.Parameters(name: toolName, arguments: ["mode": "opaque"]),
                    context: directContext
                )
            }
            await #expect(throws: CancellationError.self) {
                _ = try await cancelledTask.value
            }
        }
    }

    @Test("Removing a tool while a call is in-flight lets the call finish and rejects subsequent calls", arguments: protocolModes)
    func removeToolWhileCallInFlight(mode: Client.ProtocolMode) async throws {
        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        defer {
            startedCont.finish()
            releaseCont.finish()
        }

        let server = Server(name: "inflight-remove-server", version: "1.0.0")
        let reg = await server.addTool(Tool(name: "slow_tool", description: "Blocks until released")) { _, _ in
            startedCont.yield()
            startedCont.finish()
            for await _ in releaseStream { break }
            return .text("completed-in-flight")
        }

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        let inFlightCall = Task {
            try await client.callTool(name: "slow_tool")
        }

        // Wait until the handler is actively executing
        for await _ in startedStream { break }

        // Remove the tool while the call is in flight
        await reg.remove()

        // Subsequent call immediately gets -32602 (unknown tool)
        do {
            _ = try await client.callTool(name: "slow_tool")
            Issue.record("Expected invalidParams after tool removal")
        } catch let error as MCPError {
            #expect(error.code == .invalidParams)
        }

        // Release the in-flight call and verify it completes cleanly
        releaseCont.yield()
        releaseCont.finish()
        let result = try await inFlightCall.value
        #expect(!result.isError)
        #expect(result.content.first?.textValue == "completed-in-flight")
    }

    @Test("Tool.init defaults inputSchema to an empty object schema", arguments: protocolModes)
    func toolDefaultInputSchema(mode: Client.ProtocolMode) async throws {
        let pingTool = Tool(name: "ping_tool", description: "Parameterless health check")
        #expect(pingTool.inputSchema == ["type": "object"])

        let server = Server(name: "default-schema-server", version: "1.0.0")
        await server.addTool(pingTool) { _, _ in
            .text("pong")
        }

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        let listed = try await client.listTools().tools
        #expect(listed.count == 1)
        #expect(listed[0].name == "ping_tool")
        #expect(listed[0].inputSchema == ["type": "object"])

        let result = try await client.callTool(name: "ping_tool")
        #expect(result.content.first?.textValue == "pong")
    }

    @Test("Tool replacement preserves order and exact-scalar names stay distinct", arguments: protocolModes)
    func toolReplacementAndExactStrings(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "replace-server", version: "1.0.0")
        let reg1 = await server.addTool(Tool(name: "first", description: "v1", inputSchema: ["type": "object"])) { _, _ in
            .text("v1")
        }
        await server.addTool(Tool(name: "second", description: "s", inputSchema: ["type": "object"])) { _, _ in
            .text("s")
        }
        // Replace "first" in place
        let reg2 = await server.addTool(Tool(name: "first", description: "v2", inputSchema: ["type": "object"])) { _, _ in
            .text("v2")
        }
        // ExactString: composed vs decomposed é are distinct tool names
        let composed = "caf\u{00E9}"
        let decomposed = "cafe\u{0301}"
        await server.addTool(Tool(name: composed, description: "nfc", inputSchema: ["type": "object"])) { _, _ in
            .text("nfc")
        }
        await server.addTool(Tool(name: decomposed, description: "nfd", inputSchema: ["type": "object"])) { _, _ in
            .text("nfd")
        }

        // Removing the superseded registration must not remove the replacement
        await reg1.remove()
        #expect(await server.registeredTools.map(\.name) == ["first", "second", composed, decomposed])

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        let tools = try await client.listTools().tools
        #expect(tools.map(\.name) == ["first", "second", composed, decomposed])
        #expect(tools[0].description == "v2")
        #expect(try await client.callTool(name: "first").content.first?.textValue == "v2")
        #expect(try await client.callTool(name: composed).content.first?.textValue == "nfc")
        #expect(try await client.callTool(name: decomposed).content.first?.textValue == "nfd")

        await reg2.remove()
        #expect(try await client.listTools().tools.map(\.name) == ["second", composed, decomposed])
    }

    // MARK: - Prompts

    @Test("addPrompt validates required arguments and rejects unknown prompts", arguments: protocolModes)
    func promptRegistration(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "prompts-server", version: "1.0.0")
        let prompt = Prompt(
            name: "review",
            description: "Code review",
            arguments: [
                Prompt.Argument(name: "language", description: "Language", isRequired: true),
                Prompt.Argument(name: "focus", description: "Optional focus"),
            ]
        )

        let reg = await server.addPrompt(prompt) { args, _ in
            let lang = args["language"] ?? ""
            let focus = args["focus"] ?? "correctness"
            return GetPrompt.Result(
                messages: [.user("Review \(lang) focusing on \(focus)")],
                description: "Review \(lang)"
            )
        }
        await server.addPrompt(Prompt(name: "summary", description: "Summary")) { _, _ in
            [.user("Summarize this.")]
        }
        // Replace "review" in place; removing the superseded handle must be a no-op
        let regUpdated = await server.addPrompt(prompt) { args, _ in
            let lang = args["language"] ?? ""
            let focus = args["focus"] ?? "clarity"
            return GetPrompt.Result(
                messages: [.user("Updated review \(lang) focusing on \(focus)")],
                description: "Review \(lang)"
            )
        }
        await reg.remove()

        #expect(await server.capabilities.prompts == .init(listChanged: true))

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        let listed = try await client.listPrompts().prompts
        #expect(listed.map(\.name) == ["review", "summary"])

        let ok = try await client.getPrompt(name: "review", arguments: ["language": "Swift"])
        #expect(ok.messages.first == .user("Updated review Swift focusing on clarity"))

        let withOptional = try await client.getPrompt(
            name: "review",
            arguments: ["language": "Swift", "focus": "concurrency"]
        )
        #expect(withOptional.messages.first == .user("Updated review Swift focusing on concurrency"))

        // Missing required argument -> -32602
        do {
            _ = try await client.getPrompt(name: "review", arguments: ["focus": "style"])
            Issue.record("Expected invalidParams for missing required argument")
        } catch let error as MCPError {
            #expect(error.code == .invalidParams)
        }

        // Unknown prompt -> -32602
        do {
            _ = try await client.getPrompt(name: "unknown")
            Issue.record("Expected invalidParams for unknown prompt")
        } catch let error as MCPError {
            #expect(error.code == .invalidParams)
        }

        await regUpdated.remove()
        #expect(try await client.listPrompts().prompts.map(\.name) == ["summary"])
    }

    // MARK: - Resources & Templates

    @Test("Resources and URI templates: precedence, variable extraction, and resourceNotFound", arguments: protocolModes)
    func resourceAndTemplateRegistration(mode: Client.ProtocolMode) async throws {
        // Automatic capability derivation: SubscribeToResource sets subscribe: true,
        // and addResource/addResourceTemplate preserve subscribe: true while enabling listChanged: true.
        let server = Server(name: "res-server", version: "1.0.0")
        await server.setHandler(for: SubscribeToResource.self) { _, _ in .init() }

        try await server.addResourceTemplate(
            Resource.Template(uriTemplate: "file:///{+path}", name: "any-file")
        ) { uri, vars, _ in
            [.text("broad:\(vars["path"] ?? "")", uri: uri)]
        }

        let oldTmplReg = try await server.addResourceTemplate(
            Resource.Template(uriTemplate: "file:///project/{name}", name: "project-file")
        ) { uri, vars, _ in
            [.text("old-narrow:\(vars["name"] ?? "")", uri: uri)]
        }
        let newTmplReg = try await server.addResourceTemplate(
            Resource.Template(uriTemplate: "file:///project/{name}", name: "project-file")
        ) { uri, vars, _ in
            [.text("narrow:\(vars["name"] ?? "")", uri: uri)]
        }
        // Removing a superseded template handle must not remove its replacement
        await oldTmplReg.remove()
        _ = newTmplReg

        let oldResReg = await server.addResource(
            Resource(name: "readme", uri: "file:///project/README.md", mimeType: "text/markdown")
        ) { _ in
            [.text("old-readme", uri: "file:///project/README.md", mimeType: "text/markdown")]
        }
        let newResReg = await server.addResource(
            Resource(name: "readme", uri: "file:///project/README.md", mimeType: "text/markdown")
        ) { _ in
            [.text("static-readme", uri: "file:///project/README.md", mimeType: "text/markdown")]
        }
        // Removing a superseded resource handle must not remove its replacement
        await oldResReg.remove()
        _ = newResReg

        // Tie-breaker: equal literal prefix length -> registration order wins
        try await server.addResourceTemplate(
            Resource.Template(uriTemplate: "tie://{a}", name: "tie-first")
        ) { uri, vars, _ in
            [.text("first:\(vars["a"] ?? "")", uri: uri)]
        }
        try await server.addResourceTemplate(
            Resource.Template(uriTemplate: "tie://{b}", name: "tie-second")
        ) { uri, vars, _ in
            [.text("second:\(vars["b"] ?? "")", uri: uri)]
        }

        // RFC 6570 {/var} path-segment expansion
        try await server.addResourceTemplate(
            Resource.Template(uriTemplate: "catalog://items{/category}{/id}", name: "catalog-item")
        ) { uri, vars, _ in
            [.text("catalog:\(vars["category"] ?? ""):\(vars["id"] ?? "")", uri: uri)]
        }

        let caps = await server.capabilities
        #expect(caps.resources == .init(subscribe: true, listChanged: true))

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        #expect(try await client.listResources().resources.map(\.uri) == ["file:///project/README.md"])
        #expect(
            try await client.listResourceTemplates().templates.map(\.name) == [
                "any-file", "project-file", "tie-first", "tie-second", "catalog-item",
            ])

        // Static exact URI beats both templates
        let readme = try await client.readResource(uri: "file:///project/README.md")
        #expect(readme.contents.first?.body == .text("static-readme"))

        // Longer literal prefix ("file:///project/") beats shorter ("file:///")
        let notes = try await client.readResource(uri: "file:///project/my%20notes.txt")
        #expect(notes.contents.first?.body == .text("narrow:my notes.txt"))

        // Multi-segment falls back to {+path}
        let nested = try await client.readResource(uri: "file:///project/sub/doc.txt")
        #expect(nested.contents.first?.body == .text("broad:project/sub/doc.txt"))

        // Equal literal prefix ties break by registration order
        let tied = try await client.readResource(uri: "tie://item")
        #expect(tied.contents.first?.body == .text("first:item"))

        // RFC 6570 {/var} path-segment expansion matches and percent-decodes
        let catalogItem = try await client.readResource(uri: "catalog://items/sci%20fi/42")
        #expect(catalogItem.contents.first?.body == .text("catalog:sci fi:42"))

        // Unknown URI -> MCPError.resourceNotFound (-32602 + data.uri)
        do {
            _ = try await client.readResource(uri: "unknown://missing")
            Issue.record("Expected resourceNotFound")
        } catch let error as MCPError {
            #expect(error.code == .invalidParams)
            #expect(error.data == ["uri": "unknown://missing"])
        }
    }

    @Test("Percent-encoded resource URIs keep static and longest-prefix precedence", arguments: protocolModes)
    func percentEncodedResourceRouting(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "encoded-server", version: "1.0.0")
        try await server.addResourceTemplate(
            Resource.Template(uriTemplate: "docs://{+rest}", name: "any")
        ) { uri, vars, _ in
            [.text("any:\(vars["rest"] ?? "")", uri: uri)]
        }
        try await server.addResourceTemplate(
            Resource.Template(uriTemplate: "docs://ガイド/{page}", name: "guide")
        ) { uri, vars, _ in
            [.text("guide:\(vars["page"] ?? "")", uri: uri)]
        }
        let readme = await server.addResource(Resource(name: "readme", uri: "docs://ガイド/readme")) { _ in
            [.text("static-readme", uri: "docs://ガイド/readme")]
        }

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        let plain = "docs://ガイド"
        let encoded = "docs://%E3%82%AC%E3%82%A4%E3%83%89"
        for prefix in [plain, encoded] {
            // The static resource beats both templates
            let fixed = try await client.readResource(uri: "\(prefix)/readme")
            #expect(fixed.contents.first?.body == .text("static-readme"))

            // The longer literal prefix beats {+rest}, and the handler gets the URI as sent
            let page = try await client.readResource(uri: "\(prefix)/intro")
            #expect(page.contents.first?.body == .text("guide:intro"))
            #expect(page.contents.first?.uri == "\(prefix)/intro")
        }

        // A resource registered at the encoded URI itself wins for that URI only
        let exact = await server.addResource(Resource(name: "exact", uri: "\(encoded)/readme")) { _ in
            [.text("exact-readme", uri: "\(encoded)/readme")]
        }
        #expect(try await client.readResource(uri: "\(encoded)/readme").contents.first?.body == .text("exact-readme"))
        #expect(try await client.readResource(uri: "\(plain)/readme").contents.first?.body == .text("static-readme"))
        await exact.remove()
        #expect(try await client.readResource(uri: "\(encoded)/readme").contents.first?.body == .text("static-readme"))

        // Removing the static resource removes both forms
        await readme.remove()
        for prefix in [plain, encoded] {
            let fallback = try await client.readResource(uri: "\(prefix)/readme")
            #expect(fallback.contents.first?.body == .text("guide:readme"))
        }
    }

    @Test("Static resources whose URIs expand to the same URI are served in registration order")
    func staticResourceExpansionCollision() throws {
        var registry = ResourceRegistry()
        // Both expand to "docs://%C3%A9%20x"
        let first = Resource(name: "first", uri: "docs://é x")
        let second = Resource(name: "second", uri: "docs://é%20x")
        _ = registry.registerResource(first) { _ in [] }
        _ = registry.registerResource(second) { _ in [] }

        let expanded = "docs://%C3%A9%20x"
        #expect(registry.staticEntry(forURI: expanded)?.resource.name == "first")
        #expect(registry.staticEntry(forURI: second.uri)?.resource.name == "second")
        let removedFirst = registry.removeResource(forURI: first.uri)
        #expect(removedFirst)
        #expect(registry.staticEntry(forURI: expanded)?.resource.name == "second")
        let removedSecond = registry.removeResource(forURI: second.uri)
        #expect(removedSecond)
        #expect(registry.staticEntry(forURI: expanded) == nil)
    }

    // MARK: - Dynamic list_changed Notifications

    @Test("Dynamic add and remove emit list_changed notifications in both eras", arguments: protocolModes)
    func dynamicListChangedNotifications(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "dynamic-server", version: "1.0.0")
        // Register one of each before start so capabilities declare listChanged: true
        await server.addTool(Tool(name: "t0", description: nil, inputSchema: ["type": "object"])) { _, _ in .text("0") }
        await server.addPrompt(Prompt(name: "p0")) { _, _ in [.user("0")] }
        await server.addResource(Resource(name: "r0", uri: "mem://0")) { _ in [.text("0", uri: "mem://0")] }

        let toolChanges = Counter()
        let promptChanges = Counter()
        let resourceChanges = Counter()

        let client = try await connectPair(server: server, mode: mode) { client in
            await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
                await toolChanges.increment()
            }
            await client.addNotificationHandler(for: PromptListChangedNotification.self) { _ in
                await promptChanges.increment()
            }
            await client.addNotificationHandler(for: ResourceListChangedNotification.self) { _ in
                await resourceChanges.increment()
            }
        }
        defer { Task { await client.disconnect(); await server.stop() } }

        if await client.connectionInfo?.isStateless == true {
            // Wait for Client's automatic subscriptions/listen stream to be established,
            // and also verify an explicit listen stream honors all three listChanged flags.
            #expect(await eventually { await server.openSubscriptionCount == 1 })
            let sub = try await client.listen(for: .allListChanges)
            #expect(sub.notifications.toolsListChanged)
            #expect(sub.notifications.promptsListChanged)
            #expect(sub.notifications.resourcesListChanged)
            await sub.cancel()
            #expect(await eventually { await server.openSubscriptionCount == 1 })
        }

        // Dynamic tool add + remove via handle
        let toolReg = await server.addTool(Tool(name: "t1", description: nil, inputSchema: ["type": "object"])) {
            _, _ in .text("1")
        }
        #expect(await eventually { await toolChanges.value >= 1 })
        await toolReg.remove()
        #expect(await eventually { await toolChanges.value >= 2 })

        // Removing again or removing unknown name must not emit extra notifications
        await toolReg.remove()
        await server.removeTool(named: "never-existed")

        // Dynamic prompt add + remove via server method
        await server.addPrompt(Prompt(name: "p1")) { _, _ in [.user("1")] }
        #expect(await eventually { await promptChanges.value >= 1 })
        await server.removePrompt(named: "p1")
        #expect(await eventually { await promptChanges.value >= 2 })

        // Dynamic resource & template add + remove
        let resReg = await server.addResource(Resource(name: "r1", uri: "mem://1")) { _ in
            [.text("1", uri: "mem://1")]
        }
        #expect(await eventually { await resourceChanges.value >= 1 })
        await resReg.remove()
        #expect(await eventually { await resourceChanges.value >= 2 })

        let tmplReg = try await server.addResourceTemplate(Resource.Template(uriTemplate: "mem://item/{id}", name: "item")) {
            uri, vars, _ in [.text(vars["id"] ?? "", uri: uri)]
        }
        #expect(await eventually { await resourceChanges.value >= 3 })
        await tmplReg.remove()
        #expect(await eventually { await resourceChanges.value >= 4 })

        #expect(await toolChanges.value == 2)
        #expect(await promptChanges.value == 2)
        #expect(await resourceChanges.value == 4)
    }

    @Test("Explicit capabilities disable derivation and suppress unsolicited list_changed notifications")
    func explicitCapabilitiesRespected() async throws {
        // Explicit `capabilities: []` stays empty and fails 2026-07-28 capability gating.
        let emptyCapServer = Server(name: "explicit-empty", version: "1.0.0", capabilities: [])
        await emptyCapServer.addTool(Tool(name: "t", description: nil, inputSchema: ["type": "object"])) { _, _ in
            .text("ok")
        }
        await emptyCapServer.addPrompt(Prompt(name: "p")) { _, _ in [.user("ok")] }
        await emptyCapServer.addResource(Resource(name: "r", uri: "mem://r")) { _ in [.text("ok", uri: "mem://r")] }

        #expect(await emptyCapServer.capabilities == Server.Capabilities())

        let statelessClient = try await connectPair(server: emptyCapServer, mode: .automatic)
        defer { Task { await statelessClient.disconnect(); await emptyCapServer.stop() } }
        do {
            _ = try await statelessClient.listTools()
            Issue.record("Expected methodNotFound when tools capability is not declared")
        } catch let error as MCPError {
            #expect(error.code == .methodNotFound)
        }

        // Explicit `capabilities: [.tools]` preserves `listChanged: false` and emits no notifications.
        let noNotifyServer = Server(name: "explicit-no-notify", version: "1.0.0", capabilities: [.tools])
        await noNotifyServer.addTool(Tool(name: "t0", description: nil, inputSchema: ["type": "object"])) { _, _ in
            .text("0")
        }
        #expect(await noNotifyServer.capabilities.tools == .init(listChanged: false))

        let received = Counter()
        let handshakeSentinel = Counter()
        let handshakeClient = try await connectPair(server: noNotifyServer, mode: .handshake) { client in
            await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
                await received.increment()
            }
            await client.addNotificationHandler(for: TestSentinelNotification.self) { _ in
                await handshakeSentinel.increment()
            }
        }
        defer { Task { await handshakeClient.disconnect(); await noNotifyServer.stop() } }

        let reg = await noNotifyServer.addTool(Tool(name: "t1", description: nil, inputSchema: ["type": "object"])) {
            _, _ in .text("1")
        }
        await reg.remove()
        try await flushServerAndClientNotifications(server: noNotifyServer, sentinel: handshakeSentinel)
        #expect(await received.value == 0)

        // Explicit `listChanged: false` under 2026-07-28 (`subscriptions/listen`) suppresses all three
        let statelessNoNotify = Server(
            name: "stateless-no-notify",
            version: "1.0.0",
            capabilities: [.tools, .prompts, .resources]
        )
        await statelessNoNotify.addTool(Tool(name: "t0", description: nil)) { _, _ in .text("0") }
        await statelessNoNotify.addPrompt(Prompt(name: "p0")) { _, _ in [.user("0")] }
        await statelessNoNotify.addResource(Resource(name: "r0", uri: "mem://0")) { _ in [.text("0", uri: "mem://0")] }

        let statelessToolChanges = Counter()
        let statelessPromptChanges = Counter()
        let statelessResourceChanges = Counter()
        let statelessSentinel = Counter()
        let statelessSubClient = try await connectPair(server: statelessNoNotify, mode: .automatic) { client in
            await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
                await statelessToolChanges.increment()
            }
            await client.addNotificationHandler(for: PromptListChangedNotification.self) { _ in
                await statelessPromptChanges.increment()
            }
            await client.addNotificationHandler(for: ResourceListChangedNotification.self) { _ in
                await statelessResourceChanges.increment()
            }
            await client.addNotificationHandler(for: TestSentinelNotification.self) { _ in
                await statelessSentinel.increment()
            }
        }
        defer { Task { await statelessSubClient.disconnect(); await statelessNoNotify.stop() } }

        let sub = try await statelessSubClient.listen(for: .allListChanges)
        #expect(!sub.notifications.toolsListChanged)
        #expect(!sub.notifications.promptsListChanged)
        #expect(!sub.notifications.resourcesListChanged)

        await statelessNoNotify.addTool(Tool(name: "t1", description: nil)) { _, _ in .text("1") }
        await statelessNoNotify.removeTool(named: "t1")
        await statelessNoNotify.addPrompt(Prompt(name: "p1")) { _, _ in [.user("1")] }
        await statelessNoNotify.removePrompt(named: "p1")
        await statelessNoNotify.addResource(Resource(name: "r1", uri: "mem://1")) { _ in [.text("1", uri: "mem://1")] }
        await statelessNoNotify.removeResource(forURI: "mem://1")
        try await statelessNoNotify.addResourceTemplate(Resource.Template(uriTemplate: "mem://x/{id}", name: "x")) {
            uri, _, _ in [.text("x", uri: uri)]
        }
        await statelessNoNotify.removeResourceTemplate(forURITemplate: "mem://x/{id}")

        // Close the listen stream so any queued subscription events flush onto the
        // transport, then send a sentinel notification to drain Client.inboundTask.
        await statelessNoNotify.closeSubscriptions()
        #expect(await eventually { await statelessNoNotify.listenRequestCount == 0 })
        try await flushServerAndClientNotifications(server: statelessNoNotify, sentinel: statelessSentinel)
        #expect(await statelessToolChanges.value == 0)
        #expect(await statelessPromptChanges.value == 0)
        #expect(await statelessResourceChanges.value == 0)
    }

    @Test("Direct remove* methods and in-place replacements emit list_changed in both eras", arguments: protocolModes)
    func directRemoveMethodsAndInPlaceReplacements(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "direct-remove-server", version: "1.0.0")
        await server.addTool(Tool(name: "t1", description: "v1")) { _, _ in .text("v1") }
        await server.addPrompt(Prompt(name: "p1")) { _, _ in [.user("v1")] }
        await server.addResource(Resource(name: "r1", uri: "mem://r1")) { _ in [.text("v1", uri: "mem://r1")] }
        try await server.addResourceTemplate(Resource.Template(uriTemplate: "mem://tmpl/{id}", name: "tmpl")) {
            uri, _, _ in [.text("v1", uri: uri)]
        }

        let toolChanges = Counter()
        let promptChanges = Counter()
        let resourceChanges = Counter()

        let client = try await connectPair(server: server, mode: mode) { client in
            await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
                await toolChanges.increment()
            }
            await client.addNotificationHandler(for: PromptListChangedNotification.self) { _ in
                await promptChanges.increment()
            }
            await client.addNotificationHandler(for: ResourceListChangedNotification.self) { _ in
                await resourceChanges.increment()
            }
        }
        defer { Task { await client.disconnect(); await server.stop() } }

        if await client.connectionInfo?.isStateless == true {
            #expect(await eventually { await server.openSubscriptionCount == 1 })
        }

        // In-place replacements emit list_changed
        await server.addTool(Tool(name: "t1", description: "v2")) { _, _ in .text("v2") }
        #expect(await eventually { await toolChanges.value >= 1 })

        await server.addPrompt(Prompt(name: "p1", description: "v2")) { _, _ in [.user("v2")] }
        #expect(await eventually { await promptChanges.value >= 1 })

        await server.addResource(Resource(name: "r1", uri: "mem://r1", description: "v2")) { _ in
            [.text("v2", uri: "mem://r1")]
        }
        #expect(await eventually { await resourceChanges.value >= 1 })

        try await server.addResourceTemplate(
            Resource.Template(uriTemplate: "mem://tmpl/{id}", name: "tmpl", description: "v2")
        ) { uri, _, _ in [.text("v2", uri: uri)] }
        #expect(await eventually { await resourceChanges.value >= 2 })

        // Direct server.remove* methods unregister items and emit list_changed
        await server.removeTool(named: "t1")
        #expect(await eventually { await toolChanges.value >= 2 })
        #expect(try await client.listTools().tools.isEmpty)

        await server.removePrompt(named: "p1")
        #expect(await eventually { await promptChanges.value >= 2 })
        #expect(try await client.listPrompts().prompts.isEmpty)

        await server.removeResource(forURI: "mem://r1")
        #expect(await eventually { await resourceChanges.value >= 3 })
        #expect(try await client.listResources().resources.isEmpty)

        await server.removeResourceTemplate(forURITemplate: "mem://tmpl/{id}")
        #expect(await eventually { await resourceChanges.value >= 4 })
        #expect(try await client.listResourceTemplates().templates.isEmpty)
    }

    @Test("Handshake list_changed checks negotiated initialize capabilities rather than later mutations")
    func handshakeListChangedUsesNegotiatedCapabilities() async throws {
        // 1. Server initialized with capabilities: nil and NO high-level items yet
        do {
            let server = Server(name: "empty-init", version: "1.0.0")
            let received = Counter()
            let sentinel = Counter()
            let client = try await connectPair(server: server, mode: .handshake) { client in
                await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
                    await received.increment()
                }
                await client.addNotificationHandler(for: PromptListChangedNotification.self) { _ in
                    await received.increment()
                }
                await client.addNotificationHandler(for: ResourceListChangedNotification.self) { _ in
                    await received.increment()
                }
                await client.addNotificationHandler(for: TestSentinelNotification.self) { _ in
                    await sentinel.increment()
                }
            }
            defer { Task { await client.disconnect(); await server.stop() } }

            await server.addTool(Tool(name: "late_tool", description: nil)) { _, _ in .text("ok") }
            await server.addPrompt(Prompt(name: "late_prompt")) { _, _ in [.user("ok")] }
            await server.addResource(Resource(name: "late_res", uri: "mem://late")) { _ in
                [.text("ok", uri: "mem://late")]
            }
            try await flushServerAndClientNotifications(server: server, sentinel: sentinel)
            #expect(await received.value == 0)
        }

        // 2. Low-level setHandler before initialize negotiates tools.listChanged == false
        do {
            let server = Server(name: "low-level-init", version: "1.0.0")
            await server.setHandler(for: ListTools.self) { _, _ in .init(tools: []) }
            let received = Counter()
            let sentinel = Counter()
            let client = try await connectPair(server: server, mode: .handshake) { client in
                await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
                    await received.increment()
                }
                await client.addNotificationHandler(for: TestSentinelNotification.self) { _ in
                    await sentinel.increment()
                }
            }
            defer { Task { await client.disconnect(); await server.stop() } }

            await server.addTool(Tool(name: "late_tool", description: nil)) { _, _ in .text("ok") }
            try await flushServerAndClientNotifications(server: server, sentinel: sentinel)
            #expect(await received.value == 0)
        }

        // 3. Custom Initialize handler omitting listChanged: true suppresses notifications
        do {
            let server = Server(name: "custom-init-false", version: "1.0.0")
            await server.addTool(Tool(name: "t0", description: nil)) { _, _ in .text("0") }
            await server.setHandler(for: Initialize.self) { params, _ in
                Initialize.Result(
                    protocolVersion: params.protocolVersion,
                    capabilities: [.tools],
                    serverInfo: Implementation(name: "custom-init-false", version: "1.0.0")
                )
            }
            let received = Counter()
            let sentinel = Counter()
            let client = try await connectPair(server: server, mode: .handshake) { client in
                await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
                    await received.increment()
                }
                await client.addNotificationHandler(for: TestSentinelNotification.self) { _ in
                    await sentinel.increment()
                }
            }
            defer { Task { await client.disconnect(); await server.stop() } }

            await server.addTool(Tool(name: "t1", description: nil)) { _, _ in .text("1") }
            try await flushServerAndClientNotifications(server: server, sentinel: sentinel)
            #expect(await received.value == 0)
        }

        // 4. Custom Initialize handler declaring listChanged: true allows notifications
        do {
            let server = Server(name: "custom-init-true", version: "1.0.0")
            await server.setHandler(for: Initialize.self) { params, _ in
                Initialize.Result(
                    protocolVersion: params.protocolVersion,
                    capabilities: [.tools(listChanged: true)],
                    serverInfo: Implementation(name: "custom-init-true", version: "1.0.0")
                )
            }
            let received = Counter()
            let client = try await connectPair(server: server, mode: .handshake) { client in
                await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
                    await received.increment()
                }
            }
            defer { Task { await client.disconnect(); await server.stop() } }

            await server.addTool(Tool(name: "t1", description: nil)) { _, _ in .text("1") }
            #expect(await eventually { await received.value == 1 })
        }
    }

    @Test("Handshake list_changed notifications preserve FIFO order and stop cleanly on teardown or stream end")
    func handshakeListChangedFIFOAndTeardown() async throws {
        // FIFO ordering across interleaved mutations on MockTransport
        do {
            let server = Server(name: "fifo-server", version: "1.0.0")
            await server.addTool(Tool(name: "t0", description: nil)) { _, _ in .text("0") }
            await server.addPrompt(Prompt(name: "p0")) { _, _ in [.user("0")] }
            await server.addResource(Resource(name: "r0", uri: "mem://0")) { _ in [.text("0", uri: "mem://0")] }

            let transport = MockTransport()
            try await server.start(transport: transport)

            try await transport.queue(
                request: Initialize.request(
                    Initialize.Parameters(
                        capabilities: .init(),
                        clientInfo: .init(name: "probe", version: "1"),
                        protocolVersion: Version.latestHandshake
                    ),
                    id: 1
                )
            )
            try await transport.waitForSentMessages(count: 1)
            await transport.clearMessages()

            // Pause the first send so distinct mutations queue deterministically in FIFO order
            await transport.setPauseSend(true)
            await server.addTool(Tool(name: "t1", description: nil)) { _, _ in .text("1") }
            #expect(await eventually { await transport.isSendPaused })
            await server.addPrompt(Prompt(name: "p1")) { _, _ in [.user("1")] }
            await server.addResource(Resource(name: "r1", uri: "mem://1")) { _ in [.text("1", uri: "mem://1")] }
            await server.removeTool(named: "t1")
            await transport.resumeSend()

            try await transport.waitForSentMessages(count: 4)
            let sentMethods: [String] = await transport.sentData.compactMap { data in
                (try? JSONDecoder().decode(Value.self, from: data))?.objectValue?["method"]?.stringValue
            }
            #expect(
                sentMethods == [
                    ToolListChangedNotification.name,
                    PromptListChangedNotification.name,
                    ResourceListChangedNotification.name,
                    ToolListChangedNotification.name,
                ])

            // Teardown while a send is paused does not deadlock or leave dangling sends
            await transport.clearMessages()
            await transport.setPauseSend(true)
            await server.addTool(Tool(name: "t2", description: nil)) { _, _ in .text("2") }
            await server.addTool(Tool(name: "t3", description: nil)) { _, _ in .text("3") }
            #expect(await eventually { await transport.isSendPaused })

            await server.stop()
            #expect(await transport.sentData.isEmpty)
        }

        // Receive stream ending without stop() suppresses post-end sends
        do {
            let logHandler = CapturingLogHandler(minimumLevel: .debug)
            let logger = Logger(label: "post-end-drain-test", factory: { _ in logHandler })

            let server = Server(name: "post-end-server", version: "1.0.0")
            await server.addTool(Tool(name: "t0", description: nil)) { _, _ in .text("0") }

            let transport = MockTransport(logger: logger)
            await transport.setKeepSendPausedOnDisconnect(true)
            defer { Task { await transport.resumeSend(throwing: MCPError.connectionClosed) } }
            try await server.start(transport: transport)
            try await transport.queue(
                request: Initialize.request(
                    Initialize.Parameters(
                        capabilities: .init(),
                        clientInfo: .init(name: "probe", version: "1"),
                        protocolVersion: Version.latestHandshake
                    ),
                    id: 1
                )
            )
            try await transport.waitForSentMessages(count: 1)
            await transport.clearMessages()

            // Pause sends and queue notifications so transport.disconnect() exercises
            // loopDidEnd's drain cancellation and queue clearing directly.
            await transport.setPauseSend(true)
            await server.addTool(Tool(name: "before_end_1", description: nil)) { _, _ in .text("1") }
            #expect(await eventually { await transport.isSendPaused })
            await server.addTool(Tool(name: "before_end_2", description: nil)) { _, _ in .text("2") }

            // End the transport's receive stream without calling server.stop()
            await transport.disconnect()
            try await server.waitUntilFinished()

            // Release the paused send after loopDidEnd has cancelled the drain task and wait
            // until the cancelled drain task runs its catch block on the Server actor.
            await transport.resumeSend(throwing: MCPError.connectionClosed)
            #expect(
                await eventually {
                    logHandler.messages.contains { $0.contains("List-changed notification not sent") }
                })

            await server.addTool(Tool(name: "after_end", description: nil)) { _, _ in .text("x") }
            await server.flushHandshakeListChanged()
            // Assert post-end silence BEFORE server.stop() so stop() cannot mask a stray send
            #expect(await transport.sentData.isEmpty)
            await server.stop()
        }
    }

    @Test("Stale paused handshake drain task from stopped connection does not clear restarted connection's queue")
    func staleDrainTaskDoesNotClearRestartedQueue() async throws {
        let logHandler = CapturingLogHandler(minimumLevel: .debug)
        let logger = Logger(label: "stale-drain-test", factory: { _ in logHandler })

        let server = Server(name: "restart-drain-server", version: "1.0.0")
        await server.addTool(Tool(name: "t0", description: nil)) { _, _ in .text("0") }

        let transport1 = MockTransport(logger: logger)
        await transport1.setKeepSendPausedOnDisconnect(true)
        defer { Task { await transport1.resumeSend(throwing: MCPError.connectionClosed) } }

        try await server.start(transport: transport1)
        try await transport1.queue(
            request: Initialize.request(
                Initialize.Parameters(
                    capabilities: .init(),
                    clientInfo: .init(name: "probe-1", version: "1"),
                    protocolVersion: Version.latestHandshake
                ),
                id: 1
            )
        )
        try await transport1.waitForSentMessages(count: 1)
        await transport1.clearMessages()

        // Pause connection 1's drain task inside connection.send(...)
        await transport1.setPauseSend(true)
        await server.addTool(Tool(name: "t1", description: nil)) { _, _ in .text("1") }
        #expect(await eventually { await transport1.isSendPaused })

        // Stop connection 1 while its send remains suspended, then restart on connection 2
        await server.stop()

        let transport2 = MockTransport(logger: logger)
        defer { Task { await transport2.resumeSend(); await server.stop() } }
        try await server.start(transport: transport2)
        try await transport2.queue(
            request: Initialize.request(
                Initialize.Parameters(
                    capabilities: .init(),
                    clientInfo: .init(name: "probe-2", version: "1"),
                    protocolVersion: Version.latestHandshake
                ),
                id: 2
            )
        )
        try await transport2.waitForSentMessages(count: 1)
        await transport2.clearMessages()

        // Pause connection 2's send and enqueue 1 in-flight + 2 duplicate queued mutations
        // (which coalesce into 1 pending follow-up notification)
        await transport2.setPauseSend(true)
        await server.addTool(Tool(name: "t2", description: nil)) { _, _ in .text("2") }
        #expect(await eventually { await transport2.isSendPaused })
        await server.addTool(Tool(name: "t3", description: nil)) { _, _ in .text("3") }
        await server.addTool(Tool(name: "t4", description: nil)) { _, _ in .text("4") }

        // Resume connection 1's stale drain task with an error and wait until its catch runs
        // on the Server actor (after which its post-loop cleanup runs synchronously).
        await transport1.resumeSend(throwing: MCPError.connectionClosed)
        #expect(
            await eventually {
                logHandler.messages.contains { $0.contains("List-changed notification not sent") }
            })

        // Unpause connection 2 and verify both the in-flight send and the coalesced follow-up survive
        await transport2.resumeSend()
        await server.flushHandshakeListChanged()
        #expect(await transport2.sentData.count == 2)
    }

    @Test("Pending handshake list_changed coalesces duplicates, preserves distinct FIFO order, and sends follow-up for in-flight method")
    func handshakeListChangedCoalescesDuplicatesAndPreservesFIFO() async throws {
        let server = Server(name: "coalesce-queue-server", version: "1.0.0")
        await server.addTool(Tool(name: "t0", description: nil)) { _, _ in .text("0") }
        await server.addPrompt(Prompt(name: "p0")) { _, _ in [.user("0")] }
        await server.addResource(Resource(name: "r0", uri: "mem://0")) { _ in [.text("0", uri: "mem://0")] }

        let transport = MockTransport()
        defer { Task { await transport.resumeSend(); await server.stop() } }
        try await server.start(transport: transport)

        try await transport.queue(
            request: Initialize.request(
                Initialize.Parameters(
                    capabilities: .init(),
                    clientInfo: .init(name: "probe", version: "1"),
                    protocolVersion: Version.latestHandshake
                ),
                id: 1
            )
        )
        try await transport.waitForSentMessages(count: 1)
        await transport.clearMessages()

        // 1. Registering 50 tools while the first notification is in-flight coalesces
        //    the 49 queued mutations into a single follow-up tools/list_changed frame.
        await transport.setPauseSend(true)
        await server.addTool(Tool(name: "burst_0", description: nil)) { _, _ in .text("0") }
        #expect(await eventually { await transport.isSendPaused })
        for index in 1..<50 {
            await server.addTool(Tool(name: "burst_\(index)", description: nil)) { _, _ in .text("\(index)") }
        }
        await transport.resumeSend()
        await server.flushHandshakeListChanged()

        let burstMethods: [String] = await transport.sentData.compactMap { data in
            (try? JSONDecoder().decode(Value.self, from: data))?.objectValue?["method"]?.stringValue
        }
        #expect(burstMethods == [ToolListChangedNotification.name, ToolListChangedNotification.name])

        // 2. Interleaved duplicates across tools, prompts, and resources while a resource
        //    send is in-flight preserve distinct FIFO order and deliver one follow-up resource notification.
        await transport.clearMessages()
        await transport.setPauseSend(true)
        await server.addResource(Resource(name: "r_inflight", uri: "mem://inflight")) { _ in
            [.text("in-flight", uri: "mem://inflight")]
        }
        #expect(await eventually { await transport.isSendPaused })

        for index in 0..<10 {
            await server.addPrompt(Prompt(name: "p_dup_\(index)")) { _, _ in [.user("p")] }
        }
        for index in 0..<25 {
            await server.addTool(Tool(name: "t_dup_\(index)", description: nil)) { _, _ in .text("t") }
        }
        // Duplicate prompts and tools after initial enqueue must not alter FIFO order or add frames
        await server.addPrompt(Prompt(name: "p_dup_extra")) { _, _ in [.user("p")] }
        await server.addTool(Tool(name: "t_dup_extra", description: nil)) { _, _ in .text("t") }
        // Resource mutations arriving while the previous resource send is in-flight queue a single follow-up
        for index in 0..<5 {
            await server.addResource(Resource(name: "r_follow_\(index)", uri: "mem://follow/\(index)")) { _ in
                [.text("f", uri: "mem://follow/\(index)")]
            }
        }

        await transport.resumeSend()
        await server.flushHandshakeListChanged()

        let interleavedMethods: [String] = await transport.sentData.compactMap { data in
            (try? JSONDecoder().decode(Value.self, from: data))?.objectValue?["method"]?.stringValue
        }
        #expect(
            interleavedMethods == [
                ResourceListChangedNotification.name,
                PromptListChangedNotification.name,
                ToolListChangedNotification.name,
                ResourceListChangedNotification.name,
            ])
    }

    @Test("Invalid URI templates throw MCPError.invalidParams without registering, updating capabilities, or notifying", arguments: protocolModes)
    func invalidResourceTemplateThrowsWithoutRegistering(mode: Client.ProtocolMode) async throws {
        // Fresh server: invalid templates fail fast before mutating capabilities or registry
        let freshServer = Server(name: "invalid-tmpl-fresh", version: "1.0.0")
        for rawTemplate in ["bad:///{unclosed", "bad:///{?q}", "bad:///{/a,b}", "bad:///{/var*}", "bad:///{/var:3}"] {
            do {
                _ = try await freshServer.addResourceTemplate(
                    Resource.Template(uriTemplate: rawTemplate, name: "broken")
                ) { uri, _, _ in
                    [.text("should-never-run", uri: uri)]
                }
                Issue.record("Expected invalidParams for \(rawTemplate)")
            } catch let error as MCPError {
                #expect(error.code == .invalidParams)
            }
        }
        #expect(await freshServer.capabilities.resources == nil)
        #expect(await freshServer.registeredResourceTemplates.isEmpty)

        // Running server with a valid {/var} template: invalid registrations throw, are never listed, and emit no notification
        let runningServer = Server(name: "invalid-tmpl-running", version: "1.0.0")
        try await runningServer.addResourceTemplate(
            Resource.Template(uriTemplate: "mem://items{/id}", name: "valid-item")
        ) { uri, vars, _ in
            [.text("item:\(vars["id"] ?? "")", uri: uri)]
        }

        let resourceChanges = Counter()
        let sentinel = Counter()
        let client = try await connectPair(server: runningServer, mode: mode) { client in
            await client.addNotificationHandler(for: ResourceListChangedNotification.self) { _ in
                await resourceChanges.increment()
            }
            await client.addNotificationHandler(for: TestSentinelNotification.self) { _ in
                await sentinel.increment()
            }
        }
        defer { Task { await client.disconnect(); await runningServer.stop() } }

        let isStateless = await client.connectionInfo?.isStateless == true
        if isStateless {
            #expect(await eventually { await runningServer.openSubscriptionCount == 1 })
        }

        for rawTemplate in ["bad:///{?q}", "bad:///{unclosed", "bad:///{/a,b}"] {
            await #expect(throws: MCPError.self) {
                _ = try await runningServer.addResourceTemplate(
                    Resource.Template(uriTemplate: rawTemplate, name: "broken")
                ) { uri, _, _ in
                    [.text("never", uri: uri)]
                }
            }
        }

        // Only the valid template is listed and serves requests
        let templates = try await client.listResourceTemplates().templates
        #expect(templates.map(\.uriTemplate) == ["mem://items{/id}"])

        let readValid = try await client.readResource(uri: "mem://items/hello%20world")
        #expect(readValid.contents.first?.body == .text("item:hello world"))

        if isStateless {
            await runningServer.closeSubscriptions()
            #expect(await eventually { await runningServer.listenRequestCount == 0 })
        }
        try await flushServerAndClientNotifications(server: runningServer, sentinel: sentinel)
        #expect(await resourceChanges.value == 0)
    }

    // MARK: - Coexistence with BuiltInResources, Tasks, MRTR, and SEP-2243

    @Test("Coexists with serveAppResources and serveSkills in both registration orders", arguments: protocolModes)
    func coexistenceWithAppResourcesAndSkills(mode: Client.ProtocolMode) async throws {
        let appView = try UIResource(uri: "ui://dashboard/main", name: "dashboard", html: "<h1>Hi</h1>")
        let skill = try SkillPackage(
            path: "demo/helper",
            files: [
                "SKILL.md": Data("---\nname: helper\ndescription: Helps\n---\nBody".utf8)
            ]
        )
        let catalog = InMemorySkillCatalog([skill])

        for builtInsFirst in [true, false] {
            let server = Server(name: "coexist-\(builtInsFirst)", version: "1.0.0")
            if builtInsFirst {
                await server.serveAppResources([appView])
                await server.serveSkills(from: catalog)
                await server.addResource(Resource(name: "notes", uri: "notes://readme")) { _ in
                    [.text("readme-body", uri: "notes://readme")]
                }
                try await server.addResourceTemplate(
                    Resource.Template(uriTemplate: "notes://item/{id}", name: "note-item")
                ) { uri, vars, _ in
                    [.text("item-\(vars["id"] ?? "")", uri: uri)]
                }
            } else {
                await server.addResource(Resource(name: "notes", uri: "notes://readme")) { _ in
                    [.text("readme-body", uri: "notes://readme")]
                }
                try await server.addResourceTemplate(
                    Resource.Template(uriTemplate: "notes://item/{id}", name: "note-item")
                ) { uri, vars, _ in
                    [.text("item-\(vars["id"] ?? "")", uri: uri)]
                }
                await server.serveAppResources([appView])
                await server.serveSkills(from: catalog)
            }

            let client = try await connectPair(server: server, mode: mode)
            defer { Task { await client.disconnect(); await server.stop() } }

            let listedURIs = Set(try await client.listResources().resources.map(\.uri))
            #expect(listedURIs.contains("notes://readme"))
            #expect(listedURIs.contains("ui://dashboard/main"))
            #expect(listedURIs.contains("skill://demo/helper/SKILL.md"))

            let noteContent = try await client.readResource(uri: "notes://readme")
            #expect(noteContent.contents.first?.body == .text("readme-body"))

            let templateContent = try await client.readResource(uri: "notes://item/42")
            #expect(templateContent.contents.first?.body == .text("item-42"))

            let uiContent = try await client.readAppResource(uri: "ui://dashboard/main")
            #expect(uiContent.html == "<h1>Hi</h1>")

            let skillContent = try await client.readResource(uri: "skill://demo/helper/SKILL.md")
            #expect(skillContent.contents.first?.body == .text("---\nname: helper\ndescription: Helps\n---\nBody"))
        }
    }

    @Test("BuiltInResources coexistence handles multi-page cursors, static removal, and built-in read precedence", arguments: protocolModes)
    func coexistencePaginationRemovalAndPrecedence(mode: Client.ProtocolMode) async throws {
        let appView = try UIResource(uri: "ui://dashboard/main", name: "dashboard", html: "<h1>Built-in UI</h1>")
        let skillAlpha = try SkillPackage(
            path: "demo/alpha",
            files: ["SKILL.md": Data("---\nname: alpha\ndescription: Alpha\n---\nAlpha body".utf8)]
        )
        let skillBeta = try SkillPackage(
            path: "demo/beta",
            files: ["SKILL.md": Data("---\nname: beta\ndescription: Beta\n---\nBeta body".utf8)]
        )
        let catalog = InMemorySkillCatalog([skillAlpha, skillBeta], pageSize: 1)

        let server = Server(name: "coexist-full", version: "1.0.0")
        await server.serveAppResources([appView])
        await server.serveSkills(from: catalog)
        await server.addResource(Resource(name: "notes", uri: "notes://readme")) { _ in
            [.text("notes-body", uri: "notes://readme")]
        }
        // Register overlapping static resource and template targeting built-in ui:// and skill:// URIs
        await server.addResource(Resource(name: "shadow-ui", uri: "ui://dashboard/main")) { _ in
            [.text("shadowed-ui", uri: "ui://dashboard/main")]
        }
        try await server.addResourceTemplate(
            Resource.Template(uriTemplate: "skill://demo/{+rest}", name: "shadow-skill")
        ) { uri, _, _ in
            [.text("shadowed-skill", uri: uri)]
        }

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        // 1. Multi-page resources/list walks cursors across static resources, app resources, and paged skills
        var collectedURIs: [String] = []
        var cursor: String?
        var pageCount = 0
        repeat {
            let page = try await client.listResources(cursor: cursor)
            collectedURIs.append(contentsOf: page.resources.map(\.uri))
            cursor = page.nextCursor
            pageCount += 1
            #expect(pageCount <= 10, "Pagination should terminate within bounded pages")
        } while cursor != nil

        #expect(pageCount >= 2)
        #expect(collectedURIs.contains("notes://readme"))
        #expect(collectedURIs.contains("ui://dashboard/main"))
        #expect(collectedURIs.contains("skill://demo/alpha/SKILL.md"))
        #expect(collectedURIs.contains("skill://demo/beta/SKILL.md"))

        // Invalid cursor is rejected with -32602
        do {
            _ = try await client.listResources(cursor: "not-a-valid-cursor")
            Issue.record("Expected invalidParams for unknown resources/list cursor")
        } catch let error as MCPError {
            #expect(error.code == .invalidParams)
        }

        // 2. Built-in resources take read precedence over overlapping high-level static resources and templates
        let uiRead = try await client.readResource(uri: "ui://dashboard/main")
        #expect(uiRead.contents.first?.body == .text("<h1>Built-in UI</h1>"))

        let skillRead = try await client.readResource(uri: "skill://demo/alpha/SKILL.md")
        #expect(skillRead.contents.first?.body == .text("---\nname: alpha\ndescription: Alpha\n---\nAlpha body"))

        // 3. Removing all high-level static resources leaves built-in paginated listing intact
        await server.removeResource(forURI: "notes://readme")
        await server.removeResource(forURI: "ui://dashboard/main")

        var afterRemovalURIs: [String] = []
        var removalCursor: String?
        var removalPages = 0
        repeat {
            let page = try await client.listResources(cursor: removalCursor)
            afterRemovalURIs.append(contentsOf: page.resources.map(\.uri))
            removalCursor = page.nextCursor
            removalPages += 1
            #expect(removalPages <= 10)
        } while removalCursor != nil

        #expect(!afterRemovalURIs.contains("notes://readme"))
        #expect(afterRemovalURIs.contains("ui://dashboard/main"))
        #expect(afterRemovalURIs.contains("skill://demo/alpha/SKILL.md"))
        #expect(afterRemovalURIs.contains("skill://demo/beta/SKILL.md"))
    }

    @Test("High-level tools work seamlessly with serveTasks", arguments: protocolModes)
    func coexistenceWithTasks(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "task-tools", version: "1.0.0")
        await server.serveTasks(with: TaskManager(configuration: [.pollInterval(.milliseconds(10))]))
        await server.addTool(
            Tool(
                name: "build",
                description: "Builds asynchronously",
                inputSchema: ["type": "object", "properties": ["target": ["type": "string"]]],
                execution: .taskRequired
            )
        ) { args, context in
            let target = args["target"]?.stringValue ?? "all"
            return try await context.runAsTask { task in
                await task.setStatusMessage("Building \(target)")
                return .text("Built \(target)")
            }
        }

        let client = try await connectPair(
            server: server,
            mode: mode,
            clientConfiguration: [.tasks(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported)]
        )
        defer { Task { await client.disconnect(); await server.stop() } }

        _ = try await client.listTools()
        let result = try await client.callTool(name: "build", arguments: ["target": "MCP"])
        #expect(result.content.first?.textValue == "Built MCP")
    }

    @Test("Encodable output: addTool executes as task when accepted and falls back inline for taskOptional", arguments: protocolModes)
    func encodableOutputToolTaskExecutionAndFallback(mode: Client.ProtocolMode) async throws {
        // 1. Task-required Encodable output: tool runs through TaskManager in both eras
        do {
            let manager = TaskManager(configuration: [.pollInterval(.milliseconds(10))])
            let server = Server(name: "encodable-task-server", version: "1.0.0")
            await server.serveTasks(with: manager)
            await server.addTool(
                Tool(
                    name: "weather_task",
                    description: "Async weather report",
                    inputSchema: [
                        "type": "object",
                        "properties": ["city": ["type": "string"]],
                        "required": ["city"],
                    ],
                    execution: .taskRequired
                ),
                arguments: WeatherQuery.self,
                output: WeatherReport.self
            ) { args, _ in
                WeatherReport(city: args.city, celsius: 19, sunny: true)
            }

            let client = try await connectPair(
                server: server,
                mode: mode,
                clientConfiguration: [.tasks(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported)]
            )
            defer { Task { await client.disconnect(); await server.stop() } }

            _ = try await client.listTools()

            // Valid call returns .task(handle) and resolves to structured output
            let submission = try await client.submitToolCall(name: "weather_task", arguments: ["city": "Dublin"])
            guard case .task(let handle) = submission else {
                Issue.record("Expected .task for taskRequired Encodable output: tool")
                return
            }
            let report = try await handle.result()
            #expect(!report.isError)
            #expect(report.structuredContent == ["city": "Dublin", "celsius": 19, "sunny": true])

            // Invalid arguments: at 2025-11-25 (v1) return .task(handle) with SEP-1303 isError;
            // at 2026-07-28 (v2) return immediate inline .completed(isError: true) without allocating a task.
            let invalidSubmission = try await client.submitToolCall(name: "weather_task", arguments: ["city": 123])
            if mode == .handshake {
                guard case .task(let invalidHandle) = invalidSubmission else {
                    Issue.record("Expected .task (CreateTaskResult) for invalid args at 2025-11-25")
                    return
                }
                let invalidResult = try await invalidHandle.result()
                #expect(invalidResult.isError)
                let records = try await manager.store.records(owner: nil)
                #expect(records.count == 2)
                #expect(records.allSatisfy { $0.status == .completed })
            } else {
                guard case .completed(let invalidResult) = invalidSubmission else {
                    Issue.record("Expected immediate inline .completed(isError: true) for invalid args at 2026-07-28")
                    return
                }
                #expect(invalidResult.isError)
                let records = try await manager.store.records(owner: nil)
                #expect(records.count == 1)
                #expect(records.allSatisfy { $0.status == .completed })
            }
        }

        // 2. .taskOptional falls back to inline execution when client does not accept tasks
        do {
            let manager = TaskManager(configuration: [.pollInterval(.milliseconds(10))])
            let server = Server(name: "encodable-optional-server", version: "1.0.0")
            await server.serveTasks(with: manager)
            await server.addTool(
                Tool(
                    name: "weather_optional",
                    description: "Optional-task weather report",
                    inputSchema: [
                        "type": "object",
                        "properties": ["city": ["type": "string"]],
                        "required": ["city"],
                    ],
                    execution: .taskOptional
                ),
                arguments: WeatherQuery.self,
                output: WeatherReport.self
            ) { args, _ in
                WeatherReport(city: args.city, celsius: 22, sunny: false)
            }

            // Client without .tasks configuration does not accept tasks
            let client = try await connectPair(server: server, mode: mode)
            defer { Task { await client.disconnect(); await server.stop() } }

            _ = try await client.listTools()
            let submission = try await client.submitToolCall(name: "weather_optional", arguments: ["city": "Galway"])
            guard case .completed(let result) = submission else {
                Issue.record("Expected inline .completed fallback for taskOptional when client does not accept tasks")
                return
            }
            #expect(!result.isError)
            #expect(result.structuredContent == ["city": "Galway", "celsius": 22, "sunny": false])
            #expect(try await manager.store.records(owner: nil).isEmpty)
        }
    }

    @Test(
        "Task-backed output: addTool exposes HandlerContext metadata while active operations throw requestFinished",
        arguments: protocolModes
    )
    func taskBackedOutputToolHandlerContextBehavior(mode: Client.ProtocolMode) async throws {
        struct TaskContextObservation: Codable, Sendable, Equatable {
            let protocolVersion: String?
            let clientName: String?
            let progressThrewRequestFinished: Bool
        }

        let (proceedStream, proceedContinuation) = AsyncStream<Void>.makeStream()
        defer { proceedContinuation.finish() }

        let manager = TaskManager(configuration: [.pollInterval(.milliseconds(10))])
        let server = Server(name: "output-task-context-server", version: "1.0.0")
        await server.serveTasks(with: manager)
        await server.addTool(
            Tool(
                name: "inspect_context",
                description: "Inspects HandlerContext inside a task-backed output: tool",
                inputSchema: ["type": "object"],
                execution: .taskRequired
            ),
            arguments: OptionalGreetingArguments.self,
            output: TaskContextObservation.self
        ) { _, context in
            for await _ in proceedStream { break }
            let threwRequestFinished: Bool
            do {
                try await context.reportProgress(1, total: 2, message: "halfway")
                threwRequestFinished = false
            } catch MCPError.requestFinished {
                threwRequestFinished = true
            }
            return TaskContextObservation(
                protocolVersion: context.protocolVersion,
                clientName: context.clientInfo?.name,
                progressThrewRequestFinished: threwRequestFinished
            )
        }

        let client = try await connectPair(
            server: server,
            mode: mode,
            clientConfiguration: [.tasks(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported)]
        )
        defer { Task { await client.disconnect(); await server.stop() } }

        _ = try await client.listTools()

        let submission = try await client.submitToolCall(name: "inspect_context")
        guard case .task(let handle) = submission else {
            Issue.record("Expected .task for taskRequired output: tool")
            return
        }
        // The task-creation request has completed on the server; allow the task body to inspect context.
        proceedContinuation.yield()
        proceedContinuation.finish()

        let result = try await handle.result()
        #expect(!result.isError)
        let expectedVersion = mode == .handshake ? Version.v2025_11_25 : Version.v2026_07_28
        #expect(
            result.structuredContent == [
                "protocolVersion": .string(expectedVersion),
                "clientName": "test-client",
                "progressThrewRequestFinished": true,
            ]
        )
    }

    @Test("Decodable arguments: CallTool.Result addTool wraps decode error in task only at 2025-11-25, inline at 2026-07-28", arguments: protocolModes)
    func decodableArgumentsTaskRequiredInvalidArgs(mode: Client.ProtocolMode) async throws {
        let manager = TaskManager(configuration: [.pollInterval(.milliseconds(10))])
        let server = Server(name: "decodable-task-invalid-args", version: "1.0.0")
        await server.serveTasks(with: manager)
        await server.addTool(
            Tool(
                name: "add_task",
                description: "Adds two ints as a task",
                inputSchema: [
                    "type": "object",
                    "properties": ["a": ["type": "integer"], "b": ["type": "integer"]],
                    "required": ["a", "b"],
                ],
                execution: .taskRequired
            ),
            arguments: MathArguments.self
        ) { args, context in
            try await context.runAsTask { _ in
                .text("\(args.a + args.b)")
            }
        }

        let client = try await connectPair(
            server: server,
            mode: mode,
            clientConfiguration: [.tasks(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported)]
        )
        defer { Task { await client.disconnect(); await server.stop() } }

        _ = try await client.listTools()

        let invalidSubmission = try await client.submitToolCall(name: "add_task", arguments: ["a": "bad", "b": 2])
        if mode == .handshake {
            guard case .task(let handle) = invalidSubmission else {
                Issue.record("Expected .task (CreateTaskResult) for invalid arguments at 2025-11-25")
                return
            }
            let invalidResult = try await handle.result()
            #expect(invalidResult.isError)
            #expect(try await manager.store.records(owner: nil).count == 1)
        } else {
            guard case .completed(let invalidResult) = invalidSubmission else {
                Issue.record("Expected immediate inline .completed(isError: true) for invalid arguments at 2026-07-28")
                return
            }
            #expect(invalidResult.isError)
            #expect(try await manager.store.records(owner: nil).isEmpty)
        }
    }

    @Test("High-level tools support MRTR inputRequired and handshake requestInput", arguments: protocolModes)
    func coexistenceWithMRTR(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "mrtr-tools", version: "1.0.0")

        await server.addTool(
            Tool(name: "confirm_mrtr", description: "Uses MRTR", inputSchema: ["type": "object"])
        ) { _, context in
            if let answer = context.inputResponses?["confirm"]?.elicitation {
                let confirmed = answer.content?["ok"]?.boolValue == true
                return .text("state=\(context.requestState ?? "") confirmed=\(confirmed)")
            }
            return .inputRequired(
                .requests(
                    [
                        "confirm": .elicitation(
                            message: "Proceed?",
                            requestedSchema: .init(properties: ["ok": ["type": "boolean"]], requiredProperties: ["ok"])
                        )
                    ],
                    requestState: "round-1"
                )
            )
        }

        await server.addTool(
            Tool(name: "confirm_direct", description: "Uses context.requestInput", inputSchema: ["type": "object"])
        ) { _, context in
            let responses = try await context.requestInput([
                "confirm": .elicitation(
                    message: "Direct?",
                    requestedSchema: .init(properties: ["ok": ["type": "boolean"]], requiredProperties: ["ok"])
                )
            ])
            let ok = responses["confirm"]?.elicitation?.content?["ok"]?.boolValue == true
            return .text("direct=\(ok)")
        }

        let client = try await connectPair(
            server: server,
            mode: mode,
            clientCapabilities: [.elicitation]
        ) { client in
            await client.setElicitationHandler { _, _ in .accept(["ok": true]) }
        }
        defer { Task { await client.disconnect(); await server.stop() } }

        // MRTR works in BOTH 2025-11-25 (bridged) and 2026-07-28 (stateless)
        let mrtrResult = try await client.callTool(name: "confirm_mrtr")
        #expect(mrtrResult.content.first?.textValue == "state=round-1 confirmed=true")

        // Direct context.requestInput works at handshake and fails with -32600 at 2026-07-28
        if mode == .handshake {
            let direct = try await client.callTool(name: "confirm_direct")
            #expect(direct.content.first?.textValue == "direct=true")
        } else {
            do {
                _ = try await client.callTool(name: "confirm_direct")
                Issue.record("Expected invalidRequest for direct requestInput at 2026-07-28")
            } catch let error as MCPError {
                #expect(error.code == .invalidRequest)
            }
        }
    }

    @Test("High-level prompts, resources, and templates support MRTR round-trips", arguments: protocolModes)
    func promptsAndResourcesMRTR(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "mrtr-pr-server", version: "1.0.0")
        let confirmSchema = Elicitation.RequestedSchema(properties: ["ok": ["type": "boolean"]], requiredProperties: ["ok"])

        await server.addPrompt(Prompt(name: "gated_prompt")) { _, context in
            if let answer = context.inputResponses?["confirm"]?.elicitation {
                let ok = answer.content?["ok"]?.boolValue == true
                return [.user("prompt state=\(context.requestState ?? "") ok=\(ok)")]
            }
            return .inputRequired(
                .requests(["confirm": .elicitation(message: "Prompt?", requestedSchema: confirmSchema)], requestState: "p-1")
            )
        }

        await server.addResource(Resource(name: "secret", uri: "vault://secret")) { context in
            if let answer = context.inputResponses?["confirm"]?.elicitation {
                let ok = answer.content?["ok"]?.boolValue == true
                return [.text("resource state=\(context.requestState ?? "") ok=\(ok)", uri: "vault://secret")]
            }
            return .inputRequired(
                .requests(["confirm": .elicitation(message: "Resource?", requestedSchema: confirmSchema)], requestState: "r-1")
            )
        }

        try await server.addResourceTemplate(Resource.Template(uriTemplate: "vault://item/{id}", name: "vault-item")) {
            uri, vars, context in
            if let answer = context.inputResponses?["confirm"]?.elicitation {
                let ok = answer.content?["ok"]?.boolValue == true
                return [.text("template \(vars["id"] ?? "") state=\(context.requestState ?? "") ok=\(ok)", uri: uri)]
            }
            return .inputRequired(
                .requests(["confirm": .elicitation(message: "Item?", requestedSchema: confirmSchema)], requestState: "t-1")
            )
        }

        let client = try await connectPair(
            server: server,
            mode: mode,
            clientCapabilities: [.elicitation]
        ) { client in
            await client.setElicitationHandler { _, _ in .accept(["ok": true]) }
        }
        defer { Task { await client.disconnect(); await server.stop() } }

        let promptResult = try await client.getPrompt(name: "gated_prompt")
        #expect(promptResult.messages.first == .user("prompt state=p-1 ok=true"))

        let resourceResult = try await client.readResource(uri: "vault://secret")
        #expect(resourceResult.contents.first?.body == .text("resource state=r-1 ok=true"))

        let templateResult = try await client.readResource(uri: "vault://item/7")
        #expect(templateResult.contents.first?.body == .text("template 7 state=t-1 ok=true"))
    }

    @Test("High-level tools enforce SEP-2243 Mcp-Param-* headers over StatelessHTTPServerTransport")
    func sep2243ParameterHeaders() async throws {
        let server = Server(name: "header-tools", version: "1.0.0")
        await server.addTool(
            Tool(
                name: "query",
                description: "Queries a region",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "region": ["type": "string", "x-mcp-header": "Region"]
                    ],
                    "required": ["region"],
                ]
            )
        ) { args, _ in
            .text("region=\(args["region"]?.stringValue ?? "")")
        }

        let transport = StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let body = Data(
            """
            {"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"query","arguments":{"region":"eu-west"},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
            """.utf8
        )

        // Matching header succeeds
        let okResponse = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json, text/event-stream",
                    "MCP-Protocol-Version": "2026-07-28",
                    "Mcp-Method": "tools/call",
                    "Mcp-Name": "query",
                    "Mcp-Param-Region": "eu-west",
                ],
                body: body
            )
        )
        #expect(okResponse.statusCode == 200)
        let okJSON = try JSONDecoder().decode(Value.self, from: try #require(okResponse.bodyData))
        #expect(okJSON.objectValue?["result"]?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"] == "region=eu-west")

        // Mismatched header fails with -32020 (HTTP 400)
        let badResponse = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json, text/event-stream",
                    "MCP-Protocol-Version": "2026-07-28",
                    "Mcp-Method": "tools/call",
                    "Mcp-Name": "query",
                    "Mcp-Param-Region": "us-east",
                ],
                body: body
            )
        )
        #expect(badResponse.statusCode == 400)
        let badJSON = try JSONDecoder().decode(Value.self, from: try #require(badResponse.bodyData))
        #expect(badJSON.objectValue?["error"]?.objectValue?["code"] == -32020)
    }

    // MARK: - Completions

    @Test("CompletionReference static factories match enum cases and encode identically")
    func completionReferenceFactories() throws {
        #expect(CompletionReference.prompt(named: "review") == .prompt(PromptReference(name: "review")))
        #expect(
            CompletionReference.prompt(named: "review", title: "Code Review")
                == .prompt(PromptReference(name: "review", title: "Code Review"))
        )
        #expect(
            CompletionReference.resource(uri: "file:///docs/{name}")
                == .resource(ResourceReference(uri: "file:///docs/{name}"))
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let promptJSON = String(
            decoding: try encoder.encode(CompletionReference.prompt(named: "review", title: "Code Review")),
            as: UTF8.self
        )
        #expect(promptJSON == #"{"name":"review","title":"Code Review","type":"ref/prompt"}"#)

        let resourceJSON = String(
            decoding: try encoder.encode(CompletionReference.resource(uri: "file:///docs/{name}")),
            as: UTF8.self
        )
        #expect(resourceJSON == #"{"type":"ref/resource","uri":"file:///docs/{name}"}"#)
    }

    @Test("Unknown CompletionReference returns empty completion when unregistered and matches normalized registered handlers")
    func unknownCompletionReferenceReturnsEmpty() async throws {
        let server = Server(name: "completions-unknown", version: "1.0.0")
        await server.addCompletion(for: .prompt(named: "code_review"), argument: "language") { _, _ in
            Complete.Result(values: ["swift"])
        }
        // Register without the "type" key inside Value; wire decoding includes "type".
        await server.addCompletion(for: .unknown(type: "ref/custom", ["id": "abc"]), argument: "arg") { _, _ in
            Complete.Result(values: ["matched"])
        }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(name: "test-client", version: "1.0.0")
        _ = try await client.connect(transport: clientTransport)
        defer {
            Task {
                await client.disconnect()
                await server.stop()
            }
        }
        let unregistered = try await client.send(
            Complete.request(
                .init(
                    reference: .unknown(type: "ref/future", ["name": "x"]),
                    argument: .init(name: "arg", value: "a")))
        ).value
        #expect(unregistered.completion.values.isEmpty)

        let registered = try await client.send(
            Complete.request(
                .init(
                    reference: .unknown(type: "ref/custom", ["id": "abc"]),
                    argument: .init(name: "arg", value: "m")))
        ).value
        #expect(registered.completion.values == ["matched"])
    }

    @Test("addCompletion serves prompt and resource completions with precedence and context", arguments: protocolModes)
    func completionRegistrationPrecedenceAndContext(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "completions-server", version: "1.0.0")

        // Reference-wide fallback for prompt "code_review"
        await server.addCompletion(for: .prompt(named: "code_review")) { params, _ in
            Complete.Result(values: ["fallback:\(params.argument.name)=\(params.argument.value)"])
        }

        // Exact argument handler takes precedence over reference-wide fallback
        await server.addCompletion(for: .prompt(named: "code_review"), argument: "framework") { params, _ in
            let language = params.context?.arguments["language"] ?? ""
            let candidates: [String]
            switch language {
            case "python": candidates = ["django", "fastapi", "flask"]
            case "swift": candidates = ["hummingbird", "vapor"]
            default: candidates = ["generic"]
            }
            let prefix = params.argument.value.lowercased()
            return Complete.Result(values: candidates.filter { $0.hasPrefix(prefix) })
        }

        // Resource template completion
        await server.addCompletion(for: .resource(uri: "file:///project/{path}"), argument: "path") { params, _ in
            let files = ["Package.swift", "README.md", "Sources/App/main.swift"]
            return Complete.Result(values: files.filter { $0.lowercased().hasPrefix(params.argument.value.lowercased()) })
        }

        #expect(await server.capabilities.completions == .init())

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        // Exact argument match wins and receives context.arguments
        let pythonFrameworks = try await client.complete(
            promptName: "code_review",
            argumentName: "framework",
            argumentValue: "f",
            resolvedArguments: ["language": "python"]
        )
        #expect(pythonFrameworks.completion.values == ["fastapi", "flask"])

        let swiftFrameworks = try await client.complete(
            promptName: "code_review",
            argumentName: "framework",
            argumentValue: "v",
            resolvedArguments: ["language": "swift"]
        )
        #expect(swiftFrameworks.completion.values == ["vapor"])

        // Other argument on same prompt falls back to reference-wide handler
        let otherArg = try await client.complete(
            promptName: "code_review",
            argumentName: "style",
            argumentValue: "strict"
        )
        #expect(otherArg.completion.values == ["fallback:style=strict"])

        // Resource template completion
        let files = try await client.complete(
            resourceURI: "file:///project/{path}",
            argumentName: "path",
            argumentValue: "p"
        )
        #expect(files.completion.values == ["Package.swift"])

        // Unmatched reference or argument returns empty values
        let unknownPrompt = try await client.complete(
            promptName: "unknown_prompt",
            argumentName: "arg",
            argumentValue: "x"
        )
        #expect(unknownPrompt.completion.values.isEmpty)
        #expect(unknownPrompt.completion.hasMore == false)

        let unmatchedResourceArg = try await client.complete(
            resourceURI: "file:///project/{path}",
            argumentName: "other",
            argumentValue: "x"
        )
        #expect(unmatchedResourceArg.completion.values.isEmpty)
    }

    @Test("Prompt completion matching and removal ignore PromptReference.title", arguments: protocolModes)
    func completionPromptReferenceIgnoresTitle(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "title-ignore-server", version: "1.0.0")

        // Registered WITH title; client sends WITHOUT title
        await server.addCompletion(for: .prompt(named: "with_title", title: "Displayed Title"), argument: "arg") {
            _, _ in
            ["matched-from-titled-reg"]
        }

        // Registered WITHOUT title; client sends WITH title
        await server.addCompletion(for: .prompt(named: "without_title"), argument: "arg") { _, _ in
            ["matched-from-untitled-reg"]
        }

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        let fromUntitledRequest = try await client.perform(
            Complete.request(
                Complete.Parameters(
                    reference: .prompt(named: "with_title"),
                    argument: .init(name: "arg", value: "")
                )
            )
        )
        #expect(fromUntitledRequest.completion.values == ["matched-from-titled-reg"])

        let fromTitledRequest = try await client.perform(
            Complete.request(
                Complete.Parameters(
                    reference: .prompt(named: "without_title", title: "Client Title"),
                    argument: .init(name: "arg", value: "")
                )
            )
        )
        #expect(fromTitledRequest.completion.values == ["matched-from-untitled-reg"])

        // removeCompletion also ignores title
        await server.removeCompletion(for: .prompt(named: "with_title", title: "Different Title"), argument: "arg")
        let afterRemoval = try await client.complete(promptName: "with_title", argumentName: "arg", argumentValue: "")
        #expect(afterRemoval.completion.values.isEmpty)

        // Cross-title replacement: superseded handle is a no-op, active handle removes it
        let firstHandle = await server.addCompletion(for: .prompt(named: "p", title: "v1"), argument: "arg") { _, _ in
            ["v1"]
        }
        let secondHandle = await server.addCompletion(for: .prompt(named: "p", title: "v2"), argument: "arg") { _, _ in
            ["v2"]
        }
        await firstHandle.remove()
        #expect(
            try await client.complete(promptName: "p", argumentName: "arg", argumentValue: "").completion.values
                == ["v2"]
        )
        await secondHandle.remove()
        #expect(
            try await client.complete(promptName: "p", argumentName: "arg", argumentValue: "").completion.values
                .isEmpty
        )
    }

    @Test("Completion registry distinguishes canonically equivalent strings by exact Unicode scalars", arguments: protocolModes)
    func completionExactScalarDistinction(mode: Client.ProtocolMode) async throws {
        let composed = "\u{00E9}" // é (NFC)
        let decomposed = "e\u{0301}" // e + combining acute (NFD)
        #expect(composed == decomposed)

        let server = Server(name: "exact-scalar-completions", version: "1.0.0")

        // Distinct prompt names
        await server.addCompletion(for: .prompt(named: composed), argument: "arg") { _, _ in ["prompt-nfc"] }
        await server.addCompletion(for: .prompt(named: decomposed), argument: "arg") { _, _ in ["prompt-nfd"] }

        // Distinct argument names on the same prompt
        await server.addCompletion(for: .prompt(named: "shared"), argument: composed) { _, _ in ["arg-nfc"] }
        await server.addCompletion(for: .prompt(named: "shared"), argument: decomposed) { _, _ in ["arg-nfd"] }

        // Distinct resource URIs
        await server.addCompletion(for: .resource(uri: "mem://\(composed)/{id}"), argument: "id") { _, _ in
            ["res-nfc"]
        }
        await server.addCompletion(for: .resource(uri: "mem://\(decomposed)/{id}"), argument: "id") { _, _ in
            ["res-nfd"]
        }

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        #expect(
            try await client.complete(promptName: composed, argumentName: "arg", argumentValue: "").completion.values
                == ["prompt-nfc"]
        )
        #expect(
            try await client.complete(promptName: decomposed, argumentName: "arg", argumentValue: "").completion.values
                == ["prompt-nfd"]
        )
        #expect(
            try await client.complete(promptName: "shared", argumentName: composed, argumentValue: "").completion.values
                == ["arg-nfc"]
        )
        #expect(
            try await client.complete(promptName: "shared", argumentName: decomposed, argumentValue: "").completion.values
                == ["arg-nfd"]
        )
        #expect(
            try await client.complete(
                resourceURI: "mem://\(composed)/{id}", argumentName: "id", argumentValue: ""
            ).completion.values == ["res-nfc"]
        )
        #expect(
            try await client.complete(
                resourceURI: "mem://\(decomposed)/{id}", argumentName: "id", argumentValue: ""
            ).completion.values == ["res-nfd"]
        )

        // Removing the NFC variants leaves the NFD variants intact
        await server.removeCompletion(for: .prompt(named: composed), argument: "arg")
        await server.removeCompletion(for: .prompt(named: "shared"), argument: composed)
        await server.removeCompletion(for: .resource(uri: "mem://\(composed)/{id}"), argument: "id")

        #expect(
            try await client.complete(promptName: composed, argumentName: "arg", argumentValue: "").completion.values
                .isEmpty
        )
        #expect(
            try await client.complete(promptName: decomposed, argumentName: "arg", argumentValue: "").completion.values
                == ["prompt-nfd"]
        )
        #expect(
            try await client.complete(promptName: "shared", argumentName: composed, argumentValue: "").completion.values
                .isEmpty
        )
        #expect(
            try await client.complete(promptName: "shared", argumentName: decomposed, argumentValue: "").completion.values
                == ["arg-nfd"]
        )
        #expect(
            try await client.complete(
                resourceURI: "mem://\(composed)/{id}", argumentName: "id", argumentValue: ""
            ).completion.values.isEmpty
        )
        #expect(
            try await client.complete(
                resourceURI: "mem://\(decomposed)/{id}", argumentName: "id", argumentValue: ""
            ).completion.values == ["res-nfd"]
        )
    }

    @Test("addCompletion enforces the 100-item specification cap while leaving <=100 untouched", arguments: protocolModes)
    func completionClampsTo100Items(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "cap-server", version: "1.0.0")
        let customMeta = Metadata(fields: ["vendor.example/source": .string("registry")])

        // >100 items, total == nil -> clamped to 100, hasMore = true, total = 150, meta preserved
        await server.addCompletion(for: .prompt(named: "p"), argument: "over_nil_total") { _, _ in
            let values = (1...150).map { "item-\($0)" }
            return Complete.Result(values: values, total: nil, hasMore: false, meta: customMeta)
        }

        // >100 items, explicit total -> clamped to 100, hasMore = true, total preserved, meta preserved
        await server.addCompletion(for: .prompt(named: "p"), argument: "over_explicit_total") { _, _ in
            let values = (1...120).map { "item-\($0)" }
            return Complete.Result(values: values, total: 500, hasMore: false, meta: customMeta)
        }

        // >100 items, explicit total smaller than originalCount -> total floored at originalCount (120)
        await server.addCompletion(for: .prompt(named: "p"), argument: "over_understated_80") { _, _ in
            let values = (1...120).map { "item-\($0)" }
            return Complete.Result(values: values, total: 80, hasMore: false, meta: customMeta)
        }

        await server.addCompletion(for: .prompt(named: "p"), argument: "over_understated_100") { _, _ in
            let values = (1...120).map { "item-\($0)" }
            return Complete.Result(values: values, total: 100, hasMore: false, meta: customMeta)
        }

        // Exactly 100 items -> untouched
        await server.addCompletion(for: .prompt(named: "p"), argument: "exact_100") { _, _ in
            let values = (1...100).map { "item-\($0)" }
            return Complete.Result(values: values, total: nil, hasMore: false, meta: customMeta)
        }

        // <100 items -> untouched
        await server.addCompletion(for: .prompt(named: "p"), argument: "under_100") { _, _ in
            Complete.Result(values: ["a", "b"], total: 2, hasMore: false, meta: customMeta)
        }

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        let overNil = try await client.complete(promptName: "p", argumentName: "over_nil_total", argumentValue: "")
        #expect(overNil.completion.values.count == 100)
        #expect(overNil.completion.values.first == "item-1")
        #expect(overNil.completion.values.last == "item-100")
        #expect(overNil.completion.hasMore == true)
        #expect(overNil.completion.total == 150)
        #expect(overNil.meta?["vendor.example/source"] == .string("registry"))

        let overExplicit = try await client.complete(
            promptName: "p", argumentName: "over_explicit_total", argumentValue: ""
        )
        #expect(overExplicit.completion.values.count == 100)
        #expect(overExplicit.completion.hasMore == true)
        #expect(overExplicit.completion.total == 500)
        #expect(overExplicit.meta?["vendor.example/source"] == .string("registry"))

        for argName in ["over_understated_80", "over_understated_100"] {
            let understated = try await client.complete(promptName: "p", argumentName: argName, argumentValue: "")
            #expect(understated.completion.values.count == 100)
            #expect(understated.completion.hasMore == true)
            #expect(understated.completion.total == 120)
            #expect(understated.meta?["vendor.example/source"] == .string("registry"))
        }

        let exact = try await client.complete(promptName: "p", argumentName: "exact_100", argumentValue: "")
        #expect(exact.completion.values.count == 100)
        #expect(exact.completion.hasMore == false)
        #expect(exact.completion.total == nil)
        #expect(exact.meta?["vendor.example/source"] == .string("registry"))

        let under = try await client.complete(promptName: "p", argumentName: "under_100", argumentValue: "")
        #expect(under.completion.values == ["a", "b"])
        #expect(under.completion.hasMore == false)
        #expect(under.completion.total == 2)
        #expect(under.meta?["vendor.example/source"] == .string("registry"))
    }

    @Test("Completion dynamic add, replace, removeCompletion, and superseded handle no-op", arguments: protocolModes)
    func completionDynamicLifecycle(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "dynamic-completions", version: "1.0.0")
        let firstHandle = await server.addCompletion(for: .prompt(named: "deploy"), argument: "env") { _, _ in
            ["dev"]
        }
        #expect(firstHandle.reference == .prompt(named: "deploy"))
        #expect(firstHandle.argument == "env")

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        #expect(
            try await client.complete(promptName: "deploy", argumentName: "env", argumentValue: "").completion.values
                == ["dev"]
        )

        // Replace with a newer registration; removing the superseded handle is a safe no-op
        let secondHandle = await server.addCompletion(for: .prompt(named: "deploy"), argument: "env") { _, _ in
            ["staging", "prod"]
        }
        await firstHandle.remove()
        #expect(
            try await client.complete(promptName: "deploy", argumentName: "env", argumentValue: "").completion.values
                == ["staging", "prod"]
        )

        // Removing the active handle clears the entry
        await secondHandle.remove()
        #expect(
            try await client.complete(promptName: "deploy", argumentName: "env", argumentValue: "").completion.values
                .isEmpty
        )

        // Dynamic add after start + removeCompletion
        await server.addCompletion(for: .resource(uri: "repo://{owner}/{name}")) { _, _ in
            ["octocat"]
        }
        #expect(
            try await client.complete(
                resourceURI: "repo://{owner}/{name}", argumentName: "owner", argumentValue: ""
            ).completion.values == ["octocat"]
        )
        await server.removeCompletion(for: .resource(uri: "repo://{owner}/{name}"))
        #expect(
            try await client.complete(
                resourceURI: "repo://{owner}/{name}", argumentName: "owner", argumentValue: ""
            ).completion.values.isEmpty
        )
    }

    @Test("addCompletion derives capabilities when nil, and respects explicit capabilities: []")
    func completionCapabilityDerivation() async throws {
        // Omitted capabilities -> derives completions
        let derived = Server(name: "derived-comp", version: "1.0.0")
        await derived.addCompletion(for: .prompt(named: "p")) { _, _ in ["ok"] }
        #expect(await derived.capabilities.completions == .init())

        // Explicit empty capabilities -> never overwritten; 2026-07-28 gates with -32601
        let explicitEmpty = Server(name: "explicit-empty-comp", version: "1.0.0", capabilities: [])
        await explicitEmpty.addCompletion(for: .prompt(named: "p")) { _, _ in ["ok"] }
        #expect(await explicitEmpty.capabilities.completions == nil)

        let client = try await connectPair(server: explicitEmpty, mode: .automatic)
        defer { Task { await client.disconnect(); await explicitEmpty.stop() } }

        do {
            _ = try await client.perform(
                Complete.request(
                    Complete.Parameters(
                        reference: .prompt(named: "p"),
                        argument: .init(name: "a", value: "")
                    )
                )
            )
            Issue.record("Expected -32601 when completions capability is not declared at 2026-07-28")
        } catch let error as MCPError {
            #expect(error.code == .methodNotFound)
        }
    }

    @Test("Mixing addCompletion with setHandler(for: Complete.self) logs warnings and supports escape hatch", arguments: protocolModes)
    func completionSplitBrainWarningAndEscapeHatch(mode: Client.ProtocolMode) async throws {
        // Order 1: addCompletion first, then setHandler(for: Complete.self)
        let logHandler1 = CapturingLogHandler()
        let logger1 = Logger(label: "completion-split-1", factory: { _ in logHandler1 })

        let server1 = Server(name: "comp-escape-1", version: "1.0.0")
        await server1.addCompletion(for: .prompt(named: "inner"), argument: "arg") { _, _ in
            ["from-registry"]
        }
        await server1.setHandler(for: Complete.self) { params, context in
            if case .prompt(let ref) = params.reference, ref.name == "custom" {
                return ["from-custom"]
            }
            return try await server1.completeRegisteredArgument(params, context: context)
        }

        let client1 = try await connectPair(server: server1, mode: mode, logger: logger1)
        defer { Task { await client1.disconnect(); await server1.stop() } }

        #expect(logHandler1.messages.contains { $0.contains("completion/complete") && $0.contains("overrides") })
        #expect(
            try await client1.complete(promptName: "inner", argumentName: "arg", argumentValue: "").completion.values
                == ["from-registry"]
        )
        #expect(
            try await client1.complete(promptName: "custom", argumentName: "arg", argumentValue: "").completion.values
                == ["from-custom"]
        )

        // Order 2: setHandler(for: Complete.self) first, then addCompletion
        let logHandler2 = CapturingLogHandler()
        let logger2 = Logger(label: "completion-split-2", factory: { _ in logHandler2 })

        let server2 = Server(name: "comp-escape-2", version: "1.0.0")
        await server2.setHandler(for: Complete.self) { params, context in
            try await server2.completeRegisteredArgument(params, context: context)
        }
        await server2.addCompletion(for: .resource(uri: "mem://item/{id}"), argument: "id") { _, _ in
            ["42"]
        }

        let client2 = try await connectPair(server: server2, mode: mode, logger: logger2)
        defer { Task { await client2.disconnect(); await server2.stop() } }

        #expect(logHandler2.messages.contains { $0.contains("addCompletion(for: resource(\"mem://item/{id}\"))") })
        #expect(
            try await client2.complete(
                resourceURI: "mem://item/{id}", argumentName: "id", argumentValue: ""
            ).completion.values == ["42"]
        )
    }

    // MARK: - Escape Hatches & Split-Brain Warnings

    @Test("Low-level setHandler overrides registry, logs warning, and can delegate via escape hatches", arguments: protocolModes)
    func lowLevelOverrideAndEscapeHatches(mode: Client.ProtocolMode) async throws {
        let logHandler = CapturingLogHandler()
        let logger = Logger(label: "split-brain-test", factory: { _ in logHandler })

        let server = Server(name: "escape-server", version: "1.0.0")
        await server.addTool(Tool(name: "inner_tool", description: nil, inputSchema: ["type": "object"])) { _, _ in
            .text("from-registry-tool")
        }
        await server.addPrompt(Prompt(name: "inner_prompt")) { _, _ in
            [.user("from-registry-prompt")]
        }
        await server.addResource(Resource(name: "inner_res", uri: "mem://inner")) { _ in
            [.text("from-registry-resource", uri: "mem://inner")]
        }
        try await server.addResourceTemplate(Resource.Template(uriTemplate: "mem://tmpl/{id}", name: "inner_tmpl")) {
            uri, vars, _ in
            [.text("from-registry-template-\(vars["id"] ?? "")", uri: uri)]
        }

        // Override with low-level handlers that delegate to escape hatches
        await server.setHandler(for: ListTools.self) { _, _ in
            let tools = await server.registeredTools
            return ListTools.Result(tools: tools + [Tool(name: "extra_tool", description: nil, inputSchema: ["type": "object"])])
        }
        await server.setHandler(for: CallTool.self) { params, context in
            if params.name == "extra_tool" { return .text("from-extra") }
            return try await server.callRegisteredTool(params, context: context)
        }
        await server.setHandler(for: ListPrompts.self) { _, _ in
            ListPrompts.Result(prompts: await server.registeredPrompts)
        }
        await server.setHandler(for: GetPrompt.self) { params, context in
            try await server.getRegisteredPrompt(params, context: context)
        }
        await server.setHandler(for: ListResources.self) { _, _ in
            ListResources.Result(resources: await server.registeredResources)
        }
        await server.setHandler(for: ListResourceTemplates.self) { _, _ in
            ListResourceTemplates.Result(templates: await server.registeredResourceTemplates)
        }
        await server.setHandler(for: ReadResource.self) { params, context in
            try await server.readRegisteredResource(params, context: context)
        }

        let client = try await connectPair(server: server, mode: mode, logger: logger)
        defer { Task { await client.disconnect(); await server.stop() } }

        // Warnings deferred before start are flushed when start attaches the transport logger
        #expect(logHandler.messages.contains { $0.contains("tools/list") && $0.contains("overrides") })
        #expect(logHandler.messages.contains { $0.contains("tools/call") && $0.contains("overrides") })
        #expect(logHandler.messages.contains { $0.contains("prompts/get") && $0.contains("overrides") })
        #expect(logHandler.messages.contains { $0.contains("resources/templates/list") && $0.contains("overrides") })
        #expect(logHandler.messages.contains { $0.contains("resources/read") && $0.contains("overrides") })

        // Adding another tool after setHandler also warns immediately
        await server.addTool(Tool(name: "later_tool", description: nil, inputSchema: ["type": "object"])) { _, _ in
            .text("later")
        }
        #expect(logHandler.messages.contains { $0.contains("addTool(\"later_tool\")") })

        // Escape hatches delegate cleanly
        #expect(try await client.listTools().tools.map(\.name) == ["inner_tool", "later_tool", "extra_tool"])
        #expect(try await client.callTool(name: "inner_tool").content.first?.textValue == "from-registry-tool")
        #expect(try await client.callTool(name: "extra_tool").content.first?.textValue == "from-extra")
        #expect(try await client.getPrompt(name: "inner_prompt").messages.first == .user("from-registry-prompt"))
        #expect(try await client.listResourceTemplates().templates.map(\.uriTemplate) == ["mem://tmpl/{id}"])
        #expect(try await client.readResource(uri: "mem://inner").contents.first?.body == .text("from-registry-resource"))
        #expect(try await client.readResource(uri: "mem://tmpl/9").contents.first?.body == .text("from-registry-template-9"))
    }

    // MARK: - Memory Safety

    @Test("Registration handles hold weak references and do not retain Server")
    func handlesDoNotRetainServer() async throws {
        weak var weakServer: Server?
        let handles: (
            Server.ToolRegistration,
            Server.PromptRegistration,
            Server.ResourceRegistration,
            Server.ResourceTemplateRegistration,
            Server.CompletionRegistration
        )

        do {
            let server = Server(name: "ephemeral", version: "1.0.0")
            weakServer = server
            let toolReg = await server.addTool(Tool(name: "t", description: nil)) {
                _, _ in .text("ok")
            }
            let promptReg = await server.addPrompt(Prompt(name: "p")) { _, _ in [.user("ok")] }
            let resReg = await server.addResource(Resource(name: "r", uri: "mem://r")) { _ in
                [.text("ok", uri: "mem://r")]
            }
            let tmplReg = try await server.addResourceTemplate(
                Resource.Template(uriTemplate: "mem://t/{id}", name: "t")
            ) { uri, _, _ in [.text("ok", uri: uri)] }
            let compReg = await server.addCompletion(for: .prompt(named: "p"), argument: "a") { _, _ in
                ["ok"]
            }
            handles = (toolReg, promptReg, resReg, tmplReg, compReg)
        }

        #expect(weakServer == nil)

        // Calling remove() after server deallocation is a safe no-op
        await handles.0.remove()
        await handles.1.remove()
        await handles.2.remove()
        await handles.3.remove()
        await handles.4.remove()
    }

    @Test("Started server with high-level registrations deallocates cleanly after stop()", arguments: protocolModes)
    func startedServerDeallocatesAfterStop(mode: Client.ProtocolMode) async throws {
        func runLifecycle() async throws -> WeakBox<Server> {
            let server = Server(name: "started-ephemeral", version: "1.0.0")
            let box = WeakBox(server)

            await server.addTool(Tool(name: "ping", description: nil)) { _, _ in .text("pong") }
            await server.addPrompt(Prompt(name: "greet")) { _, _ in [.user("hello")] }
            await server.addResource(Resource(name: "doc", uri: "mem://doc")) { _ in
                [.text("body", uri: "mem://doc")]
            }
            try await server.addResourceTemplate(
                Resource.Template(uriTemplate: "mem://items{/id}", name: "item")
            ) { uri, vars, _ in
                [.text(vars["id"] ?? "", uri: uri)]
            }
            await server.addCompletion(for: .prompt(named: "greet"), argument: "name") { _, _ in
                ["world"]
            }

            let client = try await connectPair(server: server, mode: mode)
            #expect(try await client.callTool(name: "ping").content.first?.textValue == "pong")
            #expect(try await client.getPrompt(name: "greet").messages.first == .user("hello"))
            #expect(try await client.readResource(uri: "mem://doc").contents.first?.body == .text("body"))
            #expect(try await client.readResource(uri: "mem://items/42").contents.first?.body == .text("42"))
            #expect(
                try await client.complete(promptName: "greet", argumentName: "name", argumentValue: "").completion
                    .values == ["world"]
            )

            await client.disconnect()
            await server.stop()
            return box
        }

        let box = try await runLifecycle()
        #expect(await eventually { box.value == nil })
    }

    @Test("Default high-level listing handlers reject non-nil cursors with invalidParams", arguments: protocolModes)
    func defaultListingHandlersRejectCursors(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "cursor-reject-server", version: "1.0.0")
        await server.addTool(Tool(name: "ping", description: "Pings")) { _, _ in .text("pong") }
        await server.addPrompt(Prompt(name: "hello", description: "Says hello")) { _, _ in
            GetPrompt.Result(messages: [.user("hi")])
        }
        await server.addResource(Resource(name: "doc", uri: "doc://readme")) { _ in
            [.text("readme", uri: "doc://readme")]
        }
        try await server.addResourceTemplate(
            Resource.Template(uriTemplate: "doc://item/{id}", name: "item")
        ) { uri, _, _ in
            [.text("item", uri: uri)]
        }

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        do {
            _ = try await client.listTools(cursor: "bad")
            Issue.record("Expected invalidParams for tools/list cursor")
        } catch let error as MCPError {
            #expect(error.code == .invalidParams)
        }

        do {
            _ = try await client.listPrompts(cursor: "bad")
            Issue.record("Expected invalidParams for prompts/list cursor")
        } catch let error as MCPError {
            #expect(error.code == .invalidParams)
        }

        do {
            _ = try await client.listResources(cursor: "bad")
            Issue.record("Expected invalidParams for resources/list cursor")
        } catch let error as MCPError {
            #expect(error.code == .invalidParams)
        }

        do {
            _ = try await client.listResourceTemplates(cursor: "bad")
            Issue.record("Expected invalidParams for resources/templates/list cursor")
        } catch let error as MCPError {
            #expect(error.code == .invalidParams)
        }
    }

    @Test("CallTool.Result addTool wraps pre-task errors at 2025-11-25 and propagates TaskStore.insert failures as -32603", arguments: protocolModes)
    func callToolResultTaskErrorsAndStoreFailure(mode: Client.ProtocolMode) async throws {
        // 1. Pre-runAsTask error in raw & Decodable CallTool.Result overloads wraps in task at 2025-11-25
        do {
            let manager = TaskManager(configuration: [.pollInterval(.milliseconds(10))])
            let server = Server(name: "v1-task-error-server", version: "1.0.0")
            await server.serveTasks(with: manager)
            await server.addTool(
                Tool(name: "raw_task_fail", description: "Fails before runAsTask", execution: .taskRequired)
            ) { _, _ in
                throw LocalizedFailure()
            }
            await server.addTool(
                Tool(
                    name: "typed_task_fail",
                    description: "Typed tool that fails before runAsTask",
                    inputSchema: ["type": "object", "properties": ["city": ["type": "string"]], "required": ["city"]],
                    execution: .taskRequired
                ),
                arguments: WeatherQuery.self
            ) { _, _ in
                throw OpaqueFailure()
            }

            let client = try await connectPair(
                server: server,
                mode: mode,
                clientConfiguration: [.tasks(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported)]
            )
            defer { Task { await client.disconnect(); await server.stop() } }

            _ = try await client.listTools()

            let rawSubmission = try await client.submitToolCall(name: "raw_task_fail")
            let typedSubmission = try await client.submitToolCall(name: "typed_task_fail", arguments: ["city": "Cork"])

            if mode == .handshake {
                guard case .task(let rawHandle) = rawSubmission else {
                    Issue.record("Expected .task (CreateTaskResult) for raw CallTool.Result throw at 2025-11-25")
                    return
                }
                let rawResult = try await rawHandle.result()
                #expect(rawResult.isError)
                #expect(rawResult.content.first?.textValue == "Custom localized failure")

                guard case .task(let typedHandle) = typedSubmission else {
                    Issue.record("Expected .task (CreateTaskResult) for Decodable CallTool.Result throw at 2025-11-25")
                    return
                }
                let typedResult = try await typedHandle.result()
                #expect(typedResult.isError)
                #expect(typedResult.content.first?.textValue == "The tool failed.")
            } else {
                guard case .completed(let rawResult) = rawSubmission else {
                    Issue.record("Expected inline .completed(isError: true) at 2026-07-28")
                    return
                }
                #expect(rawResult.isError)
                #expect(rawResult.content.first?.textValue == "Custom localized failure")

                guard case .completed(let typedResult) = typedSubmission else {
                    Issue.record("Expected inline .completed(isError: true) at 2026-07-28")
                    return
                }
                #expect(typedResult.isError)
                #expect(typedResult.content.first?.textValue == "The tool failed.")
            }
        }

        // 2. Non-MCPError TaskStore.insert failure inside runAsTask propagates as JSON-RPC -32603, not tool isError
        do {
            let logHandler = CapturingLogHandler()
            let logger = Logger(label: "task-store-fail", factory: { _ in logHandler })
            let manager = TaskManager(
                store: FailingInsertTaskStore(),
                configuration: [.pollInterval(.milliseconds(10))]
            )
            let server = Server(name: "store-fail-server", version: "1.0.0")
            await server.serveTasks(with: manager)
            await server.addTool(
                Tool(name: "persisted_task", description: "Calls runAsTask", execution: .taskRequired)
            ) { _, context in
                try await context.runAsTask { _ in .text("never") }
            }

            let client = try await connectPair(
                server: server,
                mode: mode,
                clientConfiguration: [.tasks(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported)],
                logger: logger
            )
            defer { Task { await client.disconnect(); await server.stop() } }

            _ = try await client.listTools()

            do {
                _ = try await client.submitToolCall(name: "persisted_task")
                Issue.record("Expected JSON-RPC internalError (-32603) when TaskStore.insert fails")
            } catch let error as MCPError {
                #expect(error.code == .internalError)
            }
            #expect(logHandler.messages.contains { $0.contains("Task store failed to create task") })
        }
    }

    @Test("executeToolHandler logs opaque handler errors and structured output encoding failures", arguments: protocolModes)
    func executeToolHandlerLogsOpaqueAndEncodingErrors(mode: Client.ProtocolMode) async throws {
        let logHandler = CapturingLogHandler()
        let logger = Logger(label: "tool-error-log", factory: { _ in logHandler })

        let server = Server(name: "tool-log-server", version: "1.0.0")
        await server.addTool(Tool(name: "opaque_tool", description: "Throws opaque error")) { _, _ in
            throw OpaqueFailure()
        }
        await server.addTool(
            Tool(name: "nan_output_tool", description: "Returns non-finite Double"),
            arguments: OptionalGreetingArguments.self,
            output: NonFiniteDoubleOutput.self
        ) { _, _ in
            NonFiniteDoubleOutput(value: .nan)
        }

        let client = try await connectPair(server: server, mode: mode, logger: logger)
        defer { Task { await client.disconnect(); await server.stop() } }

        let opaqueResult = try await client.callTool(name: "opaque_tool")
        #expect(opaqueResult.isError)
        #expect(opaqueResult.content.first?.textValue == "The tool failed.")

        let encodeResult = try await client.callTool(name: "nan_output_tool")
        #expect(encodeResult.isError)
        #expect(encodeResult.content.first?.textValue == "The tool failed.")

        let entries = logHandler.entries
        #expect(
            entries.contains {
                $0.message == "Tool handler failed"
                    && $0.metadata["tool"]?.description == "opaque_tool"
                    && $0.metadata["error"]?.description.contains("OpaqueFailure") == true
            }
        )
        #expect(
            entries.contains {
                $0.message == "Tool handler failed"
                    && $0.metadata["tool"]?.description == "nan_output_tool"
                    && $0.metadata["error"] != nil
            }
        )
    }

    @Test("decodeToolArguments rethrows MCPError from custom Decodable initializers", arguments: protocolModes)
    func decodeToolArgumentsRethrowsMCPError(mode: Client.ProtocolMode) async throws {
        let server = Server(name: "decode-mcp-error-server", version: "1.0.0")
        await server.addTool(
            Tool(name: "custom_decode", description: "Throws MCPError during decode"),
            arguments: MCPErrorDecodableArguments.self
        ) { _, _ in
            .text("unreachable")
        }

        let client = try await connectPair(server: server, mode: mode)
        defer { Task { await client.disconnect(); await server.stop() } }

        do {
            _ = try await client.callTool(name: "custom_decode")
            Issue.record("Expected MCPError.invalidRequest to propagate from Decodable.init(from:)")
        } catch let error as MCPError {
            #expect(error.code == .invalidRequest)
            #expect(error.localizedDescription.contains("Custom decode MCP error"))
        }
    }
}

private final class WeakBox<T: AnyObject>: @unchecked Sendable {
    // Only read on the test task after `runLifecycle()` returns and drops its strong reference.
    weak var value: T?
    init(_ value: T) { self.value = value }
}

// MARK: - FoundationModels High-Level Server Tests

#if canImport(FoundationModels) && !os(tvOS)
    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @Generable
    private struct FMGreetingQuery: Sendable {
        @Guide(description: "Person to greet")
        var name: String
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @Generable
    private struct FMScoreOutput: Sendable {
        var name: String
        var score: Int
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    private struct FMScoreTool: FoundationModels.Tool {
        let name: String
        let description = "Scores a person"

        init(name: String = "score_person") {
            self.name = name
        }

        typealias Arguments = FMGreetingQuery

        func call(arguments: FMGreetingQuery) async throws -> FMScoreOutput {
            switch arguments.name {
            case "localized-fail":
                throw LocalizedFailure()
            case "nil-localized-fail":
                throw NilDescriptionLocalizedFailure()
            case "opaque-fail":
                throw OpaqueFailure()
            case "mcp-fail":
                throw MCPError.invalidRequest("Custom MCP error")
            case "cancel-fail":
                throw CancellationError()
            case "cancelled-opaque":
                throw OpaqueFailure()
            default:
                return FMScoreOutput(name: arguments.name, score: 99)
            }
        }
    }

    @Suite("High-Level Server FoundationModels Tests", .timeLimit(.minutes(2)))
    struct HighLevelServerFoundationModelsTests {
        @Test("addTool supports FoundationModels.Tool and Generable closures including outputSchema", arguments: protocolModes)
        func foundationModelsTools(mode: Client.ProtocolMode) async throws {
            guard #available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *) else { return }

            let server = Server(name: "fm-server", version: "1.0.0")
            try await server.addTool(FMScoreTool(), annotations: [.readOnly])
            try await server.addTool(
                name: "greet_fm",
                description: "Greets using Generable arguments",
                arguments: FMGreetingQuery.self
            ) { args, _ in
                switch args.name {
                case "localized-fail":
                    throw LocalizedFailure()
                case "nil-localized-fail":
                    throw NilDescriptionLocalizedFailure()
                case "mcp-fail":
                    throw MCPError.invalidRequest("Closure MCP error")
                case "opaque-fail":
                    throw OpaqueFailure()
                default:
                    return .text("Hello, \(args.name)!")
                }
            }
            try await server.addTool(
                name: "score_closure",
                description: "Scores using Generable arguments and output",
                arguments: FMGreetingQuery.self,
                output: FMScoreOutput.self
            ) { args, _ in
                switch args.name {
                case "localized-fail":
                    throw LocalizedFailure()
                case "nil-localized-fail":
                    throw NilDescriptionLocalizedFailure()
                case "mcp-fail":
                    throw MCPError.invalidRequest("Output closure MCP error")
                case "opaque-fail":
                    throw OpaqueFailure()
                default:
                    return FMScoreOutput(name: args.name, score: 42)
                }
            }

            // Non-object output schema is rejected with GenerationSchema.JSONSchemaError
            await #expect(throws: GenerationSchema.JSONSchemaError.self) {
                try await server.addTool(
                    name: "non_object_output",
                    description: "Non-object output",
                    arguments: FMGreetingQuery.self,
                    output: String.self
                ) { args, _ in
                    args.name
                }
            }

            let client = try await connectPair(server: server, mode: mode)
            defer { Task { await client.disconnect(); await server.stop() } }

            let listed = try await client.listTools().tools
            #expect(listed.map(\.name) == ["score_person", "greet_fm", "score_closure"])
            #expect(listed[0].outputSchema != nil)
            #expect(listed[1].outputSchema == nil)
            #expect(listed[2].outputSchema?.objectValue?["required"] == ["name", "score"])

            // FoundationModels.Tool call with structured Generable output
            let scored = try await client.callTool(name: "score_person", arguments: ["name": "Ada"])
            #expect(!scored.isError)
            #expect(scored.structuredContent == ["name": "Ada", "score": 99])
            #expect(scored.content.first?.textValue?.contains("\"score\":99") == true)

            // Localized error (with and without errorDescription) vs opaque error from FoundationModels.Tool
            let localized = try await client.callTool(name: "score_person", arguments: ["name": "localized-fail"])
            #expect(localized.isError)
            #expect(localized.content.first?.textValue == "Custom localized failure")

            let nilLocalized = try await client.callTool(name: "score_person", arguments: ["name": "nil-localized-fail"])
            #expect(nilLocalized.isError)
            #expect(nilLocalized.content.first?.textValue == "The tool failed.")

            let opaque = try await client.callTool(name: "score_person", arguments: ["name": "opaque-fail"])
            #expect(opaque.isError)
            #expect(opaque.content.first?.textValue == "The tool failed.")

            // MCPError from FoundationModels.Tool propagates as a JSON-RPC error
            do {
                _ = try await client.callTool(name: "score_person", arguments: ["name": "mcp-fail"])
                Issue.record("Expected MCPError from FoundationModels.Tool")
            } catch let error as MCPError {
                #expect(error.code == .invalidRequest)
                #expect(error.localizedDescription.contains("Custom MCP error"))
            }

            // Invalid arguments return sanitized isError: true (SEP-1303) without leaking GeneratedContent details
            let badFM = try await client.callTool(name: "score_person", arguments: ["name": 123])
            #expect(badFM.isError)
            let badFMText = try #require(badFM.content.first?.textValue)
            #expect(badFMText == "Invalid arguments for tool 'score_person'.")
            #expect(!badFMText.contains("GeneratedContent"))

            let greeted = try await client.callTool(name: "greet_fm", arguments: ["name": "Grace"])
            #expect(!greeted.isError)
            #expect(greeted.content.first?.textValue == "Hello, Grace!")

            let badGenerable = try await client.callTool(name: "greet_fm", arguments: ["name": 42])
            #expect(badGenerable.isError)
            let badGenerableText = try #require(badGenerable.content.first?.textValue)
            #expect(badGenerableText == "Invalid arguments for tool 'greet_fm'.")
            #expect(!badGenerableText.contains("GeneratedContent"))

            // Generable closure errors unify with FoundationModels.Tool:
            // MCPError propagates; LocalizedError / opaque errors become sanitized isError: true results
            do {
                _ = try await client.callTool(name: "greet_fm", arguments: ["name": "mcp-fail"])
                Issue.record("Expected MCPError from Generable closure")
            } catch let error as MCPError {
                #expect(error.code == .invalidRequest)
                #expect(error.localizedDescription.contains("Closure MCP error"))
            }
            let greetLocalized = try await client.callTool(name: "greet_fm", arguments: ["name": "localized-fail"])
            #expect(greetLocalized.isError)
            #expect(greetLocalized.content.first?.textValue == "Custom localized failure")

            let greetNilLocalized = try await client.callTool(name: "greet_fm", arguments: ["name": "nil-localized-fail"])
            #expect(greetNilLocalized.isError)
            #expect(greetNilLocalized.content.first?.textValue == "The tool failed.")

            let greetOpaque = try await client.callTool(name: "greet_fm", arguments: ["name": "opaque-fail"])
            #expect(greetOpaque.isError)
            #expect(greetOpaque.content.first?.textValue == "The tool failed.")

            // Generable output: closure overload advertises outputSchema and returns structuredContent + JSON text
            let closureScored = try await client.callTool(name: "score_closure", arguments: ["name": "Linus"])
            #expect(!closureScored.isError)
            #expect(closureScored.structuredContent == ["name": "Linus", "score": 42])
            #expect(closureScored.content.first?.textValue?.contains("\"score\":42") == true)

            let badOutputClosure = try await client.callTool(name: "score_closure", arguments: ["name": 99])
            #expect(badOutputClosure.isError)
            let badOutputClosureText = try #require(badOutputClosure.content.first?.textValue)
            #expect(badOutputClosureText == "Invalid arguments for tool 'score_closure'.")
            #expect(!badOutputClosureText.contains("GeneratedContent"))

            do {
                _ = try await client.callTool(name: "score_closure", arguments: ["name": "mcp-fail"])
                Issue.record("Expected MCPError from output Generable closure")
            } catch let error as MCPError {
                #expect(error.code == .invalidRequest)
                #expect(error.localizedDescription.contains("Output closure MCP error"))
            }
            let outputLocalized = try await client.callTool(name: "score_closure", arguments: ["name": "localized-fail"])
            #expect(outputLocalized.isError)
            #expect(outputLocalized.content.first?.textValue == "Custom localized failure")

            let outputOpaque = try await client.callTool(name: "score_closure", arguments: ["name": "opaque-fail"])
            #expect(outputOpaque.isError)
            #expect(outputOpaque.content.first?.textValue == "The tool failed.")
        }

        @Test("FoundationModels numeric sanitization rejects out-of-precision Int and non-finite Double without echoing literal")
        func foundationModelsNumericSanitization() async throws {
            guard #available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *) else { return }

            let server = Server(name: "fm-numeric-server", version: "1.0.0")
            try await server.addTool(FMScoreTool())
            try await server.addTool(
                name: "greet_fm",
                description: "Greets using Generable arguments",
                arguments: FMGreetingQuery.self
            ) { args, _ in
                .text("Hello, \(args.name)!")
            }

            let context = Server.HandlerContext(requestID: 1, method: CallTool.name)

            #if _pointerBitWidth(_64)
                let oversizedInt = (1 << 53) + 1  // 9007199254740993

                // 1. Integer exceeding 2^53 returns sanitized message without echoing the literal
                let intResult = try await server.callRegisteredTool(
                    CallTool.Parameters(name: "score_person", arguments: ["name": .int(oversizedInt)]),
                    context: context
                )
                #expect(intResult.isError)
                let intText = try #require(intResult.content.first?.textValue)
                #expect(intText == "Invalid arguments for tool 'score_person': integer exceeds exact Double precision.")
                #expect(!intText.contains("\(oversizedInt)"))
            #endif

            // 2. Non-finite Double (.nan) returns sanitized message
            let nanResult = try await server.callRegisteredTool(
                CallTool.Parameters(name: "greet_fm", arguments: ["name": .double(.nan)]),
                context: context
            )
            #expect(nanResult.isError)
            #expect(
                nanResult.content.first?.textValue
                    == "Invalid arguments for tool 'greet_fm': non-finite number is not valid JSON."
            )
        }

        @Test("FoundationModels.Tool and Generable closures propagate CancellationError and errors thrown while Task.isCancelled")
        func foundationModelsCancellationPropagation() async throws {
            guard #available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *) else { return }

            let server = Server(name: "fm-cancel-server", version: "1.0.0")
            try await server.addTool(FMScoreTool())
            try await server.addTool(
                name: "greet_cancel",
                description: "Generable Result closure cancellation test",
                arguments: FMGreetingQuery.self
            ) { args, _ in
                switch args.name {
                case "cancel-fail":
                    throw CancellationError()
                case "cancelled-opaque":
                    throw OpaqueFailure()
                default:
                    return .text(args.name)
                }
            }
            try await server.addTool(
                name: "score_cancel",
                description: "Generable output closure cancellation test",
                arguments: FMGreetingQuery.self,
                output: FMScoreOutput.self
            ) { args, _ in
                switch args.name {
                case "cancel-fail":
                    throw CancellationError()
                case "cancelled-opaque":
                    throw OpaqueFailure()
                default:
                    return FMScoreOutput(name: args.name, score: 1)
                }
            }
            let context = Server.HandlerContext(requestID: 1, method: CallTool.name)

            for toolName in ["score_person", "greet_cancel", "score_cancel"] {
                // Direct CancellationError propagates unchanged
                await #expect(throws: CancellationError.self) {
                    _ = try await server.callRegisteredTool(
                        CallTool.Parameters(name: toolName, arguments: ["name": "cancel-fail"]),
                        context: context
                    )
                }

                // Non-cancellation error thrown while Task.isCancelled becomes CancellationError
                let cancelledTask = Task {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return try await server.callRegisteredTool(
                        CallTool.Parameters(name: toolName, arguments: ["name": "cancelled-opaque"]),
                        context: context
                    )
                }
                await #expect(throws: CancellationError.self) {
                    _ = try await cancelledTask.value
                }
            }
        }

        @Test("FoundationModels.Tool and Generable output: run via TaskManager and fall back inline for taskOptional", arguments: protocolModes)
        func foundationModelsTaskExecution(mode: Client.ProtocolMode) async throws {
            guard #available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *) else { return }

            // 1. Task-required execution across FoundationModels.Tool and Generable output: overload
            do {
                let manager = TaskManager(configuration: [.pollInterval(.milliseconds(10))])
                let server = Server(name: "fm-task-server", version: "1.0.0")
                await server.serveTasks(with: manager)
                try await server.addTool(FMScoreTool(), execution: .taskRequired)
                try await server.addTool(
                    name: "score_output_task",
                    description: "Task-backed Generable output tool",
                    arguments: FMGreetingQuery.self,
                    output: FMScoreOutput.self,
                    execution: .taskRequired
                ) { args, _ in
                    FMScoreOutput(name: args.name, score: 42)
                }

                let client = try await connectPair(
                    server: server,
                    mode: mode,
                    clientConfiguration: [.tasks(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported)]
                )
                defer { Task { await client.disconnect(); await server.stop() } }

                _ = try await client.listTools()

                // FoundationModels.Tool valid task call
                let validSubmission = try await client.submitToolCall(name: "score_person", arguments: ["name": "Ada"])
                guard case .task(let validHandle) = validSubmission else {
                    Issue.record("Expected .task for taskRequired FoundationModels.Tool")
                    return
                }
                let scored = try await validHandle.result()
                #expect(!scored.isError)
                #expect(scored.structuredContent == ["name": "Ada", "score": 99])

                // FoundationModels.Tool invalid arguments:
                // - at 2025-11-25 (v1): returns CreateTaskResult (.task) whose result is SEP-1303 isError
                // - at 2026-07-28 (v2): returns immediate inline .completed(isError: true) without allocating a task
                let invalidSubmission = try await client.submitToolCall(name: "score_person", arguments: ["name": 123])
                if mode == .handshake {
                    guard case .task(let invalidHandle) = invalidSubmission else {
                        Issue.record("Expected .task (CreateTaskResult) for invalid arguments at 2025-11-25")
                        return
                    }
                    let invalid = try await invalidHandle.result()
                    #expect(invalid.isError)
                } else {
                    guard case .completed(let invalid) = invalidSubmission else {
                        Issue.record("Expected immediate inline .completed(isError: true) for invalid arguments at 2026-07-28")
                        return
                    }
                    #expect(invalid.isError)
                }

                // FoundationModels.Tool localized error inside runAsTask yields isError: true with localized message
                let localizedSubmission = try await client.submitToolCall(
                    name: "score_person", arguments: ["name": "localized-fail"]
                )
                guard case .task(let localizedHandle) = localizedSubmission else {
                    Issue.record("Expected .task for localized-fail")
                    return
                }
                let localized = try await localizedHandle.result()
                #expect(localized.isError)
                #expect(localized.content.first?.textValue == "Custom localized failure")

                // FoundationModels.Tool MCPError inside runAsTask fails the task with that MCPError
                let mcpFailSubmission = try await client.submitToolCall(
                    name: "score_person", arguments: ["name": "mcp-fail"]
                )
                guard case .task(let mcpFailHandle) = mcpFailSubmission else {
                    Issue.record("Expected .task for mcp-fail")
                    return
                }
                do {
                    _ = try await mcpFailHandle.result()
                    Issue.record("Expected MCPError from task-backed FoundationModels.Tool")
                } catch let error as MCPError {
                    #expect(error.code == .invalidRequest)
                    #expect(error.localizedDescription.contains("Custom MCP error"))
                }

                // Generable output: overload routes accepted task calls through runAsTask
                let outputSubmission = try await client.submitToolCall(
                    name: "score_output_task", arguments: ["name": "Linus"]
                )
                guard case .task(let outputHandle) = outputSubmission else {
                    Issue.record("Expected .task for taskRequired Generable output: tool")
                    return
                }
                let outputResult = try await outputHandle.result()
                #expect(!outputResult.isError)
                #expect(outputResult.structuredContent == ["name": "Linus", "score": 42])

                // Generable output: invalid arguments wrap in task only at 2025-11-25, inline at 2026-07-28
                let badOutputSubmission = try await client.submitToolCall(
                    name: "score_output_task", arguments: ["name": 99]
                )
                if mode == .handshake {
                    guard case .task(let badOutputHandle) = badOutputSubmission else {
                        Issue.record("Expected .task (CreateTaskResult) for invalid args at 2025-11-25")
                        return
                    }
                    let badOutputResult = try await badOutputHandle.result()
                    #expect(badOutputResult.isError)
                    let records = try await manager.store.records(owner: nil)
                    #expect(records.count == 6)
                } else {
                    guard case .completed(let badOutputResult) = badOutputSubmission else {
                        Issue.record("Expected immediate inline .completed(isError: true) for invalid args at 2026-07-28")
                        return
                    }
                    #expect(badOutputResult.isError)
                    let records = try await manager.store.records(owner: nil)
                    #expect(records.count == 4)
                }
            }

            // 2. .taskOptional falls back inline when client does not accept tasks
            do {
                let manager = TaskManager(configuration: [.pollInterval(.milliseconds(10))])
                let server = Server(name: "fm-optional-server", version: "1.0.0")
                await server.serveTasks(with: manager)
                try await server.addTool(FMScoreTool(name: "score_optional"), execution: .taskOptional)
                try await server.addTool(
                    name: "score_output_optional",
                    description: "Optional-task Generable output tool",
                    arguments: FMGreetingQuery.self,
                    output: FMScoreOutput.self,
                    execution: .taskOptional
                ) { args, _ in
                    FMScoreOutput(name: args.name, score: 77)
                }

                let client = try await connectPair(server: server, mode: mode)
                defer { Task { await client.disconnect(); await server.stop() } }

                _ = try await client.listTools()

                let fmSubmission = try await client.submitToolCall(name: "score_optional", arguments: ["name": "Ada"])
                guard case .completed(let fmResult) = fmSubmission else {
                    Issue.record("Expected inline .completed fallback for taskOptional FoundationModels.Tool")
                    return
                }
                #expect(!fmResult.isError)
                #expect(fmResult.structuredContent == ["name": "Ada", "score": 99])

                let outSubmission = try await client.submitToolCall(
                    name: "score_output_optional", arguments: ["name": "Grace"]
                )
                guard case .completed(let outResult) = outSubmission else {
                    Issue.record("Expected inline .completed fallback for taskOptional Generable output: tool")
                    return
                }
                #expect(!outResult.isError)
                #expect(outResult.structuredContent == ["name": "Grace", "score": 77])

                #expect(try await manager.store.records(owner: nil).isEmpty)
            }
        }

        @Test("Generable arguments: CallTool.Result addTool wraps decode error in task only at 2025-11-25, inline at 2026-07-28", arguments: protocolModes)
        func generableArgumentsTaskRequiredInvalidArgs(mode: Client.ProtocolMode) async throws {
            guard #available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *) else { return }

            let manager = TaskManager(configuration: [.pollInterval(.milliseconds(10))])
            let server = Server(name: "fm-args-task-invalid", version: "1.0.0")
            await server.serveTasks(with: manager)
            try await server.addTool(
                name: "greet_task",
                description: "Greets as a task",
                arguments: FMGreetingQuery.self,
                execution: .taskRequired
            ) { args, context in
                if args.name == "pre-task-fail" {
                    throw LocalizedFailure()
                }
                return try await context.runAsTask { _ in
                    .text("Hello, \(args.name)!")
                }
            }

            let client = try await connectPair(
                server: server,
                mode: mode,
                clientConfiguration: [.tasks(minimumPollInterval: .milliseconds(5), augmentation: .whenSupported)]
            )
            defer { Task { await client.disconnect(); await server.stop() } }

            _ = try await client.listTools()

            let invalidSubmission = try await client.submitToolCall(name: "greet_task", arguments: ["name": 123])
            let throwSubmission = try await client.submitToolCall(name: "greet_task", arguments: ["name": "pre-task-fail"])
            if mode == .handshake {
                guard case .task(let handle) = invalidSubmission else {
                    Issue.record("Expected .task (CreateTaskResult) for invalid arguments at 2025-11-25")
                    return
                }
                let invalidResult = try await handle.result()
                #expect(invalidResult.isError)

                guard case .task(let throwHandle) = throwSubmission else {
                    Issue.record("Expected .task (CreateTaskResult) for pre-runAsTask throw at 2025-11-25")
                    return
                }
                let throwResult = try await throwHandle.result()
                #expect(throwResult.isError)
                #expect(throwResult.content.first?.textValue == "Custom localized failure")
                #expect(try await manager.store.records(owner: nil).count == 2)
            } else {
                guard case .completed(let invalidResult) = invalidSubmission else {
                    Issue.record("Expected immediate inline .completed(isError: true) for invalid arguments at 2026-07-28")
                    return
                }
                #expect(invalidResult.isError)

                guard case .completed(let throwResult) = throwSubmission else {
                    Issue.record("Expected immediate inline .completed(isError: true) for pre-runAsTask throw at 2026-07-28")
                    return
                }
                #expect(throwResult.isError)
                #expect(throwResult.content.first?.textValue == "Custom localized failure")
                #expect(try await manager.store.records(owner: nil).isEmpty)
            }
        }
    }
#endif
