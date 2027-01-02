import Foundation
import Testing

@testable import MCP

@Suite("Completion Tests")
struct CompletionTests {
    // MARK: - Reference Types Tests

    @Test("PromptReference initialization and encoding")
    func testPromptReferenceEncodingDecoding() throws {
        let ref = PromptReference(name: "code_review")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        let data = try encoder.encode(ref)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        #expect(json?["type"] as? String == "ref/prompt")
        #expect(json?["name"] as? String == "code_review")

        // Test decoding
        let decoder = JSONDecoder()
        let decoded = try decoder.decode(PromptReference.self, from: data)
        #expect(decoded.name == "code_review")
    }

    @Test("ResourceReference initialization and encoding")
    func testResourceReferenceEncodingDecoding() throws {
        let ref = ResourceReference(uri: "file:///path/to/resource")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        let data = try encoder.encode(ref)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        #expect(json?["type"] as? String == "ref/resource")
        #expect(json?["uri"] as? String == "file:///path/to/resource")

        // Test decoding
        let decoder = JSONDecoder()
        let decoded = try decoder.decode(ResourceReference.self, from: data)
        #expect(decoded.uri == "file:///path/to/resource")
    }

    @Test("CompletionReference prompt case encoding")
    func testCompletionReferencePromptEncoding() throws {
        let ref = CompletionReference.prompt(PromptReference(name: "test"))

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        let data = try encoder.encode(ref)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        #expect(json?["type"] as? String == "ref/prompt")
        #expect(json?["name"] as? String == "test")
    }

    @Test("CompletionReference resource case encoding")
    func testCompletionReferenceResourceEncoding() throws {
        let ref = CompletionReference.resource(ResourceReference(uri: "file:///test"))

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        let data = try encoder.encode(ref)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        #expect(json?["type"] as? String == "ref/resource")
        #expect(json?["uri"] as? String == "file:///test")
    }

    @Test("CompletionReference decoding prompt type")
    func testCompletionReferenceDecodingPrompt() throws {
        let json = """
        {
            "type": "ref/prompt",
            "name": "code_review"
        }
        """

        let decoder = JSONDecoder()
        let ref = try decoder.decode(CompletionReference.self, from: json.data(using: .utf8)!)

        if case .prompt(let promptRef) = ref {
            #expect(promptRef.name == "code_review")
        } else {
            Issue.record("Expected prompt reference")
        }
    }

    @Test("CompletionReference decoding resource type")
    func testCompletionReferenceDecodingResource() throws {
        let json = """
        {
            "type": "ref/resource",
            "uri": "file:///path"
        }
        """

        let decoder = JSONDecoder()
        let ref = try decoder.decode(CompletionReference.self, from: json.data(using: .utf8)!)

        if case .resource(let resourceRef) = ref {
            #expect(resourceRef.uri == "file:///path")
        } else {
            Issue.record("Expected resource reference")
        }
    }

    @Test("CompletionReference decodes and round-trips unknown reference types")
    func testCompletionReferenceUnknownRoundTrip() throws {
        let json = #"{"type":"ref/tool","name":"weather","version":2}"#
        let ref = try JSONDecoder().decode(CompletionReference.self, from: Data(json.utf8))
        guard case .unknown(let type, let raw) = ref else {
            Issue.record("Expected unknown completion reference, got \(ref)")
            return
        }
        #expect(type == "ref/tool")
        #expect(raw == ["type": "ref/tool", "name": "weather", "version": 2])

        let encoded = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(ref))
        #expect(encoded == ["type": "ref/tool", "name": "weather", "version": 2])

        // Constructed unknown value also emits its type field.
        let constructed = CompletionReference.unknown(type: "ref/custom", ["id": "abc"])
        let constructedWire = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(constructed))
        #expect(constructedWire == ["type": "ref/custom", "id": "abc"])
    }

    // MARK: - Complete Request Tests

    @Test("Complete request initialization")
    func testCompleteRequestInitialization() throws {
        let ref = CompletionReference.prompt(PromptReference(name: "code_review"))
        let argument = Complete.Parameters.Argument(name: "language", value: "py")
        let request = Complete.request(.init(reference: ref, argument: argument))

        #expect(request.method == "completion/complete")
        #expect(request.params.argument.name == "language")
        #expect(request.params.argument.value == "py")
    }

    @Test("Complete request with context")
    func testCompleteRequestWithContext() throws {
        let ref = CompletionReference.prompt(PromptReference(name: "code_review"))
        let argument = Complete.Parameters.Argument(name: "framework", value: "fla")
        let context = Complete.Parameters.Context(arguments: ["language": "python"])

        let request = Complete.request(.init(reference: ref, argument: argument, context: context))

        #expect(request.params.context != nil)
        #expect(request.params.context?.arguments["language"] == "python")
    }

    @Test("Complete request encoding")
    func testCompleteRequestEncoding() throws {
        let ref = CompletionReference.prompt(PromptReference(name: "code_review"))
        let argument = Complete.Parameters.Argument(name: "language", value: "py")
        let request = Complete.request(.init(reference: ref, argument: argument))

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        let data = try encoder.encode(request)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        #expect(json?["jsonrpc"] as? String == "2.0")
        #expect(json?["method"] as? String == "completion/complete")

        guard let params = json?["params"] as? [String: Any] else {
            Issue.record("Failed to get params")
            return
        }
        guard let refDict = params["ref"] as? [String: Any] else {
            Issue.record("Failed to get ref")
            return
        }
        #expect(refDict["type"] as? String == "ref/prompt")
        #expect(refDict["name"] as? String == "code_review")

        guard let arg = params["argument"] as? [String: Any] else {
            Issue.record("Failed to get argument")
            return
        }
        #expect(arg["name"] as? String == "language")
        #expect(arg["value"] as? String == "py")
    }

    @Test("Complete request decoding")
    func testCompleteRequestDecoding() throws {
        let json = """
        {
            "jsonrpc": "2.0",
            "id": "test-id",
            "method": "completion/complete",
            "params": {
                "ref": {
                    "type": "ref/prompt",
                    "name": "code_review"
                },
                "argument": {
                    "name": "language",
                    "value": "py"
                }
            }
        }
        """

        let decoder = JSONDecoder()
        let request = try decoder.decode(Request<Complete>.self, from: json.data(using: .utf8)!)

        #expect(request.method == "completion/complete")
        #expect(request.params.argument.name == "language")
        #expect(request.params.argument.value == "py")

        if case .prompt(let promptRef) = request.params.reference {
            #expect(promptRef.name == "code_review")
        } else {
            Issue.record("Expected prompt reference")
        }
    }

    // MARK: - Complete Result Tests

    @Test("Complete result initialization")
    func testCompleteResultInitialization() throws {
        let completion = Complete.Result.Completion(
            values: ["python", "pytorch", "pyside"],
            total: 10,
            hasMore: true
        )
        let result = Complete.Result(completion: completion)

        #expect(result.completion.values.count == 3)
        #expect(result.completion.values[0] == "python")
        #expect(result.completion.total == 10)
        #expect(result.completion.hasMore == true)
    }

    @Test("Complete result encoding")
    func testCompleteResultEncoding() throws {
        let completion = Complete.Result.Completion(
            values: ["python", "pytorch"],
            total: 2,
            hasMore: false
        )
        let result = Complete.Result(completion: completion)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        let data = try encoder.encode(result)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        let completionDict = json?["completion"] as? [String: Any]
        let values = completionDict?["values"] as? [String]
        #expect(values == ["python", "pytorch"])
        #expect(completionDict?["total"] as? Int == 2)
        #expect(completionDict?["hasMore"] == nil)
    }

    @Test("Complete result decoding")
    func testCompleteResultDecoding() throws {
        let json = """
        {
            "completion": {
                "values": ["python", "pytorch", "pyside"],
                "total": 10,
                "hasMore": true
            }
        }
        """

        let decoder = JSONDecoder()
        let result = try decoder.decode(Complete.Result.self, from: json.data(using: .utf8)!)

        #expect(result.completion.values.count == 3)
        #expect(result.completion.values == ["python", "pytorch", "pyside"])
        #expect(result.completion.total == 10)
        #expect(result.completion.hasMore == true)
    }

    @Test("Complete result with optional fields")
    func testCompleteResultWithOptionalFields() throws {
        let completion = Complete.Result.Completion(
            values: ["value1"],
            total: nil
        )

        #expect(completion.values == ["value1"])
        #expect(completion.total == nil)
        #expect(completion.hasMore == false)
    }

    // MARK: - Client Integration Tests

    @Test("Client complete for prompt argument")
    func testClientCompleteForPrompt() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            capabilities: .init(completions: .init())
        )

        // Register handler for complete on server
        await server.setHandler(for: Complete.self) { params, _ in
            #expect(params.argument.name == "language")
            #expect(params.argument.value == "py")

            if case .prompt(let promptRef) = params.reference {
                #expect(promptRef.name == "code_review")
            } else {
                Issue.record("Expected prompt reference")
            }

            return .init(
                completion: .init(
                    values: ["python", "pytorch", "pyside"],
                    total: 10,
                    hasMore: true
                )
            )
        }

        try await server.start(transport: serverTransport)
        let initResult = try await client.connect(transport: clientTransport)
        #expect(await client.connectionInfo?.protocolVersion == Version.v2025_11_25)

        // Verify completions capability is advertised
        #expect(initResult.capabilities.completions != nil)

        // Request completions
        let result = try await client.complete(
            promptName: "code_review",
            argumentName: "language",
            argumentValue: "py"
        )

        #expect(result.completion.values == ["python", "pytorch", "pyside"])
        #expect(result.completion.total == 10)
        #expect(result.completion.hasMore == true)

        await client.disconnect()
        await server.stop()
    }

    @Test("Client complete for resource argument")
    func testClientCompleteForResource() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            capabilities: .init(completions: .init())
        )

        // Register handler for complete on server
        await server.setHandler(for: Complete.self) { params, _ in
            #expect(params.argument.name == "path")
            #expect(params.argument.value == "/usr/")

            if case .resource(let resourceRef) = params.reference {
                #expect(resourceRef.uri == "file:///{path}")
            } else {
                Issue.record("Expected resource reference")
            }

            return .init(
                completion: .init(
                    values: ["/usr/bin", "/usr/lib", "/usr/local"],
                    total: 3,
                    hasMore: false
                )
            )
        }

        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)
        #expect(await client.connectionInfo?.protocolVersion == Version.v2025_11_25)

        // Request completions for resource
        let result = try await client.complete(
            resourceURI: "file:///{path}",
            argumentName: "path",
            argumentValue: "/usr/"
        )

        #expect(result.completion.values == ["/usr/bin", "/usr/lib", "/usr/local"])
        #expect(result.completion.total == 3)
        #expect(result.completion.hasMore == false)

        await client.disconnect()
        await server.stop()
    }

    @Test("Client complete with resolved arguments")
    func testClientCompleteWithContext() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            capabilities: .init(completions: .init())
        )

        // Register handler for complete on server
        await server.setHandler(for: Complete.self) { params, _ in
            #expect(params.argument.name == "framework")
            #expect(params.argument.value == "fla")
            #expect(params.context != nil)
            #expect(params.context?.arguments["language"] == "python")

            return .init(
                completion: .init(
                    values: ["flask"],
                    total: 1,
                    hasMore: false
                )
            )
        }

        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)
        #expect(await client.connectionInfo?.protocolVersion == Version.v2025_11_25)

        // Request completions with resolved arguments
        let result = try await client.complete(
            promptName: "code_review",
            argumentName: "framework",
            argumentValue: "fla",
            resolvedArguments: ["language": "python"]
        )

        #expect(result.completion.values == ["flask"])
        #expect(result.completion.total == 1)
        #expect(result.completion.hasMore == false)

        await client.disconnect()
        await server.stop()
    }

    @Test("Client complete fails without completions capability")
    func testClientCompleteFailsWithoutCapability() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .strictHandshake)
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            capabilities: .init()  // No completions capability
        )

        try await server.start(transport: serverTransport)
        let initResult = try await client.connect(transport: clientTransport)
        #expect(await client.connectionInfo?.protocolVersion == Version.v2025_11_25)

        // Verify completions capability is NOT advertised
        #expect(initResult.capabilities.completions == nil)

        // Attempt to request completions should fail in strict mode
        await #expect(throws: MCPError.self) {
            _ = try await client.complete(
                promptName: "test",
                argumentName: "arg",
                argumentValue: "val"
            )
        }

        await client.disconnect()
        await server.stop()
    }

    @Test("Empty completion values")
    func testEmptyCompletionValues() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            capabilities: .init(completions: .init())
        )

        // Register handler that returns empty results
        await server.setHandler(for: Complete.self) { _, _ in
            return .init(
                completion: .init(
                    values: [],
                    total: 0,
                    hasMore: false
                )
            )
        }

        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)
        #expect(await client.connectionInfo?.protocolVersion == Version.v2025_11_25)

        let result = try await client.complete(
            promptName: "test",
            argumentName: "arg",
            argumentValue: "xyz"
        )

        #expect(result.completion.values.isEmpty)
        #expect(result.completion.total == 0)
        #expect(result.completion.hasMore == false)

        await client.disconnect()
        await server.stop()
    }

    @Test("Maximum completion values (100 items)")
    func testMaximumCompletionValues() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            capabilities: .init(completions: .init())
        )

        // Register handler that returns 100 items
        await server.setHandler(for: Complete.self) { _, _ in
            let values = (1...100).map { "value\($0)" }
            return .init(
                completion: .init(
                    values: values,
                    total: 200,
                    hasMore: true
                )
            )
        }

        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)
        #expect(await client.connectionInfo?.protocolVersion == Version.v2025_11_25)

        let result = try await client.complete(
            promptName: "test",
            argumentName: "arg",
            argumentValue: ""
        )

        #expect(result.completion.values.count == 100)
        #expect(result.completion.values.first == "value1")
        #expect(result.completion.values.last == "value100")
        #expect(result.completion.total == 200)
        #expect(result.completion.hasMore == true)

        await client.disconnect()
        await server.stop()
    }

    @Test("Fuzzy matching completion scenario")
    func testFuzzyMatchingScenario() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            capabilities: .init(completions: .init())
        )

        // Register handler that implements fuzzy matching
        await server.setHandler(for: Complete.self) { params, _ in
            let input = params.argument.value.lowercased()
            let allLanguages = ["python", "perl", "php", "pascal", "prolog", "javascript", "java"]

            // Simple prefix matching
            let matches = allLanguages.filter { $0.lowercased().hasPrefix(input) }

            return .init(
                completion: .init(
                    values: matches,
                    total: matches.count,
                    hasMore: false
                )
            )
        }

        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)
        #expect(await client.connectionInfo?.protocolVersion == Version.v2025_11_25)

        // Test with "p" prefix
        let result1 = try await client.complete(
            promptName: "language_selector",
            argumentName: "language",
            argumentValue: "p"
        )
        #expect(result1.completion.values.count == 5)  // python, perl, php, pascal, prolog

        // Test with "py" prefix
        let result2 = try await client.complete(
            promptName: "language_selector",
            argumentName: "language",
            argumentValue: "py"
        )
        #expect(result2.completion.values == ["python"])

        // Test with "ja" prefix
        let result3 = try await client.complete(
            promptName: "language_selector",
            argumentName: "language",
            argumentValue: "ja"
        )
        #expect(result3.completion.values == ["javascript", "java"])

        await client.disconnect()
        await server.stop()
    }

    @Test("Client complete at 2026-07-28 with the default mode")
    func testClientCompleteStateless() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let client = Client(
            info: .init(name: "TestClient", version: "1.0"),
            configuration: .init(discoveryTimeout: nil))
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            capabilities: .init(completions: .init())
        )

        await server.setHandler(for: Complete.self) { params, context in
            #expect(params.argument.name == "framework")
            #expect(params.argument.value == "fla")
            #expect(params.context?.arguments["language"] == "python")
            #expect(context.isStateless == true)
            return .init(completion: .init(values: ["flask"], total: 1, hasMore: false))
        }

        try await server.start(transport: serverTransport)
        let initResult = try await client.connect(transport: clientTransport)
        #expect(await client.connectionInfo?.protocolVersion == Version.v2026_07_28)
        #expect(initResult.capabilities.completions != nil)

        let result = try await client.complete(
            promptName: "code_review",
            argumentName: "framework",
            argumentValue: "fla",
            resolvedArguments: ["language": "python"]
        )
        #expect(result.completion.values == ["flask"])
        #expect(result.completion.total == 1)
        #expect(result.completion.hasMore == false)

        await client.disconnect()
        await server.stop()
    }

    @Test("Client complete returns Complete.Result preserving _meta")
    func testClientCompletePreservesMeta() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            capabilities: .init(completions: .init())
        )

        let expectedMeta = Metadata(fields: ["k": .string("v")])
        await server.setHandler(for: Complete.self) { _, _ in
            Complete.Result(
                completion: .init(values: ["swift"], total: 1, hasMore: false),
                meta: expectedMeta
            )
        }

        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)

        let promptResult = try await client.complete(
            promptName: "code_review",
            argumentName: "language",
            argumentValue: "sw"
        )
        #expect(promptResult.completion.values == ["swift"])
        #expect(promptResult.meta?["k"] == .string("v"))

        let resourceResult = try await client.complete(
            resourceURI: "file:///{path}",
            argumentName: "path",
            argumentValue: "sw"
        )
        #expect(resourceResult.completion.values == ["swift"])
        #expect(resourceResult.meta?["k"] == .string("v"))

        await client.disconnect()
        await server.stop()
    }

    @Test("Complete.Parameters reference encodes as ref on the wire and round-trips")
    func testCompleteParametersReferenceWireKey() throws {
        let params = Complete.Parameters(
            reference: .prompt(PromptReference(name: "p")),
            argument: .init(name: "a", value: "v")
        )
        let wire = try wireString(params)
        #expect(wire == #"{"argument":{"name":"a","value":"v"},"ref":{"name":"p","type":"ref/prompt"}}"#)
        #expect(!wire.contains("reference"))
        let decoded = try JSONDecoder().decode(Complete.Parameters.self, from: Data(wire.utf8))
        #expect(decoded == params)
    }

    @Test("Complete.Result.Completion hasMore omits false on the wire, defaults missing/null to false, and rejects non-booleans")
    func testCompletionHasMoreFlagCodec() throws {
        let decoder = JSONDecoder()

        #expect(try wireString(Complete.Result.Completion(values: ["a"])) == #"{"values":["a"]}"#)
        #expect(try wireString(Complete.Result.Completion(values: ["a"], hasMore: false)) == #"{"values":["a"]}"#)
        #expect(
            try wireString(Complete.Result.Completion(values: ["a"], hasMore: true))
                == #"{"hasMore":true,"values":["a"]}"#)

        for json in [
            #"{"values":["a"]}"#,
            #"{"values":["a"],"hasMore":false}"#,
            #"{"values":["a"],"hasMore":null}"#,
        ] {
            let decoded = try decoder.decode(Complete.Result.Completion.self, from: Data(json.utf8))
            #expect(decoded.hasMore == false)
        }

        let hasMore = try decoder.decode(
            Complete.Result.Completion.self, from: Data(#"{"values":["a"],"hasMore":true}"#.utf8))
        #expect(hasMore.hasMore == true)

        for bad in [
            #"{"values":["a"],"hasMore":"yes"}"#,
            #"{"values":["a"],"hasMore":1}"#,
        ] {
            #expect(throws: DecodingError.self) {
                try decoder.decode(Complete.Result.Completion.self, from: Data(bad.utf8))
            }
        }
    }

    @Test("CompletionRegistry normalizes unknown reference payloads with exact Unicode scalars and integer numbers")
    func testCompletionRegistryUnknownReferenceKeyNormalization() {
        let nfc = "caf\u{00E9}"
        let nfd = "cafe\u{0301}"
        #expect(nfc == nfd)

        // NFC vs NFD keys and string values do not collide.
        let nfcValueKey = CompletionRegistry.ReferenceKey(
            .unknown(type: "ref/custom", ["name": .string(nfc)]))
        let nfdValueKey = CompletionRegistry.ReferenceKey(
            .unknown(type: "ref/custom", ["name": .string(nfd)]))
        #expect(nfcValueKey != nfdValueKey)

        let nfcFieldKey = CompletionRegistry.ReferenceKey(
            .unknown(type: "ref/custom", [nfc: .string("v")]))
        let nfdFieldKey = CompletionRegistry.ReferenceKey(
            .unknown(type: "ref/custom", [nfd: .string("v")]))
        #expect(nfcFieldKey != nfdFieldKey)

        // Whole-number Double matches wire-decoded Int, while fractional Double stays distinct.
        let doubleKey = CompletionRegistry.ReferenceKey(
            .unknown(type: "ref/custom", ["version": .double(2.0), "nested": .array([.double(1.0)])]))
        let intKey = CompletionRegistry.ReferenceKey(
            .unknown(type: "ref/custom", ["type": "ref/custom", "version": .int(2), "nested": .array([.int(1)])]))
        let fractionalKey = CompletionRegistry.ReferenceKey(
            .unknown(type: "ref/custom", ["version": .double(2.5), "nested": .array([.int(1)])]))
        #expect(doubleKey == intKey)
        #expect(doubleKey.hashValue == intKey.hashValue)
        #expect(doubleKey != fractionalKey)
    }
}
